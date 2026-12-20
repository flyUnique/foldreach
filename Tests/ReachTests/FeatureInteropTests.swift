import Foundation
import Testing
import ReachCore
@testable import ReachMesh
import ReachRTC
@testable import ReachWorkspace

/// Exposes two synthetic monitors and a synthetic tone to external client tests.
/// All buffers and identities are scoped to the test session.
@MainActor
final class InteropDesktop: Desktop {
    let base: TestScreen
    var displayCount: Int { 2 }
    var index = 0
    var quality = DesktopQuality.auto
    var audio = false
    var size: CGSize { index == 0 ? base.size : CGSize(width: 640, height: 800) }
    private var output: Task<Void, Never>?
    init(_ base: TestScreen) { self.base = base }
    func start(_ source: FrameSource, control: Bool,
               stopped: @escaping @MainActor @Sendable () -> Void) async throws {
        try await base.start(source, control: control, stopped: stopped)
    }
    func apply(_ input: Input) { base.apply(input) }
    func stop() { output?.cancel(); base.stop() }
    func configure(index: Int, quality: DesktopQuality, audio: Bool,
                   sendAudio: @escaping @MainActor @Sendable (Data) -> Void) async throws {
        guard index == 0 || index == 1 else { throw ReachError.invalid }
        self.index = index
        self.quality = quality
        self.audio = audio
        output?.cancel()
        if audio {
            let tone = (0..<320).map { Int16(10_000 * sin(Double($0) * .pi / 20)).littleEndian }
            let samples = tone.withUnsafeBytes { Data($0) }
            output = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(20))
                    if !Task.isCancelled { sendAudio(samples) }
                }
            }
        }
    }
}

@MainActor
private func untilFeature(_ session: Session, _ condition: () -> Bool) async throws {
    for _ in 0..<550 {
        if condition() { return }
        guard session.phase == .live else { throw ReachError.closed }
        try await Task.sleep(for: .milliseconds(30))
    }
    try #require(condition())
}

@MainActor
func testViewerTools(_ session: Session, desktop: InteropDesktop, runner: Wire) async throws {
    try #require(session.extras == [.display, .transfer, .audioPCM, .quality])
    try #require(session.offerTransfer(type: .file, name: "互通测试.bin", data: Data(repeating: 91, count: 283_010)))
    try await Step("viewerTools").send(runner)
    try await untilFeature(session) { session.incomingOffer != nil }
    try #require(session.received == nil)
    session.acceptTransfer()
    try await untilFeature(session) { session.received != nil && session.outgoingOffer == nil }
    let answer = try await Step.read(runner)
    try #require(answer.step == "toolsChecked")
    try #require(session.received?.data == Data("临时测试文本".utf8))
    try #require(desktop.index == 1 && desktop.quality == .smooth && !desktop.audio)
    session.transfers.clearReceived()
}

@MainActor
private final class InteropPlayback: SystemAudioPlayback {
    private(set) var packets = 0
    private(set) var stopped = false
    func append(_ packet: Data) {
        guard packet.count == 640 else { return }
        let audible = packet.withUnsafeBytes { bytes in
            (0..<320).contains {
                let sample = bytes.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)
                return abs(Int(Int16(littleEndian: sample))) > 1_000
            }
        }
        if audible { packets += 1 }
    }
    func stop() { stopped = true }
}

@MainActor
func testSharingTools(_ viewer: Session, runner: Wire) async throws {
    try #require(viewer.extras == [.display, .transfer, .audioPCM, .quality])
    try await untilFeature(viewer) { viewer.displayCount == 2 }
    viewer.selectDisplay(1)
    try await untilFeature(viewer) { viewer.displayIndex == 1 && viewer.pendingDisplay == nil }
    try #require(viewer.size == CGSize(width: 640, height: 800))
    viewer.selectQuality(.smooth)
    let sink = InteropPlayback()
    viewer.playback = sink
    viewer.enableAudio(true)
    try await untilFeature(viewer) { sink.packets >= 3 }
    viewer.enableAudio(false)
    try await untilFeature(viewer) { sink.stopped && !viewer.audioEnabled }
    try #require(viewer.offerTransfer(type: .text, name: "clipboard.txt", data: Data("临时测试文本".utf8)))
    try await Step("sharingTools").send(runner)
    try await untilFeature(viewer) { viewer.incomingOffer != nil }
    try #require(viewer.received == nil)
    viewer.acceptTransfer()
    let answer = try await Step.read(runner)
    try #require(answer.step == "toolsChecked")
    try #require(viewer.received?.data == Data(repeating: 42, count: 302_006))
    viewer.transfers.clearReceived()
}
