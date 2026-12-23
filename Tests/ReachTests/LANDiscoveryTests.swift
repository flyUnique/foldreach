import Foundation
import Testing
import ReachCore
import ReachMesh

@Test func vncDiscoveryRecognizesRFBGreeting() {
    #expect(VNCDiscovery.isRFBResponse(Data("RFB 003.008\n".utf8)))
    #expect(VNCDiscovery.isRFBResponse(Data("RFB 003.003\n".utf8)))
    #expect(!VNCDiscovery.isRFBResponse(Data("RFB 004.000\n".utf8)))
    #expect(!VNCDiscovery.isRFBResponse(Data("HTTP/1.1 200\n".utf8)))
}

@Test func vncDiscoveryOnlyAcceptsPrivateIpv4Hosts() throws {
    let host = try VNCDiscoveredHost(host: "192.168.1.30")
    #expect(host.id == "192.168.1.30:5900")
    #expect(throws: ReachError.invalid) { try VNCDiscoveredHost(host: "127.0.0.1") }
    #expect(throws: ReachError.invalid) { try VNCDiscoveredHost(host: "8.8.8.8") }
}

