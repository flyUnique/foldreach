import Foundation
import ReachCore

/// A native remote-desktop host opened from this device.
///
/// Native hosts do not have a Foldreach public key and never grant Foldreach
/// access. The record only keeps the private-LAN endpoint and its last launch
/// time so the user can find the host again after restarting the app.
public struct NativeHostRecord: Codable, Equatable, Sendable, Identifiable {
    /// The private-LAN endpoint used by the native client.
    public let endpoint: NativeRemoteEndpoint

    /// The most recent time the native client was opened for this endpoint.
    public let lastConnected: Date

    /// Stable local identifier for the protocol, address and port tuple.
    public var id: String {
        "\(endpoint.kind.rawValue):\(endpoint.host):\(endpoint.port)"
    }

    /// Creates a local connection-history record without storing credentials.
    public init(endpoint: NativeRemoteEndpoint, lastConnected: Date = Date()) {
        self.endpoint = endpoint
        self.lastConnected = lastConnected
    }

    /// Indicates whether the endpoint and timestamp still satisfy storage bounds.
    public var valid: Bool {
        lastConnected.timeIntervalSinceReferenceDate.isFinite &&
            (try? NativeRemoteEndpoint(kind: endpoint.kind, host: endpoint.host, port: endpoint.port)) == endpoint
    }
}
