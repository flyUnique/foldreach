import Foundation
import Observation
import ReachCore
import ReachMesh

/// Only the platform layer creates desktops and checks system permissions. A nil
/// permission or missing LAN interface leaves the corresponding listener closed.
@MainActor
struct HostEnvironment {
    typealias Ready = @Sendable () async -> Void

    let makeDesktop: () -> Desktop
    let permission: () -> Access?
    var makeLogin: (() -> LoginEndpoint)?
    var availabilityChanged: (() -> Void)?
    var interface: (String) -> String? = { _ in nil }
    var address: (HostGrant) -> String? = { $0.route.address }
    var policy: (Identity, Data, HostGrant) async throws -> Access = { identity, viewer, grant in
        try await Mesh.policy(identity: identity, viewer: viewer, grant: grant)
    }
    var standby: (Identity, HostEndpoint, @escaping Ready) async throws -> Channel = { identity, endpoint, ready in
        try await Mesh.standby(identity: identity, endpoint: endpoint, ready: ready)
    }
    var invitation: (Identity, Ticket, String, @escaping Ready) async throws -> Channel = { identity, ticket, token, ready in
        try await Mesh.host(identity: identity, ticket: ticket, token: token, ready: ready)
    }

    func endpoints(_ grants: [Data: HostGrant], permission: Access) -> [String: HostEndpoint] {
        var endpoints = [String: HostEndpoint]()
        var local = [String: [Data: Access]]()
        for (key, grant) in grants {
            let access = grant.limit(permission)
            switch grant.route {
            case .lan:
                guard let address = address(grant), Route.lan(address).valid else { continue }
                local[address, default: [:]][key] = access
            case .mesh(let server):
                guard let registration = grant.registration else { continue }
                endpoints[registration.room] = .remote(server: server, registration: registration,
                                                       viewer: key, access: access, managed: grant.isManaged)
            }
        }
        for (address, group) in local {
            endpoints[address] = .local(address: address, grants: group)
        }
        return endpoints
    }
}

extension HostEndpoint {
    var devices: Set<Data> {
        switch self {
        case .local(_, let grants): Set(grants.keys)
        case .remote(_, _, let key, _, _): [key]
        }
    }
}

/// Owns one cancellable task per distinct listener or pair registration. Handshake
/// results are delivered only while the complete listening configuration is current.
@MainActor
@Observable
final class Standby {
    private(set) var ready = Set<Data>()
    private(set) var retrying = Set<Data>()
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var retiring: Task<Void, Never>?
    @ObservationIgnored private var endpoints: [String: HostEndpoint] = [:]
    @ObservationIgnored private var publicKey: Data?

    func stop() {
        generation = UUID()
        if !tasks.isEmpty {
            let previous = tasks
            tasks.removeAll()
            previous.forEach { $0.cancel() }
            retiring = Task { [retiring] in
                await retiring?.value
                for task in previous { await task.value }
            }
        }
        endpoints.removeAll()
        publicKey = nil
        ready.removeAll()
        retrying.removeAll()
    }

    func waitForShutdown() async throws {
        await retiring?.value
        try Task.checkCancellation()
    }

    func start(_ plans: [String: HostEndpoint], identity: Identity, environment: HostEnvironment,
               accept: @escaping (Channel, HostEndpoint) -> Void) {
        guard plans != endpoints || identity.publicKey != publicKey else { return }
        stop()
        endpoints = plans
        publicKey = identity.publicKey
        let current = generation
        for endpoint in plans.values {
            let report: HostEnvironment.Ready = { [weak self] in
                await self?.announced(endpoint, current: current)
            }
            let task = Task { [weak self, retiring] in
                await retiring?.value
                var delay = 1
                while !Task.isCancelled {
                    do {
                        let channel = try await environment.standby(identity, endpoint, report)
                        guard !Task.isCancelled, self?.generation == current else { channel.close(); return }
                        accept(channel, endpoint)
                        return
                    } catch {
                        guard !Task.isCancelled, let self, self.generation == current else { return }
                        if !self.ready.isDisjoint(with: endpoint.devices) { delay = 1 }
                        self.ready.subtract(endpoint.devices)
                        self.retrying.formUnion(endpoint.devices)
                    }
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    delay = min(delay * 2, 30)
                }
            }
            tasks.append(task)
        }
    }

    private func announced(_ endpoint: HostEndpoint, current: UUID) {
        guard generation == current else { return }
        retrying.subtract(endpoint.devices)
        ready.formUnion(endpoint.devices)
    }
}

extension HostEndpoint {
    func matches(_ other: HostEndpoint, key: Data) -> Bool {
        switch (self, other) {
        case let (.local(address, grants), .local(oldAddress, prior)):
            address == oldAddress && grants[key] != nil && grants[key] == prior[key]
        default:
            self == other
        }
    }
}
