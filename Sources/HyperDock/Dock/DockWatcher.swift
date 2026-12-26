import AppKit
import Foundation

/// Watches the pointer and decides when a preview bubble should open, change or close,
/// and dispatches the modifier-click shortcuts bound to Dock icons.
///
/// Hover detection uses a global `NSEvent` monitor rather than a `CGEventTap`. Measured,
/// the monitor drops events — 73 of 100 delivered, 16.7 ms median gap — which is fine for
/// "is the pointer resting on an icon" and avoids taking on a second tap.
///
/// Reading the Dock is comparatively expensive, so a cheap geometric gate runs first:
/// only when the pointer is within a strip along the Dock's screen edge does the
/// Accessibility query run at all.
@MainActor
final class DockWatcher: BubbleKeyboardHandling, AuthorizedService {
    private let panelController: PreviewPanelController
    private let windowManager: WindowManager
    private var monitor: Any?
    private let observers = NotificationObserverBag()

    private var activationTask: Task<Void, Never>?
    private var dismissalTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    /// Invalidates thumbnail callbacks and other work belonging to an older bubble.
    private var bubbleGeneration: UInt = 0

    /// The tile the bubble is currently open for.
    private var activeTile: AXCore.DockTile?
    private var activeApplication: NSRunningApplication?
    /// The windows the open bubble is showing, so a batch action knows its targets
    /// without asking for the list again and risking a different answer.
    private var activeWindows: [WindowInfo] = []

    /// The most recent Dock tile geometry, kept so the event tap can hit-test a click
    /// without making an Accessibility call on the event delivery path.
    private var tileSnapshot: [AXCore.DockTile] = [] {
        didSet {
            guard tileSnapshot != oldValue else { return }
            rebuildDockTargets()
        }
    }

    /// `tileSnapshot` reduced to what a click can act on, for the event tap.
    private var dockTargets: [WindowTapInterface.DockTarget] = []

    /// Bundle identifiers of running applications by URL. Kept because the Dock's tiles
    /// are re-read up to twenty times a second under the pointer while the set of running
    /// applications hardly ever changes.
    private var bundleIdentifiers: [URL: String?] = [:]
    private var bundleIdentifiersAreStale = true
    /// Tiles the table could not answer for even when fresh, so one such icon does not
    /// have it rebuilt on every frame of the Dock's animation.
    private var unresolvedTiles: Set<URL> = []

    private var dockStrip: CGRect = .zero {
        didSet {
            guard dockStrip != oldValue else { return }
            windowManager.publishInterface()
        }
    }
    /// The display `dockStrip` was computed for, so a pointer arriving on a different
    /// screen can force a refresh instead of hit-testing against another monitor's Dock.
    private var dockScreen: NSScreen?
    private var dockEdge: DockEdge = .bottom
    private var lastStripRefresh = -TimeInterval.infinity

    private var lastTileQuery = -TimeInterval.infinity
    private var lastBubbleScroll = -TimeInterval.infinity
    private let tileQuery = SingleFlight()
    private let geometryRefresh = SingleFlight()
    private let navigator = SpaceNavigator()

    /// Re-checks the Dock while the pointer sits in the strip but no tile is under it.
    ///
    /// With auto-hide, the icons slide up over a couple of hundred milliseconds. A
    /// pointer that arrives and then holds perfectly still generates no further mouse
    /// events, so without this the reveal would finish with nothing left to notice it and
    /// the bubble would never open.
    private var revealTask: Task<Void, Never>?

    /// Closes a bubble the pointer has silently left. See `startPresenceWatchdog`.
    private var presenceTask: Task<Void, Never>?

    /// Re-aims a newly opened bubble once the Dock has settled. See `startAnchorSettle`.
    private var anchorSettleTask: Task<Void, Never>?

    /// Where the pointer was on the previous event, for hover-intent.
    private var previousPointer: CGPoint?

    /// The screen the pointer was on at the previous event, so crossing displays is seen
    /// as the single moment it is rather than as a state that lasts.
    private var previousPointerScreen: NSScreen?

    /// The Dock's thickness — the short side of its tiles' union — from the last
    /// geometry refresh. Used to tell whether the pointer on another display is close
    /// enough to that display's Dock edge to pull the Dock across.
    private var dockThickness: CGFloat = 0

    /// An application this process has just asked to come forward from a bubble that
    /// stays open, and until when its activation is expected.
    ///
    /// With "hide when a preview is clicked" turned off, raising the clicked window
    /// activates its application, and the activation observer — which closes the bubble
    /// for any application coming forward — took the bubble down anyway. The setting
    /// therefore only ever worked for windows of the application that was already in front.
    private var expectedActivation: (pid: pid_t, deadline: TimeInterval)?

    init(panelController: PreviewPanelController, windowManager: WindowManager) {
        self.panelController = panelController
        self.windowManager = windowManager
    }

    // MARK: - Lifecycle

    func start() {
        guard monitor == nil else { return }
        guard let installedMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved],
            // Global monitors are always called on the main thread.
            handler: { [weak self] _ in
                MainActor.assumeIsolated { self?.pointerMoved() }
            }
        ) else {
            Log.dock.error("could not create global mouse monitor")
            return
        }
        monitor = installedMonitor

        // Plugging in a display, changing resolution or rearranging monitors moves both
        // the Dock and the coordinate origin, invalidating the cached strip.
        let screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.closeBubble()
                // One already in flight may have measured the old arrangement.
                self?.geometryRefresh.cancel()
                self?.refreshDockGeometry()
            }
        }
        observers.insert(screenObserver, center: .default)

        // A Space switch takes the pointer somewhere the bubble no longer describes, and
        // it arrives without any mouse-moved event to notice it by.
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let spaceObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.closeBubble() }
        }
        observers.insert(spaceObserver, center: workspaceCenter)

        // Another application coming forward means the user has moved on, and one case
        // matters more than the rest: Mission Control runs as the Dock, and the bubble
        // sits at `.popUpMenu` level across all Spaces — so an open bubble is drawn *over*
        // Mission Control and swallows the clicks meant for the windows behind it. Waiting
        // for the pointer watchdog is too slow when the thing being covered is the picker
        // the user is trying to use.
        let activationObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            // Read here: `Notification` is not Sendable, a pid is.
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                        as? NSRunningApplication)?.processIdentifier
            Task { @MainActor in self?.applicationActivated(pid: pid) }
        }
        observers.insert(activationObserver, center: workspaceCenter)

        // AX application elements are process-specific. Retaining one after its process
        // exits is both useless and an unbounded cache growth path over a long session.
        let terminationObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            // A click on the icon of an application that has gone is the Dock's, to launch
            // it again; until the tiles are next read they still say it is running.
            Task { @MainActor in self?.runningApplicationsChanged() }
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication else { return }
            AXCore.shared.forget(pid: application.processIdentifier)
        }
        observers.insert(terminationObserver, center: workspaceCenter)

        let launchObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.runningApplicationsChanged() }
        }
        observers.insert(launchObserver, center: workspaceCenter)

        windowManager.keyboardTarget = self
        windowManager.dockClickHandler = { [weak self] bound in
            self?.handleDockClick(bound)
        }
        windowManager.bubbleScrollHandler = { [weak self] location, deltaY, deltaX in
            self?.handleBubbleScroll(at: location, deltaY: deltaY, deltaX: deltaX)
        }
        windowManager.interfaceProvider = { [weak self] in
            self?.tapInterface ?? WindowTapInterface()
        }
        panelController.onPresentationChange = { [weak self] in
            self?.windowManager.publishInterface()
        }

        refreshDockGeometry()
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        tileQuery.cancel()
        geometryRefresh.cancel()
        navigator.cancel()
        observers.removeAll()
        windowManager.keyboardTarget = nil
        windowManager.dockClickHandler = nil
        windowManager.bubbleScrollHandler = nil
        // Before the bubble closes: it fades, and the tap must stop taking keys for it now.
        windowManager.interfaceProvider = nil
        panelController.onPresentationChange = nil
        closeBubble()
    }

    // MARK: - Pointer handling

    private func pointerMoved() {
        let preferences = Preferences.shared
        guard preferences.windowPreviewsEnabled, !preferences.disabled else {
            closeBubble()
            return
        }
        guard Permissions.shared.hasAccessibility else { return }

        let mouse = NSEvent.mouseLocation
        let now = ProcessInfo.processInfo.systemUptime
        defer { previousPointer = mouse }

        // The Dock's accessibility tree keeps reporting tiles at their usual positions
        // while Mission Control is presented, so without this the pointer dipping to the
        // bottom of the screen opens a preview bubble on top of Mission Control.
        if Self.needsMissionControlAnswer(pointer: mouse, dockStrip: dockStrip,
                                          isBubbleVisible: panelController.isVisible),
           MissionControlDetector.isActive {
            closeBubble()
            return
        }

        // Moving into the bubble itself must not dismiss it — that is how the user
        // reaches the previews.
        if panelController.contains(screenPoint: mouse) {
            cancelDismissal()
            return
        }

        // The cached strip belongs to one display. On a multi-display Mac the Dock
        // follows the pointer to whichever screen it was last pushed against, so a strip
        // computed for the previous screen is not merely stale, it is on the wrong
        // monitor — and the five-second timer would leave hovering dead there for up to
        // that long. Crossing to another screen refreshes immediately.
        //
        // Only the crossing itself, and the approach to that screen's Dock edge, count.
        // This used to test "the pointer is on a screen other than the Dock's", which
        // stays true the whole time the user works on the other display: every mouse
        // event there re-read the entire Dock over Accessibility, at the 0.3 s throttle,
        // indefinitely. The Dock can only move to this screen when the pointer is pushed
        // against its Dock edge, so that is the one place worth watching continuously.
        let pointerScreen = ScreenGeometry.screen(containing: mouse)
        let crossedScreens = previousPointerScreen != nil && pointerScreen !== previousPointerScreen
        previousPointerScreen = pointerScreen
        let reachingForDock = dockScreen != nil && pointerScreen !== dockScreen
            && pointerScreen.map {
                Self.isNearDockEdge(mouse, of: $0.frame, edge: dockEdge,
                                    thickness: dockThickness)
            } == true
        if crossedScreens || reachingForDock || now - lastStripRefresh > 5 {
            // Still throttled, or a pointer sweeping along a screen boundary would queue
            // an Accessibility query on every event.
            if now - lastStripRefresh > 0.3 {
                refreshDockGeometry()
            }
        }

        guard dockStrip.contains(mouse) else {
            // Hover intent: leaving the Dock strip *towards* an open bubble is the user
            // reaching for it, not leaving. Dismissing there is the classic hover-menu
            // failure — the target vanishes exactly as you move to it.
            if isMovingTowardBubble(from: previousPointer, to: mouse) {
                cancelDismissal()
                return
            }
            scheduleDismissal()
            return
        }

        // Inside the strip: ask the Dock where its icons actually are. Throttled, and
        // never re-entrant, because with auto-hide the frames change continuously during
        // the reveal animation and each query costs real time.
        guard !tileQuery.isRunning, now - lastTileQuery > 0.05 else { return }
        lastTileQuery = now

        tileQuery.run { [weak self] in
            let tiles = await AXCore.shared.dockTiles()
            guard let self, !Task.isCancelled else { return }
            self.tileSnapshot = tiles
            // Judged against where the pointer is *now*, not where it was when the query
            // began. The query takes real time, and events that arrived meanwhile have
            // already been handled with newer positions: a pointer that has since left
            // the strip was already given its dismissal, and evaluating the old position
            // afterwards re-armed an activation for an icon the user had left. A pointer
            // that has reached the bubble, or left the strip, is the newer events' to
            // decide; this answer is only still relevant inside the strip.
            let current = NSEvent.mouseLocation
            guard !self.panelController.contains(screenPoint: current),
                  self.dockStrip.contains(current) else { return }
            self.evaluate(tiles: tiles, mouse: current)
        }
    }

    /// Whether this pointer event could open or keep a bubble, and so has to know about
    /// Mission Control.
    ///
    /// Asking is a window-list round trip — 3 ms of CPU and 7 ms of blocked main thread,
    /// measured — and asking for every movement anywhere on screen was much of what the
    /// app cost while the user worked in other applications.
    nonisolated static func needsMissionControlAnswer(pointer: CGPoint, dockStrip: CGRect,
                                                      isBubbleVisible: Bool) -> Bool {
        isBubbleVisible || dockStrip.contains(pointer)
    }

    /// True when the pointer is heading into the open bubble.
    ///
    /// Deliberately simple: a strict "safe triangle" between the cursor and the bubble's
    /// far corners is the textbook solution, but it misfires when the bubble is wide and
    /// the pointer is near its edge. Requiring movement toward the bubble plus proximity
    /// covers the real case — a diagonal reach — without stranding the bubble open when
    /// the user is plainly going somewhere else.
    private func isMovingTowardBubble(from previous: CGPoint?, to current: CGPoint) -> Bool {
        guard panelController.isVisible, let previous else { return false }
        let bubble = panelController.frame
        guard !bubble.isEmpty else { return false }

        // Only within a short reach of the bubble; beyond that the user has moved on.
        let reach: CGFloat = 90
        guard bubble.insetBy(dx: -reach, dy: -reach).contains(current) else { return false }

        let toBubble = CGPoint(x: bubble.midX - previous.x, y: bubble.midY - previous.y)
        let travel = CGPoint(x: current.x - previous.x, y: current.y - previous.y)
        // A positive dot product means the movement has a component toward the bubble.
        return toBubble.x * travel.x + toBubble.y * travel.y > 0
    }

    private func evaluate(tiles: [AXCore.DockTile], mouse: CGPoint) {
        guard let hit = tile(at: mouse, in: tiles) else {
            // Off every icon: abandon any countdown so returning to the same icon starts
            // a fresh one rather than being suppressed as "already pending".
            activationTask?.cancel()
            pendingTile = nil
            scheduleRevealRecheck()
            scheduleDismissal()
            return
        }
        revealTask?.cancel()
        revealTask = nil

        if hit.bundleURL == activeTile?.bundleURL {
            cancelDismissal()
            // Back on the icon whose bubble is showing: a countdown started for another
            // icon on the way here is no longer wanted. Left running, a quick A → B → A
            // opened B's bubble while the pointer rested on A.
            activationTask?.cancel()
            activationTask = nil
            pendingTile = nil
            // The icon may have moved since its bubble opened — the Dock was still
            // sliding in, or magnification has grown it — so keep the bubble aimed at it.
            activeTile = hit
            panelController.reanchor(to: hit.frame)
            return
        }
        scheduleActivation(for: hit)
    }

    /// Polls briefly while a hidden Dock finishes revealing under a still pointer.
    ///
    /// A `Task` loop rather than a `Timer`: the timer's closure is not isolated to the
    /// main actor, so its captured state trips Swift 6's concurrency checking, whereas
    /// this stays on the actor throughout.
    private func scheduleRevealRecheck() {
        guard revealTask == nil else { return }
        revealTask = Task { [weak self] in
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled, let self else { return }
                let mouse = NSEvent.mouseLocation
                guard self.dockStrip.contains(mouse) else {
                    self.revealTask = nil
                    return
                }
                let tiles = await AXCore.shared.dockTiles()
                guard !Task.isCancelled else { return }
                self.tileSnapshot = tiles
                if self.tile(at: NSEvent.mouseLocation, in: tiles) != nil {
                    self.revealTask = nil
                    self.evaluate(tiles: tiles, mouse: NSEvent.mouseLocation)
                    return
                }
            }
            self?.revealTask = nil
        }
    }

    private func tile(at appKitPoint: CGPoint, in tiles: [AXCore.DockTile]) -> AXCore.DockTile? {
        Self.previewableTile(at: ScreenGeometry.accessibilityPoint(fromAppKit: appKitPoint),
                             in: tiles,
                             isRunning: { runningApplication(for: $0) != nil })
    }

    /// The application icon under a point, if there is a process whose windows it can show.
    ///
    /// The Dock's own running mark is not enough. It stays on while any helper of the
    /// application survives, after the application itself has exited — measured on a cloud
    /// client whose sync service outlives it. Counting down for such an icon ends in a
    /// lookup that fails, over and over for as long as the pointer moves on it.
    nonisolated static func previewableTile(
        at point: CGPoint, in tiles: [AXCore.DockTile], isRunning: (URL) -> Bool
    ) -> AXCore.DockTile? {
        guard let hit = tiles.first(where: {
            $0.isApplication && $0.isRunning && $0.frame.contains(point)
        }), let url = hit.bundleURL, isRunning(url) else { return nil }
        return hit
    }

    // MARK: - Dock click shortcuts

    /// What the event tap hit-tests against, in its own top-left-origin space.
    private var tapInterface: WindowTapInterface {
        WindowTapInterface(
            bubble: panelController.inputFrame.map {
                .init(frame: $0, hasFocusedWindow: panelController.focusedWindow != nil)
            },
            dockStrip: ScreenGeometry.accessibilityRect(fromAppKit: dockStrip),
            dockTargets: dockTargets)
    }

    private func runningApplicationsChanged() {
        bundleIdentifiersAreStale = true
        rebuildDockTargets()
    }

    private func rebuildDockTargets() {
        let running = tileSnapshot.filter { $0.isApplication && $0.isRunning }
        let urls = Set(running.compactMap(\.bundleURL))
        let isUnknown = { (url: URL) in
            self.bundleIdentifiers[url] == nil && !self.unresolvedTiles.contains(url)
        }
        // A tile for an application the table has never heard of means the table is behind
        // — not every process that can own a Dock icon announces its launch.
        if bundleIdentifiersAreStale || urls.contains(where: isUnknown) {
            bundleIdentifiersAreStale = false
            bundleIdentifiers = NSWorkspace.shared.runningApplications.reduce(into: [:]) {
                guard let url = $1.bundleURL, $0[url] == nil else { return }
                $0.updateValue($1.bundleIdentifier, forKey: url)
            }
            unresolvedTiles = urls.filter { bundleIdentifiers[$0] == nil }
        }
        dockTargets = running.compactMap { tile in
            guard let url = tile.bundleURL, let identifier = bundleIdentifiers[url]
            else { return nil }
            return .init(frame: tile.frame, bundleURL: url, bundleIdentifier: identifier)
        }
        windowManager.publishInterface()
    }

    /// Follows a Dock click the event tap has already answered: swallowed when `bound`
    /// names an action, left to the Dock otherwise.
    private func handleDockClick(_ bound: (action: DockAction, bundleURL: URL)?) {
        guard let bound else {
            if Preferences.shared.hideWhenDockItemClicked { closeBubble() }
            return
        }
        closeBubble()
        guard let application = runningApplication(for: bound.bundleURL) else { return }
        WindowActions.perform(bound.action, on: application)
    }

    // MARK: - Bubble lifecycle

    /// The tile an activation is already counting down for.
    private var pendingTile: URL?

    /// A pending hover supersedes the currently displayed tile. With no pending hover,
    /// refreshes for the displayed bubble remain valid even after the pointer left it.
    private func isCurrentRequest(for bundleURL: URL) -> Bool {
        if let pendingTile { return pendingTile == bundleURL }
        return activeTile?.bundleURL == bundleURL
    }

    private func scheduleActivation(for tile: AXCore.DockTile) {
        cancelDismissal()

        // Restarting the countdown on every pointer event would mean it never finishes:
        // the pointer is re-sampled roughly every 50 ms while it rests on an icon, and
        // the activation delay defaults to 70 ms, so the tiniest hand movement kept
        // resetting the timer and the bubble never appeared. Only a move to a *different*
        // icon should restart it.
        guard pendingTile != tile.bundleURL else { return }

        activationTask?.cancel()
        pendingTile = tile.bundleURL

        let delay = Duration.milliseconds(Preferences.shared.activationDelay)
        activationTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.openBubble(for: tile)
        }
    }

    private func openBubble(
        for tile: AXCore.DockTile,
        queryPurpose: WindowIndex.QueryPurpose = .interactivePreview
    ) async {
        guard let bundleURL = tile.bundleURL,
              let application = runningApplication(for: bundleURL) else {
            // It quit while the countdown ran.
            Log.dock.debug("open \(tile.title, privacy: .public): no longer running")
            pendingTile = nil
            return
        }

        let pid = application.processIdentifier
        let options = WindowQueryOptions.current()
        let windows = await WindowIndex.shared.windows(
            forPID: pid,
            preferences: options,
            purpose: queryPurpose
        )
        guard !Task.isCancelled, isCurrentRequest(for: bundleURL) else { return }
        await ThumbnailEngine.shared.prune(keeping: Set(windows.map(\.id)))
        guard !Task.isCancelled, isCurrentRequest(for: bundleURL) else { return }
        Log.dock.debug("open \(tile.title, privacy: .public): \(windows.count) windows")

        guard !windows.isEmpty else { closeBubble(); return }
        if windows.count == 1 && Preferences.shared.skipWhenSingleWindow {
            closeBubble()
            return
        }

        let isShown = panelController.show(
            windows: windows,
            applicationName: tile.title,
            tileFrame: tile.frame,
            edge: dockEdge,
            onSelect: { [weak self] window in self?.select(window) },
            onClose: { [weak self] window in self?.close(window) },
            onNewWindow: { [weak self] in
                guard let application = self?.activeApplication else { return }
                WindowActions.newWindow(for: application)
                self?.closeBubble()
            },
            onMinimizeAll: { [weak self] in
                guard let application = self?.activeApplication else { return }
                WindowActions.minimizeAllWindows(application)
                self?.closeBubble()
            },
            onCloseAll: { [weak self] in self?.closeAll() },
            onTileAll: { [weak self] in
                guard let application = self?.activeApplication else { return }
                WindowActions.tileWindows(of: application)
                self?.closeBubble()
            }
        )
        // Refused while a click waits for the panel to leave the screen. Recording the
        // bubble as open regardless kept capturing for a panel nobody could see, and took
        // the next hover on this icon for one that was already answered.
        guard isShown else {
            pendingTile = nil
            return
        }

        activeTile = tile
        activeApplication = application
        activeWindows = windows
        bubbleGeneration &+= 1
        startThumbnailCapture(for: windows)
        startPeriodicRefresh(for: windows)
        startPresenceWatchdog()
        startAnchorSettle(for: bundleURL)
    }

    /// Re-reads the icon's frame once the Dock has had time to finish moving.
    ///
    /// `evaluate` re-anchors on pointer movement, but the common case needs no movement at
    /// all: the pointer pushes into an auto-hidden Dock and rests, the bubble opens from a
    /// frame taken mid-slide, and the Dock finishes sliding under a still pointer that
    /// produces no further events. One look after the reveal animation is enough.
    private func startAnchorSettle(for bundleURL: URL) {
        anchorSettleTask?.cancel()
        anchorSettleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let tiles = await AXCore.shared.dockTiles()
            guard !Task.isCancelled, let self,
                  self.activeTile?.bundleURL == bundleURL,
                  let tile = tiles.first(where: { $0.bundleURL == bundleURL })
            else { return }
            self.tileSnapshot = tiles
            self.activeTile = tile
            self.panelController.reanchor(to: tile.frame)
        }
    }

    /// Handles a scroll landing on the preview bubble.
    ///
    /// An upward flick over a preview selects that window, which is the same thing a click
    /// on it does. On a trackpad the two are one continuous motion — the fingers are
    /// already resting on the card — so this saves the deliberate press that interrupts it.
    ///
    /// Everything over the bubble has already been swallowed by the event tap, acted on
    /// here or not.
    private func handleBubbleScroll(at location: CGPoint, deltaY: Int64, deltaX: Int64) {
        let point = ScreenGeometry.appKitPoint(fromAccessibility: location)
        guard panelController.contains(screenPoint: point) else { return }

        // Only a *dominantly* vertical movement is a gesture aimed at a card. A sideways
        // swipe carries a stray ±1 on the vertical axis, and acting on that sign turns a
        // horizontal sweep into an accidental minimise.
        guard abs(deltaY) > abs(deltaX) else { return }

        // "Upward" is a physical gesture, not a sign. With natural scrolling — the
        // system default — fingers moving up report a *negative* vertical delta; with it
        // off, a positive one. Reading the raw sign selected on the opposite gesture for
        // every natural-scrolling user (measured here: swipescrolldirection = 1, upward
        // flicks arrived negative and were swallowed without selecting).
        let naturalScrolling = (UserDefaults.standard
            .object(forKey: "com.apple.swipescrolldirection") as? Bool) ?? true
        let upward = naturalScrolling ? deltaY < 0 : deltaY > 0

        // A flick sends a burst of events. Only the first is acted on, or one gesture
        // would fire a dozen times over — and the shared stamp also keeps the tail of an
        // upward flick from being read as a downward one.
        let now = ProcessInfo.processInfo.systemUptime
        guard deltaY != 0, now - lastBubbleScroll > 0.5 else { return }
        lastBubbleScroll = now

        // Whichever card the pointer is over — the model already tracks it for the hover
        // highlight, so no geometry has to be recomputed here.
        guard let window = panelController.focusedWindow else { return }

        // The two vertical gestures mirror each other: up brings the window to the user,
        // down puts it away.
        if upward {
            select(window)
        } else {
            minimize(window)
        }
    }

    /// Minimises a window from its preview card, leaving the bubble up.
    ///
    /// The bubble stays because putting a window away is housekeeping, not navigation:
    /// the user is often sweeping the row and parking several windows in one visit, and
    /// closing the bubble would make each one cost a fresh hover. The reload keeps the
    /// card honest — it stays in the row wearing its minimised look.
    private func minimize(_ window: WindowInfo) {
        Task { [weak self] in
            _ = await AXCore.shared.setMinimized(true, window: window.id,
                                                 pid: window.pid)
            await self?.reloadActiveBubble()
        }
    }

    /// Switches to a window, crossing to its Space first when it lives on another one.
    ///
    /// Without the Space switch this silently does nothing for any off-Space window,
    /// because Accessibility cannot even see such a window to raise it — which is most
    /// of what this feature exists to show.
    private func select(_ window: WindowInfo) {
        // Where to go, resolved against the window server *now*.
        //
        // Never from the snapshot taken when the bubble opened: that goes stale as soon as
        // the current Space changes — which the previous click may itself have caused —
        // and acting on it switches *away* from the Space the window is on.
        //
        // The card can also outlive the window it names. Some applications retire and
        // recreate their windows constantly, so by the time a card is clicked its window
        // may be on no Space at all; without the fallback the click silently degrades into
        // "activate the application", which brings it up on the desktop already showing.
        let activationTarget = CGS.activationTargetToReach(window: window.id, pid: window.pid)
        let destination = activationTarget?.space

        // "Hide when a preview is clicked" turned off means the user wants to keep
        // scanning the same application's windows — so leave the bubble up. Reaching
        // another Space is the exception: the panel joins all Spaces, so it would be
        // captured into the transition and slide across with the desktop.
        guard Preferences.shared.hideWhenPreviewClicked || destination != nil else {
            // Only what could open a *different* bubble is stopped. `cancelWork` also
            // stops thumbnail capture and refresh and invalidates their generation, which
            // left the bubble that is staying up with frozen or missing previews.
            activationTask?.cancel()
            activationTask = nil
            pendingTile = nil
            cancelDismissal()
            // The raise activates the window's application, and that activation must not
            // be read as the user moving on.
            expectedActivation = (window.pid, ProcessInfo.processInfo.systemUptime + 1.5)
            navigator.raiseInPlace(window)
            return
        }

        cancelWork()
        // Now, not when the trip ends: by then this may describe a bubble opened since.
        clearActive()
        navigator.cancel()

        // Tear the bubble down *before* touching Spaces, and wait for it to finish.
        //
        // The panel carries `.canJoinAllSpaces`, so it exists on both the Space being
        // left and the one being entered. Starting a switch while it is still on screen
        // lets the WindowServer capture it into the transition snapshot, and it visibly
        // slides across with the desktop — the flash. Once the panel is genuinely off
        // screen there is nothing left to capture.
        panelController.hide { [weak self] in
            Task { @MainActor in self?.navigator.go(to: window, via: activationTarget) }
        }
    }

    /// Closes the bubble because another application came forward — unless it is the one
    /// a kept-open bubble has just raised a window of. See `expectedActivation`.
    private func applicationActivated(pid: pid_t?) {
        if let expected = expectedActivation, let pid,
           expected.pid == pid, ProcessInfo.processInfo.systemUptime < expected.deadline {
            return
        }
        closeBubble()
    }

    /// Cancels everything driving an open bubble without touching the panel itself.
    private func cancelWork() {
        bubbleGeneration &+= 1
        expectedActivation = nil
        anchorSettleTask?.cancel()
        anchorSettleTask = nil
        activationTask?.cancel()
        activationTask = nil
        pendingTile = nil
        revealTask?.cancel()
        revealTask = nil
        cancelDismissal()
        thumbnailTask?.cancel()
        thumbnailTask = nil
        refreshTask?.cancel()
        refreshTask = nil
    }

    /// Closes a window and takes its preview away.
    ///
    /// The card is removed straight away rather than after the fact. `close` returns as
    /// soon as it has *pressed* the close button, but the window server takes a moment to
    /// retire the window, so re-reading the list immediately still finds it and the
    /// preview count never changed — close a window of two and both previews stayed.
    ///
    /// So: drop the card optimistically for instant feedback, wait for the window to
    /// actually disappear, then reconcile against reality. If the close did not take, the
    /// reconcile puts the card back rather than leaving a lie on screen.
    private func close(_ window: WindowInfo) {
        panelController.removeWindow(window.id)

        Task { [weak self] in
            let pressed = await AXCore.shared.close(window: window.id, pid: window.pid)
            if pressed, await Self.awaitDisappearance(of: window.id, pid: window.pid) {
                await WindowIndex.shared.noteClosed(window.id)
            }
            await self?.reloadActiveBubble()
        }
    }

    /// Waits, briefly, for a closed window to actually be gone, and says whether it went.
    ///
    /// Asks Accessibility rather than `CGWindowListCopyWindowInfo`, because a closed window
    /// never leaves the latter — measured on TextEdit, the entry outlives the window
    /// indefinitely, so polling it would spend the whole timeout and always conclude the
    /// close had failed.
    ///
    /// Returning `false` covers both "still there" and "could not tell", which is the
    /// conservative reading: a window that put up a save sheet has not closed, and neither
    /// answer should be recorded as a close.
    private static func awaitDisappearance(of id: CGWindowID, pid: pid_t,
                                           timeout: Duration = .milliseconds(700)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            guard let live = await AXCore.shared.liveWindowIDs(pid: pid) else { return false }
            if !live.contains(id) { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return false
    }

    /// Closes every window in the open bubble.
    ///
    /// Deliberately not a loop of `close(_:)`: that reconciles after each one, so a bubble
    /// of six windows would rebuild itself six times and flicker through the sequence.
    /// The cards all go at once, then the app is asked to close each window, and the list
    /// is reconciled a single time at the end — which also puts back anything that refused
    /// to close, such as a document holding an unsaved-changes sheet.
    private func closeAll() {
        let windows = activeWindows
        guard !windows.isEmpty else { return }
        for window in windows { panelController.removeWindow(window.id) }

        Task { [weak self] in
            for window in windows {
                let pressed = await AXCore.shared.close(window: window.id, pid: window.pid)
                if pressed, await Self.awaitDisappearance(of: window.id, pid: window.pid) {
                    await WindowIndex.shared.noteClosed(window.id)
                }
            }
            await self?.reloadActiveBubble()
        }
    }

    /// Re-reads the window list for the open bubble, used after closing a window.
    private func reloadActiveBubble() async {
        guard let tile = activeTile else { return }
        await openBubble(for: tile, queryPurpose: .refreshedSnapshot)
    }

    private func startThumbnailCapture(for windows: [WindowInfo]) {
        thumbnailTask?.cancel()
        let width = panelController.thumbnailWidth
        let generation = bubbleGeneration
        thumbnailTask = Task { [weak self] in
            await ThumbnailEngine.shared.capture(windows, targetWidth: width) { id, thumbnail in
                Task { @MainActor in
                    guard self?.bubbleGeneration == generation else { return }
                    self?.panelController.apply(thumbnail: thumbnail, for: id)
                }
            }
        }
    }

    /// Re-captures on an interval so a playing video or a scrolling window stays current
    /// while the bubble is open.
    private func startPeriodicRefresh(for windows: [WindowInfo]) {
        refreshTask?.cancel()
        guard Preferences.shared.refreshThumbnailsEnabled else { return }

        let interval = Preferences.shared.refreshThumbnailsInterval
        let width = panelController.thumbnailWidth
        let generation = bubbleGeneration
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                // Only on-screen windows can have changed; an off-Space or minimised one
                // would just re-capture the same pixels.
                let live = windows.filter(\.isOnScreen)
                guard !live.isEmpty else { continue }
                await ThumbnailEngine.shared.capture(live, targetWidth: width) { id, thumbnail in
                    Task { @MainActor in
                        guard self?.bubbleGeneration == generation else { return }
                        self?.panelController.apply(thumbnail: thumbnail, for: id)
                    }
                }
            }
        }
    }

    private func cancelDismissal() {
        dismissalTask?.cancel()
        dismissalTask = nil
    }

    private func scheduleDismissal() {
        // Leaving the Dock must also cancel a hover that has not opened yet. Requiring a
        // visible panel before this cancellation let the delayed task open a bubble after
        // the pointer was already somewhere else.
        activationTask?.cancel()
        activationTask = nil
        pendingTile = nil
        guard panelController.isVisible, dismissalTask == nil else { return }

        let configured = Double(Preferences.shared.previewDeactivationDelay) / 1000
        dismissalTask = Task { [weak self] in
            // One run-loop hop minimum so a pointer travelling diagonally from the icon
            // into the bubble is seen first — but no artificial floor beyond that, or a
            // user who set 0 to get an instant dismissal would not get one.
            if configured > 0 {
                try? await Task.sleep(for: .seconds(configured))
            } else {
                await Task.yield()
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.closeBubble() }
        }
    }

    /// Closes a bubble the pointer has left without saying so.
    ///
    /// Dismissal normally rides on `mouseMoved`, and there are ordinary ways for the
    /// pointer to leave without one ever arriving: Mission Control taking over the screen,
    /// a Space switch, a hot corner, anything that warps the cursor. The bubble then stays
    /// put at `.popUpMenu` level — above every window, and accepting the clicks aimed at
    /// them. Measured by warping the pointer away, it sat there indefinitely.
    ///
    /// So the pointer is *polled* rather than waited for. Two consecutive misses, not one,
    /// because this must never race the hover-intent path that keeps a bubble alive while
    /// the user reaches diagonally into it.
    private func startPresenceWatchdog() {
        presenceTask?.cancel()
        presenceTask = Task { [weak self] in
            var misses = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                guard let self, self.panelController.isVisible else { return }
                let mouse = NSEvent.mouseLocation
                if self.dockStrip.contains(mouse) || self.panelController.contains(screenPoint: mouse) {
                    misses = 0
                    continue
                }
                misses += 1
                if misses >= 2 {
                    self.closeBubble()
                    return
                }
            }
        }
    }

    private func closeBubble() {
        presenceTask?.cancel()
        presenceTask = nil
        cancelWork()
        panelController.hide()
        clearActive()
    }

    private func clearActive() {
        activeTile = nil
        activeApplication = nil
        activeWindows = []
    }

    // MARK: - Keyboard navigation

    var isAcceptingKeys: Bool { panelController.isVisible }

    func handleKey(_ key: BubbleKey) -> Bool {
        guard panelController.isVisible else { return false }

        switch key {
        case .left, .up:
            panelController.moveFocus(by: -1)
        case .right, .down:
            panelController.moveFocus(by: 1)
        case .confirm:
            guard let window = panelController.focusedWindow else { return false }
            select(window)
        case .dismiss:
            closeBubble()
        case .closeWindow:
            guard let window = panelController.focusedWindow else { return false }
            close(window)
        }
        return true
    }

    // MARK: - Dock geometry

    /// Recomputes the strip the pointer must enter before the Dock is queried.
    ///
    /// The strip is deliberately generous along the Dock's edge: with auto-hide on the
    /// tiles sit entirely off screen — measured here at exactly one Dock height below the
    /// bottom — so the pointer has to be tracked into the reveal area before any tile can
    /// ever be hit.
    private func refreshDockGeometry() {
        guard !geometryRefresh.isRunning else { return }
        // Stamped when asked rather than when answered, or a slow Dock is never throttled.
        lastStripRefresh = ProcessInfo.processInfo.systemUptime
        geometryRefresh.run { [weak self] in
            let tiles = await AXCore.shared.dockTiles()
            guard !Task.isCancelled else { return }
            self?.applyDockGeometry(tiles)
        }
    }

    private func applyDockGeometry(_ tiles: [AXCore.DockTile]) {
        guard !tiles.isEmpty else { return }
        tileSnapshot = tiles

        let union = tiles.reduce(CGRect.null) { $0.union($1.frame) }
        guard !union.isNull else { return }

        dockEdge = ScreenGeometry.dockEdge(forDockFrame: union)
        let strip = ScreenGeometry.appKitRect(fromAccessibility: union)

        // Anchor the strip to the SCREEN EDGE, not to where the Dock happens to be right
        // now. With auto-hide the Dock has two resting places — fully off screen and
        // fully on — and deriving the strip from the current one covers only that state.
        // Measured: computed while hidden, the strip ran from -120 to +6, so once the
        // Dock slid up to occupy 0…60 the pointer moving onto an icon fell *outside* the
        // gate and no further Dock queries ran at all. The bubble then only ever opened
        // for whichever icon happened to sit under the pointer at the screen edge.
        //
        // Spanning one Dock height outside the screen to two inside covers hidden,
        // revealed, and every frame of the animation between them.
        let screen = ScreenGeometry.screen(containing: CGPoint(x: strip.midX, y: strip.midY))
        guard let bounds = screen?.frame else { return }
        dockScreen = screen
        dockThickness = dockEdge.isHorizontal ? strip.height : strip.width
        dockStrip = Self.hoverStrip(forDock: strip, edge: dockEdge, screenFrame: bounds)
    }

    /// The gate rectangle for a Dock occupying `dock` (AppKit coordinates) along `edge`
    /// of a screen whose frame is `screenFrame`.
    ///
    /// The depth across the Dock is always its *thickness*: the height of a bottom Dock,
    /// the width of a side one. The left case once used the larger of the two sides —
    /// for a vertical Dock that is the whole column of icons, several hundred points —
    /// and started the strip that far outside the screen while keeping it only three
    /// Dock-widths wide, so the entire gate lay off screen. No pointer could ever enter
    /// it, and with the Dock on the left previews and Dock click shortcuts never worked.
    nonisolated static func hoverStrip(forDock dock: CGRect, edge: DockEdge,
                                       screenFrame bounds: CGRect) -> CGRect {
        switch edge {
        case .bottom:
            return CGRect(x: dock.minX - 40,
                          y: bounds.minY - dock.height,
                          width: dock.width + 80,
                          height: dock.height * 3)
        case .left:
            return CGRect(x: bounds.minX - dock.width,
                          y: dock.minY - 40,
                          width: dock.width * 3,
                          height: dock.height + 80)
        case .right:
            return CGRect(x: bounds.maxX - dock.width * 2,
                          y: dock.minY - 40,
                          width: dock.width * 3,
                          height: dock.height + 80)
        }
    }

    /// Whether a pointer on some screen is close enough to that screen's Dock edge to be
    /// pushing the Dock over to it. Two thicknesses deep, the same reach the hover strip
    /// has inside the screen; a Dock never measured yet is assumed 120 pt thick.
    nonisolated static func isNearDockEdge(_ point: CGPoint, of screenFrame: CGRect,
                                           edge: DockEdge, thickness: CGFloat) -> Bool {
        let reach = (thickness > 0 ? thickness : 120) * 2
        switch edge {
        case .bottom: return point.y <= screenFrame.minY + reach
        case .left: return point.x <= screenFrame.minX + reach
        case .right: return point.x >= screenFrame.maxX - reach
        }
    }

    private func runningApplication(for bundleURL: URL) -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first { $0.bundleURL == bundleURL }
    }
}
