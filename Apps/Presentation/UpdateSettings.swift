#if os(macOS)
import SwiftUI
import ReachCore

struct UpdateSettings: View {
    @State private var updater = MacUpdate()
    @State private var candidate: VerifiedUpdate?
    @State private var work: Task<Void, Never>?
    @State private var status = ""
    @State private var confirming = false

    var body: some View {
        Panel {
            Heading(symbol: "arrow.down.circle", title: "应用更新", detail: "当前版本 \(version)。下载前会核验更新签名，下载后再核对文件摘要。")
            if let updater {
                HStack {
                    if let work {
                        ProgressView().controlSize(.small)
                        Button("取消") { work.cancel() }
                    } else if let candidate {
                        Button("下载 \(candidate.stamp.version)…") { confirming = true }.buttonStyle(PrimaryStyle())
                    } else {
                        Button("检查更新") { run(updater) }
                    }
                    if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
                }
                .confirmationDialog("下载已签名清单中的更新包？", isPresented: $confirming,
                                    titleVisibility: .visible, presenting: candidate) { release in
                    Button("下载并校验") { run(updater, release: release) }
                    Button("取消", role: .cancel) {}
                } message: { release in
                    Text("\(release.filename) · \(ByteCountFormatter.string(fromByteCount: Int64(release.size), countStyle: .file))。校验通过后在访达中显示，需手动安装。")
                }
            } else {
                Text("此构建未配置可信更新源。请通过原安装渠道获取新版本。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }.onDisappear { work?.cancel() }
    }

    private var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "—")（构建 \(info?["CFBundleVersion"] as? String ?? "—")）"
    }

    private func run(_ updater: MacUpdate, release: VerifiedUpdate? = nil) {
        guard work == nil else { return }
        status = release == nil ? "正在检查…" : "正在下载并校验…"
        candidate = nil
        work = Task {
            defer { work = nil }
            do {
                if let release {
                    let file = try await updater.download(release)
                    try Task.checkCancellation()
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                    status = "文件已校验，请在访达中手动安装。"
                } else {
                    candidate = try await updater.check()
                    status = candidate == nil ? "已是最新版本。" : "发现新版本。"
                }
            } catch {
                status = Task.isCancelled ? "操作已取消。" : "未能安全完成更新，请检查网络或联系发布者。"
            }
        }
    }
}
#endif
