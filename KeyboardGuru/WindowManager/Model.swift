import AppKit
import ApplicationServices

/// A window tiled by the window manager.
final class ManagedWindow {
    let id: CGWindowID
    let element: AXUIElement
    let pid: pid_t
    /// Relative height inside a stacked column.
    var heightWeight: CGFloat = 1
    /// Last frame we applied (AX coordinates). Used to skip redundant moves.
    var appliedFrame: CGRect?
    /// Frame last read from the window itself (nil after a new target is applied).
    var actualFrame: CGRect?
    /// Whether the window is currently pushed off-screen.
    var isParked = false
    /// The display to show the window on although most of `appliedFrame` lies over another
    /// one (see `WindowPinner`). Nil when macOS does so by itself.
    var pinDisplay: CGDirectDisplayID?
    /// When the window last couldn't be pinned, or didn't stay so. It is parked instead for a while.
    var pinRefused: Date?
    var refusesPin: Bool { pinRefused.map { Date().timeIntervalSince($0) < 30 } ?? false }
    /// Parked or pinned: left there, the window would be out of reach without the strip.
    var isOffScreen: Bool { isParked || pinDisplay != nil }
    /// Where the window sits on its strip's belt (AX coordinates), whether or
    /// not it is on screen. Nil for hidden tabs. Drives carousel slides.
    var beltFrame: CGRect?
    /// Width the strip last asked this window's column for (before overrides).
    var requestedWidth: CGFloat?
    /// The app kept another width when asked for `requested`; the strip lays the
    /// column out at the kept width so neighbours start where the window ends.
    var widthOverride: StripLayout.WidthOverride?

    init(id: CGWindowID, element: AXUIElement, pid: pid_t) {
        self.id = id
        self.element = element
        self.pid = pid
    }

    /// Moves or resizes the window through `change`, with the window jumping there. An app with
    /// AXEnhancedUserInterface on glides instead, in view and across other displays.
    func jump(_ change: (AXUIElement) -> Void) {
        let app = AX.app(pid)
        let glides = app.attribute("AXEnhancedUserInterface") as Bool? == true
        if glides { app.set("AXEnhancedUserInterface", kCFBooleanFalse) }
        change(element)
        if glides { app.set("AXEnhancedUserInterface", kCFBooleanTrue) }
    }

    var title: String {
        let t = element.title ?? ""
        if !t.isEmpty { return t }
        return NSRunningApplication(processIdentifier: pid)?.localizedName ?? "Window"
    }
}

/// A column on the strip. Holds one window, or several stacked / tabbed.
final class Column {
    var windows: [ManagedWindow]
    var activeIndex = 0
    var widthFraction: CGFloat
    var isFullWidth = false
    var isTabbed = false
    /// The display it belongs to, while that is away and another one shows the column.
    var home: CGDirectDisplayID?

    init(window: ManagedWindow, width: CGFloat) {
        windows = [window]
        widthFraction = width
    }

    var active: ManagedWindow? {
        windows.isEmpty ? nil : windows[min(max(activeIndex, 0), windows.count - 1)]
    }

    func clampActive() {
        activeIndex = windows.isEmpty ? 0 : min(max(activeIndex, 0), windows.count - 1)
    }
}

/// The horizontally scrolling strip of columns that belongs to one display.
final class Strip {
    let displayID: CGDirectDisplayID
    var columns: [Column] = []
    var focusedIndex = 0
    /// Offset (points) of the viewport's left edge within the strip.
    var scroll: CGFloat = 0
    /// One-shot request to centre the focused column on the next layout.
    var centerRequested = false

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
    }

    var focusedColumn: Column? {
        columns.isEmpty ? nil : columns[min(max(focusedIndex, 0), columns.count - 1)]
    }

    func clampFocus() {
        focusedIndex = columns.isEmpty ? 0 : min(max(focusedIndex, 0), columns.count - 1)
    }

    var allWindows: [ManagedWindow] { columns.flatMap(\.windows) }

    func locate(_ id: CGWindowID) -> (column: Int, row: Int)? {
        for (c, column) in columns.enumerated() {
            if let r = column.windows.firstIndex(where: { $0.id == id }) { return (c, r) }
        }
        return nil
    }

    /// Adds a column for a newly discovered window.
    /// - initial: the first scan when the window manager starts (keeps screen order).
    /// - isFocusedWindow: the new window is the one that actually has keyboard focus.
    func addNewWindow(_ column: Column, isFocusedWindow: Bool, initial: Bool) {
        if initial || columns.isEmpty {
            columns.append(column)
        } else {
            // New windows open beside the focused one.
            columns.insert(column, at: min(focusedIndex + 1, columns.count))
        }
        // Only follow the new window if it really has keyboard focus. A window a
        // background app pops up must not steal focus or scroll the strip. If it
        // gains focus later, `focusDidChange` moves the strip to it then.
        if isFocusedWindow {
            focusedIndex = columns.firstIndex { $0 === column } ?? focusedIndex
        }
    }

    /// What to remember about a window's column when it leaves the strip for a while
    /// (fullscreen, minimised, app hidden), so it comes back as it was.
    struct ColumnMemory: Equatable {
        var widthFraction: CGFloat
        var isFullWidth: Bool
        /// First window of the column to its left; nil if it was the first column.
        var leftNeighbour: CGWindowID?
        /// The other windows stacked in its column, top to bottom.
        var stackAbove: [CGWindowID] = []
        var stackBelow: [CGWindowID] = []
        var wasActive = false
        var heightWeight: CGFloat = 1
    }

    func memory(of id: CGWindowID) -> ColumnMemory? {
        guard let (c, r) = locate(id) else { return nil }
        let column = columns[c]
        let ids = column.windows.map(\.id)
        return ColumnMemory(widthFraction: column.widthFraction, isFullWidth: column.isFullWidth,
                            leftNeighbour: c > 0 ? columns[c - 1].windows.first?.id : nil,
                            stackAbove: Array(ids[..<r]), stackBelow: Array(ids[(r + 1)...]),
                            wasActive: column.activeIndex == r,
                            heightWeight: column.windows[r].heightWeight)
    }

    /// Puts a returning window back where it was: into its old stack if any of its
    /// stack-mates is still on the strip, otherwise as its own column at its old
    /// width beside its old neighbour. Falls back to opening it like a new window.
    func restore(_ window: ManagedWindow, from memory: ColumnMemory, isFocusedWindow: Bool) {
        window.heightWeight = memory.heightWeight
        if rejoinStack(window, from: memory, isFocusedWindow: isFocusedWindow) { return }

        let column = Column(window: window, width: memory.widthFraction)
        column.isFullWidth = memory.isFullWidth
        let index: Int?
        if let neighbour = memory.leftNeighbour {
            index = locate(neighbour).map { $0.column + 1 }
        } else {
            index = 0
        }
        guard let index else {
            addNewWindow(column, isFocusedWindow: isFocusedWindow, initial: false)
            return
        }
        columns.insert(column, at: index)
        if isFocusedWindow {
            focusedIndex = index
        } else if focusedIndex >= index && columns.count > 1 {
            focusedIndex += 1 // keep focus on the same column
        }
    }

    private func rejoinStack(_ window: ManagedWindow, from memory: ColumnMemory, isFocusedWindow: Bool) -> Bool {
        guard let c = (memory.stackAbove + memory.stackBelow).lazy.compactMap({ self.locate($0)?.column }).first
        else { return false }
        let column = columns[c]
        // Go back just above the nearest old stack-mate that was below it, if it is still here.
        let row = memory.stackBelow.lazy.compactMap { id in column.windows.firstIndex { $0.id == id } }.first
            ?? column.windows.count
        column.windows.insert(window, at: row)
        if isFocusedWindow || memory.wasActive {
            column.activeIndex = row
        } else if column.activeIndex >= row {
            column.activeIndex += 1 // keep the same window active
        }
        if isFocusedWindow { focusedIndex = c }
        return true
    }

    /// Takes in the columns of `strip`, whose display went away.
    func shelter(_ strip: Strip) {
        for column in strip.columns where column.home == nil { column.home = strip.displayID }
        columns.append(contentsOf: strip.columns)
        strip.columns.removeAll()
        clampFocus()
    }

    /// Takes back the columns of this strip that `other` sheltered while its display was
    /// away. Both strips keep their focused column where they can.
    func reclaim(from other: Strip) {
        let mine = other.columns.filter { $0.home == displayID }
        guard !mine.isEmpty else { return }
        let focused = other.focusedColumn
        let before = other.columns.prefix(other.focusedIndex).filter { $0.home != displayID }.count
        other.columns.removeAll { $0.home == displayID }
        other.focusedIndex = other.columns.firstIndex { $0 === focused } ?? before
        other.clampFocus()
        mine.forEach { $0.home = nil }
        columns.append(contentsOf: mine)
        clampFocus()
    }

    /// Removes a window, deleting its column if it becomes empty.
    @discardableResult
    func remove(_ id: CGWindowID) -> ManagedWindow? {
        guard let (c, r) = locate(id) else { return nil }
        let column = columns[c]
        let window = column.windows.remove(at: r)
        if column.windows.isEmpty {
            columns.remove(at: c)
            if focusedIndex > c || focusedIndex >= columns.count { focusedIndex -= 1 }
        } else if column.activeIndex >= r && column.activeIndex > 0 {
            column.activeIndex -= 1
        }
        clampFocus()
        column.clampActive()
        return window
    }
}
