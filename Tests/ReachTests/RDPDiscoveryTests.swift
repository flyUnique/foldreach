import Foundation
import Testing
import ReachCore
import ReachMesh

@Test func rdpDiscoveryUsesTheBoundedX224Probe() {
    #expect(RDPDiscovery.x224Request == Data([
        0x03, 0x00, 0x00, 0x13, 0x0e, 0xe0, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x01, 0x00, 0x08, 0x00, 0x03, 0x00, 0x00, 0x00
    ]))
    #expect(RDPDiscovery.isX224Response(Data([0x03, 0x00, 0x00, 0x0b, 0x06, 0xd0, 0x00])))
    #expect(RDPDiscovery.isX224Response(Data([0x03, 0x00, 0x00, 0x13, 0x0e, 0xd0, 0x00])))
    #expect(!RDPDiscovery.isX224Response(Data([0x03, 0x01, 0x00, 0x0b, 0x06, 0xd0, 0x00])))
    #expect(!RDPDiscovery.isX224Response(Data([0x03, 0x00, 0x00, 0x06, 0x06, 0xd0])))
    #expect(!RDPDiscovery.isX224Response(Data([0x03, 0x00, 0x00, 0x0b, 0x06, 0x70, 0x00])))
    #expect(!RDPDiscovery.isX224Response(Data([0x03, 0x00, 0x00, 0x0b, 0x07, 0xd0, 0x00])))
}

@Test func rdpDiscoveryOnlyAcceptsPrivateIpv4Hosts() throws {
    let host = try RDPDiscoveredHost(host: "192.168.1.20")
    #expect(host.id == "192.168.1.20:3389")
    #expect(throws: ReachError.invalid) { try RDPDiscoveredHost(host: "127.0.0.1") }
    #expect(throws: ReachError.invalid) { try RDPDiscoveredHost(host: "8.8.8.8") }
}

@Test func rdpDiscoveryIgnoresInvalidTargetsWithoutOpeningConnections() async {
    let hosts = await RDPDiscovery.scan(hosts: ["127.0.0.1", "8.8.8.8", "bad"],
                                       timeout: .milliseconds(1))
    #expect(hosts.isEmpty)
}
