import Foundation
import Observation
import ReachCore
import ReachMesh
import ReachStorage

/// One workspace owns the book, listeners and one main session. Each isolated
/// viewer is pinned to one existing peer and can only request view access.
/// Availability is independent of whether the workspace window is visible.
@MainActor
@Observable
final class DeskModel {
    private let store: DeviceStore
    private let environment: HostEnvironment?
    private let standby = Standby()
    typealias Connect = (Identity, Peer, Data?, Access, Bool,
                         @escaping @Sendable (Int) async -> Void) async throws -> Channel
    @ObservationIgnored var connect: Connect = { identity, peer, secret, access, recovering, retrying in
        try await Mesh.join(identity: identity, peer: peer, secret: secret, mode: access,
                            resumeOnly: recovering, retrying: retrying)
    }
    private let loginViewer: (() -> LoginEndpoint)?
    private(set) var identity: Identity?
    private(set) var peers: [Peer] = []
    private(set) var viewers = [UUID: DeskModel]()
    private(set) var watchedKey: Data?
    @ObservationIgnored private var recorded: ((ConnectionRecord, [Data: Date]) -> Void)?
    private(set) var grants: [Data: HostGrant] = [:]
    private(set) var profiles = [Data: DeviceProfile]()
    private(set) var history = [ConnectionRecord]()
    private(set) var connectedHosts = [Data: Date]()
    private(set) var nativeHosts = [NativeHostRecord]()
    private(set) var hasBackup = false
    private(set) var pristine = false
    private(set) var paused = false
    private(set) var suspended = false
    private(set) var locked = false
    private(set) var changing = false
    private(set) var permission: Access?
    private(set) var session: Session?
    private(set) var invite: Invite?
    private(set) var allowsDeviceID = false
    private(set) var route: Route?
    var notice: String?

    init(store: DeviceStore = DeviceStore(), environment: HostEnvironment? = nil,
         loginViewer: (() -> LoginEndpoint)? = nil) {
        self.loginViewer = loginViewer
        self.store = store
        self.environment = environment
    }

    var ready: Set<Data> { standby.ready }
    var retrying: Set<Data> { standby.retrying }
    var deviceID: String {
        guard let identity else { return "—" }
        return Peer(key: identity.publicKey, route: nil).id
    }

    func load() async {
        guard !changing else { return }
        changing = true
        defer { changing = false; refreshHosting() }
        hasBackup = await store.hasBackup
        do {
            try apply(await store.load())
        } catch {
            paused = true
            notice = "无法读取设备身份，已暂停无人值守并保留原文件。请检查本机存储。"
        }
    }

    private func apply(_ book: DeviceBook) throws {
        guard identity == nil || identity?.publicKey == book.identity.publicKey else { throw ReachError.storage }
        identity = book.identity
        peers = book.peers
        grants = book.grants
        paused = book.paused
        pristine = book.pristine
        profiles = book.profiles
        history = book.history
        connectedHosts = book.connectedHosts
        nativeHosts = book.nativeHosts
    }

    func host(desktop: Desktop, route: Route, token: String, knownOnly: Bool, allowsDeviceID: Bool = false) {
        guard let identity, let environment, viewers.isEmpty, !suspended, !locked, !changing, session == nil, route.valid else { return }
        let invite = Invite(host: identity.publicKey, route: route)
        let ticket = Ticket(invite: invite, known: Set(peers.map(\.key)), knownOnly: knownOnly,
                            allowsDeviceID: allowsDeviceID)
        let current = start(desktop: desktop, route: route, token: token)
        self.invite = knownOnly ? nil : invite
        self.allowsDeviceID = ticket.allowsDeviceID
        current.begin { [standby] in
            try await standby.waitForShutdown()
            return try await environment.invitation(identity, ticket, token) {
                await current.listening(until: Date(timeIntervalSince1970: Double(invite.expires)))
            }
        }
    }

    func joinByID(_ value: String, server: String, mode: Access) {
        guard let identity, !suspended, !locked, !changing, session == nil, watchedKey == nil else { return }
        guard let id = Peer.normalizedID(value), id != deviceID else {
            notice = "请输入另一台设备的 10 位设备 ID。"
            return
        }
        let matches = peers.filter { $0.id == id }
        guard matches.count <= 1 else {
            notice = "多台设备使用相同的短 ID，请在已配对设备中选择或使用配对码。"
            return
        }
        let address = server.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let peer = matches.first, case .mesh(let saved) = peer.route,
           address.isEmpty || address == saved.lowercased() {
            join(peer, secret: nil, mode: mode)
            return
        }
        guard Route.mesh(address).valid else {
            notice = "请填写与共享端相同的协调服务域名。"
            return
        }
        let pinned = matches.first?.key
        if let pinned, viewers.values.contains(where: { $0.watchedKey == pinned }) {
            notice = "这台设备已在独立窗口中打开。"
            return
        }
        let current = start(desktop: nil, route: .mesh(address))
        if let pinned { current.pinViewer(to: pinned, requesting: mode) }
        current.begin {
            try await Mesh.joinByID(identity: identity, server: address, deviceID: id, mode: mode, pinned: pinned)
        }
    }

    func join(_ peer: Peer, secret: Data?, mode: Access) {
        guard let identity, !suspended, !locked, !changing, session == nil else { return }
        if let watchedKey {
            guard mode == .view, secret == nil, watchedKey == peer.key else { return }
        }
        guard !viewers.values.contains(where: { $0.watchedKey == peer.key }) else {
            notice = "这台设备已在独立窗口中打开。"
            return
        }
        guard identity.publicKey != peer.key else {
            notice = "这是本机的配对码，请在另一台设备上连接。"
            return
        }
        guard let route = peer.route, route.valid, secret != nil || peers.contains(peer) else {
            notice = "设备信息已失效，请使用新的配对码。"
            return
        }
        startViewer(identity, peer: peer, route: route, secret: secret, mode: mode)
    }

    private func startViewer(_ identity: Identity, peer: Peer, route: Route, secret: Data?, mode: Access,
                             recovering: Bool = false) {
        let current = start(desktop: nil, route: route)
        current.recovering = recovering
        current.pinViewer(to: peer.key, requesting: mode)
        current.begin { [store, connect, current] in
            if secret == nil {
                let book = try await store.load()
                try Task.checkCancellation()
                guard book.identity.publicKey == identity.publicKey, book.peers.contains(peer)
                else { throw ReachError.unauthorized }
            }
            let link = try await connect(identity, peer, secret, mode, recovering) { [weak current] attempt in
                await current?.retrying(attempt)
            }
            do {
                try Task.checkCancellation()
                if secret == nil {
                    let latest = try await store.load()
                    guard latest.identity.publicKey == identity.publicKey, latest.peers.contains(peer)
                    else { throw ReachError.unauthorized }
                }
                return link
            } catch {
                link.close()
                throw error
            }
        }
    }

    private func start(desktop: Desktop?, route: Route, token: String? = nil) -> Session {
        standby.stop()
        let current = Session(desktop: desktop, locked: locked)
        current.makeLogin = desktop == nil ? loginViewer : environment?.makeLogin
        self.route = route
        session = current
        invite = nil
        allowsDeviceID = false
        notice = nil
        current.connected = { [weak self] active in
            await self?.remember(active, route: route, token: token)
        }
        current.ended = { [weak self] ended in self?.finished(ended) }
        return current
    }

    // Commit the user's choice only once a real desktop has started. Receiving a
    // request, authenticating a key or cancelling the approval cannot grant access.
    private func remember(_ current: Session, route: Route, token: String?) async {
        guard current === session, !Task.isCancelled else { return }
        let peer = Peer(key: current.remoteKey, route: current.hosting ? nil : route)
        changing = true
        defer { changing = false; refreshHosting() }
        do {
            if !current.automatic && current.hosting && current.persist {
                let name = environment?.interface(route.address)
                try await store.authorize(peer.key, access: current.access, route: route, token: token,
                                          interface: name, firstPairing: true, allowsLogin: current.persistLogin,
                                          managed: current.persistManaged, allowsDisplay: current.permitsDisplay,
                                          allowsAudio: current.permitsAudio, replacingManaged: current.replacingManaged)
            } else if !current.automatic && watchedKey == nil {
                try await store.remember(peer)
            }
            guard current === session, !Task.isCancelled else { return }
            let record = ConnectionRecord(key: peer.key, access: current.access, hosting: current.hosting,
                                          automatic: current.automatic)
            try await store.record(record)
            let book = try await store.load()
            guard current === session, !Task.isCancelled else { return }
            try apply(book)
            recorded?(record, book.connectedHosts)
        } catch {
            guard current === session, !Task.isCancelled else { return }
            if current.automatic {
                current.stop(error as? ReachError ?? .storage)
            } else {
                notice = "本次连接已建立，但设备、授权或历史未能保存。请检查本机存储。"
            }
        }
    }

    private func finished(_ ended: Session) {
        guard ended === session else { return }
        invite = nil
        allowsDeviceID = false
        if ended.canRecover, let identity, let route, !suspended, !locked, !changing,
           let peer = peers.first(where: { $0.key == ended.remoteKey && $0.route == route }) {
            startViewer(identity, peer: peer, route: route, secret: nil, mode: ended.access, recovering: true)
            return
        }
        if ended.hosting && (ended.automatic || ended.persist) {
            session = nil
            route = nil
            if ended.failure == .unauthorized, grants[ended.remoteKey]?.isManaged == true {
                notice = "集中管理已限制本次访问，或策略服务不可达。请复核设备授权和服务状态。"
            } else if let failure = ended.failure { notice = failure.message }
        }
        refreshHosting()
    }

    /// A local opt-in can prevent idle sleep only while this account has
    /// an effective controller grant for locked access and is on mains power.
    func shouldKeepAwake(enabled: Bool, onAC: Bool) -> Bool {
        enabled && onAC && !suspended && !paused && permission == .control &&
            environment?.makeLogin != nil && grants.values.contains { $0.allowsLogin }
    }

    func networkChanged() {
        // Re-register promptly on a route change, including remote grants that
        // otherwise wait for a silent old TLS socket to expire.
        if session == nil || session?.phase == .ended { standby.stop() }
        refreshHosting()
    }

    func refreshHosting() {
        defer { environment?.availabilityChanged?() }
        if let environment, let active = session, active.hosting,
           active.phase == .live || active.phase == .login || active.phase == .negotiating {
            permission = environment.permission()
            if permission == nil || (active.access == .control && permission != .control) {
                active.stop(.permission)
                return
            }
        }
        guard let environment, let identity, viewers.isEmpty, !suspended, !changing, !paused, !grants.isEmpty else {
            standby.stop()
            return
        }
        permission = environment.permission()
        if let session, session.phase != .ended {
            if session.hosting && session.automatic && (permission == nil || (session.access == .control && permission != .control)) {
                session.stop(.permission)
            }
            return
        }
        guard let permission else { standby.stop(); return }
        if locked && (permission != .control || environment.makeLogin == nil) { standby.stop(); return }
        let allowed = locked ? grants.filter { $0.value.allowsLogin } : grants
        let plans = environment.endpoints(allowed, permission: permission)
        standby.start(plans, identity: identity, environment: environment) { [weak self] channel, endpoint in
            guard let self else { channel.close(); return }
            self.accept(channel, from: endpoint)
        }
    }

    private func accept(_ channel: Channel, from endpoint: HostEndpoint) {
        standby.stop()
        guard let environment, viewers.isEmpty, !suspended, !paused, !changing, session == nil || session?.phase == .ended,
              channel.automatic != nil, let grant = grants[channel.key], endpoint.devices.contains(channel.key),
              !locked || grant.allowsLogin else {
            channel.close()
            refreshHosting()
            return
        }
        let current = start(desktop: environment.makeDesktop(), route: grant.route)
        current.permitsDisplay = grant.allowsDisplay
        current.permitsAudio = grant.allowsAudio
        current.authorizeResume = { [weak self] active in
            guard let self else { throw ReachError.closed }
            try await self.check(active, grant: grant, endpoint: endpoint)
        }
        current.begin { channel }
    }

    // Re-read the actual local policy. A queued handshake or an old listener
    // cannot override a pause, revocation, network change or permission downgrade.
    private func check(_ current: Session, grant: HostGrant, endpoint: HostEndpoint) async throws {
        guard current === session, !changing, let environment, let identity else { throw ReachError.closed }
        if grant.isManaged {
            let cap: Access
            do { cap = try await environment.policy(identity, current.remoteKey, grant) }
            catch { throw ReachError.unauthorized }
            try Task.checkCancellation()
            guard cap == .control || current.access == .view else { throw ReachError.unauthorized }
        }
        let book: DeviceBook
        do { book = try await store.load() }
        catch {
            if current === session { paused = true }
            throw ReachError.storage
        }
        try Task.checkCancellation()
        guard current === session, !changing else { throw ReachError.closed }
        do { try apply(book) }
        catch { paused = true; throw ReachError.storage }
        let key = current.remoteKey
        guard !suspended, !paused, grants[key] == grant, let permission = environment.permission(),
              locked == current.needsLogin, !locked || (grant.allowsLogin && current.access == .control)
        else { throw ReachError.unauthorized }
        let allowed = permission == .control ? grant.limit(current.requested) : .view
        let plans = environment.endpoints([key: grant], permission: permission)
        guard (current.access == allowed || grant.isManaged && current.access == .view), plans.values.contains(where: { $0.matches(endpoint, key: key) })
        else { throw ReachError.unauthorized }
    }

    func suspend() {
        suspended = true
        closeViewers()
        standby.stop()
        dismiss()
    }

    /// Never carry an old interactive desktop across the lock boundary.
    func lock() {
        let changed = !locked || suspended
        suspended = false
        locked = true
        if changed {
            closeViewers()
            standby.stop()
            dismiss()
        } else {
            refreshHosting()
        }
    }

    func resume() {
        suspended = false
        if locked {
            locked = false
            standby.stop()
            if let session, session.needsLogin { session.consoleDidUnlock() }
        }
        refreshHosting()
    }

    func closeWindow() {
        guard let session else { return }
        // A prior view grant must not keep a temporary control session alive.
        let savedNow = session.persist && session.phase == .live && grants[session.remoteKey]?.access == session.access
        if session.hosting && (session.automatic || savedNow) { return }
        dismiss()
    }

    func dismiss() {
        let old = session
        session = nil
        invite = nil
        allowsDeviceID = false
        route = nil
        old?.stop()
        refreshHosting()
    }

    func authorize(_ peer: Peer, access: Access, route: Route, token: String? = nil,
                   allowsLogin: Bool = false, managed: Bool = false, allowsDisplay: Bool = false,
                   allowsAudio: Bool = false, replacingManaged: Bool = false) async {
        guard let environment, !suspended, !locked, session == nil, peers.contains(peer),
              let permission = environment.permission(), access == .view || permission == .control else {
            notice = ReachError.permission.message
            return
        }
        _ = await edit {
            try await store.authorize(peer.key, access: access, route: route, token: token,
                                      interface: environment.interface(route.address), allowsLogin: allowsLogin,
                                      managed: managed, allowsDisplay: allowsDisplay, allowsAudio: allowsAudio,
                                      replacingManaged: replacingManaged)
        }
    }

    func renew(server: String, token: String) async -> Bool {
        guard Route.mesh(server).valid, (32...128).contains(token.utf8.count),
              token.utf8.allSatisfy({ $0 < 128 }) else { return false }
        guard grants.values.contains(where: { $0.route == .mesh(server) }) else { return true }
        return await edit { try await store.renew(server: server, token: token) }
    }

    func changeRoute(_ peer: Peer, to route: Route) async -> Bool {
        guard session == nil, peers.contains(peer), route.valid else { return false }
        closeViewers(for: peer.key)
        return await edit { try await store.route(peer.key, to: route) }
    }

    func rememberNativeHost(_ endpoint: NativeRemoteEndpoint) async -> Bool {
        guard !changing, !suspended, !locked else { return false }
        return await edit { try await store.rememberNativeHost(endpoint) }
    }

    func removeNativeHost(_ host: NativeHostRecord) async -> Bool {
        guard !changing, !suspended, !locked else { return false }
        return await edit { try await store.removeNativeHost(host.id) }
    }

    func removeConnectedHost(_ peer: Peer) async {
        guard !changing, !suspended, !locked, peers.contains(peer) else { return }
        _ = await edit { try await store.removeConnectedHost(peer.key) }
    }

    func exportBackup(_ passphrase: String) async -> Data? {
        guard !changing, !suspended, !locked, session == nil else { return nil }
        changing = true
        standby.stop()
        defer { changing = false; refreshHosting() }
        do {
            try await standby.waitForShutdown()
            let data = try await store.exportBackup(passphrase: passphrase)
            guard !locked, !suspended, !Task.isCancelled else { return nil }
            return data
        } catch {
            notice = "无法导出备份，请检查口令和本机存储。"
            return nil
        }
    }

    func importBackup(_ data: Data, passphrase: String) async {
        guard pristine, !hasBackup, session == nil, !changing, !suspended, !locked,
              let previous = identity?.publicKey else { return }
        changing = true
        standby.stop()
        defer { changing = false; refreshHosting() }
        do {
            let imported = try await store.importBackup(data, passphrase: passphrase, replacing: previous)
            identity = nil
            try apply(imported)
            notice = "已导入身份和配对，未导入无人值守授权。请停用旧设备并逐台复核。"
        } catch {
            notice = "未能导入，请检查备份、口令或当前设备状态。"
        }
    }

    enum RecoveryAction { case backup, restore, discard }

    func recovery(_ action: RecoveryAction, passphrase: String) async -> Bool {
        guard !changing, !suspended, !locked, viewers.isEmpty, session == nil, DeviceStore.acceptsPassphrase(passphrase) else {
            return false
        }
        changing = true
        standby.stop()
        defer { changing = false; refreshHosting() }
        do {
            try await standby.waitForShutdown()
            guard !suspended, !locked, session == nil else { return false }
            switch action {
            case .backup:
                try await store.makeBackup(passphrase: passphrase)
                notice = "本机加密备份已保存。请妥善保管独立的备份口令。"
            case .restore:
                try apply(await store.restoreBackup(passphrase: passphrase))
                notice = "已恢复设备身份并暂停无人值守。请逐台重新授权。"
            case .discard:
                try await store.discardBackup(passphrase: passphrase)
                notice = "已删除本机加密备份。"
            }
            hasBackup = await store.hasBackup
            return true
        } catch {
            notice = "操作未完成，原文件已保留。请检查备份口令、版本和本机存储。"
            return false
        }
    }

    func label(for key: Data) -> String {
        let id = Peer(key: key, route: nil).id
        guard let name = profiles[key]?.name, !name.isEmpty else { return id }
        return "\(name) · \(id)"
    }

    func saveProfile(_ peer: Peer, profile: DeviceProfile) async -> Bool {
        guard session == nil, peers.contains(peer), profile.valid else { return false }
        return await edit { try await store.setProfile(peer.key, profile: profile) }
    }

    func clearHistory() async {
        guard session == nil else { return }
        _ = await edit { try await store.clearHistory() }
    }

    func setPaused(_ value: Bool) async {
        _ = await edit(disconnect: value && session?.hosting == true) { try await store.pauseHosting(value) }
    }

    func revoke(_ key: Data) async {
        _ = await edit(disconnect: session?.hosting == true && session?.remoteKey == key) { try await store.revoke(key) }
    }

    func remove(_ peer: Peer) async {
        closeViewers(for: peer.key)
        _ = await edit(disconnect: session?.remoteKey == peer.key) { try await store.remove(peer.key) }
    }

    private func edit(disconnect: Bool = false, _ operation: () async throws -> Void) async -> Bool {
        guard !changing else { return false }
        changing = true
        standby.stop()
        if disconnect { dismiss() }
        defer { changing = false; refreshHosting() }
        do {
            try await operation()
            try apply(await store.load())
            notice = nil
            return true
        } catch {
            paused = true
            notice = "更改未能保存，本次运行已暂停无人值守。请检查本机存储或访问密钥并重试。"
            return false
        }
    }
}

extension ReachError {
    var message: String {
        switch self {
        case .invalid: "连接信息无效，请检查设备 ID、配对码和应用版本。"
        case .expired: "配对码已过期，请在 Mac 上重新生成。"
        case .unauthorized: "设备未获授权，请使用新的配对码。"
        case .declined: "对方拒绝了本次连接。"
        case .unavailable: "请确认共享端已开启邀请或授权，并检查网络和接入地址。"
        case .closed: "连接已中断，请重新连接。"
        case .timeout: "等待超时，请检查另一台设备后重新连接。"
        case .media: "桌面传输已停止，请检查显示器、录屏权限和网络。"
        case .permission: "请在系统设置中允许屏幕录制。远程控制还需要辅助功能权限。"
        case .locked: "Mac 已锁屏。请使用已获锁屏授权的设备，选择「控制」并更新两端应用。"
        case .screenSharing: "被控 Mac 的屏幕共享服务不可用。请在「系统设置 → 通用 → 共享」开启屏幕共享并允许你的本机账户。"
        case .loginClient: "无法打开屏幕共享客户端，请重新连接。"
        case .signIn: "系统登录已结束。请确认本机账户和屏幕共享权限，再重新连接。"
        case .storage: "无法读取设备信息，请检查本机存储。"
        }
    }
}

extension DeskModel {
    static let viewerLimit = 4

    /// One independent, view-only transport per paired host. Never start a
    /// second sharing service or admit inbound requests while viewing others.
    func openViewer(_ peer: Peer) -> UUID? {
        guard let identity, watchedKey == nil, !suspended, !locked, !changing,
              session == nil, peers.contains(peer), peer.route?.valid == true else { return nil }
        if let open = viewers.first(where: { $0.value.watchedKey == peer.key }) { return open.key }
        guard viewers.count < Self.viewerLimit else {
            notice = "最多同时打开 \(Self.viewerLimit) 个仅查看窗口。请先关闭一个。"
            return nil
        }
        standby.stop()
        let viewer = DeskModel(store: store)
        viewer.watchedKey = peer.key
        viewer.identity = identity
        viewer.peers = [peer]
        viewer.profiles = profiles
        viewer.connect = connect
        viewer.recorded = { [weak self] record, hosts in
            guard let self, self.peers.contains(peer), !self.history.contains(where: { $0.id == record.id }) else { return }
            self.history = [record] + self.history.prefix(DeviceStore.historyLimit - 1)
            self.connectedHosts = hosts
        }
        let id = UUID()
        viewers[id] = viewer
        viewer.join(peer, secret: nil, mode: .view)
        return id
    }

    func closeViewer(_ id: UUID) {
        guard let viewer = viewers.removeValue(forKey: id) else { return }
        viewer.suspend()
        refreshHosting()
    }

    func closeViewers(for key: Data? = nil) {
        for (id, viewer) in viewers where key == nil || viewer.watchedKey == key {
            closeViewer(id)
        }
    }
}
