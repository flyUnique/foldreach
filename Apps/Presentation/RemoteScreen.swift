import SwiftUI
import ReachCore
import ReachRTC

private enum Zoom: String, CaseIterable {
    case fit = "适应窗口", native = "原始尺寸", enlarged = "放大 1.5 倍", twice = "放大 2 倍"

    func scale(_ screen: CGSize, available: CGSize) -> CGFloat {
        guard screen.width > 0, screen.height > 0 else { return 1 }
        let fit = max(0, min(available.width / screen.width, available.height / screen.height))
        switch self {
        case .fit: return fit
        case .native: return 1
        case .enlarged: return 1.5 * fit
        case .twice: return 2 * fit
        }
    }
}

extension DesktopQuality {
    var title: String {
        switch self {
        case .auto: "自动"
        case .smooth: "流畅"
        case .balanced: "均衡"
        case .sharp: "清晰"
        }
    }
}

struct RemoteScreen: View {
    let session: Session
    let media: Media
    let end: () -> Void
    @State private var zoom = Zoom.fit
    @State private var pan = false
    @State private var showTransfer = false
    @State private var showMetrics = false
    @State private var showKeyboard = false
    @State private var text = ""
    @State private var audioError = false
    @FocusState private var typing: Bool

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Text(session.access.title).font(.headline)
                    ConnectionStatus(session: session)
                    Spacer()
                    tools
                    disconnect
                }
                HStack(spacing: 8) {
                    tools
                    Spacer()
                    disconnect
                }
            }.padding(12).background(.bar)
            if showMetrics { linkDetails }
            if session.pendingDisplay != nil {
                Label("正在切换显示器，输入已暂停", systemImage: "display.2")
                    .font(.callout).padding(6)
            } else if pan {
                Button("正在移动画面 · 恢复控制") { pan = false }.padding(6)
            }
            GeometryReader { geometry in
                let scale = zoom.scale(session.size, available: geometry.size)
                ScrollView([.horizontal, .vertical], showsIndicators: zoom != .fit) {
                    ZStack {
                        DesktopVideo(media: media).allowsHitTesting(false)
                        if session.access == .control && !pan && session.pendingDisplay == nil {
                            InputSurface(send: session.send)
                        }
                    }
                    .frame(width: session.size.width * scale, height: session.size.height * scale)
                    .clipped()
                    .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                }
                .defaultScrollAnchor(.center)
                .scrollDisabled(zoom == .fit || (!pan && session.access == .control))
            }.background(.black)
            if showKeyboard && session.access == .control { keyboard }
        }
        .sheet(isPresented: $showTransfer) {
            NavigationStack {
                ScrollView { TransferView(session: session).padding(20) }
                    .navigationTitle("传输")
                    .toolbar {
                        Button("完成") { showTransfer = false }
                        Button("断开连接", role: .destructive, action: end)
                    }
            }
            #if os(macOS)
            .frame(width: 440, height: 360)
            #else
            .presentationDetents([.medium, .large])
            #endif
        }
        .onChange(of: zoom) { _, value in pan = value != .fit && session.access == .control }
        .onChange(of: session.audioUnavailable) { _, value in if value { audioError = true } }
        .onChange(of: session.incomingOffer?.id) { _, id in if id != nil { showTransfer = true } }
        .alert("系统声音暂不可用", isPresented: $audioError) {
            Button("知道了", role: .cancel) {}
        } message: { Text("请检查本机音频输出和共享端的录制权限，再重新开启。") }
    }

    private var tools: some View {
        HStack(spacing: 11) {
            if session.canTransfer {
                Button { showTransfer = true } label: {
                    Image(systemName: session.received == nil ? "arrow.up.arrow.down.square" : "checkmark.square.fill")
                }.accessibilityLabel("传输文字或文件")
            }
            if session.access == .control {
                Button {
                    showKeyboard.toggle()
                    typing = showKeyboard
                } label: { Image(systemName: showKeyboard ? "keyboard.chevron.compact.down" : "keyboard") }
                    .accessibilityLabel("文字和快捷键")
            }
            Menu {
                Section(session.access.title) {
                    Picker("画面缩放", selection: $zoom) {
                        ForEach(Zoom.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    if zoom != .fit && session.access == .control {
                        Toggle("移动画面", isOn: $pan)
                    }
                    #if os(macOS)
                    Button("切换全屏") { NSApplication.shared.keyWindow?.toggleFullScreen(nil) }
                    #endif
                    Toggle("显示连接详情", isOn: $showMetrics)
                }
                if session.extras.contains(.quality) {
                    Picker("画质", selection: Binding(get: { session.quality }, set: session.selectQuality)) {
                        ForEach(DesktopQuality.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
                if session.extras.contains(.display) {
                    Picker("切换显示器", selection: Binding(get: { session.displayIndex }, set: session.selectDisplay)) {
                        ForEach(0..<session.displayCount, id: \.self) { index in
                            Text(index == 0 ? "主屏幕" : "显示器 \(index + 1)").tag(index)
                        }
                    }.disabled(session.pendingDisplay != nil || session.pendingAudio != nil || session.displayCount < 2)
                }
                if session.extras.contains(.audioPCM) {
                    Toggle("收听系统声音", isOn: Binding(get: { session.audioEnabled }, set: toggleAudio))
                        .disabled(session.pendingAudio != nil || session.pendingDisplay != nil)
                }
                if session.extras.contains(.reconnect) {
                    Toggle("断网后自动重连", isOn: Binding(get: { session.autoReconnect }, set: { session.autoReconnect = $0 }))
                }
            } label: { Image(systemName: "slider.horizontal.3") }
            .accessibilityLabel("画面和连接设置")
        }
        .imageScale(.large)
    }

    private var disconnect: some View {
        Button("断开连接", role: .destructive, action: end).fixedSize().layoutPriority(1)
    }

    private var linkDetails: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                Text("\(Int(session.size.width)) × \(Int(session.size.height))")
                if let codec = session.sample?.codec { Text(codec) }
                if let fps = session.sample?.fps { Text("\(fps) 帧/秒") }
                if let ms = session.sample?.roundTripMS { Text("往返 \(ms) 毫秒") }
                if let rate = session.bitrateKbps { Text("\(rate) kb/s") }
                if session.extras.contains(.quality) { Text(session.quality.title) }
                if session.audioEnabled { Image(systemName: "speaker.wave.2.fill") }
            }.padding(9).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private var keyboard: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    Button("Esc") { key(53) }
                    Button("Tab") { key(48) }
                    Button("←") { key(123) }
                    Button("↑") { key(126) }
                    Button("↓") { key(125) }
                    Button("→") { key(124) }
                    Button("删除") { key(51) }
                    Button("回车") { key(36) }
                }.buttonStyle(.bordered)
            }
            HStack {
                TextField("发送到当前输入位置", text: $text)
                    .textFieldStyle(.roundedBorder).onSubmit(submit).focused($typing)
                    .autocorrectionDisabled().privacySensitive()
                Button("发送", action: submit).disabled(text.isEmpty || text.utf16.count > 64)
            }
            if text.utf16.count > 64 {
                Text("单次输入过长，可改用文字传输。").font(.caption).foregroundStyle(.orange)
            }
        }.padding(12)
    }

    private func toggleAudio(_ enabled: Bool) {
        if enabled {
            do { session.playback = try SystemPlayer() }
            catch { audioError = true; return }
        }
        session.enableAudio(enabled)
    }

    private func submit() {
        guard !text.isEmpty, text.utf16.count <= 64 else { return }
        session.send(.text(text))
        text = ""
    }
    private func key(_ code: UInt16) {
        session.send(.key(code, true, 0))
        session.send(.key(code, false, 0))
    }
}
