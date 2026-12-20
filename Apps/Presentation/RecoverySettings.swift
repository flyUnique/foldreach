import ReachCore
import ReachStorage
import SwiftUI
import UniformTypeIdentifiers

struct RecoverySettings: View {
    let model: DeskModel
    @State private var passphrase = ""
    @State private var confirmation = ""
    @State private var selected = DeskModel.RecoveryAction.backup
    @State private var confirming = false
    @State private var importing = false
    @State private var exporting = false
    @State private var exportFile: TransferDocument?
    @State private var selectedFile: URL?
    @State private var transferring = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Panel {
            Heading(symbol: "externaldrive.badge.checkmark", title: "本机身份恢复",
                    detail: model.hasBackup ? "本机已有加密备份。可更新配对信息或恢复同一身份。" :
                        "在本机额外保存加密备份，用于设备簿损坏后的恢复。卸载或丢失设备后可能无法找回。")
            if let identity = model.identity {
                DisclosureGroup("本机公钥摘要") {
                    Text(Identity.fingerprint(identity.publicKey)).textSelection(.enabled).font(.caption.monospaced())
                }
            }
            Text("只备份本机身份、已配对设备、备注和分组。不包含访问授权、跨网密钥或历史记录。")
                .font(.callout).foregroundStyle(.secondary)
            SecureField("独立备份口令（12 至 256 个字符）", text: $passphrase)
                .privacySensitive().textFieldStyle(.roundedBorder)
            if !model.hasBackup {
                SecureField("再次输入备份口令", text: $confirmation)
                    .privacySensitive().textFieldStyle(.roundedBorder)
            }
            Text("请使用不同于系统登录密码的长口令，妥善保管。忘记口令后无法解密。")
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 12) {
                if model.identity != nil {
                    Button(model.hasBackup ? "更新本机备份" : "创建本机备份") {
                        selected = .backup
                        confirming = true
                    }.disabled(!model.hasBackup && passphrase != confirmation)
                }
                if model.hasBackup {
                    Button("恢复身份和配对记录") { selected = .restore; confirming = true }
                    if model.identity != nil {
                        Button("删除备份", role: .destructive) { selected = .discard; confirming = true }
                    }
                }
            }
            .disabled(!DeviceStore.acceptsPassphrase(passphrase) || model.changing || transferring)
            if model.identity != nil {
                Divider()
                Text("迁移到其他设备").font(.headline)
                Text("导出文件包含设备身份。请只在受信任的新设备导入，随后停用旧设备。两台设备同时使用同一身份会造成授权混淆。")
                    .font(.callout).foregroundStyle(.secondary)
                if model.hasBackup {
                    SecureField("再次输入上方口令以导出", text: $confirmation)
                        .privacySensitive().textFieldStyle(.roundedBorder)
                }
                Button("导出加密备份…") {
                    let phrase = passphrase
                    clear()
                    Task {
                        guard let bytes = await model.exportBackup(phrase), phase == .active else { return }
                        exportFile = TransferDocument(bytes: bytes)
                        exporting = true
                    }
                }.disabled(!DeviceStore.acceptsPassphrase(passphrase) ||
                           passphrase != confirmation || model.changing || transferring)
                if model.pristine && !model.hasBackup {
                    Button("从其他设备导入…") { importing = true }
                        .disabled(!DeviceStore.acceptsPassphrase(passphrase) || model.changing || transferring)
                } else {
                    Text("导入其他身份仅适用于尚未使用且没有本机备份的新设备。").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .fileExporter(isPresented: $exporting, document: exportFile, contentType: .data,
                      defaultFilename: "Foldreach.frbk") { result in
            exportFile = nil
            switch result {
            case .success: model.notice = "已导出加密备份。请在安全位置保存文件和口令。"
            case .failure: model.notice = "未能保存备份，请检查存储位置。"
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result { selectedFile = url }
        }
        .confirmationDialog("用备份中的设备身份替换本机未使用的身份？",
                            isPresented: Binding(get: { selectedFile != nil }, set: { if !$0 { selectedFile = nil } }),
                            titleVisibility: .visible, presenting: selectedFile) { url in
            Button("确认导入", role: .destructive) {
                let phrase = passphrase
                clear()
                transferring = true
                Task {
                    defer { transferring = false }
                    do {
                        let bytes = try await Task.detached(priority: .utility) {
                            try readPickedFile(url, limit: DeviceStore.maximumBackupSize)
                        }.value
                        guard phase == .active else { return }
                        await model.importBackup(bytes, passphrase: phrase)
                    } catch { model.notice = "无法读取备份，请选择兼容的加密文件。" }
                }
            }
            Button("取消", role: .cancel) { clear() }
        } message: { _ in
            Text("仅导入身份、配对信息和备注。不会恢复授权。请确保备份来自你自己的可信设备。")
        }
        .confirmationDialog(prompt, isPresented: $confirming, titleVisibility: .visible) {
            Button(selected == .restore ? "确认恢复" : selected == .discard ? "删除备份" : "保存加密备份",
                   role: selected == .backup ? nil : .destructive) {
                let phrase = passphrase
                let action = selected
                clear()
                Task { _ = await model.recovery(action, passphrase: phrase) }
            }
            Button("取消", role: .cancel) { clear() }
        }
        .onDisappear(perform: clear)
        .onChange(of: phase) { _, value in if value == .background { clear() } }
    }

    private var prompt: String {
        switch selected {
        case .backup: "在本机保存加密身份和配对信息？更新时将替换上一份备份。"
        case .restore: "恢复备份中的设备并清空当前访问授权和历史记录？会保留原文件，并暂停无人值守。"
        case .discard: "永久删除本机的加密备份？"
        }
    }

    private func clear() { passphrase = ""; confirmation = "" }
}
