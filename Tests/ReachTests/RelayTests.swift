import Foundation
import Network
import Testing
import ReachCore
@testable import ReachMesh
import ReachRTC
import ReachMobileLogin
@testable import ReachWorkspace

/// Trust only the temporary certificate in this test connection. System trust is untouched.
func testSocket(_ certificate: Data) throws -> Wire {
    let tls = NWProtocolTLS.Options()
    sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, "localhost")
    sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
    sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
        guard let anchor = SecCertificateCreateWithData(nil, certificate as CFData) else { complete(false); return }
        let local = sec_trust_copy_ref(trust).takeRetainedValue()
        SecTrustSetAnchorCertificates(local, [anchor] as CFArray)
        SecTrustSetAnchorCertificatesOnly(local, true)
        complete(SecTrustEvaluateWithError(local, nil))
    }, .global())
    return Wire(NWConnection(host: "127.0.0.1", port: 46173, using: NWParameters(tls: tls)))
}

enum RelayFlow: CaseIterable, Sendable { case manual, deviceID, unattended, locked, mobileSession }

@Test(.enabled(if: ProcessInfo.processInfo.environment["FOLDREACH_TEST_CERT"] != nil),
      .serialized, arguments: RelayFlow.allCases)
@MainActor
func coordinatedTURN(flow: RelayFlow) async throws {
    let byID = flow == .deviceID
    let unattended = flow != .manual && !byID
    let env = ProcessInfo.processInfo.environment
    let certificate = try Data(contentsOf: URL(fileURLWithPath: #require(env["FOLDREACH_TEST_CERT"])))
    let token = try #require(env["HOST_TOKEN"])
    let host = Identity(), viewer = Identity()
    let registration = try Registration(host: host, viewer: viewer.publicKey, token: token)
    let pair = try viewer.pairID(with: host.publicKey, hosting: false)
    let invite = Invite(host: host.publicKey, route: .mesh("desk.example.org"))
    let ready = AsyncStream<Void>.makeStream()
    let listener = Task {
        defer { ready.continuation.finish() }
        if unattended {
            let socket = try testSocket(certificate)
            let ice = try await Mesh.registerOnline(socket, registration: registration) {
                ready.continuation.yield(())
            }
            return try await Mesh.authenticate(socket, identity: host, ice: ice, grants: [viewer.publicKey: .control])
        }
        let (socket, ice) = try await Mesh.register(testSocket(certificate), host: host.publicKey, token: token,
                                                    allowsDeviceID: byID) {
            ready.continuation.yield(())
        }
        return try await Mesh.accept(socket, identity: host, ticket: Ticket(invite: invite, known: [], allowsDeviceID: byID), ice: ice)
    }
    defer { listener.cancel() }
    for await _ in ready.stream { break }
    let before = try await Mesh.presence(testSocket(certificate), pair: pair)
    try #require(before == unattended)
    if flow == .unattended {
        // Wait across the coordinator's real 20 s ping and 8 s reply deadline.
        try await Task.sleep(for: .seconds(29))
        let stillOnline = try await Mesh.presence(testSocket(certificate), pair: pair)
        try #require(stillOnline)
    }
    let mode: Access = unattended || byID ? .control : .view
    let outbound: ReachMesh.Channel
    if byID {
        outbound = try await Mesh.joinByID(testSocket(certificate), identity: viewer,
                                           deviceID: Peer(key: host.publicKey, route: nil).id, mode: mode)
        #expect(outbound.key == host.publicKey)
        #expect(!outbound.supportsLogin)
    } else {
        let (socket, ice) = try await Mesh.register(testSocket(certificate), host: host.publicKey,
                                                   token: nil, pair: unattended ? pair : nil, ready: {})
        #expect(ice == nil)
        outbound = try await Mesh.request(socket, identity: viewer, host: host.publicKey,
                                          secret: unattended ? nil : invite.secret, mode: mode, mesh: true)
    }
    let inbound = try await listener.value
    defer { inbound.close(); outbound.close() }
    #expect(inbound.automatic == (unattended ? .control : nil))
    #expect(outbound.automatic == inbound.automatic)
    let remaining = try await Mesh.presence(testSocket(certificate), pair: pair)
    #expect(!remaining)
    #expect(inbound.code == outbound.code)
    if flow == .mobileSession {
        try await mobileLockSession(hostChannel: inbound, viewerChannel: outbound)
        return
    }
    try await outbound.send(.confirm)
    try #require(try await inbound.receive() == .confirm)
    let accounts = try #require(inbound.accounts)
    let viewerICE: ICE
    if flow == .locked {
        try #require(inbound.supportsLogin && outbound.supportsLogin)
        try await inbound.send(.systemLogin(accounts.viewer))
        guard case .systemLogin(let ice?) = try await outbound.receive() else { throw ReachError.invalid }
        viewerICE = ice
    } else {
        try await inbound.send(.grant(mode, accounts.viewer))
        guard case .grant(let granted, let ice?, _) = try await outbound.receive(), granted == mode
        else { throw ReachError.invalid }
        viewerICE = ice
    }
    func local(_ account: ICE) -> ICE {
        ICE(server: "127.0.0.1", user: account.user, password: account.password, relayOnly: account.relayOnly)
    }
    let hostICE = accounts.host
    try #require(hostICE.relayOnly && viewerICE.relayOnly)
    let sender = try Media(host: true, ice: local(hostICE))
    let receiver = try Media(host: false, ice: local(viewerICE))
    defer { sender.close(); receiver.close() }
    let offer = try await sender.offer()
    try #require(offer.contains(" typ relay"))
    #expect(!offer.contains(" typ host"))
    try await inbound.send(.offer(offer, 640, 360))
    guard case .offer(let sdp, _, _) = try await outbound.receive() else { throw ReachError.invalid }
    try await outbound.send(.answer(receiver.answer(sdp)))
    guard case .answer(let answer) = try await inbound.receive() else { throw ReachError.invalid }
    try await sender.finish(answer)
    inbound.close()
    outbound.close()
    for _ in 0..<160 where !receiver.isOpen || !sender.isOpen { try await Task.sleep(for: .milliseconds(50)) }
    try #require(receiver.isOpen && sender.isOpen)
    if flow == .locked {
        // Exercise the same reliable channel used during a real login. The two
        // synthetic endpoints exchange no desktop content or credentials.
        try sender.send(.login(.ready))
        let packet = Data(repeating: 0x5a, count: 16384)
        try sender.sendScreenSharing(packet)
        try await within(.seconds(8)) { [events = receiver.events] in
            var ready = false
            for await event in events {
                if case .login(.ready) = event { ready = true }
                if case .screenSharing(let bytes) = event {
                    guard ready, bytes == packet else { throw ReachError.invalid }
                    return
                }
            }
            throw ReachError.closed
        }
        try receiver.send(.login(.acknowledge))
        try receiver.sendScreenSharing(Data([0x12, 0x34]))
        try await within(.seconds(8)) { [events = sender.events] in
            var acknowledged = false
            for await event in events {
                if case .login(.acknowledge) = event { acknowledged = true }
                if case .screenSharing(let bytes) = event {
                    guard acknowledged, bytes == Data([0x12, 0x34]) else { throw ReachError.invalid }
                    return
                }
            }
            throw ReachError.closed
        }
    }
    try receiver.send(mode == .control ? .input(.key(36, true, 0)) : .heartbeat)
    let received = Task {
        for await event in sender.events {
            if case .heartbeat = event, mode == .view { return true }
            if case .input = event, mode == .control { return true }
        }
        return false
    }
    try await verifyVideo(host: sender, viewer: receiver)
    received.cancel()
    #expect(await received.value)
}

@MainActor
private final class TestPhone: LoginEndpoint {
    let viewer = AppleLoginViewer()

    func open() async throws -> ScreenSharingSocket {
        try await ScreenSharingSocket.controller { [viewer] port in viewer.connect(port: port) }
    }

    func stop() { viewer.stop() }
}

@MainActor
private func mobileLockSession(hostChannel: Channel, viewerChannel: Channel) async throws {
    // The coordinator validates its configured domain. Only the test's media
    // factory substitutes the local Docker address after signaling completes.
    let localMedia: @MainActor (Bool, ICE?) throws -> Media = { host, account in
        guard let account, account.relayOnly else { throw ReachError.invalid }
        let local = ICE(server: "127.0.0.1", user: account.user, password: account.password, relayOnly: true)
        return try Media(host: host, ice: local)
    }
    let screen = TestScreen(), service = SyntheticLogin(), phone = TestPhone()
    let host = Session(desktop: screen, locked: true, makeMedia: localMedia)
    let viewer = Session(desktop: nil, makeMedia: localMedia)
    var checks = 0
    host.authorizeResume = { _ in checks += 1 }
    host.makeLogin = { service }
    viewer.makeLogin = { phone }
    defer { host.stop(); viewer.stop() }
    host.begin { hostChannel }
    viewer.begin { viewerChannel }
    try await waitFor(.login, on: host)
    try await waitFor(.login, on: viewer)
    for _ in 0..<100 where service.external == nil { try await Task.sleep(for: .milliseconds(25)) }
    let wire = try #require(service.external)
    try await within(.seconds(6)) {
        try await wire.writeStream(Data("RFB 003.889\n".utf8))
        guard try await wire.exact(12) == Data("RFB 003.008\n".utf8) else { throw ReachError.invalid }
        try await wire.writeStream(Data([1, 30]))
        guard try await wire.exact(1) == Data([30]) else { throw ReachError.invalid }
        try await wire.writeStream(Data([0, 2, 0, 64]) + Data(repeating: 4, count: 128))
    }
    for _ in 0..<100 where phone.viewer.stage == .connecting { try await Task.sleep(for: .milliseconds(25)) }
    try #require(phone.viewer.stage == .credentials)
    #expect(checks == 2 && !screen.capturing)
    #expect(host.relayed == true && viewer.relayed == true)
    let before = try #require(viewer.media)
    // Simulate the local user unlocking. The pending challenge must be
    // cancelled, without ever submitting a credential to the fixture.
    host.consoleDidUnlock()
    try await waitFor(.live, on: host)
    try await waitFor(.live, on: viewer)
    #expect(checks == 3 && screen.capturing)
    #expect(service.stopped && phone.viewer.stage == .closed)
    #expect(viewer.media === before)
    viewer.send(.key(36, true, 0))
    try await verifyVideo(host: try #require(host.media), viewer: before)
    #expect(screen.inputs == [.key(36, true, 0)])
}
