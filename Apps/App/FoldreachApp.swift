import SwiftUI

@main
struct FoldreachApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(MacRuntime.self) private var runtime
    private var model: DeskModel { runtime.model }
    #else
    @State private var model = DeskModel(loginViewer: { MobileLogin() })
    #endif
    @State private var page: Page = .home

    var body: some Scene {
        #if os(macOS)
        Window("Foldreach", id: "workspace") {
            RootView(model: model, page: $page)
                .frame(minWidth: 740, minHeight: 520)
                .background(WindowCloseObserver { model.closeWindow() })
        }
        .defaultSize(width: 980, height: 690)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") { page = .settings }
                    .keyboardShortcut(",", modifiers: .command)
                    .disabled(model.session != nil)
            }
            CommandGroup(after: .toolbar) {
                Button("断开连接") { model.dismiss() }
                    .keyboardShortcut(".", modifiers: [.command, .shift])
                    .disabled(model.session == nil)
            }
        }
        WindowGroup("仅查看", id: "viewer", for: UUID.self) { $id in
            ReadOnlyViewer(owner: model, id: id)
                .frame(minWidth: 380, minHeight: 280)
        }
        .defaultSize(width: 920, height: 600)
        .commandsRemoved()
        MenuBarExtra("Foldreach", systemImage: sharing ? "record.circle.fill" : "rectangle.connected.to.line.below") {
            SharingMenu(model: model, page: $page)
        }
        #else
        WindowGroup { RootView(model: model, page: $page) }
        #endif
    }

    #if os(macOS)
    private var sharing: Bool {
        model.session?.hosting == true && (model.session?.phase == .live || model.session?.phase == .login)
    }
    #endif
}

#if os(macOS)
private struct SharingMenu: View {
    let model: DeskModel
    @Binding var page: Page
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let active = model.session, active.hosting, active.phase == .live || active.phase == .login {
            Text(active.phase == .login ? "正在进行系统登录" : "正在共享桌面 · \(active.access.title)")
            if active.incomingOffer != nil {
                Text("有待接收的内容，请打开工作台确认。")
            }
            if active.audioEnabled { Text("正在共享系统声音") }
            Button("停止共享", role: .destructive) { model.dismiss() }
        } else {
            Text(model.standbyTitle)
        }
        if !model.viewers.isEmpty {
            Button("关闭全部仅查看窗口") { model.closeViewers() }
        }
        if !model.grants.isEmpty {
            Button(model.paused ? "恢复无人值守" : "暂停无人值守并断开共享") {
                Task { await model.setPaused(!model.paused) }
            }.disabled(model.changing)
        }
        Divider()
        Button("打开工作台") {
            page = .home
            openWindow(id: "workspace")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        Button("退出 Foldreach") { NSApplication.shared.terminate(nil) }
    }
}
#endif
