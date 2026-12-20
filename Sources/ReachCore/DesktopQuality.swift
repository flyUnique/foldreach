import Foundation

/// Presets cap both capture and native RTP encoding. An automatic session starts
/// balanced and changes on sustained network or encoder pressure.
public enum DesktopQuality: String, Codable, CaseIterable, Sendable {
    case auto, smooth, balanced, sharp

    public var longEdge: Int {
        switch self {
        case .smooth: 1280
        case .balanced, .auto: 1920
        case .sharp: 2560
        }
    }
    public var framesPerSecond: Int { self == .smooth ? 18 : 30 }
    public var maxBitrate: Int {
        switch self {
        case .smooth: 1_500_000
        case .balanced, .auto: 4_000_000
        case .sharp: 8_000_000
        }
    }
}

public struct LinkSample: Sendable {
    public let roundTripMS: Int?
    public let outgoingBPS: Int?
    public let fps: Int?
    public let bytes: Int?
    /// Local RTP codec and efficiency hint. Unknown values remain absent.
    public let codec: String?
    public let powerEfficient: Bool?
    /// Source cadence and encoded long edge are absent when the sender has no
    /// statistics. Missing values cannot trigger a resolution reduction.
    public let captureFPS: Int?
    public let frameLongEdge: Int?
    public let bandwidthLimited: Bool
    /// Cumulative outgoing RTP counts for this video sender. A missing or
    /// reset value cannot be treated as a zero-delay interval.
    public let packetsSent: Int?
    public let totalPacketSendDelayMS: Int?
    public init(roundTripMS: Int?, outgoingBPS: Int?, fps: Int?, bytes: Int?,
                codec: String? = nil, powerEfficient: Bool? = nil,
                captureFPS: Int? = nil, frameLongEdge: Int? = nil, bandwidthLimited: Bool = false,
                packetsSent: Int? = nil, totalPacketSendDelayMS: Int? = nil) {
        self.roundTripMS = roundTripMS
        self.outgoingBPS = outgoingBPS
        self.fps = fps
        self.bytes = bytes
        self.codec = codec
        self.powerEfficient = powerEfficient
        self.captureFPS = captureFPS
        self.frameLongEdge = frameLongEdge
        self.bandwidthLimited = bandwidthLimited
        self.packetsSent = packetsSent
        self.totalPacketSendDelayMS = totalPacketSendDelayMS
    }

    /// Return the interval video rate in kilobits per second. Missing or reset
    /// counters and invalid time spans give nil. Only equal known counters
    /// represent an idle interval with zero bytes.
    public func bitrateKbps(since previous: LinkSample?, seconds: Double) -> Int? {
        guard let before = previous?.bytes, before >= 0,
              let bytes, bytes >= before, seconds.isFinite, seconds > 0 else { return nil }
        let rate = Double(bytes - before) * 8 / (1000 * seconds)
        return rate < Double(Int.max) ? Int(rate) : nil
    }
}

/// Reduce load on sustained pressure or a confirmed burst on a narrow link.
/// Restore detail as bandwidth recovers or the desktop becomes quiet.
public struct AdaptiveQuality: Sendable {
    public private(set) var current = DesktopQuality.balanced
    /// For busy VP8 desktops, keep the balanced frame rate and bitrate but
    /// encode fewer pixels until the desktop quiets down.
    public private(set) var reducedForMotion = false
    private var pressure = 0
    private var recovery = 0
    private var motionSamples = 0

    /// RTP limits for the current picture. Scaling leaves the capture size and input coordinates intact.
    public struct Encoding: Equatable, Sendable {
        public let profile: DesktopQuality
        public let scale: Double
        public let maxBitrate: Int
    }

    private enum Route {
        case compact, narrow, probe, open
    }
    private var route: Route?
    private var fallbackVP8 = false
    private var sampleFallback = false
    private var nextRoute: Route?
    private enum CompactAV1 {
        case initial, limited, starved
    }
    private var compactAV1: CompactAV1?
    private var quietSamples = 0
    private enum Detail { case active, restoring, quiet }
    private var detail: Detail = .active
    private let remoteAV1: Bool

    /// Ask for the first link estimate before the next regular heartbeat.
    public var sampleIntervalSeconds: Int { compactAV1 == .initial || sampleFallback ? 1 : 3 }

    public var encoding: Encoding {
        if compactAV1 != nil || (route == .compact && current != .sharp) {
            return Encoding(profile: current, scale: 3, maxBitrate: 950_000)
        }
        if detail != .active && current == .balanced && !reducedForMotion {
            return Encoding(profile: current, scale: 1, maxBitrate: 950_000)
        }
        if current != .sharp, let route, route != .open {
            // VP8 needs fewer pixels to keep up with motion on a narrow link.
            let small = fallbackVP8 && route == .narrow
            let ceiling = route == .probe ? 2_100_000 : (small ? 1_650_000 : 1_400_000)
            return Encoding(profile: current, scale: small ? 2 : 1.5, maxBitrate: min(current.maxBitrate, ceiling))
        }
        return Encoding(profile: current, scale: current == .smooth || reducedForMotion ? 1.5 : 1,
                        maxBitrate: current.maxBitrate)
    }

    /// Supply the primary codec for a cross-network sender. Pass the capture
    /// size only before its first picture. Smaller or unknown sources and
    /// manual changes back to auto skip the initial threefold reduction.
    /// Invalid or missing fallback estimates do not confirm any promotion.
    public init(crossNetworkCodec: String? = nil, initialLongEdge: Int? = nil) {
        remoteAV1 = crossNetworkCodec == "AV1"
        if remoteAV1, (initialLongEdge ?? 0) >= DesktopQuality.balanced.longEdge {
            compactAV1 = .initial
        }
        fallbackVP8 = crossNetworkCodec == "VP8"
        if crossNetworkCodec == "H264" || fallbackVP8 {
            sampleFallback = (initialLongEdge ?? 0) >= DesktopQuality.balanced.longEdge
            route = sampleFallback ? .compact : .narrow
        }
    }

    // A capped sender can plateau near twice its ceiling. Increase the budget
    // first so recovery does not require a large keyframe on an uncertain link.
    private mutating func updateRoute(_ sample: LinkSample, bitrateKbps: Int?) {
        guard let route else { return }
        let starting = sampleFallback
        sampleFallback = false
        if let codec = sample.codec {
            guard codec == "H264" || codec == "VP8" else {
                self.route = nil
                return
            }
            fallbackVP8 = codec == "VP8"
        }
        guard let available = sample.outgoingBPS, available >= 0,
              let latency = sample.roundTripMS, latency >= 0,
              route != .compact || sample.codec != nil else {
            nextRoute = nil
            return
        }
        if available < 1_150_000, sample.codec != nil,
           starting || (sample.frameLongEdge ?? 0) >= 960 {
            // An isolated dip between pages is not a reason to send another
            // keyframe when the current picture is within the estimate.
            if route != .compact, nextRoute != .compact, available >= 900_000, latency <= 125,
               (sample.fps ?? 0) >= 22, let bitrateKbps, (0..<(available / 1_200)).contains(bitrateKbps) {
                nextRoute = .compact
                return
            }
            self.route = .compact
            nextRoute = nil
            return
        }
        let target: Route
        if route == .compact {
            // A distant route can sustain 720p despite a higher base RTT.
            // Require two readings outside the low-latency window.
            target = available >= 1_620_000 && latency < 280 ? .narrow : .compact
        } else if latency < 30 {
            target = .open
        } else if available >= 3_850_000 && latency <= 125 {
            // Jumping from 720p to 1080p in mid-scroll can starve VP8 for
            // several seconds. Wait for a quiet interval on marginal links.
            let quiet = bitrateKbps.map { (0..<240).contains($0) } == true
            target = fallbackVP8 && route != .open && !quiet && available < 6_500_000 ? .probe : .open
        } else if available < 2_450_000 {
            target = .narrow
        } else if (route == .narrow && available >= 2_680_000 && latency <= 125) ||
                    (route == .open && available < 3_350_000) {
            target = .probe
        } else {
            target = route
        }
        if starting && route == .compact && target == .narrow && latency <= 125 {
            // A strong first estimate can restore the normal fallback sooner.
            self.route = target
            nextRoute = nil
        } else if route == target {
            nextRoute = nil
        } else if nextRoute == target {
            self.route = target
            nextRoute = nil
        } else {
            nextRoute = target
        }
    }

    // The bandwidth estimate can dip below the actual rate of an otherwise
    // steady stream. Page changes can also queue a burst between quiet frames.
    // Use interval deltas so the first keyframe cannot bias the whole call.
    private var sent: (packets: Int, delayMS: Int)?

    private mutating func averageSendDelay(_ sample: LinkSample) -> Double? {
        guard sample.codec == "AV1",
              let packets = sample.packetsSent, packets >= 0,
              let delay = sample.totalPacketSendDelayMS, delay >= 0 else {
            sent = nil
            return nil
        }
        defer { sent = (packets, delay) }
        guard let sent, packets > sent.packets, delay >= sent.delayMS else { return nil }
        return Double(delay - sent.delayMS) / Double(packets - sent.packets)
    }

    private mutating func updateCompactAV1(_ sample: LinkSample, bitrateKbps: Int?) -> Bool {
        guard let compactAV1 else { return false }
        if let codec = sample.codec, codec != "AV1" {
            self.compactAV1 = nil
            quietSamples = 0
            return false
        }
        let quiet = bitrateKbps.map { (0..<64).contains($0) } == true
        quietSamples = quiet ? quietSamples + 1 : 0
        let quietRecovery = quietSamples >= 2 && (sample.roundTripMS ?? .max) <= 125
        if compactAV1 == .starved {
            // After a scroll, recover text detail even if the bitrate cap
            // prevents the normal bandwidth probe from succeeding.
            guard quietRecovery, sample.codec == "AV1", sample.outgoingBPS != nil else { return false }
        } else if sample.codec == "AV1", let available = sample.outgoingBPS, available < 1_300_000,
                  let latency = sample.roundTripMS, latency >= 0, !quietRecovery {
            // Short round trips between page changes do not prove a faster
            // uplink. Keep the small picture until there is space to grow.
            self.compactAV1 = .limited
            let stalled = latency >= 280 || (1..<16).contains(sample.fps ?? 0)
            pressure = stalled ? pressure + 1 : 0
            if pressure >= 2 {
                self.compactAV1 = .starved
                current = .smooth
                pressure = 0
            }
            return true
        }
        // Restoring text on an otherwise idle, narrow uplink costs one large
        // keyframe. Keep the old ceiling for that first interval.
        if (quietRecovery || compactAV1 == .initial) && sample.codec == "AV1" &&
            (sample.outgoingBPS ?? .max) < 1_600_000 {
            detail = .restoring
        }
        self.compactAV1 = nil
        current = .balanced
        pressure = 0
        quietSamples = 0
        recovery = 0
        return true
    }

    /// Pass the video rate measured over this interval. A missing counter or a
    /// counter reset must be reported as nil, never as an idle interval.
    public mutating func observe(_ sample: LinkSample, bitrateKbps: Int? = nil) {
        updateRoute(sample, bitrateKbps: bitrateKbps)
        let justRestored = detail == .restoring
        detail = .active
        let delay = averageSendDelay(sample)
        if updateCompactAV1(sample, bitrateKbps: bitrateKbps) { return }
        let av1 = current == .balanced && sample.codec == "AV1"
        let large = (sample.frameLongEdge ?? 0) >= DesktopQuality.balanced.longEdge
        let narrow = (sample.outgoingBPS ?? .max) < 1_300_000
        let rate = bitrateKbps ?? -1
        // Limit the next page burst on a mostly quiet connection. Keep
        // resolution unchanged and lift the ceiling once motion resumes.
        if remoteAV1 && av1 && large && (sample.roundTripMS ?? -1) >= 0 && (0..<320).contains(rate) &&
            (1_300_000..<6_000_000).contains(sample.outgoingBPS ?? -1) {
            detail = .quiet
        }
        // A new keyframe can dominate one interval of queue statistics.
        // Do not mask a busy sender or two consecutive delayed intervals.
        let lowCapture = (0..<16).contains(sample.captureFPS ?? -1)
        let settled = justRestored && (0..<480).contains(rate) && (sample.roundTripMS ?? .max) <= 125 &&
            (lowCapture || (sample.fps ?? 0) >= 22)
        let queued = av1 && large && narrow && rate >= 0 && !settled && (delay ?? 0) >= 20
        let idle = av1 && lowCapture && (0..<64).contains(rate) && (sample.roundTripMS ?? .max) <= 125
        let clear = (0..<950).contains(rate) && (delay ?? .infinity) < 8 && (sample.roundTripMS ?? .max) <= 125
        let fits = (av1 || route == .compact) && (sample.fps ?? 0) >= 22 && rate >= 0 &&
            (rate < (sample.outgoingBPS ?? 0) / 1_200 || clear)
        let slow = queued || sample.roundTripMS.map { $0 >= 280 } == true ||
            (!idle && !fits && sample.outgoingBPS.map { $0 < (current == .sharp ? 4_000_000 : 1_600_000) } == true)
        let recoveryBPS = compactAV1 == .starved ? 1_700_000 : (route == .narrow || route == .probe ? 1_950_000 : 3_000_000)
        let fast = sample.roundTripMS.map { $0 <= 125 } == true &&
            sample.outgoingBPS.map { $0 >= (current == .smooth ? recoveryBPS : 7_000_000) } == true
        pressure = slow ? pressure + 1 : 0
        if slow {
            recovery = 0
            motionSamples = 0
            if pressure >= 2 || queued {
                // A non-integral scale can make every pixel change on a
                // moving desktop. Keep the cadence when encoding still fits.
                if current != .sharp, sample.codec == "AV1", narrow,
                   large || (current == .smooth && (sample.frameLongEdge ?? 0) >= 1280) {
                    let stalled = current == .smooth || (sample.roundTripMS ?? 0) >= 280 ||
                        (1..<16).contains(sample.fps ?? 0)
                    compactAV1 = stalled ? .starved : .limited
                    current = stalled ? .smooth : .balanced
                    quietSamples = 0
                } else {
                    current = current == .sharp ? .balanced : .smooth
                }
                reducedForMotion = false
                pressure = 0
            }
            return
        }
        if reducedForMotion {
            motionSamples = bitrateKbps.map { (0..<1500).contains($0) } == true ? motionSamples + 1 : 0
            if motionSamples >= 2 || (sample.codec != nil && sample.codec != "VP8") {
                reducedForMotion = false
                motionSamples = 0
            }
            return
        }
        if current == .balanced, sample.codec == "VP8", sample.bandwidthLimited,
           (sample.captureFPS ?? 0) >= 18, (1..<12).contains(sample.fps ?? 0),
           (sample.frameLongEdge ?? 0) > 1280, (sample.outgoingBPS ?? 0) >= 4_000_000,
           (sample.roundTripMS ?? .max) <= 125 {
            recovery = 0
            motionSamples += 1
            if motionSamples >= 2, (bitrateKbps ?? 0) >= 1500 {
                reducedForMotion = true
                motionSamples = 0
            }
            return
        }
        motionSamples = 0
        recovery = fast ? recovery + 1 : 0
        if recovery >= 4 {
            compactAV1 = nil
            current = current == .smooth ? .balanced : .sharp
            recovery = 0
        }
    }
}
