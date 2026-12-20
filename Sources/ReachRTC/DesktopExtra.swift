import Foundation
import ReachCore

/// The only extension JSON envelope is Message.extra. All role, session and
/// feature checks remain mandatory after successful decoding.
public enum DesktopExtra: Equatable, Sendable, Codable {
    case offer(TransferOffer)
    case accept(String), cancel(String), done(String), ack(String, Int)
    case quality(DesktopQuality)
    case query, displays(count: Int, index: Int, width: Int, height: Int), switchDisplay(Int)
    case audio(Bool, opus: Bool = false)

    private enum Kind: String, Codable {
        case offer, accept, cancel, done, ack, quality, query, displays, switchDisplay, audio
    }

    private enum Key: CodingKey { case kind, id, next, profile, count, index, width, height, enabled, codec }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        func identifier() throws -> String {
            let id = try fields.decode(String.self, forKey: .id)
            guard TransferOffer.isHex(id, length: 32) else { throw ReachError.invalid }
            return id
        }
        switch try fields.decode(Kind.self, forKey: .kind) {
        case .offer:
            let value = try TransferOffer(from: decoder)
            guard value.valid else { throw ReachError.invalid }
            self = .offer(value)
        case .accept: self = .accept(try identifier())
        case .cancel: self = .cancel(try identifier())
        case .done: self = .done(try identifier())
        case .ack:
            let next = try fields.decode(Int.self, forKey: .next)
            guard (1...2731).contains(next) else { throw ReachError.invalid }
            self = .ack(try identifier(), next)
        case .quality: self = .quality(try fields.decode(DesktopQuality.self, forKey: .profile))
        case .query: self = .query
        case .displays:
            let count = try fields.decode(Int.self, forKey: .count)
            let index = try fields.decode(Int.self, forKey: .index)
            let width = try fields.decode(Int.self, forKey: .width)
            let height = try fields.decode(Int.self, forKey: .height)
            guard (1...64).contains(count), (0..<count).contains(index),
                  (1...32768).contains(width), (1...32768).contains(height) else { throw ReachError.invalid }
            self = .displays(count: count, index: index, width: width, height: height)
        case .switchDisplay:
            let index = try fields.decode(Int.self, forKey: .index)
            guard (0..<64).contains(index) else { throw ReachError.invalid }
            self = .switchDisplay(index)
        case .audio:
            let enabled = try fields.decode(Bool.self, forKey: .enabled)
            let codec = try fields.decodeIfPresent(String.self, forKey: .codec)
            guard codec == nil || (enabled && codec == "opus") else { throw ReachError.invalid }
            self = .audio(enabled, opus: codec == "opus")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Key.self)
        let kind: Kind
        switch self {
        case .offer(let offer):
            kind = .offer
            try offer.encode(to: encoder)
        case .accept(let id):
            kind = .accept
            try fields.encode(id, forKey: .id)
        case .cancel(let id):
            kind = .cancel
            try fields.encode(id, forKey: .id)
        case .done(let id):
            kind = .done
            try fields.encode(id, forKey: .id)
        case .ack(let id, let next):
            kind = .ack
            try fields.encode(id, forKey: .id)
            try fields.encode(next, forKey: .next)
        case .quality(let profile):
            kind = .quality
            try fields.encode(profile, forKey: .profile)
        case .query: kind = .query
        case .displays(let count, let index, let width, let height):
            kind = .displays
            try fields.encode(count, forKey: .count)
            try fields.encode(index, forKey: .index)
            try fields.encode(width, forKey: .width)
            try fields.encode(height, forKey: .height)
        case .switchDisplay(let index):
            kind = .switchDisplay
            try fields.encode(index, forKey: .index)
        case .audio(let enabled, let opus):
            guard enabled || !opus else { throw ReachError.invalid }
            kind = .audio
            try fields.encode(enabled, forKey: .enabled)
            if opus { try fields.encode("opus", forKey: .codec) }
        }
        try fields.encode(kind, forKey: .kind)
    }
}
