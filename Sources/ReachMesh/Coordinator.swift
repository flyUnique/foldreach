import Foundation
import ReachCore

/// Stable key digests go to the coordinator only for explicit managed online grants.
struct ManagedPair: Sendable {
    let host: String
    let viewer: String

    init(host: Data, viewer: Data) {
        self.host = Identity.fingerprint(host)
        self.viewer = Identity.fingerprint(viewer)
    }
}

extension Mesh {
    private struct Command: Encodable {
        let protocolVersion: String = "foldreach/1"
        let role: String
        let room: String
        var token: String?
        var pair: String?
        var managed: Bool?
        var hostID: String?
        var viewerID: String?
        var platform: String?

        enum CodingKeys: String, CodingKey {
            case protocolVersion = "protocol"
            case role, room, token, pair, managed, hostID, viewerID, platform
        }

        static func online(_ role: String, _ registration: Registration, _ pair: ManagedPair?) -> Command {
            Command(role: role, room: registration.room, token: registration.proof,
                    managed: pair == nil ? nil : true, hostID: pair?.host, viewerID: pair?.viewer,
                    platform: pair == nil ? nil : "macos")
        }
    }

    private struct Reply: Decodable {
        let protocolVersion: String?
        let status: String
        let server: String?
        let host: Credential?
        let viewer: Credential?
        let relayOnly: Bool?
        let managed: Bool?
        let access: Access?

        enum CodingKeys: String, CodingKey {
            case protocolVersion = "protocol"
            case status, server, host, viewer, relayOnly, managed, access
        }

        func requiredPolicy() throws -> Access {
            guard managed == true, let access else { throw ReachError.unauthorized }
            return access
        }

        struct Credential: Decodable {
            let user: String
            let password: String
        }

        func accounts(managed: Bool = false) throws -> Accounts {
            guard status == "paired", let server, let host, let viewer else { throw ReachError.unavailable }
            func account(_ login: Credential) throws -> ICE {
                let ice = ICE(server: server, user: login.user, password: login.password, relayOnly: relayOnly ?? false)
                guard ice.valid else { throw ReachError.invalid }
                return ice
            }
            return try Accounts(host: account(host), viewer: account(viewer), policy: managed ? requiredPolicy() : nil)
        }
    }

    private static func exchange(_ command: Command, over wire: Wire) async throws -> Reply {
        try await within(.seconds(12)) {
            try await wire.write(JSONEncoder().encode(command))
            let reply = try JSONDecoder().decode(Reply.self, from: await wire.read())
            guard reply.protocolVersion == nil || reply.protocolVersion == "foldreach/1" else {
                throw ReachError.invalid
            }
            return reply
        }
    }

    static func register(_ wire: Wire, host: Data, token: String?, pair: String? = nil,
                         ready: @Sendable () async -> Void) async throws -> (Wire, Accounts?) {
        let request = Command(role: token == nil ? "join" : "host",
                              room: Identity.fingerprint(host), token: token, pair: pair)
        let reply = try await exchange(request, over: wire)
        if token != nil {
            guard reply.status == "waiting" else { throw ReachError.unavailable }
            await ready()
            let paired = try JSONDecoder().decode(Reply.self, from: await wire.read())
            return try (wire, paired.accounts())
        }
        guard reply.status == "paired" else { throw ReachError.unavailable }
        return (wire, nil)
    }

    static func registerOnline(_ wire: Wire, registration: Registration, pair: ManagedPair? = nil,
                               ready: @Sendable () async -> Void) async throws -> Accounts {
        let command = Command.online("online", registration, pair)
        let reply = try await exchange(command, over: wire)
        guard reply.status == "waiting" else { throw ReachError.unavailable }
        guard pair == nil || reply.managed == true else { throw ReachError.unauthorized }
        await ready()
        while !Task.isCancelled {
            let response = try await within(.seconds(55)) {
                try JSONDecoder().decode(Reply.self, from: await wire.read())
            }
            if response.status != "heartbeat" { return try response.accounts(managed: pair != nil) }
            try await within(.seconds(6)) {
                try await wire.write(JSONEncoder().encode(["role": "pong"]))
            }
        }
        throw CancellationError()
    }

    static func policy(_ wire: Wire, registration: Registration, pair: ManagedPair) async throws -> Access {
        defer { wire.close() }
        let reply = try await within(.seconds(4)) {
            try await exchange(Command.online("policy", registration, pair), over: wire)
        }
        guard reply.status == "policy" else { throw ReachError.unauthorized }
        return try reply.requiredPolicy()
    }

    /// Re-evaluate an opted-in directional grant over a new TLS connection.
    /// Never return a local fallback if the server is absent or too old.
    public static func policy(identity: Identity, viewer: Data, grant: HostGrant) async throws -> Access {
        guard grant.isManaged, case .mesh(let server) = grant.route, grant.route.valid,
              let registration = grant.registration,
              try identity.pairID(with: viewer, hosting: true) == registration.room else { throw ReachError.invalid }
        return try await policy(Wire(server, port: relayPort, tls: true), registration: registration,
                                pair: ManagedPair(host: identity.publicKey, viewer: viewer))
    }

    static func presence(_ wire: Wire, pair: String) async throws -> Bool {
        defer { wire.close() }
        return try await exchange(Command(role: "presence", room: pair), over: wire).status == "online"
    }

    /// Probe only a previously saved peer. A presence reply is an availability
    /// hint and cannot authorize or start a desktop session.
    public static func available(identity: Identity, peer: Peer) async throws -> Bool {
        guard case .mesh(let server) = peer.route, Route.mesh(server).valid else { throw ReachError.invalid }
        let pair = try identity.pairID(with: peer.key, hosting: false)
        return try await presence(Wire(server, port: relayPort, tls: true), pair: pair)
    }
}
