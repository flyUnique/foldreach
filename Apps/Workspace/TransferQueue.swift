import Foundation
import Observation
import ReachCore
import ReachRTC

struct TransferItem: Sendable {
    let offer: TransferOffer
    let data: Data

    init(type: TransferType, name: String, data: Data) throws {
        self.offer = try TransferOffer(type: type, name: name, data: data)
        self.data = data
    }

    fileprivate init(verified offer: TransferOffer, data: Data) {
        self.offer = offer
        self.data = data
    }
}

@MainActor
protocol TransferLink: AnyObject {
    func send(_ message: Message) throws
    func sendChunk(_ offer: TransferOffer, data: Data, index: Int) throws
}

extension Media: TransferLink {}

/// One independent, explicitly approved exchange per direction. No platform
/// storage or pasteboard APIs are used while processing remote messages.
@MainActor
@Observable
final class TransferQueue {
    private(set) var incoming: TransferOffer?
    private(set) var outgoing: TransferOffer?
    private(set) var receiving = false
    private(set) var sending = false
    private(set) var received: TransferItem?
    private(set) var arrivedBytes = 0
    private(set) var acknowledged = 0
    var notice: String?

    @ObservationIgnored private var source = Data()
    @ObservationIgnored private var destination: TransferBuffer?
    @ObservationIgnored private var confirmed = 0
    @ObservationIgnored private var inputUpdate = ContinuousClock.now
    @ObservationIgnored private var outputUpdate = ContinuousClock.now
    @ObservationIgnored private var sent = 0
    @ObservationIgnored private var lastInput = ContinuousClock.now
    @ObservationIgnored private var lastOutput = ContinuousClock.now
    @ObservationIgnored private var cancelled: [String] = []

    func offer(_ item: TransferItem, over link: TransferLink) throws {
        guard outgoing == nil else { throw ReachError.invalid }
        try link.send(.extra(.offer(item.offer)))
        outgoing = item.offer
        source = item.data
        lastOutput = .now
        notice = nil
    }

    func accept(over link: TransferLink) throws {
        guard let incoming, !receiving else { return }
        let buffer = try TransferBuffer(incoming)
        try link.send(.extra(.accept(incoming.id)))
        destination = buffer
        receiving = true
        lastInput = .now
        notice = nil
    }

    func cancel(inbound: Bool, over link: TransferLink) throws {
        guard let id = inbound ? incoming?.id : outgoing?.id else { return }
        try link.send(.extra(.cancel(id)))
        discard(id)
        notice = "传输已取消。"
    }

    func handle(_ message: DesktopExtra, over link: TransferLink) throws {
        switch message {
        case .offer(let offer):
            guard offer.valid, incoming?.id != offer.id, outgoing?.id != offer.id,
                  !cancelled.contains(offer.id) else { throw ReachError.invalid }
            guard incoming == nil, received == nil else {
                try link.send(.extra(.cancel(offer.id)))
                return
            }
            incoming = offer
            lastInput = .now
            notice = nil
        case .accept(let id):
            if cancelled.contains(id) { return }
            guard outgoing?.id == id, !sending else { throw ReachError.invalid }
            sending = true
            try pump(over: link)
        case .ack(let id, let next):
            if cancelled.contains(id) { return }
            guard let outgoing, outgoing.id == id, sending, next == confirmed + 1,
                  next <= sent, next < outgoing.chunkCount else { throw ReachError.invalid }
            confirmed = next
            if outputUpdate.duration(to: .now) >= .milliseconds(80) {
                acknowledged = next
                outputUpdate = .now
            }
            try pump(over: link)
        case .done(let id):
            if cancelled.contains(id) { return }
            guard let outgoing, outgoing.id == id, sending, sent == outgoing.chunkCount,
                  confirmed == sent - 1 else { throw ReachError.invalid }
            resetSender()
            notice = "对方已收到并校验内容。"
        case .cancel(let id):
            guard outgoing?.id == id || incoming?.id == id else { return }
            discard(id)
            notice = "对方取消了传输。"
        default: throw ReachError.invalid
        }
    }

    private func pump(over link: TransferLink) throws {
        guard let outgoing else { throw ReachError.invalid }
        while sent < outgoing.chunkCount && sent - confirmed < TransferChunk.window {
            try link.sendChunk(outgoing, data: source, index: sent)
            sent += 1
        }
        lastOutput = .now
    }

    func append(_ chunk: TransferChunk, over link: TransferLink) throws {
        if cancelled.contains(chunk.id) { return }
        guard let incoming, receiving else { throw ReachError.invalid }
        try destination?.append(chunk)
        guard let count = destination?.count else { throw ReachError.invalid }
        lastInput = .now
        if count < incoming.size {
            try link.send(.extra(.ack(incoming.id, chunk.index + 1)))
            if inputUpdate.duration(to: lastInput) >= .milliseconds(80) {
                arrivedBytes = count
                inputUpdate = lastInput
            }
        } else if let data = destination?.verifiedData {
            try link.send(.extra(.done(incoming.id)))
            received = TransferItem(verified: incoming, data: data)
            resetReceiver()
            notice = nil
        } else {
            try cancel(inbound: true, over: link)
            notice = "校验失败，已丢弃内容。"
        }
    }

    func expire(at now: ContinuousClock.Instant = .now, over link: TransferLink) throws {
        if incoming != nil && lastInput.duration(to: now) >= .seconds(90) {
            try cancel(inbound: true, over: link)
            notice = "接收超时，已丢弃未完成的内容。"
        }
        if outgoing != nil && lastOutput.duration(to: now) >= .seconds(90) {
            try cancel(inbound: false, over: link)
            notice = "发送超时，请重试。"
        }
    }

    func clearReceived() { received = nil }

    func stop() {
        resetSender()
        resetReceiver()
        cancelled.removeAll()
        received = nil
        notice = nil
    }

    private func discard(_ id: String) {
        if id == incoming?.id { resetReceiver() }
        if id == outgoing?.id { resetSender() }
        // A bounded list makes already-in-flight chunks harmless after cancellation.
        if cancelled.count >= 16 { cancelled.removeFirst() }
        cancelled.append(id)
    }

    private func resetSender() {
        sending = false
        source = Data()
        outgoing = nil
        sent = 0
        acknowledged = 0
        confirmed = 0
    }

    private func resetReceiver() {
        receiving = false
        destination = nil
        incoming = nil
        arrivedBytes = 0
    }
}

extension Session {
    var canTransfer: Bool { phase == .live && access == .control && extras.contains(.transfer) && media?.isActive == true }
    var incomingOffer: TransferOffer? { transfers.incoming }
    var outgoingOffer: TransferOffer? { transfers.outgoing }
    var received: TransferItem? { transfers.received }

    @discardableResult
    func offerTransfer(type: TransferType, name: String, data: Data) -> Bool {
        guard canTransfer else { return false }
        do { return offerTransfer(try TransferItem(type: type, name: name, data: data)) }
        catch {
            transfers.notice = "请检查文件名和大小。文件须在 1 字节至 32 MB 之间，文字不超过 64 KB。"
            return false
        }
    }

    @discardableResult
    func offerTransfer(_ item: TransferItem) -> Bool {
        guard canTransfer, let media, transfers.outgoing == nil else { return false }
        do {
            try transfers.offer(item, over: media)
            return true
        } catch {
            stop(.closed)
            return false
        }
    }

    func acceptTransfer() {
        guard canTransfer, let media else { return }
        do { try transfers.accept(over: media) }
        catch { stop(.closed) }
    }

    func declineTransfer() { cancelTransfer(inbound: true) }

    func cancelTransfer(inbound: Bool) {
        guard canTransfer, let media else { return }
        do { try transfers.cancel(inbound: inbound, over: media) }
        catch { stop(.closed) }
    }
}
