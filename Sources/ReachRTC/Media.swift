import AVFoundation
import ReachCore
@preconcurrency import WebRTC

/// The platform owns a single serial capture queue. The immutable WebRTC source
/// retains each frame through native encoding. No frame is queued on the UI thread.
public final class FrameSource: @unchecked Sendable {
    fileprivate let video: RTCVideoSource
    private let capturer: RTCVideoCapturer

    fileprivate init(_ video: RTCVideoSource) {
        self.video = video
        capturer = RTCVideoCapturer(delegate: video)
    }

    public func push(_ pixels: CVPixelBuffer, timestamp: Int64) {
        let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixels),
                                  rotation: ._0, timeStampNs: timestamp)
        video.capturer(capturer, didCapture: frame)
    }
}

public enum Message: Codable, Sendable {
    case heartbeat, end
    case input(Input)
    case login(LoginControl)
    case extra(DesktopExtra)
}

/// In-session state transitions. Only the host announces an unlocked console.
public enum LoginControl: Codable, Sendable {
    case ready, unavailable, acknowledge, cancelled
    case desktop(Int, Int)
    case attached, desktopReady
}

public enum MediaEvent: Sendable {
    case connected, disconnected, networkLost, heartbeat
    case input(Input)
    case login(LoginControl)
    case screenSharing(Data)
    case extra(DesktopExtra), chunk(TransferChunk), audio(Data, opus: Bool)
    case path(relayed: Bool)
}

/// One WebRTC peer, one desktop video track and one reliable negotiated control channel.
/// Exchange the complete descriptions through the authenticated signaling channel.
@MainActor
public final class Media {
    private static let factory: RTCPeerConnectionFactory = {
        // M159's public ObjC factory has no per-factory trials parameter yet.
        // Initialize once before any RTC objects. Prefer timely desktop frames
        // even when the receiver estimates extra delay after a large keyframe.
        let playout = "min_ms:0,max_ms:100"
        RTCInitFieldTrialDictionary(["WebRTC-ForcePlayoutDelay": playout,
                                     "WebRTC-ForceSendPlayoutDelay": playout,
                                     // M159 applies this limit to real-time sources. The
                                     // screenshare pacer below has its own network policy.
                                     "WebRTC-Video-Pacing": "max_delay:55ms",
                                     "WebRTC-ProbingScreenshareBwe": "1.18,220,80,40,-60,3"])
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: DesktopEncoderFactory(),
                                        decoderFactory: DesktopDecoderFactory())
    }()
    private let delegate = PeerDelegate()
    private let crossNetwork: Bool
    private var startingOnLAN: Bool
    private let peer: RTCPeerConnection
    private let data: RTCDataChannel
    private let constraints: RTCMediaConstraints
    public let source: FrameSource?
    public var events: AsyncStream<MediaEvent> { delegate.pipe.stream }
    public var isOpen: Bool { data.readyState == .open }
    public var isActive: Bool { isOpen && delegate.active }
    public var acceptsInput: Bool { isOpen && delegate.acceptsInput }

    /// Close input admission before capture setup. An acknowledged display
    /// change reopens it only after all pending switches are complete.
    public func setInput(_ enabled: Bool, didSwitch: Bool = false) {
        delegate.setInput(enabled, didSwitch: didSwitch)
    }
    var track: RTCVideoTrack? { peer.receivers.compactMap { $0.track as? RTCVideoTrack }.first }

    public init(host: Bool, ice: ICE?) throws {
        let factory = Self.factory
        crossNetwork = ice != nil
        startingOnLAN = host && ice == nil
        constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        if let ice {
            configuration.iceTransportPolicy = ice.relayOnly ? .relay : .all
            configuration.iceServers = [
                RTCIceServer(urlStrings: ["stun:\(ice.server):3478"]),
                RTCIceServer(urlStrings: ["turn:\(ice.server):3478?transport=udp",
                                          "turn:\(ice.server):3478?transport=tcp"],
                             username: ice.user, credential: ice.password)
            ]
        }
        guard let peer = factory.peerConnection(with: configuration, constraints: constraints,
                                               delegate: delegate) else { throw ReachError.media }
        self.peer = peer
        let settings = RTCDataChannelConfiguration()
        settings.isNegotiated = true
        settings.channelId = 0
        settings.isOrdered = true
        guard let channel = peer.dataChannel(forLabel: "foldreach/1", configuration: settings) else {
            throw ReachError.media
        }
        data = channel
        channel.delegate = delegate
        if host {
            // Only LAN uses the real-time packet scheduler. The same platform
            // screen capturer owns both sources. No camera device is requested.
            let feed = FrameSource(factory.videoSource(forScreenCast: ice != nil))
            let track = factory.videoTrack(with: feed.video, trackId: "desktop")
            let options = RTCRtpTransceiverInit()
            options.direction = .sendOnly
            options.streamIds = ["display"]
            guard let transceiver = peer.addTransceiver(with: track, init: options) else { throw ReachError.media }
            if ice != nil, let formats = DesktopCodecs.crossNetworkPreference(
                factory.rtpSenderCapabilities(forKind: "video").codecs
            ) {
                // Leave WebRTC's defaults intact if it rejects the proposed order.
                try? transceiver.setCodecPreferences(formats, error: ())
            }
            source = feed
        } else {
            source = nil
        }
    }

    public func offer() async throws -> String {
        try await local(peer.offer(for: constraints))
    }

    public func answer(_ offer: String) async throws -> String {
        try await peer.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offer))
        guard track != nil else { throw ReachError.media }
        return try await local(peer.answer(for: constraints))
    }

    public func finish(_ answer: String) async throws {
        try await peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer))
    }

    private func local(_ description: RTCSessionDescription) async throws -> String {
        try await peer.setLocalDescription(description)
        if peer.iceGatheringState != .complete {
            try await delegate.gathering.wait()
        }
        try Task.checkCancellation()
        guard let sdp = peer.localDescription?.sdp, sdp.contains("a=candidate:") else { throw ReachError.media }
        return sdp
    }

    public func send(_ message: Message) throws {
        let payload = try JSONEncoder().encode(message)
        let limit: UInt64
        switch message {
        case .input: limit = 192 * 1024
        default: limit = 512 * 1024
        }
        guard isOpen, data.bufferedAmount < limit, payload.count <= 1024,
              data.sendData(RTCDataBuffer(data: payload, isBinary: true)) else { throw ReachError.closed }
    }

    /// The workspace owns the eight-chunk credit window and validates consent.
    public func sendChunk(_ offer: TransferOffer, data bytes: Data, index: Int) throws {
        let packet = try TransferChunk.packet(offer, data: bytes, index: index)
        guard isOpen, data.bufferedAmount < 256 * 1024,
              data.sendData(RTCDataBuffer(data: packet, isBinary: true)) else { throw ReachError.closed }
    }

    /// Drop congested audio instead of letting an unbounded backlog delay input.
    /// The authorized sender supplies a 20 ms PCM block or a negotiated raw Opus packet.
    public func sendAudio(_ bytes: Data, opus: Bool = false) {
        guard isOpen, data.bufferedAmount < 16 * 1024,
              opus ? DesktopSound.validOpus(bytes) : bytes.count == 640 else { return }
        _ = data.sendData(RTCDataBuffer(data: Data([opus ? 3 : 2]) + bytes, isBinary: true))
    }

    /// The caller owns this policy for one negotiated sender. Only pass
    /// initialLongEdge before capture starts. Unknown codecs retain the default.
    public func startAutomaticQuality(initialLongEdge: Int? = nil) -> AdaptiveQuality {
        let codec = crossNetwork ? peer.senders.first(where: { $0.track is RTCVideoTrack })?.parameters.codecs.first?.name : nil
        let policy = AdaptiveQuality(crossNetworkCodec: codec, initialLongEdge: initialLongEdge)
        setEncoding(policy.encoding)
        return policy
    }

    /// Apply a new automatic target to this peer without renegotiation.
    public func setEncoding(_ target: AdaptiveQuality.Encoding) {
        tune(target.profile, scale: target.scale, maxBitrate: target.maxBitrate)
    }

    /// Set the requested preset. WebRTC may reduce its rate at any time.
    public func setQuality(_ profile: DesktopQuality, adapting: Bool = false, reduceForMotion: Bool = false) {
        let scaleDown = adapting && (profile == .smooth || (profile == .balanced && reduceForMotion))
        tune(profile, scale: scaleDown ? 1.5 : 1, maxBitrate: profile.maxBitrate)
    }

    private func tune(_ profile: DesktopQuality, scale: Double, maxBitrate: Int) {
        guard source != nil, let sender = peer.senders.first(where: { $0.track is RTCVideoTrack }) else { return }
        let parameters = sender.parameters
        for encoding in parameters.encodings {
            encoding.maxBitrateBps = NSNumber(value: maxBitrate)
            encoding.maxFramerate = NSNumber(value: profile.framesPerSecond)
            encoding.scaleResolutionDownBy = NSNumber(value: scale)
        }
        if startingOnLAN {
            parameters.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainResolution.rawValue)
        }
        sender.parameters = parameters
        if let estimate = DesktopCodecs.initialBPS(profile, local: startingOnLAN) {
            _ = peer.setBweMinBitrateBps(nil, currentBitrateBps: NSNumber(value: estimate), maxBitrateBps: nil)
        }
        startingOnLAN = false
    }

    /// Extract only numeric metrics and a known codec name. No candidate addresses, SDP,
    /// device names or other sensitive report fields leave the RTC layer.
    public func sample() async -> LinkSample {
        let report = await peer.statistics()
        let entries = report.statistics.values
        let transport = entries.first { $0.type == "transport" }
        let pair = (transport?.values["selectedCandidatePairId"] as? String).flatMap { report.statistics[$0] }
        let video = entries.first {
            $0.type == (source == nil ? "inbound-rtp" : "outbound-rtp") && $0.values["kind"] as? String == "video"
        }
        func metric(_ stats: RTCStatistics?, _ key: String, scale: Double = 1) -> Int? {
            guard let value = (stats?.values[key] as? NSNumber)?.doubleValue,
                  value >= 0, value * scale < Double(Int.max) else { return nil }
            return Int(value * scale)
        }
        let type = (video?.values["codecId"] as? String).flatMap { report.statistics[$0]?.values["mimeType"] as? String }
        let codec = type.flatMap { ["video/H264", "video/VP8", "video/VP9", "video/AV1"].contains($0) ? String($0.dropFirst(6)) : nil }
        let efficient = video?.values[source == nil ? "powerEfficientDecoder" : "powerEfficientEncoder"] as? NSNumber
        let input = (video?.values["mediaSourceId"] as? String).flatMap { report.statistics[$0] }
        let edge = max(metric(video, "frameWidth") ?? 0, metric(video, "frameHeight") ?? 0)
        return LinkSample(roundTripMS: metric(pair, "currentRoundTripTime", scale: 1000),
                          outgoingBPS: metric(pair, "availableOutgoingBitrate"),
                          fps: metric(video, "framesPerSecond"),
                          bytes: metric(video, source == nil ? "bytesReceived" : "bytesSent"),
                          codec: codec, powerEfficient: efficient?.boolValue,
                          captureFPS: metric(input, "framesPerSecond"), frameLongEdge: edge > 0 ? edge : nil,
                          bandwidthLimited: video?.values["qualityLimitationReason"] as? String == "bandwidth",
                          packetsSent: metric(video, "packetsSent"),
                          totalPacketSendDelayMS: metric(video, "totalPacketSendDelay", scale: 1000))
    }

    /// Send one credit-limited segment over the authenticated, ordered data channel.
    /// A leading zero distinguishes raw bytes from the bounded JSON control records.
    public func sendScreenSharing(_ bytes: Data) throws {
        guard (1...16384).contains(bytes.count) else { throw ReachError.invalid }
        guard isOpen, data.bufferedAmount < 384 * 1024,
              data.sendData(RTCDataBuffer(data: Data([0]) + bytes, isBinary: true)) else { throw ReachError.closed }
    }

    public func close(gracefully: Bool = true) {
        if gracefully && isOpen { try? send(.end) }
        delegate.gathering.close()
        delegate.pipe.continuation.finish()
        data.delegate = nil
        peer.delegate = nil
        data.close()
        peer.close()
    }
}
