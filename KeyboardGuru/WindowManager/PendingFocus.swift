import CoreGraphics
import Foundation

/// The window the window manager last asked to focus, until the system reports it
/// focused. App activation is asynchronous: for a moment after the request, focus
/// reads (and the focus notifications our own request causes) still name the window
/// that had focus before. Those reports are stale, not the user moving focus, and
/// acting on them would bounce the strip back to the old column in the middle of the
/// slide. Pure, so it stays unit-testable.
struct PendingFocus {
    /// How long to wait for the system to catch up. Past this, an app that never took
    /// focus is given up on and reports are trusted again.
    static let timeout: TimeInterval = 0.5

    private(set) var target: CGWindowID?
    private var requested = Date.distantPast

    mutating func request(_ id: CGWindowID, at now: Date = Date()) {
        target = id
        requested = now
    }

    mutating func clear() {
        target = nil
    }

    /// The window to treat as focused: the requested one while it is pending,
    /// otherwise the one the system reports.
    func focused(reported: CGWindowID?, at now: Date = Date()) -> CGWindowID? {
        guard let target, !expired(at: now) else { return reported }
        return target
    }

    /// Whether a focus report is stale and should be ignored. The request ends once
    /// the system reports the requested window, or when it times out.
    mutating func isStale(_ reported: CGWindowID?, at now: Date = Date()) -> Bool {
        guard let target else { return false }
        if reported == target || expired(at: now) {
            self.target = nil
            return false
        }
        return true
    }

    private func expired(at now: Date) -> Bool {
        now.timeIntervalSince(requested) > Self.timeout
    }
}
