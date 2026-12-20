import Foundation
import ReachCore
import Testing
@testable import ReachRTC

@Test func soundFormatRequiresBothPeersAndA20msMonoPacket() throws {
    for message in [DesktopExtra.audio(true), .audio(false), .audio(true, opus: true)] {
        let encoded = try JSONEncoder().encode(message)
        let decoded = try JSONDecoder().decode(DesktopExtra.self, from: encoded)
        #expect(message == decoded)
    }
    for text in [#"{"kind":"audio","enabled":false,"codec":"opus"}"#, #"{"kind":"audio","enabled":true,"codec":"aac"}"#] {
        #expect(throws: ReachError.invalid) { try JSONDecoder().decode(DesktopExtra.self, from: Data(text.utf8)) }
    }
    for first: UInt8 in [8, 72, 104, 120, 152, 248] {
        #expect(DesktopSound.validOpus(Data([first, 1, 2])))
    }
    for first: UInt8 in [0, 76, 73, 80, 144, 251] {
        #expect(!DesktopSound.validOpus(Data([first, 1, 2])))
    }
    #expect(!DesktopSound.validOpus(Data()))
    #expect(!DesktopSound.validOpus(Data(repeating: 72, count: 1277)))
}

@MainActor
@Test func audioSuppressesOnlyDigitalSilenceAndOpusRoundTripsSyntheticSound() throws {
    var silence = SilenceGate()
    let zeros = Data(count: 640)
    let frames = (0..<100).filter { _ in silence.admit(zeros) }
    #expect(frames.count == 5)
    var quiet = zeros
    quiet[321] = 1
    let preserved = silence.admit(quiet)
    let resumed = silence.admit(zeros)
    #expect(preserved && resumed)
    let encoder = try #require(DesktopSound(encoding: true))
    let decoder = try #require(DesktopSound(encoding: false))
    var total = 0
    var samples = [Double]()
    for block in 0..<50 {
        var data = Data()
        for i in 0..<320 {
            let t = Double(block * 320 + i) / 16_000
            withUnsafeBytes(of: Int16(12_000 * sin(2 * .pi * t * 440)).littleEndian) { data.append(contentsOf: $0) }
        }
        let compressed = try #require(encoder.encode(data))
        #expect(DesktopSound.validOpus(compressed))
        total += compressed.count
        let decoded = try #require(decoder.decode(compressed))
        #expect(decoded.count == 640)
        decoded.withUnsafeBytes { bytes in
            for i in 0..<320 {
                samples.append(Double(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: 2 * i, as: Int16.self))))
            }
        }
    }
    #expect(total > 500 && total < 10_000)
    let tone = samples.enumerated().reduce(into: (0.0, 0.0)) { sum, item in
        let angle = 2 * Double.pi * Double(item.offset) * 440 / 16_000
        sum.0 += item.element * cos(angle)
        sum.1 += item.element * sin(angle)
    }
    #expect(hypot(tone.0, tone.1) / Double(samples.count) > 3_500)
    #expect(encoder.encode(Data(count: 641)) == nil)
    #expect(decoder.decode(Data([0, 7])) == nil)
}

@Test func systemAudioPreservesSplitBlocksAndWakesOnTheQuietestPCM() {
    var mixer = SystemAudioMixer()
    var blocks: [Data] = []
    func feed(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { buffer in
            mixer.append(buffer) { blocks.append($0) }
        }
    }
    feed([1, 1])
    feed([1, -1, -1, -1, .nan, .infinity, -.infinity])
    feed([Float](repeating: 0, count: 950))
    #expect(blocks.isEmpty)
    feed([0])
    #expect(blocks.count == 1)
    #expect(blocks.first?.count == 640)
    #expect(blocks.first?.prefix(6) == Data([255, 127, 1, 128, 0, 0]))
    let silence = [Float](repeating: 0, count: 960)
    for _ in 0..<100 { feed(silence) }
    #expect(blocks.count == 6)
    var quiet = silence
    for i in 957..<960 { quiet[i] = 1.01 / 32767 }
    feed(quiet)
    #expect(blocks.count == 7)
    #expect(blocks.last?.suffix(2) == Data([1, 0]))
    for _ in 0..<6 { feed(silence) }
    #expect(blocks.count == 12)
    #expect(blocks.last == Data(count: 640))
}
