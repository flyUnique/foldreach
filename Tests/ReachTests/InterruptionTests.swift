import Foundation
import Testing
import ReachCore
import ReachStorage
import ReachRTC
@testable import ReachMesh
@testable import ReachWorkspace

@MainActor
private final class DelayedSwitch: Desktop {
    var displayCount = 2
    var size = CGSize(width: 1280, height: 720)
    var inputs: [Input] = []
    var switching = false
    var stopped = false
    var lateCallback = false
    func start(_ source: FrameSource, control: Bool, stopped: @escaping @MainActor @Sendable () -> Void) async throws {}
    func apply(_ input: Input) { inputs.append(input) }
    func stop() { stopped = true }
    func configure(index: Int, quality: DesktopQuality, audio: Bool,
                   sendAudio: @escaping @MainActor @Sendable (Data) -> Void) async throws {
        switching = true
        // Mimic a platform callback that completes even after stop.
        await Task { try? await Task.sleep(for: .milliseconds(180)) }.value
        size = CGSize(width: 640, height: 800)
        lateCallback = true
    }
}

@MainActor
@Test(arguments: [true, false])
func pendingDisplaySwitchDiscardsStaleControlEvenWithLatePlatformCallback(revoke: Bool) async throws {
    let rig = LocalRig()
    let screen = DelayedSwitch()
    let environment = HostEnvironment(makeDesktop: { screen }, permission: { .control }, standby: rig.environment.standby)
    try await rig.store.authorize(rig.phone.publicKey, access: .control, route: rig.route, firstPairing: true,
                                  allowsDisplay: true)
    let model = DeskModel(store: rig.store, environment: environment)
    defer { rig.cleanup(model) }
    await model.load()
    try await rig.until { !model.ready.isEmpty }
    let viewer = try rig.connect(model)
    defer { viewer.stop() }
    try await rig.until { viewer.displayCount == 2 }
    let host = try #require(model.session)
    viewer.selectDisplay(1)
    try await rig.until { screen.switching }
    // Deliberately bypass viewer UI checks. The receiver must drop old input.
    try viewer.media?.send(.input(.key(36, true, 0)))
    if revoke {
        await model.revoke(rig.phone.publicKey)
        #expect(host.phase == .ended && screen.stopped)
        try await waitFor(.ended, on: viewer)
        try await rig.until { screen.lateCallback }
        #expect(host.displayIndex == 0 && !viewer.canRecover && screen.inputs.isEmpty)
        #expect(try await rig.store.load().grants.isEmpty)
    } else {
        try await rig.until { viewer.displayIndex == 1 && viewer.pendingDisplay == nil }
        viewer.send(.key(51, true, 0))
        try await rig.until { !screen.inputs.isEmpty }
        #expect(screen.inputs == [.key(51, true, 0)])
    }
}

@MainActor
@Test(arguments: ["remove", "suspend", "cancel", "lock"])
func localActionsCancelAnInFlightReconnect(action: String) async throws {
    let rig = LocalRig()
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DeviceStore(folder: folder)
    let phone = try await store.load().identity
    let machine = try await rig.store.load().identity
    let peer = Peer(key: machine.publicKey, route: rig.route)
    try await store.remember(peer)
    try await rig.store.authorize(phone.publicKey, access: .control, route: rig.route, firstPairing: true)
    let host = try await rig.model()
    let viewer = DeskModel(store: store)
    defer { viewer.suspend(); rig.cleanup(host) }
    await viewer.load()
    var waiting = false
    var attempts = 0
    viewer.connect = { identity, saved, _, mode, recovering, _ in
        if recovering {
            waiting = true
            try await Task.sleep(for: .seconds(30))
        }
        attempts += 1
        try await rig.until { host.ready.contains(phone.publicKey) }
        return try await Mesh.request(Wire("127.0.0.1", port: rig.currentPort), identity: identity,
                                      host: saved.key, secret: nil, mode: mode, resumeOnly: recovering)
    }
    viewer.join(peer, secret: nil, mode: .control)
    let first = try #require(viewer.session)
    try await waitFor(.live, on: first)
    first.networkLost()
    try await rig.until { waiting }
    let pending = try #require(viewer.session)
    #expect(pending.recovering && pending.remoteKey == peer.key)
    switch action {
    case "remove": await viewer.remove(peer)
    case "suspend": viewer.suspend()
    case "lock": viewer.lock()
    default: viewer.dismiss()
    }
    try await waitFor(.ended, on: pending)
    #expect(viewer.session == nil && attempts == 1 && !pending.canRecover)
    if action == "remove" { #expect(try await store.load().peers.isEmpty) }
}

@MainActor
@Test func managedLockPolicyLossCannotEnterTheUnlockedDesktop() async throws {
    let rig = LocalRig()
    let service = SyntheticLogin(), client = SyntheticLogin()
    try await rig.store.authorize(rig.phone.publicKey, access: .control, route: .mesh("test.example.org"),
                                  token: UUID().uuidString, firstPairing: true, allowsLogin: true,
                                  managed: true, allowsDisplay: true, allowsAudio: true)
    var environment = rig.environment
    var revoked = false
    environment.policy = { _, _, _ in
        guard !revoked else { throw ReachError.unavailable }
        return .control
    }
    environment.makeLogin = { service }
    environment.standby = { identity, endpoint, ready in
        guard case .remote(_, _, let key, let access, true) = endpoint else { throw ReachError.invalid }
        let listener = try Listener(address: "127.0.0.1", port: 0)
        rig.currentPort = try await listener.start()
        await ready()
        return try await Mesh.waitForAuthorizedViewer(listener, identity: identity, grants: [key: access])
    }
    let model = DeskModel(store: rig.store, environment: environment)
    defer { rig.cleanup(model) }
    model.lock()
    await model.load()
    try await rig.until { !model.ready.isEmpty }
    let viewer = try rig.connect(model)
    viewer.makeLogin = { client }
    defer { viewer.stop() }
    try await rig.until { model.session != nil }
    let host = try #require(model.session)
    host.policyInterval = .milliseconds(150)
    try await rig.until { service.external != nil && client.external != nil }
    #expect(host.extras.isEmpty && viewer.extras.isEmpty && !viewer.canTransfer)
    revoked = true
    try await waitFor(.ended, on: host)
    try await waitFor(.ended, on: viewer)
    model.resume()
    #expect(!viewer.canRecover && service.stopped && client.stopped)
    #expect(rig.screens.allSatisfy { !$0.capturing && $0.inputs.isEmpty })
}

@MainActor
@Test func temporaryShareAlsoStopsWhenSystemControlIsRevoked() async throws {
    let rig = LocalRig()
    let model = try await rig.model()
    defer { rig.cleanup(model) }
    let screen = TestScreen()
    model.host(desktop: screen, route: rig.route, token: "", knownOnly: false)
    let host = try #require(model.session)
    try await waitFor(.waiting, on: host)
    let viewer = try rig.connect(model, secret: try #require(model.invite).secret)
    defer { viewer.stop() }
    try await waitFor(.verify, on: viewer)
    viewer.confirm(.control)
    try await waitFor(.review, on: host)
    host.confirm(.control)
    try await waitFor(.live, on: host)
    rig.permission = .view
    model.refreshHosting()
    #expect(host.phase == .ended && !screen.capturing && model.grants.isEmpty)
    try await waitFor(.ended, on: viewer)
    #expect(!viewer.canRecover)
}

@Test func silentHostCannotHoldAnOutgoingAuthenticationOpen() async throws {
    let listener = try Listener(address: "127.0.0.1", port: 0)
    let port = try await listener.start()
    let client = try Wire("127.0.0.1", port: port)
    let server = try await listener.take()
    defer { server.close(); client.close() }
    let waiting = Task {
        try await Mesh.request(client, identity: Identity(), host: Identity().publicKey,
                               secret: nil, mode: .view, timeout: .milliseconds(350))
    }
    defer { waiting.cancel() }
    let greeting = try await within(.seconds(2)) { try await server.read() }
    #expect(greeting.count == 64)
    await #expect(throws: ReachError.timeout) { try await waiting.value }
    await #expect(throws: ReachError.closed) {
        try await within(.seconds(2)) { try await server.read() }
    }
}

@Test func cancelledPairingCannotSaveABackgroundGrant() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DeviceStore(folder: folder)
    let key = Identity().publicKey
    _ = try await store.load()
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        try await store.authorize(key, access: .control, route: .lan("10.0.0.2"), firstPairing: true)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    let after = try await store.load()
    #expect(after.grants.isEmpty && after.peers.isEmpty)
}
