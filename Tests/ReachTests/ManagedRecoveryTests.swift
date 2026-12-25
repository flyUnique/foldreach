import Foundation
import Testing
import ReachCore
import ReachStorage
@testable import ReachMesh
@testable import ReachWorkspace

@Test func oldGrantsNeverOptIntoOptionalAccess() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DeviceStore(folder: folder)
    let key = Identity().publicKey
    let server = "test.example.org"
    let legacy = Data(#"{"access":"control","route":{"lan":{"_0":"10.0.0.5"}}}"#.utf8)
    let grant = try JSONDecoder().decode(HostGrant.self, from: legacy)
    #expect(!grant.isManaged && !grant.allowsAudio && !grant.allowsDisplay)
    await #expect(throws: ReachError.invalid) {
        try await store.authorize(key, access: .control, route: .lan("10.0.0.1"), firstPairing: true, managed: true)
    }
    try await store.authorize(key, access: .control, route: .mesh(server), token: UUID().uuidString,
                              firstPairing: true, allowsLogin: true, managed: true, allowsDisplay: true, allowsAudio: true)
    try await store.renew(server: server, token: UUID().uuidString)
    let renewed = try #require(try await DeviceStore(folder: folder).load().grants[key])
    #expect(renewed.isManaged && renewed.allowsDisplay && renewed.allowsAudio && renewed.allowsLogin)
    try await store.authorize(key, access: .view, route: .mesh(server), managed: true)
    let limited = try #require(try await store.load().grants[key])
    #expect(limited.isManaged && !limited.allowsDisplay && !limited.allowsAudio && !limited.allowsLogin)
}

private func loopback() async throws -> (Wire, Wire) {
    let listener = try Listener(address: "127.0.0.1", port: 0)
    let port = try await listener.start()
    let client = try Wire("127.0.0.1", port: port)
    return try await (client, listener.take())
}

@Test(arguments: [true, false])
func idResolutionRejectsSubstitutionBeforePeerHello(matchingID: Bool) async throws {
    let expected = Identity().publicKey
    let substitute = Identity().publicKey
    let id = Peer(key: matchingID ? substitute : expected, route: nil).id
    let (client, server) = try await loopback()
    defer { client.close(); server.close() }
    let job = Task {
        try await Mesh.joinByID(client, identity: Identity(), deviceID: id, mode: .control,
                                pinned: matchingID ? expected : nil)
    }
    defer { job.cancel() }
    let request = try JSONDecoder().decode([String: String].self, from: await server.read())
    #expect(request == ["role": "joinID", "protocol": "foldreach/1", "room": id])
    try await server.write(JSONEncoder().encode([
        "status": "paired", "protocol": "foldreach/1", "publicKey": substitute.base64EncodedString()
    ]))
    await #expect(throws: ReachError.unauthorized) { try await job.value }
    await #expect(throws: (any Error).self) { try await server.read() }
}

@MainActor
@Test func savedDeviceIDUsesExistingPinnedRoute() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DeviceStore(folder: folder)
    let peer = Peer(key: Identity().publicKey, route: .mesh("desk.example.org"))
    _ = try await store.load()
    try await store.remember(peer)
    let model = DeskModel(store: store)
    await model.load()
    model.joinByID(model.deviceID, server: "desk.example.org", mode: .control)
    #expect(model.session == nil)
    model.joinByID(peer.id, server: "bad:46173", mode: .view)
    #expect(model.session == nil)
    model.connect = { _, target, secret, mode, recovering, _ in
        #expect(target == peer)
        #expect(secret == nil && mode == .view && !recovering)
        throw ReachError.declined
    }
    model.joinByID(peer.id.lowercased(), server: "", mode: .view)
    let session = try #require(model.session)
    #expect(session.remoteKey == peer.key)
    try await waitFor(.ended, on: session)
    #expect(session.failure == .declined)
    #expect(model.history.isEmpty && model.grants.isEmpty)
}

@Test(arguments: [true, false])
func managedRegistrationRequiresAnExplicitServerResponse(supported: Bool) async throws {
    let host = Identity(), viewer = Identity()
    let registration = try Registration(host: host, viewer: viewer.publicKey, token: UUID().uuidString)
    let pair = ManagedPair(host: host.publicKey, viewer: viewer.publicKey)
    let (client, server) = try await loopback()
    defer { client.close(); server.close() }
    let listening = Task { try await Mesh.registerOnline(client, registration: registration, pair: pair, ready: {}) }
    defer { listening.cancel() }
    let bytes = try await server.read()
    let request = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    #expect(request["managed"] as? Bool == true)
    #expect(request["platform"] as? String == "macos")
    #expect(request["hostID"] as? String == Identity.fingerprint(host.publicKey))
    #expect(request["viewerID"] as? String == Identity.fingerprint(viewer.publicKey))
    if supported {
        try await server.write(Data(#"{"status":"waiting","managed":true}"#.utf8))
        try await server.write(Data(#"{"status":"paired","managed":true,"access":"view","server":"test.example.org","host":{"user":"a","password":"b"},"viewer":{"user":"c","password":"d"}}"#.utf8))
        let accounts = try await listening.value
        #expect(accounts.policy == .view)
    } else {
        try await server.write(Data(#"{"status":"waiting"}"#.utf8))
        await #expect(throws: ReachError.unauthorized) { try await listening.value }
    }
}

@Test(arguments: [
    #"{"status":"policy","managed":true}"#,
    #"{"status":"policy","access":"view"}"#,
    #"{"status":"policy","managed":false,"access":"control"}"#,
    #"{"status":"paired","managed":true,"access":"control"}"#,
    #"{"status":"policy","managed":true,"access":"unknown"}"#
])
func managedPolicyDoesNotFallBackToLocalRights(reply: String) async throws {
    let host = Identity(), viewer = Identity()
    let registration = try Registration(host: host, viewer: viewer.publicKey, token: UUID().uuidString)
    let pair = ManagedPair(host: host.publicKey, viewer: viewer.publicKey)
    let (client, server) = try await loopback()
    defer { client.close(); server.close() }
    let check = Task { try await Mesh.policy(client, registration: registration, pair: pair) }
    defer { check.cancel() }
    let request = try #require(try JSONSerialization.jsonObject(with: await server.read()) as? [String: Any])
    #expect(request["role"] as? String == "policy")
    #expect(request["managed"] as? Bool == true)
    try await server.write(Data(reply.utf8))
    await #expect(throws: (any Error).self) { try await check.value }
}

@MainActor
@Test func managedDesktopEndsOnRemoteDowngrade() async throws {
    let rig = LocalRig()
    let key = rig.phone.publicKey
    try await rig.store.authorize(key, access: .control, route: .mesh("test.example.org"),
                                  token: UUID().uuidString, firstPairing: true, managed: true)
    var environment = rig.environment
    var policy = Access.control
    environment.policy = { _, _, _ in policy }
    environment.standby = { identity, endpoint, ready in
        guard case .remote(_, _, let viewer, let access, true) = endpoint else { throw ReachError.invalid }
        let listener = try Listener(address: "127.0.0.1", port: 0)
        rig.currentPort = try await listener.start()
        await ready()
        return try await Mesh.waitForAuthorizedViewer(listener, identity: identity, grants: [viewer: access])
    }
    let model = DeskModel(store: rig.store, environment: environment)
    defer { rig.cleanup(model) }
    await model.load()
    try await rig.until { model.ready.contains(key) }
    let viewer = try rig.connect(model)
    defer { viewer.stop() }
    try await rig.until { model.session != nil }
    let host = try #require(model.session)
    host.policyInterval = .milliseconds(150)
    try await waitFor(.live, on: host)
    try await waitFor(.live, on: viewer)
    policy = .view
    try await waitFor(.ended, on: host)
    try await waitFor(.ended, on: viewer)
    #expect(host.failure == .unauthorized)
    #expect(!viewer.canRecover)
    #expect(rig.screens.last?.capturing == false)
}

@MainActor
@Test func reconnectPinsKeyCapsAccessAndNeverEntersLogin() async throws {
    let rig = LocalRig()
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DeviceStore(folder: folder)
    let phone = try await store.load().identity
    let machine = try await rig.store.load().identity
    let peer = Peer(key: machine.publicKey, route: rig.route)
    try await store.remember(peer)
    try await rig.store.authorize(phone.publicKey, access: .view, route: rig.route, firstPairing: true)
    let host = try await rig.model()
    let viewer = DeskModel(store: store)
    defer { viewer.suspend(); rig.cleanup(host) }
    await viewer.load()
    var attempts = 0
    viewer.connect = { identity, saved, secret, mode, recovering, retrying in
        attempts += 1
        #expect(saved == peer)
        #expect(secret == nil)
        if recovering {
            #expect(mode == .view)
            await retrying(1)
        }
        try await rig.until { host.ready.contains(phone.publicKey) }
        return try await Mesh.request(Wire("127.0.0.1", port: rig.currentPort), identity: identity,
                                      host: saved.key, secret: nil, mode: mode, resumeOnly: recovering)
    }
    viewer.join(peer, secret: nil, mode: .control)
    let first = try #require(viewer.session)
    try await waitFor(.live, on: first)
    try await rig.until { host.session?.phase == .live }
    #expect(first.access == .view && first.extras.contains(.reconnect))
    let firstHost = try #require(host.session)
    first.networkLost()
    let replacement = try #require(viewer.session)
    try await waitFor(.live, on: replacement)
    try await rig.until { host.session?.phase == .live }
    #expect(replacement !== first && replacement.recovering && replacement.access == .view)
    #expect(firstHost.phase == .ended)
    #expect(rig.screens.first?.capturing == false)
    #expect(attempts == 2)
    first.networkLost()
    #expect(viewer.session === replacement)
    host.dismiss()
    try await waitFor(.ended, on: replacement)
    #expect(viewer.session === replacement && !replacement.canRecover)
    #expect(attempts == 2)
}

@Test func recoveryWillNotEnterAnInteractiveInvitation() async throws {
    let host = Identity(), phone = Identity()
    let ticket = Ticket(invite: Invite(host: host.publicKey, route: .lan("10.0.0.2")), known: [phone.publicKey], knownOnly: true)
    let (client, server) = try await loopback()
    defer { client.close(); server.close() }
    let listener = Task { try await Mesh.accept(server, identity: host, ticket: ticket, ice: nil) }
    await #expect(throws: (any Error).self) {
        try await Mesh.request(client, identity: phone, host: host.publicKey, secret: nil, mode: .control, resumeOnly: true)
    }
    await #expect(throws: ReachError.unauthorized) { try await listener.value }
}

@Test func switchingAwayFromManagedAccessRequiresASeparateExplicitDecision() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = DeviceStore(folder: directory)
    let key = Identity().publicKey
    let route = Route.mesh("test.example.org")
    try await store.authorize(key, access: .view, route: route, token: UUID().uuidString,
                              firstPairing: true, managed: true)
    await #expect(throws: ReachError.unauthorized) {
        try await store.authorize(key, access: .control, route: route)
    }
    await #expect(throws: ReachError.unauthorized) {
        try await store.authorize(key, access: .view, route: .lan("10.0.0.5"))
    }
    await #expect(throws: ReachError.unauthorized) {
        try await store.authorize(key, access: .view, route: .mesh("other.example.org"),
                                  token: UUID().uuidString, managed: true)
    }
    let unchanged = try #require(try await store.load().grants[key])
    #expect(unchanged.isManaged && unchanged.access == .view && unchanged.route == route)
    try await store.authorize(key, access: .view, route: route, replacingManaged: true)
    #expect(try await store.load().grants[key]?.isManaged == false)
}
