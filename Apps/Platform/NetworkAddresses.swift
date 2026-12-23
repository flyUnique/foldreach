#if os(macOS)
import Darwin
import Foundation
import ReachCore

enum NetworkAddresses {
    private struct Address {
        var name: String
        var value: String
        var netmask: String
    }

    static func available() -> [String] {
        interfaces().map(\.value)
    }

    /// Returns private IPv4 hosts on the local interfaces for a bounded
    /// recognizable-service discovery pass. Networks larger than `maxHosts`
    /// are skipped so a manual scan cannot turn into an unbounded port scan.
    static func lanScanTargets(maxHosts: Int = 65_534) -> [String] {
        guard maxHosts > 0 else { return [] }
        let local = interfaces()
        var targets = Set<String>()
        for address in local {
            guard let ip = ipv4(address.value), let mask = ipv4(address.netmask) else { continue }
            let network = ip & mask
            let broadcast = network | ~mask
            guard broadcast > network + 1 else { continue }
            let hostCount = UInt64(broadcast - network - 1)
            guard hostCount <= UInt64(maxHosts) else { continue }
            for value in (network + 1)..<broadcast {
                let host = dotted(value)
                if Route.lan(host).valid { targets.insert(host) }
            }
        }
        return targets.sorted()
    }

    static func rdpScanTargets(maxHosts: Int = 65_534) -> [String] {
        lanScanTargets(maxHosts: maxHosts)
    }

    /// Return a single private IPv4 address entered by the user for a routed
    /// discovery pass. Hostnames and public addresses stay out of the probe
    /// path, and the returned value is normalized for the scanner.
    static func scanAddress(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, ipv4(value) != nil, Route.lan(value).valid else { return nil }
        return value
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
            guard let maskSocket = interface.ifa_netmask,
                  maskSocket.pointee.sa_family == AF_INET,
                  let address = numericAddress(socket),
                  let netmask = numericAddress(maskSocket), Route.lan(address).valid,
                  !addresses.contains(where: { $0.value == address }) else { continue }
            addresses.append(Address(name: String(cString: interface.ifa_name), value: address,
                                     netmask: netmask))
        }
        return addresses
    }

    private static func numericAddress(_ socket: UnsafeMutablePointer<sockaddr>) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(socket, socklen_t(socket.pointee.sa_len), &buffer, socklen_t(buffer.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func ipv4(_ value: String) -> UInt32? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let bytes = parts.compactMap { UInt8($0) }
        guard bytes.count == 4, bytes.map(String.init).joined(separator: ".") == value else { return nil }
        return bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private static func dotted(_ value: UInt32) -> String {
        [value >> 24, value >> 16, value >> 8, value].map { String($0 & 0xff) }.joined(separator: ".")
    }
}
#endif
