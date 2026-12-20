import Foundation

/// Optional encrypted request/grant capabilities. Lock-screen login never opts
/// in. Features are usable only after the corresponding desktop is live.
public enum DesktopFeature: String, CaseIterable, Sendable {
    case quality, transfer, display, audioPCM, reconnect

    public static var advertised: [String] { allCases.map(\.rawValue) }

    /// Unknown future features cannot implicitly enable an existing one.
    public static func decode(_ names: [String]?) throws -> Set<String> {
        let names = names ?? []
        guard names.count <= 16, names.allSatisfy({ (1...32).contains($0.utf8.count) }),
              Set(names).count == names.count else { throw ReachError.invalid }
        return Set(names)
    }

    public static func allowed(access: Access, automatic: Bool, display: Bool, audio: Bool) -> Set<Self> {
        var result: Set<Self> = [.quality]
        if automatic { result.insert(.reconnect) }
        if access == .control {
            result.insert(.transfer)
            if display { result.insert(.display) }
            if audio { result.insert(.audioPCM) }
        }
        return result
    }
}
