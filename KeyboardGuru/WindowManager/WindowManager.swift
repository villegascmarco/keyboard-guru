import AppKit
import ApplicationServices
import Combine

/// A scrolling, column-based tiling window manager.
///
/// Every display owns a horizontal strip of columns. Columns keep their width;
/// the strip scrolls so the focused column is always fully visible. Columns
/// that fit partly are cut off by the display's edge; the others are parked just
/// off it, leaving a sliver.
final class WindowManager {
    private let settings: AppSettings
    private(set) var isRunning = false

    private var strips: [CGDirectDisplayID: Strip] = [:]
    /// Strips of displays that went away, without their columns, which moved to the main display
    /// (see `Column.home`) and return with the display.
    private var awayStrips: [CGDirectDisplayID: Strip] = [:]
    /// Set while the arrangement is frozen because the screen is locked, until `resume()`.
    private var isFrozen = false
    /// When windows first seemed destroyed while still on screen (see `isLocking`).
    private var lockSuspected: Date?
    /// After unlocking, when to stop waiting for windows that don't answer yet.
    private var resumeDeadline: Date?
    /// Until then macOS may move windows between displays by itself: they are put back, not handed over.
    private var displaysSettleBy = Date.distantPast
    /// Connected displays, and those among them that the user switched the window manager off
    /// for. The latter have no strip, and their windows are left alone.
    private var connected = Set<CGDirectDisplayID>()
    private var offDisplays = Set<CGDirectDisplayID>()
    private var loose = LooseWindows()
    /// Until then a loose window on another display is taken to be there because its own dropped out.
    private var looseSettleBy = Date.distantPast
    /// Whether the focused window is on a display that is off, where window shortcuts are not ours.
    private var isFocusOff = false
    var onFocusOffChange: ((Bool) -> Void)?
    /// Windows the user floated with "Toggle float".
    private var floating = Set<CGWindowID>()
    private var departed: [CGWindowID: Departed] = [:]

    private var observers: [pid_t: AXObserver] = [:]
    /// Failed attempts to observe an app that wasn't ready for it yet.
    private var observerRetries: [pid_t: Int] = [:]
    private var observedWindows = Set<CGWindowID>()
    /// Apps that failed to answer, and when to ask them again. Removed once they answer.
    private var busyApps: [pid_t: Date] = [:]
    /// Pending checks of windows that moved or resized, and their snap-back state.
    private var snapChecks: [CGWindowID: DispatchWorkItem] = [:]
    private var snapBacks: [CGWindowID: SnapBack] = [:]

    private var notificationTokens: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var cancellables = Set<AnyCancellable>()
    private var reconcileTimer: Timer?
    private var pendingReconcile: DispatchWorkItem?
    private var pendingSettle: DispatchWorkItem?
    /// Floating window last focused by cycleFloating (gets a focus border), and its frame.
    private var floatingFocusID: CGWindowID?
    private var floatingFocusFrame: CGRect?
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    private let focusBorder = FocusBorder()
    private let dimOverlays = DimOverlays()
    private let tabBars = TabBars()
    private let stripIndicator = StripIndicator()
    private let animator = WindowAnimator()
    private let pinner = WindowPinner()
    private let slide: SlideTransition
    /// Whether snapshot slides can be used for the current command.
    private var useSlide = false
    /// Window state when the current command started (to diff belt spots).
    private var before: [CGWindowID: (belt: CGRect?, applied: CGRect?, parked: Bool)] = [:]
    private var beforeFocus: [ObjectIdentifier: Int] = [:]
    /// Real frames the command wants, set once the slide lands.
    private var deferred: [CGWindowID: (window: ManagedWindow, frame: CGRect)] = [:]
    /// True while a user command is laying out, so moves are animated.
    private var animateLayout = false
    /// Window that is about to receive focus: shown and treated as focused right away,
    /// while focus reports that still name the previous window are ignored.
    private var pendingFocus = PendingFocus()
    /// Focused window from the last full decoration pass (reused per frame).
    private var lastFocusedID: CGWindowID?
    /// Strip whose map should be shown after the next layout (set while a shortcut runs).
    private var indicatorStrip: Strip?

    /// A window that left the strip but still exists (fullscreen, minimised, app
    /// hidden), with where its column was, so it returns unchanged.
    private struct Departed {
        let element: AXUIElement
        let pid: pid_t
        let display: CGDirectDisplayID
        let memory: Strip.ColumnMemory
        /// Its size, if it was parked or pinned when it left.
        let parkedSize: CGSize?
    }

    /// Quiet time after the last move/resize event before checking the window.
    private let snapDelay: TimeInterval = 0.25
    /// How long an app that didn't answer is left alone: every question costs a full AX timeout.
    private let busyBackoff: TimeInterval = 5
    private let maxObserverAttempts = 3
    private let resumeTimeout: TimeInterval = 5
    private let lockSuspicionTimeout: TimeInterval = 1
    private let displaySettleTime: TimeInterval = 5
    /// How long a display that is off may drop out before its windows are arranged where they went.
    private let looseSettleTime: TimeInterval = 15
    /// macOS takes a moment to say which display shows a window we just moved.
    private let releaseSettleTime: TimeInterval = 1
    /// Room a tabbed column leaves above its window for the tab bar.
    private static let tabInset = TabBars.height + 4

    init(settings: AppSettings) {
        self.settings = settings
        slide = SlideTransition(pinner: pinner)
        pinner.onShow = { [weak self] window in
            self?.scheduleSnapCheck(window.id)
            self?.updateDecorations()
        }
        pinner.onRefused = { [weak self] in self?.layoutAll() }
        animator.onFrame = { [weak self] in self?.updateDecorations(refreshFocus: false) }
        slide.onFinish = { [weak self] in
            self?.updateDecorations()
            self?.scheduleSettledRefresh()
        }
        animator.onFinish = { [weak self] in self?.scheduleSettledRefresh() }
    }

    // MARK: - Lifecycle

    func start() {
        guard !isRunning else { return }
        guard AX.isTrusted else { AX.promptIfNeeded(); return }
        // No windows to find yet; `AppController` keeps trying.
        guard !UserSession.isAway else { return }
        isRunning = true
        rebuildStrips()
        reconcile(initial: true)
        slide.prefetch()

        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didUnhideApplicationNotification,
                     NSWorkspace.didHideApplicationNotification] {
            observe(name, in: workspace) { [weak self] in self?.scheduleReconcile(after: 0.25) }
        }
        observe(NSWorkspace.didActivateApplicationNotification, in: workspace) { [weak self] in self?.focusDidChange() }
        observe(NSApplication.didChangeScreenParametersNotification, in: .default) { [weak self] in
            guard let self, !self.freezeIfAway() else { return }
            self.rebuildStrips()
            self.scheduleReconcile(after: 0.25)
            self.layoutAll()
        }
        // The timer would notice too, only later.
        observe(NSWorkspace.sessionDidBecomeActiveNotification, in: workspace) { [weak self] in self?.scheduleReconcile() }
        observe(Notification.Name("com.apple.screenIsUnlocked"), in: DistributedNotificationCenter.default()) { [weak self] in
            self?.scheduleReconcile()
        }

        reconcileTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.reconcile()
        }

        // Settings apply live: lay out again whenever one changes.
        settings.objectWillChange
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .sink { [weak self] in
                guard let self, self.isRunning, !self.isFrozen, !self.freezeIfAway() else { return }
                if self.rebuildStrips() { self.reconcile() }
                self.layoutAll()
            }
            .store(in: &cancellables)
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        // Land slides and animations first, so nothing moves a window after it is put back.
        slide.finishNow()
        animator.finishAll()
        reconcileTimer?.invalidate()
        reconcileTimer = nil
        pendingReconcile?.cancel()
        pendingSettle?.cancel()
        snapChecks.values.forEach { $0.cancel() }
        snapChecks.removeAll()
        snapBacks.removeAll()
        notificationTokens.forEach { $0.center.removeObserver($0.token) }
        notificationTokens.removeAll()
        cancellables.removeAll()
        Array(observers.keys).forEach(removeObserver)
        observerRetries.removeAll()
        observedWindows.removeAll()
        busyApps.removeAll()

        // Bring every parked or pinned window back on screen, including those away from
        // the strip (minimised, app hidden) that were so when they left.
        for strip in strips.values {
            guard let screen = screen(for: strip.displayID) else { continue }
            for window in strip.allWindows where window.isOffScreen {
                unpark(window.element, size: window.appliedFrame?.size, on: screen)
            }
        }
        pinner.reset()
        for entry in departed.values {
            guard let size = entry.parkedSize, let screen = screen(for: entry.display) else { continue }
            unpark(entry.element, size: size, on: screen)
        }
        departed.removeAll()
        strips.removeAll()
        awayStrips.removeAll()
        connected.removeAll()
        offDisplays.removeAll()
        loose.removeAll()
        looseSettleBy = .distantPast
        setFocusOff(false)
        isFrozen = false
        lockSuspected = nil
        resumeDeadline = nil
        floatingFocusID = nil
        floatingFocusFrame = nil
        pendingFocus.clear()
        focusBorder.hide()
        dimOverlays.hideAll()
        tabBars.hideAll()
        stripIndicator.hide()
    }

    private func observe(_ name: Notification.Name, in center: NotificationCenter, _ handler: @escaping () -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in handler() }
        notificationTokens.append((center, token))
    }

    /// Puts a parked or pinned window back on `screen`: centred, at its strip size.
    private func unpark(_ element: AXUIElement, size: CGSize?, on screen: NSScreen) {
        let area = screen.axVisibleFrame
        let width = min(size?.width ?? area.width / 2, area.width)
        let height = min(size?.height ?? area.height, area.height)
        let origin = CGPoint(x: area.midX - width / 2, y: area.minY)
        // Moved before it is resized, which would show a pinned window on the next display.
        element.setPosition(origin)
        element.setFrame(CGRect(origin: origin, size: CGSize(width: width, height: height)))
    }

    // MARK: - Strips / displays

    /// Gives every connected display that is on a strip. Returns whether anything changed.
    @discardableResult
    private func rebuildStrips() -> Bool {
        let screens = NSScreen.screens
        let nowConnected = Set(screens.map(\.displayID))
        let off = Set(screens.filter { !settings.usesWindowManager(on: $0.displayUUID) }.map(\.displayID))
        let ids = nowConnected.subtracting(off)
        let displaysChanged = nowConnected != connected
        // Without any display there is nowhere to move columns: wait for one.
        guard !nowConnected.isEmpty, displaysChanged || ids != Set(strips.keys) else { return false }
        if displaysChanged {
            let lostOff = !offDisplays.subtracting(nowConnected).isEmpty
            holdLoose(for: lostOff ? looseSettleTime : displaySettleTime)
        }
        connected = nowConnected
        offDisplays = off

        let switchedOff = strips.values.filter { off.contains($0.displayID) }
        if !switchedOff.isEmpty {
            holdLoose(for: releaseSettleTime)
            // Land slides and animations first, so nothing moves a window after it is put back.
            slide.finishNow()
            animator.finishAll()
        }
        for strip in switchedOff {
            release(strip, on: screen(for: strip))
            strip.allWindows.forEach { loose.insert($0.id, on: strip.displayID) }
            strips[strip.displayID] = nil
        }
        let gone = strips.filter { !ids.contains($0.key) }.sorted { $0.key < $1.key }.map(\.value)
        for strip in gone {
            strips[strip.displayID] = nil
            awayStrips[strip.displayID] = strip
        }
        let returned = ids.filter { strips[$0] == nil }
        for id in returned {
            strips[id] = awayStrips.removeValue(forKey: id) ?? Strip(displayID: id)
        }
        // Columns of a display that went away move to the main strip, and back when it
        // returns: some displays drop out for a few seconds whenever they wake. If all that
        // is left is off, the columns wait on their strip, with their windows in reach.
        for strip in gone {
            if let mainStrip { mainStrip.shelter(strip) } else { release(strip, on: screens.first) }
        }
        for id in returned {
            guard let strip = strips[id] else { continue }
            for other in strips.values where other !== strip {
                strip.reclaim(from: other)
                // Joined another strip while this one waited.
                other.allWindows.forEach { strip.remove($0.id) }
            }
        }
        Log.write("displays: now \(nowConnected.sorted()), off \(off.sorted()), gone \(gone.map(\.displayID)), "
            + "new or back \(returned.sorted())")
        if displaysChanged { forgetAppliedFrames() }
        return true
    }

    /// macOS moved windows on its own (displays came or went): have the next layout set every
    /// frame again, and don't take its moves for the user's.
    private func forgetAppliedFrames() {
        strips.values.flatMap(\.allWindows).forEach { $0.appliedFrame = nil }
        displaysSettleBy = Date().addingTimeInterval(displaySettleTime)
    }

    private func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { $0.displayID == displayID }
    }

    private func screen(for strip: Strip) -> NSScreen? {
        screen(for: strip.displayID)
    }

    /// The strip of the display with the menu bar, or the first one there is if that display is off.
    private var mainStrip: Strip? {
        NSScreen.screens.first.flatMap { strips[$0.displayID] }
            ?? NSScreen.ordered.lazy.compactMap { self.strips[$0.displayID] }.first
    }

    /// Hands the strip's windows back to the user: those parked or pinned return on `screen`.
    /// The strip keeps its columns, which the caller drops or keeps for later.
    private func release(_ strip: Strip, on screen: NSScreen?) {
        for window in strip.allWindows {
            if window.isOffScreen, let screen {
                unpark(window.element, size: window.appliedFrame?.size, on: screen)
            }
            window.isParked = false
            window.pinDisplay = nil
            window.appliedFrame = nil
            forget(window.id)
        }
        for (id, entry) in departed where entry.display == strip.displayID {
            if let size = entry.parkedSize, let screen { unpark(entry.element, size: size, on: screen) }
            departed[id] = nil
        }
    }

    // MARK: - Displays that are off

    /// Whether the focused window is on a display the window manager is off for.
    private func focusIsOnOffDisplay() -> Bool {
        guard !offDisplays.isEmpty, let window = WindowFocus.focusedWindow(), let id = window.windowID,
              strip(containing: id) == nil, let frame = window.frame,
              let screen = NSScreen.screen(showing: id, at: frame) else { return false }
        return offDisplays.contains(screen.displayID)
    }

    private func setFocusOff(_ off: Bool) {
        guard off != isFocusOff else { return }
        isFocusOff = off
        onFocusOffChange?(off)
    }

    /// Takes a window off its strip and leaves it to the user on `display`, which is off.
    private func letGo(_ window: ManagedWindow, from strip: Strip, on display: CGDirectDisplayID) {
        strip.remove(window.id)
        window.isParked = false
        window.pinDisplay = nil
        forget(window.id)
        loose.insert(window.id, on: display)
        holdLoose(for: releaseSettleTime)
        layout(strip)
        // Watches the window again, to notice when it is dragged back.
        scheduleReconcile(after: 0.3)
    }

    /// "Send window to next display" for a window on a display that is off.
    private func sendFromOffDisplay() {
        guard let element = WindowFocus.focusedWindow(), let id = element.windowID, let frame = element.frame,
              let screen = NSScreen.screen(showing: id, at: frame),
              let targetScreen = nextScreen(after: screen) else { return }
        var pid: pid_t = 0
        if let target = strips[targetScreen.displayID], loose.contains(id),
           AXUIElementGetPid(element, &pid) == .success {
            loose.remove(id)
            let column = Column(window: ManagedWindow(id: id, element: element, pid: pid), width: CGFloat(settings.defaultWidth))
            animatedCommand(on: target) { insert(column, into: target) }
        } else {
            holdLoose(for: releaseSettleTime)
            unpark(element, size: frame.size, on: targetScreen)
            followWithMouse(to: targetScreen)
        }
        scheduleReconcile(after: 0.3)
    }

    private func holdLoose(for time: TimeInterval) {
        looseSettleBy = max(looseSettleBy, Date().addingTimeInterval(time))
    }

    private func followWithMouse(to screen: NSScreen) {
        guard settings.mouseFollowsFocus else { return }
        Mouse.warp(to: CGPoint(x: screen.axVisibleFrame.midX, y: screen.axVisibleFrame.midY))
    }

    private func strip(containing id: CGWindowID) -> Strip? {
        strips.values.first { $0.locate(id) != nil }
    }

    /// The strip the user is working in: the one holding the focused window,
    /// otherwise the one under the mouse.
    private func currentStrip(focusedID: CGWindowID?) -> Strip? {
        if let focusedID, let strip = strip(containing: focusedID) { return strip }
        return (NSScreen.withMouse ?? NSScreen.screens.first).flatMap { strips[$0.displayID] }
    }

    private func managedWindow(_ id: CGWindowID) -> ManagedWindow? {
        for strip in strips.values {
            if let loc = strip.locate(id) { return strip.columns[loc.column].windows[loc.row] }
        }
        return nil
    }

    // MARK: - Discovering windows

    private struct FoundWindow {
        let id: CGWindowID
        let element: AXUIElement
        let pid: pid_t
        let frame: CGRect
    }

    /// What one pass over the running apps found.
    private struct Scan {
        var windows: [FoundWindow] = []
        /// Apps that listed their windows.
        var answered = Set<pid_t>()
        /// Apps that didn't answer in time: their windows are unknown this pass, not gone.
        var unanswered = Set<pid_t>()
    }

    /// Windows that are on screen (not minimised, not fullscreen, at least 100×60)
    /// and have one of `subroles`, of every regular app except this one, hidden apps
    /// and those `skip` names.
    private func scanWindows(subroles: Set<String>, skip: (NSRunningApplication) -> Bool = { _ in false }) -> Scan {
        var scan = Scan()
        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            guard app.activationPolicy == .regular, pid != ownPID, !app.isHidden, !skip(app) else { continue }
            if let until = busyApps[pid], until > Date() {
                scan.unanswered.insert(pid)
                continue
            }
            guard let elements = AX.app(pid).windows else {
                if busyApps[pid] == nil { Log.write("wm: \(app.localizedName ?? "pid \(pid)") is not answering") }
                busyApps[pid] = Date().addingTimeInterval(busyBackoff)
                scan.unanswered.insert(pid)
                continue
            }
            if busyApps.removeValue(forKey: pid) != nil { Log.write("wm: \(app.localizedName ?? "pid \(pid)") answers again") }
            scan.answered.insert(pid)
            for element in elements {
                let v = element.attributes([kAXSubroleAttribute, kAXMinimizedAttribute, "AXFullScreen",
                                            kAXPositionAttribute, kAXSizeAttribute])
                guard let subrole = v[0] as? String, subroles.contains(subrole),
                      (v[1] as? Bool) != true, (v[2] as? Bool) != true,
                      let frame = AX.frame(position: v[3], size: v[4]), frame.width >= 100, frame.height >= 60,
                      let id = element.windowID else { continue }
                scan.windows.append(FoundWindow(id: id, element: element, pid: pid, frame: frame))
            }
        }
        return scan
    }

    /// Windows the strips should hold: standard, resizable windows that the user
    /// didn't float, of apps not on the floating list.
    private func tileableWindows() -> Scan {
        let floatingApps = Set(settings.floatingBundleIDs)
        var scan = scanWindows(subroles: [kAXStandardWindowSubrole]) { app in
            app.bundleIdentifier.map(floatingApps.contains) ?? false
        }
        scan.windows.removeAll { window in
            if floating.contains(window.id) { return true }
            // Fixed-size windows float.
            var settable: DarwinBoolean = false
            AXUIElementIsAttributeSettable(window.element, kAXSizeAttribute as CFString, &settable)
            return !settable.boolValue
        }
        return scan
    }

    /// Windows of regular apps that are in no strip (floated, fixed-size, or of a
    /// floating-listed app), in a stable order.
    private func floatingWindows() -> [FoundWindow] {
        scanWindows(subroles: [kAXStandardWindowSubrole, "AXUnknown"]).windows
            .filter { window in
                guard strip(containing: window.id) == nil else { return false }
                guard !offDisplays.isEmpty else { return true }
                return !loose.contains(window.id)
                    && NSScreen.screen(showing: window.id, at: window.frame).map { !offDisplays.contains($0.displayID) } ?? true
            }
            .sorted { $0.id < $1.id }
    }

    private func isOnFloatingList(_ pid: pid_t) -> Bool {
        guard let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return false }
        return settings.floatingBundleIDs.contains(bundleID)
    }

    private func scheduleReconcile(after delay: TimeInterval = 0.05) {
        pendingReconcile?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.reconcile() }
        pendingReconcile = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Whether the screen is locked (see `UserSession.isAway`). The arrangement then stays as it
    /// is until `resume()`: windows only seem to be gone, and can't be moved.
    private func freezeIfAway() -> Bool {
        guard UserSession.isAway else { return false }
        if !isFrozen { Log.write("wm: screen locked, keeping the arrangement") }
        isFrozen = true
        lockSuspected = nil
        resumeDeadline = nil
        return true
    }

    /// Whether the screen may be locking right now: windows start to look destroyed some 50 ms
    /// before macOS says it is locked. A window that really closed leaves the screen as well,
    /// so one that didn't gets a moment before it is believed to be gone.
    private func isLocking(liveIDs: Set<CGWindowID>, unanswered: Set<pid_t>) -> Bool {
        let destroyed = strips.values.flatMap(\.allWindows).filter {
            !liveIDs.contains($0.id) && !unanswered.contains($0.pid) && !$0.element.isAlive
        }
        guard !destroyed.isEmpty, !Set(WindowInfo.onScreen().map(\.id)).isDisjoint(with: destroyed.map(\.id)) else {
            lockSuspected = nil
            return false
        }
        let since = lockSuspected ?? Date()
        lockSuspected = since
        return Date().timeIntervalSince(since) < lockSuspicionTimeout
    }

    /// Picks up where the lock froze things. Returns false while windows don't answer yet.
    private func resume() -> Bool {
        let deadline = resumeDeadline ?? Date().addingTimeInterval(resumeTimeout)
        resumeDeadline = deadline
        let windows = strips.values.flatMap(\.allWindows)
        if Date() < deadline {
            // Windows that are on screen, but still seem destroyed.
            let onScreen = Set(WindowInfo.onScreen().map(\.id))
            if windows.contains(where: { onScreen.contains($0.id) && busyApps[$0.pid] == nil && !$0.element.isAlive }) {
                scheduleReconcile(after: 0.2)
                return false
            }
        }
        Log.write("wm: screen unlocked, arrangement of \(windows.count) windows kept")
        isFrozen = false
        resumeDeadline = nil
        rebuildStrips()
        forgetAppliedFrames()
        return true
    }

    /// Syncs the model with the windows that actually exist.
    private func reconcile(initial: Bool = false) {
        guard isRunning, !freezeIfAway() else { return }
        let resuming = isFrozen
        if resuming, !resume() { return }
        let scan = tileableWindows()
        syncObservers(for: scan.answered)
        let liveIDs = Set(scan.windows.map(\.id)).union(pinner.hiddenIDs)
        // Change nothing yet and look again in a moment.
        if !resuming, isLocking(liveIDs: liveIDs, unanswered: scan.unanswered) {
            scheduleReconcile(after: 0.1)
            return
        }
        var changed = false

        // Remove windows that closed, minimised, went fullscreen or left this Space.
        for strip in strips.values {
            for window in strip.allWindows where !liveIDs.contains(window.id) && !scan.unanswered.contains(window.pid) {
                // These leave on screen, not parked or pinned: a window whose app was just put on
                // the floating list, and a pinned one whose app was hidden, as it would come back
                // on the next display first.
                let appHidden = NSRunningApplication(processIdentifier: window.pid)?.isHidden == true
                if window.isOffScreen, isOnFloatingList(window.pid) || (window.pinDisplay != nil && appHidden),
                   let screen = screen(for: strip) {
                    unpark(window.element, size: window.appliedFrame?.size, on: screen)
                    window.isParked = false
                    window.pinDisplay = nil
                }
                // Still alive (gone fullscreen, minimised, app hidden): remember its column.
                if window.element.isAlive, let memory = strip.memory(of: window.id) {
                    departed[window.id] = Departed(element: window.element, pid: window.pid, display: strip.displayID,
                                                   memory: memory,
                                                   parkedSize: window.isOffScreen ? window.appliedFrame?.size : nil)
                }
                strip.remove(window.id)
                forget(window.id)
                changed = true
            }
        }

        // Forget windows that have since closed for good.
        for (id, entry) in departed where !liveIDs.contains(id) && !scan.unanswered.contains(entry.pid)
            && !entry.element.isAlive {
            departed[id] = nil
        }

        let known = Set(strips.values.flatMap { $0.allWindows.map(\.id) })
        var newOnes = scan.windows.filter { !known.contains($0.id) }
        // At start, or when a display is switched on, keep the order the windows have on screen.
        let emptyStrips = Set(strips.values.filter(\.columns.isEmpty).map(\.displayID))
        if initial || !loose.ids.isEmpty { newOnes.sort { $0.frame.minX < $1.frame.minX } }
        if scan.unanswered.isEmpty { loose.keepOnly(Set(newOnes.map(\.id))) }
        let dragging = NSEvent.pressedMouseButtons & 1 != 0
        let looseWait = dragging || Date() < looseSettleBy
        let focusedID = WindowFocus.focusedWindow()?.windowID
        let focusStrip = focusedID.flatMap { strip(containing: $0) }

        for found in newOnes {
            let window = ManagedWindow(id: found.id, element: found.element, pid: found.pid)
            let isFocused = found.id == focusedID
            if let back = departed.removeValue(forKey: found.id), let strip = strips[back.display] {
                strip.restore(window, from: back.memory, isFocusedWindow: isFocused)
                changed = true
                continue
            }
            let display = NSScreen.screen(showing: found.id, at: found.frame)?.displayID
            let verdict = loose.check(found.id, on: display, off: offDisplays, waiting: looseWait)
            if verdict == .leave {
                observeWindow(id: found.id, element: found.element, pid: found.pid)
                continue
            }
            // New windows open beside the focused one; at start, and when they come from a display
            // that is or was off, on the display they are on.
            let ownDisplay = display.flatMap { strips[$0] }
            let stays = initial || verdict == .join
            guard let strip = (stays ? ownDisplay : focusStrip ?? ownDisplay) ?? mainStrip else { continue }
            strip.addNewWindow(Column(window: window, width: CGFloat(settings.defaultWidth)), isFocusedWindow: isFocused,
                               initial: initial || (verdict == .join && emptyStrips.contains(strip.displayID)))
            changed = true
        }
        // Every pass, so windows that joined before their app could be observed are covered too.
        strips.values.flatMap(\.allWindows).forEach { observeWindow(id: $0.id, element: $0.element, pid: $0.pid) }
        // A drag just reached a display that is on: arrange the window once it is dropped.
        if dragging, newOnes.contains(where: { loose.contains($0.id) }) { scheduleReconcile(after: snapDelay) }

        if initial, let id = focusedID, let strip = strip(containing: id), let loc = strip.locate(id) {
            strip.focusedIndex = loc.column
        }
        if changed || initial || resuming {
            layoutAll()
        }
        setFocusOff(focusIsOnOffDisplay())
        checkPins()
    }

    /// Looks for pinned windows that macOS shows on another display after all (say, after
    /// the displays slept), and never leaves one hidden.
    private func checkPins() {
        guard !slide.isRunning else { return }
        pinner.showAll(hiddenFor: 1)
        for window in strips.values.flatMap(\.allWindows) where isMisplaced(window) { scheduleSnapCheck(window.id) }
    }

    private func isMisplaced(_ window: ManagedWindow) -> Bool {
        guard let display = window.pinDisplay, !pinner.isHidden(window.id) else { return false }
        return WindowSpaces.display(showing: window.id) != display
    }

    /// Drops the per-window state of a window that left the strip.
    private func forget(_ id: CGWindowID) {
        pinner.forget(id)
        observedWindows.remove(id)
        snapChecks.removeValue(forKey: id)?.cancel()
        snapBacks[id] = nil
    }

    // MARK: - AX observers

    private static let observerCallback: AXObserverCallback = { _, element, notification, refcon in
        guard let refcon else { return }
        Unmanaged<WindowManager>.fromOpaque(refcon).takeUnretainedValue().handle(notification as String, from: element)
    }

    /// Observes the apps in `pids` that aren't yet, and drops the observers of apps that quit.
    private func syncObservers(for pids: Set<pid_t>) {
        let running = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        for pid in Array(observers.keys) where !running.contains(pid) { removeObserver(pid) }
        observerRetries = observerRetries.filter { running.contains($0.key) }
        busyApps = busyApps.filter { running.contains($0.key) }
        for pid in pids where observers[pid] == nil { addObserver(pid) }
    }

    private func addObserver(_ pid: pid_t) {
        guard observerRetries[pid, default: 0] < maxObserverAttempts else { return }
        var observer: AXObserver?
        guard AXObserverCreate(pid, Self.observerCallback, &observer) == .success, let observer else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let app = AX.app(pid)
        let names = [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification,
                     kAXWindowDeminiaturizedNotification, kAXApplicationShownNotification,
                     kAXApplicationHiddenNotification]
        // An app that is still starting up can't be observed yet: try again on a later pass.
        guard AXObserverAddNotification(observer, app, names[0] as CFString, refcon) != .cannotComplete else {
            observerRetries[pid, default: 0] += 1
            return
        }
        for name in names.dropFirst() {
            AXObserverAddNotification(observer, app, name as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        observers[pid] = observer
        observerRetries[pid] = nil
    }

    private func removeObserver(_ pid: pid_t) {
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    private func observeWindow(id: CGWindowID, element: AXUIElement, pid: pid_t) {
        guard let observer = observers[pid], !observedWindows.contains(id) else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in [kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification,
                     kAXWindowMovedNotification, kAXWindowResizedNotification] {
            AXObserverAddNotification(observer, element, name as CFString, refcon)
        }
        observedWindows.insert(id)
    }

    private func handle(_ notification: String, from element: AXUIElement) {
        switch notification {
        case kAXWindowMovedNotification, kAXWindowResizedNotification:
            windowGeometryChanged(element)
        case kAXFocusedWindowChangedNotification:
            focusDidChange()
        case kAXWindowCreatedNotification:
            // Give the app a moment to finish setting the window up.
            scheduleReconcile(after: 0.15)
        default:
            scheduleReconcile()
        }
    }

    // MARK: - Snap back

    /// A managed window moved or resized (by us, an app, or the user). The
    /// check is debounced so a drag in progress is never fought.
    private func windowGeometryChanged(_ element: AXUIElement) {
        guard isRunning, let id = element.windowID, !floating.contains(id) else { return }
        if managedWindow(id) != nil {
            scheduleSnapCheck(id)
        } else if loose.contains(id), WindowSpaces.display(showing: id).map({ strips[$0] != nil }) ?? true {
            // Dragged to a display that is on: it joins that strip.
            scheduleReconcile(after: snapDelay)
        }
    }

    private func scheduleSnapCheck(_ id: CGWindowID) {
        snapChecks[id]?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.snapCheck(id) }
        snapChecks[id] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + snapDelay, execute: item)
    }

    /// Compares the window's real frame with the one the strip gave it and puts it
    /// back if it was moved. Gives up when the app refuses (minimum sizes, cell rounding).
    private func snapCheck(_ id: CGWindowID) {
        snapChecks[id] = nil
        // `resume()` puts every window back.
        guard !isFrozen, !freezeIfAway() else { return }
        guard isRunning, let window = managedWindow(id), !floating.contains(id), let target = window.appliedFrame else {
            snapBacks[id] = nil
            return
        }
        // Our own animations and slides are in flight: look again once they land.
        if animateLayout || slide.isRunning || animator.isAnimating || !deferred.isEmpty || pinner.isHidden(id) {
            scheduleSnapCheck(id)
            return
        }
        // Still being dragged, even if the pointer rests: wait for the button to come up.
        if NSEvent.pressedMouseButtons & 1 != 0 {
            scheduleSnapCheck(id)
            return
        }
        guard let actual = window.element.frame else { return }
        let previous = window.actualFrame
        window.actualFrame = actual
        // AppKit has a say in a pinned window's height, and correcting it would make it blink.
        var expected = target
        if window.pinDisplay != nil { expected.size.height = actual.height }

        // Dropped mostly on another display: the window joins that display's strip. A pinned
        // one wasn't dropped: dragging a window focuses it, and that ends the pin.
        if Date() >= displaysSettleBy, !window.isOffScreen, !SnapBack.close(actual, expected), let from = strip(containing: id),
           let toID = SnapBack.handoverDisplay(for: actual, current: from.displayID,
                                               displays: NSScreen.screens.map { .init(id: $0.displayID, frame: $0.axFrame) }),
           strips[toID] != nil || offDisplays.contains(toID) {
            Log.write("handover: window \(id) dropped on display \(toID), was on \(from.displayID)")
            snapBacks[id] = nil
            guard let to = strips[toID] else {
                letGo(window, from: from, on: toID)
                return
            }
            move(window, from: from, to: to, width: from.columns[from.locate(id)?.column ?? 0].widthFraction)
            return
        }

        switch snapBacks[id, default: SnapBack()].check(actual: actual, target: expected, misplaced: isMisplaced(window)) {
        case .correct:
            animator.cancel(id)
            pinner.move(window, to: target)
            // Verify once the app has settled; this also refreshes the border.
            scheduleSnapCheck(id)
            return
        case .accept:
            if window.pinDisplay != nil, isMisplaced(window) || abs(actual.minX - target.minX) > SnapBack.tolerance {
                Log.write("pin: window \(id) didn't stay on display \(window.pinDisplay ?? 0), parking it")
                window.pinRefused = Date()
                if let strip = strip(containing: id) { layout(strip) }
                return
            }
            if learnWidth(of: window, actual: actual, target: target) { return }
        case .settled:
            break
        }
        if previous.map({ !SnapBack.close($0, actual) }) ?? !SnapBack.close(expected, actual) { updateDecorations() }
    }

    /// The app kept a different width than the one we asked for. Remember it so the
    /// strip lays the column out at the width the window really has (neighbours start
    /// where it ends instead of underneath it), then lay the strip out again.
    /// Returns true if a new layout was started.
    private func learnWidth(of window: ManagedWindow, actual: CGRect, target: CGRect) -> Bool {
        guard abs(actual.width - target.width) > SnapBack.tolerance, let requested = window.requestedWidth,
              let strip = strip(containing: window.id) else { return false }
        let learned = StripLayout.WidthOverride(requested: requested, actual: actual.width.rounded())
        guard window.widthOverride != learned else { return false }
        window.widthOverride = learned
        Log.write("width: window \(window.id) kept \(Int(learned.actual)) when asked for \(Int(requested))")
        layout(strip)
        return true
    }

    /// Called when the user focuses a window by any means (click, ⌘-Tab…).
    private func focusDidChange() {
        guard isRunning, !isFrozen, !freezeIfAway() else { return }
        setFocusOff(focusIsOnOffDisplay())
        guard let id = WindowFocus.focusedWindow()?.windowID else {
            updateDecorations()
            return
        }
        // Our own focus request is still landing: the old window is reported for a moment.
        if pendingFocus.isStale(id) {
            updateDecorations()
            return
        }
        guard let strip = strip(containing: id), let loc = strip.locate(id) else {
            // Might be a brand new window.
            scheduleReconcile()
            updateDecorations()
            return
        }
        if strip.focusedIndex != loc.column || strip.columns[loc.column].activeIndex != loc.row {
            strip.focusedIndex = loc.column
            strip.columns[loc.column].activeIndex = loc.row
            layout(strip)
        } else {
            updateDecorations()
        }
    }

    // MARK: - Layout

    private func layoutAll() {
        guard isRunning, !isFrozen, !freezeIfAway() else { return }
        strips.values.forEach { layout($0, decorate: false) }
        updateDecorations()
    }

    private func workArea(for screen: NSScreen) -> CGRect {
        let outer = CGFloat(settings.outerGap)
        return screen.axVisibleFrame.insetBy(dx: outer, dy: outer)
    }

    private func layout(_ strip: Strip, decorate: Bool = true) {
        guard let screen = screen(for: strip) else { return }
        strip.clampFocus()
        let area = workArea(for: screen)
        let gap = CGFloat(settings.gap)

        // Column widths, offsets and scroll (pure math, see StripLayout).
        let result = StripLayout.compute(
            columns: strip.columns.map {
                StripLayout.ColumnSpec(fraction: $0.widthFraction, isFullWidth: $0.isFullWidth,
                                       overrides: $0.windows.compactMap(\.widthOverride))
            },
            focusedIndex: strip.focusedIndex, currentScroll: strip.scroll, areaWidth: area.width, gap: gap,
            centerMode: settings.centerMode, centerRequested: strip.centerRequested)
        strip.scroll = result.scroll
        strip.centerRequested = false
        let xs = result.xs, widths = result.widths
        let otherScreens = NSScreen.screens.filter { $0 != screen }.map(\.axFrame)

        for (i, column) in strip.columns.enumerated() {
            let rect = CGRect(x: area.minX + xs[i] - strip.scroll, y: area.minY, width: widths[i], height: area.height)
            column.windows.forEach { $0.beltFrame = nil; $0.requestedWidth = result.requested[i] }
            let frames = beltFrames(of: column, in: rect)
            for (window, frame) in frames { window.beltFrame = frame }
            let offLimits = StripLayout.offLimits(
                for: frames.map(\.frame), screenFrame: screen.axFrame, otherScreens: otherScreens,
                separateSpaces: NSScreen.screensHaveSeparateSpaces,
                canPin: pinner.isAvailable && !column.windows.contains(where: \.refusesPin))
            switch StripLayout.placement(of: rect, area: area, screenFrame: screen.axFrame, otherScreens: offLimits) {
            case .place:
                place(column, in: rect, screen: screen)
            case .park(let side):
                column.windows.forEach { park($0, side: side, from: rect, screen: screen) }
            }
        }
        if decorate { updateDecorations() }

        if strip === indicatorStrip, area.width > 0 {
            let blocks = strip.columns.enumerated().map { i, column in
                StripIndicator.Block(start: xs[i] / area.width, width: widths[i] / area.width,
                                     rows: column.isTabbed ? 1 : column.windows.count,
                                     focused: i == strip.focusedIndex)
            }
            let lower = strip.scroll / area.width
            stripIndicator.show(blocks: blocks, viewport: lower...(lower + 1), on: screen) { [weak self, weak strip] index in
                guard let self, self.isRunning, let strip else { return }
                self.animatedCommand(on: strip) { self.focusColumn(index, in: strip) }
            }
        }
    }

    /// Frames of a column's visible windows when the column sits at `rect`.
    private func beltFrames(of column: Column, in rect: CGRect) -> [(window: ManagedWindow, frame: CGRect)] {
        column.clampActive()
        if column.isTabbed && column.windows.count > 1 {
            guard let active = column.active else { return [] }
            return [(active, CGRect(x: rect.minX, y: rect.minY + Self.tabInset,
                                    width: rect.width, height: rect.height - Self.tabInset))]
        }
        let gap = CGFloat(settings.gap)
        let heights = StripLayout.stackHeights(weights: column.windows.map(\.heightWeight), height: rect.height, gap: gap)
        var y = rect.minY
        var result: [(window: ManagedWindow, frame: CGRect)] = []
        for (window, h) in zip(column.windows, heights) {
            result.append((window, CGRect(x: rect.minX, y: y, width: rect.width, height: h)))
            y += h + gap
        }
        return result
    }

    private func place(_ column: Column, in rect: CGRect, screen: NSScreen) {
        let frames = beltFrames(of: column, in: rect)
        let others = NSScreen.screens.filter { $0 != screen }
        for (window, frame) in frames {
            if let over = StripLayout.displayHolding(mostOf: frame, screenFrame: screen.axFrame, otherScreens: others.map(\.axFrame)),
               let other = others.first(where: { $0.axFrame == over }) {
                let pinned = StripLayout.pinnedFrame(for: frame, over: other.axVisibleFrame)
                window.beltFrame = pinned
                apply(pinned, to: window, pinnedTo: screen.displayID)
            } else {
                apply(frame, to: window)
            }
        }
        guard column.isTabbed, column.windows.count > 1, let tab = frames.first?.frame else { return }
        // The other tabs wait off the right edge at the active tab's size.
        for (i, window) in column.windows.enumerated() where i != column.activeIndex {
            park(window, side: .right, from: tab, screen: screen)
        }
    }

    /// Moves a window off-screen, keeping the size of its spot on the strip.
    private func park(_ window: ManagedWindow, side: StripLayout.Side, from frame: CGRect, screen: NSScreen) {
        let others = NSScreen.screens.filter { $0 != screen }.map(\.axFrame)
        apply(StripLayout.parkedFrame(for: frame, side: side, screenFrame: screen.axFrame, otherScreens: others),
              to: window)
        window.isParked = true
    }

    private func apply(_ frame: CGRect, to window: ManagedWindow, pinnedTo display: CGDirectDisplayID? = nil) {
        window.isParked = false
        window.pinDisplay = display
        if let last = window.appliedFrame, last.integral == frame.integral { return }
        // A new target: forget what the app insisted on before.
        window.actualFrame = nil
        snapBacks[window.id] = nil
        let from = animator.currentFrame(of: window.id) ?? window.appliedFrame
        if animateLayout, useSlide {
            // Played as part of the carousel slide once the command finishes.
            deferred[window.id] = (window, frame)
        } else if animateLayout, settings.animateWindows, !pinner.hides(window), let from, abs(from.minY - frame.minY) < 1,
                  isVisible(from) || isVisible(frame) {
            // Fallback without Screen Recording: move the real windows, but only
            // for purely horizontal moves (never up from a bottom-corner park).
            animator.animate(window, from: from, to: frame)
        } else {
            // Not a command, animations off, a vertical move, pinned, or never on screen: jump.
            animator.cancel(window.id)
            pinner.move(window, to: frame)
        }
        window.appliedFrame = frame
    }

    private func isVisible(_ frame: CGRect) -> Bool {
        NSScreen.screens.contains { $0.axFrame.insetBy(dx: StripLayout.peek + 1, dy: 0).intersects(frame) }
    }

    /// Runs a command that rearranges `strip`: its moves play as one animation and
    /// the strip's map is shown.
    private func animatedCommand(on strip: Strip, _ body: () -> Void) {
        indicatorStrip = strip
        beginAnimatedLayout()
        body()
        indicatorStrip = nil
        endAnimatedLayout()
    }

    private func beginAnimatedLayout() {
        animateLayout = true
        useSlide = settings.animateWindows && SlideTransition.isAvailable
        guard useSlide else { return }
        before.removeAll()
        beforeFocus.removeAll()
        for strip in strips.values {
            beforeFocus[ObjectIdentifier(strip)] = strip.focusedIndex
            for w in strip.allWindows { before[w.id] = (w.beltFrame, w.appliedFrame, w.isParked) }
        }
    }

    /// Turns the difference between the belt before and after the command
    /// into one carousel slide: every window moves from its old belt spot to
    /// its new one, so the whole strip glides together.
    private func endAnimatedLayout() {
        animateLayout = false
        scheduleSettledRefresh()
        guard useSlide else { return }
        var remaining = deferred
        deferred.removeAll()

        var best: (screen: NSScreen, moves: [SlideTransition.Move], steps: Int)?
        for strip in strips.values {
            guard let screen = screen(for: strip) else { continue }
            let clip = screen.axVisibleFrame
            var moves: [SlideTransition.Move] = []
            for w in strip.allWindows {
                guard let b = before[w.id], let from = b.belt, let to = w.beltFrame, let final = w.appliedFrame,
                      from.integral != to.integral || remaining[w.id] != nil,
                      clip.intersects(from) || clip.intersects(to) else { continue }
                // A spot that is on screen but where the window is parked (a
                // partly visible column next to another display) fades.
                let fromAlpha: Float = !b.parked || !clip.intersects(from) ? 1 : 0
                let toAlpha: Float = !w.isParked || !clip.intersects(to) ? 1 : 0
                moves.append(SlideTransition.Move(window: w, from: from, to: to, fromAlpha: fromAlpha,
                                                  toAlpha: toAlpha, current: b.applied, final: final))
            }
            if !moves.isEmpty, moves.count > (best?.moves.count ?? 0) {
                let steps = abs(strip.focusedIndex - (beforeFocus[ObjectIdentifier(strip)] ?? strip.focusedIndex))
                best = (screen, moves, steps)
            }
        }
        before.removeAll()

        if let best {
            best.moves.forEach { remaining[$0.window.id] = nil }
            // One step ≈ 0.25 s; longer jumps glide a little longer, up to 0.35 s.
            let duration = min(0.35, 0.25 + 0.05 * Double(max(0, best.steps - 1)))
            slide.run(best.moves, on: best.screen, duration: duration)
        }
        // Anything not part of the slide (other displays, hidden tabs) jumps.
        remaining.values.forEach { pinner.move($0.window, to: $0.frame) }
        hideDecorationsIfSliding()
    }

    /// Apps apply moves/resizes a little after setFrame returns, so once a layout
    /// has landed, redraw the decorations again from the windows' real frames.
    private func scheduleSettledRefresh() {
        pendingSettle?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning else { return }
            if self.animateLayout || self.slide.isRunning || self.animator.isAnimating {
                self.scheduleSettledRefresh()
                return
            }
            self.updateDecorations()
        }
        pendingSettle = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    private func hideDecorationsIfSliding() {
        guard slide.isRunning else { return }
        focusBorder.hide()
        dimOverlays.hideAll()
        tabBars.hideAll()
    }

    /// "End of the strip" nudge when focus can't move any further.
    private func bounce(_ strip: Strip, dx: CGFloat) {
        guard useSlide, !slide.isRunning, let screen = screen(for: strip) else { return }
        let visible = strip.allWindows.compactMap { w -> (window: ManagedWindow, frame: CGRect)? in
            guard !w.isParked, let frame = w.appliedFrame else { return nil }
            return (w, frame)
        }
        slide.bounce(visible, dx: dx, on: screen)
        hideDecorationsIfSliding()
    }

    // MARK: - Decorations (focus border, dimming, tab bars)

    /// `refreshFocus: false` is the cheap per-frame path used while windows
    /// animate: no AX queries, overlays just follow the in-flight frames.
    private func updateDecorations(refreshFocus: Bool = true) {
        // Overlays would show through the slide; they come back when it lands.
        guard isRunning, !slide.isRunning else { return }
        let focusedID = refreshFocus ? pendingFocus.focused(reported: WindowFocus.focusedWindow()?.windowID)
            : lastFocusedID
        lastFocusedID = focusedID
        var focusedFrame: CGRect?
        var inactive: [(id: CGWindowID, frame: CGRect, visible: CGRect)] = []
        var bars: [(column: Column, frame: CGRect)] = []

        for strip in strips.values {
            guard let screenFrame = screen(for: strip)?.axFrame else { continue }
            for column in strip.columns {
                for window in column.windows where !window.isParked && !pinner.isHidden(window.id) {
                    guard let frame = displayFrame(of: window, refresh: refreshFocus) else { continue }
                    let visible = frame.intersection(screenFrame)
                    if window.id == focusedID {
                        focusedFrame = frame
                    } else if !visible.isEmpty {
                        inactive.append((window.id, frame, visible))
                    }
                }
                if column.isTabbed, column.windows.count > 1, let active = column.active, !active.isParked,
                   !pinner.isHidden(active.id), let frame = displayFrame(of: active, refresh: refreshFocus) {
                    let bar = CGRect(x: frame.minX, y: frame.minY - Self.tabInset, width: frame.width, height: TabBars.height)
                        .intersection(screenFrame)
                    if !bar.isEmpty { bars.append((column, bar)) }
                }
            }
        }

        // A floating window brought forward with "Focus next floating window".
        if focusedFrame == nil, let id = focusedID, id == floatingFocusID {
            if refreshFocus, let element = WindowFocus.focusedWindow(), element.windowID == id {
                floatingFocusFrame = element.frame
            }
            focusedFrame = floatingFocusFrame
        }
        if settings.focusBorder, let frame = focusedFrame {
            focusBorder.show(aroundAX: frame, width: CGFloat(settings.focusBorderWidth),
                             animated: settings.animateWindows && refreshFocus)
        } else {
            focusBorder.hide()
        }
        if settings.dimInactive {
            dimOverlays.update(windows: inactive)
        } else {
            dimOverlays.hideAll()
        }
        tabBars.update(bars: bars, refreshTitles: refreshFocus) { [weak self] column, index in
            column.activeIndex = index
            self?.focusActive(of: column)
        }
    }

    /// Where a window really is: the in-flight animation frame, else (on full
    /// passes) its actual frame read via AX, else the last known one. A busy app
    /// isn't asked.
    private func displayFrame(of window: ManagedWindow, refresh: Bool) -> CGRect? {
        if let f = animator.currentFrame(of: window.id) { return f }
        if refresh, !animator.isAnimating, busyApps[window.pid] == nil,
           let actual = window.element.frame, actual.width >= 50, actual.height >= 50 {
            window.actualFrame = actual
        }
        return window.actualFrame ?? window.appliedFrame
    }

    // MARK: - Focus helpers

    private func focusActive(of column: Column) {
        guard let window = column.active else { return }
        pendingFocus.request(window.id)
        if let strip = strip(containing: window.id), let loc = strip.locate(window.id) {
            strip.focusedIndex = loc.column
            layout(strip)
        }
        WindowFocus.focus(window.element, pid: window.pid)
        if settings.mouseFollowsFocus, let f = window.appliedFrame {
            Mouse.warp(to: CGPoint(x: f.midX, y: f.midY))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.updateDecorations()
        }
    }

    private func focusColumn(_ index: Int, in strip: Strip) {
        guard !strip.columns.isEmpty else { return }
        strip.focusedIndex = min(max(index, 0), strip.columns.count - 1)
        if let column = strip.focusedColumn { focusActive(of: column) }
    }

    // MARK: - Commands

    func perform(_ action: Action) {
        guard isRunning else { return }
        // Make sure the model reflects reality before acting on it.
        reconcile()
        guard !isFrozen else { return }
        // Fresh from `reconcile`. The other shortcuts are paused there, bar one pressed just before.
        if isFocusOff {
            if action == .sendToNextDisplay { sendFromOffDisplay() }
            return
        }
        // A key pressed again before the last focus change landed acts from its target.
        let focusedID = pendingFocus.focused(reported: WindowFocus.focusedWindow()?.windowID)
        guard let strip = currentStrip(focusedID: focusedID) else { return }
        if let focusedID, let loc = strip.locate(focusedID) {
            strip.focusedIndex = loc.column
            strip.columns[loc.column].activeIndex = loc.row
        }
        animatedCommand(on: strip) { run(action, in: strip) }
    }

    private func run(_ action: Action, in strip: Strip) {
        let column = strip.focusedColumn
        switch action {
        case .focusLeft:
            let atEnd = strip.focusedIndex == 0
            focusColumn(strip.focusedIndex - 1, in: strip)
            if atEnd { bounce(strip, dx: 14) }
        case .focusRight:
            let atEnd = strip.focusedIndex >= strip.columns.count - 1
            focusColumn(strip.focusedIndex + 1, in: strip)
            if atEnd { bounce(strip, dx: -14) }
        case .focusFirst: focusColumn(0, in: strip)
        case .focusLast: focusColumn(strip.columns.count - 1, in: strip)
        case .focusUp, .focusDown:
            guard let column, column.windows.count > 1 else { return }
            column.activeIndex = min(max(column.activeIndex + (action == .focusUp ? -1 : 1), 0), column.windows.count - 1)
            focusActive(of: column)

        case .moveLeft, .moveRight:
            let to = strip.focusedIndex + (action == .moveLeft ? -1 : 1)
            guard strip.columns.indices.contains(to) else { return }
            strip.columns.swapAt(strip.focusedIndex, to)
            strip.focusedIndex = to
            layout(strip)

        case .moveUp, .moveDown:
            guard let column, column.windows.count > 1 else { return }
            let to = column.activeIndex + (action == .moveUp ? -1 : 1)
            guard column.windows.indices.contains(to) else { return }
            column.windows.swapAt(column.activeIndex, to)
            column.activeIndex = to
            layout(strip)

        case .sendToNextDisplay:
            sendToNextDisplay(from: strip)

        case .cycleWidth:
            guard let column,
                  let next = StripLayout.nextWidth(current: column.widthFraction, isFullWidth: column.isFullWidth,
                                                   presets: settings.widthPresets.map { CGFloat($0) }) else { return }
            column.widthFraction = next
            column.isFullWidth = false
            layout(strip)

        case .fullWidth:
            column?.isFullWidth.toggle()
            layout(strip)

        case .center:
            strip.centerRequested = true
            layout(strip)

        case .wider, .narrower:
            guard let column else { return }
            column.isFullWidth = false
            column.widthFraction = min(max(column.widthFraction + (action == .wider ? 0.1 : -0.1), 0.1), 1)
            layout(strip)

        case .taller, .shorter:
            guard let window = column?.active else { return }
            window.heightWeight = min(max(window.heightWeight * (action == .taller ? 1.25 : 0.8), 0.2), 5)
            layout(strip)

        case .equalizeHeights:
            column?.windows.forEach { $0.heightWeight = 1 }
            layout(strip)

        case .stackIntoLeft, .stackIntoRight:
            guard let column, let window = column.active else { return }
            let targetIndex = strip.focusedIndex + (action == .stackIntoLeft ? -1 : 1)
            guard strip.columns.indices.contains(targetIndex) else { return }
            let target = strip.columns[targetIndex]
            strip.remove(window.id)
            target.windows.append(window)
            target.activeIndex = target.windows.count - 1
            focusActive(of: target)

        case .popOutLeft, .popOutRight:
            guard let column, column.windows.count > 1, let window = column.active else { return }
            let columnIndex = strip.focusedIndex
            strip.remove(window.id)
            let newColumn = Column(window: window, width: column.widthFraction)
            let insertAt = action == .popOutRight ? columnIndex + 1 : columnIndex
            strip.columns.insert(newColumn, at: min(insertAt, strip.columns.count))
            focusActive(of: newColumn)

        case .toggleTabbed:
            column?.isTabbed.toggle()
            layout(strip)

        case .toggleFloat:
            toggleFloat()

        case .cycleFloating:
            cycleFloating(near: strip)

        // App-level actions, handled by AppController.perform. No `default:` here,
        // so a new Action that nobody handles fails to compile.
        case .showHints, .focusNextDisplay, .focusPreviousDisplay, .toggleWindowManager:
            break
        }
    }

    /// Focuses and raises the next floating window (this display first, else any), wrapping.
    private func cycleFloating(near strip: Strip) {
        let all = floatingWindows()
        let here = all.filter { NSScreen.screen(containingAX: $0.frame)?.displayID == strip.displayID }
        let list = here.isEmpty ? all : here
        guard !list.isEmpty else { return }
        let current = pendingFocus.focused(reported: WindowFocus.focusedWindow()?.windowID)
        let next = current.flatMap { id in list.firstIndex { $0.id == id } }.map { list[($0 + 1) % list.count] } ?? list[0]
        floatingFocusID = next.id
        floatingFocusFrame = next.frame
        pendingFocus.request(next.id)
        WindowFocus.focus(next.element, pid: next.pid)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.updateDecorations()
        }
        updateDecorations()
    }

    private func toggleFloat() {
        guard let element = WindowFocus.focusedWindow(), let id = element.windowID else { return }
        if floating.remove(id) != nil {
            scheduleReconcile()
            return
        }
        floating.insert(id)
        if let strip = strip(containing: id), let window = strip.remove(id), let screen = screen(for: strip) {
            forget(id)
            // Float it centred at a comfortable size.
            let area = screen.axVisibleFrame
            let size = CGSize(width: area.width * 0.6, height: area.height * 0.7)
            window.element.setFrame(CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                                           width: size.width, height: size.height))
            layout(strip)
        }
    }

    private func sendToNextDisplay(from strip: Strip) {
        guard let screen = screen(for: strip), let targetScreen = nextScreen(after: screen),
              let column = strip.focusedColumn, let window = column.active else { return }
        if let target = strips[targetScreen.displayID] {
            move(window, from: strip, to: target, width: column.widthFraction)
        } else if offDisplays.contains(targetScreen.displayID) {
            // Land a slide that still moves the window, before it is ours no more.
            slide.finishNow()
            animator.cancel(window.id)
            let size = window.appliedFrame?.size
            letGo(window, from: strip, on: targetScreen.displayID)
            unpark(window.element, size: size, on: targetScreen)
            pendingFocus.request(window.id)
            WindowFocus.focus(window.element, pid: window.pid)
            followWithMouse(to: targetScreen)
        }
    }

    private func nextScreen(after screen: NSScreen) -> NSScreen? {
        let screens = NSScreen.ordered
        guard screens.count > 1, let index = screens.firstIndex(of: screen) else { return nil }
        return screens[(index + 1) % screens.count]
    }

    /// Moves a window into its own new column beside the focused one on another display's
    /// strip, and focuses it.
    private func move(_ window: ManagedWindow, from strip: Strip, to target: Strip, width: CGFloat) {
        strip.remove(window.id)
        let newColumn = Column(window: window, width: width)
        // Its old frame belongs to the other display: set the new one even if it looks the same.
        window.appliedFrame = nil
        window.isParked = false
        window.pinDisplay = nil
        layout(strip)
        insert(newColumn, into: target)
    }

    /// Adds a column beside the focused one and focuses it.
    private func insert(_ column: Column, into strip: Strip) {
        strip.columns.insert(column, at: min(strip.focusedIndex + 1, strip.columns.count))
        focusActive(of: column)
    }
}
