import CoreGraphics

/// What to do when a managed window no longer sits at the frame the strip gave it
/// (the user dragged or resized it, or the app moved it): put it back, or accept the
/// frame the app insists on (minimum sizes, cell rounding). One value per window.
/// Pure, so it stays unit-testable.
struct SnapBack {
    enum Verdict: Equatable {
        /// At its target, or at a frame already accepted: nothing to do.
        case settled
        /// Set the target frame again.
        case correct
        /// The app keeps its own frame: stop correcting it and adopt that frame.
        case accept
    }

    /// Frames this close (points) count as equal.
    static let tolerance: CGFloat = 3
    /// Corrections tried before giving up on a window that keeps changing.
    static let maxAttempts = 2

    struct Display {
        let id: CGDirectDisplayID
        let frame: CGRect
    }

    /// The display the user dropped a window on, when it is not the window's own strip's
    /// display: the one holding most of the window (more than half of its area). Nil means
    /// the window stays and is snapped back.
    static func handoverDisplay(for actual: CGRect, current: CGDirectDisplayID, displays: [Display]) -> CGDirectDisplayID? {
        let area = actual.width * actual.height
        guard area > 0 else { return nil }
        for display in displays where display.id != current {
            let overlap = display.frame.intersection(actual)
            if !overlap.isNull, overlap.width * overlap.height > area / 2 { return display.id }
        }
        return nil
    }

    /// Corrections tried since the window last matched or was accepted.
    private var attempts = 0
    /// Frame the window had when it was last corrected.
    private var lastActual: CGRect?
    /// Frame the app insisted on; left alone while the window stays there.
    private var accepted: CGRect?

    static func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    /// Call once the window has settled at `actual` while its target is `target`.
    /// `misplaced`: another display than its own shows it, so it isn't settled wherever it is.
    mutating func check(actual: CGRect, target: CGRect, misplaced: Bool = false) -> Verdict {
        if !misplaced, Self.close(actual, target) {
            self = SnapBack()
            return .settled
        }
        if !misplaced, let accepted, Self.close(actual, accepted) {
            return .settled
        }
        // The last correction changed nothing, or the window keeps changing: give in.
        let correctionIgnored = lastActual.map { Self.close(actual, $0) } ?? false
        if correctionIgnored || attempts >= Self.maxAttempts {
            self = SnapBack()
            accepted = actual
            return .accept
        }
        attempts += 1
        lastActual = actual
        accepted = nil
        return .correct
    }
}
