import Foundation
import Network
import ReachCore

/// A VNC service found on a private local IPv4 network.
public struct VNCDiscoveredHost: Equatable, Identifiable, Sendable {
    public let host: String
    public let port: UInt16

    public var id: String { "\(host):\(port)" }

    public init(host: String, port: UInt16 = 5900) throws {
        guard Route.lan(host).valid, port > 0 else { throw ReachError.invalid }
        self.host = host
        self.port = port
    }
}

/// Bounded discovery for the RFB greeting used by VNC and Screen Sharing.
public enum VNCDiscovery {
    public static let defaultPort: UInt16 = 5900

    /// A VNC server greeting starts with `RFB 003.` and ends with a newline.
    public static func isRFBResponse(_ response: Data) -> Bool {
        response.count >= 12 && response.prefix(8) == Data("RFB 003.".utf8)
            && response[response.startIndex + 8] >= 0x30
            && response[response.startIndex + 8] <= 0x39
            && response[response.startIndex + 9] >= 0x30
            && response[response.startIndex + 9] <= 0x39
            && response[response.startIndex + 10] >= 0x30
            && response[response.startIndex + 10] <= 0x39
            && response[response.startIndex + 11] == 0x0a
    }

    /// Scans validated private IPv4 addresses with bounded concurrency.
    public static func scan(hosts: [String], port: UInt16 = defaultPort,
                            concurrency: Int = 32,
                            timeout: Duration = .seconds(1)) async -> [VNCDiscoveredHost] {
        guard port > 0, concurrency > 0 else { return [] }
        let candidates = Array(Set(hosts.filter { Route.lan($0).valid })).sorted()
        guard !candidates.isEmpty else { return [] }

        var found = [VNCDiscoveredHost]()
        for start in stride(from: 0, to: candidates.count, by: concurrency) {
            if Task.isCancelled { break }
            let end = min(start + concurrency, candidates.count)
            await withTaskGroup(of: VNCDiscoveredHost?.self) { group in
                for host in candidates[start..<end] {
                    group.addTask {
                        guard await probe(host: host, port: port, timeout: timeout) else { return nil }
                        return try? VNCDiscoveredHost(host: host, port: port)
                    }
                }
                for await host in group {
                    if let host { found.append(host) }
                }
            }
        }
        return found.sorted { $0.id < $1.id }
    }

    private static func probe(host: String, port: UInt16, timeout: Duration) async -> Bool {
        guard Route.lan(host).valid, let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let state = VNCProbeState(connection: connection)
        return await withTaskCancellationHandler {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask { await state.run() }
                group.addTask {
                    do { try await Task.sleep(for: timeout) } catch { return false }
                    state.cancel()
                    return false
                }
                let result = await group.next() ?? false
                group.cancelAll()
                state.cancel()
                return result
            }
        } onCancel: {
            state.cancel()
        }
    }
}

private final class VNCProbeState: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "app.foldreach.vnc-probe")
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var completed = false

    init(connection: NWConnection) { self.connection = connection }

    func run() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if completed {
                lock.unlock()
                continuation.resume(returning: false)
                return
            }
            self.continuation = continuation
            lock.unlock()

            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.connection.receive(minimumIncompleteLength: 12, maximumLength: 256) { [weak self] data, _, _, error in
                        self?.finish(error == nil && data.map(VNCDiscovery.isRFBResponse) == true)
                    }
                case .failed, .cancelled:
                    finish(false)
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func cancel() { finish(false) }

    private func finish(_ result: Bool) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        connection.cancel()
        continuation?.resume(returning: result)
    }
}
