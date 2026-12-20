import Foundation
import Testing
import ReachCore

@Test func rdpEndpointUsesMicrosoftDefaultPortAndURI() throws {
    let endpoint = try NativeRemoteEndpoint(kind: .rdp, host: "192.168.1.20")
    #expect(endpoint.port == 3389)
    #expect(endpoint.rdpURI == "rdp://full%20address=s%3A192.168.1.20%3A3389")
    #expect(URL(string: endpoint.rdpURI) != nil)
}

@Test func rdpEndpointAllowsAnExplicitPortWithoutCredentials() throws {
    let endpoint = try NativeRemoteEndpoint(kind: .rdp, host: "10.20.30.40", port: 3390)
    #expect(endpoint.port == 3390)
    #expect(endpoint.rdpURI == "rdp://full%20address=s%3A10.20.30.40%3A3390")
}

@Test func vncAndScreenSharingUseTheSystemDefaultPort() throws {
    let vnc = try NativeRemoteEndpoint(kind: .vnc, host: "172.16.0.4")
    let screenSharing = try NativeRemoteEndpoint(kind: .screenSharing, host: "100.64.12.9")
    #expect(vnc.port == 5900)
    #expect(vnc.vncURI == "vnc://172.16.0.4:5900")
    #expect(screenSharing.port == 5900)
    #expect(screenSharing.vncURI == "vnc://100.64.12.9:5900")
}

@Test func nativeEndpointRejectsPublicLoopbackAndMalformedAddresses() {
    for address in ["8.8.8.8", "127.0.0.1", "192.168.1.01", "192.168.1", "host.local"] {
        #expect(throws: ReachError.invalid) {
            try NativeRemoteEndpoint(kind: .rdp, host: address)
        }
    }
}
