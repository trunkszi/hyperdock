import AppKit

/// Whether Mission Control (or App Exposé) is currently presented.
///
/// While it is up, HyperDock must get out of the way entirely: the Dock's accessibility
/// tree keeps reporting its tiles at their usual positions even though nothing of the
/// Dock is visible, so the hover watcher would happily open a preview bubble *on top of*
/// Mission Control, and the event tap would treat clicks near the bottom of the screen
/// as Dock clicks and swallow them — measured as windows that could not be selected in
/// Mission Control while HyperDock was running.
///
/// Detection: while presented, the Dock owns an on-screen display-sized window at window
/// level 18 per display (measured on macOS 26: a 2560x1440 backdrop, gone the moment
/// Mission Control closes). Level 18 specifically, and not 20: merely *revealing* the
/// auto-hidden Dock also puts a display-wide Dock window on screen, but at level 20 —
/// counting that level made this detector fire the instant the user summoned the Dock,
/// which shut down the very hover previews it exists to protect.
///
/// The check costs one window-list query, so a burst of events shares a cached answer for a
/// short interval — and callers should still ask only once the answer can change what they
/// do.
///
/// A stale answer is refreshed before the triggering event is classified. Returning the
/// old `false` while a background refresh runs would let exactly that first Mission
/// Control click fall into HyperDock's Dock/drag handlers and potentially be swallowed.
///
/// Asked from the event tap's thread as well as the main one, which is why the event tap
/// measures for itself instead of reading an answer the main actor published: that answer
/// would be stale by exactly as long as the main actor was busy.
nonisolated enum MissionControlDetector {

    enum RefreshDecision: Equatable, Sendable {
        case useCachedValue
        case measureNow
    }

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var answer = false
        private var measuredAt = -TimeInterval.infinity

        var current: (answer: Bool, measuredAt: TimeInterval) { lock.withLock { (answer, measuredAt) } }

        func store(_ answer: Bool, measuredAt: TimeInterval) {
            lock.withLock {
                // Two threads may measure at once; the later look wins.
                guard measuredAt >= self.measuredAt else { return }
                self.answer = answer
                self.measuredAt = measuredAt
            }
        }
    }

    private static let cache = Cache()
    /// Long enough to absorb a burst of pointer events, short enough that a freshly
    /// opened Mission Control is noticed before the user's pointer reaches a tile.
    private static let cacheLifetime: TimeInterval = 0.25

    static func refreshDecision(
        now: TimeInterval,
        cachedAt: TimeInterval,
        cacheLifetime: TimeInterval
    ) -> RefreshDecision {
        guard now - cachedAt >= cacheLifetime else {
            return .useCachedValue
        }
        return .measureNow
    }

    static var isActive: Bool {
        // Uptime, not the wall clock: set back an hour, that kept the old answer for an hour.
        let now = ProcessInfo.processInfo.systemUptime
        let cached = cache.current
        guard refreshDecision(
            now: now,
            cachedAt: cached.measuredAt,
            cacheLifetime: cacheLifetime
        ) == .measureNow else { return cached.answer }
        // Outside the lock: the query is a round trip to the WindowServer, and holding it
        // would have one thread wait on the other's.
        let answer = measure()
        cache.store(answer, measuredAt: now)
        return answer
    }

    private static func measure() -> Bool {
        guard let entries = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }

        // The smallest display bounds on this machine, as the threshold for "covers a
        // display". Recomputing per call keeps hot-unplugged displays from skewing it.
        // CoreGraphics rather than `NSScreen`, which belongs to the main thread.
        let smallestDisplayWidth = activeDisplayWidths().min() ?? 1024

        for entry in entries {
            guard (entry[kCGWindowOwnerName as String] as? String) == "Dock",
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  layer == 18,
                  let bounds = entry[kCGWindowBounds as String] as? [String: CGFloat],
                  (bounds["Width"] ?? 0) >= smallestDisplayWidth
            else { continue }
            return true
        }
        return false
    }

    private static func activeDisplayWidths() -> [CGFloat] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return [] }
        return displays.prefix(Int(count)).map { CGDisplayBounds($0).width }
    }
}
