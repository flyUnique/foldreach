import CryptoKit
import Foundation

public enum ReachError: Error, Equatable {
    case invalid, expired, unauthorized, declined, unavailable, closed, timeout, media, permission, storage
    case locked, screenSharing, loginClient, signIn
}

/// The LAN endpoint is scoped to one local IPv4 address. Mesh uses a TLS hostname.
public enum Route: Codable, Equatable, Sendable {
    case lan(String)
    case mesh(String)

    public var address: String {
        switch self {
        case .lan(let value), .mesh(let value): value
        }
    }

    public var valid: Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        switch self {
        case .lan:
            let bytes = parts.compactMap { UInt8($0) }
            guard bytes.count == 4, bytes.map(String.init).joined(separator: ".") == address else { return false }
            return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1]))
                || (bytes[0] == 192 && bytes[1] == 168) || (bytes[0] == 100 && (64...127).contains(bytes[1]))
        case .mesh:
            return address.utf8.count <= 253 && parts.count >= 2 && parts.last?.first?.isLetter == true
                && parts.allSatisfy { label in
                    (1...63).contains(label.count) && label.first != "-" && label.last != "-"
                        && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                }
        }
    }
}

/// The private representation belongs only in the local device store.
public struct Identity: Sendable {
    public let key: Curve25519.KeyAgreement.PrivateKey
    public var publicKey: Data { key.publicKey.rawRepresentation }

    public init() { key = .init() }
    public init(raw: Data) throws { key = try .init(rawRepresentation: raw) }

    public static func fingerprint(_ key: Data) -> String {
        SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
    }
}

/// Only hosts need a route. Controllers remembered by the host have no listening endpoint.
public struct Peer: Codable, Equatable, Sendable, Identifiable {
    public let key: Data
    public let route: Route?
    public var id: String { String(Identity.fingerprint(key).prefix(10)).uppercased() }

    /// Accept a display ID with optional ASCII spacing or hyphens. This is a lookup hint only.
    public static func normalizedID(_ value: String) -> String? {
        guard value.utf8.count <= 64, value.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let bytes = value.utf8.filter { !" \t\r\n-".utf8.contains($0) }
        let id = String(decoding: bytes, as: UTF8.self).uppercased()
        return id.count == 10 && id.allSatisfy(\.isHexDigit) ? id : nil
    }

    public init(key: Data, route: Route?) {
        self.key = key
        self.route = route
    }
}

/// A short-lived secret must be shared out of band and must never enter the device book.
public struct Invite: Codable, Equatable, Sendable {
    public let host: Data
    public let route: Route
    public let secret: Data
    public let expires: Int64
    private static let prefix = "foldreach:1:"

    public init(host: Data, route: Route, now: Date = Date()) {
        self.host = host
        self.route = route
        secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        expires = Int64(now.timeIntervalSince1970) + 300
    }

    private var valid: Bool { host.count == 32 && secret.count == 32 && route.valid }

    public func encoded() throws -> String {
        guard valid else { throw ReachError.invalid }
        return Self.prefix + (try JSONEncoder().encode(self)).base64EncodedString()
    }

    public static func parse(_ value: String, now: Date = Date()) throws -> Self {
        let code = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.utf8.count <= 1536, code.hasPrefix(prefix),
              let data = Data(base64Encoded: String(code.dropFirst(prefix.count))),
              let invite = try? JSONDecoder().decode(Self.self, from: data),
              invite.valid, invite.expires <= Int64(now.timeIntervalSince1970) + 360 else { throw ReachError.invalid }
        guard invite.expires > Int64(now.timeIntervalSince1970) else { throw ReachError.expired }
        return invite
    }
}

/// Admission only permits the verification dialog. It never grants desktop access.
public struct Ticket: Sendable {
    public let invite: Invite
    private let known: Set<Data>
    private var consumed = false
    private let knownOnly: Bool

    /// Only an explicit temporary mesh invitation may admit an unknown ID caller for verification.
    public let allowsDeviceID: Bool

    public init(invite: Invite, known: Set<Data>, knownOnly: Bool = false, allowsDeviceID: Bool = false) {
        if case .mesh = invite.route {
            self.allowsDeviceID = allowsDeviceID && !knownOnly
        } else {
            self.allowsDeviceID = false
        }
        self.invite = invite
        self.known = known
        self.knownOnly = knownOnly
    }

    public mutating func admit(key: Data, secret: Data?, now: Date = Date()) -> Bool {
        guard !consumed, key.count == 32, key != invite.host, Int64(now.timeIntervalSince1970) < invite.expires,
              secret.map({ !knownOnly && $0 == invite.secret }) ?? (known.contains(key) || allowsDeviceID) else { return false }
        consumed = true
        return true
    }
}

/// Ephemeral TURN account delivered by the selected coordinator over TLS.
public struct ICE: Codable, Equatable, Sendable {
    public var valid: Bool {
        Route.mesh(server).valid && (1...128).contains(user.utf8.count) && (1...128).contains(password.utf8.count)
    }

    public let server: String
    public let user: String
    public let password: String
    public let relayOnly: Bool

    public init(server: String, user: String, password: String, relayOnly: Bool = false) {
        self.server = server
        self.user = user
        self.password = password
        self.relayOnly = relayOnly
    }
}
