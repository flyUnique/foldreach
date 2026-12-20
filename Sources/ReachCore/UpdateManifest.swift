import CryptoKit
import Foundation

/// The application bundle pins a specific HTTPS feed and its Ed25519 key.
/// The server may offer filenames only, never arbitrary download locations.
public struct UpdateConfiguration: Sendable {
    public let feed: URL
    fileprivate let publicKey: Curve25519.Signing.PublicKey

    public init(json: Data) throws {
        struct Config: Decodable { let url: String; let publicKey: String }
        guard json.count <= 4096 else { throw ReachError.invalid }
        let config = try JSONDecoder().decode(Config.self, from: json)
        guard let url = URL(string: config.url), url.absoluteString == config.url,
              url.scheme == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path(percentEncoded: true).wholeMatch(of: #/\/(?:[a-zA-Z0-9_-]+\/)*[a-zA-Z0-9_-]+\.json/#) != nil,
              let key = Data(base64Encoded: config.publicKey), key.count == 32,
              key.base64EncodedString() == config.publicKey, key.contains(where: { $0 != 0 })
        else { throw ReachError.invalid }
        feed = url
        publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: key)
    }
}

public struct UpdateStamp: Codable, Equatable, Sendable {
    public let version: String
    public let build: Int
    public let sha256: String

    public init(version: String, build: Int, sha256: String) {
        self.version = version
        self.build = build
        self.sha256 = sha256
    }

    private func parts() throws -> [Int] {
        let components = version.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard components.count == 3, components.map(String.init).joined(separator: ".") == version,
              (0...255).contains(components[0]), (0...255).contains(components[1]),
              (0...65535).contains(components[2]), (1...2_100_000_000).contains(build) else {
            throw ReachError.invalid
        }
        return components
    }

    /// Version and build advance together. Re-signing an unchanged package may
    /// renew its validity but cannot silently replace bytes or roll back a build.
    public func newer(than previous: UpdateStamp, compareDigest: Bool = true) throws -> Bool {
        let current = try parts(), prior = try previous.parts()
        guard TransferOffer.isHex(sha256, length: 64),
              !compareDigest || TransferOffer.isHex(previous.sha256, length: 64) else { throw ReachError.invalid }
        if current == prior && build == previous.build {
            guard !compareDigest || sha256 == previous.sha256 else { throw ReachError.invalid }
            return false
        }
        guard prior.lexicographicallyPrecedes(current), build > previous.build else { throw ReachError.invalid }
        return true
    }
}

public struct VerifiedUpdate: Equatable, Sendable {
    public static let feedLimit = 64 * 1024
    public static let packageLimit = 1_073_741_824
    public let stamp: UpdateStamp
    public let filename: String
    public let size: Int
    public let packageURL: URL
    private let issuedAt: Int64
    private let expiresAt: Int64

    private struct Envelope: Decodable { let payload, signature: String }
    private struct Feed: Decodable {
        let schema, build: Int
        let version, product, channel: String
        let issuedAt, expiresAt: Int64
        let artifacts: [Artifact]
    }
    private struct Artifact: Decodable {
        let platform, arch, filename, sha256: String
        let size: Int

        func canonicalName(version: String) throws -> String {
            switch (platform, arch) {
            case ("darwin", "universal"): "Foldreach-\(version)-macOS.zip"
            case ("win32", "x64"), ("win32", "arm64"): "Foldreach-\(version)-windows-\(arch).msi"
            case ("linux", "x64"): "foldreach_\(version)_amd64.deb"
            case ("linux", "arm64"): "foldreach_\(version)_arm64.deb"
            default: throw ReachError.invalid
            }
        }
    }

    /// Verify the original payload bytes before decoding any artifact metadata.
    public init(envelope: Data, configuration: UpdateConfiguration, now: Date = Date()) throws {
        guard envelope.count <= Self.feedLimit else { throw ReachError.invalid }
        let outer = try JSONDecoder().decode(Envelope.self, from: envelope)
        guard let payload = Data(base64Encoded: outer.payload), payload.base64EncodedString() == outer.payload,
              let signature = Data(base64Encoded: outer.signature), signature.count == 64,
              signature.base64EncodedString() == outer.signature,
              configuration.publicKey.isValidSignature(signature, for: payload) else { throw ReachError.unauthorized }
        let feed = try JSONDecoder().decode(Feed.self, from: payload)
        guard feed.schema == 1, feed.product == "Foldreach", feed.channel == "stable",
              (1...5).contains(feed.artifacts.count), Set(feed.artifacts.map(\.filename)).count == feed.artifacts.count,
              let mac = feed.artifacts.first(where: { $0.platform == "darwin" }) else { throw ReachError.invalid }
        for artifact in feed.artifacts {
            guard try artifact.filename == artifact.canonicalName(version: feed.version),
                  (1...Self.packageLimit).contains(artifact.size), TransferOffer.isHex(artifact.sha256, length: 64)
            else { throw ReachError.invalid }
        }
        stamp = UpdateStamp(version: feed.version, build: feed.build, sha256: mac.sha256)
        _ = try stamp.newer(than: stamp)
        issuedAt = feed.issuedAt
        expiresAt = feed.expiresAt
        filename = mac.filename
        size = mac.size
        packageURL = configuration.feed.deletingLastPathComponent().appending(path: mac.filename)
        try validateTime(now)
    }

    public func validateTime(_ date: Date = Date()) throws {
        let now = Int64(date.timeIntervalSince1970)
        guard issuedAt > 0, issuedAt <= now + 300, expiresAt > now, expiresAt > issuedAt,
              expiresAt - issuedAt <= 31 * 86400 else { throw ReachError.expired }
    }

    /// Hash a bounded stream from a private, closed download before exposing it.
    public func validateFile(_ file: URL) throws {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var digest = SHA256()
        var count = 0
        while let block = try reader.read(upToCount: 256 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            count += block.count
            guard count <= size else { throw ReachError.invalid }
            digest.update(data: block)
        }
        let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard count == size && hash == stamp.sha256 else { throw ReachError.invalid }
    }
}
