import Foundation
import Network
import ReachCore

public enum Mesh {
    static let lanPort: UInt16 = 46172
    static let relayPort: UInt16 = 46173

    /// Temporary invitations and manual re-entry always require both users.
    public static func host(identity: Identity, ticket: Ticket, token: String,
                            ready: @Sendable () async -> Void) async throws -> Channel {
        let route = ticket.invite.route
        guard route.valid, identity.publicKey == ticket.invite.host else { throw ReachError.invalid }
        let wire: Wire
        let ice: Accounts?
        switch route {
        case .lan(let address):
            let listener = try Listener(address: address, port: lanPort)
            _ = try await listener.start()
            await ready()
            wire = try await listener.take()
            ice = nil
        case .mesh(let server):
            (wire, ice) = try await register(Wire(server, port: relayPort, tls: true),
                                             host: identity.publicKey, token: token,
                                             allowsDeviceID: ticket.allowsDeviceID, ready: ready)
        }
        return try await accept(wire, identity: identity, ticket: ticket, ice: ice)
    }

    /// Only a nil secret from a saved host can use automatic re-entry.
    /// An invitation must always negotiate the interactive verification flow.
    public static func join(identity: Identity, peer: Peer, secret: Data?, mode: Access,
                            resumeOnly: Bool = false, extras: [String] = DesktopFeature.advertised,
                            retrying: @escaping @Sendable (Int) async -> Void = { _ in }) async throws -> Channel {
        guard let route = peer.route, route.valid, peer.key.count == 32,
              !resumeOnly || secret == nil else { throw ReachError.invalid }
        let wire = try await connect(saved: secret == nil, recovering: resumeOnly, retrying: retrying) {
            switch route {
            case .lan(let address):
                do {
                    return try await within(secret == nil ? .seconds(2) : .seconds(10)) {
                        let wire = try Wire(address, port: lanPort)
                        try await wire.waitUntilReady()
                        return wire
                    }
                } catch {
                    try Task.checkCancellation()
                    guard secret == nil else { throw error }
                    // DHCP may change the address. Discovery never changes the pinned key.
                    let endpoint = NWEndpoint.service(name: serviceName(for: peer.key), type: serviceType,
                                                      domain: "local.", interface: nil)
                    return try await within(.seconds(3)) {
                        let wire = Wire(NWConnection(to: endpoint, using: .tcp))
                        try await wire.waitUntilReady()
                        return wire
                    }
                }
            case .mesh(let server):
                let pair = try secret == nil ? identity.pairID(with: peer.key, hosting: false) : nil
                return try await within(.seconds(5)) {
                    let (wire, _) = try await register(Wire(server, port: relayPort, tls: true),
                                                       host: peer.key, token: nil, pair: pair, ready: {})
                    return wire
                }
            }
        }
        try Task.checkCancellation()
        let mesh = if case .mesh = route { true } else { false }
        return try await request(wire, identity: identity, host: peer.key, secret: secret, mode: mode,
                                 mesh: mesh, resumeOnly: resumeOnly, extras: extras)
    }

    /// Only transports can be retried. No invitation or authenticated request is replayed.
    static func connect<T: Sendable>(saved: Bool, recovering: Bool,
                                     retrying: @Sendable (Int) async -> Void,
                                     open: @Sendable () async throws -> T) async throws -> T {
        let delays: [Int] = !saved ? [0] : recovering ? [900, 2000, 4500, 8000] : [0, 350, 950]
        for (index, delay) in delays.enumerated() {
            if delay > 0 {
                await retrying(index + 1)
                try await Task.sleep(for: .milliseconds(delay))
            }
            try Task.checkCancellation()
            do { return try await open() }
            catch {
                try Task.checkCancellation()
                let temporary = error as? ReachError
                guard index + 1 < delays.count,
                      temporary == .unavailable || temporary == .timeout || temporary == .closed || error is NWError
                else { throw error }
            }
        }
        throw ReachError.unavailable
    }

    static func accept(_ wire: Wire, identity: Identity, ticket: Ticket, ice: Accounts?) async throws -> Channel {
        try await authenticate(wire, identity: identity, ice: ice, ticket: ticket, grants: [:])
    }

    /// Never pass a temporary credential to an unattended listener. The public
    /// key is only a lookup hint until the fresh encrypted request verifies.
    static func authenticate(_ wire: Wire, identity: Identity, ice: Accounts?,
                             ticket: Ticket? = nil, grants: [Data: Access]) async throws -> Channel {
        do {
            return try await within(.seconds(8)) {
                let hello = try await wire.read()
                guard hello.count == 64 else { throw ReachError.invalid }
                let key = Data(hello.prefix(32))
                guard ticket != nil || grants[key] != nil else { throw ReachError.unauthorized }
                let ephemeral = Identity()
                let cipher = try Cipher(local: identity, remote: key, ephemeral: ephemeral,
                                        other: Data(hello.suffix(32)), host: true)
                try await wire.write(ephemeral.publicKey)
                let message = try cipher.open(await wire.read(), index: 0)
                guard case let .request(secret, mode, supportsResume, supportsLogin, names, resumeOnly) = message
                else { throw ReachError.invalid }
                let extras = try DesktopFeature.decode(names)
                if resumeOnly == true {
                    guard ticket == nil, supportsLogin != true, extras.contains("reconnect") else {
                        throw ReachError.unauthorized
                    }
                }
                let automatic: Access?
                if var admission = ticket {
                    guard admission.admit(key: key, secret: secret) else { throw ReachError.unauthorized }
                    automatic = nil
                } else {
                    guard secret == nil, supportsResume == true, let limit = grants[key] else {
                        throw ReachError.unauthorized
                    }
                    automatic = limit == .control && ice?.policy != .view ? mode : .view
                }
                let channel = Channel(wire, key: key, cipher: cipher, mode: mode, accounts: ice,
                                      mesh: ice != nil, automatic: automatic,
                                      supportsLogin: supportsLogin == true, extras: extras, received: 1)
                try await channel.send(automatic.map(Signal.resume) ?? .verify)
                return channel
            }
        } catch {
            wire.close()
            throw error
        }
    }

    static func request(_ wire: Wire, identity: Identity, host: Data, secret: Data?,
                        mode: Access, mesh: Bool = false, resumeOnly: Bool = false, interactiveOnly: Bool = false,
                        extras: [String] = DesktopFeature.advertised, timeout: Duration = .seconds(8)) async throws -> Channel {
        // A connected endpoint may never send its proof. Bound this phase
        // independently of the UI and never replay a partially sent request.
        do {
            return try await within(timeout) {
                guard !resumeOnly || (secret == nil && !interactiveOnly) else { throw ReachError.invalid }
                let advertised = try DesktopFeature.decode(extras)
                let ephemeral = Identity()
                try await wire.write(identity.publicKey + ephemeral.publicKey)
                let cipher = try Cipher(local: identity, remote: host, ephemeral: ephemeral,
                                        other: await wire.read(), host: false)
                let canResume = secret == nil && !interactiveOnly
                let login = !resumeOnly && canResume && mode == .control
                let request = Signal.request(secret, mode, supportsResume: canResume, supportsLogin: login ? true : nil,
                                             extras: extras.isEmpty ? nil : extras, resumeOnly: resumeOnly ? true : nil)
                try await wire.write(cipher.seal(request, index: 0))
                let automatic: Access?
                switch try cipher.open(await wire.read(), index: 0) {
                case .verify where !resumeOnly:
                    automatic = nil
                case .resume(let access) where canResume && (access == .view || mode == .control):
                    automatic = access
                default:
                    throw ReachError.invalid
                }
                return Channel(wire, key: host, cipher: cipher, mode: mode, accounts: nil,
                               mesh: mesh, automatic: automatic, supportsLogin: login, extras: advertised, sent: 1, received: 1)
            }
        } catch {
            wire.close()
            throw error
        }
    }
}
