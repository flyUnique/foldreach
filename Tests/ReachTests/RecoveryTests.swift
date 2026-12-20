import Foundation
import ReachCore
import ReachStorage
import Testing

@Test func recoveryPreservesOnlyPairedMetadataAndNeverOverwritesAUsedBook() async throws {
    let source = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let destination = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: destination)
    }
    let origin = DeviceStore(folder: source), target = DeviceStore(folder: destination)
    let peer = Peer(key: Identity().publicKey, route: .lan("10.4.1.9"))
    let passphrase = UUID().uuidString
    try await origin.remember(peer)
    try await origin.setProfile(peer.key, profile: .init(name: "远程", group: "工作", mac: "02:00:00:00:00:01"))
    try await origin.authorize(peer.key, access: .control, route: .mesh("test.example.org"),
                               token: UUID().uuidString, allowsLogin: true, managed: true, allowsAudio: true)
    try await origin.record(.init(key: peer.key, access: .control, hosting: true, automatic: true))
    let original = try await origin.load()
    let initial = try await target.load()
    let backup = try await origin.exportBackup(passphrase: passphrase)
    #expect(backup.starts(with: Data("FRBK01".utf8)))
    #expect(backup.range(of: original.identity.key.rawRepresentation) == nil)
    var damaged = backup
    damaged[damaged.count - 1] ^= 1
    await #expect(throws: (any Error).self) {
        try await target.importBackup(damaged, passphrase: passphrase, replacing: initial.identity.publicKey)
    }
    await #expect(throws: (any Error).self) {
        try await target.importBackup(backup, passphrase: UUID().uuidString, replacing: initial.identity.publicKey)
    }
    #expect(try await target.load().identity.publicKey == initial.identity.publicKey)
    let restored = try await target.importBackup(backup, passphrase: passphrase, replacing: initial.identity.publicKey)
    #expect(original.identity.publicKey == restored.identity.publicKey)
    #expect(restored.peers == original.peers)
    #expect(restored.profiles[peer.key] == DeviceProfile(name: "远程", group: "工作"))
    #expect(!restored.pristine && restored.paused && restored.grants.isEmpty && restored.history.isEmpty)
    try await target.remove(peer.key)
    await #expect(throws: ReachError.unauthorized) {
        try await target.importBackup(backup, passphrase: passphrase, replacing: restored.identity.publicKey)
    }
    try await origin.remove(peer.key)
    let removed = try await origin.load()
    #expect(removed.profiles.isEmpty && removed.history.isEmpty)
}

@Test func sameIdentityRecoveryRetainsDamagedOriginalAndRejectsUnknownVersion() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = DeviceStore(folder: directory)
    let key = Identity().publicKey
    let phrase = UUID().uuidString
    try await store.authorize(key, access: .control, route: .lan("10.0.0.4"), firstPairing: true, allowsLogin: true)
    let original = try await store.load()
    try await store.makeBackup(passphrase: phrase)
    let recovery = directory.appending(path: "recovery-v1.frbk")
    let attributes = try FileManager.default.attributesOfItem(atPath: recovery.path)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
    let file = directory.appending(path: "devices-v2.json")
    let future = Data(#"{"version":99}"#.utf8)
    try future.write(to: file)
    await #expect(throws: ReachError.storage) { try await store.restoreBackup(passphrase: phrase) }
    #expect(try Data(contentsOf: file) == future)
    let damaged = Data([0x80, 0x91, 0xa0])
    try damaged.write(to: file)
    await #expect(throws: (any Error).self) { try await store.load() }
    let recovered = try await store.restoreBackup(passphrase: phrase)
    #expect(recovered.identity.publicKey == original.identity.publicKey)
    #expect(recovered.grants.isEmpty && recovered.paused)
    let prior = try #require(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .first(where: { $0.lastPathComponent.hasPrefix("prior-") }))
    #expect(try Data(contentsOf: prior) == damaged)
    try await store.discardBackup(passphrase: phrase)
    #expect(await !store.hasBackup)
}

@Test func profilesAndHistorySurviveRestartWithoutAffectingPermissions() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = DeviceStore(folder: directory)
    let key = Identity().publicKey
    try await store.authorize(key, access: .view, route: .lan("10.0.0.4"), firstPairing: true)
    let before = try await store.load()
    try await store.setProfile(key, profile: .init(name: "  书房  ", group: "家里"))
    for _ in 0...DeviceStore.historyLimit {
        try await store.record(.init(key: key, access: .view, hosting: true, automatic: true))
    }
    let found = try await DeviceStore(folder: directory).load()
    #expect(found.history.count == DeviceStore.historyLimit)
    #expect(found.profiles[key]?.name == "书房" && found.grants == before.grants)
    try await store.clearHistory()
    #expect(try await store.load().history.isEmpty)
    try await store.remove(key)
    await #expect(throws: ReachError.unauthorized) {
        try await store.record(.init(key: key, access: .view, hosting: true, automatic: true))
    }
}

@Test func wakeFrameIsLocalAndBoundToUnicastAddresses() throws {
    let packet = try WakePacket("02-00-10-aa-bb-09")
    #expect(packet.address == "02:00:10:AA:BB:09")
    #expect(packet.bytes.prefix(6) == Data(repeating: 255, count: 6))
    #expect(packet.bytes.count == 102)
    for invalid in ["00:00:00:00:00:00", "ff:ff:ff:ff:ff:ff", "01:00:00:00:00:00", "10.0.0.1"] {
        #expect(throws: ReachError.invalid) { try WakePacket(invalid) }
    }
}

#if os(macOS)
@Test(.enabled(if: ProcessInfo.processInfo.environment["FOLDREACH_TEST_APPLE_RECOVERY"] == "1"))
func webCryptoCanReadAndReencryptTheAppleRecoveryFile() async throws {
    let origin = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let destination = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer {
        try? FileManager.default.removeItem(at: origin)
        try? FileManager.default.removeItem(at: destination)
    }
    let source = DeviceStore(folder: origin), target = DeviceStore(folder: destination)
    let key = Identity().publicKey
    try await source.remember(Peer(key: key, route: .lan("10.0.0.5")))
    try await source.setProfile(key, profile: .init(name: "实验", group: "QA", mac: "02:00:00:00:00:01"))
    try await source.authorize(key, access: .control, route: .lan("10.0.0.2"), allowsLogin: true)
    let phrase = UUID().uuidString
    let portable = try await source.exportBackup(passphrase: phrase)
    let subprocess = Process()
    subprocess.currentDirectoryURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appending(path: "web")
    subprocess.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    subprocess.arguments = ["node", "--import", "tsx", "--input-type=module", "--eval", """
        import {openRecovery,sealRecovery} from './src/core/recovery.ts';
        import fs from 'node:fs';
        const {file,password} = JSON.parse(fs.readFileSync(0, 'utf8'));
        const record = await openRecovery(new Uint8Array(Buffer.from(file, 'base64')),password);
        if (record.peers.length !== 1 || record.peers[0].name !== '实验' ||
            record.peers[0].route.address !== '10.0.0.5' || record.peers[0].mac || record.peers[0].grant) process.exit(2);
        record.peers[0].group = 'Web';
        process.stdout.write(await sealRecovery(record,password));
        """]
    let input = Pipe(), output = Pipe()
    subprocess.standardInput = input
    subprocess.standardOutput = output
    try subprocess.run()
    try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: [
        "password": phrase, "file": portable.base64EncodedString()
    ]))
    try input.fileHandleForWriting.close()
    let encrypted = try #require(try output.fileHandleForReading.readToEnd())
    subprocess.waitUntilExit()
    try #require(subprocess.terminationStatus == 0)
    let original = try await source.load()
    let restored = try await target.importBackup(encrypted, passphrase: phrase, replacing: target.load().identity.publicKey)
    #expect(original.identity.publicKey == restored.identity.publicKey)
    #expect(restored.profiles[key]?.group == "Web" && restored.grants.isEmpty && restored.paused)
}
#endif
