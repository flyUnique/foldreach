// Built only by test-mac-resources.py alongside the shipping ReachRTC source.
import CoreVideo
import Foundation
import ReachCore
import os
@preconcurrency import WebRTC

private func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

private struct Table {
    let pool: CVPixelBufferPool
    let width: Int
    let height: Int

    init(_ quality: DesktopQuality) throws {
        width = quality.longEdge
        height = width * 9 / 16
        let settings: [String: Any] = [
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        var value: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, settings as CFDictionary, &value) == kCVReturnSuccess,
              let value else { throw ReachError.media }
        pool = value
    }

    func frame(_ number: Int, shift: Int, graph: Bool) throws -> CVPixelBuffer {
        var pixels: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixels) == kCVReturnSuccess, let pixels,
              CVPixelBufferLockBaseAddress(pixels, []) == kCVReturnSuccess else { throw ReachError.media }
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(pixels, 0),
              let uv = CVPixelBufferGetBaseAddressOfPlane(pixels, 1) else { throw ReachError.media }
        draw_table(Int32(width), Int32(height), y.assumingMemoryBound(to: UInt8.self),
                   Int32(CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)), uv.assumingMemoryBound(to: UInt8.self),
                   Int32(CVPixelBufferGetBytesPerRowOfPlane(pixels, 1)), Int32(number), Int32(shift), graph ? 1 : 0)
        return pixels
    }
}

private final class Probe: NSObject, RTCVideoRenderer, Sendable {
    let records = OSAllocatedUnfairLock(initialState: [[UInt64]]())

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        let stamp = now()
        func mark(_ y: UnsafePointer<UInt8>, pitch: Int, width: Int, height: Int) {
            var number: UInt64 = 0
            for i in 0..<16 where y[height / 36 * pitch + i * (width / 20) + width / 40] > 120 {
                number |= 1 << i
            }
            let record = [number, stamp]
            records.withLock { $0.append(record) }
        }
        if let video = frame.buffer as? RTCCVPixelBuffer, CVPixelBufferIsPlanar(video.pixelBuffer) {
            let pixels = video.pixelBuffer
            guard CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return }
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            guard let y = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return }
            mark(y.assumingMemoryBound(to: UInt8.self), pitch: CVPixelBufferGetBytesPerRowOfPlane(pixels, 0),
                 width: CVPixelBufferGetWidthOfPlane(pixels, 0), height: CVPixelBufferGetHeightOfPlane(pixels, 0))
        } else {
            let pixels = frame.buffer.toI420()
            mark(pixels.dataY, pitch: Int(pixels.strideY), width: Int(pixels.width), height: Int(pixels.height))
        }
    }
}

// The launcher passes the two ends of one local socket pair. No signaling
// listener or disk copy of the offer, answer or ICE candidate list is needed.
private struct Link {
    let socket: FileHandle

    func send(_ value: String) throws {
        let data = Data(value.utf8)
        guard data.count < 1_000_000 else { throw ReachError.invalid }
        var length = UInt32(data.count).bigEndian
        try socket.write(contentsOf: withUnsafeBytes(of: &length) { Data($0) } + data)
    }

    func receive() throws -> String {
        func take(_ n: Int) throws -> Data {
            var data = Data()
            while data.count < n {
                guard let part = try socket.read(upToCount: n - data.count), !part.isEmpty else { throw ReachError.closed }
                data.append(part)
            }
            return data
        }
        let size = try take(4).reduce(0) { $0 * 256 + Int($1) }
        guard size > 0, size < 1_000_000, let result = String(data: try take(size), encoding: .utf8) else {
            throw ReachError.invalid
        }
        return result
    }
}

@main
private struct Benchmark {
    @MainActor static func main() async {
        do { try await measure() } catch { exit(1) }
    }

    @MainActor static func measure() async throws {
        let args = CommandLine.arguments
        guard args.count == 6, let quality = DesktopQuality(rawValue: args[2]),
              let fd = Int32(args[4]), fd > 2 else { throw ReachError.invalid }
        let host = args[1] == "host"
        let fast = args[3] == "fast"
        let pages = args[3] == "pages"
        let fixedLayout = pages || args[3] == "still"
        var changes = [Int]()
        var lastPage: UInt64 = 0
        let link = Link(socket: FileHandle(fileDescriptor: fd, closeOnDealloc: true))
        let relay = ProcessInfo.processInfo.environment["FOLDREACH_TEST_TURN"].map {
            ICE(server: "127.0.0.1", user: "bench", password: $0, relayOnly: true)
        }
        let media = try Media(host: host, ice: relay)
        defer { media.close(gracefully: false) }
        if host {
            try link.send(try await media.offer())
            try await media.finish(link.receive())
        } else {
            try link.send(try await media.answer(link.receive()))
        }
        for _ in 0..<200 where !media.isOpen { try await Task.sleep(for: .milliseconds(50)) }
        guard media.isOpen else { throw ReachError.media }
        let probe = Probe()
        let track = host ? nil : media.track
        track?.add(probe)
        defer { track?.remove(probe) }
        var adaptive = AdaptiveQuality()
        if host {
            if quality == .auto { adaptive = media.startAutomaticQuality(initialLongEdge: quality.longEdge) }
            else { media.setQuality(quality) }
        }
        let table = host ? try Table(quality) : nil
        let start: UInt64
        if host {
            start = now() + 600_000_000
            try link.send(String(start))
        } else {
            guard let value = UInt64(try link.receive()) else { throw ReachError.invalid }
            start = value
        }

        let end = start + 24_000_000_000
        let step = 1_000_000_000 / UInt64(quality.framesPerSecond)
        var record = start, next = start, lastSample = 0
        var points = [[String: Any]](), frames = [[UInt64]]()
        var lastObservation: (sample: LinkSample, time: UInt64)?
        while record <= end {
            let target = min(record, next), clock = now()
            if target > clock { try await Task.sleep(nanoseconds: target - clock) }
            let current = now()
            if current >= record {
                let stats = await media.sample()
                var cpu = 0.0, memory = 0.0
                guard sample_usage(&cpu, &memory) > 0 else { throw ReachError.invalid }
                let tick = now()
                points.append(["t": tick, "cpu": cpu, "memory": memory, "bytes": stats.bytes ?? 0,
                               "codec": stats.codec ?? "", "efficient": stats.powerEfficient == true,
                               "edge": stats.frameLongEdge ?? 0])
                let span = points.count - 1 - lastSample
                if host, quality == .auto, span >= adaptive.sampleIntervalSeconds {
                    let kbps = lastObservation.flatMap { before in
                        tick > before.time
                            ? stats.bitrateKbps(since: before.sample, seconds: Double(tick - before.time) / 1e9)
                            : nil
                    }
                    lastObservation = (stats, tick)
                    lastSample = points.count - 1
                    let prior = adaptive.encoding
                    adaptive.observe(stats, bitrateKbps: kbps)
                    if adaptive.encoding != prior { media.setEncoding(adaptive.encoding) }
                }
                if points.count % 3 == 1 { try media.send(.heartbeat) }
                record += 1_000_000_000
            }
            if let table, let source = media.source, current >= next, current < end {
                next += ((current - next) / step + 1) * step
                let index = frames.count + 1
                let elapsed = current - start
                let page = pages ? elapsed / 2_000_000_000 : 0
                if page != lastPage {
                    changes.append(index)
                    lastPage = page
                }
                let shift = fast ? Int(elapsed * UInt64(table.height) / 1_500_000_000) : index * 4
                try autoreleasepool {
                    let pixels = try table.frame(index, shift: fixedLayout ? 0 : shift, graph: page % 2 == 1)
                    let stamp = now()
                    source.push(pixels, timestamp: Int64(stamp))
                    frames.append([UInt64(index), stamp])
                }
            } else if !host {
                next = record
            }
        }
        try await Task.sleep(for: .milliseconds(host ? 500 : 320))
        if !host { frames = probe.records.withLock { $0 } }
        let result: [String: Any] = ["points": points, "frames": frames, "start": start, "changes": changes]
        try JSONSerialization.data(withJSONObject: result).write(to: URL(fileURLWithPath: args[5]), options: .atomic)
    }
}
