import CommonCrypto
import CryptoKit
import Foundation
import ReachCore

/// FRBK01 is shared with the other platforms. Only local identity and paired
/// device metadata enter this envelope. Never encode a DeviceBook directly.
enum IdentityRecovery {
    private static let magic = Data("FRBK01".utf8)
    private static let format = "foldreach-recovery-1"
    private static let headerSize = 6 + 16 + 12
    static let limit = 1_048_576 + headerSize + 16

    private struct Snapshot: Codable {
        let format: String
        let seed: Data
        let peers: [Entry]
    }

    private struct Entry: Codable {
        let key: Data
        let route: Address?
        let name: String?
        let group: String?
    }

    private struct Address: Codable {
        let kind: String
        let address: String
        init(_ route: Route) {
            kind = if case .lan = route { "lan" } else { "mesh" }
            address = route.address
        }

        func route() throws -> Route {
            guard kind == "lan" || kind == "mesh" else { throw ReachError.invalid }
            let route: Route = kind == "lan" ? .lan(address) : .mesh(address)
            guard route.valid else { throw ReachError.invalid }
            return route
        }
    }

    static func valid(_ phrase: String) -> Bool {
        phrase.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count >= 12 && phrase.utf16.count <= 256
    }

    private static func key(_ phrase: String, salt: Data) throws -> SymmetricKey {
        guard valid(phrase), salt.count == 16 else { throw ReachError.invalid }
        var output = [UInt8](repeating: 0, count: 32)
        defer { _ = output.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        let result = phrase.withCString { password in
            salt.withUnsafeBytes { bytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, phrase.utf8.count,
                                      bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                                      CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000, &output, 32)
            }
        }
        guard result == kCCSuccess else { throw ReachError.storage }
        return SymmetricKey(data: output)
    }

    static func seal(book: DeviceBook, passphrase: String) throws -> Data {
        let peers = book.peers.map { peer in
            let profile = book.profiles[peer.key]
            return Entry(key: peer.key, route: peer.route.map(Address.init), name: profile?.name, group: profile?.group)
        }
        let snapshot = Snapshot(format: format, seed: book.identity.key.rawRepresentation, peers: peers)
        var clear = try JSONEncoder().encode(snapshot)
        defer { clear.resetBytes(in: 0..<clear.count) }
        guard clear.count <= limit - headerSize - 16 else { throw ReachError.storage }
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let nonce = AES.GCM.Nonce()
        let header = magic + salt + Data(nonce)
        let sealed = try AES.GCM.seal(clear, using: key(passphrase, salt: salt), nonce: nonce, authenticating: header)
        return header + sealed.ciphertext + sealed.tag
    }

    static func decrypt(_ data: Data, _ passphrase: String) throws -> (Identity, [Peer], [Data: DeviceProfile]) {
        guard (headerSize + 17...limit).contains(data.count), data.starts(with: magic) else { throw ReachError.invalid }
        let header = data.prefix(headerSize)
        let salt = Data(header.dropFirst(magic.count).prefix(16))
        let box = try AES.GCM.SealedBox(combined: data.dropFirst(magic.count + 16))
        var clear = try AES.GCM.open(box, using: key(passphrase, salt: salt), authenticating: header)
        defer { clear.resetBytes(in: 0..<clear.count) }
        guard let root = try JSONSerialization.jsonObject(with: clear) as? [String: Any],
              Set(root.keys) == ["format", "seed", "peers"], let entries = root["peers"] as? [[String: Any]],
              entries.allSatisfy({ Set($0.keys).isSubset(of: ["key", "route", "name", "group"]) })
        else { throw ReachError.invalid }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: clear)
        guard snapshot.format == format, snapshot.seed.count == 32 else { throw ReachError.invalid }
        let identity = try Identity(raw: snapshot.seed)
        var profiles = [Data: DeviceProfile]()
        let peers = try snapshot.peers.map { entry in
            let profile = DeviceProfile(name: entry.name ?? "", group: entry.group ?? "")
            guard profile.valid, entry.key.count == 32 else { throw ReachError.invalid }
            if !profile.name.isEmpty || !profile.group.isEmpty { profiles[entry.key] = profile }
            return Peer(key: entry.key, route: try entry.route?.route())
        }
        return (identity, peers, profiles)
    }
}
