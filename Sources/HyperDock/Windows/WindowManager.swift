import AppKit
import CoreGraphics

/// Receives keyboard input on behalf of an open preview bubble.
///
/// The bubble lives in a non-activating panel, so a non-frontmost agent app never gets
/// key events through the responder chain — they have to come from the event tap. This
/// protocol is the seam: `WindowManager` owns the tap and knows nothing about bubbles,
/// and only consumes keys while something is actually registered here.
@MainActor
protocol BubbleKeyboardHandling: AnyObject {
    var isAcceptingKeys: Bool { get }
    /// Returns true when the key was consumed.
    func handleKey(_ key: BubbleKey) -> Bool
}

nonisolated enum BubbleKey: Sendable {
    case left, right, up, down
    case confirm
    case dismiss
    case closeWindow
}

/// Moving, resizing and snapping windows from anywhere on screen, plus keyboard input
/// for the preview bubble.
///
/// Driven by a `CGEventTap`, which carries one hard rule: **the callback must never
/// block.** It runs on the event delivery path, and the WindowServer disables any tap
/// that overruns — measured here, the budget is exactly 1.000 s. It never makes an
/// Accessibility call: that is a synchronous MIG RPC into another process, and it is what
/// crashed HyperDock 1.8.
///
/// **The tap runs on its own thread**, not on the main run loop, where the rule above
/// really meant "the main thread must never be busy". `WindowTapPolicy` decides there from
/// a snapshot this type publishes; what it decides arrives here as a `WindowTapAction`,
/// after the event has already been answered. So nothing below may assume it can still
/// affect whether an event is swallowed.
@MainActor
final class WindowManager {
    /// Every event the tap must receive. Kept as one contract so UI-supported inputs
    /// cannot be added to dispatch while silently omitted from registration.
    nonisolated static let eventMask: CGEventMask =
        (1 << CGEventType.leftMouseDown.rawValue) |
        (1 << CGEventType.leftMouseDragged.rawValue) |
        (1 << CGEventType.leftMouseUp.rawValue) |
        (1 << CGEventType.rightMouseDown.rawValue) |
        (1 << CGEventType.otherMouseDown.rawValue) |
        (1 << CGEventType.keyDown.rawValue) |
        (1 << CGEventType.scrollWheel.rawValue)

    private let tapState = WindowTapState()
    private lazy var tap = WindowTap(state: tapState) { [weak self] action in
        self?.perform(action)
    }
    private let overlay = SnapOverlay()

    /// What the pointer is currently doing to a window.
    private enum Gesture {
        case none
        /// Waiting for the asynchronous hit test that identifies the grabbed window.
        case resolving(origin: CGPoint, mode: WindowDragMode)
        case active(window: AXCore.HitWindow, origin: CGPoint, startFrame: CGRect,
                    mode: WindowDragMode)
        /// The mouse-down was swallowed but there turned out to be no window to drag.
        ///
        /// The rest of the press still has to be swallowed. The application underneath
        /// never saw the down, and handing it the drags and the up on their own gives it
        /// a release with no press — which some applications read as a click.
        case consumed
    }

    private var gesture: Gesture = .none {
        didSet { restartWatchdog() }
    }

    /// Identifies one press, so a hit test that outlives its gesture cannot act on the
    /// next one. Without it, a press released before its hit test returned and followed by
    /// a second press had the *first* window attached to the second drag — and a failed
    /// first lookup ended the second gesture outright. Issued by the tap, which is the
    /// only place a press begins.
    private var gestureSerial: UInt = 0
    private var currentZone: SnapZone?
    private var zoneEnteredAt: Date?

    /// Clears a gesture that never saw its mouse-up.
    ///
    /// Several paths can lose the release — the tap being disabled mid-drag, a modal grab
    /// taking over, a fast user switch. The tap bounds its own half without this actor's
    /// help (`WindowTapPolicy.hasExpired`); this clears the overlay and the writer.
    private var watchdog: Task<Void, Never>?

    /// Serialises the Accessibility writes a drag produces.
    ///
    /// One unstructured task per drag event would let writes land out of order on the
    /// cooperative pool and the window would visibly jitter backwards. Instead each drag
    /// event replaces a pending target and one worker applies the most recent one; the
    /// intermediate positions are worthless anyway.
    private var pendingFrame: CGRect?
    private var pendingTarget: (id: CGWindowID, pid: pid_t)?
    /// For a resize grabbed from the left or top, the edges that must not move. See
    /// `ResizeAnchor`.
    private var pendingAnchor: ResizeAnchor?
    private var frameWriter: Task<Void, Never>?

    /// Receives the keys the tap took on the bubble's behalf.
    weak var keyboardTarget: (any BubbleKeyboardHandling)?

    /// Called when a Dock icon is clicked — with the bound action, or nil when the click
    /// was left to the Dock. Supplied by the coordinator that knows about the bubble.
    var dockClickHandler: ((_ bound: (action: DockAction, bundleURL: URL)?) -> Void)?

    /// Called for scrolls landing on the preview bubble, with the location and the
    /// vertical and horizontal deltas.
    var bubbleScrollHandler: ((CGPoint, Int64, Int64) -> Void)?

    /// Describes what is on screen for the tap to hit-test against. One producer rather
    /// than a setter per field, so the health check can re-assert all of it and a missed
    /// `publishInterface()` costs a fraction of a second instead of lasting.
    var interfaceProvider: (() -> WindowTapInterface)? {
        didSet { publishInterface() }
    }

    /// Told when the tap starts or stops being there, including when the health check is
    /// what changed it.
    var availabilityHandler: ((Bool) -> Void)?
    private var reportedAvailability: Bool?

    /// Drives `ensureAlive()`, which is the only thing that can notice a tap the system
    /// has killed outright.
    private var healthTimer: Timer?

    /// True while the current outage has already been reported. The retry runs four times
    /// a second, and unconditional logging would trade a dead tap for a log flood.
    private var loggedOutage = false
    private var isObservingPreferences = false

    // MARK: - Lifecycle

    @discardableResult
    func start() -> Bool {
        // First, ahead of anything that can fail: the timer is what turns a failed install
        // into "try again shortly", so it must not depend on the install succeeding.
        startHealthChecks()
        if !isObservingPreferences {
            isObservingPreferences = true
            observePreferences()
        }
        ensureAlive()
        return tap.exists
    }

    func stop() {
        healthTimer?.invalidate()
        healthTimer = nil
        tap.uninstall()
        loggedOutage = false
        reportedAvailability = nil
        scrollResolutionTask?.cancel()
        scrollResolutionTask = nil
        endGesture()
        tapState.clearInput()
    }

    /// Re-enables a disabled tap, and rebuilds one that will not come back.
    ///
    /// A timeout announces itself and the callback handles it. Revoking Accessibility
    /// kills the port with no event at all, and one that was re-granted between two
    /// permission polls used to leave the tap dead until relaunch.
    private func ensureAlive() {
        tapState.publish(preferences: .current())
        publishInterface()

        guard tap.exists else {
            install()
            return
        }
        guard !tap.isEnabled else {
            loggedOutage = false
            reportAvailability(true)
            return
        }

        logOutage("event tap was found disabled; re-enabling")
        // The release of any drag in flight was almost certainly among the events missed.
        tapState.clearInput()
        endGesture()
        tap.reenable()
        guard !tap.isEnabled else {
            reportAvailability(true)
            return
        }
        tap.uninstall()
        install()
    }

    private func install() {
        // Live, not `Permissions.hasAccessibility`: that is refreshed every 15 s, and
        // checked up front because a nil from tapCreate does not say why.
        guard AXCore.isTrusted else {
            logOutage("no event tap: Accessibility is not granted")
            reportAvailability(false)
            return
        }
        guard tap.install(mask: Self.eventMask) else {
            logOutage("could not create the event tap; Accessibility may have been revoked")
            reportAvailability(false)
            return
        }
        reportAvailability(true)
    }

    private func logOutage(_ reason: String) {
        guard !loggedOutage else { return }
        loggedOutage = true
        Log.windows.error("\(reason, privacy: .public)")
    }

    private func reportAvailability(_ available: Bool) {
        guard reportedAvailability != available else { return }
        reportedAvailability = available
        availabilityHandler?(available)
    }

    private func startHealthChecks() {
        guard healthTimer == nil else { return }
        // `.common`: a timer in `.default` alone stops while a menu is tracking or an
        // alert is up. The interval is the length of the outage it can leave unnoticed.
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.ensureAlive() }
        }
        RunLoop.main.add(timer, forMode: .common)
        healthTimer = timer
    }

    // MARK: - Publishing to the tap

    /// Republishes as soon as a setting changes. Observation rather than a hook in every
    /// setter, so a setting added to `WindowTapPreferences.current()` is covered by being
    /// read there. Writes from outside the process are caught by the health check.
    private func observePreferences() {
        withObservationTracking {
            tapState.publish(preferences: .current())
        } onChange: { [weak self] in
            // Fires before the value changes, hence the hop before reading again.
            Task { @MainActor in self?.observePreferences() }
        }
    }

    func publishInterface() {
        tapState.publish(interface: interfaceProvider?() ?? WindowTapInterface())
    }

    // MARK: - Tap actions

    /// Carries out what the tap decided. The event itself is long gone.
    private func perform(_ action: WindowTapAction) {
        // Queued before `stop()` or a teardown: there is nothing left to act for.
        guard tap.exists else { return }

        switch action {
        case .openSettings:
            SettingsWindowController.shared.show(selecting: .general)

        case .bubbleKey(let key):
            if let target = keyboardTarget, target.isAcceptingKeys { _ = target.handleKey(key) }

        case .bubbleScroll(let location, let deltaX, let deltaY):
            bubbleScrollHandler?(location, deltaY, deltaX)

        case .tileFrontmostWindows:
            guard let front = NSWorkspace.shared.frontmostApplication else { return }
            WindowActions.tileWindows(of: front)

        case .keyboardSnap(let zone):
            Task { await snapFrontmostWindow(to: zone) }

        case .dockItemClicked:
            dockClickHandler?(nil)

        case .dockShortcut(let action, let bundleURL):
            dockClickHandler?((action, bundleURL))

        case .beginGesture(let serial, let mode, let origin):
            // Whatever an earlier press left behind — its release was lost, or this one
            // would not have been taken as new.
            endGesture()
            gestureSerial = serial
            gesture = .resolving(origin: origin, mode: mode)
            resolveWindow(at: origin, mode: mode, serial: serial)

        case .drag(let serial, let location):
            guard serial == gestureSerial,
                  case .active(let window, let origin, let startFrame, let mode) = gesture
            else { return }
            applyDrag(window: window, origin: origin, startFrame: startFrame,
                      mode: mode, current: location)

        case .release(let serial, let location):
            guard serial == gestureSerial else { return }
            finishGesture(at: location)

        case .abandonGesture(let serial):
            guard serial == gestureSerial else { return }
            endGesture()

        case .resolveTitleBarScroll(let location, let deltaX, let deltaY):
            resolveTitleBarScroll(at: location, deltaX: deltaX, deltaY: deltaY)

        case .tapInterrupted:
            // Only what began before the interruption. A press taken since has its own
            // action queued behind this one, and a serial this has not seen.
            endGesture()
        }
    }

    // MARK: - Gesture handling

    /// Whether some press can start a move drag at all — the gesture edge snapping rides on.
    ///
    /// Mirrors `WindowTapPolicy.dragMode`: resize is matched first, so a move combination
    /// equal to an enabled resize combination can never be reached.
    static func isMoveDragReachable(moveEnabled: Bool,
                                    moveModifiers: ModifierCombo,
                                    resizeEnabled: Bool,
                                    resizeModifiers: ModifierCombo) -> Bool {
        guard moveEnabled, !moveModifiers.isEmpty else { return false }
        return !(resizeEnabled && resizeModifiers == moveModifiers)
    }

    private func resolveWindow(at origin: CGPoint, mode: WindowDragMode, serial: UInt) {
        Task { [weak self] in
            let hit = await AXCore.shared.window(at: origin)
            await MainActor.run {
                guard let self else { return }
                // A mouse-up may have already landed while the hit test was running, and
                // another press may have begun since; either way this answer is stale.
                guard serial == self.gestureSerial, case .resolving = self.gesture else { return }
                guard let hit else {
                    self.gesture = .consumed
                    self.tapState.setGesturePhase(.consumed, serial: serial)
                    return
                }
                self.gesture = .active(window: hit, origin: origin,
                                       startFrame: hit.frame, mode: mode)
                self.tapState.setGesturePhase(.active, serial: serial)
            }
        }
    }

    private func applyDrag(window: AXCore.HitWindow,
                           origin: CGPoint,
                           startFrame: CGRect,
                           mode: WindowDragMode,
                           current: CGPoint) {
        let dx = current.x - origin.x
        let dy = current.y - origin.y

        var target = startFrame
        var anchor: ResizeAnchor?
        switch mode {
        case .move:
            target.origin.x += dx
            target.origin.y += dy

        case .resize:
            (target, anchor) = Self.resizedFrame(
                from: startFrame, grabbedAt: origin, dx: dx, dy: dy,
                minimum: CGSize(width: 120, height: 80))
        }

        enqueueFrame(target, anchor: anchor, for: window)

        guard mode == .move, Preferences.shared.snapOnDragToEdge else { return }
        updateSnapPreview(pointer: current)
    }

    /// The edges a resize grabbed from the left or the top must keep where they are.
    ///
    /// Growing from the left is written as "move the origin, change the width", and that
    /// is only right if the application accepts the width. One with a minimum size answers
    /// a narrower request with its minimum while keeping the new origin, so the right edge
    /// — which the user never touched — slid right by the difference, and kept sliding on
    /// every drag event past the minimum.
    nonisolated struct ResizeAnchor: Equatable {
        /// The right edge to hold, when the left edge is the one being dragged.
        var maxX: CGFloat?
        /// The bottom edge to hold (Accessibility y grows downward), when the top is.
        var maxY: CGFloat?
    }

    /// The frame a resize drag asks for, and which edges it must hold.
    ///
    /// Resize from the quadrant the user grabbed, so the opposite corner stays put.
    /// Growing only from the top-left — as a naive implementation does — means every drag
    /// behaves as if the bottom-right corner were grabbed, which fights the user whenever
    /// they started anywhere else.
    nonisolated static func resizedFrame(from startFrame: CGRect,
                                         grabbedAt origin: CGPoint,
                                         dx: CGFloat, dy: CGFloat,
                                         minimum: CGSize) -> (CGRect, ResizeAnchor?) {
        var target = startFrame
        var anchor = ResizeAnchor()
        let grabbedRight = origin.x > startFrame.midX
        let grabbedBottom = origin.y > startFrame.midY

        if grabbedRight {
            target.size.width = max(minimum.width, startFrame.width + dx)
        } else {
            let width = max(minimum.width, startFrame.width - dx)
            target.origin.x = startFrame.maxX - width
            target.size.width = width
            anchor.maxX = startFrame.maxX
        }
        // Accessibility y grows downward, so "bottom" is the larger y.
        if grabbedBottom {
            target.size.height = max(minimum.height, startFrame.height + dy)
        } else {
            let height = max(minimum.height, startFrame.height - dy)
            target.origin.y = startFrame.maxY - height
            target.size.height = height
            anchor.maxY = startFrame.maxY
        }
        return (target, anchor == ResizeAnchor() ? nil : anchor)
    }

    /// Where a window has to go so the held edges stay put at the size it actually took.
    nonisolated static func reanchored(_ applied: CGRect, to anchor: ResizeAnchor) -> CGRect {
        var frame = applied
        if let maxX = anchor.maxX { frame.origin.x = maxX - applied.width }
        if let maxY = anchor.maxY { frame.origin.y = maxY - applied.height }
        return frame
    }

    /// Coalesces frame writes so only the latest target is ever applied.
    private func enqueueFrame(_ frame: CGRect, anchor: ResizeAnchor? = nil,
                              for window: AXCore.HitWindow) {
        pendingFrame = frame
        pendingAnchor = anchor
        pendingTarget = (window.id, window.pid)
        guard frameWriter == nil else { return }

        frameWriter = Task { [weak self] in
            while true {
                // A writer cancelled by `endGesture` must stop here, and must not touch
                // `frameWriter` on the way out: by the time its last write returns, the
                // next gesture may have started a writer of its own, and clearing the
                // reference to it let a third writer start alongside — two loops applying
                // frames concurrently, landing out of order.
                guard !Task.isCancelled, let self else { return }
                guard let frame = self.pendingFrame, let target = self.pendingTarget else {
                    self.frameWriter = nil
                    return
                }
                let anchor = self.pendingAnchor
                self.pendingFrame = nil
                self.pendingAnchor = nil
                let applied = await AXCore.shared.setFrame(frame, window: target.id,
                                                           pid: target.pid)
                guard !Task.isCancelled else { return }
                // The application chose a different size — a minimum, or a terminal
                // rounding to whole character cells — so put the held edges back where the
                // user left them. Not remembered as a floor: a size rounded up to a cell is
                // no lower bound, and treating it as one stopped such a window shrinking.
                // A newer drag event supersedes the correction, since it is written next.
                guard let anchor, let applied, self.pendingFrame == nil,
                      abs(applied.width - frame.width) > 0.5
                        || abs(applied.height - frame.height) > 0.5
                else { continue }
                let corrected = Self.reanchored(applied, to: anchor)
                if corrected.origin != applied.origin {
                    await AXCore.shared.setFrame(corrected, window: target.id, pid: target.pid)
                }
            }
        }
    }

    /// Tracks which snap zone the pointer is in, honouring the two configured delays.
    ///
    /// Driven by a timer rather than only by drag events: a user who moves to the edge
    /// and then holds perfectly still generates no further events, and a delay that only
    /// advanced on movement would never elapse for them.
    private var zoneTimer: Timer?

    private func updateSnapPreview(pointer: CGPoint) {
        let appKitPoint = ScreenGeometry.appKitPoint(fromAccessibility: pointer)
        guard let screen = ScreenGeometry.screen(containing: appKitPoint),
              let zone = SnapZone.zone(forPointerAt: appKitPoint, in: screen) else {
            clearZone()
            return
        }

        if zone != currentZone {
            currentZone = zone
            zoneEnteredAt = Date()
            overlay.hide()
            scheduleZoneCheck(zone: zone, screen: screen, pointer: appKitPoint)
            return
        }
        evaluateZone(zone: zone, screen: screen, pointer: appKitPoint)
    }

    private func scheduleZoneCheck(zone: SnapZone, screen: NSScreen, pointer: CGPoint) {
        zoneTimer?.invalidate()
        let required = requiredDelay(pointer: pointer, screen: screen)
        // Resolve the rect now: `NSScreen` is not Sendable and must not be captured into
        // the timer's closure, whereas a `CGRect` crosses freely.
        let destination = zone.frame(in: screen)
        zoneTimer = Timer.scheduledTimer(withTimeInterval: required + 0.01, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.currentZone == zone else { return }
                self.overlay.show(at: destination)
            }
        }
    }

    private func evaluateZone(zone: SnapZone, screen: NSScreen, pointer: CGPoint) {
        guard let entered = zoneEnteredAt else { return }
        let required = requiredDelay(pointer: pointer, screen: screen)
        guard Date().timeIntervalSince(entered) >= required else { return }
        overlay.show(at: zone.frame(in: screen))
    }

    /// Two delays, as the original has: a longer one for merely being near the border,
    /// and a shorter one for sitting exactly on it.
    private func requiredDelay(pointer: CGPoint, screen: NSScreen) -> TimeInterval {
        let area = screen.frame
        let onExactBorder = pointer.x <= area.minX + 1 || pointer.x >= area.maxX - 1
            || pointer.y <= area.minY + 1 || pointer.y >= area.maxY - 1
        return onExactBorder
            ? Preferences.shared.snapDelayExactBorder
            : Preferences.shared.snapDelayNearBorder
    }

    private func clearZone() {
        currentZone = nil
        zoneEnteredAt = nil
        zoneTimer?.invalidate()
        zoneTimer = nil
        overlay.hide()
    }

    private func finishGesture(at location: CGPoint) {
        let snapping: (AXCore.HitWindow, SnapZone)?
        if case .active(let window, _, _, .move) = gesture,
           overlay.isVisible, let zone = currentZone {
            snapping = (window, zone)
        } else {
            snapping = nil
        }

        endGesture()

        guard let (window, zone) = snapping else { return }
        // Where the button came up, not `NSEvent.mouseLocation`: this runs some time after
        // the release, and the pointer may have crossed to another display since.
        guard let screen = ScreenGeometry.screen(
            containing: ScreenGeometry.appKitPoint(fromAccessibility: location)) else { return }
        let target = ScreenGeometry.accessibilityRect(fromAppKit: zone.frame(in: screen))
        Task { await AXCore.shared.setFrame(target, window: window.id, pid: window.pid) }
    }

    /// The single teardown path, so no field is ever left behind.
    private func endGesture() {
        // By serial, so a press the tap has taken since is left alone.
        tapState.endGesture(serial: gestureSerial)
        gesture = .none
        pendingFrame = nil
        pendingTarget = nil
        pendingAnchor = nil
        frameWriter?.cancel()
        frameWriter = nil
        watchdog?.cancel()
        watchdog = nil
        clearZone()
    }

    /// Arms the stuck-gesture timer.
    ///
    /// It asks the hardware before giving up on a gesture. A plain ten-second timeout also
    /// fired on a drag that was simply long — a window being nudged into place, or held
    /// still while the user decided — and cut it off mid-air: the window stopped following
    /// the pointer, and the rest of the press, whose down had been swallowed, went to the
    /// application underneath as drags and a release it never saw begin. A button that is
    /// still physically down means the release has not been lost, so the gesture is fine.
    private func restartWatchdog() {
        watchdog?.cancel()
        guard !isIdle else { watchdog = nil; return }
        watchdog = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                guard let self, !self.isIdle else { return }
                // Not `.combinedSessionState` alone: it never learns of a press the tap
                // swallowed, so asking it cut every drag off at ten seconds after all.
                if WindowTap.isLeftButtonDown {
                    continue
                }
                Log.windows.error("gesture watchdog fired; releasing a stuck drag")
                self.endGesture()
                return
            }
        }
    }

    private var isIdle: Bool {
        if case .none = gesture { return true }
        return false
    }

    // MARK: - Keyboard

    nonisolated static func bubbleKey(keyCode: Int64, flags: CGEventFlags) -> BubbleKey? {
        let combo = ModifierCombo(eventFlags: flags)
        switch keyCode {
        case 123 where combo.isEmpty: return .left
        case 124 where combo.isEmpty: return .right
        case 126 where combo.isEmpty: return .up
        case 125 where combo.isEmpty: return .down
        // Each pattern needs its own `where`: written `case 36, 76 where combo.isEmpty`
        // the condition binds only to the last one, so a *modified* Return was taken as
        // a confirm and swallowed while the bubble was open.
        case 36 where combo.isEmpty, 76 where combo.isEmpty: return .confirm
        // Unmodified only, like the rest: ⌘⌥Esc is Force Quit, and swallowing it while a
        // bubble was open took away the way out of a hung application.
        case 53 where combo.isEmpty: return .dismiss       // Escape
        case 13 where combo == [.command]: return .closeWindow  // Cmd-W
        default: return nil
        }
    }

    // MARK: - Title-bar scrolling

    private var scrollResolutionTask: Task<Void, Never>?

    /// Scrolling on a window's title bar snaps it (vertical) or moves it between Spaces
    /// (horizontal).
    ///
    /// Only the title bar, so scrolling inside a document is untouched: the strip is
    /// resolved from the window's own frame, and the event is passed straight through
    /// whenever the pointer is anywhere else. The tap has already throttled the burst and
    /// let this event go; what is decided here governs the next one.
    private func resolveTitleBarScroll(at location: CGPoint, deltaX: Int64, deltaY: Int64) {
        guard scrollResolutionTask == nil else { return }
        scrollResolutionTask = Task { [weak self] in
            defer {
                self?.scrollResolutionTask = nil
                self?.tapState.finishTitleBarResolution()
            }
            guard let hit = await AXCore.shared.window(at: location) else {
                guard !Task.isCancelled else { return }
                self?.tapState.noteTitleBar(isOver: false)
                return
            }
            guard !Task.isCancelled else { return }
            // The title bar is the top ~28 pt of the window, in Accessibility's
            // top-left-origin space.
            let titleBar = CGRect(x: hit.frame.minX, y: hit.frame.minY,
                                  width: hit.frame.width, height: 28)
            guard titleBar.contains(location) else {
                self?.tapState.noteTitleBar(isOver: false)
                return
            }
            self?.tapState.noteTitleBar(isOver: true,
                                        actedAt: ProcessInfo.processInfo.systemUptime)
            await self?.applyScroll(to: hit, deltaX: deltaX, deltaY: deltaY)
        }
    }

    /// Scrolling a title bar snaps the window.
    ///
    /// A sideways flick used to send the window to the neighbouring Space. It cannot: on
    /// macOS 26 an unprivileged process cannot move another application's window between
    /// Spaces at all. Measured against a TextEdit window, three routes were tried and all
    /// three left it exactly where it was — `CGSMoveWindowsToManagedSpace` on our own
    /// connection and on the owning application's (obtained via `CGSGetConnectionIDForPSN`,
    /// which resolved correctly), and `CGSSetWindowListWorkspace`, which at least had the
    /// decency to return error 1006. The first two return `void`, so nothing could tell
    /// the gesture it had failed and it silently did nothing.
    ///
    /// Sideways therefore snaps to the left or right half, which pairs with up and down
    /// maximising and restoring, and — unlike the Space move — actually happens.
    private func applyScroll(to hit: AXCore.HitWindow, deltaX: Int64, deltaY: Int64) async {
        // Horizontal wins when the gesture is clearly sideways, so a diagonal flick does
        // not do both.
        let zone: SnapZone
        if abs(deltaX) > abs(deltaY) {
            zone = deltaX < 0 ? .right : .left
        } else {
            zone = deltaY > 0 ? .maximize : .centre
        }

        guard let screen = ScreenGeometry.screen(
            containing: ScreenGeometry.appKitPoint(fromAccessibility: hit.frame.origin))
        else { return }
        let target = ScreenGeometry.accessibilityRect(fromAppKit: zone.frame(in: screen))
        await AXCore.shared.setFrame(target, window: hit.id, pid: hit.pid)
    }

    /// The last zone a keyboard snap put a window in, so a repeated press can be told
    /// apart from a first one. Geometry alone cannot always tell: an application with a
    /// minimum size answers a half-screen request with whatever it will tolerate, and its
    /// frame never matches the zone it is logically occupying.
    private var lastKeyboardSnap: (window: CGWindowID, zone: SnapZone,
                                   screenFrame: CGRect, landedFrame: CGRect)?

    /// Whether a window already sits in a zone on a screen — by geometry, or by this
    /// being exactly where the previous keyboard snap put it.
    private func occupies(_ zone: SnapZone, on screen: NSScreen, frame: CGRect,
                          window: CGWindowID) -> Bool {
        let zoneFrame = ScreenGeometry.accessibilityRect(fromAppKit: zone.frame(in: screen))
        let tolerance: CGFloat = 16
        if abs(frame.minX - zoneFrame.minX) <= tolerance,
           abs(frame.minY - zoneFrame.minY) <= tolerance,
           abs(frame.width - zoneFrame.width) <= tolerance,
           abs(frame.height - zoneFrame.height) <= tolerance {
            return true
        }
        // The memory is only trusted while the window is still where the snap left it.
        // Without the frame check, a window snapped and then dragged away by hand would
        // still "occupy" its old zone, and the next press would cross displays instead
        // of snapping in place.
        if let last = lastKeyboardSnap,
           last.window == window, last.zone == zone, last.screenFrame == screen.frame,
           abs(frame.minX - last.landedFrame.minX) <= 24,
           abs(frame.minY - last.landedFrame.minY) <= 24 {
            return true
        }
        return false
    }

    private func snapFrontmostWindow(to zone: SnapZone) async {
        // The focused window, not the one under the pointer. Keyboard commands must not
        // depend on where the mouse happens to be — and after the first snap the window
        // has moved out from under a stationary pointer, so a pointer-based lookup makes
        // every subsequent press a no-op.
        guard let hit = await AXCore.shared.focusedWindow(), !hit.frame.isEmpty else { return }

        // Snap within the display the window is actually on, so a window on a secondary
        // screen stays there instead of jumping to wherever the pointer is.
        let centre = ScreenGeometry.appKitPoint(
            fromAccessibility: CGPoint(x: hit.frame.midX, y: hit.frame.midY))
        guard let screen = ScreenGeometry.screen(containing: centre) else { return }

        // Crossing displays. Pressing toward an edge whose zone the window already
        // occupies walks it onto the neighbouring display in that direction, entering
        // through the opposite edge — so a repeated ⌃⌥→ carries a window right across
        // the desktop in half-screen steps. At the desktop's edge the press re-snaps in
        // place, which is a visible no-op rather than a wrap: wrapping would mean the
        // same keystroke sometimes moves a window one display and sometimes three back.
        var targetScreen = screen
        var targetZone = zone
        if let direction = zone.cardinalDirection,
           occupies(zone, on: screen, frame: hit.frame, window: hit.id),
           let neighbour = ScreenGeometry.screen(direction, of: screen) {
            targetScreen = neighbour
            targetZone = zone.continuationZone
        }

        // Every dimension comes from the live `visibleFrame`, so resolution changes,
        // display arrangement, the menu bar and a non-hidden Dock are all accounted for
        // without anything being assumed.
        let area = targetScreen.visibleFrame
        let target = ScreenGeometry.accessibilityRect(
            fromAppKit: targetZone.frame(in: targetScreen))
        // Addressed by "the focused window of this application", not by window id: the id
        // route goes through `kAXWindowsAttribute`, which several applications under-report
        // badly enough that the snap silently did nothing for all but one of their windows.
        let applied = await AXCore.shared.setFrameOnFocusedWindow(target, pid: hit.pid)

        // Nothing moved — and a memory of a snap that never happened would send the next
        // press across a display boundary while the window sits untouched.
        guard let applied else { return }

        // Setting a size is advisory: an application with a minimum size returns a larger
        // window than asked for — Surge, for instance, answers a request for 2056×645
        // with 1029×672. When that happens the origin computed for the *requested* size
        // pushes the window off screen, so nudge it back inside using the size the
        // application actually accepted.
        var landed = applied
        if applied.size != target.size {
            let appliedAppKit = ScreenGeometry.appKitRect(fromAccessibility: applied)
            var corrected = appliedAppKit
            corrected.origin.x = min(max(appliedAppKit.minX, area.minX),
                                     area.maxX - appliedAppKit.width)
            corrected.origin.y = min(max(appliedAppKit.minY, area.minY),
                                     area.maxY - appliedAppKit.height)
            if corrected.origin != appliedAppKit.origin {
                landed = ScreenGeometry.accessibilityRect(fromAppKit: corrected)
                await AXCore.shared.setFrame(landed, window: hit.id, pid: hit.pid)
            }
        }
        lastKeyboardSnap = (hit.id, targetZone, targetScreen.frame, landed)
    }
}

nonisolated extension ModifierCombo {
    /// Builds a combination from a tap event's flags.
    ///
    /// Deliberately ignores caps-lock, the numeric-keypad bit and the secondary-fn bit:
    /// arrow keys and keypad keys set those on their own, so including them would make an
    /// exact match against a user-configured combination impossible.
    init(eventFlags: CGEventFlags) {
        var combo = ModifierCombo()
        if eventFlags.contains(.maskControl) { combo.insert(.control) }
        if eventFlags.contains(.maskAlternate) { combo.insert(.option) }
        if eventFlags.contains(.maskCommand) { combo.insert(.command) }
        if eventFlags.contains(.maskShift) { combo.insert(.shift) }
        self = combo
    }
}
