import Darwin
import ReachCore
import SwiftUI
import UniformTypeIdentifiers

struct TransferDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let bytes: Data

    init(bytes: Data) { self.bytes = bytes }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, data.count <= TransferOffer.maximumFile else {
            throw ReachError.invalid
        }
        bytes = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}

func readPickedFile(_ url: URL, limit: Int = TransferOffer.maximumFile) throws -> Data {
    guard limit > 0 else { throw ReachError.invalid }
    try Task.checkCancellation()
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    guard url.isFileURL else { throw ReachError.invalid }
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw ReachError.storage }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          (1...limit).contains(Int(info.st_size)) else { throw ReachError.invalid }
    let size = Int(info.st_size)
    var bytes = Data(capacity: size)
    while bytes.count <= size {
        try Task.checkCancellation()
        // Release FileHandle's temporary objects after each block. Read one
        // extra byte at EOF to reject a file that grew after fstat.
        let count = max(1, min(256 * 1024, size - bytes.count))
        let advanced = try autoreleasepool {
            guard let block = try handle.read(upToCount: count), !block.isEmpty else { return false }
            bytes.append(block)
            return true
        }
        if !advanced { break }
    }
    guard bytes.count == size else { throw ReachError.storage }
    return bytes
}

struct TransferView: View {
    let session: Session
    @State private var draft = ""
    @State private var picking = false
    @State private var exporting = false
    @State private var pickedFile: URL?
    @State private var loading = false
    @State private var expanded = false

    private var queue: TransferQueue { session.transfers }
    private var document: TransferDocument? { queue.received.map { TransferDocument(bytes: $0.data) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let offer = queue.incoming {
                Label(offer.type == .file ? "对方要发送文件" : "对方要发送文字", systemImage: "arrow.down.circle")
                    .font(.headline)
                details(offer)
                if queue.receiving {
                    ProgressView(value: Double(queue.arrivedBytes), total: Double(offer.size))
                    Button("取消接收", role: .destructive, action: session.declineTransfer)
                } else {
                    HStack {
                        Button("接收", action: session.acceptTransfer).buttonStyle(.borderedProminent)
                        Button("拒绝", role: .destructive, action: session.declineTransfer)
                    }
                }
            }
            if let item = queue.received {
                Label("已接收并校验", systemImage: "checkmark.shield")
                details(item.offer)
                HStack {
                    if item.offer.type == .text {
                        Button("复制到本机") { copy(item.data) }
                    } else {
                        Button("另存为…") { exporting = true }
                    }
                    Button("丢弃", role: .destructive) { queue.clearReceived() }
                }
                Text("未保存的内容会在本次连接结束时清除。").font(.caption).foregroundStyle(.secondary)
            }
            if let offer = queue.outgoing {
                Text(queue.sending ? "正在发送" : "正在等待对方接收")
                details(offer)
                if queue.sending {
                    ProgressView(value: Double(queue.acknowledged), total: Double(offer.chunkCount))
                }
                Button("取消发送", role: .destructive) { session.cancelTransfer(inbound: false) }
            } else {
                DisclosureGroup("发送文字或文件", isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("请先核对内容。对方确认后才传输，请勿发送密码或配对码。")
                            .font(.callout).foregroundStyle(.secondary)
                        TextField("输入或粘贴文字", text: $draft, axis: .vertical)
                            .lineLimit(1...4).textFieldStyle(.roundedBorder)
                            .privacySensitive().autocorrectionDisabled()
                            .onChange(of: draft) { _, value in
                                if value.utf8.count > TransferOffer.maximumText {
                                    draft = ""
                                    queue.notice = "文字最多 64 KB。"
                                }
                            }
                        HStack {
                            #if os(macOS)
                            Button("粘贴本机文字") { draft = NSPasteboard.general.string(forType: .string) ?? "" }
                            #else
                            PasteButton(payloadType: String.self) { draft = $0.first ?? "" }
                            #endif
                            Button("发送文字") {
                                if session.offerTransfer(type: .text, name: "clipboard.txt", data: Data(draft.utf8)) {
                                    draft = ""
                                }
                            }.disabled(loading || draft.isEmpty || draft.utf8.count > TransferOffer.maximumText)
                        }
                        Button(loading ? "正在读取…" : "选择并发送文件…") { picking = true }
                            .disabled(loading)
                        Text("单个文件最多 32 MB。").font(.caption).foregroundStyle(.secondary)
                    }.padding(.top, 8)
                }
            }
            if let message = queue.notice {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            guard case .success(let url) = result, session.canTransfer else { return }
            pickedFile = url
        }
        .task(id: pickedFile) {
            guard let url = pickedFile, session.canTransfer else { return }
            loading = true
            defer { loading = false; pickedFile = nil }
            let read = Task.detached(priority: .utility) {
                let bytes = try readPickedFile(url)
                try Task.checkCancellation()
                return try TransferItem(type: .file, name: url.lastPathComponent, data: bytes)
            }
            do {
                let item = try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
                guard !Task.isCancelled, session.canTransfer else { return }
                session.offerTransfer(item)
            } catch {
                if !Task.isCancelled { queue.notice = "无法读取，请选择不超过 32 MB 的非空文件。" }
            }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .data,
                      defaultFilename: queue.received?.offer.name ?? "Foldreach") { result in
            guard session.canTransfer else { return }
            switch result {
            case .success: queue.clearReceived(); queue.notice = "文件已保存。"
            case .failure: queue.notice = "保存未完成，请重新选择位置。"
            }
        }
    }

    private func details(_ offer: TransferOffer) -> some View {
        let size = ByteCountFormatter.string(fromByteCount: Int64(offer.size), countStyle: .file)
        return Text(offer.type == .text ? "文字 · \(size)" : "\(offer.name) · \(size)")
            .lineLimit(2).truncationMode(.middle).privacySensitive()
    }

    private func copy(_ data: Data) {
        guard session.canTransfer, let text = String(data: data, encoding: .utf8) else { return }
        #if os(macOS)
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else {
            queue.notice = "无法写入本机剪贴板，请重试。"
            return
        }
        #else
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true])
        #endif
        queue.clearReceived()
        queue.notice = "文字已复制到本机。"
    }
}
