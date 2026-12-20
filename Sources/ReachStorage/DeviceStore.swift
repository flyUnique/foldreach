import CryptoKit
import Darwin
import Foundation
import ReachCore

/// Complete snapshot of local preferences. Outbound peers confer no inbound access.
public struct DeviceBook: Sendable {
    public let identity: Identity
    public fileprivate(set) var peers: [Peer]
    public fileprivate(set) var grants: [Data: HostGrant]
    public fileprivate(set) var paused: Bool
    public fileprivate(set) var profiles = [Data: DeviceProfile]()
    public fileprivate(set) var history = [ConnectionRecord]()
    public fileprivate(set) var pristine = false
}

/// Keeps identity, peers and local grants consistent across restarts. A v1 record
/// is imported without grants. Unknown versions and unreadable files fail closed.
public actor DeviceStore {
    private struct Legacy: Decodable {
        let version: Int
        let privateKey: Data
        let peers: [Peer]
    }

    private struct Record: Codable {
        let version: Int
        let privateKey: Data
        let sealedBook: Data
    }

    private struct Contents: Codable {
        var peers: [Peer]
        var grants: [Data: HostGrant]
        var paused: Bool
        var profiles: [Data: DeviceProfile]?
        var history: [ConnectionRecord]?
        var pristine: Bool?
    }

    public static let historyLimit = 100
    private let folder: URL
    private var recovery: URL { folder.appending(path: "recovery-v1.frbk") }
    private var file: URL { folder.appending(path: "devices-v2.json") }
    private let context = Data("foldreach/device-book/v2".utf8)

    public init(folder: URL = URL.applicationSupportDirectory.appending(path: "Foldreach")) {
        self.folder = folder
    }

    public func load() throws -> DeviceBook {
        try withLock {
            if FileManager.default.fileExists(atPath: file.path) { return try read() }
            // Never silently mint a new identity over a recoverable missing book.
            guard !hasBackup else { throw ReachError.storage }
            let prior = folder.appending(path: "devices-v1.json")
            let book: DeviceBook
            if FileManager.default.fileExists(atPath: prior.path) {
                let old = try JSONDecoder().decode(Legacy.self, from: protectedData(prior))
                guard old.version == 1 else { throw ReachError.storage }
                book = DeviceBook(identity: try Identity(raw: old.privateKey), peers: old.peers, grants: [:], paused: false)
            } else {
                book = DeviceBook(identity: Identity(), peers: [], grants: [:], paused: false, pristine: true)
            }
            try write(book)
            return book
        }
    }

    /// Records a successful connection without making any authorization decision.
    public func remember(_ peer: Peer) throws {
        try update(whileActive: true) { book in
            guard peer.key.count == 32, peer.key != book.identity.publicKey, peer.route?.valid != false else {
                throw ReachError.invalid
            }
            let previous = book.peers.first { $0.key == peer.key }
            book.peers.removeAll { $0.key == peer.key }
            book.peers.insert(Peer(key: peer.key, route: peer.route ?? previous?.route), at: 0)
        }
    }

    /// Change only the address used for outbound connections. Never replace a
    /// pinned key, recreate a removed peer or grant access in the other direction.
    public func route(_ key: Data, to route: Route) throws {
        try update { book in
            guard route.valid else { throw ReachError.invalid }
            guard let index = book.peers.firstIndex(where: { $0.key == key }) else { throw ReachError.unauthorized }
            book.peers[index] = Peer(key: key, route: route)
        }
    }

    /// Only a local, explicit grant may create or replace this inbound permission.
    /// First pairing and its grant can be committed in a single atomic operation.
    public func authorize(_ key: Data, access: Access, route: Route, token: String? = nil,
                          interface: String? = nil, firstPairing: Bool = false, allowsLogin: Bool = false,
                          managed: Bool = false, allowsDisplay: Bool = false, allowsAudio: Bool = false,
                          replacingManaged: Bool = false) throws {
        try update(whileActive: true) { book in
            if let previous = book.grants[key], previous.isManaged,
               (!managed || previous.route != route), !replacingManaged {
                throw ReachError.unauthorized
            }
            guard route.valid, key.count == 32, key != book.identity.publicKey,
                  !(allowsLogin || allowsDisplay || allowsAudio) || access == .control else { throw ReachError.invalid }
            if !book.peers.contains(where: { $0.key == key }) {
                guard firstPairing else { throw ReachError.unauthorized }
                book.peers.insert(Peer(key: key, route: nil), at: 0)
            }
            let registration: Registration?
            switch route {
            case .lan:
                guard !managed else { throw ReachError.invalid }
                registration = nil
            case .mesh:
                if let token, !token.isEmpty {
                    registration = try Registration(host: book.identity, viewer: key, token: token)
                } else if let saved = book.grants[key], saved.route == route, let credential = saved.registration {
                    registration = credential
                } else {
                    throw ReachError.invalid
                }
            }
            book.grants[key] = HostGrant(access: access, route: route, registration: registration,
                                         interface: interface, allowsLogin: allowsLogin, managed: managed,
                                         allowsDisplay: allowsDisplay, allowsAudio: allowsAudio)
        }
    }

    /// Update credentials for this server only, without changing any peer's permission.
    public func renew(server: String, token: String) throws {
        try update { book in
            for (key, grant) in book.grants where grant.route == .mesh(server) {
                let proof = try Registration(host: book.identity, viewer: key, token: token)
                book.grants[key] = HostGrant(access: grant.access, route: grant.route, registration: proof,
                                             allowsLogin: grant.allowsLogin, managed: grant.isManaged,
                                             allowsDisplay: grant.allowsDisplay, allowsAudio: grant.allowsAudio)
            }
        }
    }

    public func setProfile(_ key: Data, profile: DeviceProfile) throws {
        try update { book in
            guard profile.valid, book.peers.contains(where: { $0.key == key }) else { throw ReachError.invalid }
            book.profiles[key] = profile.name.isEmpty && profile.group.isEmpty && profile.mac == nil ? nil : profile
        }
    }

    /// Existing peers only. A stale session cannot recreate a removed key.
    public func record(_ record: ConnectionRecord) throws {
        try update(whileActive: true) { book in
            guard let index = book.peers.firstIndex(where: { $0.key == record.key }) else {
                throw ReachError.unauthorized
            }
            if record.hosting && record.automatic {
                guard !book.paused, let grant = book.grants[record.key],
                      grant.limit(record.access) == record.access else { throw ReachError.unauthorized }
            }
            let peer = book.peers.remove(at: index)
            book.peers.insert(peer, at: 0)
            book.history = [record] + book.history.prefix(Self.historyLimit - 1)
        }
    }

    public func clearHistory() throws {
        try update { $0.history.removeAll() }
    }

    public func pauseHosting(_ paused: Bool) throws {
        try update { $0.paused = paused }
    }

    public func revoke(_ key: Data) throws {
        try update { $0.grants[key] = nil }
    }

    public func remove(_ key: Data) throws {
        try update { book in
            book.grants[key] = nil
            book.peers.removeAll { $0.key == key }
            book.profiles[key] = nil
            book.history.removeAll { $0.key == key }
        }
    }

    private func update(whileActive: Bool = false, _ edit: (inout DeviceBook) throws -> Void) throws {
        if whileActive { try Task.checkCancellation() }
        if !FileManager.default.fileExists(atPath: file.path) { _ = try load() }
        try withLock {
            var book = try read()
            try edit(&book)
            book.pristine = false
            if whileActive { try Task.checkCancellation() }
            try write(book)
        }
    }

    private func withLock<T>(_ work: () throws -> T) throws -> T {
        let manager = FileManager.default
        if !manager.fileExists(atPath: folder.path) {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw ReachError.storage }
        defer { close(directory) }
        guard flock(directory, LOCK_EX) == 0, fchmod(directory, 0o700) == 0 else { throw ReachError.storage }
        var url = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        return try work()
    }

    private func protectedData(_ url: URL) throws -> Data {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? Int, size <= 8 * 1024 * 1024 else { throw ReachError.storage }
        if attributes[.posixPermissions] as? Int != 0o600 {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        return try Data(contentsOf: url)
    }

    // Detect accidental changes and bind the book to its device. The private
    // directory is still the protection boundary against other local users.
    private func storageKey(_ identity: Identity) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: identity.key.rawRepresentation),
                               salt: identity.publicKey, info: context, outputByteCount: 32)
    }

    private func validate(_ book: DeviceBook) throws {
        let keys = Set(book.peers.map(\.key))
        guard keys.count == book.peers.count,
              book.profiles.allSatisfy({ keys.contains($0.key) && $0.value.valid }),
              book.history.count <= Self.historyLimit,
              Set(book.history.map(\.id)).count == book.history.count,
              book.history.allSatisfy({ keys.contains($0.key) && $0.started.timeIntervalSinceReferenceDate.isFinite }),
              book.peers.allSatisfy({ $0.key.count == 32 && $0.key != book.identity.publicKey && $0.route?.valid != false })
        else { throw ReachError.storage }
        for (key, grant) in book.grants {
            guard keys.contains(key), grant.route.valid, grant.hasConsistentOptions else { throw ReachError.storage }
            switch grant.route {
            case .lan:
                guard !grant.isManaged, grant.registration == nil else { throw ReachError.storage }
            case .mesh:
                let room = try book.identity.pairID(with: key, hosting: true)
                guard let registration = grant.registration, room == registration.room,
                      TransferOffer.isHex(registration.proof, length: 64) else { throw ReachError.storage }
            }
        }
    }

    private func read() throws -> DeviceBook {
        let record = try JSONDecoder().decode(Record.self, from: protectedData(file))
        guard record.version == 2 else { throw ReachError.storage }
        let identity = try Identity(raw: record.privateKey)
        let clear = try AES.GCM.open(.init(combined: record.sealedBook), using: storageKey(identity), authenticating: context)
        let contents = try JSONDecoder().decode(Contents.self, from: clear)
        let book = DeviceBook(identity: identity, peers: contents.peers, grants: contents.grants, paused: contents.paused,
                              profiles: contents.profiles ?? [:], history: contents.history ?? [], pristine: contents.pristine == true)
        try validate(book)
        return book
    }

    private func write(_ book: DeviceBook) throws {
        try validate(book)
        let contents = Contents(peers: book.peers, grants: book.grants, paused: book.paused,
                                profiles: book.profiles, history: book.history, pristine: book.pristine)
        let box = try AES.GCM.seal(JSONEncoder().encode(contents), using: storageKey(book.identity), authenticating: context)
        guard let sealed = box.combined else { throw ReachError.storage }
        let record = Record(version: 2, privateKey: book.identity.key.rawRepresentation, sealedBook: sealed)
        try atomicWrite(JSONEncoder().encode(record), to: file)
    }

    private func atomicWrite(_ data: Data, to destination: URL) throws {
        guard data.count <= 8 * 1024 * 1024 else { throw ReachError.storage }
        let temporary = folder.appending(path: UUID().uuidString)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ReachError.storage }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path, destination.path) == 0 else { throw ReachError.storage }
    }
}

extension DeviceStore {
    public var hasBackup: Bool { FileManager.default.fileExists(atPath: recovery.path) }

    public static func acceptsPassphrase(_ phrase: String) -> Bool { IdentityRecovery.valid(phrase) }

    /// Only explicit local action creates or refreshes this encrypted file.
    /// A refresh first authenticates the prior copy with the same passphrase.
    public func makeBackup(passphrase: String) throws {
        try withLock {
            let book = try read()
            if hasBackup {
                let previous = try backupBook(passphrase)
                guard previous.identity.publicKey == book.identity.publicKey else { throw ReachError.storage }
            }
            try atomicWrite(IdentityRecovery.seal(book: book, passphrase: passphrase), to: recovery)
        }
    }

    public static let maximumBackupSize = IdentityRecovery.limit

    /// An explicit export creates a portable FRBK01 file. It contains no
    /// inbound access, MAC address, history or service registration credentials.
    public func exportBackup(passphrase: String) throws -> Data {
        try withLock { try IdentityRecovery.seal(book: read(), passphrase: passphrase) }
    }

    /// Only an untouched, healthy, locally generated identity can be replaced.
    /// Re-read the record inside the lock to prevent concurrent pairing/import.
    public func importBackup(_ data: Data, passphrase: String, replacing expected: Data) throws -> DeviceBook {
        try withLock {
            let current = try read()
            guard current.pristine, current.identity.publicKey == expected,
                  current.peers.isEmpty, current.grants.isEmpty, current.history.isEmpty,
                  current.profiles.isEmpty, !hasBackup else { throw ReachError.unauthorized }
            let imported = try backupBook(passphrase, data: data)
            try write(imported)
            return imported
        }
    }

    private func backupBook(_ phrase: String, data: Data? = nil) throws -> DeviceBook {
        let (identity, peers, profiles) = try IdentityRecovery.decrypt(data ?? protectedData(recovery), phrase)
        let book = DeviceBook(identity: identity, peers: peers, grants: [:], paused: true, profiles: profiles)
        try validate(book)
        return book
    }

    /// Preserve damaged bytes under a separate name before replacing the active
    /// file. A recognizable foreign identity or unknown schema is never replaced.
    public func restoreBackup(passphrase: String) throws -> DeviceBook {
        try withLock {
            let restored = try backupBook(passphrase)
            if FileManager.default.fileExists(atPath: file.path) {
                let data = try protectedData(file)
                if let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    guard fields["version"] as? Int == 2 else { throw ReachError.storage }
                    if let encoded = fields["privateKey"] as? String, let raw = Data(base64Encoded: encoded),
                       let identity = try? Identity(raw: raw), identity.publicKey != restored.identity.publicKey {
                        throw ReachError.storage
                    }
                }
                let original = folder.appending(path: "prior-\(UUID().uuidString).json")
                guard link(file.path, original.path) == 0 else { throw ReachError.storage }
            }
            try write(restored)
            return restored
        }
    }

    /// Explicitly deleting a recovery copy requires its own passphrase. The
    /// primary identity must still be healthy and must match the snapshot.
    public func discardBackup(passphrase: String) throws {
        try withLock {
            let current = try read()
            let backup = try backupBook(passphrase)
            guard current.identity.publicKey == backup.identity.publicKey else { throw ReachError.storage }
            try FileManager.default.removeItem(at: recovery)
        }
    }
}

extension DeviceStore {
    /// Persist the highest signed macOS build independently of the recoverable
    /// device snapshot. Identity recovery cannot reset the replay barrier.
    public func pinUpdate(_ stamp: UpdateStamp) throws {
        try withLock {
            let url = folder.appending(path: "highest-macos-v1.json")
            _ = try stamp.newer(than: stamp)
            if FileManager.default.fileExists(atPath: url.path) {
                let existing = try protectedData(url)
                guard existing.count <= 1024 else { throw ReachError.storage }
                let prior = try JSONDecoder().decode(UpdateStamp.self, from: existing)
                guard try stamp.newer(than: prior) else { return }
            }
            try atomicWrite(JSONEncoder().encode(stamp), to: url)
        }
    }
}
