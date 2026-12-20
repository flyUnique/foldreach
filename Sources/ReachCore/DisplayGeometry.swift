import CoreGraphics
import Foundation

/// Map normalized positions to the selected display in global Quartz coordinates.
public struct DisplayGeometry: Sendable {
    public let bounds: CGRect

    public init(bounds: CGRect) { self.bounds = bounds }

    public func point(x: Double, y: Double) -> CGPoint? {
        guard (0...1).contains(x), (0...1).contains(y), !bounds.isEmpty else { return nil }
        return CGPoint(x: bounds.minX + min(x * bounds.width, bounds.width - 1),
                       y: bounds.minY + min(y * bounds.height, bounds.height - 1))
    }

    public var videoSize: CGSize { videoSize(for: .balanced) }

    public func videoSize(for quality: DesktopQuality) -> CGSize {
        guard !bounds.isEmpty, bounds.width.isFinite, bounds.height.isFinite else { return .zero }
        let scale = min(1, CGFloat(quality.longEdge) / max(bounds.width, bounds.height))
        return CGSize(width: floor(bounds.width * scale / 2) * 2, height: floor(bounds.height * scale / 2) * 2)
    }
}
