import AppKit
import SwiftUI

/// Manages the "shield" — hiding locked apps and presenting auth overlays.
/// Coordinates between AppMonitor (detection) and AuthenticationManager (auth).
final class AppLocker: ObservableObject {
    static let shared = AppLocker()

    /// The bundle ID of the app currently being blocked (if any).
    @Published private(set) var currentlyBlockedApp: String?

    /// The running application instance being blocked.
    private(set) var blockedRunningApp: NSRunningApplication?

    /// Active overlay panels (one per screen for multi-display).
    private var overlayPanels: [AuthOverlayPanel] = []

    private let sessionManager = SessionManager.shared
    private let appMonitor = AppMonitor.shared

    private init() {}

    // MARK: - Public API

    /// Block a locked app: hide it and show the auth overlay.
    func blockApp(bundleIdentifier: String, runningApp: NSRunningApplication) {
        if currentlyBlockedApp == bundleIdentifier { return }
        currentlyBlockedApp = bundleIdentifier
        blockedRunningApp = runningApp
        runningApp.hide()
        let appName = LockedAppsManager.shared.displayName(for: bundleIdentifier) ?? "Application"
        AttemptRecorder.shared.startAttempt(appName: appName, bundleIdentifier: bundleIdentifier)
        showOverlays(for: bundleIdentifier)
    }

    /// Called when authentication succeeds — reveal the app and dismiss overlays.
    func unlockCurrentApp() {
        guard let bundleId = currentlyBlockedApp else { return }
        let app = blockedRunningApp
        currentlyBlockedApp = nil
        blockedRunningApp = nil
        AttemptRecorder.shared.finishAttempt(result: .success)
        sessionManager.createSession(for: bundleId)
        appMonitor.recordUnlock(for: bundleId)
        dismissOverlays()
        if let app = app {
            app.unhide()
            app.activate(options: [.activateIgnoringOtherApps])
        }
    }

    /// Called when auth fails and user cancels — terminates the locked app.
    func terminateBlockedApp() {
        dismissOverlays()
        AttemptRecorder.shared.finishAttempt(result: .failed(reason: "cancelled"))
        if let app = blockedRunningApp {
            app.terminate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                if !app.isTerminated { app.forceTerminate() }
            }
        }
        currentlyBlockedApp = nil
        blockedRunningApp = nil
    }

    /// Dismiss all overlays without unlocking.
    func dismissOverlays() {
        for panel in overlayPanels { panel.orderOut(nil) }
        overlayPanels.removeAll()
    }

    // MARK: - Private

    private func showOverlays(for bundleIdentifier: String) {
        dismissOverlays()
        let appName = LockedAppsManager.shared.displayName(for: bundleIdentifier) ?? "Application"
        let screens = NSScreen.screens
        let mouseLocation = NSEvent.mouseLocation
        let activeScreen = screens.first { NSMouseInRect(mouseLocation, $0.frame, false) } ?? NSScreen.main ?? screens.first

        for screen in screens {
            let panel = AuthOverlayPanel(
                screen: screen, appName: appName, bundleIdentifier: bundleIdentifier,
                onAuthenticated: { [weak self] in self?.unlockCurrentApp() },
                onCancel: { [weak self] in self?.terminateBlockedApp() }
            )
            if screen == activeScreen { panel.makeKeyAndOrderFront(nil) }
            else { panel.orderFront(nil) }
            overlayPanels.append(panel)
        }

        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            if let activeScreen = activeScreen {
                self.overlayPanels.first(where: { $0.screen == activeScreen })?.makeKeyAndOrderFront(nil)
            }
        }
    }
}
