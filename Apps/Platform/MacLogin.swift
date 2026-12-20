#if os(macOS)
import AppKit
import ReachCore
import ReachMesh

/// An approved locked host connects only to the local service enabled by its user.
/// The OS service owns account authentication and the locked display.
@MainActor
final class MacLoginService: LoginEndpoint {
    func open() async throws -> ScreenSharingSocket {
        guard MacRuntime.consolePresent, MacRuntime.screenLocked else { throw ReachError.locked }
        return try await ScreenSharingSocket.host()
    }

    func stop() {}
}

/// Launch Apple's client directly so a custom URL handler cannot become the
/// login UI. Closing the session closes only its socket, never other windows.
@MainActor
final class MacLoginViewer: LoginEndpoint {
    private var stopped = false
    func open() async throws -> ScreenSharingSocket {
        try await ScreenSharingSocket.controller { [weak self] port in
            let app = URL(fileURLWithPath: "/System/Applications/Utilities/Screen Sharing.app")
            guard let self, !self.stopped, MacRuntime.consoleActive,
                  Bundle(url: app)?.bundleIdentifier == "com.apple.ScreenSharing",
                  let url = URL(string: "vnc://127.0.0.1:\(port)") else { throw ReachError.loginClient }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration)
        }
    }

    func stop() { stopped = true }
}
#endif
