import Foundation
import Network
import ReachCore

/// Cancellation propagates to the connection's outstanding read or write.
func within<T: Sendable>(_ duration: Duration,
                         _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        defer { group.cancelAll() }
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: duration)
            throw ReachError.timeout
        }
        guard let value = try await group.next() else { throw CancellationError() }
        return value
    }
}

/// One reader and one writer per link. Cancelling either operation closes the socket.
final class Wire: Sendable {
    private let connection: NWConnection
    private let readiness = AsyncThrowingStream<Void, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private static let limit = 256 * 1024

    convenience init(_ address: String, port: UInt16, tls: Bool = false) throws {
        guard let port = NWEndpoint.Port(rawValue: port) else { throw ReachError.invalid }
        let parameters: NWParameters
        if tls {
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv13)
            parameters = NWParameters(tls: options)
        } else {
            parameters = .tcp
        }
        self.init(NWConnection(host: NWEndpoint.Host(address), port: port, using: parameters))
    }

    init(_ connection: NWConnection) {
        self.connection = connection
        connection.stateUpdateHandler = { [ready = readiness.continuation] state in
            switch state {
            case .ready: ready.yield(()); ready.finish()
            case .cancelled, .failed, .waiting: ready.finish(throwing: ReachError.unavailable)
            default: break
            }
        }
        connection.start(queue: .global(qos: .userInitiated))
    }

    deinit { connection.cancel() }
    func close() { connection.cancel() }

    // Used before sending the first handshake byte. After that point a failed
    // authentication or unanswered request must never be replayed.
    func waitUntilReady() async throws {
        for try await _ in readiness.stream { return }
        throw CancellationError()
    }

    func write(_ data: Data) async throws {
        guard (1...Self.limit).contains(data.count) else { throw ReachError.invalid }
        let header = withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) }
        try await writeStream(header + data)
    }

    func writeStream(_ data: Data) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                })
            }
        } onCancel: { self.close() }
    }

    func read() async throws -> Data {
        let header = try await exact(4)
        let count = header.reduce(0) { $0 * 256 + Int($1) }
        guard (1...Self.limit).contains(count) else { throw ReachError.invalid }
        return try await exact(count)
    }

    func exact(_ count: Int) async throws -> Data {
        try await readStream(minimum: count, maximum: count)
    }

    func readStream(minimum: Int = 1, maximum: Int) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: minimum, maximumLength: maximum) { data, _, _, error in
                    if let data, data.count >= minimum { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: error ?? ReachError.closed) }
                }
            }
        } onCancel: { self.close() }
    }
}

/// A bounded queue with a single consumer. Manual admission takes one socket;
/// persistent admission keeps the listener until a peer authenticates.
final class Listener: Sendable {
    /// Cancellation of the consumer must still wait for Network.framework to
    /// acknowledge shutdown before another listener takes over the same port.
    private actor Shutdown {
        private var done = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func complete() {
            done = true
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }

        func wait() async {
            if !done { await withCheckedContinuation { waiters.append($0) } }
        }
    }

    private let listener: NWListener
    private let shutdown = Shutdown()
    private let ready = AsyncThrowingStream<UInt16, Error>.makeStream()
    private let incoming = AsyncThrowingStream<NWConnection, Error>.makeStream(bufferingPolicy: .bufferingOldest(6))

    init(address: String, port: UInt16, service: NWListener.Service? = nil) throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = port != 0
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address),
                                                     port: NWEndpoint.Port(rawValue: port) ?? .any)
        listener = try NWListener(using: parameters)
        listener.service = service
    }

    deinit { listener.cancel() }

    func start() async throws -> UInt16 {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if let port = self.listener.port {
                    self.ready.continuation.yield(port.rawValue)
                    self.ready.continuation.finish()
                }
            case .failed, .cancelled:
                self.ready.continuation.finish(throwing: ReachError.unavailable)
                self.incoming.continuation.finish(throwing: ReachError.closed)
                Task { await self.shutdown.complete() }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, case .enqueued = self.incoming.continuation.yield(connection) else {
                connection.cancel()
                return
            }
        }
        listener.start(queue: DispatchQueue(label: "app.foldreach.listener"))
        for try await port in ready.stream { return port }
        throw CancellationError()
    }

    func close() {
        listener.cancel()
        ready.continuation.finish()
        incoming.continuation.finish()
    }

    func closeAndWait() async {
        close()
        await shutdown.wait()
    }

    func next() async throws -> Wire {
        try Task.checkCancellation()
        var iterator = incoming.stream.makeAsyncIterator()
        guard let connection = try await iterator.next() else { throw CancellationError() }
        return Wire(connection)
    }

    func take() async throws -> Wire {
        defer { close() }
        return try await next()
    }
}
