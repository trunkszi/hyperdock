import Foundation

/// System hotkeys HyperDock has switched on for a moment, and owes back switched off.
///
/// The switch lives in the window server and outlives the process, so an in-memory promise
/// to undo it is not enough: quitting or crashing within the second a desktop switch takes
/// left the user's disabled shortcut enabled for good. Each loan is therefore written down
/// before it is taken, and whatever a previous run still owed is returned at launch.
@MainActor
final class BorrowedHotKeys {
    static let shared = BorrowedHotKeys(store: .standard,
                                        isEnabled: CGS.isSymbolicHotKeyEnabled,
                                        setEnabled: CGS.setSymbolicHotKey)

    static let journalKey = "borrowedSymbolicHotKeys.v1"

    private let store: UserDefaults
    private let isEnabled: (Int32) -> Bool
    private let setEnabled: (Int32, Bool) -> Void

    /// Kept beside the journal, which "Reset settings" can wipe mid-loan.
    private var borrowed: Set<Int32>

    init(store: UserDefaults,
         isEnabled: @escaping (Int32) -> Bool,
         setEnabled: @escaping (Int32, Bool) -> Void) {
        self.store = store
        self.isEnabled = isEnabled
        self.setEnabled = setEnabled
        borrowed = Set((store.array(forKey: Self.journalKey) as? [Int] ?? [])
            .compactMap(Int32.init(exactly:)))
    }

    /// Runs `body` with the hotkey enabled, leaving it as it was found.
    func withEnabled<T>(_ id: Int32, _ body: () async -> T) async -> T {
        // One the user has on is not ours to switch off afterwards.
        guard !isEnabled(id) else { return await body() }
        borrowed.insert(id)
        writeJournal()
        setEnabled(id, true)
        defer { giveBack(id) }
        return await body()
    }

    func giveBackAll() {
        for id in borrowed { giveBack(id) }
    }

    private func giveBack(_ id: Int32) {
        // Already returned, by a quit that came while the switch was still in progress.
        guard borrowed.contains(id) else { return }
        setEnabled(id, false)
        borrowed.remove(id)
        writeJournal()
    }

    private func writeJournal() {
        if borrowed.isEmpty {
            store.removeObject(forKey: Self.journalKey)
        } else {
            store.set(borrowed.map(Int.init).sorted(), forKey: Self.journalKey)
        }
    }
}
