import AppKit
import CoreGraphics

/// Actions that act on an application rather than a specific window.
@MainActor
enum WindowActions {

    /// Asks an application to open a new window.
    ///
    /// Sent as a synthetic ⌘N to the target rather than driven through its File menu:
    /// menu structure and item titles vary per application and per language, whereas
    /// ⌘N is near-universal for this.
    static func newWindow(for application: NSRunningApplication) {
        // Only frontmost-ness is needed for the ⌘N below; gathering every window would be
        // a side effect nobody asked for.
        application.activate()

        Task {
            // A key event sent to an application that is not yet frontmost is dropped.
            _ = await waitUntil(timeout: .seconds(1)) { application.isActive }
            postKey(keyCode: 45 /* n */, flags: .maskCommand, to: application.processIdentifier)
        }
    }

    static func quit(_ application: NSRunningApplication) {
        application.terminate()
    }

    static func hide(_ application: NSRunningApplication) {
        application.hide()
    }

    /// Unhides the application, brings it forward and restores its minimised windows.
    ///
    /// Plain activation is deliberate. `.activateAllWindows` also orders surfaces that
    /// belong to no Space; Surge is one application that keeps several, and ordering them
    /// creates windows visible on the desktop but absent from Mission Control.
    static func showAllWindows(_ application: NSRunningApplication) {
        application.unhide()
        application.activate()

        let pid = application.processIdentifier
        Task {
            let windows = await WindowIndex.shared.windows(
                forPID: pid, preferences: .forActions)
            for window in windows where window.isMinimized {
                await AXCore.shared.setMinimized(false, window: window.id, pid: pid)
            }
        }
    }

    /// Minimises every window the application owns on the current Space.
    static func minimizeAllWindows(_ application: NSRunningApplication) {
        let pid = application.processIdentifier
        Task {
            let windows = await WindowIndex.shared.windows(
                forPID: pid, preferences: .forActions)
            for window in windowsToMinimize(windows) {
                await AXCore.shared.setMinimized(true, window: window.id, pid: pid)
            }
        }
    }

    /// Only what is on screen here: Accessibility cannot reach a window on another desktop,
    /// and one it happens to remember would be put away without the user seeing it.
    static func windowsToMinimize(_ windows: [WindowInfo]) -> [WindowInfo] {
        windows.filter { $0.isOnScreen && $0.isOnCurrentSpace && !$0.isMinimized }
    }

    /// Arranges every on-screen window this application has on the current Space into a
    /// grid filling the screen they are already on.
    ///
    /// Only windows that are actually on screen take part: a minimised or off-Space window
    /// has no place in a layout of what is in front of you, and moving it would silently
    /// un-minimise it.
    static func tileWindows(of application: NSRunningApplication) {
        let pid = application.processIdentifier
        Task {
            // In the user's preview order, which is the order the grid fills in.
            let windows = await WindowIndex.shared.windows(forPID: pid, preferences: .current())
                .filter { $0.isOnScreen && $0.isOnCurrentSpace }
            guard !windows.isEmpty else { return }

            // The screen is the one holding the first window, so a set already gathered on
            // one display is tiled there rather than jumping to wherever the pointer is.
            let count = windows.count
            let first = windows[0].frame
            let anchor = ScreenGeometry.appKitPoint(
                fromAccessibility: CGPoint(x: first.midX, y: first.midY))
            guard let screen = ScreenGeometry.screen(containing: anchor) else { return }
            let preferences = Preferences.shared
            let cells = WindowGrid.frames(count: count,
                                          in: screen.visibleFrame,
                                          fixedColumns: preferences.tileGridColumns,
                                          fixedRows: preferences.tileGridRows,
                                          gap: CGFloat(preferences.tileGridGap))
            guard !cells.isEmpty else { return }

            for (window, cell) in zip(windows, cells) {
                let target = ScreenGeometry.accessibilityRect(fromAppKit: cell)
                await AXCore.shared.setFrame(target, window: window.id, pid: pid)
            }
        }
    }

    /// Quits the application and opens it again once it is gone.
    ///
    /// Opening it any earlier only brings forward the copy that is quitting. The wait is
    /// long enough to answer a save dialog and no longer: a quit the user cancelled must
    /// not turn into a relaunch when they quit for good later.
    static func relaunch(_ application: NSRunningApplication) {
        guard let url = application.bundleURL, application.terminate() else { return }
        Task {
            guard await waitUntil(timeout: .seconds(30), every: .milliseconds(100), {
                application.isTerminated
            }) else {
                Log.windows.info("relaunch abandoned: the application did not quit")
                return
            }
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
    }

    /// Runs the action a Dock shortcut is bound to.
    static func perform(_ action: DockAction, on application: NSRunningApplication) {
        switch action {
        case .quitApp: quit(application)
        case .hideApp: hide(application)
        case .newWindow: newWindow(for: application)
        case .showAllWindows: showAllWindows(application)
        case .minimizeAllWindows: minimizeAllWindows(application)
        case .relaunchApp: relaunch(application)
        }
    }

    // MARK: - Key synthesis

    private static func postKey(keyCode: CGKeyCode,
                                flags: CGEventFlags,
                                to pid: pid_t) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }

        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        down?.flags = flags
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        up?.flags = flags

        down?.postToPid(pid)
        up?.postToPid(pid)
    }
}
