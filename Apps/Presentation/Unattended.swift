#if os(macOS)
import SwiftUI
import ServiceManagement
import ReachCore
import ReachMesh

extension DeskModel {
    var standbyTitle: String {
        if !viewers.isEmpty { return "正在查看 \(viewers.count) 台设备" }
        if grants.isEmpty { return "未在共享" }
        if paused { return "无人值守已暂停" }
        if suspended { return "系统已挂起" }
        if changing { return "正在更新授权" }
        if session?.phase == .login { return "正在进行系统登录" }
        if locked { return ready.isEmpty ? "锁屏接入已关闭" : "锁屏接入可用" }
        if session != nil && session?.phase != .ended { return "正在连接" }
        if permission == nil { return "需要录屏权限" }
        if ready.count == grants.count { return "无人值守在线" }
        if !ready.isEmpty { return "部分设备可接入" }
        if !retrying.isEmpty { return "正在重新连接" }
        return "等待网络就绪"
    }

    var standbyDetail: String {
        if !viewers.isEmpty { return "查看其他桌面期间暂停本机接入。关闭全部查看窗口后自动恢复。" }
        if paused { return "所有无人值守授权均已暂停。恢复后已授权的设备可直接连接。" }
        if suspended { return "回到已登录且解锁的桌面后会自动恢复。" }
        if locked { return "只有单独获得锁屏授权的设备才能发起系统登录。" }
        if permission == nil { return "请在设置中允许屏幕录制，远程控制还需辅助功能权限。" }
        var detail = "已授权 \(grants.count) 台设备，\(ready.count) 台可直接接入。"
        if permission == .view && grants.values.contains(where: { $0.access == .control }) {
            detail += "辅助功能未授权，目前仅可查看。"
        } else if !retrying.isEmpty {
            detail += "正在重试，请检查网络、协调服务版本和访问密钥。"
        } else if ready.count < grants.count {
            detail += "请检查已选网络接口或调整设备授权。"
        } else {
            detail += "关闭窗口后仍在菜单栏等待连接。"
        }
        return detail
    }
}

struct StandbyPanel: View {
    let model: DeskModel
    var manage: () -> Void

    var body: some View {
        Panel {
            Heading(symbol: model.ready.isEmpty ? "pause.circle" : "checkmark.shield.fill",
                    title: model.standbyTitle, detail: model.standbyDetail,
                    color: model.ready.isEmpty ? .orange : .teal)
            if model.grants.values.contains(where: { $0.allowsLogin }) {
                Label("已允许锁屏连接，登录时仍需 macOS 验证。", systemImage: "lock.desktopcomputer")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button(model.paused ? "恢复无人值守" : "暂停无人值守") {
                    Task { await model.setPaused(!model.paused) }
                }.controlSize(.large).disabled(model.changing)
                Button("管理授权", action: manage).buttonStyle(.link)
            }
        }
    }
}

struct GrantEditor: View {
    let model: DeskModel
    let peer: Peer
    let token: String
    @Environment(\.dismiss) private var dismiss
    @AppStorage("coordinator") private var server = ""
    @State private var access = Access.view
    @State private var allowsLogin = false
    @State private var display = false
    @State private var audio = false
    @State private var managed = false
    @State private var replacingManaged = false
    @State private var remote = false
    @State private var address = ""
    @State private var addresses: [String] = []
    @State private var service = ""
    @State private var recording = false
    @State private var control = false
    @State private var saving = false

    private var existing: HostGrant? { model.grants[peer.key] }
    private var route: Route { remote ? .mesh(service) : .lan(address) }
    private var changesManagement: Bool {
        existing?.isManaged == true && (!remote || !managed || existing?.route != route)
    }
    private var mayReuse: Bool { existing?.route == route && existing?.registration != nil }
    private var authorized: Bool { recording && (access == .view || control) }
    private var hasToken: Bool { !token.isEmpty && service == server }
    private var configured: Bool { route.valid && (!remote || hasToken || mayReuse) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Heading(symbol: "checkmark.shield", title: "无人值守访问",
                        detail: "本机在线时，设备 \(peer.id) 可以按以下权限直接访问，无需再次确认。")
                Picker("访问权限", selection: $access) {
                    Text("仅查看").tag(Access.view)
                    Text("允许控制").tag(Access.control)
                }.pickerStyle(.segmented)
                Text(access == .view ? "对方能看到整个主屏幕及通知。" : "对方可以查看整个主屏幕，并操作本机键鼠。请只授权你信任的设备。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if access == .control {
                    DesktopConsent(display: $display, audio: $audio)
                    LockAccessToggle(isOn: $allowsLogin)
                }
                Picker("接入方式", selection: $remote) {
                    Text("局域网").tag(false)
                    Text("跨网").tag(true)
                }.pickerStyle(.segmented)
                if remote {
                    ManagedConsent(enabled: $managed)
                    if case .mesh(let previous) = existing?.route,
                       previous != server, !server.isEmpty, !token.isEmpty {
                        Picker("协调服务", selection: $service) {
                            Text(previous).tag(previous)
                            Text(server).tag(server)
                        }
                    } else if !service.isEmpty {
                        Text("协调服务 · \(service)").foregroundStyle(.secondary)
                    }
                    if !configured { Text("请先在「设置」中填写协调服务和访问密钥。").foregroundStyle(.orange) }
                } else if addresses.isEmpty {
                    Text("未找到可用的局域网地址。").foregroundStyle(.orange)
                } else {
                    Picker("监听地址", selection: $address) {
                        ForEach(addresses, id: \.self) { Text($0) }
                    }
                }
                if changesManagement {
                    Toggle("确认移除原协调服务的管理限制", isOn: $replacingManaged)
                        .foregroundStyle(.orange)
                }
                Text("接入方式须与控制端保存的一致。授权会保留到你撤销它或移除设备。")
                    .font(.callout).foregroundStyle(.secondary)
                if !authorized { PermissionRows() }
                if let notice = model.notice { Text(notice).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            }
            .padding(22)
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(access == .control ? "授权无人值守控制" : "授权无人值守查看") {
                    saving = true
                    Task {
                        await model.authorize(peer, access: access, route: route, token: hasToken ? token : nil,
                                              allowsLogin: access == .control && allowsLogin, managed: remote && managed,
                                              allowsDisplay: access == .control && display,
                                              allowsAudio: access == .control && audio,
                                              replacingManaged: changesManagement && replacingManaged)
                        saving = false
                        if model.notice == nil { dismiss() }
                    }
                }.buttonStyle(PrimaryStyle()).disabled(!authorized || !configured || saving || model.changing || (changesManagement && !replacingManaged))
            }.padding(18).background(.bar)
        }
        .frame(width: 460, height: 520)
        .onChange(of: changesManagement) { _, _ in replacingManaged = false }
        .onAppear {
            addresses = NetworkAddresses.available()
            address = addresses.first ?? ""
            service = server
            if let existing {
                access = existing.access
                allowsLogin = existing.allowsLogin
                display = existing.allowsDisplay
                audio = existing.allowsAudio
                managed = existing.isManaged
                switch existing.route {
                case .lan: address = NetworkAddresses.resolve(existing) ?? address
                case .mesh(let name): remote = true; service = name
                }
            }
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func refresh() {
        recording = CGPreflightScreenCaptureAccess()
        control = AXIsProcessTrusted()
    }
}

struct LockAccessToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("允许锁屏连接", isOn: $isOn)
            if isOn {
                Text("锁屏时通过系统「屏幕共享」验证 Mac 账户密码。请仅允许指定用户，不要开启单独的 VNC 密码。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                SharingSettingsLink()
            }
        }
    }
}

struct SharingSettingsLink: View {
    private enum Check { case idle, checking, responding, unavailable }
    @State private var check = Check.idle

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                Button("打开系统共享设置…") {
                    check = .idle
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Button(check == .checking ? "检查中…" : "检查本机服务") { check = .checking }
                    .disabled(check == .checking)
            }.buttonStyle(.link)
            if check == .responding {
                Label("本机服务有响应。请确认已允许你的 Mac 账户。", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            } else if check == .unavailable {
                Label("未收到响应。请开启系统「屏幕共享」后再检查。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .task(id: check) {
            guard check == .checking else { return }
            do {
                let socket = try await ScreenSharingSocket.host()
                socket.close()
                if !Task.isCancelled { check = .responding }
            } catch {
                if !Task.isCancelled { check = .unavailable }
            }
        }
    }
}

struct LoginSettings: View {
    @State private var state = SMAppService.mainApp.status
    @State private var updating = false
    @State private var failed = false

    var body: some View {
        Panel {
            Heading(symbol: "power", title: "无人值守", detail: "在「已配对设备」中按设备授权。关闭工作台窗口后，Foldreach 仍会在菜单栏等待连接。")
            Toggle("登录时启动", isOn: Binding(get: { state == .enabled || state == .requiresApproval },
                                             set: { enabled in Task { await update(enabled) } }))
                .disabled(updating)
            HStack {
                Label(state == .enabled ? "系统已确认启用" :
                      state == .requiresApproval ? "等待系统批准" : "尚未启用",
                      systemImage: state == .enabled ? "checkmark.circle.fill" : "info.circle")
                    .foregroundStyle(state == .enabled ? Color.teal : .secondary)
                Spacer()
                Button("重新检查") { state = SMAppService.mainApp.status }
                    .buttonStyle(.link).disabled(updating)
            }
            if state == .requiresApproval || failed || state == .notFound {
                Button("在系统设置中检查登录项") { SMAppService.openSystemSettingsLoginItems() }
            }
            if failed || state == .notFound {
                Text("暂时无法更改登录项。请将应用放入「应用程序」并检查系统设置中的登录项。")
                    .foregroundStyle(.orange)
            }
            Text("睡眠、切换用户或退出时无法接入。登录时启动不会授予录屏、辅助功能或设备访问权限。")
                .foregroundStyle(.secondary).font(.callout)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state = SMAppService.mainApp.status
        }
    }

    private func update(_ enabled: Bool) async {
        guard !updating else { return }
        failed = false
        updating = true
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try await SMAppService.mainApp.unregister() }
        } catch { failed = true }
        state = SMAppService.mainApp.status
        updating = false
    }
}
#endif
