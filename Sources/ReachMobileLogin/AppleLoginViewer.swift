import CoreImage
import Foundation
import Observation
@preconcurrency import RoyalVNCKit

/// A single-use Apple Remote Desktop client for the session's loopback socket.
/// The caller owns its lifetime and must call stop on cancel or desktop handoff.
/// No account, password, framebuffer or clipboard data goes to persistent storage.
@MainActor
@Observable
public final class AppleLoginViewer {
    public enum Stage { case connecting, credentials, authenticating, display, failed, closed }
    public enum Key { case enter, delete, tab }

    public private(set) var stage = Stage.connecting
    public private(set) var frame: CGImage?
    @ObservationIgnored private var size = CGSize.zero
    @ObservationIgnored private var connection: VNCConnection?
    @ObservationIgnored private var delegate: LoginDelegate?
    @ObservationIgnored private var pending: CredentialRequest?
    @ObservationIgnored private var renderer: Task<Void, Never>?

    public init() {}

    /// Connect only to the local one-shot listener. Failure is reported via stage.
    public func connect(port: UInt16) {
        guard stage == .connecting, connection == nil else { return }
        guard port != 0 else { finish(.failed); return }
        let settings = VNCConnection.Settings(
            isDebugLoggingEnabled: false, hostname: "127.0.0.1", port: port,
            isShared: true, isScalingEnabled: false, useDisplayLink: false,
            inputMode: .forwardKeyboardShortcutsIfNotInUseLocally,
            isClipboardRedirectionEnabled: false, colorDepth: .depth24Bit, frameEncodings: .default
        )
        let client = VNCConnection(settings: settings, logger: SilentLogger())
        let frames = AsyncStream<LoginFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let delegate = LoginDelegate(frames: frames.continuation) { [weak self] event in
            guard let self, self.connection != nil else {
                if case .challenge(let request) = event { request.reply(nil) }
                return
            }
            switch event {
            case .challenge(let request):
                guard self.stage == .connecting, self.pending == nil else {
                    request.reply(nil)
                    self.finish(.failed)
                    return
                }
                self.pending = request
                self.stage = .credentials
            case .connected:
                guard self.stage == .authenticating else { self.finish(.failed); return }
                self.stage = .display
            case .failed:
                self.finish(.failed)
            }
        }
        self.delegate = delegate
        connection = client
        client.delegate = delegate
        renderer = Task { [weak self] in
            for await update in frames.stream {
                guard !Task.isCancelled, let self else { return }
                guard self.stage == .display || self.stage == .authenticating else { continue }
                self.size = update.size
                self.frame = update.image
            }
        }
        client.connect()
    }

    /// ARD fields are NUL-terminated and limited to 63 UTF-8 bytes each.
    /// Reject instead of letting a library shorten either value.
    public static func validField(_ value: String) -> Bool {
        (1...63).contains(value.utf8.count) && !value.utf8.contains(0)
    }

    /// Answer one Apple account challenge. Invalid fields leave the prompt open.
    public func respond(user: String, password: String) {
        guard stage == .credentials, let pending,
              Self.validField(user), Self.validField(password) else { return }
        self.pending = nil
        stage = .authenticating
        pending.reply(VNCUsernamePasswordCredential(username: user, password: password))
    }

    /// Tap a point in the authenticated display, normalized to its visible bounds.
    public func tap(x: Double, y: Double) {
        guard stage == .display, frame != nil, let connection,
              (0...1).contains(x), (0...1).contains(y) else { return }
        let column = UInt16(x * (size.width - 1)), row = UInt16(y * (size.height - 1))
        connection.mouseButtonDown(.left, x: column, y: row)
        connection.mouseButtonUp(.left, x: column, y: row)
    }

    /// Forward a user keystroke only to an authenticated, visible Apple display.
    public func type(_ characters: String) {
        guard stage == .display, frame != nil, (1...64).contains(characters.utf8.count) else { return }
        for key in VNCKeyCode.keyCodesFrom(characters: characters) { press(key) }
    }

    /// Send one of the login keyboard's navigation keys.
    public func send(_ key: Key) {
        guard stage == .display, frame != nil else { return }
        switch key {
        case .enter: press(.return)
        case .tab: press(.tab)
        case .delete: press(.delete)
        }
    }

    private func press(_ key: VNCKeyCode) {
        connection?.keyDown(key)
        connection?.keyUp(key)
    }

    /// Cancel a pending challenge exactly once, close the socket and discard images.
    public func stop() { finish(.closed) }

    private func finish(_ result: Stage) {
        stage = result
        let client = connection
        connection = nil
        client?.delegate = nil
        let request = pending
        pending = nil
        request?.reply(nil)
        client?.disconnect()
        delegate?.frames.finish()
        delegate = nil
        renderer?.cancel()
        renderer = nil
        frame = nil
        size = .zero
    }
}

/// RoyalVNCKit supplies a non-Sendable continuation on a worker queue. Ownership
/// transfers once to the main actor where cancellation and submission serialize.
private final class CredentialRequest: @unchecked Sendable {
    let reply: (VNCCredential?) -> Void
    init(_ reply: @escaping (VNCCredential?) -> Void) { self.reply = reply }
}

private enum LoginEvent: Sendable {
    case connected, failed, challenge(CredentialRequest)
}

private struct LoginFrame: Sendable {
    let image: CGImage
    let size: CGSize
}

private final class LoginDelegate: NSObject, VNCConnectionDelegate {
    let frames: AsyncStream<LoginFrame>.Continuation
    private let event: @MainActor @Sendable (LoginEvent) -> Void
    private let context = CIContext(options: [.cacheIntermediates: false])

    init(frames: AsyncStream<LoginFrame>.Continuation, event: @escaping @MainActor @Sendable (LoginEvent) -> Void) {
        self.frames = frames
        self.event = event
    }

    func connection(_ connection: VNCConnection, stateDidChange state: VNCConnection.ConnectionState) {
        switch state.status {
        case .connected: Task { @MainActor [event] in event(.connected) }
        case .disconnected: Task { @MainActor [event] in event(.failed) }
        default: break
        }
    }

    func connection(_ connection: VNCConnection, credentialFor type: VNCAuthenticationType,
                    completion: @escaping (VNCCredential?) -> Void) {
        guard type == .appleRemoteDesktop else {
            completion(nil)
            Task { @MainActor [event] in event(.failed) }
            return
        }
        let request = CredentialRequest(completion)
        Task { @MainActor [event] in event(.challenge(request)) }
    }

    func connection(_ connection: VNCConnection, didUpdateFramebuffer framebuffer: VNCFramebuffer,
                    x: UInt16, y: UInt16, width: UInt16, height: UInt16) {
        guard let source = framebuffer.ciImage else { return }
        let size = source.extent.size
        guard (1...65535).contains(size.width), (1...65535).contains(size.height) else { return }
        let scale = min(1, 1920 / max(size.width, size.height))
        let image = source.transformed(by: .init(scaleX: scale, y: scale))
        // Freeze the current pixels before the SDK reuses its IOSurface.
        if let snapshot = context.createCGImage(image, from: image.extent, format: .BGRA8,
                                                colorSpace: CGColorSpaceCreateDeviceRGB(), deferred: false) {
            frames.yield(LoginFrame(image: snapshot, size: size))
        }
    }

    func connection(_ connection: VNCConnection, didCreateFramebuffer framebuffer: VNCFramebuffer) {}
    func connection(_ connection: VNCConnection, didResizeFramebuffer framebuffer: VNCFramebuffer) {}
    func connection(_ connection: VNCConnection, didUpdateCursor cursor: VNCCursor) {}
}

private final class SilentLogger: NSObject, VNCLogger {
    var isDebugLoggingEnabled = false
    func logDebug(_ message: @autoclosure () -> String) {}
    func logInfo(_ message: String) {}
    func logWarning(_ message: String) {}
    func logError(_ message: String) {}
}
