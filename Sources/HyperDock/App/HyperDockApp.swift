import AppKit
import SwiftUI

@main
struct HyperDockApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // The app has no ordinary scenes: the status item owns the menu, the settings
        // window is opened on demand, and the preview bubble is an NSPanel. A Settings
        // scene would add an unwanted "Settings…" menu item to a menu bar we never show.
        Settings { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusController: StatusItemController?
    private var panelController: PreviewPanelController?
    /// Non-nil exactly when the app was composed. Every other delegate callback checks it,
    /// because what was never set up must not be torn down either.
    private var services: ServiceCoordinator?
    private let observers = NotificationObserverBag()

    var isComposed: Bool { services != nil }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !AppRuntime.isHostingUnitTests else { return }

        // Bound every Accessibility request for the lifetime of the process before any
        // AX call can be made. Only the system-wide element sets a real process default,
        // and it applies retroactively, so this one call covers everything.
        AXCore.installGlobalTimeout()

        // Agent app: no Dock tile, no menu bar.
        NSApp.setActivationPolicy(.accessory)

        let existingInstallation = Bundle.main.bundleIdentifier.flatMap {
            UserDefaults.standard.persistentDomain(forName: $0)
        } != nil
        Permissions.shared.refresh()
        DockTweaks.migrateLegacyOwnershipIfNeeded(existingInstallation: existingInstallation)
        SystemTiling.migrateLegacyOwnershipIfNeeded(existingInstallation: existingInstallation)
        BorrowedHotKeys.shared.giveBackAll()

        statusController = StatusItemController()
        DockTweaks.apply()

        let panels = PreviewPanelController()
        panelController = panels
        let manager = WindowManager()
        manager.availabilityHandler = { [weak self] available in
            self?.managerAvailabilityChanged(available)
        }
        let watcher = DockWatcher(panelController: panels, windowManager: manager)
        services = ServiceCoordinator([watcher, manager])

        let permissionObserver = NotificationCenter.default.addObserver(
            forName: Permissions.accessibilityDidChange,
            object: Permissions.shared,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reconcileAuthorization() }
        }
        observers.insert(permissionObserver, center: .default)

        Log.permissions.debug("""
            launch: accessibility=\(Permissions.shared.hasAccessibility) \
            screenRecording=\(Permissions.shared.hasScreenRecording) \
            bundle=\(Bundle.main.bundlePath, privacy: .public)
            """)

        // Accessibility alone is enough to run: it is what reads the Dock and controls
        // windows. Screen Recording only adds thumbnails and window titles, so its
        // absence degrades the bubble rather than disabling the feature.
        reconcileAuthorization()

        Permissions.shared.beginWatching()

        // First launch gets the welcome window instead of the settings pane. An agent app
        // that opens straight into a wall of preferences never explains what it is, and
        // the permissions it needs are the reason it appears to do nothing until granted.
        if !Preferences.shared.hasCompletedOnboarding {
            WelcomeWindowController.shared.show()
        } else if !Permissions.shared.requiredGranted {
            SettingsWindowController.shared.show(selecting: .general)
        }
    }

    /// Follows the event tap itself rather than `start()`'s answer: the window manager
    /// retries on its own, so the tap can appear or vanish long after that call returned.
    private func managerAvailabilityChanged(_ available: Bool) {
        SystemTiling.setManagerAvailable(available)
        guard available else { return }
        Task { await WindowIndex.shared.startTracking() }
    }

    private func reconcileAuthorization() {
        let isAuthorized = Permissions.shared.hasAccessibility
        services?.reconcile(isAuthorized: isAuthorized)
        // Granted, the manager reports for itself once its tap is really there.
        if !isAuthorized { SystemTiling.setManagerAvailable(false) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard let services else { return }
        observers.removeAll()
        services.reconcile(isAuthorized: false)
        Permissions.shared.stopWatching()
        BorrowedHotKeys.shared.giveBackAll()
        DockTweaks.restore()
        SystemTiling.setManagerAvailable(false)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard isComposed else { return }
        // Returning from System Settings refreshes both grants immediately; the slow
        // background permission check remains the fallback for an accessory app that
        // does not receive activation.
        Permissions.shared.refresh()
        reconcileAuthorization()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Opening HyperDock while it is already running brings the menu bar icon back.
    ///
    /// This is the documented way out of a hidden icon, so it has to work from a plain
    /// double-click in the Applications folder. Settings are opened too, since someone
    /// launching an already-running agent app is looking for its interface.
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows: Bool) -> Bool {
        guard isComposed else { return false }
        statusController?.showMenuBarIcon()
        if !hasVisibleWindows {
            SettingsWindowController.shared.show(selecting: .general)
        }
        return true
    }
}
