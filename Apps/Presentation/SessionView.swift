import SwiftUI
import ReachCore
import ReachRTC

struct SessionView: View {
    let model: DeskModel
    let session: Session
    @State private var copied = false
    #if os(macOS)
    @State private var recording = false
    @State private var control = false
    @State private var persistent = false
    @State private var allowsLogin = false
    @State private var display = false
    @State private var audio = false
    @State private var managed = false
    @State private var replacingManaged = false
    private var changesManagement: Bool {
        guard persistent, let existing = model.grants[session.remoteKey], existing.isManaged else { return false }
        return !managed || existing.route != model.route
    }
    #endif

    var body: some View {
        Group {
            if session.phase == .live, !session.hosting, let media = session.media {
                RemoteScreen(session: session, media: media, end: model.dismiss)
            } else if session.phase == .login && !session.hosting {
                viewerLogin
            } else {
                PageContent {
                    Panel {
                        switch session.phase {
                        case .opening:
                            if session.recovering { progress("连接中断，正在重新验证 · 第 \(max(1, session.retryAttempt)) 次") }
                            else if session.retryAttempt > 0 { progress("正在重试 · 第 \(session.retryAttempt) 次") }
                            else { progress("正在建立连接") }
                        case .waiting:
                            #if os(macOS)
                            if let invite = model.invite, let code = try? invite.encoded() {
                                invitation(invite, code: code)
                            } else {
                                Heading(symbol: "lock.shield", title: "等待已配对设备",
                                        detail: "请在另一台设备的「已配对设备」中选择本机 \(model.deviceID)。")
                                Text(session.deadline, style: .timer).monospacedDigit()
                                Button("关闭接入") { model.dismiss() }.buttonStyle(PrimaryStyle())
                                if !recording { Divider(); PermissionRows() }
                            }
                            #endif
                        case .verify, .review: verify
                        case .pending: progress(session.automatic ? "正在核验已保存的授权" : "等待对方确认")
                        case .negotiating: progress("正在连接远程桌面")
                        case .login:
                            Heading(symbol: "lock.desktopcomputer", title: "正在验证系统登录",
                                    detail: "设备 \(identifier) 正在连接本机的屏幕共享服务。")
                            loginControls
                        case .live: sharing
                        case .ended:
                            Heading(symbol: "rectangle.slash", title: "连接已结束",
                                    detail: session.failure?.message ?? "双方已断开连接。")
                            Button("返回工作台") { model.dismiss() }.buttonStyle(PrimaryStyle())
                        }
                    }
                    .frame(maxWidth: 590)
                    if let notice = model.notice { Text(notice).foregroundStyle(.secondary) }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if session.phase == .verify || session.phase == .review {
                verificationActions
            } else if session.hosting && session.phase == .live {
                HStack {
                    Button("停止共享") { model.dismiss() }.buttonStyle(PrimaryStyle(danger: true))
                    if model.grants[session.remoteKey] != nil {
                        Button("撤销授权并断开", role: .destructive) { Task { await model.revoke(session.remoteKey) } }
                    }
                }.padding(14).frame(maxWidth: .infinity).background(.bar)
            }
        }
        #if os(macOS)
        .onChange(of: changesManagement) { _, _ in replacingManaged = false }
        .onAppear(perform: permissions)
        .onChange(of: session.phase) { old, new in
            if !session.hosting, old == .login, new == .negotiating {
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in permissions() }
        #endif
    }

    @ViewBuilder
    private var viewerLogin: some View {
        #if os(iOS)
        if let login = session.loginEndpoint as? MobileLogin {
            MobileLoginView(viewer: login.viewer, identifier: identifier,
                            deadline: session.deadline, cancel: model.dismiss)
        } else {
            PageContent { Panel { progress("正在连接 Mac 屏幕共享") } }
        }
        #else
        PageContent {
            Panel {
                Heading(symbol: "lock.desktopcomputer", title: "远程 Mac 已锁屏",
                        detail: "已配对设备 · \(identifier)")
                Text("在系统「屏幕共享」中选择标准连接，使用被控 Mac 的本机账户登录。如有提示，请共享现有显示器。")
                Text("连接地址为临时本机端口。请勿保存密码。解锁后将自动返回 Foldreach。")
                    .font(.callout).foregroundStyle(.secondary)
                loginControls
            }.frame(maxWidth: 590)
        }
        #endif
    }

    private var loginControls: some View {
        HStack {
            Button(session.hosting ? "停止共享" : "取消登录", role: .destructive) { model.dismiss() }
            Spacer()
            Text(session.deadline, style: .timer).monospacedDigit()
        }
    }

    private var identifier: String { model.label(for: session.remoteKey) }

    private func progress(_ title: String) -> some View {
        HStack(spacing: 14) {
            ProgressView().controlSize(.small)
            Text(title).font(.title3.bold())
            Spacer()
            Button("取消") { model.dismiss() }
        }
    }

    private var verify: some View {
        Group {
            Heading(symbol: "checkmark.shield", title: "核对校验码",
                    detail: "设备 \(identifier) · \(session.requested.title) · \(model.route?.label ?? "")")
            Text(session.code).font(.system(size: 34, weight: .bold, design: .monospaced))
                .tracking(5).frame(maxWidth: .infinity).padding(.vertical, 22)
                .background(Color.canvas, in: RoundedRectangle(cornerRadius: 14))
            Text("请与对方核对这 8 位校验码。配对成功后，已授权的设备可以直接连接。")
                .fixedSize(horizontal: false, vertical: true)
            if session.hosting {
                #if os(macOS)
                if !recording || (session.requested == .control && !control) { PermissionRows() }
                if session.phase == .review {
                    Text("将共享整个主屏幕，包括通知。允许控制后，对方可以操作本机键鼠。")
                        .foregroundStyle(.secondary)
                    if session.requested == .control {
                        DesktopConsent(display: $display, audio: $audio)
                    }
                    Toggle("允许这台设备无人值守访问", isOn: $persistent)
                    if persistent, case .mesh = model.route {
                        ManagedConsent(enabled: $managed)
                            .onAppear { if model.grants[session.remoteKey]?.isManaged == true { managed = true } }
                    }
                    if changesManagement {
                        Toggle("确认移除原协调服务的管理限制", isOn: $replacingManaged).foregroundStyle(.orange)
                    }
                    if persistent && session.requested == .control {
                        LockAccessToggle(isOn: $allowsLogin)
                    }
                    Text(persistent
                         ? "本次选择的权限将一直保留。Mac 在线时，这台设备无需再次确认即可访问。锁屏登录仅对允许控制且已勾选锁屏授权的设备开放。可在「已配对设备」中撤销。"
                         : "仅批准本次请求，不改变已有的无人值守授权。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else { Text("等待对方核对校验码…").foregroundStyle(.secondary) }
                #endif
            }
        }
    }

    private var verificationActions: some View {
        VStack(spacing: 12) {
            if session.hosting {
                #if os(macOS)
                if session.phase == .review {
                    HStack(spacing: 12) {
                        Button("仅允许查看") {
                            session.confirm(.view, persist: persistent, managed: managed,
                                            replacingManaged: changesManagement && replacingManaged)
                        }.buttonStyle(PrimaryStyle()).disabled(!recording)
                        if session.requested == .control {
                            Button("允许控制") {
                                session.confirm(.control, persist: persistent, allowsLogin: allowsLogin,
                                                managed: managed, display: display, audio: audio,
                                                replacingManaged: changesManagement && replacingManaged)
                            }.controlSize(.large).disabled(!recording || !control)
                        }
                    }.disabled(changesManagement && !replacingManaged)
                }
                #endif
            } else {
                Button("一致，确认连接") { session.confirm(session.requested) }.buttonStyle(PrimaryStyle())
            }
            HStack {
                Button("拒绝", role: .destructive) { session.decline() }
                Spacer()
                Text(session.deadline, style: .timer).monospacedDigit().foregroundStyle(.secondary)
            }.frame(maxWidth: 540)
        }.padding(14).frame(maxWidth: .infinity).background(.bar)
    }

    private var sharing: some View {
        Group {
            Heading(symbol: "record.circle.fill", title: session.displayIndex == 0 ? "正在共享主屏幕" : "正在共享显示器 \(session.displayIndex + 1)",
                    detail: "设备 \(identifier) · \(session.access.title)", color: .red)
            ConnectionStatus(session: session)
            if let grant = model.grants[session.remoteKey] {
                Label("无人值守权限 · \(grant.access.title)。停止本次共享后，设备仍可按此权限连接。", systemImage: "checkmark.shield")
                    .foregroundStyle(.secondary)
            }
            Text("也可从菜单栏停止共享，或按 ⇧⌘. 断开连接。").foregroundStyle(.secondary)
            if session.audioEnabled { Label("正在共享系统声音", systemImage: "speaker.wave.2") }
            if session.canTransfer { Divider(); TransferView(session: session) }
        }
    }

    #if os(macOS)
    private func permissions() {
        recording = CGPreflightScreenCaptureAccess()
        control = AXIsProcessTrusted()
    }

    private func invitation(_ invite: Invite, code: String) -> some View {
        Group {
            Heading(symbol: "qrcode", title: "等待设备连接",
                    detail: "\(invite.route.label) · \(invite.route.address) · 仅限一台设备")
            HStack(spacing: 24) {
                PairingCode(code: code)
                VStack(alignment: .leading, spacing: 14) {
                    if model.allowsDeviceID {
                        Text("设备 ID · \(model.deviceID)").font(.title3.monospaced()).textSelection(.enabled)
                        Text("对方在同一协调服务输入此 ID 后，请核对校验码。")
                    }
                    Text("用另一台设备扫码，或通过可信途径发送配对码。").fixedSize(horizontal: false, vertical: true)
                    Text("已配对设备可以直接请求连接。").foregroundStyle(.secondary)
                    Label { Text(session.deadline, style: .timer).monospacedDigit() } icon: { Image(systemName: "clock") }
                    Button(copied ? "已复制" : "复制配对码") {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(code, forType: .string)
                    }.buttonStyle(PrimaryStyle())
                    Button(model.allowsDeviceID ? "撤销邀请" : "撤销配对码") { model.dismiss() }
                }
            }
            if !recording { Divider(); PermissionRows() }
        }
    }
    #endif
}

struct ConnectionStatus: View {
    let session: Session
    var body: some View {
        HStack {
            Label(session.relayed.map { $0 ? "中继" : "直连" } ?? "已连接", systemImage: "lock.fill")
            Text(session.started, style: .timer).monospacedDigit()
        }.font(.callout).foregroundStyle(.secondary)
    }
}

