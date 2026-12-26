import Foundation

/// Room for one asynchronous job at a time. A request made while one is running is dropped.
///
/// For work whose next answer supersedes this one anyway, such as re-reading the Dock:
/// without an owner, a slow reply lets every pointer event queue another read.
@MainActor
final class SingleFlight {
    private var task: Task<Void, Never>?
    private var generation: UInt = 0

    var isRunning: Bool { task != nil }

    /// `operation` has to check `Task.isCancelled` after each suspension, before it writes
    /// anything: a cancelled job still runs to its end.
    func run(_ operation: @escaping @MainActor () async -> Void) {
        guard task == nil else { return }
        generation &+= 1
        let current = generation
        task = Task {
            await operation()
            // A job cancelled and replaced must not free its successor's slot.
            if generation == current { task = nil }
        }
    }

    /// Frees the slot at once, so the next `run` starts without waiting for the old job.
    func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
    }
}

/// Runs only the most recent job, and never two at once.
///
/// A new job cancels the one before it and waits for it to unwind, so whatever that one
/// changed for its own duration has been put back before the next begins.
@MainActor
final class LatestOnly {
    private var task: Task<Void, Never>?

    @discardableResult
    func run(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = task
        previous?.cancel()
        let next = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await operation()
        }
        task = next
        return next
    }

    /// Asks the current job to stop. It keeps its place, so a later `run` still waits.
    func cancel() {
        task?.cancel()
    }
}

/// Polls `condition` until it holds, and reports whether it did before `timeout` ran out or
/// the task was cancelled.
@MainActor
func waitUntil(timeout: Duration, every interval: Duration = .milliseconds(20),
               _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
        try? await Task.sleep(for: interval)
    }
    return true
}
