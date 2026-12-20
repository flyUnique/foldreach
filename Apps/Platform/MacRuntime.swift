#if os(macOS)
import AppKit
import IOKit.ps
import Network
import ReachCore
import ReachMesh

/// Process lifetime, independent of SwiftUI window creation and destruction.
/// No listener starts without persisted consent and a usable local console.
@MainActor
final class MacRuntime: NSObject, NSApplicationDelegate {
    private(set) lazy var model = DeskModel(environment: HostEnvironment(
        makeDesktop: { MacDesktop() },
        permission: {
            guard MacRuntime.consolePresent && CGPreflightScreenCaptureAccess() else { return nil }
            return AXIsProcessTrusted() ? .control : .view
        },
        makeLogin: { [weak self] in
            self?.observeLogin()
            return MacLoginService()
        },
        availabilityChanged: { [weak self] in self?.updatePower() },
        interface: NetworkAddresses.name,
        address: NetworkAddresses.resolve,
        standby: { identity, endpoint, ready in
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                 reason: "等待已授权的远程桌面设备")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            return try await Mesh.standby(identity: identity, endpoint: endpoint, ready: ready)
        }
    ), loginViewer: { MacLoginViewer() })

    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var sleepAssertion: NSObjectProtocol?
    private var sleeping = false
    private var switched = false
    private var locked = false
    private var refresh: Task<Void, Never>?
    private var loginWatch: Task<Void, Never>?
    private let network = NWPathMonitor()

    static var consolePresent: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session[kCGSessionOnConsoleKey as String] as? Bool == true &&
            session[kCGSessionLoginDoneKey as String] as? Bool == true &&
            session[kCGSessionUserIDKey as String] as? UInt32 == getuid()
    }

    static var screenLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return session["CGSSessionScreenIsLocked"] as? Bool == true
    }

    static var consoleActive: Bool {
        consolePresent && !screenLocked
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification) { $0.sleeping = true; $0.refreshState() }
        observe(workspace, NSWorkspace.didWakeNotification) { $0.sleeping = false; $0.refreshState() }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.switched = true; $0.refreshState() }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.switched = false; $0.refreshState() }
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, .init("com.apple.screenIsLocked")) { $0.locked = true; $0.refreshState() }
        observe(distributed, .init("com.apple.screenIsUnlocked")) { $0.locked = false; $0.refreshState() }
        observe(.default, NSApplication.didBecomeActiveNotification) { $0.refreshState() }
        observe(.default, UserDefaults.didChangeNotification) { $0.updatePower() }
        observe(.default, NSApplication.didChangeScreenParametersNotification) {
            if $0.model.session?.hosting == true && $0.model.session?.phase == .live { $0.model.session?.stop(.media) }
        }
        network.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshState()
                self.model.networkChanged()
            }
        }
        network.start(queue: DispatchQueue(label: "app.foldreach.path"))
        refreshState()
        refresh = Task { [weak self] in
            await self?.model.load()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                guard let self else { return }
                if self.model.suspended || !self.model.grants.isEmpty || self.model.session != nil { self.refreshState() }
            }
        }
    }

    static let keepAwakeKey = "keepAwakeOnACForLockedAccess"

    private var onMainsPower: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return source as String == kIOPMACPowerKey
    }

    // Re-evaluate after authorization changes, on preference changes and during
    // the normal standby refresh. Never disable display sleep or alter pmset.
    private func updatePower() {
        let enabled = UserDefaults.standard.bool(forKey: Self.keepAwakeKey)
        let needed = model.shouldKeepAwake(enabled: enabled, onAC: enabled && onMainsPower)
        if needed && sleepAssertion == nil {
            sleepAssertion = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled,
                                                                 reason: "接通电源时等待锁屏连接")
        } else if !needed, let assertion = sleepAssertion {
            ProcessInfo.processInfo.endActivity(assertion)
            sleepAssertion = nil
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         _ action: @escaping @MainActor @Sendable (MacRuntime) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
        observers.append((center, token))
    }

    // Distributed notifications and the console dictionary can change in either
    // order. Recheck only during a login, and never promote a stale session.
    private func observeLogin() {
        loginWatch?.cancel()
        guard let session = model.session, Self.consolePresent, Self.screenLocked else { return }
        loginWatch = Task { [weak self, weak session] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                guard let self, let session, self.model.session === session, session.phase == .login else { return }
                if !Self.consolePresent {
                    self.refreshState()
                } else if !Self.screenLocked {
                    // This monitor started only after observing a locked console.
                    self.locked = false
                    self.refreshState()
                }
            }
        }
    }

    private func refreshState() {
        if sleeping || switched || !Self.consolePresent {
            if !model.suspended { model.suspend() }
        } else if locked || Self.screenLocked {
            model.lock()
        } else {
            model.resume()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        observers.forEach { $0.0.removeObserver($0.1) }
        observers.removeAll()
        network.cancel()
        refresh?.cancel()
        loginWatch?.cancel()
        model.suspend()
    }
}
#endif
