import Foundation
import Testing
import ReachCore
import ReachStorage
import ReachRTC
@testable import ReachMesh
@testable import ReachWorkspace

@MainActor
private final class ProbeLink: TransferLink {
    var controls = [DesktopExtra]()
    var chunks = [TransferChunk]()

    func send(_ message: Message) throws {
        guard case .extra(let extra) = message else { throw ReachError.invalid }
        controls.append(extra)
    }
    func sendChunk(_ offer: TransferOffer, data: Data, index: Int) throws {
        chunks.append(try TransferChunk(packet: TransferChunk.packet(offer, data: data, index: index)))
    }
}

@Test func optionalFeaturesUseTheInteroperableDataEnvelope() throws {
    let offer = try TransferOffer(type: .file, name: "测试.bin", data: Data([1, 2, 3]))
    let samples: [DesktopExtra] = [.offer(offer), .accept(offer.id), .cancel(offer.id), .done(offer.id),
        .ack(offer.id, 3), .quality(.sharp), .query, .displays(count: 2, index: 1, width: 800, height: 600),
        .switchDisplay(1), .audio(true)]
    for sample in samples {
        let packet = try JSONEncoder().encode(Message.extra(sample))
        guard case .extra(let decoded) = try JSONDecoder().decode(Message.self, from: packet) else {
            throw ReachError.invalid
        }
        #expect(sample == decoded)
    }
    let command = try JSONDecoder().decode(Message.self, from: Data(#"{"extra":{"_0":{"kind":"quality","profile":"smooth"}}}"#.utf8))
    guard case .extra(.quality(.smooth)) = command else { throw ReachError.invalid }
    for invalid in [
        #"{"kind":"displays","count":1,"index":1,"width":640,"height":360}"#,
        #"{"kind":"displays","count":0,"index":0,"width":640,"height":360}"#,
        #"{"kind":"switchDisplay","index":-1}"#, #"{"kind":"audio","enabled":1}"#,
        #"{"kind":"ack","id":"bad","next":1}"#, #"{"kind":"quality","profile":"bogus"}"#
    ] {
        #expect(throws: (any Error).self) { try JSONDecoder().decode(DesktopExtra.self, from: Data(invalid.utf8)) }
    }
}

@Test func transferNamesLimitsAndPacketSizesAreCheckedBeforeAllocation() throws {
    for name in ["", "../a", "folder/file", "x\\y", "COM3.cmd", "NUL.txt", ".hidden", "a:b", "x. ", "x\u{202e}exe"] {
        #expect(throws: ReachError.invalid) { try TransferOffer(type: .file, name: name, data: Data([1])) }
    }
    #expect(throws: ReachError.invalid) { try TransferOffer(type: .text, name: "a.txt", data: Data([1])) }
    #expect(throws: ReachError.invalid) { try TransferOffer(type: .text, name: "clipboard.txt", data: Data([255])) }
    #expect(throws: ReachError.invalid) { try TransferOffer(type: .text, name: "clipboard.txt", data: Data(count: 65537)) }
    #expect(throws: ReachError.invalid) { try TransferChunk(packet: Data(repeating: 1, count: 21)) }
    #expect(throws: ReachError.invalid) { try TransferChunk(packet: Data(repeating: 1, count: 21 + 12289)) }
}

@Test func incrementalTransferOnlyReleasesCompleteVerifiedBytes() throws {
    let data = Data(repeating: 39, count: 5 * TransferChunk.capacity + 9)
    let original = try TransferOffer(type: .file, name: "test.bin", data: data)
    var stream = try TransferBuffer(original)
    var damaged = try TransferBuffer(original)
    for index in 0..<original.chunkCount {
        let packet = try TransferChunk.packet(original, data: data, index: index)
        let chunk = try TransferChunk(packet: packet)
        #expect(stream.verifiedData == nil)
        try stream.append(chunk)
        #expect(throws: ReachError.invalid) { try stream.append(chunk) }
        var copy = packet
        if index == 3 { copy[21] ^= 1 }
        try damaged.append(TransferChunk(packet: copy))
    }
    #expect(stream.count == original.size)
    #expect(stream.verifiedData == data)
    #expect(damaged.verifiedData == nil)
}

@MainActor
@Test func transferRequiresAcceptanceBoundedCreditsAndValidDigest() throws {
    let sender = TransferQueue(), receiver = TransferQueue()
    let outbound = ProbeLink(), inbound = ProbeLink()
    let data = Data(repeating: 0x67, count: TransferChunk.capacity * 13 + 999)
    try sender.offer(TransferItem(type: .file, name: "test.bin", data: data), over: outbound)
    try receiver.handle(outbound.controls.removeFirst(), over: inbound)
    let offer = try #require(sender.outgoing)
    #expect(outbound.chunks.isEmpty && inbound.controls.isEmpty && receiver.received == nil)
    let early = try TransferChunk(packet: TransferChunk.packet(offer, data: data, index: 0))
    #expect(throws: ReachError.invalid) { try receiver.append(early, over: inbound) }
    try receiver.accept(over: inbound)
    try sender.handle(inbound.controls.removeFirst(), over: outbound)
    #expect(outbound.chunks.count == TransferChunk.window)
    #expect(throws: ReachError.invalid) { try sender.handle(.ack(offer.id, 2), over: outbound) }
    #expect(throws: ReachError.invalid) { try receiver.append(outbound.chunks[1], over: inbound) }
    for _ in 0..<offer.chunkCount {
        let packet = try #require(outbound.chunks.first)
        outbound.chunks.removeFirst()
        try receiver.append(packet, over: inbound)
        let event = try #require(inbound.controls.first)
        inbound.controls.removeFirst()
        try sender.handle(event, over: outbound)
        #expect(outbound.chunks.count <= TransferChunk.window)
    }
    #expect(sender.outgoing == nil && receiver.incoming == nil)
    #expect(receiver.received?.data == data)
    receiver.stop()
    #expect(receiver.received == nil)
    let short = try TransferOffer(type: .text, name: "clipboard.txt", data: Data("test".utf8))
    try receiver.handle(.offer(short), over: inbound)
    try receiver.accept(over: inbound)
    let bad = try TransferChunk(packet: TransferChunk.packet(short, data: Data("fail".utf8), index: 0))
    try receiver.append(bad, over: inbound)
    #expect(inbound.controls.last == .cancel(short.id))
    #expect(receiver.received == nil && receiver.incoming == nil)
}

@MainActor
@Test func timeoutAndCancellationDoNotReuseStaleBytes() throws {
    let queue = TransferQueue(), probe = ProbeLink()
    let bytes = Data([1, 2])
    try queue.offer(TransferItem(type: .file, name: "a.bin", data: bytes), over: probe)
    let first = try #require(queue.outgoing)
    let second = try TransferOffer(type: .file, name: "b.bin", data: bytes)
    try queue.handle(.offer(second), over: probe)
    try queue.accept(over: probe)
    try queue.expire(at: .now + .seconds(91), over: probe)
    try queue.handle(.accept(first.id), over: probe)
    try queue.append(TransferChunk(packet: TransferChunk.packet(second, data: bytes, index: 0)), over: probe)
    #expect(queue.received == nil && queue.outgoing == nil && queue.incoming == nil)
    #expect(probe.chunks.isEmpty)
}

private func fallbackSample(_ fps: Int = 5, source: Int? = 29, edge: Int = 1920,
                            codec: String = "VP8", limited: Bool = true, available: Int? = 5_000_000,
                            latency: Int? = 35) -> LinkSample {
    LinkSample(roundTripMS: latency, outgoingBPS: available, fps: fps, bytes: nil, codec: codec,
               captureFPS: source, frameLongEdge: edge, bandwidthLimited: limited)
}

@Test func videoRateNeedsTwoCountersAndUsesTheObservedInterval() {
    func record(_ bytes: Int?) -> LinkSample {
        LinkSample(roundTripMS: nil, outgoingBPS: nil, fps: nil, bytes: bytes)
    }
    let current = record(305_000)
    #expect(current.bitrateKbps(since: nil, seconds: 3) == nil)
    for before in [nil, -4, 350_000] {
        #expect(current.bitrateKbps(since: record(before), seconds: 3) == nil)
    }
    for time in [0.0, -1.0, .nan, .infinity, .leastNonzeroMagnitude] {
        #expect(current.bitrateKbps(since: record(5_000), seconds: time) == nil)
    }
    #expect(record(nil).bitrateKbps(since: current, seconds: 3) == nil)
    #expect(current.bitrateKbps(since: current, seconds: 3) == 0)
    #expect(current.bitrateKbps(since: record(5_000), seconds: 2.5) == 960)
}

@Test func keepSteadyAV1WhenActualVideoFitsTheLink() {
    var q = AdaptiveQuality()
    let steady = fallbackSample(30, codec: "AV1", available: 1_300_000)
    for _ in 0..<4 { q.observe(steady, bitrateKbps: 640) }
    #expect(q.current == .balanced)
    q.observe(steady, bitrateKbps: 1380)
    #expect(q.current == .balanced)
    q.observe(steady, bitrateKbps: 1250)
    #expect(q.current == .smooth)

    for sample in [fallbackSample(5, codec: "AV1", available: 1_300_000),
                   fallbackSample(30, codec: "AV1", available: 1_300_000, latency: 350),
                   fallbackSample(30, codec: "VP8", available: 1_300_000)] {
        var underPressure = AdaptiveQuality()
        for _ in 0..<2 { underPressure.observe(sample, bitrateKbps: 630) }
        #expect(underPressure.current == .smooth)
    }
    var missing = AdaptiveQuality()
    missing.observe(steady)
    missing.observe(steady, bitrateKbps: -1)
    #expect(missing.current == .smooth)
}

@Test func adaptiveMotionReducesPixelsOnlyAfterSustainedVP8PressureAndRestoresDetail() {
    var q = AdaptiveQuality()
    let busy = fallbackSample()
    q.observe(busy)
    #expect(!q.reducedForMotion)
    q.observe(busy, bitrateKbps: 3000)
    #expect(q.current == .balanced && q.reducedForMotion)
    let active = fallbackSample(30, edge: 1280, limited: false, available: 9_000_000)
    for _ in 0..<5 { q.observe(active, bitrateKbps: 3500) }
    #expect(q.current == .balanced && q.reducedForMotion)
    let still = fallbackSample(2, source: 2, edge: 1280, limited: false)
    q.observe(still, bitrateKbps: 85)
    q.observe(still)
    q.observe(still, bitrateKbps: 85)
    #expect(q.reducedForMotion)
    q.observe(still, bitrateKbps: 85)
    #expect(q.current == .balanced && !q.reducedForMotion)
    for _ in 0..<4 { q.observe(active, bitrateKbps: 2300) }
    #expect(q.current == .sharp && !q.reducedForMotion)
}

@Test func adaptiveMotionLeavesIdleSmallOrUncertainSourcesAlone() {
    for sample in [fallbackSample(0), fallbackSample(18), fallbackSample(source: nil),
                   fallbackSample(source: 10), fallbackSample(edge: 1280), fallbackSample(codec: "H264"),
                   fallbackSample(limited: false), fallbackSample(available: nil),
                   fallbackSample(available: 2_100_000), fallbackSample(latency: 200)] {
        var q = AdaptiveQuality()
        for _ in 0..<5 { q.observe(sample, bitrateKbps: 3000) }
        #expect(q.current == .balanced && !q.reducedForMotion)
    }
    var q = AdaptiveQuality()
    for _ in 0..<5 { q.observe(fallbackSample(), bitrateKbps: 100) }
    #expect(!q.reducedForMotion)
    q.observe(fallbackSample(30), bitrateKbps: 3000)
    q.observe(fallbackSample(), bitrateKbps: 3000)
    #expect(!q.reducedForMotion)
}

@Test func adaptiveMotionGivesWayToRealNetworkPressureAndCodecChanges() {
    var q = AdaptiveQuality()
    for _ in 0..<2 { q.observe(fallbackSample(), bitrateKbps: 3000) }
    #expect(q.reducedForMotion)
    q.observe(fallbackSample(codec: "H264"), bitrateKbps: 2000)
    #expect(!q.reducedForMotion)
    for _ in 0..<2 { q.observe(fallbackSample(), bitrateKbps: 3000) }
    #expect(q.reducedForMotion)
    for _ in 0..<2 { q.observe(fallbackSample(available: 900_000), bitrateKbps: 800) }
    #expect(q.current == .smooth && !q.reducedForMotion)
}

@Test func qualityLowersAfterTwoSlowSamplesAndRecoversGradually() {
    var adaptation = AdaptiveQuality()
    let slow = LinkSample(roundTripMS: 350, outgoingBPS: 1_000_000, fps: 20, bytes: nil)
    let fast = LinkSample(roundTripMS: 30, outgoingBPS: 9_000_000, fps: 30, bytes: nil)
    adaptation.observe(slow)
    #expect(adaptation.current == .balanced)
    adaptation.observe(slow)
    #expect(adaptation.current == .smooth)
    for _ in 0..<4 { adaptation.observe(fast) }
    #expect(adaptation.current == .balanced)
    for _ in 0..<4 { adaptation.observe(fast) }
    #expect(adaptation.current == .sharp)
    let geometry = DisplayGeometry(bounds: CGRect(x: -3840, y: 0, width: 3840, height: 2160))
    #expect(geometry.videoSize(for: .sharp) == CGSize(width: 2560, height: 1440))
    #expect(geometry.videoSize(for: .smooth) == CGSize(width: 1280, height: 720))
}

@MainActor
private final class MultiScreen: Desktop {
    var displayCount = 2
    var size = CGSize(width: 1280, height: 720)
    var controls: [Input] = []
    var quality = DesktopQuality.auto
    var audio = false
    var available = true
    var send: (@MainActor @Sendable (Data) -> Void)?
    func start(_ source: FrameSource, control: Bool, stopped: @escaping @MainActor @Sendable () -> Void) async throws {}
    func apply(_ input: Input) { controls.append(input) }
    func stop() { send = nil }
    func configure(index: Int, quality: DesktopQuality, audio: Bool,
                   sendAudio: @escaping @MainActor @Sendable (Data) -> Void) async throws {
        if audio && !available { throw ReachError.media }
        self.quality = quality
        size = index == 1 ? CGSize(width: 640, height: 800) : CGSize(width: 1280, height: 720)
        self.audio = audio
        send = sendAudio
    }
}

@MainActor
private final class PacketSink: SystemAudioPlayback {
    var count = 0
    var stopped = false
    func append(_ packet: Data) { if packet.count == 640 { count += 1 } }
    func stop() { stopped = true }
}

@MainActor
@Test(arguments: [Access.control, .view])
func negotiatedFeaturesAreDesktopOnlyAndRecheckedOnReceipt(mode: Access) async throws {
    let rig = LocalRig()
    let screen = MultiScreen()
    let environment = HostEnvironment(makeDesktop: { screen }, permission: { .control }, standby: rig.environment.standby)
    try await rig.store.authorize(rig.phone.publicKey, access: .control, route: rig.route, firstPairing: true,
                                  allowsDisplay: true, allowsAudio: true)
    let host = DeskModel(store: rig.store, environment: environment)
    defer { rig.cleanup(host) }
    await host.load()
    try await rig.until { !host.ready.isEmpty }
    let viewer = try rig.connect(host, request: mode)
    defer { viewer.stop() }
    try await waitFor(.live, on: viewer)
    try await rig.until { host.session?.phase == .live }
    let active = try #require(host.session)
    viewer.selectQuality(.sharp)
    try await rig.until { screen.quality == .sharp }
    if mode == .view {
        #expect(viewer.extras == [.quality, .reconnect])
        #expect(!viewer.offerTransfer(type: .file, name: "a", data: Data([1])))
        try viewer.media?.send(.extra(.switchDisplay(1)))
        try await waitFor(.ended, on: active)
        #expect(screen.controls.isEmpty && !screen.audio && screen.size.width == 1280)
        return
    }
    try await rig.until { viewer.displayCount == 2 }
    viewer.selectDisplay(1)
    viewer.send(.text("suppressed"))
    try await rig.until { viewer.displayIndex == 1 && viewer.pendingDisplay == nil }
    #expect(viewer.size == CGSize(width: 640, height: 800))
    #expect(screen.controls.isEmpty)
    screen.available = false
    viewer.enableAudio(true)
    try await rig.until { viewer.audioUnavailable }
    #expect(!screen.audio && active.phase == .live && viewer.phase == .live)
    screen.available = true
    let sink = PacketSink()
    viewer.playback = sink
    viewer.enableAudio(true)
    try await rig.until { viewer.audioEnabled }
    screen.send?(Data(repeating: 0, count: 640))
    try await rig.until { sink.count == 1 }
    viewer.enableAudio(false)
    try await rig.until { !viewer.audioEnabled }
    #expect(sink.stopped && !screen.audio)
    let bytes = Data(repeating: 0x57, count: 240_010)
    try #require(viewer.offerTransfer(type: .file, name: "test.bin", data: bytes))
    try await rig.until { active.incomingOffer != nil }
    #expect(active.received == nil)
    active.acceptTransfer()
    try await rig.until { active.received != nil && viewer.outgoingOffer == nil }
    #expect(active.received?.data == bytes)
    try #require(active.offerTransfer(type: .text, name: "clipboard.txt", data: Data("测试".utf8)))
    try await rig.until { viewer.incomingOffer != nil }
    viewer.acceptTransfer()
    try await rig.until { viewer.received != nil }
    #expect(viewer.received?.data == Data("测试".utf8))
    host.dismiss()
    try await waitFor(.ended, on: viewer)
    #expect(active.received == nil && viewer.received == nil && !viewer.canRecover)
}

@MainActor
@Test func independentViewersCannotControlOrOutliveLocalLockAndRemoval() async throws {
    let first = LocalRig(), second = LocalRig(address: "10.4.1.3")
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = DeviceStore(folder: folder)
    let viewer = try await store.load().identity
    for rig in [first, second] {
        try await rig.store.authorize(viewer.publicKey, access: .control, route: rig.route, firstPairing: true)
    }
    let one = try await first.model(), two = try await second.model()
    let workspace = DeskModel(store: store)
    defer { workspace.suspend(); first.cleanup(one); second.cleanup(two) }
    let peer1 = try Peer(key: #require(one.identity).publicKey, route: first.route)
    let peer2 = try Peer(key: #require(two.identity).publicKey, route: second.route)
    try await store.remember(peer1)
    try await store.remember(peer2)
    await workspace.load()
    workspace.connect = { identity, saved, secret, access, _, _ in
        #expect(access == .view && secret == nil)
        let (rig, remote) = saved == peer1 ? (first, one) : (second, two)
        try await rig.until { !remote.ready.isEmpty }
        return try await Mesh.request(Wire("127.0.0.1", port: rig.currentPort), identity: identity,
                                      host: saved.key, secret: nil, mode: access)
    }
    let id1 = try #require(workspace.openViewer(peer1))
    let id2 = try #require(workspace.openViewer(peer2))
    #expect(id1 != id2 && workspace.openViewer(peer1) == id1)
    let session1 = try #require(workspace.viewers[id1]?.session)
    let session2 = try #require(workspace.viewers[id2]?.session)
    try await waitFor(.live, on: session1)
    try await waitFor(.live, on: session2)
    #expect(session1.access == .view && session2.access == .view)
    #expect(!session1.canTransfer && !session2.canTransfer)
    #expect(workspace.session == nil && workspace.viewers.count == 2)
    await workspace.remove(peer1)
    #expect(session1.phase == .ended && session2.phase == .live)
    #expect(workspace.viewers[id1] == nil)
    workspace.lock()
    #expect(session2.phase == .ended && workspace.viewers.isEmpty)
    #expect(workspace.openViewer(peer2) == nil)
    #expect(try await store.load().grants.isEmpty)
}

@Test func aManagedProofCannotBeUsedAsAnOrdinaryLegacyRegistration() throws {
    struct OldGrant: Decodable { let registration: Registration? }
    let host = Identity(), viewer = Identity()
    let registration = try Registration(host: host, viewer: viewer.publicKey, token: UUID().uuidString)
    let managed = HostGrant(access: .control, route: .mesh("test.example.org"), registration: registration, managed: true)
    let direct = HostGrant(access: .control, route: .mesh("test.example.org"), registration: registration)
    let json = try JSONEncoder().encode(managed)
    #expect(try JSONDecoder().decode(OldGrant.self, from: json).registration == nil)
    #expect(try JSONDecoder().decode(HostGrant.self, from: json) == managed)
    #expect(try JSONDecoder().decode(OldGrant.self, from: JSONEncoder().encode(direct)).registration != nil)
}

@Test func prepareFallbackVideoOnlyOnCrossNetworkAndBoundItsFirstFrames() {
    for codec in ["H264", "VP8"] {
        var plan = AdaptiveQuality(crossNetworkCodec: codec)
        let warm = plan.encoding
        let scale = codec == "VP8" ? 2.0 : 1.5
        #expect(warm.profile == .balanced && warm.scale == scale)
        #expect(warm.maxBitrate == (codec == "VP8" ? 1_650_000 : 1_400_000))
        for _ in 0..<6 {
            plan.observe(fallbackSample(29, codec: codec, available: 2_410_000, latency: 70), bitrateKbps: 570)
            #expect(plan.encoding == warm)
        }
        let clear = fallbackSample(29, codec: codec, available: 2_760_000, latency: 70)
        plan.observe(clear)
        #expect(plan.encoding == warm)
        plan.observe(clear)
        #expect(plan.encoding.scale == 1.5 && plan.encoding.maxBitrate == 2_100_000)
        let high = fallbackSample(30, codec: codec, available: 4_120_000, latency: 55)
        plan.observe(high, bitrateKbps: 140)
        plan.observe(fallbackSample(30, codec: codec, available: nil))
        plan.observe(high, bitrateKbps: 140)
        #expect(plan.encoding.scale == 1.5)
        plan.observe(high, bitrateKbps: 140)
        #expect(plan.encoding.scale == 1 && plan.encoding.maxBitrate == 4_000_000)
        for _ in 0..<2 { plan.observe(fallbackSample(29, codec: codec, available: 2_200_000, latency: 66)) }
        #expect(plan.encoding == warm)
        for _ in 0..<2 { plan.observe(fallbackSample(11, codec: codec, available: 1_200_000)) }
        #expect(plan.current == .smooth && plan.encoding.scale == scale)
        #expect(plan.encoding.maxBitrate <= warm.maxBitrate)
    }
    for codec in [nil, "AV1", "VP9"] {
        let start = AdaptiveQuality(crossNetworkCodec: codec)
        #expect(start.encoding.profile == .balanced && start.encoding.scale == 1)
    }
}

@Test func fallbackReturnsToFullSizeOnLANOrCodecChange() {
    var plan = AdaptiveQuality(crossNetworkCodec: "H264")
    plan.observe(fallbackSample(30, codec: "AV1", available: 2_500_000))
    #expect(plan.encoding.scale == 1)
    plan = AdaptiveQuality(crossNetworkCodec: "VP8")
    for _ in 0..<2 { plan.observe(fallbackSample(30, available: 2_650_000, latency: 10)) }
    #expect(plan.encoding.scale == 1 && plan.current == .balanced)
    var local = AdaptiveQuality()
    for _ in 0..<4 { local.observe(fallbackSample(30, available: 2_200_000, latency: 48)) }
    #expect(local.encoding.scale == 1)
}

@Test func preserveVP8CadenceWhileTestingARecoveredLink() {
    var plan = AdaptiveQuality(crossNetworkCodec: "VP8")
    let probe = fallbackSample(30, edge: 960, available: 3_300_000, latency: 57)
    let busy = fallbackSample(30, edge: 1280, available: 4_120_000, latency: 54)
    for _ in 0..<2 { plan.observe(probe, bitrateKbps: 1_640) }
    for _ in 0..<5 { plan.observe(busy, bitrateKbps: 1_970) }
    #expect(plan.encoding.scale == 1.5)
    plan.observe(busy, bitrateKbps: 130)
    plan.observe(busy, bitrateKbps: 2_060)
    plan.observe(busy, bitrateKbps: 130)
    #expect(plan.encoding.scale == 1.5)
    plan.observe(busy, bitrateKbps: 180)
    #expect(plan.encoding.scale == 1)
    // No oscillation when motion resumes after a successful promotion.
    for _ in 0..<4 { plan.observe(busy, bitrateKbps: 3_510) }
    #expect(plan.encoding.scale == 1)

    var wide = AdaptiveQuality(crossNetworkCodec: "VP8")
    for _ in 0..<3 { wide.observe(busy) }
    #expect(wide.encoding.scale == 1.5)
    let spare = fallbackSample(30, edge: 1280, available: 6_500_000, latency: 54)
    for _ in 0..<2 { wide.observe(spare, bitrateKbps: 2_020) }
    #expect(wide.encoding.scale == 1)
}

@Test func boundOnlyTheFirstLargeCrossNetworkAV1Picture() {
    func start(_ codec: String? = "AV1", _ edge: Int? = 1920) -> AdaptiveQuality {
        AdaptiveQuality(crossNetworkCodec: codec, initialLongEdge: edge)
    }
    for plan in [start(nil), start("AV1", 1280), start("AV1", nil), start("VP9")] {
        #expect(plan.encoding.scale == 1 && plan.sampleIntervalSeconds == 3)
    }
    var normal = start()
    #expect(normal.encoding.profile == .balanced && normal.encoding.scale == 3)
    #expect(normal.encoding.maxBitrate == 950_000 && normal.sampleIntervalSeconds == 1)
    normal.observe(fallbackSample(28, edge: 640, codec: "AV1", available: 1_510_000, latency: 53))
    #expect(normal.encoding.scale == 1 && normal.sampleIntervalSeconds == 3)

    var weak = start()
    let low = fallbackSample(28, edge: 640, codec: "AV1", available: 890_000, latency: 62)
    for _ in 0..<6 { weak.observe(low, bitrateKbps: 760) }
    #expect(weak.encoding.scale == 3 && weak.encoding.profile == .balanced)
    #expect(weak.sampleIntervalSeconds == 3)
    weak.observe(fallbackSample(30, edge: 640, codec: "AV1", available: 1_580_000, latency: 67))
    #expect(weak.encoding.scale == 1)

    var quiet = start()
    quiet.observe(low, bitrateKbps: 48)
    quiet.observe(low, bitrateKbps: nil)
    quiet.observe(low, bitrateKbps: 40)
    #expect(quiet.encoding.scale == 3)
    quiet.observe(low, bitrateKbps: 28)
    #expect(quiet.encoding.scale == 1)

    for sample in [fallbackSample(29, codec: "AV1", available: 1_600_000, latency: 10),
                   fallbackSample(29, codec: "AV1", available: 950_000, latency: nil),
                   fallbackSample(30, codec: "AV1", available: nil),
                   fallbackSample(22, codec: "H264", available: 900_000)] {
        var changed = start()
        changed.observe(sample)
        #expect(changed.encoding.scale == 1 && changed.sampleIntervalSeconds == 3)
    }
}

@Test func aNearbyRelayCanStillHaveALimitedUplink() {
    var plan = AdaptiveQuality(crossNetworkCodec: "AV1", initialLongEdge: 1920)
    // A busy sender briefly has a short round trip between two page changes.
    for (rate, latency) in [(943_000, 21), (830_000, 12), (694_000, 8), (930_000, 0)] {
        plan.observe(fallbackSample(29, edge: 640, codec: "AV1", available: rate, latency: latency),
                     bitrateKbps: 510)
        #expect(plan.encoding.scale == 3)
        #expect(plan.sampleIntervalSeconds == 3)
    }
    let idle = fallbackSample(5, edge: 640, codec: "AV1", available: 960_000, latency: 9)
    plan.observe(idle, bitrateKbps: 40)
    #expect(plan.encoding.scale == 3)
    plan.observe(idle, bitrateKbps: 32)
    #expect(plan.encoding.scale == 1)
    #expect(plan.encoding.profile == .balanced)
}

private func av1Sample(_ packets: Int?, _ delayMS: Int?, available: Int = 510_000,
                       latency: Int = 67, fps: Int = 30) -> LinkSample {
    LinkSample(roundTripMS: latency, outgoingBPS: available, fps: fps, bytes: 1_900_000,
               codec: "AV1", frameLongEdge: 1920, packetsSent: packets, totalPacketSendDelayMS: delayMS)
}

@Test func keepHealthyAV1WhenAnEstimateDropsButPacketsLeavePromptly() {
    var plan = AdaptiveQuality()
    plan.observe(av1Sample(1_000, 17_000, available: 3_600_000), bitrateKbps: 612)
    for i in 1...4 {
        plan.observe(av1Sample(1_000 + 180 * i, 17_000 + 600 * i), bitrateKbps: 655)
    }
    #expect(plan.encoding.scale == 1 && plan.current == .balanced)

    for invalid in [av1Sample(nil, 18_000), av1Sample(1_130, nil), av1Sample(900, 16_000),
                    av1Sample(1_000, 17_000), av1Sample(1_130, 16_000),
                    av1Sample(1_130, 17_300, latency: 295), av1Sample(1_130, 17_300, fps: 14)] {
        var guarded = AdaptiveQuality()
        guarded.observe(av1Sample(1_000, 17_000), bitrateKbps: 655)
        guarded.observe(invalid, bitrateKbps: 655)
        #expect(guarded.encoding.scale == 3)
    }
}

private func restoredAV1Detail() -> AdaptiveQuality {
    var plan = AdaptiveQuality(crossNetworkCodec: "AV1", initialLongEdge: 1920)
    func small(_ packets: Int, _ delay: Int) -> LinkSample {
        LinkSample(roundTripMS: 61, outgoingBPS: 887_000, fps: 29, bytes: nil, codec: "AV1",
                   frameLongEdge: 640, packetsSent: packets, totalPacketSendDelayMS: delay)
    }
    plan.observe(small(59, 2_113))
    plan.observe(small(146, 2_122), bitrateKbps: 20)
    plan.observe(small(235, 2_143), bitrateKbps: 27)
    return plan
}

@Test func restoringStillAV1DetailDoesNotTriggerAnotherResize() {
    var plan = restoredAV1Detail()
    #expect(plan.encoding.scale == 1 && plan.encoding.maxBitrate == 950_000)
    let keyframe = av1Sample(457, 12_489, available: 353_000)
    plan.observe(keyframe, bitrateKbps: 352)
    #expect(plan.encoding.scale == 1)
    var repeated = plan
    repeated.observe(av1Sample(628, 22_000, available: 412_000), bitrateKbps: 300)
    #expect(repeated.encoding.scale == 3)
    for n in 0..<4 {
        plan.observe(av1Sample(490 + n * 90, 12_510 + n * 250, available: 353_000), bitrateKbps: 21)
        #expect(plan.encoding.scale == 1)
    }
    // ScreenCaptureKit may have no complete frame to submit while the screen is still.
    let idle = fallbackSample(0, source: 0, codec: "AV1", available: 353_000, latency: 61)
    for _ in 0..<4 {
        plan.observe(idle, bitrateKbps: 0)
        #expect(plan.encoding.scale == 1)
    }
}

@Test func restoringDetailStillRespondsToBusyOrDelayedAV1() {
    for (rate, rtt, fps) in [(880, 61, 29), (350, 208, 29), (350, 61, 12)] {
        var plan = restoredAV1Detail()
        plan.observe(av1Sample(457, 12_489, available: 353_000, latency: rtt, fps: fps), bitrateKbps: rate)
        #expect(plan.encoding.scale == 3)
    }
    var plan = AdaptiveQuality(crossNetworkCodec: "AV1", initialLongEdge: 1920)
    for _ in 0..<5 {
        plan.observe(fallbackSample(8, edge: 640, codec: "AV1", available: 680_000, latency: 305), bitrateKbps: 32)
        #expect(plan.encoding.scale == 3)
    }
}

@Test func whileViewingMostlyStillPagesAV1KeepsHeadroomForTheNextBurst() {
    var plan = AdaptiveQuality(crossNetworkCodec: "AV1", initialLongEdge: 1920)
    plan.observe(fallbackSample(29, edge: 640, codec: "AV1", available: 1_350_000))
    #expect(plan.encoding.scale == 1 && plan.encoding.maxBitrate == 950_000)
    let quiet = fallbackSample(29, codec: "AV1", available: 2_338_000)
    plan.observe(quiet, bitrateKbps: 221)
    #expect(plan.encoding.scale == 1 && plan.encoding.maxBitrate == 950_000)
    for rate in [nil, -1, 971] {
        plan.observe(quiet, bitrateKbps: rate)
        #expect(plan.encoding.maxBitrate == 4_000_000)
    }
    plan.observe(fallbackSample(29, codec: "AV1", available: 7_000_000), bitrateKbps: 213)
    #expect(plan.encoding.maxBitrate == 4_000_000)
}

@Test func whileViewingMostlyStillPagesLocalOrIncompleteReportsKeepTheirCeiling() {
    var local = AdaptiveQuality()
    local.observe(fallbackSample(29, codec: "AV1", available: 2_356_000, latency: 1), bitrateKbps: 100)
    #expect(local.encoding.maxBitrate == 4_000_000)
    var remote = AdaptiveQuality(crossNetworkCodec: "AV1")
    for missing in [nil, -1] {
        remote.observe(fallbackSample(29, codec: "AV1", available: 2_356_000, latency: missing), bitrateKbps: 100)
        #expect(remote.encoding.maxBitrate == 4_000_000)
    }
    remote.observe(fallbackSample(29, codec: "AV1", available: 2_356_000, latency: 9), bitrateKbps: 100)
    #expect(remote.encoding.maxBitrate == 950_000)
}

@Test func crossNetworkFallbackSurvivesNarrowUplinksAndRecoversInSteps() {
    for codec in ["H264", "VP8"] {
        var plan = AdaptiveQuality(crossNetworkCodec: codec, initialLongEdge: 1920)
        #expect(plan.sampleIntervalSeconds == 1)
        plan.observe(fallbackSample(28, edge: 1280, codec: codec, available: 900_000))
        #expect(plan.encoding.scale == 3 && plan.encoding.maxBitrate == 950_000)
        #expect(plan.sampleIntervalSeconds == 3)
        for _ in 0..<4 {
            plan.observe(fallbackSample(28, edge: 640, codec: codec, available: 1_420_000), bitrateKbps: 300)
            #expect(plan.encoding.scale == 3)
        }
        let rising = fallbackSample(28, edge: 640, codec: codec, available: 1_800_000)
        plan.observe(rising, bitrateKbps: 660)
        #expect(plan.encoding.scale == 3)
        plan.observe(fallbackSample(28, edge: 640, codec: codec, available: nil))
        plan.observe(rising, bitrateKbps: 660)
        #expect(plan.encoding.scale == 3)
        plan.observe(rising, bitrateKbps: 660)
        #expect(plan.encoding.scale == (codec == "H264" ? 1.5 : 2))
        plan.observe(fallbackSample(28, edge: 960, codec: codec, available: 700_000))
        plan.observe(fallbackSample(29, codec: "AV1", available: 4_900_000))
        #expect(plan.encoding.scale == 1)
        let small = AdaptiveQuality(crossNetworkCodec: codec, initialLongEdge: 960)
        #expect(small.sampleIntervalSeconds == 3 && small.encoding.scale < 3)
    }
}

@Test func crossNetworkFallbackCanRecoverOnTheFirstStrongEstimate() {
    for codec in ["H264", "VP8"] {
        var plan = AdaptiveQuality(crossNetworkCodec: codec, initialLongEdge: 1920)
        #expect(plan.encoding.scale == 3 && plan.encoding.maxBitrate == 950_000)
        let strong = fallbackSample(28, edge: 640, codec: codec, available: 1_790_000, latency: 75)
        plan.observe(strong)
        #expect(plan.encoding.scale == (codec == "H264" ? 1.5 : 2))
        #expect(plan.sampleIntervalSeconds == 3)
        var delayed = AdaptiveQuality(crossNetworkCodec: codec, initialLongEdge: 1920)
        delayed.observe(fallbackSample(28, edge: 640, codec: codec, available: 1_790_000, latency: 203))
        #expect(delayed.encoding.scale == 3)
        for _ in 0..<3 {
            delayed.observe(LinkSample(roundTripMS: 70, outgoingBPS: 2_500_000, fps: 28, bytes: nil))
            #expect(delayed.encoding.scale == 3)
        }
        delayed.observe(strong)
        #expect(delayed.encoding.scale == 3)
        delayed.observe(strong)
        #expect(delayed.encoding.scale == (codec == "H264" ? 1.5 : 2))
    }
}

@Test func crossNetworkFallbackCanRestoreAStableDistantPicture() {
    for codec in ["H264", "VP8"] {
        var plan = AdaptiveQuality(crossNetworkCodec: codec, initialLongEdge: 1920)
        let distant = fallbackSample(28, edge: 640, codec: codec, available: 2_610_000, latency: 188)
        plan.observe(distant)
        #expect(plan.encoding.scale == 3)
        plan.observe(distant)
        #expect(plan.encoding.scale == (codec == "H264" ? 1.5 : 2))
        for (rate, latency) in [(940_000, 188), (2_610_000, 280)] {
            var weak = AdaptiveQuality(crossNetworkCodec: codec, initialLongEdge: 1920)
            for _ in 0..<4 {
                weak.observe(fallbackSample(27, edge: 640, codec: codec, available: rate, latency: latency))
                #expect(weak.encoding.scale == 3)
            }
        }
    }
}

@Test func crossNetworkFallbackIgnoresASingleLowReadingWhileKeepingUp() {
    for codec in ["H264", "VP8"] {
        var plan = AdaptiveQuality(crossNetworkCodec: codec, initialLongEdge: 1920)
        let clear = fallbackSample(29, edge: 1280, codec: codec, available: 1_845_000)
        let dip = fallbackSample(29, edge: 960, codec: codec, available: 1_068_000, latency: 90)
        plan.observe(clear)
        let start = plan.encoding
        for _ in 0..<2 {
            plan.observe(dip, bitrateKbps: 560)
            #expect(plan.encoding == start)
            plan.observe(clear, bitrateKbps: 550)
        }
        var over = plan
        over.observe(dip, bitrateKbps: 1_080)
        #expect(over.encoding.scale == 3)
        plan.observe(dip, bitrateKbps: 560)
        plan.observe(dip, bitrateKbps: 560)
        #expect(plan.encoding.scale == 3)
    }
}

@Test func queuedAV1BurstsRequireARealIntervalAndALowEstimate() {
    var plan = AdaptiveQuality()
    plan.observe(av1Sample(200, 6_000), bitrateKbps: 155)
    #expect(plan.encoding.scale == 1)
    plan.observe(av1Sample(295, 8_700, available: 2_350_000), bitrateKbps: 190)
    #expect(plan.encoding.scale == 1)
    plan.observe(av1Sample(380, 11_000, available: 310_000), bitrateKbps: 194)
    #expect(plan.encoding.scale == 3 && plan.current == .balanced)
    plan.observe(av1Sample(451, 11_030, available: 1_710_000), bitrateKbps: 188)
    #expect(plan.encoding.scale == 1)

    for bitrate in [nil, -1] {
        var reset = AdaptiveQuality()
        reset.observe(av1Sample(200, 300), bitrateKbps: 182)
        reset.observe(av1Sample(280, 5_000), bitrateKbps: bitrate)
        #expect(reset.encoding.scale == 1)
    }
}

@Test func restoreQuietAV1AfterSustainedStarvation() {
    var plan = AdaptiveQuality()
    for _ in 0..<2 {
        plan.observe(fallbackSample(7, codec: "AV1", available: 615_000), bitrateKbps: 440)
    }
    #expect(plan.current == .smooth)
    let quiet = fallbackSample(18, edge: 640, codec: "AV1", available: 930_000, latency: 60)
    plan.observe(quiet, bitrateKbps: 20)
    plan.observe(quiet, bitrateKbps: nil)
    plan.observe(quiet, bitrateKbps: 30)
    #expect(plan.encoding.scale == 3)
    plan.observe(quiet, bitrateKbps: 37)
    #expect(plan.encoding.scale == 1 && plan.current == .balanced)
}

@Test func avoidIntermediateAV1ScaleUnderSustainedPressure() {
    let busy = fallbackSample(18, codec: "AV1", available: 450_000, latency: 78)
    var plan = AdaptiveQuality()
    plan.observe(busy, bitrateKbps: 695)
    #expect(plan.encoding.scale == 1)
    plan.observe(busy, bitrateKbps: 720)
    #expect(plan.encoding.scale == 3 && plan.encoding.profile == .balanced)
    #expect(plan.encoding.maxBitrate == 950_000)
    let low = fallbackSample(30, edge: 640, codec: "AV1", available: 970_000, latency: 79)
    plan.observe(low, bitrateKbps: 510)
    #expect(plan.encoding.scale == 3)
    plan.observe(low, bitrateKbps: 37)
    plan.observe(low, bitrateKbps: 29)
    #expect(plan.encoding.scale == 1 && plan.encoding.profile == .balanced)
}

@Test func av1UnderSustainedFrameStarvationCanRecoverFromItsOwnCap() {
    let stalled = fallbackSample(4, codec: "AV1", available: 690_000, latency: 88)
    var plan = AdaptiveQuality(crossNetworkCodec: "AV1")
    plan.observe(stalled, bitrateKbps: 765)
    #expect(plan.encoding.scale == 1)
    plan.observe(stalled, bitrateKbps: 765)
    #expect(plan.current == .smooth && plan.encoding.scale == 3)
    #expect(plan.encoding.maxBitrate == 950_000)
    for _ in 0..<4 {
        plan.observe(fallbackSample(18, edge: 640, codec: "AV1", available: 1_770_000), bitrateKbps: 710)
    }
    #expect(plan.current == .balanced && plan.encoding.scale == 1)
    for _ in 0..<2 { plan.observe(stalled, bitrateKbps: 800) }
    plan.observe(fallbackSample(12, codec: "H264", available: 850_000), bitrateKbps: 900)
    #expect(plan.encoding.scale == 1.5 && plan.encoding.maxBitrate == 1_500_000)
    var small = AdaptiveQuality()
    for _ in 0..<4 {
        small.observe(fallbackSample(5, edge: 800, codec: "AV1", available: 690_000), bitrateKbps: 800)
    }
    #expect(small.current == .smooth && small.encoding.scale == 1.5)
}
