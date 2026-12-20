#if os(macOS)
import Darwin
import Foundation
import ReachCore

enum NetworkAddresses {
    private struct Address {
        var name: String
        var value: String
    }

    static func available() -> [String] {
        interfaces().map(\.value)
    }

    static func name(for address: String) -> String? {
        interfaces().first { $0.value == address }?.name
    }

    /// Follow DHCP only on the interface selected when the user approved access.
    static func resolve(_ grant: HostGrant) -> String? {
        let candidates = interfaces().filter { grant.interface == nil || $0.name == grant.interface }
        if candidates.contains(where: { $0.value == grant.route.address }) { return grant.route.address }
        guard grant.interface != nil, candidates.count == 1 else { return nil }
        return candidates.first?.value
    }

    private static func interfaces() -> [Address] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(first) }
        var addresses: [Address] = []
        for cursor in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = cursor.pointee
            guard interface.ifa_flags & UInt32(IFF_UP) != 0,
                  let socket = interface.ifa_addr, socket.pointee.sa_family == AF_INET else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(socket, socklen_t(socket.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if Route.lan(address).valid && !addresses.contains(where: { $0.value == address }) {
                addresses.append(Address(name: String(cString: interface.ifa_name), value: address))
            }
        }
        return addresses
    }
}
#endif
