import CryptoKit
import Foundation

public enum TransferType: String, Sendable, Codable { case file, text }

/// The receiver sees a bounded description before any bytes can be sent.
/// A display name is never interpreted as a path on either device.
public struct TransferOffer: Codable, Equatable, Sendable {
    public static let maximumFile = 32 * 1024 * 1024
    public static let maximumText = 64 * 1024
    public let id: String
    public let type: TransferType
    public let name: String
    public let size: Int
    public let sha256: String

    public init(type: TransferType, name: String, data: Data) throws {
        id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        self.type = type
        self.name = name
        size = data.count
        guard Self.acceptable(type: type, name: name, size: size),
              type == .file || String(data: data, encoding: .utf8) != nil else { throw ReachError.invalid }
        sha256 = Identity.fingerprint(data)
    }

    public var valid: Bool {
        Self.isHex(id, length: 32) && Self.isHex(sha256, length: 64) &&
            Self.acceptable(type: type, name: name, size: size)
    }

    public var chunkCount: Int { valid ? (size + TransferChunk.capacity - 1) / TransferChunk.capacity : 0 }

    public func verifies(_ data: Data) -> Bool {
        valid && size == data.count && sha256 == Identity.fingerprint(data) &&
            (type == .file || String(data: data, encoding: .utf8) != nil)
    }

    public static func isHex(_ string: String, length: Int) -> Bool {
        string.utf8.count == length && string.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func acceptable(type: TransferType, name: String, size: Int) -> Bool {
        if type == .text { return name == "clipboard.txt" && (1...maximumText).contains(size) }
        guard (1...maximumFile).contains(size), (1...160).contains(name.utf8.count),
              name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.hasPrefix("."), !name.hasSuffix("."),
              !name.contains(where: { #"/\:*?"<>|"#.contains($0) }),
              !name.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
              }) else { return false }
        let stem = name.prefix(while: { $0 != "." }).trimmingCharacters(in: .whitespaces).uppercased()
        return !["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"].contains(stem) &&
            !((stem.hasPrefix("COM") || stem.hasPrefix("LPT")) && stem.count == 4 && stem.last?.isNumber == true)
    }
}

/// Owns the bytes of one accepted offer. Out-of-order or incorrectly sized
/// chunks fail without advancing the digest. A partial payload is never readable.
public struct TransferBuffer {
    private let offer: TransferOffer
    private var data: Data
    private var digest = SHA256()

    /// Reserve only after the local user accepts the bounded offer.
    public init(_ offer: TransferOffer) throws {
        guard offer.valid else { throw ReachError.invalid }
        self.offer = offer
        data = Data(capacity: offer.size)
    }

    public var count: Int { data.count }

    /// Hash each authorized chunk once so completing the transfer is constant work for files.
    public mutating func append(_ chunk: TransferChunk) throws {
        guard chunk.id == offer.id, data.count < offer.size,
              chunk.index == data.count / TransferChunk.capacity,
              chunk.bytes.count == min(TransferChunk.capacity, offer.size - data.count) else {
            throw ReachError.invalid
        }
        digest.update(data: chunk.bytes)
        data.append(chunk.bytes)
    }

    /// The caller receives a copy-on-write snapshot only after size, SHA-256 and text validation.
    public var verifiedData: Data? {
        guard count == offer.size,
              digest.finalize().map({ String(format: "%02x", $0) }).joined() == offer.sha256,
              offer.type == .file || String(data: data, encoding: .utf8) != nil else { return nil }
        return data
    }
}

/// Binary frame 1, a 16-byte offer ID, a big-endian UInt32 sequence number
/// starting at zero, then exactly one chunk. Only the last chunk may be short.
public struct TransferChunk: Equatable, Sendable {
    public static let capacity = 12288
    public static let window = 8
    public let id: String
    public let index: Int
    public let bytes: Data

    public init(packet: Data) throws {
        guard (22...(21 + Self.capacity)).contains(packet.count), packet.first == 1 else { throw ReachError.invalid }
        id = packet.dropFirst().prefix(16).map { String(format: "%02x", $0) }.joined()
        index = packet.dropFirst(17).prefix(4).reduce(0) { $0 * 256 + Int($1) }
        bytes = Data(packet.dropFirst(21))
    }

    public static func packet(_ offer: TransferOffer, data: Data, index: Int) throws -> Data {
        guard offer.valid, data.count == offer.size, (0..<offer.chunkCount).contains(index) else {
            throw ReachError.invalid
        }
        var packet = Data(capacity: 21 + min(capacity, offer.size - index * capacity))
        packet.append(1)
        var digits = offer.id[...]
        for _ in 0..<16 {
            guard let byte = UInt8(digits.prefix(2), radix: 16) else { throw ReachError.invalid }
            packet.append(byte)
            digits = digits.dropFirst(2)
        }
        withUnsafeBytes(of: UInt32(index).bigEndian) { packet.append(contentsOf: $0) }
        packet.append(data.dropFirst(index * capacity).prefix(capacity))
        return packet
    }
}
