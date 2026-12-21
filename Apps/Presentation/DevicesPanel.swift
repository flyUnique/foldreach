import SwiftUI
import ReachCore
import ReachMesh
#if os(macOS)
import AppKit
#endif

struct DevicesPanel: View {
    let model: DeskModel
    let token: String
    var compact = false
    var showAll: (() -> Void)?
    @State private var removing: Peer?
    @State private var editing: Peer?
    @State private var renaming: Peer?
    @State private var query = ""
    @State private var selectedGroup = ""
    @State private var routing: Peer?
    @State private var nearby: Set<Data>?
    @State private var online = [Data: Bool]()
    #if os(macOS)
    @State private var rdpHosts = [RDPDiscoveredHost]()
    @State private var rdpScanning = false
    @State private var rdpScanNonce = 0
    #endif
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize

    private var candidates: [Peer] {
        compact ? Array(model.peers.lazy.filter { $0.route != nil }.prefix(3)) : model.peers
    }

    private var groups: [String] { Set(model.profiles.values.map(\.group).filter { !$0.isEmpty }).sorted() }

    private var devices: [Peer] {
        guard !compact else { return candidates }
        return candidates.filter { peer in
            let profile = model.profiles[peer.key]
            let matchesGroup = selectedGroup.isEmpty || profile?.group == selectedGroup
            return matchesGroup && (query.isEmpty || [model.label(for: peer.key), peer.route?.address ?? "",
                                                       profile?.group ?? ""].contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }

    var body: some View {
        Panel {
            if let showAll {
                HStack {
                    Label("快速连接", systemImage: "desktopcomputer")
                        .font(.title3.weight(.semibold))
                    Spacer()
                    Button("全部设备", action: showAll).font(.callout)
                        .buttonStyle(.borderless)
                }
            } else {
                Heading(symbol: "desktopcomputer", title: "已配对设备",
                        detail: "已授权的设备在线时可以直接连接。")
            }
            if !compact && !candidates.isEmpty {
                TextField("搜索备注、分组、编号或地址", text: $query)
                    .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                if !groups.isEmpty {
                    Picker("分组", selection: $selectedGroup) {
                        Text("全部设备").tag("")
                        ForEach(groups, id: \.self) { Text($0).tag($0) }
                    }.onChange(of: groups) { _, values in
                        if !values.contains(selectedGroup) { selectedGroup = "" }
                    }
                }
            }
            #if os(macOS)
            if !compact {
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("局域网 Windows", systemImage: "network")
                            .font(.headline)
                        Spacer()
                        Button(rdpScanning ? "扫描中…" : "重新扫描") { rdpScanNonce += 1 }
                            .disabled(rdpScanning)
                    }
                    Text("扫描本机私有网段的 TCP 3389（最大覆盖 /16），仅识别返回 RDP X.224 响应的设备。不会保存设备或读取账户密码。")
                        .font(.callout).foregroundStyle(.secondary)
                    if rdpHosts.isEmpty {
                        Text(rdpScanning ? "正在查找 Windows RDP 设备…" : "未发现 Windows RDP 设备。")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        ForEach(rdpHosts) { host in
                            HStack(spacing: 12) {
                                Label("Windows RDP", systemImage: "desktopcomputer")
                                Text("\(host.host):\(host.port)")
                                    .font(.system(.callout, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("连接") { openWindowsRDP(host) }
                                    .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                }
            }
            #endif
            if devices.isEmpty && !candidates.isEmpty {
                Button("没有匹配的设备，清除筛选") { query = ""; selectedGroup = "" }
            } else if devices.isEmpty {
                ContentUnavailableView("还没有已配对设备", systemImage: "laptopcomputer.and.iphone",
                                       description: Text("首次连接成功后，设备会显示在这里。"))
            }
            ForEach(devices, id: \.key) { peer in
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    if let profile = model.profiles[peer.key] {
                        if !profile.name.isEmpty { Text(profile.name).font(.headline) }
                        if !profile.group.isEmpty { Label(profile.group, systemImage: "folder").font(.caption) }
                    }
                    HStack {
                        Text(peer.id).font(.system(.headline, design: .monospaced)).lineLimit(1)
                            .minimumScaleFactor(0.85).layoutPriority(1)
                        #if os(macOS)
                        if peer.route == nil { Text("控制端").font(.callout).foregroundStyle(.secondary) }
                        #endif
                        if !typeSize.isAccessibilitySize, let route = peer.route { presence(peer.key, route: route) }
                        Spacer()
                        if !compact {
                            Button(role: .destructive) { removing = peer } label: {
                                Image(systemName: "trash").padding(5)
                            }.accessibilityLabel("移除设备 \(peer.id)")
                        }
                    }
                    if let route = peer.route {
                        if typeSize.isAccessibilitySize { presence(peer.key, route: route) }
                        Text("\(route.label) · \(route.address)").foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            #if os(macOS)
                            Button("独立窗口查看") {
                                if let id = model.openViewer(peer) { openWindow(id: "viewer", value: id) }
                            }.controlSize(.large)
                            #endif
                            Button("仅查看") { model.join(peer, secret: nil, mode: .view) }
                                .buttonStyle(.bordered).controlSize(.large)
                            Button("控制") { model.join(peer, secret: nil, mode: .control) }
                                .buttonStyle(PrimaryStyle())
                            #if os(macOS)
                            if case .lan = route {
                                Button("Apple 屏幕共享") { openScreenSharing(route) }
                                    .buttonStyle(.bordered).controlSize(.large)
                                Button("Windows RDP") { openWindowsRDP(route) }
                                    .buttonStyle(.bordered).controlSize(.large)
                            }
                            #endif
                        }
                        .disabled(model.changing)
                    }
                    #if os(macOS)
                    if case .lan = peer.route, let address = model.profiles[peer.key]?.mac,
                       let packet = try? WakePacket(address) {
                        Button("发送局域网唤醒请求") {
                            do {
                                try Mesh.wake(peer, packet: packet)
                                model.notice = "唤醒请求已发送，请稍后尝试连接。"
                            } catch { model.notice = "无法发送。请检查双方是否处于同一可用局域网。" }
                        }.buttonStyle(.borderless)
                    }
                    if !compact {
                        if let grant = model.grants[peer.key] {
                            Label("无人值守 · \(grant.access.title) · \(grant.route.label) · \(status(for: peer.key))",
                                  systemImage: "checkmark.shield").foregroundStyle(.secondary)
                            if grant.isManaged {
                                Label("受集中管理限制", systemImage: "building.2")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            if grant.allowsDisplay || grant.allowsAudio {
                                Text([grant.allowsDisplay ? "切换显示器" : nil, grant.allowsAudio ? "系统声音" : nil]
                                    .compactMap { $0 }.joined(separator: " · "))
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            if grant.allowsLogin {
                                Label("已允许锁屏连接", systemImage: "lock.desktopcomputer")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            HStack {
                                Button("管理授权") { editing = peer }
                                Button("撤销授权", role: .destructive) { Task { await model.revoke(peer.key) } }
                            }.disabled(model.changing)
                        } else {
                            Button("允许此设备无人值守访问…") { editing = peer }
                                .disabled(model.changing)
                        }
                    }
                    #endif
                    if !compact {
                        Button("备注与分组…") { renaming = peer }
                            .buttonStyle(.borderless).disabled(model.changing)
                        Button(peer.route == nil ? "添加连接地址…" : "更改连接地址…") { routing = peer }
                            .buttonStyle(.borderless).disabled(model.changing)
                    }
                }
            }
            if !compact && devices.contains(where: { $0.route != nil }) {
                Text("在线状态仅作提示。主机若只允许查看，点击「控制」也只能看到画面。")
                    .foregroundStyle(.secondary).font(.callout)
            }
        }
        #if os(macOS)
        .sheet(item: $editing) { peer in
            GrantEditor(model: model, peer: peer, token: token)
        }
        #endif
        .sheet(item: $renaming) { peer in
            ProfileEditor(model: model, peer: peer)
        }
        .sheet(item: $routing) { peer in
            RouteEditor(model: model, peer: peer)
        }
        .confirmationDialog("从本机移除设备？", isPresented: Binding(get: { removing != nil }, set: {
            if !$0 { removing = nil }
        }), titleVisibility: .visible, presenting: removing) { peer in
            Button("移除 \(peer.id)", role: .destructive) { Task { await model.remove(peer) } }
        } message: { _ in Text("本机会撤销该设备的无人值守授权并移除配对记录。") }
        .task(id: phase == .active ? candidates : []) {
            nearby = nil
            online.removeAll()
            guard phase == .active, let identity = model.identity else { return }
            let local = candidates.filter { if case .lan = $0.route { true } else { false } }
            let remote = candidates.filter { if case .mesh = $0.route { true } else { false } }
            async let neighbors: Void = watchLocal(Set(local.map(\.key)))
            await watchRemote(remote, identity: identity)
            await neighbors
        }
        #if os(macOS)
        .task(id: phase == .active ? rdpScanNonce : -1) {
            guard phase == .active, !compact else { return }
            await scanRDPHosts()
        }
        #endif
    }

    #if os(macOS)
    private func status(for key: Data) -> String {
        if model.paused { return "已暂停" }
        if model.ready.contains(key) {
            if model.grants[key]?.access == .control && model.permission != .control { return "当前仅查看" }
            return "可接入"
        }
        if model.retrying.contains(key) { return "正在重试" }
        if model.permission == nil { return "缺少权限" }
        return "等待网络"
    }
    #endif

    @ViewBuilder
    private func presence(_ key: Data, route: Route) -> some View {
        let state: Bool? = switch route {
        case .lan: nearby?.contains(key)
        case .mesh: online[key]
        }
        if let state {
            Label(state ? "在线" : "未发现", systemImage: "circle.fill")
                .labelStyle(.titleAndIcon).font(.caption).foregroundStyle(state ? Color.teal : .secondary)
                .padding(.vertical, 4).padding(.horizontal, 8)
                .background((state ? Color.teal : .secondary).opacity(0.09), in: Capsule())
        } else {
            Text("状态未知").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func watchLocal(_ keys: Set<Data>) async {
        for await matches in Mesh.nearby(keys) {
            guard !Task.isCancelled else { return }
            nearby = matches
        }
    }

    private func watchRemote(_ peers: [Peer], identity: Identity) async {
        guard !peers.isEmpty else { return }
        while !Task.isCancelled {
            await withTaskGroup(of: (Data, Bool?).self) { group in
                for (index, peer) in peers.enumerated() {
                    guard !Task.isCancelled else { return }
                    if index >= 4, let (key, result) = await group.next() { online[key] = result }
                    group.addTask { (peer.key, try? await Mesh.available(identity: identity, peer: peer)) }
                }
                for await (key, result) in group where !Task.isCancelled { online[key] = result }
            }
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
        }
    }

    #if os(macOS)
    private func openScreenSharing(_ route: Route) {
        guard case .lan(let address) = route,
              let endpoint = try? NativeRemoteEndpoint(kind: .screenSharing, host: address),
              let url = URL(string: endpoint.vncURI) else {
            model.notice = "Apple 屏幕共享只支持局域网地址。"
            return
        }
        if !NSWorkspace.shared.open(url) {
            model.notice = "无法打开 Apple 屏幕共享，请检查系统共享设置。"
        }
    }

    private func openWindowsRDP(_ route: Route) {
        guard case .lan(let address) = route,
              let endpoint = try? NativeRemoteEndpoint(kind: .rdp, host: address) else {
            model.notice = "Windows RDP 只支持局域网地址。"
            return
        }
        if !MacNativeProtocols.openRDP(endpoint) {
            model.notice = "无法启动 Windows RDP，请检查内置组件或系统客户端。"
        }
    }

    private func openWindowsRDP(_ host: RDPDiscoveredHost) {
        guard let endpoint = try? NativeRemoteEndpoint(kind: .rdp, host: host.host, port: host.port) else {
            model.notice = "发现的 Windows 地址无效，已忽略。"
            return
        }
        if !MacNativeProtocols.openRDP(endpoint) {
            model.notice = "无法启动 Windows RDP，请检查内置组件或系统客户端。"
        }
    }

    @MainActor
    private func scanRDPHosts() async {
        rdpScanning = true
        let targets = NetworkAddresses.rdpScanTargets()
        rdpHosts = await RDPDiscovery.scan(hosts: targets, concurrency: 256, timeout: .milliseconds(350))
        rdpScanning = false
    }
    #endif
}

#if os(macOS)
private enum MacNativeProtocols {
    private static var bundledFreeRDP: (executable: URL, app: URL)? {
        let app = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/mfreerdp.app", isDirectory: true)
        let executable = app.appendingPathComponent("Contents/MacOS/MacFreeRDP")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        return (executable, app)
    }

    private static var externalFreeRDP: URL? {
        let fixed = [
            "/opt/homebrew/bin/xfreerdp",
            "/opt/homebrew/bin/xfreerdp3",
            "/usr/local/bin/xfreerdp",
            "/usr/local/bin/xfreerdp3",
            "/opt/local/bin/xfreerdp",
            "/opt/local/bin/xfreerdp3"
        ]
        let path = ProcessInfo.processInfo.environment["PATH", default: ""]
            .split(separator: ":").map(String.init)
            .flatMap { ["\($0)/xfreerdp", "\($0)/xfreerdp3"] }
        for candidate in fixed + path where FileManager.default.isExecutableFile(atPath: candidate) {
            return URL(fileURLWithPath: candidate)
        }
        return nil
    }

    static func openRDP(_ endpoint: NativeRemoteEndpoint) -> Bool {
        if let bundled = bundledFreeRDP,
           launchFreeRDP(bundled.executable, workingDirectory: bundled.app, endpoint: endpoint) {
            return true
        }
        // Launch Services can know about an RDP handler even when the app is
        // installed outside the common bundle paths. Try the URI directly so
        // Xcode development builds keep the same fallback as release builds.
        if let url = URL(string: endpoint.rdpURI), NSWorkspace.shared.open(url) {
            return true
        }
        guard let freeRDP = externalFreeRDP else { return false }
        return launchFreeRDP(freeRDP, workingDirectory: nil, endpoint: endpoint)
    }

    private static func launchFreeRDP(_ executable: URL, workingDirectory: URL?, endpoint: NativeRemoteEndpoint) -> Bool {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["/v:\(endpoint.host):\(endpoint.port)"]
        process.currentDirectoryURL = workingDirectory
        do {
            try process.run()
            return true
        } catch {
            return false
        }
    }
}
#endif

private struct RouteEditor: View {
    let model: DeskModel
    let peer: Peer
    @State private var address = ""
    @State private var remote = false
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    private var route: Route {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        return remote ? .mesh(value) : .lan(value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Heading(symbol: "network", title: "连接地址",
                    detail: peer.route == nil
                        ? "复用与 \(peer.id) 的已有配对。对方仍需单独授权本机访问。"
                        : "仅更改连接 \(peer.id) 的方式。设备身份和已授予的权限保持不变。")
            Picker("接入方式", selection: $remote) {
                Text("局域网").tag(false)
                Text("跨网").tag(true)
            }.pickerStyle(.segmented)
            TextField(remote ? "协调服务域名" : "局域网 IPv4 地址", text: $address)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .keyboardType(remote ? .URL : .decimalPad)
                #endif
            Text(remote ? "填写共享端选用的协调服务域名，无需访问密钥。" : "请填写共享端的监听地址。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if failed { Text("未能保存，请检查存储并重试。").foregroundStyle(.orange) }
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("保存") {
                    Task {
                        if await model.changeRoute(peer, to: route) { dismiss() }
                        else { failed = true }
                    }
                }.buttonStyle(PrimaryStyle()).disabled(!route.valid || model.changing || route == peer.route)
            }
        }
        #if os(macOS)
        .frame(width: 380)
        #else
        .presentationDetents([.medium, .large])
        #endif
        .padding(24)
        .onAppear {
            if case .mesh = peer.route { remote = true }
            address = peer.route?.address ?? ""
        }
    }
}
