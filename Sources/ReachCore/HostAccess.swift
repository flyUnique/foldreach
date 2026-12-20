import CryptoKit
import Foundation

extension Identity {
    /// Opaque rendezvous name shared by exactly one host/viewer direction.
    /// This is a routing hint, never a substitute for fresh handshake authentication.
    public func pairID(with peer: Data, hosting: Bool) throws -> String {
        guard peer.count == 32, publicKey != peer else { throw ReachError.invalid }
        let remote = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)
        let shared = try key.sharedSecretFromKeyAgreement(with: remote)
        let parties = hosting ? publicKey + peer : peer + publicKey
        let id = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: Data("foldreach/online/v2".utf8),
            sharedInfo: parties, outputByteCount: 32
        )
        return id.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
    }
}

/// A coordinator credential scoped to one directional pair. Save only this proof,
/// never the administrator's host token. Never print or display the proof.
public struct Registration: Codable, Equatable, Sendable {
    public let room: String
    public let proof: String

    public init(host: Identity, viewer: Data, token: String) throws {
        guard (32...128).contains(token.utf8.count), token.utf8.allSatisfy({ $0 < 128 }) else {
            throw ReachError.invalid
        }
        room = try host.pairID(with: viewer, hosting: true)
        let context = Data(("foldreach/online/v2/" + room).utf8)
        let key = SymmetricKey(data: Data(token.utf8))
        proof = HMAC<SHA256>.authenticationCode(for: context, using: key)
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// Long-lived local consent for a single viewer key. A view request can never
/// become control, and control requests are capped at the stored permission.
public struct HostGrant: Codable, Equatable, Sendable {
    public let access: Access
    public let route: Route
    // Legacy readers require "registration" on every mesh grant. Keeping the
    // managed proof separate makes old versions fail closed rather than register
    // the same pair without policy enforcement.
    private let localRegistration: Registration?
    private let managedRegistration: Registration?
    public var registration: Registration? { isManaged ? managedRegistration : localRegistration }
    public var hasConsistentOptions: Bool {
        guard access == .control || (lockScreen != true && displaySwitch != true && systemAudio != true) else {
            return false
        }
        return isManaged ? localRegistration == nil && managedRegistration != nil : managedRegistration == nil
    }
    private enum CodingKeys: String, CodingKey {
        case access, route, interface, lockScreen, managed, displaySwitch, systemAudio, managedRegistration
        case localRegistration = "registration"
    }
    public let interface: String?
    // Missing in 0.2 records. Only an explicit grant to a controller can enable it.
    private let lockScreen: Bool?
    private let managed: Bool?
    private let displaySwitch: Bool?
    private let systemAudio: Bool?

    /// An absent field in an older device book never opts a device in.
    public var isManaged: Bool { managed == true }
    public var allowsDisplay: Bool { access == .control && displaySwitch == true }
    public var allowsAudio: Bool { access == .control && systemAudio == true }
    public var allowsLogin: Bool { access == .control && lockScreen == true }

    public init(access: Access, route: Route, registration: Registration? = nil,
                interface: String? = nil, allowsLogin: Bool = false, managed: Bool = false,
                allowsDisplay: Bool = false, allowsAudio: Bool = false) {
        self.access = access
        self.route = route
        localRegistration = managed ? nil : registration
        managedRegistration = managed ? registration : nil
        self.interface = interface
        self.managed = managed ? true : nil
        displaySwitch = access == .control && allowsDisplay ? true : nil
        systemAudio = access == .control && allowsAudio ? true : nil
        lockScreen = access == .control && allowsLogin ? true : nil
    }

    public func limit(_ request: Access) -> Access {
        access == .control && request == .control ? .control : .view
    }
}
