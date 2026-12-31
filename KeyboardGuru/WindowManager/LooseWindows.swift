import CoreGraphics

/// The tileable windows the window manager leaves alone because they are on a display it is
/// switched off for, and when one of them joins a strip. Pure, so it stays unit-testable.
struct LooseWindows {
    enum Verdict: Equatable {
        /// Don't touch the window.
        case leave
        /// The window came over from a display that is off: arrange it on the display it is on now.
        case join
        /// A window not seen before, on a display that is on.
        case open
    }

    /// The display that is off each window was last seen on.
    private var homes: [CGWindowID: CGDirectDisplayID] = [:]

    var ids: Set<CGWindowID> { Set(homes.keys) }

    func contains(_ id: CGWindowID) -> Bool { homes[id] != nil }

    /// What to do with a window that is on no strip.
    /// - waiting: it may not be there to stay: it is being dragged, or displays came or went
    ///   and macOS is moving windows by itself.
    mutating func check(_ id: CGWindowID, on display: CGDirectDisplayID?, off: Set<CGDirectDisplayID>,
                        waiting: Bool) -> Verdict {
        if let display, off.contains(display) {
            homes[id] = display
            return .leave
        }
        guard homes[id] != nil else { return .open }
        if waiting { return .leave }
        homes[id] = nil
        return .join
    }

    mutating func insert(_ id: CGWindowID, on display: CGDirectDisplayID) { homes[id] = display }
    mutating func remove(_ id: CGWindowID) { homes[id] = nil }
    mutating func keepOnly(_ ids: Set<CGWindowID>) { homes = homes.filter { ids.contains($0.key) } }
    mutating func removeAll() { homes.removeAll() }
}
