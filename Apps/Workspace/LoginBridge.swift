import Foundation
import ReachCore
import ReachMesh
import ReachRTC

/// Owned by exactly one locked session. Implementations launch the local system
/// client, the mobile viewer, or the fixed macOS Screen Sharing service.
@MainActor
protocol LoginEndpoint: AnyObject {
    func open() async throws -> ScreenSharingSocket
    func stop()
}

/// Moves only Screen Sharing protocol bytes. A 12-segment window per direction
/// bounds memory even when the receiver stops draining its local socket.
@MainActor
final class LoginBridge {
    private static let window = 12
    private let credits = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(window))
    private let incoming = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(window))
    private let media: Media
    let endpoint: LoginEndpoint
    private var socket: ScreenSharingSocket?
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var outstanding = 0
    private var stopped = false
    private var settling: Task<Void, Never>?

    init(media: Media, endpoint: LoginEndpoint) {
        self.media = media
        self.endpoint = endpoint
        for _ in 0..<Self.window { credits.continuation.yield(()) }
    }

    func start(host: Bool, failure: @escaping @MainActor (ReachError) -> Void) {
        guard !stopped, reader == nil else { return }
        reader = Task {
            do {
                let stream = try await endpoint.open()
                guard !Task.isCancelled, !stopped else { stream.close(); return }
                socket = stream
                if host { try media.send(.login(.ready)) }
                writer = Task {
                    do {
                        for await segment in incoming.stream {
                            try Task.checkCancellation()
                            try await stream.send(segment)
                            try Task.checkCancellation()
                            try media.send(.login(.acknowledge))
                        }
                    } catch {
                        if !stopped && !Task.isCancelled { awaitUnlock(failure) }
                    }
                }
                for await _ in credits.stream {
                    try Task.checkCancellation()
                    let segment = try await stream.receive()
                    try Task.checkCancellation()
                    outstanding += 1
                    try media.sendScreenSharing(segment)
                }
            } catch {
                if !stopped && !Task.isCancelled {
                    if socket != nil { awaitUnlock(failure) }
                    else { failure(error as? ReachError ?? (host ? .screenSharing : .loginClient)) }
                }
            }
        }
    }

    // Screen Sharing may end its stream before the console notification arrives.
    // Release both sockets immediately. Only a local unlock can still succeed.
    private func awaitUnlock(_ failure: @escaping @MainActor (ReachError) -> Void) {
        stop()
        settling = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            if !Task.isCancelled { failure(.signIn) }
        }
    }

    func receive(_ segment: Data) throws {
        if settling != nil { return }
        guard !stopped, (1...16384).contains(segment.count),
              case .enqueued = incoming.continuation.yield(segment) else { throw ReachError.invalid }
    }

    func acknowledge() throws {
        if settling != nil { return }
        guard !stopped, outstanding > 0,
              case .enqueued = credits.continuation.yield(()) else { throw ReachError.invalid }
        outstanding -= 1
    }

    func stop() {
        settling?.cancel()
        settling = nil
        guard !stopped else { return }
        stopped = true
        reader?.cancel()
        writer?.cancel()
        credits.continuation.finish()
        incoming.continuation.finish()
        socket?.close()
        socket = nil
        endpoint.stop()
        reader = nil
        writer = nil
    }
}
