import ReachCore
import ReachStorage
import SwiftUI

struct ProfileEditor: View {
    let model: DeskModel
    let peer: Peer
    @State private var name = ""
    @State private var group = ""
    @State private var mac = ""
    @Environment(\.dismiss) private var dismiss
    private var profile: DeviceProfile { DeviceProfile(name: name, group: group, mac: mac) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Heading(symbol: "tag", title: "备注与分组", detail: "设备 \(peer.id) · 仅保存在本机。")
                TextField("备注，例如办公室电脑", text: $name)
                TextField("分组，例如工作", text: $group)
                #if os(macOS)
                if case .lan = peer.route {
                    TextField("可选 · 网卡 MAC 地址，例如 02:00:00:00:00:01", text: $mac)
                        .autocorrectionDisabled()
                    Text("仅用于手动唤醒同一局域网的设备。需对方已开启网络唤醒，不改变系统设置。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                #endif
                if !profile.valid { Text("请检查备注（40 字符）、分组（24 字符）和网卡地址。").foregroundStyle(.orange) }
                Text("对方公钥摘要").font(.callout).foregroundStyle(.secondary)
                Text(Identity.fingerprint(peer.key)).font(.caption.monospaced()).textSelection(.enabled)
                if let notice = model.notice { Text(notice).foregroundStyle(.orange) }
            }.padding(20)
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("保存") {
                    Task { if await model.saveProfile(peer, profile: profile) { dismiss() } }
                }.buttonStyle(PrimaryStyle()).disabled(!profile.valid || model.changing)
            }.padding(18).background(.bar)
        }
        .textFieldStyle(.roundedBorder)
        #if os(macOS)
        .frame(width: 440, height: 440)
        #else
        .presentationDetents([.medium, .large])
        #endif
        .onAppear {
            name = model.profiles[peer.key]?.name ?? ""
            group = model.profiles[peer.key]?.group ?? ""
            mac = model.profiles[peer.key]?.mac ?? ""
        }
    }
}

struct HistoryPanel: View {
    let model: DeskModel
    @State private var expanded = false
    @State private var clear = false

    var body: some View {
        Panel {
            Heading(symbol: "clock", title: "最近连接", detail: "本机只保留最近 \(DeviceStore.historyLimit) 次成功进入桌面的记录。")
            ForEach(model.history.prefix(expanded ? DeviceStore.historyLimit : 5)) { record in
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Label(model.label(for: record.key),
                          systemImage: record.hosting ? "arrow.down.left" : "arrow.up.right")
                    Text("\(record.hosting ? "共享本机" : "连接对方") · \(record.access.title) · \(record.automatic ? "无人值守" : "双方确认")")
                    Text(record.started, format: .dateTime.year().month().day().hour().minute())
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack {
                if model.history.count > 5 { Button(expanded ? "收起" : "查看全部") { expanded.toggle() } }
                Spacer()
                Button("清除记录", role: .destructive) { clear = true }
                    .disabled(model.changing)
            }
        }
        .confirmationDialog("清除本机的所有连接记录？", isPresented: $clear, titleVisibility: .visible) {
            Button("清除记录", role: .destructive) { Task { await model.clearHistory() } }
        } message: { Text("同时清除 Foldreach 主机快捷入口。配对和授权将保留。") }
    }
}
