import Foundation
import Testing
import ReachCore
import ReachStorage

private let lan = Route.lan("10.0.0.3")
private let service = Route.mesh("desk.example.org")

@Test func durableGrantIsDirectionalAndRevocable() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DeviceStore(folder: folder)
    let viewer = Identity(), third = Identity()
    let peer = Peer(key: viewer.publicKey, route: .lan("10.0.0.4"))
    try await store.remember(peer)
    try await store.remember(Peer(key: third.publicKey, route: nil))
    let before = try await store.load()
    #expect(before.grants.isEmpty)
    try await store.authorize(viewer.publicKey, access: .control, route: lan)
    let restored = try await DeviceStore(folder: folder).load()
    let grant = try #require(restored.grants[viewer.publicKey])
    #expect(grant.route == lan)
    #expect(grant.access == .control)
    #expect(grant.limit(.view) == .view)
    #expect(grant.limit(.control) == .control)
    #expect(restored.grants[third.publicKey] == nil)
    #expect(restored.peers.contains(peer))
    try await store.pauseHosting(true)
    #expect(try await DeviceStore(folder: folder).load().paused)
    try await store.pauseHosting(false)
    try await store.authorize(viewer.publicKey, access: .view, route: lan)
    #expect(try await store.load().grants[viewer.publicKey]?.limit(.control) == .view)
    try await store.revoke(viewer.publicKey)
    let revoked = try await store.load()
    #expect(revoked.peers.contains(peer))
    #expect(revoked.grants.isEmpty)
    try await store.authorize(viewer.publicKey, access: .view, route: lan)
    try await store.remove(viewer.publicKey)
    #expect(try await store.load().grants.isEmpty)
    await #expect(throws: ReachError.unauthorized) {
        try await store.authorize(viewer.publicKey, access: .control, route: lan)
    }
}

@Test func oldDeviceBookRequiresExplicitPermission() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let computer = Identity(), viewer = Identity()
    let original = try JSONSerialization.data(withJSONObject: [
        "version": 1, "privateKey": computer.key.rawRepresentation.base64EncodedString(),
        "peers": [["key": viewer.publicKey.base64EncodedString()]]
    ])
    let prior = folder.appending(path: "devices-v1.json")
    try original.write(to: prior)
    let store = DeviceStore(folder: folder)
    let migrated = try await store.load()
    #expect(migrated.identity.publicKey == computer.publicKey)
    #expect(migrated.peers.map(\.key) == [viewer.publicKey])
    #expect(migrated.grants.isEmpty)
    try await store.authorize(viewer.publicKey, access: .view, route: lan)
    #expect(try await DeviceStore(folder: folder).load().grants[viewer.publicKey]?.access == .view)
    #expect(try Data(contentsOf: prior) == original)
}

@Test func scopedCredentialSurvivesRestartWithoutStoringServiceSecret() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DeviceStore(folder: folder)
    let host = try await store.load().identity
    let viewer = Identity()
    let token = UUID().uuidString
    try await store.remember(Peer(key: viewer.publicKey, route: nil))
    await #expect(throws: ReachError.invalid) {
        try await store.authorize(viewer.publicKey, access: .control, route: service)
    }
    try await store.authorize(viewer.publicKey, access: .control, route: service, token: token)
    let grant = try #require(try await DeviceStore(folder: folder).load().grants[viewer.publicKey])
    let credential = try #require(grant.registration)
    let id = try viewer.pairID(with: host.publicKey, hosting: false)
    #expect(id == credential.room)
    #expect(try host.pairID(with: viewer.publicKey, hosting: true) == id)
    #expect(try host.pairID(with: viewer.publicKey, hosting: false) != id)
    #expect(credential.proof != token)
    let file = try Data(contentsOf: folder.appending(path: "devices-v2.json"))
    #expect(file.range(of: Data(token.utf8)) == nil)
    #expect(file.range(of: Data(credential.proof.utf8)) == nil)
    try await store.authorize(viewer.publicKey, access: .view, route: service)
    let reduced = try await store.load()
    #expect(reduced.grants[viewer.publicKey]?.registration == credential)
    await #expect(throws: ReachError.invalid) {
        try await store.authorize(viewer.publicKey, access: .view, route: .mesh("other.example.org"))
    }
    try await store.revoke(viewer.publicKey)
    await #expect(throws: ReachError.invalid) {
        try await store.authorize(viewer.publicKey, access: .view, route: service)
    }
}

@Test func corruptedGrantCannotFallBackToOldBook() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DeviceStore(folder: folder)
    let peer = Peer(key: Identity().publicKey, route: nil)
    try await store.remember(peer)
    try await store.authorize(peer.key, access: .view, route: lan)
    let file = folder.appending(path: "devices-v2.json")
    var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    json["privateKey"] = Identity().key.rawRepresentation.base64EncodedString()
    let changed = try JSONSerialization.data(withJSONObject: json)
    try changed.write(to: file)
    await #expect(throws: (any Error).self) { try await DeviceStore(folder: folder).load() }
    #expect(try Data(contentsOf: file) == changed)
}

@Test func controllerCanBecomeTheOtherHostWithoutPairingAgain() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DeviceStore(folder: folder)
    let controller = Peer(key: Identity().publicKey, route: nil)
    try await store.remember(controller)
    try await store.authorize(controller.key, access: .view, route: lan)
    let original = try await store.load()
    try await store.route(controller.key, to: service)
    let updated = try await DeviceStore(folder: folder).load()
    #expect(updated.peers == [Peer(key: controller.key, route: service)])
    #expect(updated.grants == original.grants)
    #expect(updated.grants[controller.key]?.limit(.control) == .view)
}

@Test func changingTheConnectionRouteKeepsThePinnedKeyAndInboundPolicy() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DeviceStore(folder: folder)
    let host = Identity()
    let unknown = Identity()
    let first = Peer(key: host.publicKey, route: lan)
    try await store.remember(first)
    try await store.authorize(first.key, access: .view, route: lan)
    let original = try await store.load()
    try await store.route(first.key, to: service)
    let updated = try await DeviceStore(folder: folder).load()
    #expect(updated.peers == [Peer(key: first.key, route: service)])
    #expect(updated.grants == original.grants)
    await #expect(throws: ReachError.unauthorized) {
        try await store.route(unknown.publicKey, to: service)
    }
    await #expect(throws: ReachError.invalid) {
        try await store.route(first.key, to: .mesh("bad:46173"))
    }
    #expect(try await store.load().peers == updated.peers)
}
