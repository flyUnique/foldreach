import Foundation
import Testing
import ReachCore
@testable import ReachMesh
import ReachRTC
@testable import ReachWorkspace

@MainActor
final class TestScreen: Desktop {
    let size = CGSize(width: 1920, height: 1080)
    var capturing = false
    var inputs: [Input] = []

    func start(_ source: FrameSource, control: Bool, stopped: @escaping @MainActor @Sendable () -> Void) async throws {
        capturing = true
    }

    func stop() { capturing = false }
    func apply(_ input: Input) { inputs.append(input) }
}

@MainActor
func waitFor(_ phase: Session.Phase, on session: Session) async throws {
    for _ in 0..<200 {
        if session.phase == phase { return }
        // A terminal session cannot become live again. Report the bounded
        // reason immediately, without including channel or pairing details.
        try #require(session.phase != .ended,
                     "Waiting for \(phase), hosting=\(session.hosting), reason=\(String(describing: session.failure))")
        try await Task.sleep(for: .milliseconds(50))
    }
    try #require(session.phase == phase)
}

@MainActor
@Test(arguments: [Access.view, Access.control, nil] as [Access?])
func approvalBeforeCapture(grant: Access?) async throws {
    let screen = TestScreen()
    let host = Session(desktop: screen)
    let viewer = Session(desktop: nil)
    defer { host.stop(); viewer.stop() }
    let computer = Identity(), phone = Identity()
    let invite = Invite(host: computer.publicKey, route: .lan("10.0.0.1"))
    let listener = try Listener(address: "127.0.0.1", port: 0)
    let port = try await listener.start()
    host.begin {
        try await Mesh.accept(try await listener.take(), identity: computer,
                              ticket: Ticket(invite: invite, known: []), ice: nil)
    }
    viewer.begin {
        try await Mesh.request(Wire("127.0.0.1", port: port), identity: phone,
                               host: computer.publicKey, secret: invite.secret, mode: .control)
    }
    try await waitFor(.verify, on: viewer)
    try await waitFor(.verify, on: host)
    #expect(viewer.code == host.code)
    #expect(!screen.capturing)
    viewer.confirm(.control)
    try await waitFor(.review, on: host)
    #expect(!screen.capturing)
    guard let grant else {
        host.decline()
        try await waitFor(.ended, on: viewer)
        #expect(!screen.capturing)
        #expect(viewer.failure == .declined)
        return
    }
    host.confirm(grant)
    try await waitFor(.live, on: host)
    try await waitFor(.live, on: viewer)
    #expect(screen.capturing)
    #expect(viewer.access == grant)
    #expect(viewer.relayed == false)
    let input = Input.key(36, true, 0)
    try viewer.media?.send(.input(input))
    try await Task.sleep(for: .milliseconds(150))
    #expect(screen.inputs == (grant == .control ? [input] : []))
    host.stop()
    #expect(!screen.capturing)
    try await waitFor(.ended, on: viewer)
}

@MainActor
@Test func cancelDuringSetupDoesNotResurrectSession() async throws {
    let session = Session(desktop: nil)
    session.begin {
        try? await Task.sleep(for: .milliseconds(100))
        throw ReachError.invalid
    }
    session.stop()
    try await Task.sleep(for: .milliseconds(150))
    #expect(session.phase == .ended)
    #expect(session.failure == nil)
}

@MainActor
@Test func bookRejectsSelfAndUnknownReentry() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let book = DeskModel(store: .init(folder: folder))
    await book.load()
    let me = try #require(book.identity)
    let route = Route.lan("192.168.10.7")
    book.join(Peer(key: me.publicKey, route: route), secret: Data(count: 32), mode: .view)
    #expect(book.session == nil)
    #expect(book.notice != nil)
    book.join(Peer(key: Identity().publicKey, route: route), secret: nil, mode: .view)
    #expect(book.session == nil)
}

@MainActor
@Test(arguments: [true, false])
func cancellationReachesTheOtherConfirmationScreen(whileVerifying: Bool) async throws {
    let screen = TestScreen()
    let host = Session(desktop: screen)
    let viewer = Session(desktop: nil)
    defer { host.stop(); viewer.stop() }
    let computer = Identity(), phone = Identity()
    let invite = Invite(host: computer.publicKey, route: .lan("10.0.0.1"))
    let listener = try Listener(address: "127.0.0.1", port: 0)
    let port = try await listener.start()
    host.begin {
        try await Mesh.accept(try await listener.take(), identity: computer,
                              ticket: Ticket(invite: invite, known: [phone.publicKey]), ice: nil)
    }
    viewer.begin {
        try await Mesh.request(Wire("127.0.0.1", port: port), identity: phone,
                               host: computer.publicKey, secret: nil, mode: .view)
    }
    try await waitFor(.verify, on: viewer)
    if whileVerifying {
        host.decline()
    } else {
        viewer.confirm(.view)
        try await waitFor(.review, on: host)
        viewer.stop()
    }
    for _ in 0..<30 where viewer.phase != .ended || host.phase != .ended {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(viewer.phase == .ended)
    #expect(host.phase == .ended)
    #expect(!screen.capturing)
}
