import AVFoundation
import Foundation

/// Playback is created by an explicit viewer action only. Pending scheduled
/// buffers are capped to 200 ms and are dropped when the desktop goes away.
@MainActor
final class SystemPlayer: SystemAudioPlayback {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private var pending = 0
    private var stopped = false

    init() throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) else {
            throw CocoaError(.coderInvalidValue)
        }
        self.format = format
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
        player.play()
    }

    func append(_ packet: Data) {
        guard !stopped, pending < 10, packet.count == 640,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320),
              let samples = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = 320
        packet.withUnsafeBytes { bytes in
            for index in 0..<320 {
                let value = bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                samples[index] = Float(Int16(littleEndian: value)) / 32768
            }
        }
        pending += 1
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.completed() }
        }
    }

    private func completed() { pending = max(0, pending - 1) }

    func stop() {
        guard !stopped else { return }
        stopped = true
        player.stop()
        engine.stop()
    }
}

#if os(macOS)
import ReachRTC
import ScreenCaptureKit

/// All mutable capture state belongs to the serial sample queue. Open only
/// after a granted remote request. Microphone output is never registered.
final class SystemAudioOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "app.foldreach.system-audio")
    private let slots = DispatchSemaphore(value: 3)
    private let send: @MainActor @Sendable (Data) -> Void
    private var mixer = SystemAudioMixer()
    private var values = [Float](repeating: 0, count: 4800)

    init(send: @escaping @MainActor @Sendable (Data) -> Void) { self.send = send }

    func stream(_ stream: SCStream, didOutputSampleBuffer frame: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, frame.isValid, let format = frame.formatDescription,
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              description.mFormatID == kAudioFormatLinearPCM, description.mChannelsPerFrame == 1,
              description.mFormatFlags & kAudioFormatFlagIsFloat != 0, description.mBitsPerChannel == 32,
              description.mSampleRate == 48_000, let block = frame.dataBuffer,
              (1...4800).contains(frame.numSamples), CMBlockBufferGetDataLength(block) == frame.numSamples * 4 else {
            return
        }
        let count = frame.numSamples
        let copied = values.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 4, destination: bytes.baseAddress!)
        }
        guard copied == noErr else { return }
        values.withUnsafeBufferPointer { samples in
            mixer.append(UnsafeBufferPointer(rebasing: samples.prefix(count))) { packet in
                guard slots.wait(timeout: .now()) == .success else { return }
                Task { @MainActor [slots, send] in
                    defer { slots.signal() }
                    send(packet)
                }
            }
        }
    }
}
#endif
