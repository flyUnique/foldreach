import Foundation
import Network
import Testing
import ReachCore
@testable import ReachMesh

@Test func secureLoopback() async throws {
    let host = Identity()
    let guest = Identity()
    let invite = Invite(host: host.publicKey, route: .lan("10.0.0.1"))
    let listener = try Listener(address: "127.0.0.1", port: 0)
    let port = try await listener.start()
    async let incoming = Mesh.accept(try await listener.take(), identity: host,
                                    ticket: Ticket(invite: invite, known: []), ice: nil)
    let outgoing = try await Mesh.request(Wire("127.0.0.1", port: port), identity: guest,
                                          host: host.publicKey, secret: invite.secret, mode: .control)
    let accepted = try await incoming
    defer { outgoing.close(); accepted.close() }
    #expect(accepted.key == guest.publicKey)
    #expect(accepted.code == outgoing.code)
    #expect(accepted.mode == .control)
    try await outgoing.send(.confirm)
    #expect(try await accepted.receive() == .confirm)
    try await accepted.send(.grant(.view))
    #expect(try await outgoing.receive() == .grant(.view))
    try await accepted.send(.decline)
    await #expect(throws: ReachError.declined) { try await outgoing.receive() }
}

@Test func rejectInvalidSecret() async throws {
    let host = Identity()
    let invite = Invite(host: host.publicKey, route: .lan("10.0.0.1"))
    let listener = try Listener(address: "127.0.0.1", port: 0)
    let port = try await listener.start()
    let accept = Task {
        try await Mesh.accept(try await listener.take(), identity: host,
                              ticket: Ticket(invite: invite, known: []), ice: nil)
    }
    await #expect(throws: (any Error).self) {
        try await Mesh.request(Wire("127.0.0.1", port: port), identity: Identity(),
                               host: host.publicKey, secret: Data(repeating: 0, count: 32), mode: .view)
    }
    await #expect(throws: ReachError.unauthorized) { try await accept.value }
}

@Test func countersBindDirectionAndSession() throws {
    let a = Identity(), b = Identity(), c = Identity(), d = Identity()
    let sender = try Cipher(local: a, remote: b.publicKey, ephemeral: c, other: d.publicKey, host: true)
    let receiver = try Cipher(local: b, remote: a.publicKey, ephemeral: d, other: c.publicKey, host: false)
    let message = try sender.seal(.confirm, index: 0)
    #expect(try receiver.open(message, index: 0) == .confirm)
    #expect(throws: (any Error).self) { try receiver.open(message, index: 1) }
    #expect(throws: (any Error).self) { try sender.open(message, index: 0) }
    let other = try Cipher(local: b, remote: a.publicKey, ephemeral: Identity(), other: c.publicKey, host: false)
    #expect(throws: (any Error).self) { try other.open(message, index: 0) }
    var tampered = message
    tampered[12] ^= 1
    #expect(throws: (any Error).self) { try receiver.open(tampered, index: 0) }
}

@Test func unattendedAuthenticationRejectsUnknownPeersAndExpiredCodes() async throws {
    let host = Identity(), viewer = Identity()
    let listener = try Listener(address: "127.0.0.1", port: 0)
    let port = try await listener.start()
    let grants: [Data: Access] = [viewer.publicKey: .control]
    let service = Task {
        try await Mesh.waitForAuthorizedViewer(listener, identity: host, grants: grants)
    }
    defer { service.cancel() }
    for (device, secret) in [(Identity(), nil as Data?), (viewer, Data(repeating: 42, count: 32))] {
        await #expect(throws: (any Error).self) {
            try await Mesh.request(Wire("127.0.0.1", port: port), identity: device, host: host.publicKey,
                                   secret: secret, mode: .control)
        }
    }
    let outgoing = try await Mesh.request(Wire("127.0.0.1", port: port), identity: viewer, host: host.publicKey,
                                          secret: nil, mode: .view)
    let channel = try await service.value
    defer { channel.close(); outgoing.close() }
    #expect(channel.automatic == .view)
    #expect(outgoing.automatic == .view)
    #expect(channel.key == viewer.publicKey)
    #expect(channel.code == outgoing.code)
}

@Test func stalledUnauthenticatedSocketDoesNotBlockTheAuthorizedDevice() async throws {
    let host = Identity(), viewer = Identity()
    let listener = try Listener(address: "127.0.0.1", port: 0)
    let port = try await listener.start()
    let slow = try Wire("127.0.0.1", port: port)
    try await slow.write(viewer.publicKey + Identity().publicKey)
    defer { slow.close() }
    let service = Task {
        try await Mesh.waitForAuthorizedViewer(listener, identity: host, grants: [viewer.publicKey: .view])
    }
    defer { service.cancel() }
    _ = try await slow.read()
    let viewerSocket = try Wire("127.0.0.1", port: port)
    let channel = try await within(.seconds(2)) {
        try await Mesh.request(viewerSocket, identity: viewer, host: host.publicKey, secret: nil, mode: .control)
    }
    defer { channel.close() }
    let inbound = try await service.value
    defer { inbound.close() }
    #expect(inbound.automatic == .view)
    #expect(channel.automatic == .view)
}

@Test func cancellingOnlineListenerReleasesTheSamePort() async throws {
    let first = try Listener(address: "127.0.0.1", port: 0)
    let port = try await first.start()
    let service = Task {
        try await Mesh.waitForAuthorizedViewer(first, identity: Identity(), grants: [Identity().publicKey: .control])
    }
    try await Task.sleep(for: .milliseconds(50))
    service.cancel()
    await #expect(throws: (any Error).self) { try await service.value }
    let next = try Listener(address: "127.0.0.1", port: port)
    #expect(try await next.start() == port)
}

@Test func lateRegistrationRepliesAreDropped() async throws {
    let listener = try Listener(address: "127.0.0.1", port: 0)
    let port = try await listener.start()
    let client = try Wire("127.0.0.1", port: port)
    let server = try await listener.take()
    defer { server.close(); client.close() }
    await #expect(throws: ReachError.timeout) {
        try await within(.milliseconds(100)) { try await client.read() }
    }
    await #expect(throws: (any Error).self) { try await server.read() }
}

@Test func theOldInteractiveProtocolCannotAccidentallyOptIntoResume() throws {
    enum Legacy: Codable, Equatable {
        case request(Data?, Access)
        case verify
    }
    let legacy = try JSONEncoder().encode(Legacy.request(nil, .control))
    let request = try JSONDecoder().decode(Signal.self, from: legacy)
    #expect(request == .request(nil, .control))
    let newRequest = try JSONEncoder().encode(Signal.request(nil, .view, supportsResume: true))
    #expect(try JSONDecoder().decode(Legacy.self, from: newRequest) == .request(nil, .view))
    let resume = try JSONEncoder().encode(Signal.resume(.control))
    #expect(throws: (any Error).self) { try JSONDecoder().decode(Legacy.self, from: resume) }
}
