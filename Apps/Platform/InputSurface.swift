import SwiftUI
import ReachCore

#if os(macOS)
struct InputSurface: NSViewRepresentable {
    let send: (Input) -> Void

    func makeNSView(context: Context) -> MouseView {
        let view = MouseView()
        view.send = send
        return view
    }
    func updateNSView(_ view: MouseView, context: Context) { view.send = send }
    static func dismantleNSView(_ view: MouseView, coordinator: ()) { view.releaseInput() }

    final class MouseView: NSView {
        var send: ((Input) -> Void)?
        private var keys = Set<UInt16>()
        private var left = false
        private var right = false
        private var last = CGPoint.zero

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            guard let window else { releaseInput(); return }
            NotificationCenter.default.addObserver(self, selector: #selector(lostFocus(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: window)
        }
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved],
                                           owner: self))
        }

        private func pointer(_ event: NSEvent, _ action: Pointer) {
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.width > 0, bounds.height > 0 else { return }
            last = CGPoint(x: min(1, max(0, point.x / bounds.width)), y: min(1, max(0, point.y / bounds.height)))
            switch action {
            case .leftDown: left = true
            case .leftUp: guard left else { return }; left = false
            case .rightDown: right = true
            case .rightUp: guard right else { return }; right = false
            default: break
            }
            send?(.pointer(action, last.x, last.y))
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            pointer(event, .leftDown)
        }
        override func mouseUp(with event: NSEvent) { pointer(event, .leftUp) }
        override func rightMouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            pointer(event, .rightDown)
        }
        override func rightMouseUp(with event: NSEvent) { pointer(event, .rightUp) }
        override func mouseMoved(with event: NSEvent) { pointer(event, .move) }
        override func mouseDragged(with event: NSEvent) { pointer(event, .drag) }
        override func scrollWheel(with event: NSEvent) {
            pointer(event, .move)
            let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 20)
            send?(.scroll(Int32(max(-1000, min(delta, 1000)))))
        }
        override func keyDown(with event: NSEvent) {
            keys.insert(event.keyCode)
            send?(.key(event.keyCode, true, UInt64(event.modifierFlags.rawValue) & 0x1e0000))
        }
        override func keyUp(with event: NSEvent) {
            keys.remove(event.keyCode)
            send?(.key(event.keyCode, false, UInt64(event.modifierFlags.rawValue) & 0x1e0000))
        }
        @objc private func lostFocus(_ notification: Notification) { releaseInput() }

        func releaseInput() {
            for key in keys { send?(.key(key, false, 0)) }
            keys.removeAll()
            if left { send?(.pointer(.leftUp, last.x, last.y)); left = false }
            if right { send?(.pointer(.rightUp, last.x, last.y)); right = false }
        }
        override func resignFirstResponder() -> Bool {
            releaseInput()
            return super.resignFirstResponder()
        }
    }
}
#else
struct InputSurface: UIViewRepresentable {
    let send: (Input) -> Void

    func makeUIView(context: Context) -> TouchView {
        let view = TouchView()
        view.send = send
        view.addGestureRecognizer(UITapGestureRecognizer(target: view, action: #selector(TouchView.tap)))
        view.addGestureRecognizer(UILongPressGestureRecognizer(target: view, action: #selector(TouchView.press)))
        let drag = UIPanGestureRecognizer(target: view, action: #selector(TouchView.drag))
        drag.maximumNumberOfTouches = 1
        view.addGestureRecognizer(drag)
        let scroll = UIPanGestureRecognizer(target: view, action: #selector(TouchView.scroll))
        scroll.minimumNumberOfTouches = 2
        view.addGestureRecognizer(scroll)
        return view
    }

    func updateUIView(_ view: TouchView, context: Context) { view.send = send }

    final class TouchView: UIView {
        var send: ((Input) -> Void)?
        private func pointer(_ point: CGPoint, _ kind: Pointer) {
            guard bounds.width > 0, bounds.height > 0 else { return }
            send?(.pointer(kind, min(1, max(0, point.x / bounds.width)), min(1, max(0, point.y / bounds.height))))
        }
        @objc func tap(_ gesture: UITapGestureRecognizer) {
            pointer(gesture.location(in: self), .leftDown)
            pointer(gesture.location(in: self), .leftUp)
        }
        @objc func press(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began else { return }
            pointer(gesture.location(in: self), .rightDown)
            pointer(gesture.location(in: self), .rightUp)
        }
        @objc func drag(_ gesture: UIPanGestureRecognizer) {
            var point = gesture.location(in: self)
            switch gesture.state {
            case .began:
                let translation = gesture.translation(in: self)
                point.x -= translation.x
                point.y -= translation.y
                pointer(point, .leftDown)
            case .changed: pointer(point, .drag)
            case .ended, .cancelled, .failed: pointer(point, .leftUp)
            default: break
            }
        }
        @objc func scroll(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began { pointer(gesture.location(in: self), .move) }
            let delta = gesture.translation(in: self).y
            send?(.scroll(Int32(max(-1000, min(1000, 3 * delta)))))
            gesture.setTranslation(.zero, in: self)
        }
    }
}
#endif
