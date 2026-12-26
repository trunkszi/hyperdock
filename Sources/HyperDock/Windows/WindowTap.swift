import CoreGraphics
import Foundation

/// The event tap, its thread and its callback — none of which are main-actor state.
///
/// Split out of `WindowManager` because the callback runs on the tap's own thread and so
/// cannot touch a `@MainActor` object at all. What crosses back is a `WindowTapAction`,
/// which is a value.
nonisolated final class WindowTap: @unchecked Sendable {
    private let state: WindowTapState
    private let perform: @MainActor @Sendable (WindowTapAction) -> Void

    /// Guards `port` alone. Held for a pointer read or a single assignment.
    private let lock = NSLock()
    private var port: CFMachPort?

    /// Touched only by install and uninstall, both on the main actor.
    private var source: CFRunLoopSource?
    private var thread: TapThread?

    init(state: WindowTapState,
         perform: @escaping @MainActor @Sendable (WindowTapAction) -> Void) {
        self.state = state
        self.perform = perform
    }

    private var currentPort: CFMachPort? { lock.withLock { port } }

    var exists: Bool { currentPort != nil }

    /// Existence is not enough: a tap the system has disabled delivers nothing.
    var isEnabled: Bool {
        guard let port = currentPort else { return false }
        return CGEvent.tapIsEnabled(tap: port)
    }

    func reenable() {
        guard let port = currentPort else { return }
        CGEvent.tapEnable(tap: port, enable: true)
    }

    /// Builds the tap and parks its run loop source on a thread of its own, replacing any
    /// tap already there.
    func install(mask: CGEventMask) -> Bool {
        uninstall()
        // .cgSessionEventTap, not .cghidEventTap: the HID location requires root and
        // CGEvent.tapCreate simply returns nil without it.
        guard let created = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let tap = Unmanaged<WindowTap>.fromOpaque(refcon).takeUnretainedValue()
                return tap.handle(type: type, event: event)
            },
            // Unretained is safe: callbacks run only on the tap's thread, and that thread
            // keeps this object alive until it has returned from its last one.
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }

        let thread = TapThread(owner: self)
        thread.start()
        guard let loop = thread.waitUntilReady() else {
            thread.finish()
            CFMachPortInvalidate(created)
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0)
        // Published before the tap is live, so a disable arriving with the very first
        // event finds a port to re-enable.
        lock.withLock { port = created }
        self.source = source
        self.thread = thread

        CFRunLoopAddSource(loop, source, .commonModes)
        CGEvent.tapEnable(tap: created, enable: true)
        // A source added from outside does not wake a loop already waiting.
        CFRunLoopWakeUp(loop)
        return true
    }

    /// Drops the tap and its thread. Safe to call when nothing is installed.
    func uninstall() {
        let port = lock.withLock { () -> CFMachPort? in
            defer { self.port = nil }
            return self.port
        }
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
        if let source, let loop = thread?.loop {
            CFRunLoopRemoveSource(loop, source, .commonModes)
        }
        // Invalidated rather than left to the last release: the health check may rebuild
        // four times a second, and a dead tap still registered with the WindowServer is
        // one more process it waits on.
        if let port { CFMachPortInvalidate(port) }
        source = nil
        thread?.finish()
        thread = nil
    }

    // MARK: - Callback

    /// Runs on the tap's thread. Everything it touches is a value or lock-protected.
    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // The system disables a tap that overran its budget, and during secure input.
        // Logged apart because the causes have nothing in common, and at error level
        // because this used to recover in silence and left no way to tell it had happened.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if type == .tapDisabledByTimeout {
                Log.windows.error("event tap disabled: the callback overran its budget; re-enabling")
            } else {
                Log.windows.error("event tap disabled by user input; re-enabling")
            }
            reenable()
            state.clearInput()
            dispatch(.tapInterrupted)
            return Unmanaged.passUnretained(event)
        }

        let input = WindowTapEvent(
            type: type,
            location: event.location,
            flags: event.flags,
            keyCode: event.getIntegerValueField(.keyboardEventKeycode),
            buttonNumber: event.getIntegerValueField(.mouseEventButtonNumber),
            scrollX: event.getIntegerValueField(.scrollWheelEventDeltaAxis2),
            scrollY: event.getIntegerValueField(.scrollWheelEventDeltaAxis1),
            scrollPointX: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2),
            scrollPointY: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
            isMomentum: event.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0)

        let decision = WindowTapPolicy.decide(
            input, state: state.current,
            now: ProcessInfo.processInfo.systemUptime,
            isMissionControlActive: { MissionControlDetector.isActive },
            isLeftButtonDown: { Self.isLeftButtonDown })

        // Before the actions are dispatched, not after they run: the next event can arrive
        // before the main actor has been scheduled. See `WindowTapEdit`.
        state.apply(decision.edit)
        for action in decision.actions { dispatch(action) }
        return decision.swallow ? nil : Unmanaged.passUnretained(event)
    }

    /// Asks both states, because each is blind to one kind of press.
    ///
    /// `.combinedSessionState` never learns of a press a session tap swallowed — measured:
    /// false throughout, while `.hidSystemState` read true — and every press asked about
    /// here is one this tap swallowed. `.hidSystemState` in turn does not see a press that
    /// another process posted at session level.
    static var isLeftButtonDown: Bool {
        CGEventSource.buttonState(.hidSystemState, button: .left)
            || CGEventSource.buttonState(.combinedSessionState, button: .left)
    }

    /// Hands work to the main actor without waiting for it.
    ///
    /// The main queue rather than `Task { @MainActor }`: a press, its drags and its release
    /// must run in the order they happened, and unstructured tasks do not promise that.
    /// `assumeIsolated` is inside the block, already on the main thread.
    private func dispatch(_ action: WindowTapAction) {
        state.noteDispatched(at: ProcessInfo.processInfo.systemUptime)
        DispatchQueue.main.async { [state, perform] in
            MainActor.assumeIsolated { perform(action) }
            state.noteHandled(at: ProcessInfo.processInfo.systemUptime)
        }
    }
}

/// A thread whose only job is to own a run loop the tap can live on.
///
/// `Thread` rather than a `DispatchQueue`: a `CGEventTap` needs a `CFRunLoop`, and a queue
/// has none of its own that outlives a single block.
nonisolated final class TapThread: Thread, @unchecked Sendable {
    private let ready = DispatchSemaphore(value: 0)
    private let loopLock = NSLock()
    private var storedLoop: CFRunLoop?

    /// Held until the thread is done, because the tap's callback refers to it unretained.
    private let owner: AnyObject

    /// Keeps the loop waiting while the tap's own source is not there. A run loop with no
    /// source returns at once instead of waiting, so between a port dying and the health
    /// check noticing, this thread span at the highest priority on the machine.
    ///
    /// Doubles as the stop signal: once signalled it stays so until the loop sees it, which
    /// `CFRunLoopStop` does not promise to a loop between two turns.
    private let keepAlive: CFRunLoopSource

    /// The loop, once the thread has published it. Read from the main actor.
    var loop: CFRunLoop? { loopLock.withLock { storedLoop } }

    init(owner: AnyObject) {
        self.owner = owner
        var context = CFRunLoopSourceContext()
        context.perform = { _ in }
        keepAlive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context)
        super.init()
        name = "com.hyperdock.HyperDock.window-tap"
        // Every click on the machine waits for this thread to be scheduled.
        qualityOfService = .userInteractive
    }

    override func main() {
        let current = CFRunLoopGetCurrent()
        CFRunLoopAddSource(current, keepAlive, .commonModes)
        loopLock.withLock { storedLoop = current }
        ready.signal()

        // One source handled per turn, so the pool is drained after each event: this
        // thread never otherwise returns to one.
        while !isCancelled {
            autoreleasepool {
                _ = CFRunLoopRunInMode(.defaultMode, .greatestFiniteMagnitude, true)
            }
        }
    }

    /// Ends the thread after the callback it may be in. Does not wait for it: that callback
    /// can be asking the window server something.
    func finish() {
        cancel()
        CFRunLoopSourceSignal(keepAlive)
        if let loop { CFRunLoopWakeUp(loop) }
    }

    /// Blocks until the thread has a run loop to hand out.
    func waitUntilReady() -> CFRunLoop? {
        // Two seconds is a formality, but it means a scheduler pathology degrades to "no
        // tap yet" rather than to a permanently blocked launch.
        guard ready.wait(timeout: .now() + 2) == .success else { return nil }
        return loop
    }
}
