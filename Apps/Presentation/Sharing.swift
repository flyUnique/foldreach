#if os(macOS)
import SwiftUI
import ReachCore

struct SharePanel: View {
    let model: DeskModel
    let token: String
    @AppStorage("coordinator") private var server = defaultCoordinator
    @State private var remote = false
    @State private var knownOnly = false
    @State private var byID = false
    private var allowsDeviceID: Bool { remote && !knownOnly && byID }
    @State private var addresses: [String] = []
    @State private var address = ""

    private var route: Route { remote ? .mesh(server) : .lan(address) }
    private var configured: Bool { route.valid && (!remote || !token.isEmpty) }

    var body: some View {
        Panel {
            Heading(symbol: "rectangle.on.rectangle", title: "共享这台 Mac",
                    detail: knownOnly ? "临时开放 5 分钟，仅接受已配对设备的手动请求。" : "配对码 5 分钟内有效。首次确认时可为这台设备开启无人值守。", color: .teal)
            HStack {
                Picker("接入方式", selection: $remote) {
                    Text("局域网").tag(false)
                    Text("跨网").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 220, alignment: .leading)
                Spacer()
                Button(knownOnly ? "开启接入" : allowsDeviceID ? "开启邀请" : "生成配对码") {
                    model.host(desktop: MacDesktop(), route: route, token: remote ? token : "",
                               knownOnly: knownOnly, allowsDeviceID: allowsDeviceID)
                }
                .buttonStyle(PrimaryStyle()).disabled(!configured || model.identity == nil || !model.viewers.isEmpty)
            }
            if remote && !knownOnly {
                Toggle("允许通过设备 ID 连接", isOn: $byID)
                if byID {
                    Text("5 分钟内，知道本机 ID 的人可发起请求。请与对方核对校验码后再批准。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if !model.viewers.isEmpty {
                Button("关闭全部仅查看窗口以恢复共享") { model.closeViewers() }
            }
            HStack {
                if remote {
                    Text(configured ? "协调服务 · \(server)" : "请在「设置」中填写协调服务和访问密钥。")
                } else {
                    if addresses.count > 1 {
                        Picker("监听地址", selection: $address) {
                            ForEach(addresses, id: \.self) { Text($0) }
                        }.fixedSize()
                    } else {
                        Text(address.isEmpty ? "未找到可用的私有 IPv4 地址。" : "监听地址 · \(address)")
                    }
                    Button(action: refresh) { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain).accessibilityLabel("刷新网络地址")
                }
                if !model.peers.isEmpty {
                    Spacer()
                    Toggle("仅限已配对设备", isOn: $knownOnly)
                }
            }.foregroundStyle(.secondary).font(.callout)
        }
        .onAppear(perform: refresh)
    }

    private func refresh() {
        addresses = NetworkAddresses.available()
        if !addresses.contains(address) { address = addresses.first ?? "" }
    }
}

struct ConnectionSettings: View {
    let model: DeskModel
    @Binding var token: String
    @AppStorage("coordinator") private var server = defaultCoordinator
    @State private var address = ""
    @AppStorage(MacRuntime.keepAwakeKey) private var keepAwake = false
    @State private var secret = ""
    @State private var saved = false
    @State private var saving = false

    var body: some View {
        Panel {
            Heading(symbol: "network", title: "跨网接入",
                    detail: "跨网共享使用 TLS 端口 46173。访问密钥只留在本次运行中，无人值守会为每台设备单独保存登记凭据。")
            TextField("协调服务域名，例如 desk.example.org", text: $address)
                .onChange(of: address) { old, new in
                    if old == server && new != old { secret = "" }
                    saved = false
                }
            SecureField("访问密钥", text: $secret).onChange(of: secret) { _, _ in saved = false }
            HStack {
                Button("保存") {
                    saving = true
                    let name = address, key = secret
                    Task {
                        defer { saving = false }
                        guard await model.renew(server: name, token: key) else { return }
                        server = name
                        token = key
                        saved = true
                    }
                }
                .disabled(!Route.mesh(address).valid || !(32...128).contains(secret.utf8.count) || !secret.utf8.allSatisfy({ $0 < 128 }))
                .buttonStyle(PrimaryStyle())
                Button("放弃修改") { address = server; secret = token }
                if saved { Label("已保存", systemImage: "checkmark.circle").foregroundStyle(.secondary) }
            }
        }
        .disabled(saving || model.changing)
        .textFieldStyle(.roundedBorder).controlSize(.large)
        .onAppear { address = server; secret = token }
        LoginSettings()
        UpdateSettings()
        Panel {
            Heading(symbol: "lock.desktopcomputer", title: "锁屏连接",
                    detail: "先在「系统设置 → 通用 → 共享」打开「屏幕共享」，选「仅这些用户」并添加本机账户。再在「已配对设备」中为可信控制端开启「允许锁屏连接」。")
            SharingSettingsLink()
            Text("无需启用单独的 VNC 密码。系统屏幕共享会向可达本机的网络提供服务，请只允许可信用户，不要把端口映射到公网。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            Toggle("接通电源时防止自动睡眠", isOn: $keepAwake)
            Text("仅在锁屏授权有效且无人值守未暂停时生效。屏幕可以熄灭，Mac 仍可手动睡眠。开启会增加耗电。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Panel {
            Heading(symbol: "lock.shield", title: "共享权限", detail: "仅查看需要屏幕录制权限。允许对方操作键鼠还需要辅助功能权限。")
            PermissionRows()
        }
    }
}

struct PermissionRows: View {
    @State private var recording = CGPreflightScreenCaptureAccess()
    @State private var input = AXIsProcessTrusted()
    var body: some View {
        HStack {
            Label("屏幕录制", systemImage: "record.circle")
            Spacer()
            if recording { Text("已允许").foregroundStyle(.secondary) }
            else {
                Button("允许屏幕录制") {
                    if !CGRequestScreenCaptureAccess() { settings("ScreenCapture") }
                    refresh()
                }
            }
        }
        HStack {
            Label("辅助功能", systemImage: "keyboard")
            Spacer()
            if input { Text("已允许").foregroundStyle(.secondary) }
            else { Button("打开辅助功能设置") { settings("Accessibility") } }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        if !recording {
            Text("修改权限后可能需要重新打开 Foldreach。").foregroundStyle(.secondary)
        }
    }

    private func refresh() {
        recording = CGPreflightScreenCaptureAccess()
        input = AXIsProcessTrusted()
    }

    private func settings(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + anchor) {
            NSWorkspace.shared.open(url)
        }
    }
}
#endif
