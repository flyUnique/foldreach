import CryptoKit
import Foundation
import Testing
import ReachCore
import ReachRTC
@testable import ReachMesh

/// Public synthetic fixtures only. Compare a digest rather than logging pairing material.
@Test func crossPlatformKeyScheduleAndWireCases() throws {
    let keys = try [7, 13, 23, 41].map { try Identity(raw: Data(repeating: UInt8($0), count: 32)) }
    let host = keys[0], viewer = keys[1]
    let cipher = try Cipher(local: host, remote: viewer.publicKey, ephemeral: keys[2],
                            other: keys[3].publicKey, host: true)
    let registration = try Registration(host: host, viewer: viewer.publicKey, token: String(repeating: "t", count: 32))
    let material = [cipher.code, registration.room, registration.proof].joined(separator: ":")
    #expect(Identity.fingerprint(Data(material.utf8)) == "917f24d146b42dbea9e4ec37268de61ee3e34f9341eba654cfd75f1d580c162d")
    let decoder = JSONDecoder()
    let request = Data(#"{"request":{"_1":"control","supportsResume":true,"supportsLogin":true}}"#.utf8)
    #expect(try decoder.decode(Signal.self, from: request) == .request(nil, .control, supportsResume: true, supportsLogin: true))
    let key = Data(#"{"input":{"_0":{"key":{"_0":36,"_1":true,"_2":0}}}}"#.utf8)
    guard case .input(.key(36, true, 0)) = try decoder.decode(Message.self, from: key) else {
        Issue.record("Keyboard event does not match the native protocol")
        return
    }
    guard case .login(.attached) = try decoder.decode(Message.self, from: Data(#"{"login":{"_0":{"attached":{}}}}"#.utf8)) else {
        Issue.record("Login handoff does not match the native protocol")
        return
    }
}
