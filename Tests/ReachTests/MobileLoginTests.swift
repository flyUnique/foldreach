import Foundation
import Testing
@testable import ReachMobileLogin
@testable import ReachMesh

@MainActor
@Test func mobileLoginCancelsPendingAuthorizationWithoutSendingCredentials() async throws {
    let login = AppleLoginViewer()
    let listener = try Listener(address: "127.0.0.1", port: 0)
    let port = try await listener.start()
    login.connect(port: port)
    defer { login.stop() }
    let wire = try await within(.seconds(5)) { try await listener.take() }
    defer { wire.close() }
    try await wire.writeStream(Data("RFB 003.889\n".utf8))
    _ = try await within(.seconds(5)) { try await wire.exact(12) }
    try await wire.writeStream(Data([1, 30]))
    let type = try await within(.seconds(5)) { try await wire.exact(1) }
    #expect(type == Data([30]))
    // Only the envelope is needed to exercise the prompt. This request is cancelled.
    try await wire.writeStream(Data([0, 2, 0, 64]) + Data(repeating: 4, count: 128))
    for _ in 0..<80 where login.stage == .connecting { try await Task.sleep(for: .milliseconds(25)) }
    #expect(login.stage == .credentials)
    #expect(login.frame == nil)
    login.respond(user: "", password: "")
    #expect(login.stage == .credentials)
    login.stop()
    #expect(login.stage == .closed)
    #expect(login.frame == nil)
    let closed = try await within(.seconds(3)) {
        do { _ = try await wire.exact(1); return false }
        catch { try Task.checkCancellation(); return true }
    }
    #expect(closed)
}

@MainActor
@Test func mobileLoginRefusesLegacyVNCPasswordAndCannotReopen() async throws {
    let login = AppleLoginViewer()
    let listener = try Listener(address: "127.0.0.1", port: 0)
    let port = try await listener.start()
    login.connect(port: port)
    defer { login.stop() }
    let wire = try await within(.seconds(5)) { try await listener.take() }
    defer { wire.close() }
    try await wire.writeStream(Data("RFB 003.008\n".utf8))
    _ = try await within(.seconds(5)) { try await wire.exact(12) }
    try await wire.writeStream(Data([1, 2]) + Data(count: 16))
    for _ in 0..<80 where login.stage == .connecting { try await Task.sleep(for: .milliseconds(25)) }
    #expect(login.stage == .failed)
    #expect(login.frame == nil)
    login.stop()
    login.connect(port: port)
    #expect(login.stage == .closed)
}

@MainActor
@Test func mobileLoginNeverTruncatesFields() {
    #expect(!AppleLoginViewer.validField(""))
    #expect(!AppleLoginViewer.validField("abc\0x"))
    #expect(AppleLoginViewer.validField(String(repeating: "字", count: 21)))
    #expect(!AppleLoginViewer.validField(String(repeating: "字", count: 22)))
    #expect(!AppleLoginViewer.validField(String(repeating: "a", count: 64)))
}
