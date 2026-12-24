import CryptoKit
import Darwin
import Foundation
import ReachCore
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Complete snapshot of local preferences. Outbound peers confer no inbound access.
public struct DeviceBook: Sendable {
    public let identity: Identity
    public fileprivate(set) var peers: [Peer]
    public fileprivate(set) var grants: [Data: HostGrant]
    public fileprivate(set) var paused: Bool
    public fileprivate(set) var profiles = [Data: DeviceProfile]()
    public fileprivate(set) var history = [ConnectionRecord]()
    /// Last outbound desktop start per paired public key, independent of incoming grants.
    public fileprivate(set) var connectedHosts = [Data: Date]()
    /// Recently opened native LAN hosts. These records do not confer access.
    public fileprivate(set) var nativeHosts = [NativeHostRecord]()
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
        var connectedHosts: [Data: Date]?
        var nativeHosts: [NativeHostRecord]?
        var pristine: Bool?

        // Only older books lack the index. An empty saved index means the user removed the shortcuts.
        var outboundHosts: [Data: Date] {
            if let connectedHosts { return connectedHosts }
            let routed = Set(peers.filter { $0.route != nil }.map(\.key))
            let visits = (history ?? []).filter { !$0.hosting && routed.contains($0.key) }
            return Dictionary(visits.map { ($0.key, $0.started) }, uniquingKeysWith: max)
        }
    }

    public static let historyLimit = 100
    private let folder: URL
    private var recovery: URL { folder.appending(path: "recovery-v1.frbk") }
    private var file: URL { folder.appending(path: "devices.db") }
    private var legacyFile: URL { folder.appending(path: "devices-v2.json") }
    private let context = Data("foldreach/device-book/v2".utf8)

    public init(folder: URL = URL.applicationSupportDirectory.appending(path: "Foldreach")) {
        self.folder = folder
    }

    public func load() throws -> DeviceBook {
        try withLock {
            if FileManager.default.fileExists(atPath: file.path) {
                do { return try read() }
                catch {
                    try preserveDamagedDatabase()
                    throw error
                }
            }
            if FileManager.default.fileExists(atPath: legacyFile.path) {
                let book = try readLegacy()
                try writeDatabase(book)
                return book
            }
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
            try writeDatabase(book)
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

    /// Records a native LAN host after the user explicitly opens its client.
    /// This metadata never creates a Foldreach peer or an inbound grant.
    public func rememberNativeHost(_ endpoint: NativeRemoteEndpoint) throws {
        try update(whileActive: true) { book in
            guard let endpoint = try? NativeRemoteEndpoint(kind: endpoint.kind, host: endpoint.host, port: endpoint.port) else {
                throw ReachError.invalid
            }
            let now = Date()
            book.nativeHosts.removeAll { $0.endpoint == endpoint }
            book.nativeHosts.insert(NativeHostRecord(endpoint: endpoint, lastConnected: now), at: 0)
            if book.nativeHosts.count > Self.historyLimit {
                book.nativeHosts.removeLast(book.nativeHosts.count - Self.historyLimit)
            }
        }
    }

    /// Removes only the local native-host shortcut. It does not affect paired
    /// devices or any Foldreach authorization.
    public func removeNativeHost(_ id: String) throws {
        try update { book in
            book.nativeHosts.removeAll { $0.id == id }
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
            if !record.hosting, peer.route != nil {
                book.connectedHosts[peer.key] = max(record.started, book.connectedHosts[peer.key] ?? .distantPast)
                if book.connectedHosts.count > Self.historyLimit,
                   let oldest = book.connectedHosts.min(by: { $0.value < $1.value }) {
                    book.connectedHosts[oldest.key] = nil
                }
            }
            book.history = [record] + book.history.prefix(Self.historyLimit - 1)
        }
    }

    /// Removes only the local shortcut for a verified key. Pairing, history and grants remain intact.
    public func removeConnectedHost(_ key: Data) throws {
        try update { $0.connectedHosts[key] = nil }
    }

    public func clearHistory() throws {
        try update {
            $0.history.removeAll()
            $0.connectedHosts.removeAll()
        }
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
            book.connectedHosts[key] = nil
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
              book.connectedHosts.count <= Self.historyLimit,
              Set(book.connectedHosts.keys).isSubset(of: book.peers.filter { $0.route != nil }.map(\.key)),
              book.connectedHosts.values.allSatisfy({ $0.timeIntervalSinceReferenceDate.isFinite }),
              book.nativeHosts.count <= Self.historyLimit,
              Set(book.nativeHosts.map(\.id)).count == book.nativeHosts.count,
              book.nativeHosts.allSatisfy(\.valid),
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
        guard let db = openDatabase(create: false) else { throw ReachError.storage }
        defer { sqlite3_close(db) }
        let statement = try prepare(db, sql: "SELECT version, private_key, sealed_book FROM device_book WHERE id = 1")
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        guard step == SQLITE_ROW,
              let keyText = sqlite3_column_text(statement, 1),
              let sealedText = sqlite3_column_text(statement, 2),
              let privateKey = Data(base64Encoded: String(cString: keyText)),
              let sealed = Data(base64Encoded: String(cString: sealedText)) else { throw ReachError.storage }
        let version = Int(sqlite3_column_int(statement, 0))
        guard version == 3 else { throw ReachError.storage }
        let identity = try Identity(raw: privateKey)
        let clear = try AES.GCM.open(.init(combined: sealed), using: storageKey(identity), authenticating: context)
        let contents: Contents
        do {
            contents = try JSONDecoder().decode(Contents.self, from: clear)
        } catch {
            throw error
        }
        let book = DeviceBook(identity: identity, peers: contents.peers, grants: contents.grants, paused: contents.paused,
                              profiles: contents.profiles ?? [:], history: contents.history ?? [],
                              connectedHosts: contents.outboundHosts, nativeHosts: contents.nativeHosts ?? [],
                              pristine: contents.pristine == true)
        do {
            try validate(book)
        } catch {
            throw error
        }
        return book
    }

    private func readLegacy() throws -> DeviceBook {
        let record = try JSONDecoder().decode(Record.self, from: protectedData(legacyFile))
        guard record.version == 2 else { throw ReachError.storage }
        let identity = try Identity(raw: record.privateKey)
        let clear = try AES.GCM.open(.init(combined: record.sealedBook), using: storageKey(identity), authenticating: context)
        let contents = try JSONDecoder().decode(Contents.self, from: clear)
        let book = DeviceBook(identity: identity, peers: contents.peers, grants: contents.grants, paused: contents.paused,
                              profiles: contents.profiles ?? [:], history: contents.history ?? [],
                              connectedHosts: contents.outboundHosts, nativeHosts: contents.nativeHosts ?? [],
                              pristine: contents.pristine == true)
        try validate(book)
        return book
    }

    private func write(_ book: DeviceBook) throws {
        try writeDatabase(book)
    }

    private func writeDatabase(_ book: DeviceBook) throws {
        try validate(book)
        let contents = Contents(peers: book.peers, grants: book.grants, paused: book.paused,
                                profiles: book.profiles, history: book.history, connectedHosts: book.connectedHosts,
                                nativeHosts: book.nativeHosts, pristine: book.pristine)
        let encoded: Data
        encoded = try JSONEncoder().encode(contents)
        let box = try AES.GCM.seal(encoded, using: storageKey(book.identity), authenticating: context)
        guard let sealed = box.combined else { throw ReachError.storage }
        guard let db = openDatabase(create: true) else { throw ReachError.storage }
        defer { sqlite3_close(db) }
        try execute(db, sql: "BEGIN IMMEDIATE")
        do {
            let statement = try prepare(db, sql: "INSERT INTO device_book(id, version, private_key, sealed_book) VALUES(1, 3, ?, ?) ON CONFLICT(id) DO UPDATE SET version = excluded.version, private_key = excluded.private_key, sealed_book = excluded.sealed_book")
            defer { sqlite3_finalize(statement) }
            let key = book.identity.key.rawRepresentation.base64EncodedString()
            let payload = sealed.base64EncodedString()
            guard bindText(statement, index: 1, value: key), bindText(statement, index: 2, value: payload),
                  sqlite3_step(statement) == SQLITE_DONE else { throw ReachError.storage }
            try execute(db, sql: "COMMIT")
        } catch {
            try? execute(db, sql: "ROLLBACK")
            throw error
        }
    }

    private func openDatabase(create: Bool) -> OpaquePointer? {
        if FileManager.default.fileExists(atPath: file.path) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
        }
        var database: OpaquePointer?
        let flags = create ? (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) : SQLITE_OPEN_READONLY
        guard sqlite3_open_v2(file.path, &database, flags, nil) == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            return nil
        }
        sqlite3_busy_timeout(database, 2_000)
        if !create { return database }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        guard sqlite3_exec(database, "PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON; CREATE TABLE IF NOT EXISTS device_book (id INTEGER PRIMARY KEY CHECK(id = 1), version INTEGER NOT NULL, private_key TEXT NOT NULL, sealed_book TEXT NOT NULL); PRAGMA user_version = 1;", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(database)
            return nil
        }
        return database
    }

    private func prepare(_ database: OpaquePointer, sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ReachError.storage
        }
        return statement
    }

    private func execute(_ database: OpaquePointer, sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw ReachError.storage }
    }

    private func bindText(_ statement: OpaquePointer, index: Int32, value: String) -> Bool {
        value.withCString { sqlite3_bind_text(statement, index, $0, -1, sqliteTransient) == SQLITE_OK }
    }

    private func preserveDamagedDatabase() throws {
        let preserved = folder.appending(path: "devices-corrupt-\(UUID().uuidString).db")
        try FileManager.default.copyItem(at: file, to: preserved)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: preserved.path)
        try FileManager.default.removeItem(at: file)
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

    /// Explicitly rebuilds the active database from the preserved v2 JSON book.
    /// The current database is copied beside the folder before it is replaced.
    public func rollbackToLegacy() throws -> DeviceBook {
        try withLock {
            guard FileManager.default.fileExists(atPath: legacyFile.path) else { throw ReachError.storage }
            let restored = try readLegacy()
            if FileManager.default.fileExists(atPath: file.path) {
                let prior = folder.appending(path: "prior-\(UUID().uuidString).db")
                try FileManager.default.copyItem(at: file, to: prior)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: prior.path)
                try FileManager.default.removeItem(at: file)
            }
            try writeDatabase(restored)
            return restored
        }
    }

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
                  current.profiles.isEmpty, current.nativeHosts.isEmpty, !hasBackup else { throw ReachError.unauthorized }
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
                let original = folder.appending(path: "prior-\(UUID().uuidString).db")
                try FileManager.default.copyItem(at: file, to: original)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: original.path)
                if let current = try? read() {
                    guard current.identity.publicKey == restored.identity.publicKey else { throw ReachError.storage }
                } else {
                    try FileManager.default.removeItem(at: file)
                }
            }
            try writeDatabase(restored)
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
