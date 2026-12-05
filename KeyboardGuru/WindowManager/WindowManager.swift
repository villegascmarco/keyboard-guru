import AppKit
import ApplicationServices
import Combine

/// A scrolling, column-based tiling window manager.
///
/// Every display owns a horizontal strip of columns. Columns keep their width;
/// the strip scrolls so the focused column is always fully visible. Columns
/// that do not fit are parked just off the screen edge, leaving a sliver.
final class WindowManager {
    private let settings: AppSettings
    private(set) var isRunning = false

    private var strips: [CGDirectDisplayID: Strip] = [:]
    private var floating = Set<CGWindowID>()
    private var observers: [pid_t: AXObserver] = [:]
    private var observedWindows = Set<CGWindowID>()
    /// Per-window bookkeeping for snapping back manual moves/resizes.
    private var snapStates: [CGWindowID: SnapState] = [:]
    /// Windows that left the strip but still exist (fullscreen, minimised, hidden),
    /// with where and how wide their column was, so they return unchanged.
    private var departed: [CGWindowID: (element: AXUIElement, display: CGDirectDisplayID, memory: Strip.ColumnMemory)] = [:]
    private var workspaceTokens: [NSObjectProtocol] = []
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
    private let peekCards = PeekCards()
    private let animator = WindowAnimator()
    private let slide = SlideTransition()
    /// Whether snapshot slides can be used for the current command.
    private var useSlide = false
    /// Window state when the current command started (to diff belt spots).
    private var before: [CGWindowID: (belt: CGRect?, applied: CGRect?, parked: Bool)] = [:]
    private var beforeFocus: [ObjectIdentifier: Int] = [:]
    /// Real frames the command wants, set once the slide lands.
    private var deferred: [CGWindowID: (window: ManagedWindow, frame: CGRect)] = [:]
    /// True while a user command is laying out, so moves are animated.
    private var animateLayout = false
    /// Window that is about to receive focus; shown as focused right away.
    private var focusOverride: CGWindowID?
    /// Focused window from the last full decoration pass (reused per frame).
    private var lastFocusedID: CGWindowID?
    /// Strip whose map should be shown after the next layout (set while a shortcut runs).
    private var indicatorStrip: Strip?

    private final class SnapState {
        var pending: DispatchWorkItem?
        /// Corrections tried since the window last matched (or was accepted).
        var attempts = 0
        /// Frame the window had when we last tried to correct it.
        var lastActual: CGRect?
        /// Frame the app insisted on; left alone while it stays there.
        var accepted: CGRect?
    }

    /// Quiet time after the last move/resize event before checking the window.
    private let snapDelay: TimeInterval = 0.25
    /// Frames this close (points) count as equal.
    private let snapTolerance: CGFloat = 3
    private let maxSnapAttempts = 2

    /// Width of the part of a parked window that stays visible.
    private let peek: CGFloat = 8

    init(settings: AppSettings) {
        self.settings = settings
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
        isRunning = true
        rebuildStrips()
        reconcile(initial: true)
        slide.prefetch()

        let nc = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
        ]
        for name in names {
            workspaceTokens.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleReconcile(after: 0.25)
            })
        }
        workspaceTokens.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            self?.focusDidChange()
        })
        workspaceTokens.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.rebuildStrips()
            self?.layoutAll()
        })

        reconcileTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.reconcile()
        }

        // Re-layout when sizing options change.
        settings.objectWillChange
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .sink { [weak self] in self?.layoutAll() }
            .store(in: &cancellables)
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        slide.finishNow()
        reconcileTimer?.invalidate()
        reconcileTimer = nil
        workspaceTokens.forEach {
            NSWorkspace.shared.notificationCenter.removeObserver($0)
            NotificationCenter.default.removeObserver($0)
        }
        workspaceTokens.removeAll()
        cancellables.removeAll()
        for observer in observers.values {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observers.removeAll()
        observedWindows.removeAll()
        departed.removeAll()
        snapStates.values.forEach { $0.pending?.cancel() }
        snapStates.removeAll()

        // Bring every parked window back on screen.
        for strip in strips.values {
            guard let screen = screen(for: strip) else { continue }
            let area = screen.axVisibleFrame
            for window in strip.allWindows where window.isParked {
                let size = window.appliedFrame?.size ?? CGSize(width: area.width / 2, height: area.height)
                window.element.setFrame(CGRect(x: area.midX - size.width / 2, y: area.minY,
                                               width: min(size.width, area.width), height: size.height))
            }
        }
        strips.removeAll()
        focusBorder.hide()
        dimOverlays.hideAll()
        tabBars.hideAll()
        stripIndicator.hide()
        peekCards.hideAll()
    }

    // MARK: - Strips / displays

    private func rebuildStrips() {
        let ids = Set(NSScreen.screens.map(\.displayID))
        var orphans: [Column] = []
        for (id, strip) in strips where !ids.contains(id) {
            orphans.append(contentsOf: strip.columns)
            strips[id] = nil
        }
        for id in ids where strips[id] == nil {
            strips[id] = Strip(displayID: id)
        }
        if !orphans.isEmpty, let main = NSScreen.screens.first, let strip = strips[main.displayID] {
            strip.columns.append(contentsOf: orphans)
        }
    }

    private func screen(for strip: Strip) -> NSScreen? {
        NSScreen.screens.first { $0.displayID == strip.displayID }
    }

    private func strip(containing id: CGWindowID) -> Strip? {
        strips.values.first { $0.locate(id) != nil }
    }

    /// The strip the user is working in: the one holding the focused window,
    /// otherwise the one under the mouse.
    private var currentStrip: Strip? {
        if let id = WindowFocus.focusedWindow()?.windowID, let strip = strip(containing: id) {
            return strip
        }
        if let screen = NSScreen.withMouse { return strips[screen.displayID] }
        return strips.values.first
    }

    // MARK: - Discovering windows

    private struct Candidate {
        let id: CGWindowID
        let element: AXUIElement
        let pid: pid_t
        let frame: CGRect
    }

    private func currentCandidates() -> [Candidate] {
        var result: [Candidate] = []
        let floatingApps = Set(settings.floatingBundleIDs)
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular, app.processIdentifier != ownPID, !app.isHidden else { continue }
            if let bundle = app.bundleIdentifier, floatingApps.contains(bundle) { continue }
            let pid = app.processIdentifier
            ensureObserver(pid)
            let windows: [AXUIElement] = AX.app(pid).attribute(kAXWindowsAttribute) ?? []
            for window in windows {
                let values = window.attributes([kAXSubroleAttribute, kAXMinimizedAttribute, "AXFullScreen",
                                                kAXPositionAttribute, kAXSizeAttribute])
                guard (values[0] as? String) == kAXStandardWindowSubrole,
                      (values[1] as? Bool) != true,
                      (values[2] as? Bool) != true,
                      let id = window.windowID, !floating.contains(id) else { continue }
                var settable: DarwinBoolean = false
                AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &settable)
                guard settable.boolValue else { continue } // fixed-size windows float
                var frame = CGRect.zero
                if let pv = values[3], CFGetTypeID(pv as CFTypeRef) == AXValueGetTypeID(),
                   let sv = values[4], CFGetTypeID(sv as CFTypeRef) == AXValueGetTypeID(),
                   let p = (pv as! AXValue).cgPoint, let s = (sv as! AXValue).cgSize {
                    frame = CGRect(origin: p, size: s)
                }
                guard frame.width >= 100, frame.height >= 60 else { continue }
                result.append(Candidate(id: id, element: window, pid: pid, frame: frame))
            }
        }
        return result
    }

    func scheduleReconcile(after delay: TimeInterval = 0.05) {
        pendingReconcile?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.reconcile() }
        pendingReconcile = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Syncs the model with the windows that actually exist.
    private func reconcile(initial: Bool = false) {
        guard isRunning else { return }
        let candidates = currentCandidates()
        let liveIDs = Set(candidates.map(\.id))
        var changed = false

        // Remove windows that closed, minimised, went fullscreen or left this Space.
        for strip in strips.values {
            for window in strip.allWindows where !liveIDs.contains(window.id) {
                // Still alive (gone fullscreen, minimised, app hidden): remember its column.
                if window.element.isAlive, let memory = strip.memory(of: window.id) {
                    departed[window.id] = (window.element, strip.displayID, memory)
                }
                strip.remove(window.id)
                observedWindows.remove(window.id)
                changed = true
            }
        }

        // Forget windows that have since closed for good.
        for (id, entry) in departed where !liveIDs.contains(id) && !entry.element.isAlive {
            departed[id] = nil
        }

        let known = Set(strips.values.flatMap { $0.allWindows.map(\.id) })
        var newOnes = candidates.filter { !known.contains($0.id) }
        if initial {
            newOnes.sort { $0.frame.minX < $1.frame.minX }
        }
        let focusedID = WindowFocus.focusedWindow()?.windowID
        let focusStrip = focusedID.flatMap { strip(containing: $0) }

        for c in newOnes {
            let window = ManagedWindow(id: c.id, element: c.element, pid: c.pid)
            observeWindow(window)
            if let back = departed.removeValue(forKey: c.id), let strip = strips[back.display] {
                strip.restore(window, from: back.memory, isFocusedWindow: c.id == focusedID)
                changed = true
                continue
            }
            let target: Strip?
            if initial {
                target = NSScreen.screen(containingAX: c.frame).flatMap { strips[$0.displayID] }
            } else {
                // New windows open beside the focused one.
                target = focusStrip ?? NSScreen.screen(containingAX: c.frame).flatMap { strips[$0.displayID] }
            }
            guard let strip = target ?? strips.values.first else { continue }
            let column = Column(window: window, width: CGFloat(settings.defaultWidth))
            strip.addNewWindow(column, isFocusedWindow: c.id == focusedID, initial: initial)
            changed = true
        }

        if initial, let id = focusedID, let strip = strip(containing: id), let loc = strip.locate(id) {
            strip.focusedIndex = loc.column
        }
        if changed || initial {
            layoutAll()
        }
    }

    // MARK: - AX observers

    private func ensureObserver(_ pid: pid_t) {
        guard observers[pid] == nil else { return }
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let wm = Unmanaged<WindowManager>.fromOpaque(refcon).takeUnretainedValue()
            if (notification as String) == kAXWindowMovedNotification || (notification as String) == kAXWindowResizedNotification {
                wm.windowGeometryChanged(element)
                return
            }
            wm.handle(notification as String)
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let app = AX.app(pid)
        for n in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification,
                  kAXWindowDeminiaturizedNotification, kAXApplicationShownNotification,
                  kAXApplicationHiddenNotification] {
            AXObserverAddNotification(observer, app, n as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        observers[pid] = observer
    }

    private func observeWindow(_ window: ManagedWindow) {
        guard let observer = observers[window.pid], !observedWindows.contains(window.id) else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification,
                  kAXWindowMovedNotification, kAXWindowResizedNotification] {
            AXObserverAddNotification(observer, window.element, n as CFString, refcon)
        }
        observedWindows.insert(window.id)
    }

    private func handle(_ notification: String) {
        switch notification {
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

    private func managedWindow(_ id: CGWindowID) -> ManagedWindow? {
        for strip in strips.values {
            if let loc = strip.locate(id) { return strip.columns[loc.column].windows[loc.row] }
        }
        return nil
    }

    private func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= snapTolerance && abs(a.minY - b.minY) <= snapTolerance
            && abs(a.width - b.width) <= snapTolerance && abs(a.height - b.height) <= snapTolerance
    }

    /// A managed window moved or resized (by us, an app, or the user). The
    /// check is debounced so a drag in progress is never fought.
    private func windowGeometryChanged(_ element: AXUIElement) {
        guard isRunning, let id = element.windowID, !floating.contains(id), managedWindow(id) != nil else { return }
        scheduleSnapCheck(id, after: snapDelay)
    }

    private func scheduleSnapCheck(_ id: CGWindowID, after delay: TimeInterval) {
        let state = snapStates[id] ?? SnapState()
        snapStates[id] = state
        state.pending?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.snapCheck(id) }
        state.pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Compares the window's real frame with what we applied and puts it back
    /// if it was moved. Gives up when the app refuses (min sizes, cell rounding).
    private func snapCheck(_ id: CGWindowID) {
        guard isRunning, let state = snapStates[id] else { return }
        guard let window = managedWindow(id), !floating.contains(id), let target = window.appliedFrame else {
            snapStates[id] = nil
            return
        }
        // Our own animations and slides are in flight: look again once they land.
        if animateLayout || slide.isRunning || animator.isAnimating || !deferred.isEmpty {
            scheduleSnapCheck(id, after: snapDelay)
            return
        }
        guard let actual = window.element.frame else { return }
        let previous = window.actualFrame
        window.actualFrame = actual

        if close(actual, target) {
            state.attempts = 0
            state.lastActual = nil
            state.accepted = nil
        } else if let accepted = state.accepted, close(actual, accepted) {
            // The app already told us this is as close as it gets.
        } else if let last = state.lastActual, close(actual, last) {
            // Our correction changed nothing: accept the app's frame.
            state.accepted = actual
            state.attempts = 0
            state.lastActual = nil
            if learnWidth(of: window, actual: actual, target: target) { return }
        } else if state.attempts >= maxSnapAttempts {
            state.accepted = actual
            state.attempts = 0
            state.lastActual = nil
            if learnWidth(of: window, actual: actual, target: target) { return }
        } else {
            state.attempts += 1
            state.lastActual = actual
            state.accepted = nil
            animator.cancel(id)
            window.element.setFrame(target)
            // Verify once the app has settled; this also refreshes the border.
            scheduleSnapCheck(id, after: snapDelay)
            return
        }
        if previous.map({ !close($0, actual) }) ?? !close(target, actual) { updateDecorations() }
    }

    /// The app kept a different width than the one we asked for. Remember it so the
    /// strip lays the column out at the width the window really has (neighbours start
    /// where it ends instead of underneath it), then lay the strip out again.
    /// Returns true if a new layout was started.
    private func learnWidth(of window: ManagedWindow, actual: CGRect, target: CGRect) -> Bool {
        guard abs(actual.width - target.width) > snapTolerance, let requested = window.requestedWidth,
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
        guard isRunning else { return }
        guard let id = WindowFocus.focusedWindow()?.windowID else {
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

    func layoutAll() {
        guard isRunning else { return }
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
            centerMode: settings.centerMode, centerRequested: strip.centerRequested,
            peek: (area.width * CGFloat(min(max(settings.peekFraction, 0), 0.25))).rounded())
        strip.scroll = result.scroll
        strip.centerRequested = false
        let xs = result.xs, widths = result.widths
        let otherScreens = NSScreen.screens.filter { $0 != screen }.map(\.axFrame)
        // A full-width focused column owns the whole area: everything else is parked.
        let focusedFull = strip.focusedColumn.map { $0.isFullWidth || $0.widthFraction >= 0.999 } ?? false

        for (i, column) in strip.columns.enumerated() {
            let rect = CGRect(x: area.minX + xs[i] - strip.scroll, y: area.minY, width: widths[i], height: area.height)
            column.windows.forEach { $0.beltFrame = nil; $0.requestedWidth = result.requested[i] }
            for (window, frame) in beltFrames(of: column, in: rect) { window.beltFrame = frame }
            var placement = StripLayout.placement(of: rect, area: area, screenFrame: screen.axFrame, otherScreens: otherScreens)
            if focusedFull, i != strip.focusedIndex { placement = .park(i < strip.focusedIndex ? .left : .right) }
            switch placement {
            case .place:
                place(column, in: rect, screen: screen)
            case .park(let side):
                column.windows.forEach { park($0, side: side, screen: screen, height: area.height, y: area.minY) }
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
                guard let self, let strip else { return }
                self.indicatorStrip = strip
                self.beginAnimatedLayout()
                self.focusColumn(index, in: strip)
                self.indicatorStrip = nil
                self.endAnimatedLayout()
            }
        }
    }

    /// Frames of a column's visible windows when the column sits at `rect`.
    private func beltFrames(of column: Column, in rect: CGRect) -> [(window: ManagedWindow, frame: CGRect)] {
        column.clampActive()
        if column.isTabbed && column.windows.count > 1 {
            guard let active = column.active else { return [] }
            let tabH = TabBars.height + 4
            return [(active, CGRect(x: rect.minX, y: rect.minY + tabH, width: rect.width, height: rect.height - tabH))]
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
        for (window, frame) in frames { apply(frame, to: window) }
        if column.isTabbed && column.windows.count > 1 {
            let tabH = TabBars.height + 4
            for (i, window) in column.windows.enumerated() where i != column.activeIndex {
                park(window, side: .right, screen: screen, height: rect.height - tabH, y: rect.minY + tabH)
            }
        }
    }

    private typealias Side = StripLayout.Side

    /// Moves a window off-screen leaving a thin sliver at the edge. If another
    /// display sits on that side, the window is tucked into a corner instead.
    private func park(_ window: ManagedWindow, side: Side, screen: NSScreen, height: CGFloat, y: CGFloat) {
        let sf = screen.axFrame
        let size = CGSize(width: window.appliedFrame?.width ?? sf.width / 2, height: height)
        let others = NSScreen.screens.filter { $0 != screen }.map(\.axFrame)
        let options: [CGPoint] = side == .left
            ? [CGPoint(x: sf.minX - size.width + peek, y: y), CGPoint(x: sf.maxX - peek, y: y),
               CGPoint(x: sf.maxX - 1, y: sf.maxY - 1), CGPoint(x: sf.minX - size.width + 1, y: sf.maxY - 1)]
            : [CGPoint(x: sf.maxX - peek, y: y), CGPoint(x: sf.minX - size.width + peek, y: y),
               CGPoint(x: sf.maxX - 1, y: sf.maxY - 1), CGPoint(x: sf.minX - size.width + 1, y: sf.maxY - 1)]
        let origin = options.first { p in
            let r = CGRect(origin: p, size: size)
            return !others.contains { $0.intersects(r) }
        } ?? options[0]
        apply(CGRect(origin: origin, size: size), to: window)
        window.isParked = true
    }

    private func apply(_ frame: CGRect, to window: ManagedWindow) {
        window.isParked = false
        if let last = window.appliedFrame, last.integral == frame.integral { return }
        // A new target: forget what the app insisted on before.
        window.actualFrame = nil
        if let state = snapStates[window.id] { state.attempts = 0; state.lastActual = nil; state.accepted = nil }
        let from = animator.currentFrame(of: window.id) ?? window.appliedFrame
        if animateLayout, useSlide {
            // Played as part of the carousel slide once the command finishes.
            deferred[window.id] = (window, frame)
        } else if animateLayout, settings.animateWindows, let from, abs(from.minY - frame.minY) < 1,
                  isVisible(from) || isVisible(frame) {
            // Fallback without Screen Recording: move the real windows, but only
            // for purely horizontal moves (never up from a bottom-corner park).
            animator.animate(window, from: from, to: frame)
        } else {
            // Off-screen to off-screen moves are invisible: jump, don't spend frames.
            animator.cancel(window.id)
            window.element.setFrame(frame)
        }
        window.appliedFrame = frame
    }

    private func isVisible(_ frame: CGRect) -> Bool {
        NSScreen.screens.contains { $0.axFrame.insetBy(dx: peek + 1, dy: 0).intersects(frame) }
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
        remaining.values.forEach { $0.window.element.setFrame($0.frame) }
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
        peekCards.hideAll()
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
        guard !slide.isRunning else { return }
        let focusedID = refreshFocus ? (focusOverride ?? WindowFocus.focusedWindow()?.windowID) : lastFocusedID
        lastFocusedID = focusedID
        var focusedFrame: CGRect?
        var inactive: [(id: CGWindowID, frame: CGRect)] = []
        var bars: [(column: Column, frame: CGRect)] = []

        for strip in strips.values {
            for column in strip.columns {
                for window in column.windows where !window.isParked {
                    guard let frame = displayFrame(of: window, refresh: refreshFocus) else { continue }
                    if window.id == focusedID { focusedFrame = frame } else { inactive.append((window.id, frame)) }
                }
                if column.isTabbed, column.windows.count > 1, let active = column.active,
                   !active.isParked, let frame = displayFrame(of: active, refresh: refreshFocus) {
                    bars.append((column, CGRect(x: frame.minX, y: frame.minY - TabBars.height - 4,
                                                width: frame.width, height: TabBars.height)))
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
        // Card titles are AX calls; skip them on per-frame animation updates.
        if refreshFocus { updatePeekCards() }
    }

    /// Where a window really is: the in-flight animation frame, else (on full
    /// passes) its actual frame read via AX, else the last known one.
    private func displayFrame(of window: ManagedWindow, refresh: Bool) -> CGRect? {
        if let f = animator.currentFrame(of: window.id) { return f }
        if refresh, !animator.isAnimating, let actual = window.element.frame, actual.width >= 50, actual.height >= 50 {
            window.actualFrame = actual
        }
        return window.actualFrame ?? window.appliedFrame
    }

    /// Fills the free margin on each side of the focused column with a card naming the
    /// neighbour that Focus left / Focus right would switch to, unless that neighbour is
    /// already fully on screen.
    private func updatePeekCards() {
        guard settings.peekFraction > 0 else { peekCards.hideAll(); return }
        let gap = CGFloat(settings.gap)
        var cards: [PeekCards.Card] = []
        for strip in strips.values {
            guard let screen = screen(for: strip), let focused = strip.focusedColumn,
                  let focusedFrame = frame(of: focused) else { continue }
            let area = workArea(for: screen)
            for (offset, side) in [(-1, "left"), (1, "right")] {
                let index = strip.focusedIndex + offset
                guard strip.columns.indices.contains(index) else { continue }
                let neighbour = strip.columns[index]
                let placed = frame(of: neighbour)
                if let f = placed, f.minX >= area.minX - 1, f.maxX <= area.maxX + 1 { continue }
                let region = offset < 0
                    ? CGRect(x: area.minX, y: area.minY, width: focusedFrame.minX - gap - area.minX, height: area.height)
                    : CGRect(x: focusedFrame.maxX + gap, y: area.minY, width: area.maxX - focusedFrame.maxX - gap, height: area.height)
                guard region.width >= 16, let window = neighbour.active else { continue }
                cards.append(PeekCards.Card(key: "\(strip.displayID)-\(side)", frame: region, pid: window.pid,
                                            title: window.title, compact: placed != nil) { [weak self, weak strip, weak neighbour] in
                    guard let self, let strip, let neighbour,
                          let i = strip.columns.firstIndex(where: { $0 === neighbour }) else { return }
                    self.beginAnimatedLayout()
                    self.focusColumn(i, in: strip)
                    self.endAnimatedLayout()
                })
            }
        }
        peekCards.update(cards: cards)
    }

    /// On-screen frame of a column (union of its placed windows), nil if parked.
    private func frame(of column: Column) -> CGRect? {
        let frames = column.windows.filter { !$0.isParked }.compactMap(\.appliedFrame)
        guard let first = frames.first else { return nil }
        return frames.dropFirst().reduce(first) { $0.union($1) }
    }

    // MARK: - Focus helpers

    private func focusActive(of column: Column) {
        guard let window = column.active else { return }
        focusOverride = window.id
        if let strip = strip(containing: window.id), let loc = strip.locate(window.id) {
            strip.focusedIndex = loc.column
            layout(strip)
        }
        WindowFocus.focus(window.element, pid: window.pid)
        if settings.mouseFollowsFocus, let f = window.appliedFrame {
            WindowFocus.warpMouse(toAX: CGPoint(x: f.midX, y: f.midY))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            if self.focusOverride == window.id { self.focusOverride = nil }
            self.updateDecorations()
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
        guard let strip = currentStrip else { return }
        if let id = WindowFocus.focusedWindow()?.windowID, let loc = strip.locate(id) {
            strip.focusedIndex = loc.column
            strip.columns[loc.column].activeIndex = loc.row
        }
        let column = strip.focusedColumn
        indicatorStrip = strip
        beginAnimatedLayout()
        defer { indicatorStrip = nil; endAnimatedLayout() }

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
            strip.focusedIndex = strip.columns.firstIndex { $0 === target } ?? 0
            layout(strip)
            focusActive(of: target)

        case .popOutLeft, .popOutRight:
            guard let column, column.windows.count > 1, let window = column.active else { return }
            let columnIndex = strip.focusedIndex
            strip.remove(window.id)
            let newColumn = Column(window: window, width: column.widthFraction)
            let insertAt = action == .popOutRight ? columnIndex + 1 : columnIndex
            strip.columns.insert(newColumn, at: min(insertAt, strip.columns.count))
            strip.focusedIndex = strip.columns.firstIndex { $0 === newColumn } ?? 0
            layout(strip)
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

    /// Standard (or reasonably sized unknown-subrole), non-minimized windows of regular apps
    /// that are not in any strip, in a stable order.
    private func floatingWindows() -> [(id: CGWindowID, element: AXUIElement, pid: pid_t, frame: CGRect)] {
        var result: [(id: CGWindowID, element: AXUIElement, pid: pid_t, frame: CGRect)] = []
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular, app.processIdentifier != ownPID, !app.isHidden else { continue }
            let pid = app.processIdentifier
            let windows: [AXUIElement] = AX.app(pid).attribute(kAXWindowsAttribute) ?? []
            for window in windows {
                let values = window.attributes([kAXSubroleAttribute, kAXMinimizedAttribute, "AXFullScreen"])
                let subrole = values[0] as? String
                guard subrole == kAXStandardWindowSubrole || subrole == "AXUnknown",
                      (values[1] as? Bool) != true, (values[2] as? Bool) != true,
                      let id = window.windowID, strip(containing: id) == nil,
                      let frame = window.frame, frame.width >= 100, frame.height >= 60 else { continue }
                result.append((id, window, pid, frame))
            }
        }
        return result.sorted { $0.id < $1.id }
    }

    /// Focuses and raises the next floating window (this display first, else any), wrapping.
    private func cycleFloating(near strip: Strip) {
        let all = floatingWindows()
        let here = all.filter { NSScreen.screen(containingAX: $0.frame)?.displayID == strip.displayID }
        let list = here.isEmpty ? all : here
        guard !list.isEmpty else { return }
        let current = WindowFocus.focusedWindow()?.windowID
        let next = current.flatMap { id in list.firstIndex { $0.id == id } }.map { list[($0 + 1) % list.count] } ?? list[0]
        floatingFocusID = next.id
        floatingFocusFrame = next.frame
        focusOverride = next.id
        WindowFocus.focus(next.element, pid: next.pid)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            if self.focusOverride == next.id { self.focusOverride = nil }
            self.updateDecorations()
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
            observedWindows.remove(id)
            // Float it centred at a comfortable size.
            let area = screen.axVisibleFrame
            let size = CGSize(width: area.width * 0.6, height: area.height * 0.7)
            window.element.setFrame(CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                                           width: size.width, height: size.height))
            layout(strip)
        }
    }

    private func sendToNextDisplay(from strip: Strip) {
        let screens = NSScreen.ordered
        guard screens.count > 1, let screen = screen(for: strip),
              let index = screens.firstIndex(of: screen),
              let column = strip.focusedColumn, let window = column.active else { return }
        let targetScreen = screens[(index + 1) % screens.count]
        guard let target = strips[targetScreen.displayID] else { return }
        let width = column.widthFraction
        strip.remove(window.id)
        let newColumn = Column(window: window, width: width)
        target.columns.insert(newColumn, at: min(target.focusedIndex + 1, target.columns.count))
        target.focusedIndex = target.columns.firstIndex { $0 === newColumn } ?? 0
        window.appliedFrame = nil
        layout(strip)
        layout(target)
        focusActive(of: newColumn)
    }
}
