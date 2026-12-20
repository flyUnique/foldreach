import Foundation
import Testing
import ReachCore
import ReachStorage
@testable import ReachMesh
@testable import ReachWorkspace

@Test func lockConsentIsExplicitPerDeviceAndRequiresControl() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DeviceStore(folder: folder)
    let guest = Identity().publicKey, other = Identity().publicKey
    let route = Route.mesh("desk.example.org")
    try await store.authorize(guest, access: .control, route: route, token: UUID().uuidString, firstPairing: true)
    let old = try await store.load()
    #expect(old.grants[guest]?.allowsLogin == false)
    let legacy = try JSONSerialization.data(withJSONObject: [
        "access": "control", "route": ["lan": ["_0": "10.0.3.8"]]
    ])
    #expect(try JSONDecoder().decode(HostGrant.self, from: legacy).allowsLogin == false)
    try await store.authorize(other, access: .view, route: .lan("10.4.3.2"), firstPairing: true)
    await #expect(throws: ReachError.invalid) {
        try await store.authorize(other, access: .view, route: .lan("10.4.3.2"), allowsLogin: true)
    }
    try await store.authorize(guest, access: .control, route: route, allowsLogin: true)
    try await store.renew(server: route.address, token: UUID().uuidString)
    let book = try await DeviceStore(folder: folder).load()
    #expect(book.grants[guest]?.allowsLogin == true)
    #expect(book.grants[other]?.allowsLogin == false)
    try await store.authorize(guest, access: .view, route: route)
    #expect(try await store.load().grants[guest]?.allowsLogin == false)
}

@Test func onlySavedControlCanNegotiateSystemLogin() async throws {
    let machine = Identity(), client = Identity()
    for mode in [Access.view, .control] {
        let listener = try Listener(address: "127.0.0.1", port: 0)
        let port = try await listener.start()
        async let pending = Mesh.authenticate(listener.take(), identity: machine, ice: nil,
                                             grants: [client.publicKey: .control])
        let viewer = try await Mesh.request(Wire("127.0.0.1", port: port), identity: client,
                                            host: machine.publicKey, secret: nil, mode: mode)
        let host = try await pending
        defer { host.close(); viewer.close() }
        #expect(host.supportsLogin == (mode == .control))
        #expect(viewer.supportsLogin == (mode == .control))
    }
}

@Test func screenSharingAdapterAcceptsOnlyTheExpectedServiceGreeting() async throws {
    let listener = try Listener(address: "127.0.0.1", port: 0)
    let port = try await listener.start()
    let service = try Wire("127.0.0.1", port: port)
    defer { service.close() }
    let wire = try await listener.take()
    try await service.writeStream(Data("not a server".utf8))
    await #expect(throws: ReachError.screenSharing) {
        try await ScreenSharingSocket.validated(wire)
    }
}

@Test func oneShotControllerReceivesAnUnframedLoopbackStream() async throws {
    let local = AsyncStream<Wire>.makeStream()
    let adapter = try await ScreenSharingSocket.controller { port in
        local.continuation.yield(try Wire("127.0.0.1", port: port))
        local.continuation.finish()
    }
    defer { adapter.close() }
    var iterator = local.stream.makeAsyncIterator()
    let viewer = try #require(await iterator.next())
    defer { viewer.close() }
    let data = Data("RFB 003.889\n".utf8)
    try await adapter.send(data)
    #expect(try await viewer.exact(data.count) == data)
    try await viewer.writeStream(data)
    #expect(try await adapter.receive() == data)
    await #expect(throws: ReachError.invalid) { try await adapter.send(Data()) }
    await #expect(throws: ReachError.invalid) { try await adapter.send(Data(count: 16385)) }
    adapter.close()
    await #expect(throws: (any Error).self) { try await viewer.exact(1) }
}

@MainActor
final class SyntheticLogin: LoginEndpoint {
    var external: Wire?
    var started = false
    var stopped = false
    var available = true

    func open() async throws -> ScreenSharingSocket {
        started = true
        guard available else { throw ReachError.screenSharing }
        return try await ScreenSharingSocket.controller { port in
            self.external = try Wire("127.0.0.1", port: port)
        }
    }

    func stop() {
        stopped = true
        external?.close()
    }
}

@MainActor
private func lockedHost(_ rig: LocalRig, endpoint: SyntheticLogin) async throws -> DeskModel {
    try await rig.store.authorize(rig.phone.publicKey, access: .control, route: rig.route,
                                  firstPairing: true, allowsLogin: true)
    var environment = rig.environment
    environment.makeLogin = { endpoint }
    let model = DeskModel(store: rig.store, environment: environment)
    model.lock()
    await model.load()
    try await rig.until { model.ready.contains(rig.phone.publicKey) }
    return model
}

@MainActor
@Test func lockScreenRequiresASpecificControlGrantAndStopsThePriorDesktop() async throws {
    let rig = LocalRig()
    let model = try await rig.model(.control)
    defer { rig.cleanup(model) }
    try await rig.until { !model.ready.isEmpty }
    let viewer = try rig.connect(model)
    defer { viewer.stop() }
    try await rig.until { model.session?.phase == .live }
    let old = try #require(model.session)
    model.lock()
    try await waitFor(.ended, on: viewer)
    #expect(old.phase == .ended)
    #expect(rig.screens.last?.capturing == false)
    #expect(model.ready.isEmpty)
    model.refreshHosting()
    try await Task.sleep(for: .milliseconds(100))
    #expect(model.ready.isEmpty)
    model.resume()
    try await rig.until { !model.ready.isEmpty }
}

@MainActor
@Test func remoteLoginUsesOnlyScreenSharingBeforeTheHostUnlocks() async throws {
    let rig = LocalRig()
    let service = SyntheticLogin(), client = SyntheticLogin()
    let model = try await lockedHost(rig, endpoint: service)
    defer { rig.cleanup(model) }
    let viewer = try rig.connect(model)
    viewer.makeLogin = { client }
    defer { viewer.stop() }
    try await rig.until { service.external != nil && client.external != nil }
    let host = try #require(model.session)
    let screen = try #require(rig.screens.last)
    #expect(host.phase == .login && viewer.phase == .login)
    #expect(!screen.capturing)
    let left = try #require(service.external), right = try #require(client.external)
    let payload = Data(repeating: 0xa1, count: 1024 * 1024)
    try await within(.seconds(10)) {
        async let write: Void = left.writeStream(payload)
        var output = Data()
        while output.count < payload.count { output.append(try await right.readStream(maximum: 16384)) }
        try await write
        guard output == payload else { throw ReachError.invalid }
        try await right.writeStream(Data([1, 3, 5]))
        guard try await left.exact(3) == Data([1, 3, 5]) else { throw ReachError.invalid }
    }
    try viewer.media?.send(.input(.key(36, true, 0)))
    try await Task.sleep(for: .milliseconds(100))
    #expect(!screen.capturing && screen.inputs.isEmpty)
    model.resume()
    try await waitFor(.live, on: host)
    try await waitFor(.live, on: viewer)
    #expect(service.stopped && client.stopped)
    #expect(screen.capturing)
    try await verifyVideo(host: try #require(host.media), viewer: try #require(viewer.media))
    viewer.send(.key(36, true, 0))
    try await rig.until { screen.inputs.count == 1 }
    model.lock()
    try await waitFor(.ended, on: viewer)
    #expect(!screen.capturing)
    try await rig.until { model.ready.contains(rig.phone.publicKey) }
}

@MainActor
@Test func loginDeniesViewAndReportsDisabledScreenSharing() async throws {
    let rig = LocalRig()
    let service = SyntheticLogin(), client = SyntheticLogin()
    service.available = false
    let model = try await lockedHost(rig, endpoint: service)
    defer { rig.cleanup(model) }
    let viewer = try rig.connect(model, request: .view)
    viewer.makeLogin = { client }
    defer { viewer.stop() }
    try await waitFor(.ended, on: viewer)
    #expect(viewer.failure == .locked)
    #expect(!service.started && !client.started)
    try await rig.until { !model.ready.isEmpty }
    let control = try rig.connect(model)
    control.makeLogin = { client }
    defer { control.stop() }
    try await waitFor(.ended, on: control)
    #expect(control.failure == .screenSharing)
    #expect(service.started && !client.started)
    #expect(rig.screens.filter { $0.capturing }.isEmpty)
}

@MainActor
@Test(arguments: [true, false])
func revokeOrSuspendDuringLoginTearsDownBothSides(revoke: Bool) async throws {
    let rig = LocalRig()
    let service = SyntheticLogin(), client = SyntheticLogin()
    let model = try await lockedHost(rig, endpoint: service)
    defer { rig.cleanup(model) }
    let viewer = try rig.connect(model)
    viewer.makeLogin = { client }
    defer { viewer.stop() }
    try await rig.until { client.external != nil }
    if revoke { await model.revoke(rig.phone.publicKey) }
    else { model.suspend() }
    try await waitFor(.ended, on: viewer)
    #expect(service.stopped && client.stopped)
    #expect(rig.screens.filter { $0.capturing }.isEmpty)
    #expect(model.ready.isEmpty && model.session == nil)
}

@MainActor
@Test func clientCannotAnnounceUnlockOrPrematurelyAttach() async throws {
    for attach in [true, false] {
        let rig = LocalRig()
        let service = SyntheticLogin(), client = SyntheticLogin()
        let model = try await lockedHost(rig, endpoint: service)
        defer { rig.cleanup(model) }
        let viewer = try rig.connect(model)
        viewer.makeLogin = { client }
        defer { viewer.stop() }
        try await rig.until { client.external != nil }
        let host = try #require(model.session)
        let media = try #require(viewer.media)
        try media.send(.login(attach ? .attached : .desktop(640, 360)))
        try await waitFor(.ended, on: host)
        #expect(host.failure == .invalid && model.locked)
        #expect(!rig.screens.contains { $0.capturing || !$0.inputs.isEmpty })
        #expect(service.stopped)
    }
}

@MainActor
@Test func unlockingRechecksRevocationBeforeDesktopCapture() async throws {
    let rig = LocalRig()
    let service = SyntheticLogin(), client = SyntheticLogin()
    let model = try await lockedHost(rig, endpoint: service)
    defer { rig.cleanup(model) }
    let viewer = try rig.connect(model)
    viewer.makeLogin = { client }
    defer { viewer.stop() }
    try await rig.until { client.external != nil }
    let host = try #require(model.session)
    try await DeviceStore(folder: rig.folder).revoke(rig.phone.publicKey)
    model.resume()
    try await waitFor(.ended, on: host)
    try await waitFor(.ended, on: viewer)
    #expect(host.failure == .unauthorized)
    #expect(model.grants.isEmpty && model.ready.isEmpty)
    #expect(!rig.screens.contains { $0.capturing || !$0.inputs.isEmpty })
}

@MainActor
@Test func screenSharingCanCloseJustBeforeTheConsoleUnlockNotification() async throws {
    let rig = LocalRig()
    let service = SyntheticLogin(), client = SyntheticLogin()
    let model = try await lockedHost(rig, endpoint: service)
    defer { rig.cleanup(model) }
    let viewer = try rig.connect(model)
    viewer.makeLogin = { client }
    defer { viewer.stop() }
    try await rig.until { client.external != nil }
    let host = try #require(model.session)
    service.external?.close()
    try await rig.until { service.stopped }
    #expect(!rig.screens.contains { $0.capturing })
    model.resume()
    try #require(host.phase == .negotiating || host.phase == .live)
    try await waitFor(.live, on: host)
    try await waitFor(.live, on: viewer)
    #expect(rig.screens.last?.capturing == true)
}

@MainActor
@Test func cancellingLoginClosesStreamsAndRestoresOnlyTheAuthorizedListener() async throws {
    let rig = LocalRig()
    let service = SyntheticLogin(), client = SyntheticLogin()
    let model = try await lockedHost(rig, endpoint: service)
    defer { rig.cleanup(model) }
    let viewer = try rig.connect(model)
    viewer.makeLogin = { client }
    defer { viewer.stop() }
    try await rig.until { client.external != nil }
    viewer.stop()
    try await rig.until { service.stopped && model.session == nil && model.ready.contains(rig.phone.publicKey) }
    #expect(model.locked && client.stopped)
    #expect(!rig.screens.contains { $0.capturing || !$0.inputs.isEmpty })
}

@MainActor
@Test func failedSystemLoginCannotOutliveItsTimeoutOrAffectTheNextSession() async throws {
    let rig = LocalRig()
    let service = SyntheticLogin(), client = SyntheticLogin()
    let model = try await lockedHost(rig, endpoint: service)
    defer { rig.cleanup(model) }
    let viewer = try rig.connect(model)
    viewer.makeLogin = { client }
    defer { viewer.stop() }
    try await rig.until { client.external != nil }
    let host = try #require(model.session)
    client.external?.close()
    try await waitFor(.ended, on: viewer)
    try await waitFor(.ended, on: host)
    #expect(viewer.failure == .signIn)
    #expect(host.failure == .signIn)
    #expect(model.locked && !rig.screens.contains { $0.capturing })
    try await rig.until { model.ready.contains(rig.phone.publicKey) }
    model.resume()
    try await rig.until { !model.ready.isEmpty }
    let next = try rig.connect(model)
    defer { next.stop() }
    try await waitFor(.live, on: next)
    #expect(!next.needsLogin && next.automatic)
}

@MainActor
@Test func firstApprovalAndLockRetainOnlyTheChosenController() async throws {
    let rig = LocalRig()
    let service = SyntheticLogin()
    var environment = rig.environment
    environment.makeLogin = { service }
    let other = Identity()
    try await rig.store.authorize(other.publicKey, access: .control, route: rig.route, firstPairing: true)
    let model = DeskModel(store: rig.store, environment: environment)
    defer { rig.cleanup(model) }
    await model.load()
    model.host(desktop: TestScreen(), route: rig.route, token: "", knownOnly: false)
    let first = try #require(model.session)
    try await waitFor(.waiting, on: first)
    let viewer = try rig.connect(model, secret: try #require(model.invite).secret)
    defer { viewer.stop() }
    try await waitFor(.verify, on: viewer)
    viewer.confirm(.control)
    try await waitFor(.review, on: first)
    first.confirm(.control, persist: true, allowsLogin: true)
    try await waitFor(.live, on: first)
    let book = try await DeviceStore(folder: rig.folder).load()
    #expect(book.grants[rig.phone.publicKey]?.allowsLogin == true)
    #expect(book.grants[other.publicKey]?.allowsLogin == false)
    model.lock()
    try await waitFor(.ended, on: viewer)
    try await rig.until { model.ready == [rig.phone.publicKey] }
    rig.permission = .view
    model.refreshHosting()
    #expect(model.ready.isEmpty)
    rig.permission = .control
    model.refreshHosting()
    try await rig.until { model.ready == [rig.phone.publicKey] }
    await model.setPaused(true)
    #expect(model.ready.isEmpty)
    model.resume()
    #expect(model.ready.isEmpty)
}

@Test func priorUnattendedClientsDoNotAdvertiseLockSupport() throws {
    enum Previous: Codable, Equatable {
        case request(Data?, Access, supportsResume: Bool?)
    }
    let old = Previous.request(nil, .control, supportsResume: true)
    let previous = try JSONDecoder().decode(Signal.self, from: JSONEncoder().encode(old))
    #expect(previous == .request(nil, .control, supportsResume: true, supportsLogin: nil))
    let data = try JSONEncoder().encode(Signal.request(nil, .control, supportsResume: true, supportsLogin: true))
    #expect(try JSONDecoder().decode(Previous.self, from: data) == old)
}

@MainActor
@Test func idleSleepOptionRequiresPowerAndEffectiveLockAuthorization() async throws {
    let rig = LocalRig()
    let service = SyntheticLogin()
    var environment = rig.environment
    environment.makeLogin = { service }
    let model = DeskModel(store: rig.store, environment: environment)
    defer { rig.cleanup(model) }
    await model.load()
    #expect(!model.shouldKeepAwake(enabled: true, onAC: true))
    try await rig.store.authorize(rig.phone.publicKey, access: .control, route: rig.route, firstPairing: true)
    await model.load()
    #expect(!model.shouldKeepAwake(enabled: true, onAC: true))
    try await rig.store.authorize(rig.phone.publicKey, access: .control, route: rig.route, allowsLogin: true)
    await model.load()
    #expect(!model.shouldKeepAwake(enabled: false, onAC: true))
    #expect(!model.shouldKeepAwake(enabled: true, onAC: false))
    #expect(model.shouldKeepAwake(enabled: true, onAC: true))
    model.lock()
    #expect(model.shouldKeepAwake(enabled: true, onAC: true))
    await model.setPaused(true)
    #expect(!model.shouldKeepAwake(enabled: true, onAC: true))
    await model.setPaused(false)
    model.suspend()
    #expect(!model.shouldKeepAwake(enabled: true, onAC: true))
    model.lock()
    rig.permission = .view
    model.refreshHosting()
    #expect(!model.shouldKeepAwake(enabled: true, onAC: true))
    rig.permission = .control
    model.refreshHosting()
    #expect(model.shouldKeepAwake(enabled: true, onAC: true))
    await model.revoke(rig.phone.publicKey)
    #expect(!model.shouldKeepAwake(enabled: true, onAC: true))
}

@Test func acceptedServicePreservesFragmentedGreetingAndSubsequentBytes() async throws {
    let listener = try Listener(address: "127.0.0.1", port: 0)
    let port = try await listener.start()
    let service = try Wire("127.0.0.1", port: port)
    defer { service.close() }
    let wire = try await listener.take()
    let greeting = Data("RFB 003.889\n".utf8)
    let payload = Data([0x11, 0x22, 0x33])
    try await within(.seconds(3)) {
        async let pending = ScreenSharingSocket.validated(wire)
        try await service.writeStream(greeting.prefix(4))
        try await service.writeStream(greeting.suffix(8) + payload)
        let socket = try await pending
        defer { socket.close() }
        guard try await socket.receive() == greeting else { throw ReachError.invalid }
        var result = Data()
        while result.count < payload.count { result.append(try await socket.receive()) }
        guard result == payload else { throw ReachError.invalid }
    }
}

@MainActor
@Test func permissionLossWhileLoggingInClosesTheChannelBeforeAnyCapture() async throws {
    let rig = LocalRig()
    let service = SyntheticLogin(), client = SyntheticLogin()
    let model = try await lockedHost(rig, endpoint: service)
    defer { rig.cleanup(model) }
    let viewer = try rig.connect(model)
    viewer.makeLogin = { client }
    defer { viewer.stop() }
    try await rig.until { client.external != nil }
    let host = try #require(model.session)
    rig.permission = .view
    model.refreshHosting()
    try await waitFor(.ended, on: host)
    try await waitFor(.ended, on: viewer)
    #expect(host.failure == .permission)
    #expect(model.ready.isEmpty && service.stopped && client.stopped)
    #expect(rig.screens.allSatisfy { !$0.capturing && $0.inputs.isEmpty })
}
