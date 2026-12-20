#if os(iOS)
import ReachMobileLogin
import SwiftUI

struct MobileLoginView: View {
    let viewer: AppleLoginViewer
    let identifier: String
    let deadline: Date
    let cancel: () -> Void
    @Environment(\.scenePhase) private var scene

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label { Text(deadline, style: .timer).monospacedDigit() } icon: { Image(systemName: "lock.fill") }
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消登录", role: .destructive, action: cancel).frame(minHeight: 44)
            }
            .padding(.horizontal, 18).padding(.vertical, 4).background(.bar)
            if scene != .active {
                Color.canvas.overlay(Image(systemName: "lock.fill").font(.title))
            } else if viewer.stage == .display, let image = viewer.frame {
                loginWindow(image)
            } else {
                PageContent {
                    Panel {
                        Heading(symbol: "lock.desktopcomputer", title: "远程 Mac 已锁屏",
                                detail: "已配对设备 · \(identifier)")
                        switch viewer.stage {
                        case .credentials: AccountForm(viewer: viewer)
                        case .connecting: progress("正在连接 Mac 屏幕共享")
                        case .authenticating: progress("正在验证 Mac 账户")
                        case .display: progress("正在打开登录窗口")
                        case .closed: progress("正在确认 Mac 解锁状态")
                        case .failed:
                            Text("系统登录已结束。请核对 Mac 账户和屏幕共享权限，再重新连接。")
                        }
                    }.frame(maxWidth: 480)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .privacySensitive()
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 12) { ProgressView(); Text(text) }
    }

    private func loginWindow(_ image: CGImage) -> some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                let scale = min(geometry.size.width / CGFloat(image.width), geometry.size.height / CGFloat(image.height))
                let width = CGFloat(image.width) * scale, height = CGFloat(image.height) * scale
                Image(decorative: image, scale: 1)
                    .resizable()
                    .frame(width: width, height: height)
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { tap in
                        guard width > 0, height > 0 else { return }
                        viewer.tap(x: tap.location.x / width, y: tap.location.y / height)
                    })
                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
            }.background(.black)
            HStack(spacing: 16) {
                Label("键盘", systemImage: "keyboard")
                    .foregroundStyle(Color.reach).frame(minWidth: 72, minHeight: 44)
                    .accessibilityHidden(true)
                    .overlay { LoginKeyboard(viewer: viewer) }
                Spacer()
                Button("切换", systemImage: "arrow.right.to.line") { viewer.send(.tab) }.labelStyle(.iconOnly)
                Button("删除", systemImage: "delete.left") { viewer.send(.delete) }.labelStyle(.iconOnly)
                Button("回车") { viewer.send(.enter) }
            }.buttonStyle(.bordered).padding(.horizontal).padding(.vertical, 6).background(.bar)
        }
    }
}

private struct AccountForm: View {
    let viewer: AppleLoginViewer
    private enum Field { case name, password }
    @FocusState private var focus: Field?
    @State private var user = ""
    @State private var password = ""

    private var valid: Bool { AppleLoginViewer.validField(user) && AppleLoginViewer.validField(password) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("请使用被控 Mac 上已获屏幕共享权限的本机账户。").fixedSize(horizontal: false, vertical: true)
            TextField("Mac 用户名", text: $user).textContentType(.username).focused($focus, equals: .name)
                .submitLabel(.next).onSubmit { focus = .password }
            SecureField("Mac 登录密码", text: $password).textContentType(.password).focused($focus, equals: .password)
                .submitLabel(.go).onSubmit(submit)
            if (!user.isEmpty && !AppleLoginViewer.validField(user)) ||
                (!password.isEmpty && !AppleLoginViewer.validField(password)) {
                Text("用户名和密码各限 63 个 UTF-8 字节，不能包含空字符。").foregroundStyle(.orange).font(.callout)
            }
            Button(action: submit) { Text("登录 Mac").frame(maxWidth: .infinity) }
                .buttonStyle(PrimaryStyle()).disabled(!valid)
            Text("Foldreach 不保存密码。若 Mac 仍显示锁屏，请点选密码框，用下方键盘解锁。")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .textFieldStyle(.roundedBorder)
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .onDisappear { user = ""; password = "" }
    }

    private func submit() {
        guard valid else { return }
        focus = nil
        viewer.respond(user: user, password: password)
        user = ""
        password = ""
    }
}
#endif
