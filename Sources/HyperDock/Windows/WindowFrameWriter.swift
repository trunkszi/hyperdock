import CoreGraphics

/// Serialises the Accessibility writes a drag produces.
///
/// One unstructured task per drag event would let writes land out of order and the window
/// would visibly jitter backwards. Instead each request replaces the pending one and a
/// single worker applies the most recent; the intermediate positions are worthless anyway.
@MainActor
final class WindowFrameWriter {
    struct Request {
        var frame: CGRect
        /// For a resize grabbed from the left or top, the edges that must not move.
        var anchor: WindowManager.ResizeAnchor?
        var window: CGWindowID
        var pid: pid_t
    }

    /// Applies a frame and answers with the one the window took, or nil if unknown.
    typealias Write = @MainActor (CGRect, CGWindowID, pid_t) async -> CGRect?

    private let write: Write
    private let worker = SingleFlight()
    private var pending: Request?

    init(write: @escaping Write = {
        await AXCore.shared.setFrame($0, window: $1, pid: $2)
    }) {
        self.write = write
    }

    /// Everything enqueued is applied unless superseded or discarded. A drag that ends
    /// needs no call here: its last frame is where the user let go.
    func enqueue(_ request: Request) {
        pending = request
        worker.run { [weak self] in
            while let self, !Task.isCancelled, let request = self.pending {
                self.pending = nil
                await self.apply(request)
            }
        }
    }

    /// Drops what has not been written yet, for a drag that was abandoned.
    func discard() {
        pending = nil
        worker.cancel()
    }

    private func apply(_ request: Request) async {
        let applied = await write(request.frame, request.window, request.pid)
        // The application chose a different size — a minimum, or a terminal rounding to
        // whole character cells — so put the held edges back where the user left them. Not
        // remembered as a floor: a size rounded up to a cell is no lower bound, and
        // treating it as one stopped such a window shrinking. A newer request supersedes
        // the correction, since it is written next.
        guard !Task.isCancelled, pending == nil, let anchor = request.anchor, let applied,
              abs(applied.width - request.frame.width) > 0.5
                || abs(applied.height - request.frame.height) > 0.5
        else { return }
        let corrected = WindowManager.reanchored(applied, to: anchor)
        guard corrected.origin != applied.origin else { return }
        _ = await write(corrected, request.window, request.pid)
    }
}
