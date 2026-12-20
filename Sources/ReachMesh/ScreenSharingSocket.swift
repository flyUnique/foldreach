import Foundation
import ReachCore

/// A single local Screen Sharing connection. The remote peer can supply neither
/// the service address nor the port. One reader and writer own the byte stream.
public actor ScreenSharingSocket {
    private let wire: Wire
    private var greeting: Data?

    init(_ wire: Wire, greeting: Data? = nil) {
        self.wire = wire
        self.greeting = greeting
    }

    /// Open only the local macOS service. Return its RFB greeting unchanged to
    /// the client. A missing or unrelated service must never request credentials.
    public static func host() async throws -> ScreenSharingSocket {
        do {
            return try await within(.seconds(5)) {
                try await validated(Wire("127.0.0.1", port: 5900))
            }
        } catch {
            try Task.checkCancellation()
            throw ReachError.screenSharing
        }
    }

    static func validated(_ wire: Wire) async throws -> ScreenSharingSocket {
        let bytes = try await wire.exact(12)
        guard bytes.starts(with: "RFB 003.".utf8), bytes.dropFirst(8).prefix(3).allSatisfy({ (48...57).contains($0) }),
              bytes.last == 10 else {
            wire.close()
            throw ReachError.screenSharing
        }
        return ScreenSharingSocket(wire, greeting: bytes)
    }

    /// Give a local viewer a fresh loopback-only port. The listener closes after
    /// one connection, cancellation or timeout. No credential appears in a URL.
    public static func controller(start: @escaping @MainActor @Sendable (UInt16) async throws -> Void) async throws -> ScreenSharingSocket {
        do {
            return try await within(.seconds(25)) {
                let listener = try Listener(address: "127.0.0.1", port: 0)
                defer { listener.close() }
                let port = try await listener.start()
                try Task.checkCancellation()
                try await start(port)
                return try await ScreenSharingSocket(listener.take())
            }
        } catch {
            try Task.checkCancellation()
            throw ReachError.loginClient
        }
    }

    /// Read a bounded portion of the RFB stream. EOF and cancellation throw.
    public func receive() async throws -> Data {
        try Task.checkCancellation()
        if let greeting {
            self.greeting = nil
            return greeting
        }
        return try await wire.readStream(maximum: 16384)
    }

    /// Write one bounded stream segment, without the signaling frame header.
    public func send(_ data: Data) async throws {
        guard (1...16384).contains(data.count) else { throw ReachError.invalid }
        try Task.checkCancellation()
        try await wire.writeStream(data)
    }

    /// End both directions. All outstanding reads and writes are interrupted.
    public nonisolated func close() { wire.close() }
}
