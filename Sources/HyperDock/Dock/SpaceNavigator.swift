import AppKit
import CoreGraphics

/// Takes the user to a window, crossing to its desktop first when it is on another one.
///
/// Owns the one navigation in progress. A trip can take seconds, and two at once pull the
/// user in different directions, so the latest click wins and the trip before it is wound
/// down first. Knows nothing about the bubble: whatever the user opens in the meantime is
/// not this type's to clear.
@MainActor
final class SpaceNavigator {
    private let trip = LatestOnly()
    private let hotKeys: BorrowedHotKeys

    init(hotKeys: BorrowedHotKeys = .shared) {
        self.hotKeys = hotKeys
    }

    /// - Parameter target: where the window can be reached, or nil when it already is.
    func go(to window: WindowInfo, via target: CGS.SpaceActivationTarget?) {
        trip.run { [self] in
            if let target,
               await !switchDesktops(to: target.space, windowID: target.windowID,
                                     pid: window.pid) {
                // Activation may have made the application create an unplaced replacement
                // even though the Dock declined to follow. Never force a quiet Space
                // switch; clean up that exact failure shape instead.
                await correctUnplacedSurface(pid: window.pid, expectedFrame: window.frame)
                return
            }
            guard !Task.isCancelled else { return }
            await raise(window)
            guard !Task.isCancelled else { return }
            await correctUnplacedSurface(pid: window.pid, expectedFrame: window.frame)
        }
    }

    /// Brings forward a window that is already on a desktop the user is looking at.
    func raiseInPlace(_ window: WindowInfo) {
        trip.run { [self] in await raise(window) }
    }

    func cancel() { trip.cancel() }

    /// Checks that selecting a preview did not leave the application showing a window
    /// that belongs to no Space, and goes to where its real window lives if it did.
    ///
    /// A window the window server places on no Space is not composited into any desktop.
    /// It is drawn over whichever desktop happens to be showing, Mission Control builds no
    /// tile for it — so it cannot be selected there — and it disappears the moment the
    /// user swipes to another desktop. That is exactly the shape of the reported failure:
    /// an application whose window lives on desktop 4 appearing on desktop 3, unselectable
    /// in Mission Control, and gone again after a swipe.
    ///
    /// Measured on Surge Dashboard, which retires its window and recreates it under a new
    /// id, leaving the replacement unplaced. Nothing in the selection path can prevent an
    /// application from doing that, so this checks the result instead of the intent.
    ///
    /// Runs once. Correcting a correction would be a loop, and the second reading is no
    /// more trustworthy than the first.
    private func correctUnplacedSurface(pid: pid_t, expectedFrame: CGRect) async {
        // Let the application settle: it may still be putting its window up.
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }

        var unplacedSurface: CGS.RawWindow?

        for entry in CGS.applicationWindows(pid: pid) {
            guard entry.layer == 0, entry.isOnScreen else { continue }
            let spaces = CGS.spaces(forWindow: entry.id)
            // Menu-bar strips and other slivers are always unplaced and always on screen;
            // they are not what the user clicked a preview to see. A separate legitimate
            // window on this Space must not suppress a matching ghost.
            guard spaces.isEmpty,
                  entry.frame.width >= 200,
                  entry.frame.height >= 200,
                  CGS.framesDescribeSameSurface(entry.frame, expectedFrame)
            else { continue }
            if let existing = unplacedSurface,
               existing.frame.width * existing.frame.height
                    >= entry.frame.width * entry.frame.height { continue }
            unplacedSurface = entry
        }

        guard let ghost = unplacedSurface else { return }
        guard let target = CGS.activationTargetToReach(window: ghost.id, pid: pid) else {
            return
        }

        guard await switchDesktops(to: target.space, windowID: target.windowID, pid: pid)
        else { return }
        _ = await AXCore.shared.raise(window: target.windowID, pid: pid,
                                      fallbackActivate: false)
    }

    /// Crosses to another desktop the way the system itself would.
    ///
    /// Not via `CGSManagedDisplaySetCurrentSpace` when it can be helped. That call moves
    /// the window server's compositing and bookkeeping but never tells the Dock, which
    /// owns Spaces: after a quiet switch the Dock still believes the user is on the old
    /// desktop, so Mission Control presents the old desktop's windows — with the newly
    /// shown window visibly floating on screen yet absent from Mission Control's model
    /// and impossible to select there. Measured directly: after quiet switches, Mission
    /// Control's tile list stayed the old desktop's regardless of what was on screen.
    ///
    /// The route the Dock respects is its own activation follow-through: activating an
    /// application whose main window lives on another Space makes the Dock itself perform
    /// the full transition. So: make the clicked window the application's main window,
    /// yield activation to it — the panel click made this process active, and since
    /// macOS 14 activation is cooperative, the explicit yield is what entitles the target
    /// to take over — and let the Dock drive. A failed follow (for example, when
    /// activation follow is disabled by the user) is reported to the caller; silently
    /// changing WindowServer state is not a safe fallback.
    private func switchDesktops(to destination: CGS.SpaceID,
                                windowID: CGWindowID,
                                pid: pid_t) async -> Bool {
        // Activation follow only fires when activating the application gives the Dock a
        // reason to switch. An application that already has a window on a Space the user
        // is looking at gives it none: the Dock treats the application as "present" and
        // the activation merely raises that nearby window — measured on Sublime Text,
        // four windows with one on the current desktop, where every click on an
        // off-desktop card activated in place and went nowhere. For that topology, skip
        // the doomed attempt (it fronts the wrong window during its 1.5 s wait) and go
        // straight to the route that works regardless of topology.
        if !hasWindowOnVisibleSpace(pid: pid) {
            _ = await AXCore.shared.designateMain(window: windowID, pid: pid)
            if let application = NSRunningApplication(processIdentifier: pid) {
                // An application that is already active receives no activation event,
                // and with no event the Dock has nothing to follow. Pulling activation
                // back to this process first (best effort) makes the yield a real change.
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                    NSApp.activate()
                }
                NSApp.yieldActivation(to: application)
                application.activate()
            }
            await Self.awaitSpace(destination, timeout: .milliseconds(1500))
            if CGS.isCurrent(space: destination) {
                return true
            }
            guard !Task.isCancelled else { return false }
        }

        // The desktop's own symbolic hotkey, posted with the hotkey temporarily
        // enabled: the Dock performs the same native slide the activation follow gets,
        // so a pinned application switches exactly as smoothly as an unpinned one.
        if await switchViaDesktopHotKey(to: destination) {
            return true
        }
        guard !Task.isCancelled else { return false }

        // Last resort — press the destination's button in Mission Control's Spaces Bar.
        // Fully Dock-managed and always available, but Mission Control is visible for a
        // moment, so it only runs when the hotkey route cannot serve (a desktop past 16,
        // or the SPI going away).
        return await switchViaMissionControl(to: destination)
    }

    /// Switches desktops through the system's "Switch to Desktop N" hotkey.
    ///
    /// The hotkey exists for every desktop whether or not the user has bound it; it is
    /// enabled just long enough to post its own key combination and then restored, so a
    /// user who keeps it disabled never sees it active. Unlike the Mission Control
    /// arrow keys, a numbered desktop hotkey accepts posted events — measured on this
    /// machine — and the Dock drives the full animated transition itself.
    private func switchViaDesktopHotKey(to destination: CGS.SpaceID) async -> Bool {
        guard let number = CGS.globalDesktopNumber(of: destination),
              let hotKey = CGS.desktopHotKeyID(forGlobalDesktop: number),
              let binding = CGS.symbolicHotKeyBinding(hotKey)
        else { return false }

        return await hotKeys.withEnabled(hotKey) {
            let down = CGEvent(keyboardEventSource: nil, virtualKey: binding.key, keyDown: true)
            down?.flags = binding.flags
            let up = CGEvent(keyboardEventSource: nil, virtualKey: binding.key, keyDown: false)
            up?.flags = binding.flags
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)

            await Self.awaitSpace(destination, timeout: .milliseconds(1200))
            return CGS.isCurrent(space: destination)
        }
    }

    /// Whether the application owns a regular on-screen window on any Space the user is
    /// currently looking at — the topology that defeats activation follow.
    private func hasWindowOnVisibleSpace(pid: pid_t) -> Bool {
        let visible = CGS.currentSpaces()
        for window in CGS.applicationWindows(pid: pid) {
            guard window.layer == 0, window.isOnScreen,
                  window.frame.width >= 200, window.frame.height >= 200 else { continue }
            if CGS.spaces(forWindow: window.id).contains(where: { visible.contains($0) }) {
                return true
            }
        }
        return false
    }

    private func switchViaMissionControl(to destination: CGS.SpaceID) async -> Bool {
        guard let target = Self.desktopPosition(of: destination) else { return false }

        let missionControl = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
        _ = try? await NSWorkspace.shared.openApplication(
            at: missionControl, configuration: NSWorkspace.OpenConfiguration())
        // In a task of its own, so that a cancelled trip still learns whether Mission
        // Control came up and closes it again below.
        let presentation = Task {
            await waitUntil(timeout: .milliseconds(1500), every: .milliseconds(50)) {
                MissionControlDetector.isActive
            }
        }
        guard await presentation.value else { return false }
        // Let the entrance animation finish. A press during it nominally succeeds but
        // the Dock treats it as "leave Mission Control", exiting back to the desktop it
        // came from — measured: press returned success, Mission Control closed, and the
        // desktop never changed. 600 ms measured as still too early; two seconds switched
        // reliably. The backdrop this is timed from appears at the *start* of the entrance
        // animation, so most of the wait is the animation itself.
        try? await Task.sleep(for: .milliseconds(2000))

        let displayFrame = Self.displayFrame(forIdentifier: target.display)
        // A newer click cancels this one, and then only the clean-up below is left to do.
        for _ in 0..<2 where !Task.isCancelled {
            let pressed = await AXCore.shared.pressMissionControlDesktopButton(
                number: target.number, within: displayFrame)
            if pressed {
                await Self.awaitSpace(destination, timeout: .milliseconds(900))
                if CGS.isCurrent(space: destination) { return true }
            }
            try? await Task.sleep(for: .milliseconds(300))
        }

        // Nothing landed. If Mission Control is somehow still up, toggle it away rather
        // than stranding the user inside it.
        if MissionControlDetector.isActive {
            _ = try? await NSWorkspace.shared.openApplication(
                at: missionControl, configuration: NSWorkspace.OpenConfiguration())
        }
        return CGS.isCurrent(space: destination)
    }

    /// The user-visible position of a Space: its display and per-display desktop number.
    private static func desktopPosition(of space: CGS.SpaceID) -> (display: String, number: Int)? {
        for display in CGS.managedDisplaySpaces() {
            if let entry = display.spaces.first(where: { $0.id == space }), entry.type == 0 {
                return (display.displayIdentifier, entry.number)
            }
        }
        return nil
    }

    /// A display's frame in top-left-origin coordinates, resolved from the UUID string
    /// the Space topology uses.
    private static func displayFrame(forIdentifier identifier: String) -> CGRect? {
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[
                    NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue()
            else { continue }
            if CFUUIDCreateString(nil, uuid) as String == identifier {
                return ScreenGeometry.accessibilityRect(fromAppKit: screen.frame)
            }
        }
        return nil
    }

    /// Polls until a Space is the one showing, or gives up.
    ///
    /// Bounded: if the switch does not take — it silently does not, for a Space on a
    /// display that has since been unplugged — the click still has to do something rather
    /// than hang on to the user's pointer.
    private static func awaitSpace(_ space: CGS.SpaceID,
                                   timeout: Duration = .milliseconds(1200)) async {
        _ = await waitUntil(timeout: timeout) { CGS.isCurrent(space: space) }
    }

    private func raise(_ window: WindowInfo) async {
        let raised = await AXCore.shared.raise(window: window.id, pid: window.pid,
                                               fallbackActivate: false)
        guard !raised, !Task.isCancelled else { return }
        Log.dock.error("could not raise window \(window.id)")

        // The clicked window could not be reached at all. Before falling back to a bare
        // activation, go to a *real* window of the same application: activation is what
        // some applications answer by putting a window on whichever desktop is showing —
        // measured on Surge, whose dashboard lives on one desktop but appeared on the one
        // being looked at, untouchable in Mission Control because the surface it conjured
        // belongs to no Space. A placed sibling is something the user can actually be
        // taken to.
        //
        // Largest first: the application's principal window, not a stray dialog.
        let sibling = CGS.applicationWindows(pid: window.pid)
            .filter { candidate in
                candidate.id != window.id && candidate.layer == 0
                    && candidate.frame.width >= 200 && candidate.frame.height >= 200
                    && !CGS.spaces(forWindow: candidate.id).isEmpty
            }
            .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }

        if let sibling {
            if let destination = CGS.spaceToReach(window: sibling.id) {
                guard await switchDesktops(to: destination, windowID: sibling.id,
                                           pid: window.pid) else { return }
            }
            if await AXCore.shared.raise(window: sibling.id, pid: window.pid,
                                         fallbackActivate: false) {
                return
            }
        }

        guard !Task.isCancelled else { return }
        // Nothing of this application is reachable as a window; bringing the process
        // forward is all that is left.
        _ = NSRunningApplication(processIdentifier: window.pid)?.activate()
    }
}
