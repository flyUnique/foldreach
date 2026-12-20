import AVFoundation
import Foundation

/// A short tail lets queued audio drain. Never classify quiet samples as silence.
public struct SilenceGate {
    private var remaining = 5
    public init() {}

    /// Accepts 20 ms of 16 kHz mono PCM16. Reset by replacing the gate on a new request.
    public mutating func admit(_ pcm: Data) -> Bool {
        guard pcm.count == 640 else { return false }
        return admit(audible: pcm.contains(where: { $0 != 0 }))
    }

    fileprivate mutating func admit(audible: Bool) -> Bool {
        if audible {
            remaining = 5
            return true
        }
        guard remaining > 0 else { return false }
        remaining -= 1
        return true
    }
}

/// Owns one stream's partial mono samples. Use on the serial output queue only.
/// Downsample 48 kHz float input to 20 ms blocks of 16 kHz little-endian PCM16.
public struct SystemAudioMixer {
    private var samples = [Int16](repeating: 0, count: 320)
    private var used = 0
    private var sum: Float = 0
    private var accumulated = 0
    private var audible = false
    private var gate = SilenceGate()

    public init() {}

    /// The input is borrowed for this call. Nonfinite values become zero.
    /// Only allocate an owned packet when the caller needs to deliver it.
    public mutating func append(_ input: UnsafeBufferPointer<Float>, deliver: (Data) -> Void) {
        for value in input {
            sum += value.isFinite ? max(-1, min(1, value)) : 0
            accumulated += 1
            guard accumulated == 3 else { continue }
            let sample = Int16(sum * (32767 / 3))
            samples[used] = sample.littleEndian
            audible = audible || sample != 0
            used += 1
            sum = 0
            accumulated = 0
            guard used == samples.count else { continue }
            if gate.admit(audible: audible) {
                deliver(samples.withUnsafeBytes { Data($0) })
            }
            used = 0
            audible = false
        }
    }
}

/// A single direction of a live audio stream. No audio device is opened here.
/// Each instance owns and reuses its converter buffers until the session releases it.
@MainActor
public final class DesktopSound {
    private let converter: AVAudioConverter
    private let pcm: AVAudioPCMBuffer
    private let opus: AVAudioCompressedBuffer
    private let encoding: Bool

    /// Return nil when the local codec is unavailable. The caller then negotiates PCM.
    public init?(encoding: Bool) {
        guard let raw = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                      channels: 1, interleaved: true),
              let format = AVAudioFormat(settings: [
                  AVFormatIDKey: kAudioFormatOpus, AVSampleRateKey: 16_000.0, AVNumberOfChannelsKey: 1
              ]),
              let buffer = AVAudioPCMBuffer(pcmFormat: raw, frameCapacity: 320),
              let converter = AVAudioConverter(from: encoding ? raw : format, to: encoding ? format : raw)
        else { return nil }
        self.converter = converter
        self.encoding = encoding
        pcm = buffer
        opus = AVAudioCompressedBuffer(format: format, packetCapacity: 1, maximumPacketSize: 1276)
        converter.primeMethod = .none
        if encoding { converter.bitRate = 40_000 }
    }

    /// Accept only one mono 20 ms frame. The TOC encodes duration differently for
    /// SILK, hybrid and CELT configurations (RFC 6716 sections 3.1 and 3.2.1).
    public nonisolated static func validOpus(_ bytes: Data) -> Bool {
        guard (1...1276).contains(bytes.count), let toc = bytes.first, toc & 7 == 0 else { return false }
        let mode = toc >> 3
        switch mode {
        case 0..<12: return mode % 4 == 1
        case 12..<16: return mode % 2 == 1
        default: return mode % 4 == 3
        }
    }

    private func convert(_ input: AVAudioBuffer, into output: AVAudioBuffer) -> Bool {
        var supplied = false
        let status = converter.convert(to: output, error: nil) { _, state in
            guard !supplied else { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        return supplied && (status == .haveData || status == .inputRanDry)
    }

    /// Encode a single 640-byte PCM block. Failure permits a PCM fallback.
    public func encode(_ data: Data) -> Data? {
        guard encoding, data.count == 640, let samples = pcm.int16ChannelData?[0] else { return nil }
        pcm.frameLength = 320
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: 640))
        opus.packetCount = 0
        opus.byteLength = 0
        guard convert(pcm, into: opus), opus.packetCount == 1 else { return nil }
        let bytes = Data(bytes: opus.data, count: Int(opus.byteLength))
        return Self.validOpus(bytes) ? bytes : nil
    }

    /// Return one PCM block. The system may trim priming samples from the first packet.
    /// Invalid input is never submitted to playback.
    public func decode(_ bytes: Data) -> Data? {
        guard !encoding, Self.validOpus(bytes), let samples = pcm.int16ChannelData?[0] else { return nil }
        let count = UInt32(bytes.count)
        opus.byteLength = count
        opus.packetCount = 1
        opus.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 320,
                                                                  mDataByteSize: count)
        bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: opus.data, count: bytes.count))
        pcm.frameLength = 0
        guard convert(opus, into: pcm), (1...320).contains(pcm.frameLength) else { return nil }
        let length = Int(pcm.frameLength) * 2
        var block = Data(count: 640 - length)
        block.append(UnsafeRawPointer(samples).assumingMemoryBound(to: UInt8.self), count: length)
        return block
    }
}
