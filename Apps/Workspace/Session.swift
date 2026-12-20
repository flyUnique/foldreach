import Foundation
import Observation
import ReachCore
import ReachMesh
import ReachRTC

@MainActor
protocol Desktop: AnyObject {
    var size: CGSize { get }
    func start(_ source: FrameSource, control: Bool, stopped: @escaping @MainActor @Sendable () -> Void) async throws
    var displayCount: Int { get }
    func configure(index: Int, quality: DesktopQuality, audio: Bool,
                   sendAudio: @escaping @MainActor @Sendable (Data) -> Void) async throws
    func apply(_ input: Input)
    func stop()
}

extension Desktop {
    var displayCount: Int { 1 }

    func configure(index: Int, quality: DesktopQuality, audio: Bool,
                   sendAudio: @escaping @MainActor @Sendable (Data) -> Void) async throws {
        guard index == 0, !audio else { throw ReachError.invalid }
    }
}

@MainActor
protocol SystemAudioPlayback: AnyObject {
    func append(_ packet: Data)
    func stop()
}

/// Each attempt owns its socket, consent, timers, video and pressed keys. Ended sessions are never reused.
@MainActor
@Observable
final class Session {
    enum Phase { case opening, waiting, verify, review, pending, negotiating, login, live, ended }
    private(set) var phase = Phase.opening
    private(set) var failure: ReachError?
    private(set) var code = ""
    private(set) var requested = Access.view
    private(set) var access = Access.view
    private(set) var automatic = false
    private(set) var persist = false
    private(set) var persistLogin = false
    private(set) var persistManaged = false
    private(set) var replacingManaged = false
    private(set) var extras = Set<DesktopFeature>()
    let transfers = TransferQueue()
    private(set) var displayIndex = 0
    private(set) var displayCount = 1
    private(set) var pendingDisplay: Int?
    private(set) var quality = DesktopQuality.auto
    private(set) var audioEnabled = false
    private(set) var pendingAudio: Bool?
    private(set) var audioUnavailable = false
    private(set) var sample: LinkSample?
    private(set) var bitrateKbps: Int?
    @ObservationIgnored var playback: SystemAudioPlayback?
    @ObservationIgnored private var adaptive = AdaptiveQuality()
    @ObservationIgnored private var metrics: Task<Void, Never>?
    @ObservationIgnored private var audioTimeout: Task<Void, Never>?
    @ObservationIgnored private var displayTimeout: Task<Void, Never>?
    @ObservationIgnored private var canSendAudio = false
    @ObservationIgnored private var encoder: DesktopSound?
    @ObservationIgnored private var decoder: DesktopSound?
    @ObservationIgnored private var silence = SilenceGate()
    private(set) var canRecover = false
    private(set) var retryAttempt = 0
    var permitsDisplay = false
    var permitsAudio = false
    var autoReconnect = true
    var recovering = false
    @ObservationIgnored var policyInterval: Duration = .seconds(8)
    private(set) var needsLogin = false
    private(set) var loginEndpoint: LoginEndpoint?
    private(set) var remoteKey = Data()
    @ObservationIgnored private var expectedAccess: Access?
    private(set) var size = CGSize.zero
    private(set) var relayed: Bool?
    private(set) var media: Media?
    private(set) var deadline = Date()
    private(set) var started = Date()
    let hosting: Bool

    /// The host must recheck a saved grant before releasing credentials and before capture.
    @ObservationIgnored var makeLogin: (() -> LoginEndpoint)?
    @ObservationIgnored private var bridge: LoginBridge?
    private enum Handoff { case idle, awaitingAttachment, awaitingDesktop, failed }
    @ObservationIgnored private var handoff = Handoff.idle
    @ObservationIgnored var authorizeResume: ((Session) async throws -> Void)?
    @ObservationIgnored var connected: ((Session) async -> Void)?
    @ObservationIgnored var ended: ((Session) -> Void)?

    @ObservationIgnored private let desktop: Desktop?
    @ObservationIgnored private let makeMedia: @MainActor (Bool, ICE?) throws -> Media
    @ObservationIgnored private var channel: Channel?
    @ObservationIgnored private var gate = InputGate()
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var heartbeat: Task<Void, Never>?
    @ObservationIgnored private var policyWatch: Task<Void, Never>?
    @ObservationIgnored private var lastBeat = ContinuousClock.now
    @ObservationIgnored private let decision = AsyncStream<Access>.makeStream(bufferingPolicy: .bufferingOldest(1))

    init(desktop: Desktop?, locked: Bool = false,
         makeMedia: @escaping @MainActor (Bool, ICE?) throws -> Media = { try Media(host: $0, ice: $1) }) {
        self.makeMedia = makeMedia
        needsLogin = locked
        self.desktop = desktop
        hosting = desktop != nil
    }

    /// Pin the outgoing target before any transport wait so a removal during
    /// connection or backoff immediately finds and cancels this exact attempt.
    func pinViewer(to key: Data, requesting mode: Access) {
        guard !hosting, phase == .opening, worker == nil, remoteKey.isEmpty else { return }
        remoteKey = key
        expectedAccess = mode
    }

    func begin(open: @escaping @MainActor () async throws -> Channel) {
        guard phase == .opening, worker == nil else { return }
        expire(in: recovering ? 45 : 25)
        worker = Task {
            do {
                let link = try await open()
                guard !Task.isCancelled else { link.close(); return }
                guard remoteKey.isEmpty || (remoteKey == link.key && expectedAccess == link.mode),
                      !recovering || (link.automatic != nil && !link.supportsLogin) else {
                    link.close()
                    throw ReachError.unauthorized
                }
                channel = link
                remoteKey = link.key
                code = link.code
                requested = link.mode
                automatic = link.automatic != nil
                phase = automatic ? .pending : .verify
                expire(in: automatic ? 12 : 90)
                try await negotiate(link)
                link.close()
                channel = nil
                try Task.checkCancellation()
                guard let media else { throw ReachError.media }
                try await run(media)
                stop()
            } catch {
                if phase != .ended { stop(error as? ReachError ?? .unavailable) }
            }
        }
    }

    func retrying(_ attempt: Int) {
        guard phase == .opening else { return }
        retryAttempt = attempt
    }

    func listening(until date: Date) {
        guard phase == .opening else { return }
        phase = .waiting
        expire(in: max(0, date.timeIntervalSinceNow), error: .expired)
    }

    func confirm(_ mode: Access, persist: Bool = false, allowsLogin: Bool = false,
                 managed: Bool = false, display: Bool = false, audio: Bool = false, replacingManaged: Bool = false) {
        guard (hosting && phase == .review) || (!hosting && phase == .verify) else { return }
        self.persist = hosting && persist
        persistManaged = self.persist && managed && channel?.mesh == true
        self.replacingManaged = self.persist && replacingManaged
        let control = hosting && mode == .control && requested == .control
        permitsDisplay = control && display
        permitsAudio = control && audio
        persistLogin = self.persist && mode == .control && requested == .control && allowsLogin
        phase = .pending
        decision.continuation.yield(requested == .view ? .view : mode)
        decision.continuation.finish()
    }

    func decline() {
        guard let channel, phase == .verify || phase == .review else { stop(); return }
        phase = .pending
        Task {
            try? await channel.send(.decline)
            stop()
        }
    }

    private func choice() async throws -> Access {
        for await result in decision.stream { return result }
        throw CancellationError()
    }

    // While local consent is pending the peer may cancel or leave. Keep exactly
    // one receive in flight and consume its result at the next protocol step.
    private func listen(_ link: Channel) async throws -> Signal {
        do {
            let response = try await link.receive()
            guard phase == .pending || phase == .negotiating else { throw ReachError.invalid }
            return response
        } catch {
            if !Task.isCancelled { stop(error as? ReachError ?? .closed) }
            throw error
        }
    }

    private func negotiate(_ link: Channel) async throws {
        if let desktop {
            guard try await link.receive() == .confirm else { throw ReachError.invalid }
            try Task.checkCancellation()
            if needsLogin && (!link.supportsLogin || makeLogin == nil) {
                try await link.send(.locked)
                throw ReachError.locked
            }
            if !automatic { phase = .review }
            async let response = listen(link)
            if let saved = link.automatic {
                guard let authorizeResume else { throw ReachError.unauthorized }
                access = saved
                try await authorizeResume(self)
            } else {
                access = try await choice()
            }
            try Task.checkCancellation()
            if needsLogin {
                guard automatic, access == .control else { throw ReachError.unauthorized }
                try await link.send(.systemLogin(link.accounts?.viewer))
            } else {
                let allowed = DesktopFeature.allowed(access: access, automatic: automatic,
                                                     display: permitsDisplay, audio: permitsAudio)
                extras = allowed.filter { link.extras.contains($0.rawValue) }
                try await link.send(.grant(access, link.accounts?.viewer,
                                           extras: extras.isEmpty ? nil : extras.map(\.rawValue).sorted()))
            }
            try Task.checkCancellation()
            beginNegotiation()
            let media = try makeMedia(true, link.accounts?.host)
            media.setInput(false)
            self.media = media
            // During login no desktop has been selected. Publish its actual size
            // only after this Mac reports an unlocked console.
            size = needsLogin ? CGSize(width: 1, height: 1) : desktop.size
            try await link.send(.offer(media.offer(), Int(size.width), Int(size.height)))
            guard case .answer(let answer) = try await response else { throw ReachError.invalid }
            try await media.finish(answer)
        } else {
            async let response = listen(link)
            if !automatic { _ = try await choice() }
            try Task.checkCancellation()
            try await link.send(.confirm)
            let grant: Access
            let ice: ICE?
            switch try await response {
            case .locked: throw ReachError.locked
            case .systemLogin(let credentials):
                guard link.supportsLogin, automatic, makeLogin != nil else { throw ReachError.locked }
                needsLogin = true
                grant = .control
                ice = credentials
            case .grant(let mode, let credentials, let names):
                let claimed = try DesktopFeature.decode(names)
                let allowed = DesktopFeature.allowed(access: mode, automatic: automatic, display: true, audio: true)
                guard claimed.isSubset(of: link.extras), claimed.isSubset(of: Set(allowed.map(\.rawValue))),
                      !recovering || claimed.contains("reconnect") else { throw ReachError.invalid }
                extras = Set(claimed.compactMap(DesktopFeature.init(rawValue:)))
                grant = mode
                ice = credentials
            default: throw ReachError.invalid
            }
            guard link.mesh == (ice != nil), ice?.valid != false,
                  link.automatic == nil || link.automatic == grant,
                  grant == .view || requested == .control else { throw ReachError.invalid }
            try Task.checkCancellation()
            access = grant
            beginNegotiation()
            guard case let .offer(sdp, width, height) = try await link.receive(),
                  (1...32768).contains(width), (1...32768).contains(height) else { throw ReachError.invalid }
            try Task.checkCancellation()
            let media = try makeMedia(false, ice)
            self.media = media
            size = CGSize(width: width, height: height)
            try await link.send(.answer(media.answer(sdp)))
        }
    }

    private func beginNegotiation() {
        phase = .negotiating
        expire(in: 40)
    }

    private func run(_ media: Media) async throws {
        for await event in media.events {
            try Task.checkCancellation()
            switch event {
            case .connected:
                guard media.isActive, phase == .negotiating, handoff == .idle else { continue }
                if needsLogin {
                    guard access == .control, automatic else { throw ReachError.unauthorized }
                    try await validateResume()
                    phase = .login
                    expire(in: 180)
                    if hosting { try beginLogin(media) }
                } else {
                    try await beginDesktop(media)
                }
                startHeartbeat(media)
                watchPolicy()
            case .screenSharing(let bytes):
                if !media.isActive || handoff != .idle { continue }
                guard phase == .login, let bridge else { throw ReachError.invalid }
                try bridge.receive(bytes)
            case .login(let event):
                try await handleLogin(event, media: media)
            case .path(let relayed): self.relayed = relayed
            case .input(let input):
                if phase == .live && media.acceptsInput && gate.accepts(input) { desktop?.apply(input) }
            case .extra(let message):
                guard media.isActive else { continue }
                guard phase == .live, !needsLogin else { throw ReachError.invalid }
                try await handleExtra(message, media: media)
            case .chunk(let chunk):
                guard media.isActive else { continue }
                guard canTransfer else { throw ReachError.invalid }
                try transfers.append(chunk, over: media)
            case .audio(let packet, let opus):
                guard media.isActive else { continue }
                guard phase == .live, !hosting, access == .control, extras.contains(.audioPCM), audioEnabled,
                      !opus || decoder != nil else { throw ReachError.invalid }
                if pendingAudio == false { continue }
                if opus {
                    guard let pcm = decoder?.decode(packet) else { throw ReachError.invalid }
                    playback?.append(pcm)
                } else { playback?.append(packet) }
            case .heartbeat: lastBeat = .now
            case .networkLost: networkLost(); return
            case .disconnected: return
            }
        }
    }

    private func validateResume() async throws {
        guard hosting && automatic else { return }
        guard let authorizeResume else { throw ReachError.unauthorized }
        try await authorizeResume(self)
        try Task.checkCancellation()
    }

    private func beginDesktop(_ media: Media) async throws {
        guard !needsLogin else { throw ReachError.locked }
        if let desktop {
            guard let source = media.source else { throw ReachError.media }
            try await validateResume()
            guard media.isActive else { throw ReachError.closed }
            // The platform can deliver the first keyframe before start returns.
            if extras.contains(.quality) {
                let pixels = desktop.size
                adaptive = media.startAutomaticQuality(initialLongEdge: Int(max(pixels.width, pixels.height)))
            }
            try await desktop.start(source, control: access == .control) { [weak self] in
                self?.stop(.media)
            }
            try Task.checkCancellation()
            guard media.isActive else { throw ReachError.closed }
        }
        await connected?(self)
        connected = nil
        try Task.checkCancellation()
        timeout?.cancel()
        started = Date()
        phase = .live
        if let desktop {
            gate.open(requested: requested, granted: access)
            media.setInput(access == .control && requested == .control)
            if extras.contains(.display) { displayCount = desktop.displayCount }
        } else if extras.contains(.display) {
            try media.send(.extra(.query))
        }
        watchMetrics(media)
    }

    private func beginLogin(_ media: Media) throws {
        guard media.isActive, let makeLogin, phase == .login, bridge == nil else { throw ReachError.invalid }
        let endpoint = makeLogin()
        loginEndpoint = endpoint
        let bridge = LoginBridge(media: media, endpoint: endpoint)
        self.bridge = bridge
        bridge.start(host: hosting) { [weak self] error in self?.loginFailed(error) }
    }

    private func loginFailed(_ error: ReachError) {
        guard phase == .login, handoff == .idle else { return }
        handoff = .failed
        closeLogin()
        let reason: ReachError = hosting && error == .screenSharing ? .screenSharing : .signIn
        // The peer usually acknowledges a login error by ending the channel.
        // Preserve the local cause through that normal EOF.
        failure = error == .loginClient ? error : reason
        do {
            try media?.send(.login(reason == .screenSharing ? .unavailable : .cancelled))
            // Let the peer receive the error before its channel is shut down.
            expire(in: 2, error: reason)
        } catch { stop(reason) }
    }

    private func closeLogin() {
        bridge?.stop()
        bridge = nil
        loginEndpoint = nil
    }

    /// Only a local console transition can initiate the handoff. A viewer message
    /// cannot unlock the host or open its capture/input gate.
    func consoleDidUnlock() {
        guard hosting, needsLogin, phase == .login, let desktop, let media, bridge != nil else {
            stop(.closed)
            return
        }
        closeLogin()
        handoff = .awaitingAttachment
        needsLogin = false
        phase = .negotiating
        expire(in: 15)
        size = desktop.size
        guard (1...32768).contains(size.width), (1...32768).contains(size.height) else {
            stop(.media)
            return
        }
        do { try media.send(.login(.desktop(Int(size.width), Int(size.height)))) }
        catch { stop(.closed) }
    }

    private func handleLogin(_ event: LoginControl, media: Media) async throws {
        if handoff == .failed { return }
        guard phase == .login || handoff != .idle else { throw ReachError.invalid }
        switch event {
        case .ready where !hosting && handoff == .idle:
            try beginLogin(media)
        case .unavailable where !hosting:
            throw ReachError.screenSharing
        case .cancelled:
            throw ReachError.signIn
        case .acknowledge:
            if handoff != .idle { return }
            guard let bridge else { throw ReachError.invalid }
            try bridge.acknowledge()
        case .desktop(let width, let height) where !hosting && handoff == .idle:
            guard (1...32768).contains(width), (1...32768).contains(height) else { throw ReachError.invalid }
            closeLogin()
            size = CGSize(width: width, height: height)
            needsLogin = false
            handoff = .awaitingDesktop
            phase = .negotiating
            expire(in: 15)
            try media.send(.login(.attached))
        case .attached where hosting && handoff == .awaitingAttachment:
            try await beginDesktop(media)
            handoff = .idle
            try media.send(.login(.desktopReady))
        case .desktopReady where !hosting && handoff == .awaitingDesktop:
            try await beginDesktop(media)
            handoff = .idle
        default:
            throw ReachError.invalid
        }
    }

    private func watchPolicy() {
        guard hosting, automatic else { return }
        policyWatch = Task {
            let clock = ContinuousClock()
            var next = clock.now
            while !Task.isCancelled {
                next += policyInterval
                do {
                    try await clock.sleep(until: next)
                    guard phase == .live || phase == .login else { continue }
                    try await validateResume()
                } catch {
                    if !Task.isCancelled { stop(error as? ReachError ?? .unauthorized) }
                    return
                }
            }
        }
    }

    private func startHeartbeat(_ media: Media) {
        lastBeat = .now
        heartbeat = Task {
            while !Task.isCancelled {
                do {
                    try media.send(.heartbeat)
                    try transfers.expire(over: media)
                    try await Task.sleep(for: .seconds(3))
                    if lastBeat.duration(to: .now) > .seconds(12) { throw ReachError.timeout }
                } catch {
                    // An explicit end or protocol failure may already be in
                    // the event queue. Let that event determine the outcome.
                    if !Task.isCancelled && media.isActive { networkLost() }
                    return
                }
            }
        }
    }

    private func expire(in seconds: TimeInterval, error: ReachError = .timeout) {
        timeout?.cancel()
        deadline = Date().addingTimeInterval(seconds)
        timeout = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { stop(error) }
        }
    }

    func send(_ input: Input) {
        guard !hosting, phase == .live, access == .control, pendingDisplay == nil, input.valid else { return }
        do { try media?.send(.input(input)) } catch { stop(.closed) }
    }

    // A peer's deliberate end, rejected login, local stop, or protocol error
    // must not be confused with a transport failure.
    func networkLost() {
        guard phase != .ended else { return }
        canRecover = !hosting && automatic && phase == .live && autoReconnect && extras.contains(.reconnect)
        stop(.closed, gracefully: false)
    }

    func stop(_ reason: ReachError? = nil, gracefully: Bool = true) {
        guard phase != .ended else { return }
        phase = .ended
        failure = failure ?? reason
        gate.close()
        closeLogin()
        transfers.stop()
        canSendAudio = false
        encoder = nil
        decoder = nil
        playback?.stop()
        playback = nil
        audioEnabled = false
        metrics?.cancel()
        displayTimeout?.cancel()
        audioTimeout?.cancel()
        media?.setInput(false)
        makeLogin = nil
        desktop?.stop()
        timeout?.cancel()
        heartbeat?.cancel()
        policyWatch?.cancel()
        worker?.cancel()
        decision.continuation.finish()
        channel?.close()
        channel = nil
        media?.close(gracefully: gracefully)
        media = nil
        worker = nil
        connected = nil
        authorizeResume = nil
        ended?(self)
        ended = nil
    }
}

extension Session {
    private func handleExtra(_ message: DesktopExtra, media: Media) async throws {
        switch message {
        case .offer, .accept, .cancel, .ack, .done:
            guard canTransfer else { throw ReachError.invalid }
            try transfers.handle(message, over: media)
        case .query:
            guard hosting, extras.contains(.display) else { throw ReachError.invalid }
            try reportDisplay(media)
        case .switchDisplay(let index):
            guard hosting, access == .control, extras.contains(.display),
                  index != displayIndex, (0..<displayCount).contains(index) else { throw ReachError.invalid }
            gate.close()
            try await configureDesktop(index: index, quality: quality, audio: audioEnabled)
            try reportDisplay(media)
            gate.open(requested: requested, granted: access)
            media.setInput(true, didSwitch: true)
        case .displays(let count, let index, let width, let height):
            guard !hosting, extras.contains(.display), access == .control,
                  index == (pendingDisplay ?? displayIndex) else { throw ReachError.invalid }
            displayTimeout?.cancel()
            displayCount = count
            displayIndex = index
            size = CGSize(width: width, height: height)
            pendingDisplay = nil
        case .quality(let profile):
            guard hosting, extras.contains(.quality) else { throw ReachError.invalid }
            if profile == quality { return }
            try await configureDesktop(index: displayIndex, quality: profile, audio: audioEnabled)
            if profile == .auto { adaptive = media.startAutomaticQuality() }
            else { media.setQuality(profile) }
        case .audio(let enabled, let opus):
            guard access == .control, extras.contains(.audioPCM) else { throw ReachError.invalid }
            if hosting {
                guard enabled != audioEnabled else { throw ReachError.invalid }
                canSendAudio = false
                encoder = nil
                silence = SilenceGate()
                do {
                    try await configureDesktop(index: displayIndex, quality: quality, audio: enabled)
                    if enabled && opus { encoder = DesktopSound(encoding: true) }
                    try media.send(.extra(.audio(enabled, opus: encoder != nil)))
                    canSendAudio = enabled
                } catch {
                    try Task.checkCancellation()
                    guard enabled, phase == .live else { throw error }
                    // No microphone fallback. Disable capture before refusing
                    // audio and keep the authorized desktop only if that works.
                    try await configureDesktop(index: displayIndex, quality: quality, audio: false)
                    try media.send(.extra(.audio(false)))
                }
            } else {
                guard (pendingAudio == enabled || (!enabled && pendingAudio == true)),
                      !opus || decoder != nil else { throw ReachError.invalid }
                if !opus { decoder = nil }
                audioTimeout?.cancel()
                audioUnavailable = pendingAudio == true && !enabled
                pendingAudio = nil
                audioEnabled = enabled
                if !enabled { playback?.stop(); playback = nil }
            }
        }
    }

    private func configureDesktop(index: Int, quality: DesktopQuality, audio: Bool) async throws {
        guard let desktop, phase == .live, media?.isActive == true else { throw ReachError.closed }
        try await desktop.configure(index: index, quality: quality, audio: audio) { [weak self] packet in
            guard let self, self.phase == .live, self.canSendAudio, self.audioEnabled else { return }
            guard self.silence.admit(packet) else { return }
            if let encoded = self.encoder?.encode(packet) {
                self.media?.sendAudio(encoded, opus: true)
            } else {
                self.encoder = nil
                self.media?.sendAudio(packet)
            }
        }
        try Task.checkCancellation()
        guard phase == .live, media?.isActive == true else { throw ReachError.closed }
        self.quality = quality
        audioEnabled = audio
        displayIndex = index
        size = desktop.size
    }

    private func reportDisplay(_ media: Media) throws {
        guard (1...64).contains(displayCount), (0..<displayCount).contains(displayIndex),
              (1...32768).contains(size.width), (1...32768).contains(size.height) else { throw ReachError.media }
        try media.send(.extra(.displays(count: displayCount, index: displayIndex,
                                        width: Int(size.width), height: Int(size.height))))
    }

    func selectDisplay(_ index: Int) {
        guard phase == .live, !hosting, access == .control, extras.contains(.display),
              pendingDisplay == nil, pendingAudio == nil, index != displayIndex, (0..<displayCount).contains(index) else { return }
        pendingDisplay = index
        do { try media?.send(.extra(.switchDisplay(index))) }
        catch { stop(.closed); return }
        displayTimeout = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled && pendingDisplay != nil { stop(.media) }
        }
    }

    func selectQuality(_ profile: DesktopQuality) {
        guard phase == .live, !hosting, extras.contains(.quality), quality != profile else { return }
        do {
            try media?.send(.extra(.quality(profile)))
            quality = profile
        } catch { stop(.closed) }
    }

    func enableAudio(_ enabled: Bool) {
        guard phase == .live, !hosting, access == .control, extras.contains(.audioPCM),
              pendingDisplay == nil, pendingAudio == nil, enabled != audioEnabled else { return }
        do {
            audioUnavailable = false
            pendingAudio = enabled
            if enabled { decoder = DesktopSound(encoding: false) }
            else { playback?.stop(); playback = nil }
            try media?.send(.extra(.audio(enabled, opus: enabled && decoder != nil)))
            audioTimeout = Task {
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled && pendingAudio != nil { stop(.media) }
            }
        } catch { stop(.closed) }
    }

    private func watchMetrics(_ media: Media) {
        metrics = Task {
            var previous = ContinuousClock.now
            while !Task.isCancelled {
                let secondsToWait = hosting && quality == .auto ? adaptive.sampleIntervalSeconds : 3
                do { try await Task.sleep(for: .seconds(secondsToWait)) } catch { return }
                let result = await media.sample()
                guard !Task.isCancelled, phase == .live else { return }
                let now = ContinuousClock.now
                let span = previous.duration(to: now).components
                let seconds = Double(span.seconds) + Double(span.attoseconds) / 1e18
                bitrateKbps = result.bitrateKbps(since: sample, seconds: seconds)
                previous = now
                sample = result
                guard hosting, extras.contains(.quality), quality == .auto else { continue }
                let prior = adaptive.encoding
                adaptive.observe(result, bitrateKbps: bitrateKbps)
                if adaptive.encoding != prior { media.setEncoding(adaptive.encoding) }
            }
        }
    }
}
