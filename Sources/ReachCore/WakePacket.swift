import Foundation

/// A manually entered unicast MAC address for a previously paired LAN host.
/// No discovery, ARP queries or automatic wake attempts are performed.
public struct WakePacket: Sendable, Equatable {
    public let address: String
    public let bytes: Data

    public init(_ address: String) throws {
        let parts = address.replacingOccurrences(of: "-", with: ":").split(separator: ":", omittingEmptySubsequences: false)
        let mac = parts.compactMap { UInt8($0, radix: 16) }
        guard parts.count == 6, mac.count == 6,
              parts.allSatisfy({ $0.utf8.count == 2 && $0.allSatisfy({ $0.isASCII && $0.isHexDigit }) }),
              mac[0] & 1 == 0, mac.contains(where: { $0 != 0 }) else { throw ReachError.invalid }
        self.address = mac.map { String(format: "%02X", $0) }.joined(separator: ":")
        bytes = Data(repeating: 255, count: 6) + Data(Array(repeating: mac, count: 16).joined())
    }
}
