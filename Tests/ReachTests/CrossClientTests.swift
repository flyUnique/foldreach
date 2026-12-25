import CoreVideo
import Foundation
import Testing
import ReachCore
import ReachStorage
@testable import ReachRTC
@testable import ReachMesh
@testable import ReachWorkspace

// Only launched by web/tests/interop.mjs. The test runner and Swift exchange ephemeral
// invitations on an isolated loopback socket. Nothing is copied to a log or clipboard.
struct Step: Codable, Sendable {
    let step: String
    var port: UInt16?
    var value: String?

    init(_ step: String, port: UInt16? = nil, value: String? = nil) {
        self.step = step
        self.port = port
        self.value = value
    }

    func send(_ runner: Wire) async throws {
        try await runner.write(JSONEncoder().encode(self))
    }

    static func read(_ runner: Wire) async throws -> Step {
        try await within(.seconds(25)) {
            try JSONDecoder().decode(Step.self, from: await runner.read())
        }
    }
}

@MainActor
private func showTestFrames(_ session: Session, on screen: TestScreen, to runner: Wire) async throws {
    try await waitFor(.live, on: session)
    try #require(screen.capturing)
    let source = try #require(session.media?.source)
    var buffer: CVPixelBuffer?
    let result = CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, nil, &buffer)
    try #require(result == kCVReturnSuccess)
    let pixels = try #require(buffer)
    CVPixelBufferLockBaseAddress(pixels, [])
    if let base = CVPixelBufferGetBaseAddress(pixels) {
        memset(base, 0x65, CVPixelBufferGetDataSize(pixels))
    }
    CVPixelBufferUnlockBaseAddress(pixels, [])
    let pump = Task { @MainActor in
        while !Task.isCancelled && screen.capturing {
            source.push(pixels, timestamp: Int64(DispatchTime.now().uptimeNanoseconds))
            try await Task.sleep(for: .milliseconds(40))
        }
    }
    defer { pump.cancel() }
    try await Step(session.access == .control ? "control" : "view").send(runner)
    let received = try await Step.read(runner)
    try #require(received.step == "played")
    if session.access == .control {
        for _ in 0..<100 where !screen.inputs.contains(.key(0, false, 0)) {
            try await Task.sleep(for: .milliseconds(25))
        }
        let keys = screen.inputs.contains(.key(0, true, 0)) && screen.inputs.contains(.key(0, false, 0))
        let clicked = screen.inputs.contains { if case .pointer(.leftDown, _, _) = $0 { true } else { false } }
        try #require(keys && clicked)
    } else {
        try await Task.sleep(for: .milliseconds(150))
        #expect(screen.inputs.isEmpty)
    }
    let env = ProcessInfo.processInfo.environment
    #expect(session.relayed == (env["FOLDREACH_TEST_CERT"] != nil && env["FOLDREACH_ID_DIRECT"] != "1"))
}

@MainActor
private func testLockedClient(_ endpoint: SyntheticLogin, on session: Session, runner: Wire) async throws {
    try await waitFor(.login, on: session)
    for _ in 0..<100 where endpoint.external == nil { try await Task.sleep(for: .milliseconds(30)) }
    let stream = try #require(endpoint.external)
    try await Step("challenge").send(runner)
    let parameters = try await Step.read(runner)
    guard parameters.step == "public", let value = parameters.value,
          let challenge = Data(base64Encoded: value), challenge.count == 512 else { throw ReachError.invalid }
    try await within(.seconds(8)) {
        try await stream.writeStream(Data("RFB 003.889\n".utf8))
        guard try await stream.exact(12) == Data("RFB 003.008\n".utf8) else { throw ReachError.invalid }
        try await stream.writeStream(Data([3, 1, 2, 30]))
        guard try await stream.exact(1) == Data([30]) else { throw ReachError.invalid }
        try await stream.writeStream(Data([0, 2, 1, 0]) + challenge)
    }
    try await Step("login").send(runner)
    let reply = try await Step.read(runner)
    try #require(reply.step == "submitted")
    // This synthetic endpoint only counts the encrypted reply. It never decrypts account fields.
    try await within(.seconds(8)) {
        _ = try await stream.exact(128 + 256)
        try await stream.writeStream(Data(repeating: 0, count: 4))
        guard try await stream.exact(1) == Data([1]) else { throw ReachError.invalid }
        let server = Data([0, 128, 0, 80, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0,
                           0, 0, 0, 4, 84, 101, 115, 116])
        try await stream.writeStream(server)
        _ = try await stream.exact(20) // Client pixel format.
        let patch = Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 32, 0, 16, 0, 0, 0, 0])
        try await stream.writeStream(patch + Data(repeating: 0x65, count: 32 * 16 * 4))
    }
    try await Step("loginDisplay").send(runner)
    let displayed = try await Step.read(runner)
    try #require(displayed.step == "displayed")
}

@MainActor
private func appleHost(_ runner: Wire) async throws {
    let android = ProcessInfo.processInfo.environment["FOLDREACH_ANDROID"] == "1"
    let mobile = ["wechat", "harmonyos"].contains(ProcessInfo.processInfo.environment["FOLDREACH_CLIENT"] ?? "")
    let rig = LocalRig(address: android ? "10.0.2.2" : "10.4.1.2"), endpoint = SyntheticLogin()
    var environment = rig.environment
    environment.makeLogin = { endpoint }
    let model = DeskModel(store: rig.store, environment: environment)
    await model.load()
    defer { rig.cleanup(model) }
    let screen = TestScreen()
    let desktop = InteropDesktop(screen)
    model.host(desktop: desktop, route: rig.route, token: "", knownOnly: false)
    let initial = try #require(model.session)
    try await waitFor(.waiting, on: initial)
    try await Step("invite", port: rig.currentPort, value: try model.invite?.encoded()).send(runner)
    try await waitFor(.verify, on: initial)
    try await Step("verify", value: initial.code).send(runner)
    try await waitFor(.review, on: initial)
    #expect(!screen.capturing && model.grants.isEmpty)
    initial.confirm(.control, persist: true, allowsLogin: true, display: true, audio: true)
    try await showTestFrames(initial, on: screen, to: runner)
    try await testViewerTools(initial, desktop: desktop, runner: runner)
    let key = initial.remoteKey
    try #require(model.grants[key]?.allowsLogin == true)
    if android || mobile {
        try await Step("background").send(runner)
        try await waitFor(.ended, on: initial)
        try #require(!screen.capturing)
    } else {
        initial.stop()
    }
    try await rig.until { model.ready.contains(key) }
    try await Step("resumeView", port: rig.currentPort).send(runner)
    try await rig.until { model.session?.phase == .live }
    let view = try #require(model.session)
    try #require(view.automatic && view.access == .view)
    try await showTestFrames(view, on: #require(rig.screens.last), to: runner)
    model.lock()
    try #require(view.phase == .ended)
    try await rig.until { model.ready.contains(key) }
    try await Step("resumeLocked", port: rig.currentPort).send(runner)
    try await rig.until { model.session?.phase == .login }
    let locked = try #require(model.session)
    let display = try #require(rig.screens.last)
    try await testLockedClient(endpoint, on: locked, runner: runner)
    try #require(!display.capturing && display.inputs.isEmpty)
    model.resume()
    try await showTestFrames(locked, on: display, to: runner)
    try #require(endpoint.stopped)
    await model.revoke(key)
    try #require(locked.phase == .ended && !display.capturing && model.grants.isEmpty)
    try await Step("revoked").send(runner)
}

@MainActor
private func browserHost(_ runner: Wire, certificate: Data? = nil) async throws {
    try await Step("share").send(runner)
    let first = try await Step.read(runner)
    guard let value = first.value else { throw ReachError.invalid }
    let identity = Identity()
    var pinned: Data?
    for attempt in 0..<2 {
        let ready = try await (attempt == 0 ? first : Step.read(runner))
        let viewer = Session(desktop: nil, makeMedia: fixtureMedia)
        defer { viewer.stop() }
        viewer.begin { [pinned] in
            if let certificate {
                let wire = try testSocket(certificate)
                if let pinned {
                    let pair = try identity.pairID(with: pinned, hosting: false)
                    _ = try await Mesh.register(wire, host: pinned, token: nil, pair: pair, ready: {})
                    return try await Mesh.request(wire, identity: identity, host: pinned, secret: nil,
                                                  mode: .control, mesh: true)
                }
                return try await Mesh.joinByID(wire, identity: identity, deviceID: value, mode: .control)
            }
            let invite = try Invite.parse(value)
            let port = try #require(ready.port)
            return try await Mesh.request(Wire("127.0.0.1", port: port), identity: identity, host: invite.host,
                                          secret: attempt == 0 ? invite.secret : nil, mode: .control)
        }
        if attempt == 0 {
            try await waitFor(.verify, on: viewer)
            try await Step("approve", value: viewer.code).send(runner)
            viewer.confirm(.control)
        }
        try await waitFor(.live, on: viewer)
        if let pinned { #expect(viewer.remoteKey == pinned) }
        pinned = viewer.remoteKey
        #expect(viewer.automatic == (attempt == 1))
        try #require(viewer.access == .control)
        let track = try #require(viewer.media?.track)
        let probe = FrameProbe()
        track.add(probe)
        defer { track.remove(probe) }
        let width = try await within(.seconds(8)) {
            for await received in probe.frames.stream { return received }
            throw ReachError.closed
        }
        #expect(width == 640)
        viewer.send(.key(36, true, 0))
        viewer.send(.key(36, false, 0))
        if attempt == 0 { try await testSharingTools(viewer, runner: runner) }
        try await Step(attempt == 0 ? "stopHost" : "pauseHost").send(runner)
        try await waitFor(.ended, on: viewer)
    }
}

@MainActor
private func fixtureMedia(_ host: Bool, _ account: ICE?) throws -> Media {
    let env = ProcessInfo.processInfo.environment
    if env["FOLDREACH_TEST_CERT"] == nil { return try Media(host: host, ice: nil) }
    let forced = env["FOLDREACH_ID_DIRECT"] != "1"
    guard let account, account.relayOnly == forced else { throw ReachError.invalid }
    return try Media(host: host, ice: ICE(server: "127.0.0.1", user: account.user,
                                         password: account.password, relayOnly: forced))
}

@MainActor
private func crossRelay(_ runner: Wire, certificate: Data, token: String) async throws {
    let identity = Identity()
    let invite = Invite(host: identity.publicKey, route: .mesh("desk.example.org"))
    let screen = TestScreen()
    let desktop = InteropDesktop(screen)
    let session = Session(desktop: desktop, makeMedia: fixtureMedia)
    defer { session.stop() }
    session.begin {
        let byID = ProcessInfo.processInfo.environment["FOLDREACH_ID_TEST"] == "1"
        let ticket = Ticket(invite: invite, known: [], allowsDeviceID: byID)
        let (wire, ice) = try await Mesh.register(testSocket(certificate), host: identity.publicKey,
                                                 token: token, allowsDeviceID: byID) {
            if byID {
                try? await Step("deviceID", value: Peer(key: identity.publicKey, route: nil).id).send(runner)
            } else {
                try? await Step("invite", value: try invite.encoded()).send(runner)
            }
        }
        return try await Mesh.accept(wire, identity: identity, ticket: ticket, ice: ice)
    }
    try await waitFor(.verify, on: session)
    try await Step("verify", value: session.code).send(runner)
    try await waitFor(.review, on: session)
    session.confirm(.control, display: true, audio: true)
    try await showTestFrames(session, on: screen, to: runner)
    try await testViewerTools(session, desktop: desktop, runner: runner)
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["FOLDREACH_CROSS_PORT"] != nil))
func crossClientWebRTC() async throws {
    let environment = ProcessInfo.processInfo.environment
    let port = try #require(environment["FOLDREACH_CROSS_PORT"].flatMap(UInt16.init))
    let runner = try Wire("127.0.0.1", port: port)
    defer { runner.close() }
    if let file = environment["FOLDREACH_TEST_CERT"], let token = environment["HOST_TOKEN"] {
        let certificate = try Data(contentsOf: URL(fileURLWithPath: file))
        try await crossRelay(runner, certificate: certificate, token: token)
        if environment["FOLDREACH_ID_TEST"] == "1", environment["FOLDREACH_ANDROID"] != "1",
           environment["FOLDREACH_CLIENT", default: "browser"] == "browser" {
            try await browserHost(runner, certificate: certificate)
        }
    } else {
        try await appleHost(runner)
        if environment["FOLDREACH_ANDROID"] != "1", environment["FOLDREACH_CLIENT", default: "browser"] == "browser" {
            try await browserHost(runner)
        }
    }
    try await Step("done").send(runner)
}
