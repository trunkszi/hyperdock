import CoreGraphics
import Foundation
import Testing
@testable import HyperDock

/// Lets a test hold a job open and release it when it chooses.
final class Gate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func open() {
        isOpen = true
        waiting?.resume()
        waiting = nil
    }
}

func settle() async {
    for _ in 0..<20 { await Task.yield() }
}

@Test func requestsMadeWhileOneIsRunningAreDropped() async {
    let slot = SingleFlight(), gate = Gate()
    var started = 0
    for _ in 0..<50 { slot.run { started += 1; await gate.wait() } }
    await settle()
    #expect(started == 1)

    gate.open()
    await settle()
    #expect(!slot.isRunning)
    slot.run { started += 1 }
    await settle()
    #expect(started == 2)
}

@Test func aCancelledJobReturningLateDoesNotFreeItsSuccessorsSlot() async {
    let slot = SingleFlight(), old = Gate(), new = Gate()
    slot.run { await old.wait() }
    await settle()
    slot.cancel()
    slot.run { await new.wait() }
    await settle()

    old.open()
    await settle()
    #expect(slot.isRunning)
    new.open()
    await settle()
    #expect(!slot.isRunning)
}

@Test func theLatestTripWinsAndNeverOverlapsTheOneBefore() async {
    let trips = LatestOnly(), gate = Gate()
    var log: [String] = []
    trips.run {
        log.append("a began")
        await gate.wait()
        log.append(Task.isCancelled ? "a cancelled" : "a arrived")
    }
    await settle()
    let skipped = trips.run { log.append("b began") }
    let last = trips.run { log.append("c began") }
    await settle()
    #expect(log == ["a began"])

    gate.open()
    await skipped.value
    await last.value
    #expect(log == ["a began", "a cancelled", "c began"])
}

private func withHotKeyStore(_ body: (UserDefaults) async -> Void) async {
    let name = "HyperDockTests.hotkeys.\(UUID().uuidString)"
    let store = UserDefaults(suiteName: name)!
    await body(store)
    store.removePersistentDomain(forName: name)
}

@Test func aHotKeyBorrowedByARunThatDiedIsReturnedByTheNext() async {
    await withHotKeyStore { store in
        var enabled: Set<Int32> = []
        let make = {
            BorrowedHotKeys(store: store, isEnabled: { enabled.contains($0) },
                            setEnabled: { id, on in
                                if on { enabled.insert(id) } else { enabled.remove(id) }
                            })
        }
        let gate = Gate()
        let dying = make()
        let trip = Task { await dying.withEnabled(120) { await gate.wait() } }
        await settle()
        #expect(enabled == [120])

        // The process ends here, mid-switch: only the journal is left.
        make().giveBackAll()
        #expect(enabled.isEmpty)
        #expect(store.object(forKey: BorrowedHotKeys.journalKey) == nil)
        gate.open()
        await trip.value
    }
}

@Test func onlyHotKeysTheUserHadOffAreSwitchedBackOff() async {
    await withHotKeyStore { store in
        var enabled: Set<Int32> = [118]
        let keys = BorrowedHotKeys(store: store, isEnabled: { enabled.contains($0) },
                                   setEnabled: { id, on in
                                       if on { enabled.insert(id) } else { enabled.remove(id) }
                                   })
        await keys.withEnabled(118) { #expect(enabled == [118]) }
        #expect(enabled == [118])

        await keys.withEnabled(119) {
            #expect(enabled == [118, 119])
            // Quitting returns it at once; the trip unwinding afterwards must not touch a
            // shortcut the user has since switched on.
            keys.giveBackAll()
            #expect(enabled == [118])
            enabled.insert(119)
        }
        #expect(enabled == [118, 119])
    }
}

// MARK: - Hover

private func tile(_ name: String, x: CGFloat, running: Bool = true) -> AXCore.DockTile {
    AXCore.DockTile(title: name, subrole: "AXApplicationDockItem",
                    frame: CGRect(x: x, y: 0, width: 50, height: 50),
                    bundleURL: URL(fileURLWithPath: "/Applications/\(name).app"),
                    isRunning: running)
}

@Test func anIconWhoseApplicationHasExitedIsNotPreviewable() {
    let tiles = [tile("Alive", x: 0), tile("HelperOnly", x: 50), tile("Stopped", x: 100, running: false)]
    let isRunning = { (url: URL) in url.lastPathComponent != "HelperOnly.app" }
    let hit = { DockWatcher.previewableTile(at: CGPoint(x: $0, y: 25), in: tiles,
                                            isRunning: isRunning)?.title }
    #expect(hit(25) == "Alive")
    #expect(hit(75) == nil)
    #expect(hit(125) == nil)
}

@Test func movingThePointerAwayFromTheDockNeverQueriesTheWindowServer() {
    let strip = CGRect(x: 400, y: -60, width: 900, height: 180)
    let ask = { (point: CGPoint, visible: Bool) in
        DockWatcher.needsMissionControlAnswer(pointer: point, dockStrip: strip,
                                              isBubbleVisible: visible)
    }
    #expect(!ask(CGPoint(x: 800, y: 600), false))
    #expect(ask(CGPoint(x: 800, y: 30), false))
    #expect(ask(CGPoint(x: 800, y: 600), true))
}
