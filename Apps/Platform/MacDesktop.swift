#if os(macOS)
import AppKit
import ReachCore
import ReachRTC
@preconcurrency import ScreenCaptureKit

/// Feeds frames on the stream's serial output queue. The stop callback always hops to MainActor.
private final class DisplayOutput: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    private let source: FrameSource
    private let stopped: @MainActor @Sendable () -> Void

    init(_ source: FrameSource, stopped: @escaping @MainActor @Sendable () -> Void) {
        self.source = source
        self.stopped = stopped
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in stopped() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer frame: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, frame.isValid, let pixels = frame.imageBuffer,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(frame, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue else { return }
        source.push(pixels, timestamp: Int64(DispatchTime.now().uptimeNanoseconds))
    }
}

@MainActor
final class MacDesktop: Desktop {
    // A locked display can sleep, reconnect or change resolution. Resolve its
    // geometry only once the OS has returned to the user's console.
    private lazy var display = CGMainDisplayID()
    private lazy var geometry = DisplayGeometry(bounds: CGDisplayBounds(display))
    private var displays: [CGDirectDisplayID] = []
    private var quality = DesktopQuality.balanced
    private var audioOutput: SystemAudioOutput?
    private var audioToken: UUID?
    private var stream: SCStream?
    private var output: DisplayOutput?
    private var activity: NSObjectProtocol?
    private var stopped: (@MainActor @Sendable () -> Void)?
    private var canControl = false
    private var heldKeys = Set<UInt16>()
    private var leftHeld = false
    private var rightHeld = false
    private var lastClick = ContinuousClock.now - .seconds(2)
    private var lastPoint = CGPoint.zero
    private var clicks = 0
    var size: CGSize { captureSize(display, profile: quality) }
    var displayCount: Int { displays.count }

    private func captureSize(_ display: CGDirectDisplayID, profile: DesktopQuality) -> CGSize {
        let bounds = CGDisplayBounds(display)
        var native = bounds.size
        if let mode = CGDisplayCopyDisplayMode(display), mode.width > 0 {
            let density = max(1, CGFloat(mode.pixelWidth) / CGFloat(mode.width))
            native = CGSize(width: native.width * density, height: native.height * density)
        }
        return DisplayGeometry(bounds: CGRect(origin: .zero, size: native)).videoSize(for: profile)
    }

    private func filter(_ display: SCDisplay, content: SCShareableContent) -> SCContentFilter {
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        return SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
    }

    private func configuration(_ id: CGDirectDisplayID, quality: DesktopQuality, audio: Bool) throws -> SCStreamConfiguration {
        let size = captureSize(id, profile: quality)
        guard size.width >= 2, size.height >= 2 else { throw ReachError.media }
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.queueDepth = 3
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(quality.framesPerSecond))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = true
        config.capturesAudio = audio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 1
        return config
    }

    func start(_ source: FrameSource, control: Bool, stopped: @escaping @MainActor @Sendable () -> Void) async throws {
        guard MacRuntime.consoleActive, CGPreflightScreenCaptureAccess(), !control || AXIsProcessTrusted()
        else { throw ReachError.permission }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard MacRuntime.consoleActive,
              let display = content.displays.first(where: { $0.displayID == self.display }),
              CGDisplayBounds(self.display) == geometry.bounds else { throw ReachError.media }
        let other = content.displays.map(\.displayID).filter {
            $0 != self.display && CGDisplayIsActive($0) != 0 && CGDisplayIsInMirrorSet($0) == 0
        }.sorted()
        displays = [self.display] + other.prefix(63)
        let filter = filter(display, content: content)
        let config = try configuration(self.display, quality: quality, audio: false)
        let output = DisplayOutput(source, stopped: stopped)
        let stream = SCStream(filter: filter, configuration: config, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "app.foldreach.frames"))
        self.output = output
        self.stream = stream
        self.stopped = stopped
        do {
            try await stream.startCapture()
            if Task.isCancelled || self.stream !== stream || !MacRuntime.consoleActive ||
                !CGPreflightScreenCaptureAccess() || (control && !AXIsProcessTrusted()) {
                try? await stream.stopCapture()
                throw CancellationError()
            }
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "正在共享远程桌面")
            canControl = control
        } catch {
            stop()
            throw ReachError.media
        }
    }

    func configure(index: Int, quality: DesktopQuality, audio: Bool,
                   sendAudio: @escaping @MainActor @Sendable (Data) -> Void) async throws {
        guard let stream, displays.indices.contains(index), MacRuntime.consoleActive,
              CGPreflightScreenCaptureAccess(), !canControl || AXIsProcessTrusted() else {
            throw ReachError.permission
        }
        let target = displays[index]
        let switching = target != display
        guard !switching && !audio || canControl else { throw ReachError.unauthorized }
        if switching {
            releaseInput()
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            try Task.checkCancellation()
            guard self.stream === stream, MacRuntime.consoleActive, AXIsProcessTrusted(),
                  let screen = content.displays.first(where: { $0.displayID == target }),
                  CGDisplayIsActive(target) != 0 else { throw ReachError.media }
            try await stream.updateContentFilter(filter(screen, content: content))
            try Task.checkCancellation()
        }
        guard self.stream === stream, MacRuntime.consoleActive else { throw ReachError.closed }
        if audio && audioOutput == nil {
            let token = UUID()
            let output = SystemAudioOutput { [weak self] packet in
                guard let self, self.audioToken == token, self.canControl, MacRuntime.consoleActive else { return }
                sendAudio(packet)
            }
            try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: output.queue)
            audioOutput = output
            audioToken = token
        } else if !audio, let audioOutput {
            audioToken = nil
            try stream.removeStreamOutput(audioOutput, type: .audio)
            self.audioOutput = nil
        }
        try await stream.updateConfiguration(configuration(target, quality: quality, audio: audio))
        try Task.checkCancellation()
        guard self.stream === stream, MacRuntime.consoleActive, CGPreflightScreenCaptureAccess(),
              CGDisplayIsActive(target) != 0, !canControl || AXIsProcessTrusted() else { throw ReachError.media }
        display = target
        geometry = DisplayGeometry(bounds: CGDisplayBounds(target))
        self.quality = quality
    }

    func stop() {
        canControl = false
        audioToken = nil
        audioOutput = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        stopped = nil
        releaseInput()
        if let stream { Task { try? await stream.stopCapture() } }
        stream = nil
        output = nil
    }

    private func releaseInput() {
        for key in heldKeys { postKey(key, down: false, flags: 0) }
        heldKeys.removeAll()
        if leftHeld { mouse(.leftUp, at: lastPoint) }
        if rightHeld { mouse(.rightUp, at: lastPoint) }
        clicks = 0
    }

    func apply(_ input: Input) {
        guard canControl, input.valid else { return }
        guard MacRuntime.consoleActive, CGDisplayBounds(display) == geometry.bounds,
              CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else { stopped?(); return }
        // Foldreach windows are excluded from capture. Remote actions must not
        // activate their local consent controls or target an invisible file dialog.
        if case let .pointer(kind, x, y) = input {
            guard let point = geometry.point(x: x, y: y) else { return }
            let appKitPoint = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).maxY - point.y)
            let front = NSWindow.windowNumber(at: appKitPoint, belowWindowWithWindowNumber: 0)
            if NSApp.windows.contains(where: {
                $0.isVisible && !$0.isMiniaturized && $0.isOnActiveSpace && !$0.ignoresMouseEvents &&
                (front <= 0 || $0.windowNumber == front) &&
                $0.frame.contains(appKitPoint)
            }) {
                releaseInput()
                return
            }
            mouse(kind, at: point)
            return
        }
        guard !NSApp.isActive || NSApp.keyWindow == nil else { releaseInput(); return }
        switch input {
        case .pointer: return
        case .scroll(let delta):
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta,
                    wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
        case let .key(code, down, flags):
            if down { heldKeys.insert(code) }
            else if heldKeys.remove(code) == nil { return }
            postKey(code, down: down, flags: flags)
        case .text(let text):
            for character in text {
                let units = Array(String(character).utf16)
                for down in [true, false] {
                    let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                    event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    event?.post(tap: .cghidEventTap)
                }
            }
        }
    }

    private func postKey(_ key: UInt16, down: Bool, flags: UInt64) {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
        event?.flags = CGEventFlags(rawValue: flags)
        event?.post(tap: .cghidEventTap)
    }

    private func mouse(_ action: Pointer, at point: CGPoint) {
        let type: CGEventType
        switch action {
        case .move: type = .mouseMoved
        case .drag:
            guard leftHeld else { return }
            type = .leftMouseDragged
        case .leftDown:
            let nearby = hypot(point.x - lastPoint.x, point.y - lastPoint.y) <= 4
            clicks = nearby && lastClick.duration(to: .now) < .milliseconds(450) ? min(clicks + 1, 3) : 1
            lastClick = .now
            leftHeld = true
            type = .leftMouseDown
        case .leftUp:
            guard leftHeld else { return }
            leftHeld = false
            type = .leftMouseUp
        case .rightDown: rightHeld = true; type = .rightMouseDown
        case .rightUp:
            guard rightHeld else { return }
            rightHeld = false
            type = .rightMouseUp
        }
        lastPoint = point
        let button: CGMouseButton = action == .rightDown || action == .rightUp ? .right : .left
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        if action == .leftDown || action == .leftUp {
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        }
        event?.post(tap: .cghidEventTap)
    }
}
#endif
