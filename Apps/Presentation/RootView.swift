import SwiftUI
import ReachCore

enum Page: String, CaseIterable, Identifiable {
    case home = "工作台", devices = "已配对设备", settings = "设置", guide = "使用指南"
    var id: Self { self }
    var icon: String {
        switch self {
        case .home: "rectangle.connected.to.line.below"
        case .devices: "desktopcomputer"
        case .settings: "gearshape"
        case .guide: "book"
        }
    }
}

struct RootView: View {
    let model: DeskModel
    @Binding var page: Page
    @Environment(\.scenePhase) private var scenePhase
    @State private var token = ""
    @State private var access = Access.view

    var body: some View {
        Group {
            if let session = model.session {
                SessionView(model: model, session: session).id(ObjectIdentifier(session))
            } else {
                #if os(macOS)
                NavigationSplitView {
                    List(Page.allCases, selection: $page) { item in
                        Label(item.rawValue, systemImage: item.icon).tag(item).padding(.vertical, 4)
                    }
                    .safeAreaInset(edge: .top) {
                        HStack {
                            BrandLockup()
                            Spacer()
                        }
                        .padding(.horizontal, 14).padding(.vertical, 14)
                    }
                    .safeAreaInset(edge: .bottom) {
                        Label(model.standbyTitle, systemImage: model.ready.isEmpty ? "lock.shield" : "checkmark.shield.fill")
                            .font(.callout).foregroundStyle(model.ready.isEmpty ? Color.secondary : .teal)
                            .padding()
                    }
                    .navigationSplitViewColumnWidth(min: 160, ideal: 194, max: 240)
                } detail: {
                    content(page).navigationTitle(page.rawValue)
                }
                #else
                TabView(selection: $page) {
                    ForEach(Page.allCases) { item in
                        NavigationStack { content(item).navigationTitle(item.rawValue) }
                            .tabItem { Label(item.rawValue, systemImage: item.icon) }.tag(item)
                    }
                }
                #endif
            }
        }
        .tint(.reach)
        #if os(iOS)
        .task { if model.identity == nil { await model.load() } }
        #endif
        .onChange(of: model.session?.phase) { _, phase in
            if phase == nil { access = .view; page = .home }
        }
        .onChange(of: scenePhase) { _, phase in
            #if os(iOS)
            if phase == .background { model.dismiss() }
            #endif
        }
    }

    @ViewBuilder
    private func content(_ selected: Page) -> some View {
        PageContent {
            if let notice = model.notice {
                HStack {
                    Label(notice, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Spacer()
                    Button("知道了") { model.notice = nil }
                }
            }
            switch selected {
            case .home:
                Banner(deviceID: model.deviceID)
                #if os(macOS)
                if !model.grants.isEmpty {
                    StandbyPanel(model: model) { page = .devices }
                }
                #endif
                if model.peers.contains(where: { $0.route != nil }) {
                    DevicesPanel(model: model, token: token, compact: true) { page = .devices }
                }
                JoinPanel(model: model, mode: $access)
                #if os(macOS)
                SharePanel(model: model, token: token)
                #endif
            case .devices:
                DevicesPanel(model: model, token: token)
                if !model.history.isEmpty { HistoryPanel(model: model) }
            case .settings:
                #if os(macOS)
                ConnectionSettings(model: model, token: $token)
                #endif
                RecoverySettings(model: model).disabled(!model.viewers.isEmpty)
            case .guide: Guide()
            }
        }
    }
}

let defaultCoordinator: String = {
    let server = Bundle.main.object(forInfoDictionaryKey: "FoldreachCoordinator") as? String ?? ""
    return Route.mesh(server).valid ? server.lowercased() : ""
}()

struct JoinPanel: View {
    let model: DeskModel
    @Binding var mode: Access
    @State private var code = ""
    @State private var scanning = false
    @AppStorage("viewerCoordinator") private var viewerServer = ""
    @AppStorage("coordinator") private var hostServer = defaultCoordinator
    @State private var overrideServer: String?

    private var deviceID: String? { Peer.normalizedID(code) }

    private var coordinator: String {
        if let overrideServer { return overrideServer }
        if let deviceID, case .mesh(let saved) = model.peers.first(where: { $0.id == deviceID })?.route {
            return saved
        }
        return viewerServer.isEmpty ? hostServer : viewerServer
    }

    private var candidate: Invite? { try? Invite.parse(code) }

    var body: some View {
        Panel {
            Heading(symbol: "arrow.up.right.square", title: "连接远程桌面", detail: "输入 10 位设备 ID 或粘贴配对码。首次跨网连接前，请让共享端开启 ID 邀请。")
            #if os(iOS)
            if PairingScanner.available {
                Button { scanning = true } label: {
                    Label("扫描配对码", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryStyle())
                .sheet(isPresented: $scanning) {
                    NavigationStack {
                        PairingScanner { result in
                            scanning = false
                            if let result { code = result }
                            else { model.notice = "无法扫描，请检查相机权限或粘贴配对码。" }
                        }
                        .navigationTitle("扫描配对码").navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("取消") { scanning = false } }
                    }
                }
            }
            #endif
            HStack {
                SecureField("设备 ID 或配对码", text: $code).textFieldStyle(.plain).privacySensitive()
                    .onSubmit(connect)
                    .onChange(of: code) { _, value in
                        overrideServer = nil
                        if value.utf8.count > 2048 {
                            code = ""
                            model.notice = ReachError.invalid.message
                        }
                    }
                if !code.isEmpty {
                    Button { code = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("清除设备 ID 或配对码")
                }
                #if os(macOS)
                Button("粘贴") { code = NSPasteboard.general.string(forType: .string) ?? "" }
                #else
                PasteButton(payloadType: String.self) { values in code = values.first ?? "" }
                #endif
            }
            .padding(.horizontal, 12).frame(minHeight: 44)
            .background(Color.canvas, in: RoundedRectangle(cornerRadius: 10))
            if let deviceID {
                Text("设备 ID · \(deviceID)").font(.system(.body, design: .monospaced))
                TextField("协调服务域名", text: Binding(get: { coordinator }, set: { overrideServer = $0 }))
                    .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never).keyboardType(.URL)
                    #endif
                    .onSubmit(connect)
                Text("请与共享端使用相同的协调服务。").font(.callout).foregroundStyle(.secondary)
            } else if let candidate {
                Text("\(candidate.route.label) · \(candidate.route.address)").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                AccessPicker(mode: $mode)
                Spacer(minLength: 8)
                Button("连接", action: connect).buttonStyle(PrimaryStyle())
                    .disabled(model.identity == nil || code.isEmpty)
            }
        }
    }

    private func connect() {
        guard !code.isEmpty else { return }
        if let deviceID {
            let address = coordinator.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            model.joinByID(deviceID, server: address, mode: mode)
            if model.session != nil {
                if overrideServer != nil && Route.mesh(address).valid { viewerServer = address }
                code = ""
            }
            return
        }
        do {
            let invitation = try Invite.parse(code)
            code = ""
            model.join(Peer(key: invitation.host, route: invitation.route), secret: invitation.secret, mode: mode)
        } catch { model.notice = (error as? ReachError ?? .invalid).message }
    }
}

struct AccessPicker: View {
    @Binding var mode: Access
    var body: some View {
        Picker("访问方式", selection: $mode) {
            Text("仅查看").tag(Access.view)
            Text("请求控制").tag(Access.control)
        }
        .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 220, alignment: .leading)
    }
}

struct Guide: View {
    var body: some View {
        Panel {
            Heading(symbol: "display", title: "在共享端开启邀请",
                    detail: "局域网可生成配对码。跨网请配置协调服务，勾选「允许通过设备 ID 连接」并开启邀请。")
            Divider()
            Heading(symbol: "qrcode", title: "在另一台设备上连接",
                    detail: "输入共享端设备 ID 和相同的协调服务域名，也可扫码或粘贴配对码。选择「仅查看」或「请求控制」。")
            Divider()
            Heading(symbol: "checkmark.shield", title: "核对校验码",
                    detail: "首次配对时，双方当面或通过电话核对 8 位校验码。共享端确认后会共享整个主显示器，包括通知。")
            Divider()
            Heading(symbol: "checkmark.shield.fill", title: "按设备授权无人值守",
                    detail: "配对不会自动授权。共享端可在首次确认时或「已配对设备」中单独允许无人值守查看或控制。断网重连时会重新验证身份和权限，可随时取消。")
            #if os(macOS)
            Divider()
            Heading(symbol: "arrow.left.arrow.right", title: "交换控制方向",
                    detail: "两台电脑只需配对一次。请对方在「已配对设备」里授权本机，再在本机为对方添加连接地址。")
            Divider()
            Heading(symbol: "macwindow.on.rectangle", title: "同时查看多台设备",
                    detail: "从「已配对设备」为不同电脑打开独立的仅查看窗口，最多四个。查看期间暂停本机接入，全部关闭后恢复等待。")
            Divider()
            Heading(symbol: "person.badge.shield.checkmark", title: "跨网集中管理",
                    detail: "可在跨网授权中单独启用。管理员只能限制已有授权。策略不可用时，受管理的设备无法接入，已建立的连接在复核失败后结束。")
            #endif
            Divider()
            Heading(symbol: "power", title: "让 Mac 保持可用",
                    detail: "让 Mac 保持唤醒并登录，Foldreach 可只留在菜单栏。锁屏会结束当前连接，睡眠或退出期间不可接入。")
            Divider()
            Heading(symbol: "lock.desktopcomputer", title: "锁屏后重新连接",
                    detail: "在被控 Mac 为指定本机账户打开系统「屏幕共享」，为这台控制端开启「允许锁屏连接」。锁屏后点「控制」，按提示输入该 Mac 的本机用户名和密码。首次开机登录前不可用。")
            Divider()
            Heading(symbol: "hand.tap", title: "操作远程桌面",
                    detail: "Mac 点击画面后可用键鼠。手机轻点左击、长按右击、单指拖动、双指滚动。系统快捷键可能由本机处理。")
            Divider()
            Heading(symbol: "slider.horizontal.3", title: "调整画质和声音",
                    detail: "两端都支持时，可在远程桌面切换画质。收听系统声音和切换显示器还需要共享端分别允许，并授予控制权限。锁屏登录会话不提供这些功能。")
            Divider()
            Heading(symbol: "doc.on.doc", title: "发送文件或文字",
                    detail: "在允许控制的普通桌面中选择「传输」。每次接收都要确认，校验完成后再手动保存或复制。不会自动同步剪贴板。")
            Divider()
            Heading(symbol: "externaldrive.badge.checkmark", title: "备份设备身份",
                    detail: "在「设置」中用独立口令创建本机备份，或导出到安全位置。恢复后需重新授权访问。迁移到新设备后请停用原设备。")
            Divider()
            Heading(symbol: "stop.circle", title: "随时结束",
                    detail: "点击「停止共享」只结束本次连接。要阻止再次接入，请在 Mac 菜单栏暂停无人值守，或在「已配对设备」中撤销授权。手机切到后台会断开。")
        }
    }
}
