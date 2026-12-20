import CryptoKit
import Foundation
import Testing
import ReachCore
import ReachStorage

private struct SignedFixture {
    let signing = Curve25519.Signing.PrivateKey()
    let current = Date(timeIntervalSince1970: 1_800_000_000)
    let package = Data("synthetic ZIP content".utf8)
    var configuration: UpdateConfiguration {
        get throws {
            let value = try JSONSerialization.data(withJSONObject: [
                "url": "https://updates.example.org/releases/stable.json",
                "publicKey": signing.publicKey.rawRepresentation.base64EncodedString()
            ])
            return try UpdateConfiguration(json: value)
        }
    }
    func feed(issued: Int = 1_799_999_980, expires: Int = 1_800_000_500,
              filename: String = "Foldreach-0.6.1-macOS.zip", artifactSize: Int? = nil,
              duplicate: Bool = false, corruptSignature: Bool = false) throws -> Data {
        let mac: [String: Any] = ["platform": "darwin", "arch": "universal", "filename": filename,
                                  "size": artifactSize ?? package.count, "sha256": Identity.fingerprint(package)]
        let payload = try JSONSerialization.data(withJSONObject: [
            "schema": 1, "product": "Foldreach", "channel": "stable", "version": "0.6.1", "build": 8,
            "issuedAt": issued, "expiresAt": expires, "artifacts": duplicate ? [mac, mac] : [mac]
        ])
        var signature = try signing.signature(for: payload)
        if corruptSignature { signature[0] ^= 1 }
        return try JSONSerialization.data(withJSONObject: [
            "signature": signature.base64EncodedString(), "payload": payload.base64EncodedString()
        ])
    }
}

@Test func updatesRequirePinnedKeysFreshSignaturesAndCanonicalSameOriginFilenames() throws {
    let fixture = SignedFixture()
    let config = try fixture.configuration
    let verified = try VerifiedUpdate(envelope: fixture.feed(), configuration: config, now: fixture.current)
    #expect(verified.packageURL.absoluteString == "https://updates.example.org/releases/Foldreach-0.6.1-macOS.zip")
    #expect(try verified.stamp.newer(than: .init(version: "0.5.0", build: 5, sha256: ""), compareDigest: false))
    for data in try [
        fixture.feed(corruptSignature: true), fixture.feed(issued: 1_800_000_301),
        fixture.feed(expires: 1_800_000_000), fixture.feed(expires: 1_810_000_000),
        fixture.feed(filename: "../other.zip"), fixture.feed(duplicate: true),
        fixture.feed(artifactSize: VerifiedUpdate.packageLimit + 1), Data(count: VerifiedUpdate.feedLimit + 1)
    ] {
        #expect(throws: (any Error).self) { try VerifiedUpdate(envelope: data, configuration: config, now: fixture.current) }
    }
    let other = try SignedFixture().configuration
    #expect(throws: ReachError.unauthorized) {
        try VerifiedUpdate(envelope: fixture.feed(), configuration: other, now: fixture.current)
    }
    let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try fixture.package.write(to: file)
    try verified.validateFile(file)
    try Data(repeating: 1, count: fixture.package.count).write(to: file)
    #expect(throws: ReachError.invalid) { try verified.validateFile(file) }
    try (fixture.package + Data([1])).write(to: file)
    #expect(throws: ReachError.invalid) { try verified.validateFile(file) }
}

@Test func updateConfigRejectsCrossOriginOrAmbiguousInputs() throws {
    let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
    for invalid in ["http://test.example.org/latest.json", "https://user@example.org/latest.json",
                    "https://test.example.org/?url=foo", "https://test.example.org/../app.json",
                    "https://test.example.org/content%2fnew.json", "https://test.example.org/latest.json#url"] {
        let config = try JSONSerialization.data(withJSONObject: ["url": invalid, "publicKey": key])
        #expect(throws: (any Error).self) { try UpdateConfiguration(json: config) }
    }
    #expect(throws: (any Error).self) { try UpdateConfiguration(json: Data("{}".utf8)) }
}

@Test func updateReplayBarrierPersistsAcrossInstancesAndRejectsConflictingBuilds() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = DeviceStore(folder: directory)
    let hash = Identity.fingerprint(Data([1]))
    let floor = UpdateStamp(version: "0.6.0", build: 6, sha256: hash)
    try await store.pinUpdate(floor)
    let other = DeviceStore(folder: directory)
    try await other.pinUpdate(floor)
    for stale in [
        UpdateStamp(version: "0.5.0", build: 5, sha256: hash),
        UpdateStamp(version: "0.6.0", build: 6, sha256: Identity.fingerprint(Data([2]))),
        UpdateStamp(version: "0.6.0", build: 7, sha256: hash),
        UpdateStamp(version: "0.7.0", build: 6, sha256: hash),
        UpdateStamp(version: "0.007.0", build: 7, sha256: hash)
    ] {
        await #expect(throws: ReachError.invalid) { try await other.pinUpdate(stale) }
    }
    try await other.pinUpdate(.init(version: "0.7.0", build: 7, sha256: hash))
    await #expect(throws: ReachError.invalid) { try await store.pinUpdate(floor) }
}
