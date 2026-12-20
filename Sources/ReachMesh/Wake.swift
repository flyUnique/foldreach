#if os(macOS)
import Darwin
import Foundation
import ReachCore

extension Mesh {
    /// Send one user-requested Wake-on-LAN datagram over the directly connected
    /// private subnet containing the saved host. Never forward to a user-supplied
    /// broadcast address, an arbitrary port or a coordinator.
    public static func wake(_ peer: Peer, packet: WakePacket) throws {
        guard case .lan(let address) = peer.route, Route.lan(address).valid else { throw ReachError.invalid }
        var host = in_addr()
        guard inet_pton(AF_INET, address, &host) == 1 else { throw ReachError.invalid }
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { throw ReachError.unavailable }
        defer { freeifaddrs(first) }
        var matches = [(sockaddr_in, sockaddr_in)]()
        for cursor in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let device = cursor.pointee
            let needed = UInt32(IFF_UP | IFF_BROADCAST)
            guard device.ifa_flags & needed == needed, device.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let endpoint = device.ifa_addr, endpoint.pointee.sa_family == AF_INET,
                  let netmask = device.ifa_netmask, netmask.pointee.sa_family == AF_INET else { continue }
            var local = endpoint.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let ip = local.sin_addr.s_addr
            guard mask != 0, ip != host.s_addr, (host.s_addr & mask) == (ip & mask),
                  (host.s_addr & ~mask) != 0, (host.s_addr & ~mask) != ~mask else { continue }
            local.sin_port = 0
            var target = local
            target.sin_addr.s_addr = ip | ~mask
            target.sin_port = UInt16(9).bigEndian
            matches.append((local, target))
        }
        guard matches.count == 1, var (local, target) = matches.first else { throw ReachError.unavailable }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw ReachError.unavailable }
        defer { close(fd) }
        var yes: Int32 = 1
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &local) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard bound == 0, setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0
        else { throw ReachError.unavailable }
        let sent = withUnsafePointer(to: &target) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { destination in
                packet.bytes.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, destination, length) }
            }
        }
        guard sent == packet.bytes.count else { throw ReachError.unavailable }
    }
}
#endif
