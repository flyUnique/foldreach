#if os(iOS)
import ReachCore
import ReachMesh
import ReachMobileLogin
import SwiftUI
import UIKit

/// Keep the viewer in-process so switching apps is never necessary during login.
@MainActor
final class MobileLogin: LoginEndpoint {
    let viewer = AppleLoginViewer()

    func open() async throws -> ScreenSharingSocket {
        try await ScreenSharingSocket.controller { [weak self] port in
            guard let self, self.viewer.stage == .connecting else { throw ReachError.loginClient }
            self.viewer.connect(port: port)
        }
    }

    func stop() { viewer.stop() }
}

/// An explicit, secure input area for the authenticated Mac lock screen. It
/// forwards only while focused, without keeping a copy of what was typed.
struct LoginKeyboard: UIViewRepresentable {
    let viewer: AppleLoginViewer

    func makeUIView(context: Context) -> KeyboardArea {
        let area = KeyboardArea()
        area.viewer = viewer
        area.isAccessibilityElement = true
        area.accessibilityLabel = "打开键盘，向 Mac 登录窗口输入"
        area.accessibilityTraits = .button
        area.addGestureRecognizer(UITapGestureRecognizer(target: area, action: #selector(KeyboardArea.toggle)))
        return area
    }

    func updateUIView(_ area: KeyboardArea, context: Context) { area.viewer = viewer }

    static func dismantleUIView(_ area: KeyboardArea, coordinator: ()) {
        area.viewer = nil
        area.resignFirstResponder()
    }

    final class KeyboardArea: UIView, UIKeyInput {
        weak var viewer: AppleLoginViewer?
        override var canBecomeFirstResponder: Bool { viewer?.stage == .display }
        var isSecureTextEntry = true
        var autocorrectionType = UITextAutocorrectionType.no
        var autocapitalizationType = UITextAutocapitalizationType.none
        var smartQuotesType = UITextSmartQuotesType.no
        var smartDashesType = UITextSmartDashesType.no
        var spellCheckingType = UITextSpellCheckingType.no
        var keyboardType = UIKeyboardType.default
        var hasText: Bool { true }

        @objc func toggle() {
            if isFirstResponder { resignFirstResponder() } else { becomeFirstResponder() }
        }

        override func accessibilityActivate() -> Bool { toggle(); return true }

        func insertText(_ text: String) {
            guard isFirstResponder else { return }
            if text == "\n" || text == "\r" { viewer?.send(.enter) }
            else if text == "\t" { viewer?.send(.tab) }
            else { viewer?.type(text) }
        }

        func deleteBackward() {
            if isFirstResponder { viewer?.send(.delete) }
        }
    }
}
#endif
