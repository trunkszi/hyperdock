import CoreGraphics
import Foundation
import Testing
@testable import HyperDock

@Test func rightMouseDownMapsToConfiguredRightButton() {
    #expect(DockMouseButton(eventType: .rightMouseDown, buttonNumber: 1) == .right)
    let rightMouseBit: CGEventMask = 1 << CGEventType.rightMouseDown.rawValue
    #expect(WindowManager.eventMask & rightMouseBit != 0)
}

@Test func onlySupportedMouseDownEventsBecomeDockButtons() {
    #expect(DockMouseButton(eventType: .leftMouseDown, buttonNumber: 0) == .left)
    #expect(DockMouseButton(eventType: .otherMouseDown, buttonNumber: 2) == .middle)
    #expect(DockMouseButton(eventType: .otherMouseDown, buttonNumber: 3) == nil)
    #expect(DockMouseButton(eventType: .leftMouseUp, buttonNumber: 0) == nil)
}

@Test func onlyAnUnmodifiedEscapeDismissesTheBubble() {
    #expect(WindowManager.bubbleKey(keyCode: 53, flags: []) == .dismiss)
    // ⌘⌥Esc is Force Quit and must reach the system.
    #expect(WindowManager.bubbleKey(keyCode: 53,
                                    flags: [.maskCommand, .maskAlternate]) == nil)
    #expect(WindowManager.bubbleKey(keyCode: 53, flags: .maskShift) == nil)
}

@Test func edgeSnapNeedsAMoveDragThatCanActuallyStart() {
    let move: ModifierCombo = [.control, .option]
    let resize: ModifierCombo = [.control, .option, .shift]
    #expect(WindowManager.isMoveDragReachable(moveEnabled: true, moveModifiers: move,
                                              resizeEnabled: true, resizeModifiers: resize))
    #expect(!WindowManager.isMoveDragReachable(moveEnabled: false, moveModifiers: move,
                                               resizeEnabled: true, resizeModifiers: resize))
    #expect(!WindowManager.isMoveDragReachable(moveEnabled: true, moveModifiers: [],
                                               resizeEnabled: true, resizeModifiers: resize))
    // Resize is matched first, so an identical combination shadows move entirely.
    #expect(!WindowManager.isMoveDragReachable(moveEnabled: true, moveModifiers: move,
                                               resizeEnabled: true, resizeModifiers: move))
    #expect(WindowManager.isMoveDragReachable(moveEnabled: true, moveModifiers: move,
                                              resizeEnabled: false, resizeModifiers: move))
}

@Test func storedNumbersAreHeldToTheRangesTheSettingsOffer() {
    #expect(70.clamped(to: Preferences.Range.delay) == 70)
    #expect((-5).clamped(to: Preferences.Range.delay) == 0)
    // Converted to nanoseconds unbounded, this trapped.
    #expect(Duration.milliseconds(Int.max.clamped(to: Preferences.Range.delay)) == .seconds(5))
    #expect(Double.infinity.clamped(to: Preferences.Range.refreshInterval) == 10)
    #expect(Double.nan.clamped(to: Preferences.Range.refreshInterval) == 0.2)
    #expect(0.0.clamped(to: Preferences.Range.refreshInterval) == 0.2)
}

@Test func everySelectableModifierRoundTripsThroughEventFlags() {
    let expected: [(ModifierCombo, CGEventFlags)] = [
        (.control, .maskControl),
        (.option, .maskAlternate),
        (.command, .maskCommand),
        (.shift, .maskShift),
    ]

    #expect(ModifierCombo.userSelectable == expected.map(\.0))
    for (modifier, flags) in expected {
        #expect(ModifierCombo(eventFlags: flags) == modifier)
    }
}

// MARK: - Event tap policy

private let moveFlags: CGEventFlags = [.maskControl, .maskAlternate]
private let resizeFlags: CGEventFlags = [.maskControl, .maskAlternate, .maskShift]

private func tapSnapshot() -> WindowTapSnapshot {
    var state = WindowTapSnapshot()
    state.preferences.disabled = false
    state.preferences.moveWindowsEnabled = true
    state.preferences.moveWindowsModifiers = [.control, .option]
    state.preferences.resizeWindowsEnabled = true
    state.preferences.resizeWindowsModifiers = [.control, .option, .shift]
    state.preferences.keyboardSnapEnabled = true
    state.preferences.keyboardSnapModifiers = [.control, .option]
    state.preferences.settingsHotKeyEnabled = true
    state.preferences.settingsHotKeyModifiers = [.control, .option, .command]
    return state
}

private func held(_ phase: WindowTapGesture.Phase, startedAt: TimeInterval = 100,
                  lastEventAt: TimeInterval = 100) -> WindowTapGesture {
    WindowTapGesture(serial: 7, mode: .move, origin: .zero, phase: phase,
                     startedAt: startedAt, lastEventAt: lastEventAt)
}

private func decide(_ event: WindowTapEvent, _ state: WindowTapSnapshot,
                    now: TimeInterval = 100.1, missionControl: Bool = false,
                    buttonDown: Bool = true) -> WindowTapDecision {
    WindowTapPolicy.decide(event, state: state, now: now,
                           isMissionControlActive: { missionControl },
                           isLeftButtonDown: { buttonDown })
}

@Test func anUnpublishedSnapshotTakesNothing() {
    #expect(decide(.init(type: .leftMouseDown, flags: moveFlags), WindowTapSnapshot()) == .pass)
    #expect(decide(.init(type: .keyDown, keyCode: 4), WindowTapSnapshot()) == .pass)
}

@Test func ordinaryInputNeverAsksAboutMissionControl() {
    var asked = false
    for type in [CGEventType.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown,
                 .keyDown, .scrollWheel] {
        let decision = WindowTapPolicy.decide(
            .init(type: type, scrollY: 3), state: tapSnapshot(), now: 1,
            isMissionControlActive: { asked = true; return true },
            isLeftButtonDown: { true })
        #expect(decision == .pass)
    }
    #expect(!asked)
}

@Test func aModifiedPressIsTakenUntilItsRelease() {
    let state = WindowTapState()
    state.publish(preferences: tapSnapshot().preferences)

    let origin = CGPoint(x: 10, y: 20)
    let down = decide(.init(type: .leftMouseDown, location: origin, flags: moveFlags),
                      state.current)
    #expect(down.swallow)
    #expect(down.actions == [.beginGesture(serial: 1, mode: .move, origin: origin)])
    state.apply(down.edit)

    // Decided from the tap's own edit; the main actor has not run at all yet.
    let drag = decide(.init(type: .leftMouseDragged, location: origin), state.current)
    #expect(drag.swallow)
    #expect(drag.actions == [.drag(serial: 1, location: origin)])
    state.apply(drag.edit)

    let up = decide(.init(type: .leftMouseUp, location: origin), state.current)
    #expect(up.swallow)
    #expect(up.actions == [.release(serial: 1, location: origin)])
    state.apply(up.edit)

    #expect(state.current.gesture == nil)
    #expect(decide(.init(type: .leftMouseDragged), state.current) == .pass)
    #expect(decide(.init(type: .leftMouseUp), state.current) == .pass)
}

@Test func resizeOutranksMoveAndUnmodifiedPressesPass() {
    #expect(decide(.init(type: .leftMouseDown, flags: resizeFlags), tapSnapshot()).actions
            == [.beginGesture(serial: 1, mode: .resize, origin: .zero)])
    #expect(decide(.init(type: .leftMouseDown), tapSnapshot()) == .pass)
}

@Test func aPressOverNothingIsSwallowedWithoutWork() {
    var state = tapSnapshot()
    state.gesture = held(.consumed)
    let drag = decide(.init(type: .leftMouseDragged), state)
    #expect(drag.swallow)
    #expect(drag.actions.isEmpty)
}

@Test func aNewPressSupersedesALostRelease() {
    var state = tapSnapshot()
    state.gesture = held(.active)
    state.lastGestureSerial = 7

    let plain = decide(.init(type: .leftMouseDown), state)
    #expect(!plain.swallow)
    #expect(plain.actions == [.abandonGesture(serial: 7)])
    #expect(plain.edit == .endGesture(serial: 7))

    let modified = decide(.init(type: .leftMouseDown, flags: moveFlags), state)
    #expect(modified.actions == [.beginGesture(serial: 8, mode: .move, origin: .zero)])
}

@Test func aHitTestThatNeverReturnsGivesTheMouseBack() {
    var state = tapSnapshot()
    state.gesture = held(.resolving, lastEventAt: 106)
    let late = decide(.init(type: .leftMouseDragged), state, now: 106.1)
    #expect(!late.swallow)
    #expect(late.actions == [.abandonGesture(serial: 7)])
    #expect(late.edit == .endGesture(serial: 7))

    // Answered, the same age is an ordinary drag.
    state.gesture = held(.active, lastEventAt: 106)
    #expect(decide(.init(type: .leftMouseDragged), state, now: 106.1).swallow)
}

@Test func aReleasedButtonEndsAGestureOnlyAfterSilence() {
    let drag = WindowTapEvent(type: .leftMouseDragged)
    var state = tapSnapshot()
    state.gesture = held(.active)
    // The hardware state runs ahead of the queue, so "up" mid-flick proves nothing.
    #expect(decide(drag, state, now: 100.5, buttonDown: false).swallow)
    #expect(!decide(drag, state, now: 101.5, buttonDown: false).swallow)
    // Held perfectly still for a long time, then moved again: still the same drag.
    #expect(decide(drag, state, now: 160, buttonDown: true).swallow)
    #expect(!decide(drag, state, now: 401, buttonDown: true).swallow)
}

@Test func theReleaseOfATakenPressIsNeverHandedOnAlone() {
    var state = tapSnapshot()
    state.gesture = held(.resolving)
    let late = decide(.init(type: .leftMouseUp), state, now: 900, buttonDown: false)
    #expect(late.swallow)
    #expect(late.edit == .endGesture(serial: 7))

    state.noProgressSince = 100
    #expect(decide(.init(type: .leftMouseUp), state, now: 103).swallow)
}

@Test func aWedgedMainActorGetsNoFurtherInput() {
    let press = WindowTapEvent(type: .leftMouseDown, flags: moveFlags)
    let escape = WindowTapEvent(type: .keyDown, keyCode: 53)
    var state = tapSnapshot()
    state.interface.bubble = .init(frame: .zero, hasFocusedWindow: true)
    state.noProgressSince = 100

    #expect(decide(press, state, now: 101).swallow)
    #expect(decide(escape, state, now: 101).swallow)
    #expect(decide(press, state, now: 102.5) == .pass)
    #expect(decide(escape, state, now: 102.5) == .pass)

    state.gesture = held(.active)
    let drag = decide(.init(type: .leftMouseDragged), state, now: 102.5)
    #expect(!drag.swallow)
    #expect(drag.edit == .endGesture(serial: 7))
}

@Test func anyFinishedActionRestartsTheProgressClock() {
    let state = WindowTapState()
    state.noteDispatched(at: 10)
    state.noteDispatched(at: 11)
    #expect(state.current.noProgressSince == 10)
    state.noteHandled(at: 12)
    #expect(state.current.noProgressSince == 12)
    state.noteHandled(at: 13)
    #expect(state.current.noProgressSince == nil)
}

@Test func missionControlOwnsEverythingExceptTheSettingsShortcut() {
    var state = tapSnapshot()
    #expect(decide(.init(type: .leftMouseDown, flags: moveFlags), state,
                   missionControl: true) == .pass)
    state.gesture = held(.active)
    let drag = decide(.init(type: .leftMouseDragged), state, missionControl: true)
    #expect(!drag.swallow)
    #expect(drag.edit == .endGesture(serial: 7))

    let settings = WindowTapEvent(
        type: .keyDown, flags: [.maskControl, .maskAlternate, .maskCommand], keyCode: 4)
    #expect(decide(settings, state, missionControl: true).actions == [.openSettings])
    state.preferences.disabled = true
    #expect(decide(settings, state).actions == [.openSettings])
}

@Test func switchingOffReleasesAGestureInFlight() {
    var state = tapSnapshot()
    state.preferences.disabled = true
    state.gesture = held(.active)
    let drag = decide(.init(type: .leftMouseDragged), state)
    #expect(!drag.swallow)
    #expect(drag.actions == [.abandonGesture(serial: 7)])
}

@Test func bubbleKeysAreTakenOnlyWhileABubbleCanUseThem() {
    let left = WindowTapEvent(type: .keyDown, keyCode: 123)
    let confirm = WindowTapEvent(type: .keyDown, keyCode: 36)
    let close = WindowTapEvent(type: .keyDown, flags: .maskCommand, keyCode: 13)
    var state = tapSnapshot()
    #expect(decide(left, state) == .pass)

    state.interface.bubble = .init(frame: .zero, hasFocusedWindow: false)
    #expect(decide(left, state).actions == [.bubbleKey(.left)])
    // With nothing focused these belong to the application underneath.
    #expect(decide(confirm, state) == .pass)
    #expect(decide(close, state) == .pass)

    state.interface.bubble?.hasFocusedWindow = true
    #expect(decide(confirm, state).actions == [.bubbleKey(.confirm)])
    #expect(decide(close, state).actions == [.bubbleKey(.closeWindow)])
}

@Test func keyboardSnapIgnoresTheBitsArrowKeysSetThemselves() {
    let flags = moveFlags.union([.maskNumericPad, .maskSecondaryFn])
    #expect(decide(.init(type: .keyDown, flags: flags, keyCode: 123), tapSnapshot()).actions
            == [.keyboardSnap(.left)])
    #expect(decide(.init(type: .keyDown, flags: moveFlags, keyCode: 5), tapSnapshot()).actions
            == [.tileFrontmostWindows])
    #expect(decide(.init(type: .keyDown, flags: moveFlags, keyCode: 0), tapSnapshot()) == .pass)
}

@Test func dockClicksAreTakenOnlyWhenBound() {
    let url = URL(fileURLWithPath: "/Applications/Example.app")
    var state = tapSnapshot()
    state.preferences.shortcutScopes = [
        DockShortcutScope(bundleIdentifier: nil, displayName: "Any", shortcuts: [
            DockShortcut(action: .hideApp, modifiers: [.shift], button: .left),
            DockShortcut(action: .newWindow, modifiers: [], button: .middle),
        ]),
        DockShortcutScope(bundleIdentifier: "com.example", displayName: "Example", shortcuts: [
            DockShortcut(action: .quitApp, modifiers: [.shift], button: .left),
        ]),
    ]
    state.interface.dockStrip = CGRect(x: 0, y: 0, width: 200, height: 100)
    state.interface.dockTargets = [.init(frame: CGRect(x: 0, y: 0, width: 50, height: 50),
                                         bundleURL: url, bundleIdentifier: "com.example")]
    let on = CGPoint(x: 10, y: 10), off = CGPoint(x: 120, y: 10)

    // The per-application binding wins over the catch-all one.
    let bound = decide(.init(type: .leftMouseDown, location: on, flags: .maskShift), state)
    #expect(bound.swallow)
    #expect(bound.actions == [.dockShortcut(.quitApp, bundleURL: url)])
    #expect(decide(.init(type: .otherMouseDown, location: on, buttonNumber: 2), state).actions
            == [.dockShortcut(.newWindow, bundleURL: url)])

    let plain = decide(.init(type: .leftMouseDown, location: on), state)
    #expect(!plain.swallow)
    #expect(plain.actions == [.dockItemClicked])
    #expect(decide(.init(type: .rightMouseDown, location: on), state).actions
            == [.dockItemClicked])
    #expect(decide(.init(type: .leftMouseDown, location: off, flags: .maskShift), state) == .pass)
}

@Test func scrollsOverTheBubbleNeverReachTheWindowBehindIt() {
    var state = tapSnapshot()
    state.interface.bubble = .init(frame: CGRect(x: 0, y: 0, width: 100, height: 100),
                                   hasFocusedWindow: true)
    let inside = CGPoint(x: 50, y: 50), outside = CGPoint(x: 150, y: 50)

    // Pixel deltas stand in when a gentle flick never reaches a whole line.
    let flick = decide(.init(type: .scrollWheel, location: inside, scrollPointY: -4), state)
    #expect(flick.swallow)
    #expect(flick.actions == [.bubbleScroll(location: inside, deltaX: 0, deltaY: -4)])

    let coasting = decide(.init(type: .scrollWheel, location: inside, scrollY: -4,
                                isMomentum: true), state)
    #expect(coasting.swallow)
    #expect(coasting.actions.isEmpty)
    #expect(decide(.init(type: .scrollWheel, location: outside, scrollY: -4), state) == .pass)
}

@Test func titleBarScrollResolvesOncePerFlick() {
    let scroll = WindowTapEvent(type: .scrollWheel, scrollY: 3)
    let state = WindowTapState()
    var preferences = tapSnapshot().preferences
    preferences.scrollTitlebarEnabled = true
    state.publish(preferences: preferences)

    let first = decide(scroll, state.current, now: 100)
    #expect(!first.swallow)
    #expect(first.actions == [.resolveTitleBarScroll(location: .zero, deltaX: 0, deltaY: 3)])
    state.apply(first.edit)
    #expect(decide(scroll, state.current, now: 100.1) == .pass)

    state.noteTitleBar(isOver: true, actedAt: 100.1)
    state.finishTitleBarResolution()
    #expect(decide(scroll, state.current, now: 100.3).swallow)

    // The next flick starts with no answer, and is not swallowed on the last one's.
    let next = decide(scroll, state.current, now: 101)
    #expect(!next.swallow)
    state.apply(next.edit)
    #expect(!state.current.scrollingOverTitleBar)
    // A resolution that never comes back does not disable the gesture for good.
    #expect(!decide(scroll, state.current, now: 107).actions.isEmpty)
}

@Test func staleGestureEditsCannotTouchANewerPress() {
    let state = WindowTapState()
    var gesture = held(.resolving)
    gesture.serial = 8
    state.apply(.beginGesture(gesture))

    state.apply(.endGesture(serial: 7))
    state.setGesturePhase(.consumed, serial: 7)
    state.apply(.touchGesture(serial: 7, at: 500))
    #expect(state.current.gesture == gesture)

    state.clearInput()
    #expect(state.current.gesture == nil)
    #expect(state.current.lastGestureSerial == 8)
}

@Test func aPressLeftToTheDockIsNotAlsoTakenAsADrag() {
    var state = tapSnapshot()
    let icon = CGRect(x: 100, y: 900, width: 50, height: 50)
    state.interface.dockStrip = CGRect(x: 0, y: 850, width: 1000, height: 150)
    state.interface.dockTargets = [.init(frame: icon,
                                         bundleURL: URL(fileURLWithPath: "/Applications/A.app"),
                                         bundleIdentifier: "a")]
    let onIcon = decide(.init(type: .leftMouseDown, location: CGPoint(x: 120, y: 920),
                              flags: moveFlags), state)
    #expect(onIcon == WindowTapDecision(swallow: false, actions: [.dockItemClicked]))

    // Beside the icons the combination still means what it means everywhere else.
    let beside = decide(.init(type: .leftMouseDown, location: CGPoint(x: 500, y: 920),
                              flags: moveFlags), state)
    #expect(beside.swallow)
}

@Test func aCoastingScrollNeverSnapsAWindow() {
    var state = tapSnapshot()
    state.preferences.scrollTitlebarEnabled = true
    state.lastTitleBarScrollAt = 100
    // Well past the throttle, where coasting used to count as a new flick.
    let coasting = WindowTapEvent(type: .scrollWheel, scrollY: 3, isMomentum: true)
    #expect(decide(coasting, state, now: 101) == .pass)
    state.scrollingOverTitleBar = true
    #expect(decide(coasting, state, now: 101) == WindowTapDecision(swallow: true))
    #expect(!decide(.init(type: .scrollWheel, scrollY: 3), state, now: 101).actions.isEmpty)
}

// MARK: - Frame writer

private final class WriteLog {
    var frames: [CGRect] = []
    /// The narrowest the pretend application lets itself become.
    var minimumWidth: CGFloat = 0
    let gate = Gate()

    func write(_ frame: CGRect) async -> CGRect? {
        frames.append(frame)
        await gate.wait()
        var applied = frame
        applied.size.width = max(minimumWidth, frame.width)
        return applied
    }
}

@Test func theFrameTheUserLetGoAtIsAlwaysWritten() async {
    let log = WriteLog()
    let writer = WindowFrameWriter { frame, _, _ in await log.write(frame) }
    for x in 0..<4 {
        writer.enqueue(.init(frame: CGRect(x: x, y: 0, width: 200, height: 100), window: 1, pid: 1))
        if x == 0 { await settle() }
    }
    log.gate.open()
    await settle()
    #expect(log.frames.map(\.minX) == [0, 3])
}

@Test func anAbandonedDragWritesNothingMore() async {
    let log = WriteLog()
    let writer = WindowFrameWriter { frame, _, _ in await log.write(frame) }
    writer.enqueue(.init(frame: CGRect(x: 0, y: 0, width: 200, height: 100), window: 1, pid: 1))
    await settle()
    writer.enqueue(.init(frame: CGRect(x: 9, y: 0, width: 200, height: 100), window: 1, pid: 1))
    writer.discard()
    log.gate.open()
    await settle()
    #expect(log.frames.map(\.minX) == [0])
}

@Test func aResizeRefusedByTheApplicationKeepsTheHeldEdge() async {
    let log = WriteLog()
    log.minimumWidth = 300
    log.gate.open()
    let writer = WindowFrameWriter { frame, _, _ in await log.write(frame) }
    writer.enqueue(.init(frame: CGRect(x: 700, y: 0, width: 200, height: 100),
                         anchor: .init(maxX: 900), window: 1, pid: 1))
    await settle()
    #expect(log.frames.last == CGRect(x: 600, y: 0, width: 300, height: 100))
}

// MARK: - Tap thread

@Test func theTapThreadSleepsWithoutATapAndReleasesItsOwnerWhenDone() async throws {
    final class Owner {}
    weak var released: Owner?
    var thread: TapThread?
    do {
        let owner = Owner()
        released = owner
        thread = TapThread(owner: owner)
    }
    thread?.start()
    let loop = try #require(thread?.waitUntilReady())
    #expect(await waitUntil(timeout: .seconds(2)) { CFRunLoopIsWaiting(loop) })
    // Asleep, not merely caught between two turns of a spin.
    var samples = 0
    for _ in 0..<20 {
        try await Task.sleep(for: .milliseconds(2))
        if CFRunLoopIsWaiting(loop) { samples += 1 }
    }
    #expect(samples == 20)
    #expect(released != nil)

    thread?.finish()
    #expect(await waitUntil(timeout: .seconds(2)) { thread?.isFinished == true })
    thread = nil
    #expect(await waitUntil(timeout: .seconds(2)) { released == nil })
}
