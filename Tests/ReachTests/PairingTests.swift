import Foundation
import Testing
import ReachCore
import ReachStorage

private let local = Route.lan("192.168.1.9")
private let now = Date(timeIntervalSince1970: 1_800_000_000)

@Test func shortLivedInvitation() throws {
    let invite = Invite(host: Identity().publicKey, route: local, now: now)
    let encoded = try invite.encoded()
    #expect(try Invite.parse(" \(encoded)\n", now: now) == invite)
    #expect(throws: ReachError.expired) { try Invite.parse(encoded, now: now.addingTimeInterval(300)) }
    #expect(throws: ReachError.invalid) { try Invite.parse("old:" + encoded, now: now) }
    #expect(throws: ReachError.invalid) { try Invite(host: Data(), route: local).encoded() }
}

@Test func strictRouting() {
    for address in ["127.0.0.1", "8.8.8.8", "999.1.0.1", "localhost", "192.168.1.1/path", "100.128.1.2"] {
        #expect(!Route.lan(address).valid)
    }
    #expect(Route.lan("100.64.0.2").valid)
    #expect(Route.mesh("desk.example.org").valid)
    #expect(!Route.mesh("example.org:80/").valid)
    #expect(!Route.mesh("localhost").valid)
}

@Test func singleUseAndRememberedDevice() throws {
    let viewer = Identity().publicKey
    var ticket = Ticket(invite: Invite(host: Identity().publicKey, route: local, now: now), known: [viewer])
    let secret = ticket.invite.secret
    #expect(ticket.admit(key: Identity().publicKey, secret: nil, now: now) == false)
    #expect(ticket.admit(key: viewer, secret: Data(), now: now) == false)
    #expect(ticket.admit(key: viewer, secret: secret, now: now) == true)
    #expect(ticket.admit(key: viewer, secret: secret, now: now) == false)
    #expect(ticket.admit(key: viewer, secret: nil, now: now) == false)
    var next = Ticket(invite: Invite(host: Identity().publicKey, route: local, now: now), known: [viewer])
    #expect(next.admit(key: viewer, secret: nil, now: now) == true)
    var expired = Ticket(invite: next.invite, known: [viewer])
    #expect(expired.admit(key: viewer, secret: nil, now: now.addingTimeInterval(301)) == false)
}

@Test func controlRequiresBothPartiesAndValidInput() {
    let click = Input.pointer(.leftDown, 0.5, 0.9)
    var gate = InputGate()
    #expect(!gate.accepts(click))
    gate.open(requested: .view, granted: .control)
    #expect(!gate.accepts(click))
    gate.open(requested: .control, granted: .view)
    #expect(!gate.accepts(click))
    gate.open(requested: .control, granted: .control)
    #expect(gate.accepts(click))
    #expect(!gate.accepts(.pointer(.move, .nan, 0)))
    #expect(!gate.accepts(.pointer(.move, 0, 1.01)))
    #expect(!gate.accepts(.key(65535, true, 0)))
    #expect(!gate.accepts(.text(String(repeating: "a", count: 65))))
    gate.close()
    #expect(!gate.accepts(click))
}

@Test func deviceBookSurvivesRestartAndRevocation() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DeviceStore(folder: folder)
    let me = try await store.load().identity
    let peer = Peer(key: Identity().publicKey, route: local)
    try await store.remember(peer)
    let restarted = DeviceStore(folder: folder)
    let loaded = try await restarted.load()
    #expect(loaded.identity.publicKey == me.publicKey)
    #expect(loaded.peers == [peer])
    try await restarted.remove(peer.key)
    #expect(try await store.load().peers.isEmpty)
    let file = folder.appending(path: "devices.db")
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
    try Data([42]).write(to: file)
    await #expect(throws: (any Error).self) { try await store.load() }
    let contents = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    let preserved = try #require(contents.first(where: { $0.lastPathComponent.hasPrefix("devices-corrupt-") }))
    #expect(try Data(contentsOf: preserved) == Data([42]))
}

@Test func knownOnlyWindowRejectsFreshPairing() {
    let known = Identity().publicKey
    let invitation = Invite(host: Identity().publicKey, route: local, now: now)
    var ticket = Ticket(invite: invitation, known: [known], knownOnly: true)
    let unexpected = Identity().publicKey
    #expect(ticket.admit(key: unexpected, secret: invitation.secret, now: now) == false)
    #expect(ticket.admit(key: unexpected, secret: nil, now: now) == false)
    #expect(ticket.admit(key: known, secret: nil, now: now) == true)
}

@Test func deviceIDInvitationRequiresExplicitTemporaryMeshOffer() {
    #expect(Peer.normalizedID(" 12abc-3DE45\n") == "12ABC3DE45")
    for value in ["", "12345", "12345678900", "012345678g", "１２３４５６７８９０", "1234.567890"] {
        #expect(Peer.normalizedID(value) == nil)
    }
    let host = Identity().publicKey, viewer = Identity().publicKey
    let invite = Invite(host: host, route: .mesh("desk.example.org"))
    var manual = Ticket(invite: invite, known: [], allowsDeviceID: true)
    #expect(manual.admit(key: viewer, secret: Data()) == false)
    #expect(manual.admit(key: host, secret: nil) == false)
    #expect(manual.admit(key: viewer, secret: nil) == true)
    #expect(manual.admit(key: viewer, secret: nil) == false)
    var restricted = Ticket(invite: invite, known: [], knownOnly: true, allowsDeviceID: true)
    #expect(restricted.admit(key: viewer, secret: nil) == false)
    var local = Ticket(invite: Invite(host: host, route: .lan("10.0.0.1")), known: [], allowsDeviceID: true)
    #expect(local.admit(key: viewer, secret: nil) == false)
    var expired = Ticket(invite: invite, known: [], allowsDeviceID: true)
    #expect(expired.admit(key: viewer, secret: nil, now: Date().addingTimeInterval(301)) == false)
}
