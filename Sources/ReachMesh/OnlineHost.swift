import Foundation
import Network
import ReachCore

/// One local listener can accept several previously authorized keys. A remote
/// registration is scoped to exactly one pair, so revocation also removes its route.
public enum HostEndpoint: Sendable, Equatable {
    case local(address: String, grants: [Data: Access])
    case remote(server: String, registration: Registration, viewer: Data, access: Access, managed: Bool = false)
}

extension Mesh {
    static let serviceType = "_foldreach._tcp"

    static func serviceName(for key: Data) -> String {
        "FR-" + Identity.fingerprint(key).prefix(24)
    }

    /// Wait without an invitation deadline. Cancelling releases the registration,
    /// listener and in-flight handshakes. The caller owns the authenticated result.
    public static func standby(identity: Identity, endpoint: HostEndpoint,
                               ready: @Sendable () async -> Void) async throws -> Channel {
        switch endpoint {
        case .local(let address, let grants):
            guard Route.lan(address).valid, !grants.isEmpty else { throw ReachError.invalid }
            let advertisement = NWListener.Service(name: serviceName(for: identity.publicKey), type: serviceType)
            let listener = try Listener(address: address, port: lanPort, service: advertisement)
            _ = try await within(.seconds(10)) { try await listener.start() }
            await ready()
            return try await waitForAuthorizedViewer(listener, identity: identity, grants: grants)
        case let .remote(server, registration, viewer, access, managed):
            guard Route.mesh(server).valid,
                  try identity.pairID(with: viewer, hosting: true) == registration.room else { throw ReachError.invalid }
            let wire = try Wire(server, port: relayPort, tls: true)
            let pair = managed ? ManagedPair(host: identity.publicKey, viewer: viewer) : nil
            let accounts = try await registerOnline(wire, registration: registration, pair: pair, ready: ready)
            return try await authenticate(wire, identity: identity, ice: accounts, grants: [viewer: access])
        }
    }

    private enum Incoming: Sendable {
        case socket(Wire)
        case authenticated(Channel?)
    }

    static func waitForAuthorizedViewer(_ listener: Listener, identity: Identity,
                                        grants: [Data: Access]) async throws -> Channel {
        do {
            let channel = try await firstViewer(listener, identity: identity, grants: grants)
            await listener.closeAndWait()
            return channel
        } catch {
            await listener.closeAndWait()
            throw error
        }
    }

    private static func firstViewer(_ listener: Listener, identity: Identity,
                                    grants: [Data: Access]) async throws -> Channel {
        try await withThrowingTaskGroup(of: Incoming.self) { group in
            defer { group.cancelAll() }
            var reading = false
            var pending = 0
            while !Task.isCancelled {
                if !reading && pending < 6 {
                    reading = true
                    group.addTask { .socket(try await listener.next()) }
                }
                guard let result = try await group.next() else { break }
                switch result {
                case .socket(let wire):
                    reading = false
                    pending += 1
                    group.addTask {
                        let channel = try? await authenticate(wire, identity: identity, ice: nil, grants: grants)
                        return .authenticated(channel)
                    }
                case .authenticated(let channel):
                    pending -= 1
                    if let channel { return channel }
                }
            }
            throw CancellationError()
        }
    }
}
