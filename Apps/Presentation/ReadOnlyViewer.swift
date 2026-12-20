#if os(macOS)
import SwiftUI

/// Scope close events to the exact owning window. Closing a file picker,
/// settings sheet or a second viewer must not close the primary desktop.
struct WindowCloseObserver: NSViewRepresentable {
    let close: () -> Void

    func makeNSView(context: Context) -> Observer {
        let observer = Observer()
        observer.close = close
        return observer
    }

    func updateNSView(_ view: Observer, context: Context) { view.close = close }

    final class Observer: NSView {
        var close: (() -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(closing(_:)),
                                                   name: NSWindow.willCloseNotification, object: window)
        }

        @objc private func closing(_ notification: Notification) { close?() }
    }
}

struct ReadOnlyViewer: View {
    let owner: DeskModel
    let id: UUID?
    @Environment(\.dismiss) private var dismiss

    private var active: DeskModel? { id.flatMap { owner.viewers[$0] } }

    var body: some View {
        Group {
            if let model = active, let key = model.watchedKey, let session = model.session {
                SessionView(model: model, session: session)
                    .id(ObjectIdentifier(session))
                    .navigationTitle("仅查看 · \(owner.label(for: key))")
            } else {
                ProgressView()
            }
        }
        .background(WindowCloseObserver { if let id { owner.closeViewer(id) } })
        .onChange(of: active?.session == nil, initial: true) { _, done in
            if done {
                if let id { owner.closeViewer(id) }
                dismiss()
            }
        }
    }
}
#endif
