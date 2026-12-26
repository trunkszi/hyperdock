import CoreGraphics
import Foundation

// Everything the event tap needs to answer "swallow or pass" without the main actor.
//
// The tap's source used to live on `CFRunLoopGetMain()`, which turned "the callback must
// not block" into "the *main thread* must never be busy for a second": a bubble's SwiftUI
// layout pass or a full-size preview landing on the main actor delayed every click and
// scroll on the machine, and past one second the WindowServer disabled the tap. Moving the
// tap to its own thread fixes that only if the callback can decide from values alone. Hence
// a snapshot the main actor publishes, a pure policy over it, and actions that are named
// rather than performed.

// MARK: - Snapshot

/// The settings the tap decides with. Inert until the first publish, so a tap that somehow
/// runs ahead of it takes nothing.
nonisolated struct WindowTapPreferences: Sendable, Equatable {
    var disabled = true
    var moveWindowsEnabled = false
    var moveWindowsModifiers: ModifierCombo = []
    var resizeWindowsEnabled = false
    var resizeWindowsModifiers: ModifierCombo = []
    var keyboardSnapEnabled = false
    var keyboardSnapModifiers: ModifierCombo = []
    var scrollTitlebarEnabled = false
    var settingsHotKeyEnabled = false
    var settingsHotKeyModifiers: ModifierCombo = []
    var shortcutScopes: [DockShortcutScope] = []

    @MainActor static func current() -> WindowTapPreferences {
        let preferences = Preferences.shared
        return WindowTapPreferences(
            disabled: preferences.disabled,
            moveWindowsEnabled: preferences.moveWindowsEnabled,
            moveWindowsModifiers: preferences.moveWindowsModifiers,
            resizeWindowsEnabled: preferences.resizeWindowsEnabled,
            resizeWindowsModifiers: preferences.resizeWindowsModifiers,
            keyboardSnapEnabled: preferences.keyboardSnapEnabled,
            keyboardSnapModifiers: preferences.keyboardSnapModifiers,
            scrollTitlebarEnabled: preferences.scrollTitlebarEnabled,
            settingsHotKeyEnabled: preferences.settingsHotKeyEnabled,
            settingsHotKeyModifiers: preferences.settingsHotKeyModifiers,
            shortcutScopes: DockShortcutStore.shared.scopes)
    }
}

/// What is on screen that a click, key or scroll could be aimed at.
///
/// Every rect is in the event's own space — CoreGraphics, top-left origin. Converting here
/// would need `NSScreen` on the tap thread, so the publisher converts instead.
nonisolated struct WindowTapInterface: Sendable, Equatable {
    struct Bubble: Sendable, Equatable {
        var frame: CGRect
        /// Return and ⌘W act on the focused preview, and with none focused they belong to
        /// the application underneath.
        var hasFocusedWindow: Bool
    }

    /// A running application's Dock icon.
    ///
    /// Not the raw `AXCore.DockTile`: a binding is looked up by bundle identifier, which
    /// the tile does not carry and only `NSWorkspace` can supply.
    struct DockTarget: Sendable, Equatable {
        var frame: CGRect
        var bundleURL: URL
        var bundleIdentifier: String?
    }

    /// Non-nil exactly while a bubble is open and accepting input.
    var bubble: Bubble?
    var dockStrip: CGRect = .zero
    var dockTargets: [DockTarget] = []
}

nonisolated enum WindowDragMode: Sendable, Equatable { case move, resize }

/// A press the tap has taken, and will therefore take the rest of.
nonisolated struct WindowTapGesture: Sendable, Equatable {
    enum Phase: Sendable, Equatable {
        /// Waiting for the main actor to say which window was grabbed.
        case resolving
        case active
        /// Nothing was under the pointer. The rest of the press is still swallowed,
        /// because the application underneath never saw it begin.
        case consumed
    }

    /// Identifies one press, so nothing that outlives it can act on the next.
    var serial: UInt
    var mode: WindowDragMode
    var origin: CGPoint
    var phase: Phase = .resolving
    var startedAt: TimeInterval
    var lastEventAt: TimeInterval
}

nonisolated struct WindowTapSnapshot: Sendable, Equatable {
    var preferences = WindowTapPreferences()
    var interface = WindowTapInterface()

    var gesture: WindowTapGesture?
    var lastGestureSerial: UInt = 0

    // Title-bar scrolling.
    var scrollingOverTitleBar = false
    var lastTitleBarScrollAt: TimeInterval = -.infinity
    var titleBarResolvingSince: TimeInterval?

    /// How many dispatched actions the main actor has yet to run, and since when it has
    /// made no progress on them. See ``WindowTapPolicy/mainActorCeiling``.
    var outstandingActions = 0
    var noProgressSince: TimeInterval?
}

// MARK: - Event and decision

/// The fields of a `CGEvent` the policy reads. The event itself is not Sendable, and
/// pulling out a few scalars is what keeps the callback cheap.
nonisolated struct WindowTapEvent: Sendable, Equatable {
    var type: CGEventType
    var location: CGPoint = .zero
    var flags: CGEventFlags = []
    var keyCode: Int64 = 0
    var buttonNumber: Int64 = 0
    var scrollX: Int64 = 0
    var scrollY: Int64 = 0
    /// A trackpad reports continuous pixel deltas and leaves the line delta at zero until a
    /// movement adds up to a whole notch. Reading only the line axis drops gentle
    /// two-finger flicks entirely.
    var scrollPointX: Int64 = 0
    var scrollPointY: Int64 = 0
    /// True while the trackpad is coasting after the fingers have lifted.
    var isMomentum = false
}

/// The main-actor work an event asks for. Values only, so there is no object whose
/// isolation the callback would have to violate to build one.
nonisolated enum WindowTapAction: Sendable, Equatable {
    case openSettings
    case bubbleKey(BubbleKey)
    case bubbleScroll(location: CGPoint, deltaX: Int64, deltaY: Int64)
    case tileFrontmostWindows
    case keyboardSnap(SnapZone)
    /// A click on a Dock icon that no binding claimed.
    case dockItemClicked
    case dockShortcut(DockAction, bundleURL: URL)
    case beginGesture(serial: UInt, mode: WindowDragMode, origin: CGPoint)
    case drag(serial: UInt, location: CGPoint)
    case release(serial: UInt, location: CGPoint)
    /// The tap gave a press up; whatever the main actor was doing with it is over.
    case abandonGesture(serial: UInt)
    case resolveTitleBarScroll(location: CGPoint, deltaX: Int64, deltaY: Int64)
    /// The system disabled the tap, so any in-flight release was probably missed.
    case tapInterrupted
}

/// How the snapshot must change *before* the accompanying actions run.
///
/// It cannot wait for the main actor: a press, its drags and its release arrive
/// milliseconds apart, and a drag decided against a snapshot that has not heard of the
/// press would be handed to the application underneath.
nonisolated enum WindowTapEdit: Sendable, Equatable {
    case none
    case beginGesture(WindowTapGesture)
    case touchGesture(serial: UInt, at: TimeInterval)
    case endGesture(serial: UInt)
    case beginTitleBarResolution(at: TimeInterval)
}

nonisolated struct WindowTapDecision: Sendable, Equatable {
    var swallow: Bool
    var actions: [WindowTapAction] = []
    var edit: WindowTapEdit = .none

    static let pass = WindowTapDecision(swallow: false)
}

// MARK: - Policy

/// The whole input policy as a function of one event and one snapshot.
///
/// The two facts that live in the WindowServer arrive as closures, so they are asked for
/// only when the answer matters, and so tests can supply them.
nonisolated enum WindowTapPolicy {

    /// How long the main actor may sit on dispatched work before the tap stops taking
    /// events on its behalf.
    ///
    /// Living on the main run loop gave the old tap a safety property for free: a wedged
    /// main thread got it disabled after a second, and a disabled tap passes everything
    /// through. An independent tap would instead go on swallowing arrow keys, Return and
    /// modified clicks for a process that will never act on them.
    ///
    /// Measured on work actually outstanding, not on a heartbeat timer: App Nap may
    /// stretch an agent's timers, and a late heartbeat would read as a hang on a main
    /// thread that was merely idle.
    static let mainActorCeiling: TimeInterval = 2

    /// How long a press may wait to learn which window it grabbed. Accessibility is
    /// bounded at 0.25 s a call, so this only catches a hit test that is never coming back.
    static let resolvingCeiling: TimeInterval = 5

    /// No person drags a window for this long. Deliberately far past any real drag: the
    /// button check below is what catches a lost release, this is for when that lies.
    static let gestureCeiling: TimeInterval = 300

    /// The button is only consulted after this much silence. The hardware state runs ahead
    /// of the event queue, so during a flick's last few drags it already says "up", and
    /// asking then would cut the gesture off before its own release arrived.
    static let idleGrace: TimeInterval = 1

    /// One flick, one snap.
    static let titleBarThrottle: TimeInterval = 0.4

    static func decide(_ event: WindowTapEvent,
                       state: WindowTapSnapshot,
                       now: TimeInterval,
                       isMissionControlActive: () -> Bool,
                       isLeftButtonDown: () -> Bool) -> WindowTapDecision {
        // Ahead of everything: nothing this decided could be carried out.
        if let since = state.noProgressSince, now - since > mainActorCeiling {
            return abandoning(state, for: event)
        }

        // The settings shortcut comes before the off switch. Advanced ▸ "Turn HyperDock
        // off" promises that this shortcut always works, and with the menu-bar icon
        // hidden it is the only way back to the switch that turns HyperDock on again.
        if event.type == .keyDown, isSettingsHotKey(event, state.preferences) {
            return WindowTapDecision(swallow: true, actions: [.openSettings])
        }

        guard !state.preferences.disabled else { return abandoning(state, for: event) }

        let decision = classify(event, state: state, now: now,
                                isLeftButtonDown: isLeftButtonDown)
        // Ordinary typing and clicking stops here, without the window-list query that
        // detecting Mission Control costs. Every event used to pay for it.
        guard decision != .pass else { return .pass }

        // While Mission Control is up, every event belongs to it. Intercepting anything —
        // a click that happens to fall where a Dock tile normally sits, a scroll over
        // where a title bar used to be — breaks selection inside it, and the positions
        // these checks are based on are meaningless while it is presented.
        if isMissionControlActive() {
            guard let gesture = state.gesture else { return .pass }
            return WindowTapDecision(swallow: false,
                                     actions: [.abandonGesture(serial: gesture.serial)],
                                     edit: .endGesture(serial: gesture.serial))
        }
        return decision
    }

    private static func classify(_ event: WindowTapEvent,
                                 state: WindowTapSnapshot,
                                 now: TimeInterval,
                                 isLeftButtonDown: () -> Bool) -> WindowTapDecision {
        switch event.type {
        case .keyDown:
            return key(event, state: state)
        case .rightMouseDown, .otherMouseDown:
            return dockClick(event, state: state)
        case .leftMouseDown:
            return leftDown(event, state: state, now: now)
        case .leftMouseDragged:
            return leftDragged(event, state: state, now: now,
                               isLeftButtonDown: isLeftButtonDown)
        case .leftMouseUp:
            return leftUp(event, state: state)
        case .scrollWheel:
            return scroll(event, state: state, now: now)
        default:
            return .pass
        }
    }

    /// Passes an event and drops any gesture, telling the main actor once.
    ///
    /// A release is the exception: its press was swallowed, and handing an application a
    /// release with no press reads as a click to some of them. Taking it cannot strand
    /// anything, because it ends the gesture either way.
    private static func abandoning(_ state: WindowTapSnapshot,
                                   for event: WindowTapEvent) -> WindowTapDecision {
        guard let gesture = state.gesture else { return .pass }
        return WindowTapDecision(swallow: event.type == .leftMouseUp,
                                 actions: [.abandonGesture(serial: gesture.serial)],
                                 edit: .endGesture(serial: gesture.serial))
    }

    // MARK: Mouse

    private static func leftDown(_ event: WindowTapEvent,
                                 state: WindowTapSnapshot,
                                 now: TimeInterval) -> WindowTapDecision {
        var decision = dockClick(event, state: state)

        // Only where there is no Dock icon. The drag's modifiers are the user's to choose
        // and may be ones the Dock gives its own meaning to, and a press reported as left
        // to the Dock must then actually reach it.
        if decision.actions.isEmpty, let mode = dragMode(for: event.flags, state.preferences) {
            let gesture = WindowTapGesture(serial: state.lastGestureSerial &+ 1,
                                           mode: mode, origin: event.location,
                                           startedAt: now, lastEventAt: now)
            decision.swallow = true
            decision.actions.append(.beginGesture(serial: gesture.serial, mode: mode,
                                                  origin: gesture.origin))
            decision.edit = .beginGesture(gesture)
            return decision
        }

        // A press while one is already held means the earlier release was lost. This is
        // the heal that matters most: it is what guarantees a stuck gesture can never cost
        // the user a later click.
        if let stale = state.gesture {
            decision.actions.append(.abandonGesture(serial: stale.serial))
            decision.edit = .endGesture(serial: stale.serial)
        }
        return decision
    }

    private static func leftDragged(_ event: WindowTapEvent,
                                    state: WindowTapSnapshot,
                                    now: TimeInterval,
                                    isLeftButtonDown: () -> Bool) -> WindowTapDecision {
        guard let gesture = state.gesture else { return .pass }
        guard !hasExpired(gesture, now: now, isLeftButtonDown: isLeftButtonDown) else {
            return abandoning(state, for: event)
        }
        // Swallowed in every phase: while the hit test is in flight, so the application
        // underneath does not begin its own drag beneath ours, and after one that found
        // nothing, because the press it would belong to was never delivered.
        return WindowTapDecision(
            swallow: true,
            actions: gesture.phase == .consumed
                ? [] : [.drag(serial: gesture.serial, location: event.location)],
            edit: .touchGesture(serial: gesture.serial, at: now))
    }

    private static func leftUp(_ event: WindowTapEvent,
                               state: WindowTapSnapshot) -> WindowTapDecision {
        guard let gesture = state.gesture else { return .pass }
        return WindowTapDecision(
            swallow: true,
            actions: [.release(serial: gesture.serial, location: event.location)],
            edit: .endGesture(serial: gesture.serial))
    }

    static func hasExpired(_ gesture: WindowTapGesture,
                           now: TimeInterval,
                           isLeftButtonDown: () -> Bool) -> Bool {
        if gesture.phase == .resolving, now - gesture.startedAt > resolvingCeiling { return true }
        if now - gesture.startedAt > gestureCeiling { return true }
        return now - gesture.lastEventAt > idleGrace && !isLeftButtonDown()
    }

    static func dragMode(for flags: CGEventFlags,
                         _ preferences: WindowTapPreferences) -> WindowDragMode? {
        let pressed = ModifierCombo(eventFlags: flags)
        // Resize is checked first: its combination is usually a superset of move's, so
        // testing move first would always win and resize would be unreachable.
        if preferences.resizeWindowsEnabled, !preferences.resizeWindowsModifiers.isEmpty,
           pressed == preferences.resizeWindowsModifiers {
            return .resize
        }
        if preferences.moveWindowsEnabled, !preferences.moveWindowsModifiers.isEmpty,
           pressed == preferences.moveWindowsModifiers {
            return .move
        }
        return nil
    }

    /// Hit-tests against the tile geometry captured on the last hover.
    private static func dockClick(_ event: WindowTapEvent,
                                  state: WindowTapSnapshot) -> WindowTapDecision {
        guard let button = DockMouseButton(eventType: event.type,
                                           buttonNumber: event.buttonNumber),
              state.interface.dockStrip.contains(event.location),
              let target = state.interface.dockTargets.first(where: {
                  $0.frame.contains(event.location)
              })
        else { return .pass }

        let modifiers = ModifierCombo(eventFlags: event.flags)
        // An unmodified left click is the Dock's own job — never take it.
        guard !(modifiers.isEmpty && button == .left),
              let action = DockShortcutStore.action(in: state.preferences.shortcutScopes,
                                                    forBundle: target.bundleIdentifier,
                                                    modifiers: modifiers,
                                                    button: button)
        else { return WindowTapDecision(swallow: false, actions: [.dockItemClicked]) }

        return WindowTapDecision(swallow: true,
                                 actions: [.dockShortcut(action, bundleURL: target.bundleURL)])
    }

    // MARK: Keyboard

    private static func key(_ event: WindowTapEvent,
                            state: WindowTapSnapshot) -> WindowTapDecision {
        // Bubble navigation first, and only while a bubble is genuinely open, so the
        // user's real application keeps its arrow keys the rest of the time.
        if let bubble = state.interface.bubble,
           let key = WindowManager.bubbleKey(keyCode: event.keyCode, flags: event.flags),
           bubble.hasFocusedWindow || (key != .confirm && key != .closeWindow) {
            return WindowTapDecision(swallow: true, actions: [.bubbleKey(key)])
        }

        // Arrow keys and the numeric keypad both carry maskNumericPad, and arrows also
        // carry maskSecondaryFn on built-in keyboards. Comparing raw flags for equality
        // therefore never matches the configured combo — these bits have to be ignored.
        let preferences = state.preferences
        guard preferences.keyboardSnapEnabled, !preferences.keyboardSnapModifiers.isEmpty,
              ModifierCombo(eventFlags: event.flags) == preferences.keyboardSnapModifiers
        else { return .pass }

        // G for grid: halves and quarters run out at three windows, and this is the same
        // gesture family, so it belongs on the same modifiers.
        if event.keyCode == 5 {
            return WindowTapDecision(swallow: true, actions: [.tileFrontmostWindows])
        }
        guard let zone = SnapZone.zone(forKeyCode: event.keyCode) else { return .pass }
        return WindowTapDecision(swallow: true, actions: [.keyboardSnap(zone)])
    }

    /// The one shortcut that works with no bubble open and HyperDock in the background.
    private static func isSettingsHotKey(_ event: WindowTapEvent,
                                         _ preferences: WindowTapPreferences) -> Bool {
        guard preferences.settingsHotKeyEnabled,
              !preferences.settingsHotKeyModifiers.isEmpty,
              event.keyCode == 4 /* h */ else { return false }
        return ModifierCombo(eventFlags: event.flags) == preferences.settingsHotKeyModifiers
    }

    // MARK: Scrolling

    private static func scroll(_ event: WindowTapEvent,
                               state: WindowTapSnapshot,
                               now: TimeInterval) -> WindowTapDecision {
        // The bubble is asked first. A scroll over it belongs to the bubble whether or not
        // it acts on it — letting it fall through would scroll whatever window happens to
        // lie underneath, which is never what the pointer is aimed at.
        if let bubble = state.interface.bubble, bubble.frame.contains(event.location) {
            // Coasting is an echo of a flick already acted on, and it outlives the
            // throttle: momentum events keep arriving for up to a second while the pointer
            // may have moved to a different card. Swallowed, never acted on.
            guard !event.isMomentum else { return WindowTapDecision(swallow: true) }
            return WindowTapDecision(swallow: true, actions: [.bubbleScroll(
                location: event.location,
                deltaX: event.scrollX != 0 ? event.scrollX : event.scrollPointX,
                deltaY: event.scrollY != 0 ? event.scrollY : event.scrollPointY)])
        }

        guard state.preferences.scrollTitlebarEnabled,
              event.scrollX != 0 || event.scrollY != 0 else { return .pass }

        // Coasting outlives the throttle below, and by then the pointer may be over another
        // window. It follows the flick it came from and never starts anything.
        guard !event.isMomentum else {
            return WindowTapDecision(swallow: state.scrollingOverTitleBar)
        }

        // The tail of a gesture already acted on, or the window would snap repeatedly from
        // one flick; and events arriving while a hit test is out, which must not each
        // launch a second snap.
        let isResolving = state.titleBarResolvingSince.map { now - $0 <= resolvingCeiling } ?? false
        guard now - state.lastTitleBarScrollAt > titleBarThrottle, !isResolving else {
            return WindowTapDecision(swallow: state.scrollingOverTitleBar)
        }

        // Resolving the window needs Accessibility, so this event goes through; the next
        // one in the gesture is caught above once the answer is known.
        return WindowTapDecision(
            swallow: false,
            actions: [.resolveTitleBarScroll(location: event.location,
                                             deltaX: event.scrollX, deltaY: event.scrollY)],
            edit: .beginTitleBarResolution(at: now))
    }
}

// MARK: - State

/// The one copy of the snapshot: the tap thread reads it, the main actor publishes to it.
///
/// A lock rather than an actor: the reader is a `CGEventTap` callback with a one-second
/// budget and no way to `await`. Every critical section is a struct copy or a few stores,
/// and the policy itself — which may query the WindowServer — runs outside it.
nonisolated final class WindowTapState: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot = WindowTapSnapshot()

    var current: WindowTapSnapshot { lock.withLock { snapshot } }

    // MARK: Tap thread

    /// Gesture edits are matched by serial because the decision was made from a copy, and
    /// the main actor may have ended that gesture in between.
    func apply(_ edit: WindowTapEdit) {
        guard edit != .none else { return }
        lock.withLock {
            switch edit {
            case .none:
                break
            case .beginGesture(let gesture):
                snapshot.gesture = gesture
                snapshot.lastGestureSerial = gesture.serial
            case .touchGesture(let serial, let at):
                guard snapshot.gesture?.serial == serial else { return }
                snapshot.gesture?.lastEventAt = at
            case .endGesture(let serial):
                guard snapshot.gesture?.serial == serial else { return }
                snapshot.gesture = nil
            case .beginTitleBarResolution(let at):
                // A new gesture starts with no answer yet. Keeping the previous one's
                // swallowed the first event of the next scroll anywhere.
                snapshot.scrollingOverTitleBar = false
                snapshot.titleBarResolvingSince = at
            }
        }
    }

    func noteDispatched(at now: TimeInterval) {
        lock.withLock {
            snapshot.outstandingActions += 1
            if snapshot.noProgressSince == nil { snapshot.noProgressSince = now }
        }
    }

    // MARK: Main actor

    /// Finishing any action is proof of life, so the clock restarts rather than carrying
    /// on from the oldest one still queued.
    func noteHandled(at now: TimeInterval) {
        lock.withLock {
            snapshot.outstandingActions = max(0, snapshot.outstandingActions - 1)
            snapshot.noProgressSince = snapshot.outstandingActions == 0 ? nil : now
        }
    }

    func publish(preferences: WindowTapPreferences) {
        lock.withLock { snapshot.preferences = preferences }
    }

    func publish(interface: WindowTapInterface) {
        lock.withLock { snapshot.interface = interface }
    }

    func setGesturePhase(_ phase: WindowTapGesture.Phase, serial: UInt) {
        lock.withLock {
            guard snapshot.gesture?.serial == serial else { return }
            snapshot.gesture?.phase = phase
        }
    }

    /// Ends one press, and only that one: the tap may already have taken the next, whose
    /// action is still queued behind whatever is ending this.
    func endGesture(serial: UInt) {
        apply(.endGesture(serial: serial))
    }

    func noteTitleBar(isOver: Bool, actedAt: TimeInterval? = nil) {
        lock.withLock {
            snapshot.scrollingOverTitleBar = isOver
            if let actedAt { snapshot.lastTitleBarScrollAt = actedAt }
        }
    }

    func finishTitleBarResolution() {
        lock.withLock { snapshot.titleBarResolvingSince = nil }
    }

    /// Forgets everything in flight — after an outage, or when the tap is taken down.
    /// The serial survives so a late answer can never match a new press.
    func clearInput() {
        lock.withLock {
            snapshot.gesture = nil
            snapshot.scrollingOverTitleBar = false
            snapshot.titleBarResolvingSince = nil
        }
    }
}
