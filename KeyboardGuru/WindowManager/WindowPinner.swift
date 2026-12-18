import AppKit

/// Moves windows to their frames, and shows those that lie mostly over another display on
/// their own one all the same ("pinned", see `ManagedWindow.pinDisplay`).
///
/// macOS would hand such a window to the other display as soon as it moves there (see
/// `WindowSpaces`). So it moves out of sight: on a private Space that no display shows, it
/// goes to its frame, settles, and then joins its own display's Space again. From then on
/// only the part on that display shows, until the window moves.
final class WindowPinner {
    /// Called when a window that was hidden shows again.
    var onShow: ((ManagedWindow) -> Void)?
    /// Called when windows turn out not to be pinnable: lay out again without it.
    var onRefused: (() -> Void)?

    /// How long a window stays hidden after it moved. Some 0.1 s after a move, AppKit checks
    /// the window's display against where it lies, and puts a window that was shown by then
    /// back at the last spot it had on that display.
    private let settleTime: TimeInterval = 0.2

    private struct Hidden {
        let window: ManagedWindow
        /// The display and Space it was on.
        let display: CGDirectDisplayID?
        let space: WindowSpaces.Space
        let since = Date()
        var frame: CGRect?
        var settled = Date.distantPast
        var show: DispatchWorkItem?
        /// Times it was moved again because AppKit had put it elsewhere meanwhile.
        var retries = 0
    }

    private var hidden: [CGWindowID: Hidden] = [:]
    /// Windows shown pinned and not moved by us since.
    private var pinned = Set<CGWindowID>()
    private var privateSpace: WindowSpaces.Space?
    /// Requests in a row that macOS ignored, and when to try again.
    private var ignored = 0
    private var retry = Date.distantPast

    /// Whether windows can be pinned now. After a third ignored request, no more until the next launch.
    var isAvailable: Bool { WindowSpaces.isAvailable && ignored < 3 && Date() >= retry }

    var hiddenIDs: Set<CGWindowID> { Set(hidden.keys) }

    func isHidden(_ id: CGWindowID) -> Bool { hidden[id] != nil }

    /// Whether the window must be out of sight while it moves to its next frame: it is
    /// pinned now, will be there, or is hidden already.
    func hides(_ window: ManagedWindow) -> Bool {
        window.pinDisplay != nil || pinned.contains(window.id) || isHidden(window.id)
    }

    /// Moves a window to its frame, by way of the private Space if it will be pinned there.
    /// Returns how long it stays hidden from now.
    @discardableResult
    func move(_ window: ManagedWindow, to frame: CGRect) -> TimeInterval {
        guard window.pinDisplay != nil || isHidden(window.id) else {
            let wasPinned = pinned.remove(window.id) != nil
            window.jump {
                // Resized where it is, a pinned window would flash on the other display: move it first.
                if wasPinned { $0.setPosition(frame.origin) }
                $0.setFrame(frame)
            }
            return 0
        }
        hide([window])
        prepare(window, at: frame)
        return show(window.id)
    }

    /// Keeps hidden windows hidden for now: they wait to show at a frame that is out of date,
    /// and the caller shows them at their new one. Without this, a window could show at its
    /// old frame in the middle of the next command, where it lies mostly over another display.
    func hold(_ windows: [ManagedWindow]) {
        for window in windows {
            hidden[window.id]?.show?.cancel()
            hidden[window.id]?.show = nil
        }
    }

    /// Takes windows off screen. They are gone when this returns, after a few ms.
    func hide(_ windows: [ManagedWindow]) {
        hold(windows)
        let visible = windows.filter { !isHidden($0.id) }
        guard !visible.isEmpty, isAvailable,
              let room = privateSpace ?? WindowSpaces.makePrivateSpace() else { return }
        privateSpace = room
        for window in visible {
            let spaces = WindowSpaces.spaces(of: window.id)
            // On several Spaces (an app assigned to all desktops): it would end up on one.
            guard spaces.count == 1 else {
                window.pinRefused = Date()
                DispatchQueue.main.async { self.onRefused?() }
                continue
            }
            hidden[window.id] = Hidden(window: window, display: WindowSpaces.display(showing: window.id), space: spaces[0])
            pinned.remove(window.id)
        }
        let ids = visible.map(\.id).filter(isHidden)
        guard !ids.isEmpty else { return }
        WindowSpaces.put(ids, on: room)
        let start = Date()
        while ids.contains(where: { !WindowSpaces.spaces(of: $0).isEmpty }) {
            guard Date().timeIntervalSince(start) < 0.25 else {
                Log.write("pin: macOS didn't hide windows \(ids)")
                ignored += 1
                retry = Date().addingTimeInterval(30)
                showAll()
                DispatchQueue.main.async { self.onRefused?() }
                return
            }
            usleep(1000)
        }
        ignored = 0
    }

    /// Moves a hidden window to the frame it will show at.
    func prepare(_ window: ManagedWindow, at frame: CGRect) {
        guard let entry = hidden[window.id], entry.frame != frame else { return }
        entry.show?.cancel()
        window.jump { $0.setFrame(frame) }
        hidden[window.id]?.frame = frame
        hidden[window.id]?.settled = Date().addingTimeInterval(settleTime)
    }

    /// Shows a hidden window on its display once it has settled. Returns how long that takes.
    @discardableResult
    private func show(_ id: CGWindowID) -> TimeInterval {
        guard let entry = hidden[id] else { return 0 }
        entry.show?.cancel()
        let wait = entry.settled.timeIntervalSinceNow
        guard wait > 0 else {
            showNow(id, checked: true)
            return 0
        }
        let item = DispatchWorkItem { [weak self] in self?.showNow(id, checked: true) }
        hidden[id]?.show = item
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: item)
        return wait
    }

    /// With `checked`, a window that isn't at its frame is moved there again first: AppKit
    /// may have put it back at a spot it remembered (after quick moves back and forth, say).
    private func showNow(_ id: CGWindowID, checked: Bool = false) {
        guard let entry = hidden[id] else { return }
        if checked, let frame = entry.frame, entry.retries < 3, let actual = entry.window.element.frame,
           abs(actual.minX - frame.minX) > SnapBack.tolerance || abs(actual.minY - frame.minY) > SnapBack.tolerance {
            Log.write("pin: window \(id) was at \(actual.origin) instead of \(frame.origin), moving it again")
            hidden[id]?.retries += 1
            hidden[id]?.frame = nil
            prepare(entry.window, at: frame)
            show(id)
            return
        }
        hidden.removeValue(forKey: id)
        entry.show?.cancel()
        let window = entry.window
        // Back on the Space it came from, unless it changed displays.
        let display = window.pinDisplay ?? entry.frame.flatMap { NSScreen.screen(containingAX: $0)?.displayID } ?? entry.display
        let space = display == entry.display ? entry.space : display.flatMap(WindowSpaces.currentSpace) ?? entry.space
        WindowSpaces.put([id], on: space)
        if window.pinDisplay != nil { pinned.insert(id) }
        onShow?(window)
        // Windows keep their place on the private Space until it is gone.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.hidden.isEmpty, let room = self.privateSpace else { return }
            self.privateSpace = nil
            WindowSpaces.remove(room)
        }
    }

    /// Shows every window hidden for at least `age` seconds, settled or not.
    func showAll(hiddenFor age: TimeInterval = 0) {
        for (id, entry) in hidden where Date().timeIntervalSince(entry.since) >= age { showNow(id) }
    }

    /// Shows every hidden window and forgets all state.
    func reset() {
        showAll()
        pinned.removeAll()
    }

    /// Drops the state of a window that left the strip.
    func forget(_ id: CGWindowID) {
        if isHidden(id) { showNow(id) }
        pinned.remove(id)
    }
}
