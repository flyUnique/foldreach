import Foundation
import Testing
import ReachCore
import ReachStorage
@testable import ReachMesh
@testable import ReachWorkspace

/// Exercise actual encrypted signaling, WebRTC negotiation and input over loopback.
/// Nothing here uses the system desktop, its privacy controls or a personal device book.
@MainActor
final class LocalRig {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    lazy var store = DeviceStore(folder: folder)
    let phone = Identity()
    let route: Route
    var permission: Access? = .control
    var currentAddress: String?

    init(address: String = "10.4.1.2") {
        route = .lan(address)
        currentAddress = address
    }
    var attempts = 0
    var failures = 0
    var currentPort: UInt16 = 0
    var screens = [TestScreen]()
    var incoming: HostEndpoint?

    var environment: HostEnvironment {
        var env = HostEnvironment(makeDesktop: {
            let desktop = TestScreen()
            self.screens.append(desktop)
            return desktop
        }, permission: { self.permission })
        env.address = { _ in self.currentAddress }
        env.interface = { _ in "en-test" }
        env.standby = { identity, endpoint, ready in
            self.attempts += 1
            if self.attempts <= self.failures { throw ReachError.unavailable }
            self.incoming = endpoint
            guard case .local(_, let grants) = endpoint else { throw ReachError.invalid }
            let listener = try Listener(address: "127.0.0.1", port: 0)
            self.currentPort = try await listener.start()
            await ready()
            return try await Mesh.waitForAuthorizedViewer(listener, identity: identity, grants: grants)
        }
        env.invitation = { identity, ticket, _, ready in
            let listener = try Listener(address: "127.0.0.1", port: 0)
            self.currentPort = try await listener.start()
            await ready()
            return try await Mesh.accept(try await listener.take(), identity: identity, ticket: ticket, ice: nil)
        }
        return env
    }

    func model(_ access: Access? = nil) async throws -> DeskModel {
        if let access {
            try await store.authorize(phone.publicKey, access: access, route: route, firstPairing: true)
        }
        let model = DeskModel(store: store, environment: environment)
        await model.load()
        return model
    }

    func connect(_ model: DeskModel, secret: Data? = nil, request: Access = .control) throws -> Session {
        let key = try #require(model.identity).publicKey
        let viewer = Session(desktop: nil)
        let port = currentPort
        viewer.begin {
            try await Mesh.request(Wire("127.0.0.1", port: port), identity: self.phone,
                                   host: key, secret: secret, mode: request)
        }
        return viewer
    }

    func until(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        try #require(condition())
    }

    func cleanup(_ model: DeskModel) {
        model.suspend()
        try? FileManager.default.removeItem(at: folder)
    }
}

@MainActor
@Test(arguments: [true, false])
func onlyAnExplicitFirstApprovalEnablesUnattendedAccess(persist: Bool) async throws {
    let rig = LocalRig()
    let model = try await rig.model()
    defer { rig.cleanup(model) }
    model.host(desktop: TestScreen(), route: rig.route, token: "", knownOnly: false)
    let first = try #require(model.session)
    try await waitFor(.waiting, on: first)
    let viewer = try rig.connect(model, secret: try #require(model.invite).secret)
    defer { viewer.stop() }
    try await waitFor(.verify, on: viewer)
    #expect(!viewer.automatic)
    #expect(first.code == viewer.code)
    viewer.confirm(.control)
    try await waitFor(.review, on: first)
    #expect(model.grants.isEmpty)
    first.confirm(.control, persist: persist)
    try await waitFor(.live, on: first)
    #expect(model.peers.map(\.key) == [rig.phone.publicKey])
    let stored = try await rig.store.load()
    #expect(stored.grants.isEmpty == !persist)
    if persist {
        model.closeWindow()
        #expect(first.phase == .live)
    }
    viewer.stop()
    try await waitFor(.ended, on: first)
    if persist {
        try await rig.until { model.ready.contains(rig.phone.publicKey) }
        #expect(stored.grants[rig.phone.publicKey]?.interface == "en-test")
        let next = try rig.connect(model)
        defer { next.stop() }
        try await waitFor(.live, on: next)
        #expect(next.automatic)
        #expect(next.access == .control)
    } else {
        #expect(rig.attempts == 0)
    }
}

@MainActor
@Test func resumeWithoutPromptAcrossRestartAndRevokeWhileLive() async throws {
    let rig = LocalRig()
    let original = try await rig.model(.control)
    original.suspend()
    let model = try await rig.model()
    defer { rig.cleanup(model) }
    for mode in [Access.view, .control] {
        try await rig.until { model.ready.contains(rig.phone.publicKey) }
        let viewer = try rig.connect(model, request: mode)
        defer { viewer.stop() }
        try await waitFor(.live, on: viewer)
        let host = try #require(model.session)
        try await waitFor(.live, on: host)
        #expect(host.automatic && viewer.automatic)
        #expect(host.access == mode)
        #expect(viewer.access == mode)
        let screen = try #require(rig.screens.last)
        #expect(screen.capturing)
        model.closeWindow()
        #expect(screen.capturing)
        if mode == .control {
            try await verifyVideo(host: try #require(host.media), viewer: try #require(viewer.media))
        }
        let input = Input.key(36, true, 0)
        try viewer.media?.send(.input(input))
        try await Task.sleep(for: .milliseconds(120))
        #expect(screen.inputs.count == (mode == .control ? 1 : 0))
        if mode == .view {
            viewer.stop()
            try await waitFor(.ended, on: host)
        } else {
            await model.revoke(rig.phone.publicKey)
            #expect(host.phase == .ended)
            try await waitFor(.ended, on: viewer)
            #expect(try await rig.store.load().grants.isEmpty)
            #expect(model.ready.isEmpty)
        }
        #expect(!screen.capturing)
    }
}

@MainActor
@Test func restrictToViewingAndPauseSurvivesRelaunch() async throws {
    let rig = LocalRig()
    let model = try await rig.model(.view)
    defer { rig.cleanup(model) }
    try await rig.until { !model.ready.isEmpty }
    let viewer = try rig.connect(model)
    defer { viewer.stop() }
    try await waitFor(.live, on: viewer)
    try await rig.until { model.session?.phase == .live }
    #expect(viewer.access == .view)
    try viewer.media?.send(.input(.text("test")))
    try await Task.sleep(for: .milliseconds(120))
    #expect(rig.screens.last?.inputs.isEmpty == true)
    await model.setPaused(true)
    #expect(rig.screens.last?.capturing == false)
    #expect(model.session == nil)
    #expect(model.ready.isEmpty)
    let next = try await rig.model()
    defer { next.suspend() }
    #expect(next.paused)
    await next.setPaused(false)
    try await rig.until { !next.ready.isEmpty }
    await next.remove(try #require(next.peers.first))
    #expect(next.ready.isEmpty)
    #expect(next.peers.isEmpty)
    #expect(next.grants.isEmpty)
}

@MainActor
@Test func sleepLockNetworkChangesAndPermissionLossSuspendTheListener() async throws {
    let rig = LocalRig()
    rig.permission = nil
    let model = try await rig.model(.control)
    defer { rig.cleanup(model) }
    #expect(model.ready.isEmpty)
    #expect(rig.attempts == 0)
    rig.permission = .view
    rig.failures = 1
    model.refreshHosting()
    try await rig.until { !model.ready.isEmpty }
    #expect(rig.attempts == 2)
    let viewer = try rig.connect(model)
    defer { viewer.stop() }
    try await waitFor(.live, on: viewer)
    #expect(viewer.access == .view)
    try await rig.until { model.session?.phase == .live }
    model.suspend()
    #expect(model.ready.isEmpty)
    #expect(model.session == nil)
    #expect(rig.screens.last?.capturing == false)
    rig.currentAddress = nil
    rig.permission = .control
    model.resume()
    #expect(model.ready.isEmpty)
    rig.currentAddress = "10.4.1.8"
    model.refreshHosting()
    try await rig.until { !model.ready.isEmpty }
    #expect(rig.incoming == .local(address: "10.4.1.8", grants: [rig.phone.publicKey: .control]))
    let count = rig.attempts
    model.refreshHosting()
    try await Task.sleep(for: .milliseconds(100))
    #expect(rig.attempts == count)
    rig.permission = nil
    model.refreshHosting()
    #expect(model.ready.isEmpty)
}

@MainActor
@Test func staleStandbyCannotAdmitARevokedKey() async throws {
    let rig = LocalRig()
    let model = try await rig.model(.control)
    defer { rig.cleanup(model) }
    try await rig.until { !model.ready.isEmpty }
    try await DeviceStore(folder: rig.folder).revoke(rig.phone.publicKey)
    let viewer = try rig.connect(model)
    defer { viewer.stop() }
    try await waitFor(.ended, on: viewer)
    #expect(rig.screens.filter { $0.capturing }.isEmpty)
    #expect(model.grants.isEmpty)
}

@MainActor
@Test func manualGrantForAnExistingDeviceCanOnlyBeRaisedLocally() async throws {
    let rig = LocalRig()
    let model = try await rig.model(.view)
    defer { rig.cleanup(model) }
    let phone = try #require(model.peers.first)
    rig.permission = .view
    await model.authorize(phone, access: .control, route: rig.route)
    #expect(model.grants[phone.key]?.access == .view)
    rig.permission = .control
    await model.authorize(phone, access: .control, route: rig.route)
    try await rig.until { model.ready.contains(phone.key) }
    let viewer = try rig.connect(model)
    defer { viewer.stop() }
    try await waitFor(.live, on: viewer)
    try await rig.until { model.session?.phase == .live }
    #expect(viewer.access == .control)
    rig.permission = .view
    model.refreshHosting()
    #expect(rig.screens.last?.capturing == false)
    try await waitFor(.ended, on: viewer)
    try await rig.until { !model.ready.isEmpty }
    let again = try rig.connect(model)
    defer { again.stop() }
    try await waitFor(.live, on: again)
    #expect(again.access == .view)
}

@MainActor
@Test func multipleDevicesShareOnlyTheChosenInterfaceAndCancelStaleCallbacks() async throws {
    let rig = LocalRig()
    let host = try await rig.store.load().identity
    let third = Identity()
    let fourth = Identity()
    try await rig.store.authorize(rig.phone.publicKey, access: .control, route: rig.route, firstPairing: true)
    try await rig.store.authorize(third.publicKey, access: .view, route: rig.route, firstPairing: true)
    let server = "desk.example.org"
    try await rig.store.authorize(fourth.publicKey, access: .view, route: .mesh(server),
                                  token: UUID().uuidString, firstPairing: true)
    let book = try await rig.store.load()
    var env = rig.environment
    let plans = env.endpoints(book.grants, permission: .control)
    #expect(plans.count == 2)
    let local = HostEndpoint.local(address: rig.route.address, grants: [rig.phone.publicKey: .control, third.publicKey: .view])
    #expect(plans[rig.route.address] == local)
    let pair = try host.pairID(with: fourth.publicKey, hosting: true)
    #expect(plans[pair]?.devices == [fourth.publicKey])
    var late: HostEnvironment.Ready?
    env.standby = { _, endpoint, ready in
        if endpoint == local { late = ready }
        await ready()
        try await Task.sleep(for: .seconds(60))
        throw CancellationError()
    }
    let model = DeskModel(store: rig.store, environment: env)
    defer { rig.cleanup(model) }
    await model.load()
    try await rig.until { model.ready.count == 3 }
    let previous = try #require(late)
    await model.revoke(rig.phone.publicKey)
    try await rig.until { model.ready.count == 2 }
    await previous()
    #expect(!model.ready.contains(rig.phone.publicKey))
    #expect(model.ready == [third.publicKey, fourth.publicKey])
    let original = model.grants[fourth.publicKey]?.registration
    let success = await model.renew(server: server, token: UUID().uuidString)
    #expect(success)
    #expect(model.grants[fourth.publicKey]?.registration != original)
    #expect(model.grants[fourth.publicKey]?.registration?.room == pair)
    #expect(model.grants[fourth.publicKey]?.access == .view)
    #expect(model.grants[third.publicKey] == book.grants[third.publicKey])
    await model.setPaused(true)
    await previous()
    #expect(model.ready.isEmpty)
}

@MainActor
@Test func switchingToAnInvitationAwaitsListenerShutdown() async throws {
    let rig = LocalRig()
    try await rig.store.authorize(rig.phone.publicKey, access: .view, route: rig.route, firstPairing: true)
    var environment = rig.environment
    var released = false
    var overlapped = false
    environment.standby = { _, _, ready in
        await ready()
        try? await Task.sleep(for: .seconds(60))
        // Simulate the system callback arriving after the task gets cancelled.
        await Task { try? await Task.sleep(for: .milliseconds(90)) }.value
        released = true
        throw CancellationError()
    }
    environment.invitation = { _, _, _, ready in
        overlapped = !released
        await ready()
        try await Task.sleep(for: .seconds(60))
        throw CancellationError()
    }
    let model = DeskModel(store: rig.store, environment: environment)
    defer { rig.cleanup(model) }
    await model.load()
    try await rig.until { !model.ready.isEmpty }
    model.host(desktop: TestScreen(), route: rig.route, token: "", knownOnly: false)
    let session = try #require(model.session)
    try await waitFor(.waiting, on: session)
    #expect(!overlapped)
}

@MainActor
@Test func closingATemporaryControlSessionKeepsOnlyTheStoredViewGrant() async throws {
    let rig = LocalRig()
    let model = try await rig.model(.view)
    defer { rig.cleanup(model) }
    try await rig.until { model.ready.contains(rig.phone.publicKey) }
    let screen = TestScreen()
    model.host(desktop: screen, route: rig.route, token: "", knownOnly: true)
    let host = try #require(model.session)
    try await waitFor(.waiting, on: host)
    let viewer = try rig.connect(model)
    defer { viewer.stop() }
    try await waitFor(.verify, on: viewer)
    viewer.confirm(.control)
    try await waitFor(.review, on: host)
    host.confirm(.control)
    try await waitFor(.live, on: host)
    #expect(screen.capturing)
    model.closeWindow()
    #expect(host.phase == .ended)
    #expect(!screen.capturing)
    #expect(try await rig.store.load().grants[rig.phone.publicKey]?.access == .view)
}
