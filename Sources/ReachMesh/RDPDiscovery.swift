import Foundation
import Network
import ReachCore

/// A Windows Remote Desktop service found on a private local IPv4 network.
///
/// Discovery only verifies the TCP RDP negotiation response. It does not
/// authenticate, save a device identity, or carry account credentials.
public struct RDPDiscoveredHost: Equatable, Identifiable, Sendable {
    public let host: String
    public let port: UInt16

    public var id: String { "\(host):\(port)" }

    public init(host: String, port: UInt16 = 3389) throws {
        guard Route.lan(host).valid, port > 0 else { throw ReachError.invalid }
        self.host = host
        self.port = port
    }
}

/// Bounded discovery for the native Windows RDP service on a private LAN.
///
/// The scanner sends one X.224 connection request to TCP 3389 for each target
/// and accepts only a valid TPKT header in the response. It never sends an
/// account name, password, or Foldreach protocol message. Callers own the
/// returned list and should cancel the task when the view leaves the screen.
public enum RDPDiscovery {
    public static let defaultPort: UInt16 = 3389

    /// The minimal X.224 request used to identify an RDP listener.
    public static let x224Request = Data([
        0x03, 0x00, 0x00, 0x13, 0x0e, 0xe0, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x01, 0x00, 0x08, 0x00, 0x03, 0x00, 0x00, 0x00
    ])

    /// Checks the TPKT/X.224 prefix without retaining the response payload.
    public static func isX224Response(_ response: Data) -> Bool {
        response.count >= 7 && response[response.startIndex] == 0x03 &&
            response[response.startIndex + 1] == 0x00 &&
            response[response.startIndex + 2] == 0x00 && response[response.startIndex + 3] >= 0x07 &&
            [0x06, 0x0e].contains(response[response.startIndex + 4]) &&
            response[response.startIndex + 5] == 0xd0
    }

    /// Scans validated private IPv4 addresses with a bounded number of
    /// concurrent probes. Duplicate and non-private addresses are ignored.
    public static func scan(hosts: [String], port: UInt16 = defaultPort,
                            concurrency: Int = 32,
                            timeout: Duration = .seconds(1)) async -> [RDPDiscoveredHost] {
        guard port > 0, concurrency > 0 else { return [] }
        let candidates = Array(Set(hosts.filter { Route.lan($0).valid })).sorted()
        guard !candidates.isEmpty else { return [] }

        var found = [RDPDiscoveredHost]()
        for start in stride(from: 0, to: candidates.count, by: concurrency) {
            if Task.isCancelled { break }
            let end = min(start + concurrency, candidates.count)
            await withTaskGroup(of: RDPDiscoveredHost?.self) { group in
                for host in candidates[start..<end] {
                    group.addTask {
                        guard await probe(host: host, port: port, timeout: timeout) else { return nil }
                        return try? RDPDiscoveredHost(host: host, port: port)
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
        let state = ProbeState(connection: connection)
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

private final class ProbeState: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "app.foldreach.rdp-probe")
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
                    connection.send(content: RDPDiscovery.x224Request,
                                    completion: .contentProcessed { [weak self] error in
                        if error != nil { self?.finish(false); return }
                        self?.connection.receive(minimumIncompleteLength: 7, maximumLength: 4096) { [weak self] data, _, _, error in
                            self?.finish(error == nil && data.map(RDPDiscovery.isX224Response) == true)
                        }
                    })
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
