import Foundation
import ReachCore

/// Local display metadata is keyed by the full verified public key. It never
/// replaces the cryptographic peer or changes either direction of access.
public struct DeviceProfile: Codable, Equatable, Sendable {
    public let name: String
    public let group: String
    public let mac: String?

    public init(name: String, group: String, mac: String? = nil) {
        let address = mac?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.mac = address == "" ? nil : address
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.group = group.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var valid: Bool {
        (mac.map { (try? WakePacket($0)) != nil } ?? true) && name.utf16.count <= 40 && group.utf16.count <= 24 &&
            [name, group].allSatisfy { value in
                !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) ||
                    CharacterSet.newlines.contains($0) }
            }
    }
}

/// Minimal local history of successful desktops. Excludes inputs, transferred
/// names and content, tokens, SDP and login attempts.
public struct ConnectionRecord: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let key: Data
    public let started: Date
    public let access: Access
    public let hosting: Bool
    public let automatic: Bool

    public init(key: Data, access: Access, hosting: Bool, automatic: Bool) {
        id = UUID()
        self.key = key
        started = Date()
        self.access = access
        self.hosting = hosting
        self.automatic = automatic
    }
}
