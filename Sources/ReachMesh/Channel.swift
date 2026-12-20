import CryptoKit
import Foundation
import ReachCore

public enum Signal: Codable, Sendable, Equatable {
    case request(Data?, Access, supportsResume: Bool? = nil, supportsLogin: Bool? = nil,
                 extras: [String]? = nil, resumeOnly: Bool? = nil)
    case resume(Access)
    case verify, confirm, decline
    case grant(Access, ICE? = nil, extras: [String]? = nil)
    case systemLogin(ICE?), locked
    case offer(String, Int, Int)
    case answer(String)
}

/// Bind the device keys and fresh ephemeral keys to both directional traffic keys.
struct Cipher: Sendable {
    private let tx: SymmetricKey
    private let rx: SymmetricKey
    let code: String

    init(local: Identity, remote: Data, ephemeral: Identity, other: Data, host: Bool) throws {
        guard remote.count == 32, other.count == 32, local.publicKey != remote else { throw ReachError.invalid }
        let devices = try local.key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: remote))
        let exchange = try ephemeral.key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: other))
        let transcript = host ? local.publicKey + remote + ephemeral.publicKey + other
                              : remote + local.publicKey + other + ephemeral.publicKey
        let salt = SHA256.hash(data: Data("foldreach/v1".utf8) + transcript)
        let material = SymmetricKey(data: devices.withUnsafeBytes { Data($0) } + exchange.withUnsafeBytes { Data($0) })
        func derive(_ label: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: Data(salt), info: Data(label.utf8), outputByteCount: 32)
        }
        tx = derive(host ? "host" : "viewer")
        rx = derive(host ? "viewer" : "host")
        code = derive("verify").withUnsafeBytes { $0.prefix(4).map { String(format: "%02X", $0) }.joined() }
    }

    func seal(_ message: Signal, index: UInt64) throws -> Data {
        let aad = withUnsafeBytes(of: index.bigEndian) { Data($0) }
        let box = try AES.GCM.seal(JSONEncoder().encode(message), using: tx, authenticating: aad)
        guard let data = box.combined else { throw ReachError.invalid }
        return data
    }

    func open(_ packet: Data, index: UInt64) throws -> Signal {
        let aad = withUnsafeBytes(of: index.bigEndian) { Data($0) }
        let data = try AES.GCM.open(.init(combined: packet), using: rx, authenticating: aad)
        return try JSONDecoder().decode(Signal.self, from: data)
    }
}

/// Only the host receives these accounts from the coordinator.
public struct Accounts: Sendable {
    public let host: ICE
    public let viewer: ICE
    let policy: Access?
}

/// The signaling socket ends after a single offer and answer. Media has its own transport.
public actor Channel {
    public nonisolated let key: Data
    public nonisolated let code: String
    public nonisolated let mode: Access
    public nonisolated let automatic: Access?
    /// Negotiated capability, not an authorization. Only meaningful on an authenticated control resume.
    public nonisolated let supportsLogin: Bool
    public nonisolated let extras: Set<String>
    public nonisolated let accounts: Accounts?
    public nonisolated let mesh: Bool
    private let cipher: Cipher
    private let wire: Wire
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    init(_ wire: Wire, key: Data, cipher: Cipher, mode: Access, accounts: Accounts?,
         mesh: Bool, automatic: Access? = nil, supportsLogin: Bool = false, extras: Set<String> = [], sent: UInt64 = 0, received: UInt64 = 0) {
        self.wire = wire
        self.key = key
        code = cipher.code
        self.cipher = cipher
        self.mode = mode
        self.accounts = accounts
        self.extras = extras
        self.mesh = mesh
        self.automatic = automatic
        self.supportsLogin = supportsLogin && mode == .control && automatic == .control
        self.sent = sent
        self.received = received
    }

    public nonisolated func close() { wire.close() }

    public func send(_ message: Signal) async throws {
        let packet = try cipher.seal(message, index: sent)
        sent += 1
        try await wire.write(packet)
    }

    public func receive() async throws -> Signal {
        let index = received
        received += 1
        let message = try cipher.open(await wire.read(), index: index)
        if message == .decline { throw ReachError.declined }
        return message
    }
}
