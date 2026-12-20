import Foundation
import Testing
import ReachCore

@Test func pointerStaysInsideTheActualDisplay() throws {
    let frame = DisplayGeometry(bounds: CGRect(x: -1280, y: 400, width: 1280, height: 720))
    #expect(frame.point(x: 0, y: 0) == CGPoint(x: -1280, y: 400))
    #expect(frame.point(x: 1, y: 1) == CGPoint(x: -1, y: 1119))
    #expect(frame.point(x: -1, y: 0) == nil)
    #expect(frame.point(x: 0.5, y: .infinity) == nil)
}

@Test func captureIsBoundedAndEven() {
    let screen = DisplayGeometry(bounds: CGRect(x: 0, y: 0, width: 3840, height: 2160))
    #expect(screen.videoSize == CGSize(width: 1920, height: 1080))
    let portrait = DisplayGeometry(bounds: CGRect(x: 0, y: 0, width: 901, height: 2200))
    #expect(portrait.videoSize == CGSize(width: 786, height: 1920))
}
