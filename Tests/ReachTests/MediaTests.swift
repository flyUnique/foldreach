import CoreVideo
import Foundation
import Testing
import ReachCore
@testable import ReachRTC
@preconcurrency import WebRTC

final class FrameProbe: NSObject, RTCVideoRenderer, Sendable {
    let frames = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        if let frame { frames.continuation.yield(Int(frame.width)) }
    }
}

@MainActor
@Test func webRTCTransportsVideoAndReturnInput() async throws {
    let host = try Media(host: true, ice: nil)
    let viewer = try Media(host: false, ice: nil)
    defer { host.close(); viewer.close() }
    let offer = try await host.offer()
    #expect(!offer.contains("m=audio"))
    let answer = try await viewer.answer(offer)
    try await host.finish(answer)
    for _ in 0..<150 where !viewer.isOpen || !host.isOpen { try await Task.sleep(for: .milliseconds(50)) }
    try #require(host.isOpen && viewer.isOpen)
    let input = Input.pointer(.leftDown, 0.25, 0.75)
    let event = Task<Input?, Never> {
        for await next in host.events {
            if case .input(let input) = next { return input }
        }
        return nil as Input?
    }
    try viewer.send(.input(input))
    try await verifyVideo(host: host, viewer: viewer)
    event.cancel()
    #expect(await event.value == input)
}

@MainActor
func verifyVideo(host: Media, viewer: Media, pixelsWide: Int = 640, pixelsHigh: Int = 360) async throws {
    let track = try #require(viewer.track)
    let probe = FrameProbe()
    track.add(probe)
    defer { track.remove(probe) }
    var buffer: CVPixelBuffer?
    let options = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
    let status = CVPixelBufferCreate(nil, pixelsWide, pixelsHigh, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                     options, &buffer)
    try #require(status == kCVReturnSuccess)
    let pixels = try #require(buffer)
    try #require(CVPixelBufferLockBaseAddress(pixels, []) == kCVReturnSuccess)
    for plane in 0..<2 {
        memset(CVPixelBufferGetBaseAddressOfPlane(pixels, plane), plane == 0 ? 80 : 128,
               CVPixelBufferGetBytesPerRowOfPlane(pixels, plane) * CVPixelBufferGetHeightOfPlane(pixels, plane))
    }
    CVPixelBufferUnlockBaseAddress(pixels, [])
    let source = try #require(host.source)
    let width = Task<Int?, Never> {
        for await width in probe.frames.stream where width == pixelsWide { return width }
        return nil
    }
    for _ in 0..<35 {
        source.push(pixels, timestamp: Int64(DispatchTime.now().uptimeNanoseconds))
        try await Task.sleep(for: .milliseconds(40))
    }
    width.cancel()
    #expect(await width.value == pixelsWide)
}

@MainActor
@Test func crossNetworkVideoKeepsEveryNegotiatedFallback() throws {
    let media = try Media(host: true, ice: nil)
    defer { media.close() }
    let factory = RTCPeerConnectionFactory(encoderFactory: DesktopEncoderFactory(),
                                           decoderFactory: DesktopDecoderFactory())
    let codecs = factory.rtpSenderCapabilities(forKind: "video").codecs
    let others = codecs.filter { $0.name != "AV1" }
    #expect(DesktopCodecs.crossNetworkPreference(others) == nil)
    #expect(DesktopCodecs.crossNetworkPreference([]) == nil)
    let preferred = try #require(DesktopCodecs.crossNetworkPreference(codecs))
    #expect(preferred.first?.name == "AV1")
    #expect(preferred.count == codecs.count)
    #expect(preferred.suffix(others.count).elementsEqual(others, by: { $0 === $1 }))
    #expect(preferred.contains { $0.name == "H264" })
    #expect(preferred.contains { $0.name == "VP8" })
}

@MainActor
@Test func codecPolicyPreservesFallbackAndOnlyPrimesLocalHD() throws {
    // Initialize the app's process-wide WebRTC settings before querying codecs.
    let media = try Media(host: true, ice: nil)
    defer { media.close() }
    let defaults = RTCDefaultVideoEncoderFactory().supportedCodecs()
    let legacy = DesktopCodecs.formats(defaults, highResolution: false)
    let modern = DesktopCodecs.formats(defaults, highResolution: true)
    #expect(legacy.map(\.parameters) == defaults.map(\.parameters))
    #expect(modern.map(\.name) == defaults.map(\.name))
    for (old, new) in zip(defaults, modern) {
        var expected = old.parameters
        if old.name == "H264" {
            let profile = try #require(expected["profile-level-id"])
            expected["profile-level-id"] = String(profile.prefix(4)) + "33"
        }
        #expect(expected == new.parameters)
    }
    for profile in DesktopQuality.allCases {
        #expect(DesktopCodecs.initialBPS(profile, local: false) == nil)
        #expect(DesktopCodecs.initialBPS(profile, local: true) == (profile == .smooth ? nil : 3_200_000))
    }
}

#if os(macOS) && arch(arm64)
@MainActor
@Test func desktopCodecsKeepSoftwareFallbackAndDecodeHighResolution() async throws {
    let host = try Media(host: true, ice: nil)
    let viewer = try Media(host: false, ice: nil)
    defer { host.close(); viewer.close() }
    let offer = try await host.offer()
    let fallback = offer.contains("VP8/90000")
    #expect(fallback)
    let answer = try await viewer.answer(offer)
    try await host.finish(answer)
    for _ in 0..<150 where !viewer.isOpen || !host.isOpen { try await Task.sleep(for: .milliseconds(50)) }
    try #require(host.isOpen && viewer.isOpen)
    for quality in [DesktopQuality.balanced, .sharp] {
        host.setQuality(quality)
        try await verifyVideo(host: host, viewer: viewer, pixelsWide: quality.longEdge,
                              pixelsHigh: quality.longEdge * 9 / 16)
    }
    if DesktopCodecs.supportsLevel51 {
        // Keep SDP out of assertion diagnostics, including on a failing test.
        let highProfile = answer.contains("profile-level-id=640c33")
        #expect(highProfile)
        let sample = await host.sample()
        #expect(sample.codec == "H264")
        #expect(sample.powerEfficient == true)
    }
}
#endif

@Test func candidateCollectionAcceptsEarlyCompletionAndIgnoresLaterRelay() async throws {
    let gathering = CandidateGathering()
    gathering.relayAvailable()
    gathering.complete()
    gathering.relayAvailable()
    try await gathering.wait()
}

@Test func candidateCollectionHonorsDeadlineGraceAndClose() async throws {
    let deadline = CandidateGathering()
    try await deadline.wait(maximum: .zero)
    let relay = CandidateGathering()
    relay.relayAvailable()
    try await relay.wait(grace: .zero)
    let closed = CandidateGathering()
    closed.close()
    await #expect(throws: ReachError.closed) { try await closed.wait() }
    let cancelled = CandidateGathering()
    let work = Task { try await cancelled.wait() }
    work.cancel()
    await #expect(throws: CancellationError.self) { try await work.value }
}
