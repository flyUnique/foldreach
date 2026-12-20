import Foundation

/// A system remote-desktop protocol endpoint selected by the local user.
///
/// This value never contains an account, password, certificate, or private route.
/// It accepts only private IPv4 LAN addresses so a platform launcher cannot be
/// turned into an arbitrary TCP proxy.
public struct NativeRemoteEndpoint: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case rdp
        case vnc
        case screenSharing

        public var defaultPort: UInt16 {
            switch self {
            case .rdp: 3389
            case .vnc, .screenSharing: 5900
            }
        }
    }

    public let kind: Kind
    public let host: String
    public let port: UInt16

    /// Creates a bounded endpoint or throws `ReachError.invalid`.
    public init(kind: Kind, host: String, port: UInt16? = nil) throws {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              parts.allSatisfy({ part in
                  guard let value = UInt8(part), String(value) == String(part) else { return false }
                  return true
              }) else { throw ReachError.invalid }
        let bytes = parts.compactMap { UInt8($0) }
        let privateAddress = bytes[0] == 10 ||
            (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168) ||
            (bytes[0] == 100 && (64...127).contains(bytes[1]))
        guard privateAddress else { throw ReachError.invalid }
        let selectedPort = port ?? kind.defaultPort
        guard selectedPort > 0 else { throw ReachError.invalid }
        self.kind = kind
        self.host = host
        self.port = selectedPort
    }

    /// A Microsoft Remote Desktop URI with no embedded credentials.
    public var rdpURI: String {
        "rdp://full%20address=s%3A\(host)%3A\(port)"
    }

    /// A VNC URI suitable for the macOS Screen Sharing handler.
    public var vncURI: String {
        "vnc://\(host):\(port)"
    }
}
