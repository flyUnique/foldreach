import Foundation

public enum Access: String, Codable, Sendable { case view, control }
public enum Pointer: String, Codable, Sendable { case move, leftDown, leftUp, rightDown, rightUp, drag }

/// Coordinates are normalized to the displayed image, excluding letterbox padding.
public enum Input: Codable, Equatable, Sendable {
    case pointer(Pointer, Double, Double)
    case scroll(Int32)
    case key(UInt16, Bool, UInt64)
    case text(String)

    public var valid: Bool {
        switch self {
        case .pointer(_, let x, let y): (0...1).contains(x) && (0...1).contains(y)
        case .scroll(let delta): (-1000...1000).contains(delta)
        case .key(let code, _, let modifiers): code < 128 && modifiers & ~0x1e0000 == 0
        case .text(let text): (1...64).contains(text.utf16.count)
        }
    }
}

/// Enforce permissions at the receiving platform boundary, independently of the viewer UI.
public struct InputGate: Sendable {
    private var enabled = false
    public init() {}
    public mutating func open(requested: Access, granted: Access) {
        enabled = requested == .control && granted == .control
    }
    public func accepts(_ input: Input) -> Bool { enabled && input.valid }
    public mutating func close() { enabled = false }
}
