import Foundation
import Network

/// A service advertised by a Foldreach or native remote-desktop endpoint.
public struct LANDiscoveredDevice: Equatable, Identifiable, Sendable {
    public enum Kind: String, Sendable {
        case foldreach
        case rdp
        case vnc
    }

    public let kind: Kind
    public let identifier: String
    public let host: String?
    public let port: UInt16?

    public var id: String { "\(kind.rawValue):\(identifier)" }

    init(kind: Kind, identifier: String, host: String? = nil, port: UInt16? = nil) {
        self.kind = kind
        self.identifier = identifier
        self.host = host
        self.port = port
    }
}

/// Manual discovery for recognizable services on a private local network.
///
/// Foldreach browsing only returns the public-key prefix advertised by Bonjour.
/// It never grants access or creates a pairing. RDP and VNC probes only send
/// protocol greetings and never send account credentials.
public enum LANDiscovery {
    public static let foldreachServiceType = "_foldreach._tcp"

    /// Scans Bonjour Foldreach advertisements and native RDP/VNC services.
    public static func scan(hosts: [String], concurrency: Int = 32,
                            timeout: Duration = .milliseconds(700)) async -> [LANDiscoveredDevice] {
        async let foldreach = browseFoldreach(timeout: .seconds(2))
        async let rdp = RDPDiscovery.scan(hosts: hosts, concurrency: concurrency, timeout: timeout)
        async let vnc = VNCDiscovery.scan(hosts: hosts, concurrency: concurrency, timeout: timeout)
        let (foldreachDevices, rdpHosts, vncHosts) = await (foldreach, rdp, vnc)
        var devices = foldreachDevices
            .map { LANDiscoveredDevice(kind: .foldreach, identifier: $0) }
        devices += rdpHosts.map { LANDiscoveredDevice(kind: .rdp, identifier: $0.id, host: $0.host, port: $0.port) }
        devices += vncHosts.map { LANDiscoveredDevice(kind: .vnc, identifier: $0.id, host: $0.host, port: $0.port) }
        return devices.sorted { $0.id < $1.id }
    }

    private static func browseFoldreach(timeout: Duration) async -> [String] {
        let state = BonjourBrowseState()
        let browser = NWBrowser(for: .bonjour(type: foldreachServiceType, domain: "local."), using: .tcp)
        browser.browseResultsChangedHandler = { results, _ in
            for result in results {
                guard case let .service(name, _, _, _) = result.endpoint,
                      let identifier = foldreachIdentifier(from: name) else { continue }
                state.insert(identifier)
            }
        }
        browser.start(queue: DispatchQueue(label: "app.foldreach.lan-discovery"))
        do { try await Task.sleep(for: timeout) } catch { browser.cancel(); return state.values }
        browser.cancel()
        return state.values
    }

    private static func foldreachIdentifier(from serviceName: String) -> String? {
        let prefix = "FR-"
        guard serviceName.hasPrefix(prefix) else { return nil }
        let value = String(serviceName.dropFirst(prefix.count))
        guard value.count == 24, value.allSatisfy({ $0.isHexDigit }) else { return nil }
        return value.uppercased()
    }
}

private final class BonjourBrowseState: @unchecked Sendable {
    private let lock = NSLock()
    private var identifiers = Set<String>()

    func insert(_ identifier: String) {
        lock.lock(); defer { lock.unlock() }
        identifiers.insert(identifier)
    }

    var values: [String] {
        lock.lock(); defer { lock.unlock() }
        return identifiers.sorted()
    }
}
