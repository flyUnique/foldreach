import CryptoKit
import Foundation
import ReachCore
import ReachStorage
import Testing

private struct LegacyContents: Codable {
    var peers: [Peer]
    var grants: [Data: HostGrant]
    var paused: Bool
    var profiles: [Data: DeviceProfile]?
    var history: [ConnectionRecord]?
    var pristine: Bool?
}

private struct LegacyRecord: Codable {
    let version: Int
    let privateKey: Data
    let sealedBook: Data
}

private func writeLegacyBook(_ identity: Identity, peer: Peer, to folder: URL) throws -> Data {
    let context = Data("foldreach/device-book/v2".utf8)
    let contents = LegacyContents(peers: [peer], grants: [:], paused: false,
                                  profiles: [:], history: [], pristine: false)
    let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: identity.key.rawRepresentation),
                                     salt: identity.publicKey, info: context, outputByteCount: 32)
    let sealed = try AES.GCM.seal(JSONEncoder().encode(contents), using: key, authenticating: context)
    let record = LegacyRecord(version: 2, privateKey: identity.key.rawRepresentation,
                              sealedBook: try #require(sealed.combined))
    let data = try JSONEncoder().encode(record)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try data.write(to: folder.appending(path: "devices-v2.json"), options: .atomic)
    return data
}

@Test func legacyJSONAutomaticallyMigratesAndCanBeRolledBack() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let identity = Identity()
    let peer = Peer(key: Identity().publicKey, route: .lan("10.0.0.8"))
    let legacy = try writeLegacyBook(identity, peer: peer, to: folder)
    let store = DeviceStore(folder: folder)

    let migrated = try await store.load()
    #expect(migrated.identity.publicKey == identity.publicKey)
    #expect(migrated.peers == [peer])
    #expect(FileManager.default.fileExists(atPath: folder.appending(path: "devices.db").path))
    #expect(try Data(contentsOf: folder.appending(path: "devices-v2.json")) == legacy)

    let rolledBack = try await store.rollbackToLegacy()
    #expect(rolledBack.identity.publicKey == identity.publicKey)
    #expect(rolledBack.peers == [peer])
    #expect(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        .contains(where: { $0.lastPathComponent.hasPrefix("prior-") && $0.pathExtension == "db" }))
}

@Test func independentStoresSerializeConcurrentWrites() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let first = DeviceStore(folder: folder)
    _ = try await first.load()
    let peers = (0..<12).map { _ in Peer(key: Identity().publicKey, route: .lan("10.0.0.9")) }
    try await withThrowingTaskGroup(of: Void.self) { group in
        for peer in peers {
            group.addTask {
                try await DeviceStore(folder: folder).remember(peer)
            }
        }
        try await group.waitForAll()
    }
    let book = try await DeviceStore(folder: folder).load()
    #expect(book.peers.count == peers.count)
    #expect(Set(book.peers.map(\.key)) == Set(peers.map(\.key)))
}

@Test func nativeHostsSurviveRestartAndKeepOneRecentRecordPerEndpoint() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DeviceStore(folder: folder)
    _ = try await store.load()
    let rdp = try NativeRemoteEndpoint(kind: .rdp, host: "10.77.9.151")
    let vnc = try NativeRemoteEndpoint(kind: .vnc, host: "192.168.1.20", port: 5901)
    #expect(NativeHostRecord(endpoint: rdp).valid)
    #expect(NativeHostRecord(endpoint: vnc).valid)

    try await store.rememberNativeHost(rdp)
    let first = try await store.load()
    #expect(first.nativeHosts.map(\.endpoint) == [rdp])
    #expect(first.peers.isEmpty && first.grants.isEmpty)

    try await store.rememberNativeHost(vnc)
    try await store.rememberNativeHost(rdp)
    let restarted = try await DeviceStore(folder: folder).load()
    #expect(restarted.nativeHosts.map(\.endpoint) == [rdp, vnc])
    #expect(Set(restarted.nativeHosts.map(\.id)).count == 2)

    try await store.removeNativeHost(NativeHostRecord(endpoint: vnc).id)
    #expect(try await store.load().nativeHosts.map(\.endpoint) == [rdp])
}

@Test func damagedDatabaseIsPreservedAndDoesNotFallBackToLegacyAuthorization() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let identity = Identity()
    let peer = Peer(key: Identity().publicKey, route: .lan("10.0.0.10"))
    _ = try writeLegacyBook(identity, peer: peer, to: folder)
    let store = DeviceStore(folder: folder)
    _ = try await store.load()
    let database = folder.appending(path: "devices.db")
    try Data([0x80, 0x91, 0xa0]).write(to: database)

    await #expect(throws: (any Error).self) { try await store.load() }
    let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    #expect(entries.contains { $0.lastPathComponent.hasPrefix("devices-corrupt-") && $0.pathExtension == "db" })
    #expect(!FileManager.default.fileExists(atPath: database.path))
}
