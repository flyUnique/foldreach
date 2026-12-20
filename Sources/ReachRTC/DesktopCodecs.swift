import Foundation
import ReachCore
import VideoToolbox
@preconcurrency import WebRTC

/// M159 lists the two H.264 profiles at level 3.1. Advertise level 5.1 only on
/// systems reporting both a suitable encoder and a hardware H.264 decoder.
/// WebRTC still negotiates with the peer and owns all codec fallback decisions.
enum DesktopCodecs {
    static let supportsLevel51: Bool = {
        guard #available(iOS 17.4, *), VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) else { return false }
        let limit = Int32(DesktopQuality.sharp.longEdge)
        let options = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        var properties: CFDictionary?
        guard VTCopySupportedPropertyDictionaryForEncoder(
            width: limit, height: limit, codecType: kCMVideoCodecType_H264, encoderSpecification: options,
            encoderIDOut: nil, supportedPropertiesOut: &properties
        ) == noErr,
        let values = properties as? [String: Any],
        let profiles = values[kVTCompressionPropertyKey_ProfileLevel as String] as? [String: Any],
        let levels = profiles[kVTPropertySupportedValueListKey as String] as? [String] else { return false }
        return levels.contains(kVTProfileLevel_H264_High_5_1 as String) &&
            levels.contains(kVTProfileLevel_H264_Baseline_5_1 as String)
    }()

    // A larger first keyframe preserves desktop text on LAN and avoids VP8's
    // slow start on older peers. Never force a minimum or reset congestion control.
    static func initialBPS(_ quality: DesktopQuality, local: Bool) -> Int? {
        guard local, quality != .smooth else { return nil }
        return min(quality.maxBitrate, 3_200_000)
    }

    // Large screen changes can form a single oversized H.264 frame on a
    // constrained route. Keep the hardware-first order for a local session.
    static func crossNetworkPreference(_ defaults: [RTCRtpCodecCapability]) -> [RTCRtpCodecCapability]? {
        let av1 = defaults.filter { $0.name == "AV1" }
        guard !av1.isEmpty else { return nil }
        return av1 + defaults.filter { $0.name != "AV1" }
    }

    static func formats(_ defaults: [RTCVideoCodecInfo], highResolution: Bool = supportsLevel51) -> [RTCVideoCodecInfo] {
        guard highResolution else { return defaults }
        return defaults.map { codec in
            guard codec.name == "H264", let profile = codec.parameters["profile-level-id"],
                  profile == "640c1f" || profile == "42e01f" else { return codec }
            var parameters = codec.parameters
            parameters["profile-level-id"] = String(profile.prefix(4)) + "33"
            return RTCVideoCodecInfo(name: codec.name, parameters: parameters, scalabilityModes: codec.scalabilityModes)
        }
    }
}

final class DesktopEncoderFactory: RTCDefaultVideoEncoderFactory {
    override func supportedCodecs() -> [RTCVideoCodecInfo] {
        DesktopCodecs.formats(super.supportedCodecs())
    }
}

final class DesktopDecoderFactory: RTCDefaultVideoDecoderFactory {
    override func supportedCodecs() -> [RTCVideoCodecInfo] {
        DesktopCodecs.formats(super.supportedCodecs())
    }
}
