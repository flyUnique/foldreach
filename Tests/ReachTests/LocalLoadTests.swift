import Foundation
import Testing
import ReachCore
@testable import ReachMesh

/// Independent loopback pairs share neither a listener nor a device key.
@Test func simultaneousIndependentPairings() async throws {
    try await within(.seconds(5)) {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    let host = Identity(), guest = Identity()
                    let invite = Invite(host: host.publicKey, route: .lan("10.2.1.1"))
                    let listener = try Listener(address: "127.0.0.1", port: 0)
                    let port = try await listener.start()
                    async let incoming = Mesh.accept(try await listener.take(), identity: host,
                                                     ticket: Ticket(invite: invite, known: []), ice: nil)
                    let viewer = try await Mesh.request(Wire("127.0.0.1", port: port), identity: guest,
                                                        host: host.publicKey, secret: invite.secret, mode: .view)
                    let sender = try await incoming
                    defer { viewer.close(); sender.close() }
                    guard viewer.code == sender.code else { throw ReachError.invalid }
                    try await viewer.send(.confirm)
                    guard try await sender.receive() == .confirm else { throw ReachError.invalid }
                }
            }
            try await group.waitForAll()
        }
    }
}

@Test func switchBetweenTemporaryAndPersistentListeners() async throws {
    let host = Identity()
    let guest = Identity()
    var port: UInt16 = 0
    for _ in 0..<75 {
        let listener = try Listener(address: "127.0.0.1", port: port)
        port = try await listener.start()
        let service = Task {
            try await Mesh.waitForAuthorizedViewer(listener, identity: host, grants: [guest.publicKey: .control])
        }
        try await Task.sleep(for: .milliseconds(3))
        service.cancel()
        _ = try? await service.value
    }
}
