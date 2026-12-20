import Foundation
import ReachCore
import os
@preconcurrency import WebRTC

/// One exchange per peer. Keep only a wakeup, even if ICE finishes before the
/// local description is installed. Never retain a candidate or its address.
struct CandidateGathering: Sendable {
    private enum Signal: Sendable { case relay, ready }
    private let events = AsyncStream<Signal>.makeStream(bufferingPolicy: .bufferingNewest(1))

    func relayAvailable() { events.continuation.yield(.relay) }
    func complete() {
        events.continuation.yield(.ready)
        events.continuation.finish()
    }
    func close() { events.continuation.finish() }

    private func wake(at deadline: ContinuousClock.Instant) -> Task<Void, Never> {
        Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            complete()
        }
    }

    func wait(maximum: Duration = .seconds(8), grace: Duration = .milliseconds(400)) async throws {
        let deadline = ContinuousClock.now + maximum
        var timer = wake(at: deadline)
        var hasRelay = false
        defer {
            timer.cancel()
            close()
        }
        for await signal in events.stream {
            try Task.checkCancellation()
            switch signal {
            case .ready: return
            case .relay:
                guard !hasRelay else { continue }
                hasRelay = true
                timer.cancel()
                timer = wake(at: min(deadline, .now + grace))
            }
        }
        try Task.checkCancellation()
        throw ReachError.closed
    }
}

/// WebRTC can call on its own threads. Only bounded, immutable events cross this boundary.
final class PeerDelegate: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate, Sendable {
    let gathering = CandidateGathering()
    let pipe = AsyncStream<MediaEvent>.makeStream(bufferingPolicy: .bufferingOldest(256))

    // The callback queue may receive input while MainActor is suspended inside
    // capture setup or a display change. Never enqueue these stale operations.
    private struct Admission {
        var enabled = true
        var switching = 0
        var terminal = false
    }
    private let state = OSAllocatedUnfairLock(initialState: Admission())

    var active: Bool { state.withLock { !$0.terminal } }
    var acceptsInput: Bool { state.withLock { !$0.terminal && $0.enabled && $0.switching == 0 } }

    func setInput(_ enabled: Bool, didSwitch: Bool = false) {
        state.withLock { admission in
            admission.enabled = enabled
            if didSwitch && admission.switching > 0 { admission.switching -= 1 }
        }
    }

    private func emit(_ event: MediaEvent) {
        switch event {
        case .networkLost, .disconnected: state.withLock { $0.terminal = true }
        case .extra(.switchDisplay): state.withLock { $0.switching += 1 }
        case .input where !acceptsInput: return
        default: break
        }
        if case .dropped = pipe.continuation.yield(event) {
            state.withLock { $0.terminal = true }
            pipe.continuation.finish()
        }
    }

    func dataChannelDidChangeState(_ channel: RTCDataChannel) {
        switch channel.readyState {
        case .open: emit(.connected)
        case .closing, .closed: emit(.disconnected)
        default: break
        }
    }

    func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        if buffer.isBinary, buffer.data.first == 0, (2...16385).contains(buffer.data.count) {
            emit(.screenSharing(Data(buffer.data.dropFirst())))
            return
        }
        if buffer.isBinary, buffer.data.first == 1 {
            if let chunk = try? TransferChunk(packet: buffer.data) { emit(.chunk(chunk)) }
            else { emit(.disconnected) }
            return
        }
        if buffer.isBinary, let tag = buffer.data.first, tag == 2 || tag == 3 {
            guard tag == 2 ? buffer.data.count == 641 : (2...1277).contains(buffer.data.count)
            else { emit(.disconnected); return }
            let bytes = Data(buffer.data.dropFirst())
            guard tag == 2 || DesktopSound.validOpus(bytes) else { emit(.disconnected); return }
            emit(.audio(bytes, opus: tag == 3))
            return
        }
        guard buffer.isBinary, buffer.data.count <= 1024,
              let message = try? JSONDecoder().decode(Message.self, from: buffer.data) else {
            emit(.disconnected)
            return
        }
        switch message {
        case .heartbeat: emit(.heartbeat)
        case .end: emit(.disconnected)
        case .input(let input): emit(input.valid ? .input(input) : .disconnected)
        case .login(let state): emit(.login(state))
        case .extra(let extra): emit(.extra(extra))
        }
    }

    func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceConnectionState) {
        if state == .failed || state == .disconnected { emit(.networkLost) }
        if state == .closed { emit(.disconnected) }
    }

    func peerConnection(_ peer: RTCPeerConnection, didChangeLocalCandidate local: RTCIceCandidate,
                        remoteCandidate remote: RTCIceCandidate, lastReceivedMs: Int32, changeReason: String) {
        emit(.path(relayed: [local, remote].contains { $0.sdp.contains(" typ relay") }))
    }

    func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceGatheringState) {
        if state == .complete { gathering.complete() }
    }
    func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCSignalingState) {}
    func peerConnection(_ peer: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peer: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peer: RTCPeerConnection) {}
    func peerConnection(_ peer: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        if candidate.sdp.contains(" typ relay") { gathering.relayAvailable() }
    }
    func peerConnection(_ peer: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peer: RTCPeerConnection, didOpen channel: RTCDataChannel) { channel.close() }
}
