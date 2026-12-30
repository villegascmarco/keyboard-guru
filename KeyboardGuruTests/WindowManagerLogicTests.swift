import ApplicationServices
import XCTest
@testable import KeyboardGuru

final class StripModelTests: XCTestCase {
    private func window(_ id: CGWindowID) -> ManagedWindow {
        ManagedWindow(id: id, element: AXUIElementCreateApplication(getpid()), pid: getpid())
    }

    private func strip(_ layout: [[CGWindowID]]) -> Strip {
        let s = Strip(displayID: 1)
        for ids in layout {
            let column = Column(window: window(ids[0]), width: 0.5)
            for id in ids.dropFirst() { column.windows.append(window(id)) }
            s.columns.append(column)
        }
        return s
    }

    func testLocate() {
        let s = strip([[1], [2, 3], [4]])
        XCTAssertEqual(s.locate(3)?.column, 1)
        XCTAssertEqual(s.locate(3)?.row, 1)
        XCTAssertNil(s.locate(99))
    }

    // MARK: New windows / focus stealing

    private func scroll(of s: Strip, from current: CGFloat) -> CGFloat {
        StripLayout.compute(
            columns: s.columns.map { .init(fraction: $0.widthFraction, isFullWidth: $0.isFullWidth) },
            focusedIndex: s.focusedIndex, currentScroll: current, areaWidth: 1000, gap: 10,
            centerMode: .never, centerRequested: false).scroll
    }

    func testBackgroundWindowDoesNotStealFocusOrScroll() {
        let s = strip([[1], [2], [3]])
        s.focusedIndex = 1
        let before = scroll(of: s, from: 0)

        s.addNewWindow(Column(window: window(9), width: 0.5), isFocusedWindow: false, initial: false)

        XCTAssertEqual(s.columns.map { $0.windows[0].id }, [1, 2, 9, 3], "opens beside the focused window")
        XCTAssertEqual(s.focusedColumn?.windows.first?.id, 2, "focus stays on the window you were using")
        XCTAssertEqual(scroll(of: s, from: before), before, "strip does not scroll")
    }

    func testForegroundWindowTakesFocus() {
        let s = strip([[1], [2], [3]])
        s.focusedIndex = 1
        s.addNewWindow(Column(window: window(9), width: 0.5), isFocusedWindow: true, initial: false)
        XCTAssertEqual(s.columns.map { $0.windows[0].id }, [1, 2, 9, 3])
        XCTAssertEqual(s.focusedColumn?.windows.first?.id, 9)
    }

    func testRemovingOnlyWindowDeletesColumn() {
        let s = strip([[1], [2], [3]])
        s.focusedIndex = 2
        s.remove(2)
        XCTAssertEqual(s.columns.count, 2)
        XCTAssertEqual(s.focusedIndex, 1, "focus follows the same column after a column to its left disappears")
        XCTAssertEqual(s.focusedColumn?.windows.first?.id, 3)
    }

    func testRemovingFocusedLastColumnClamps() {
        let s = strip([[1], [2]])
        s.focusedIndex = 1
        s.remove(2)
        XCTAssertEqual(s.focusedIndex, 0)
    }

    func testRemovingColumnRightOfFocusKeepsFocus() {
        let s = strip([[1], [2], [3]])
        s.focusedIndex = 0
        s.remove(3)
        XCTAssertEqual(s.focusedIndex, 0)
    }

    func testRemovingFocusedMiddleColumnFocusesTheColumnThatTakesItsPlace() {
        let s = strip([[1], [2], [3]])
        s.focusedIndex = 1
        s.remove(2)
        XCTAssertEqual(s.columns.count, 2)
        XCTAssertEqual(s.focusedColumn?.windows.first?.id, 3, "the right neighbour slides in and gets focus")
    }

    func testRemovingFocusedLastColumnFocusesLeftNeighbour() {
        let s = strip([[1], [2], [3]])
        s.focusedIndex = 2
        s.remove(3)
        XCTAssertEqual(s.focusedColumn?.windows.first?.id, 2)
    }

    func testRemovingFromStackAdjustsActiveIndex() {
        let s = strip([[1, 2, 3]])
        let column = s.columns[0]
        column.activeIndex = 2
        s.remove(1)
        XCTAssertEqual(column.windows.map(\.id), [2, 3])
        XCTAssertEqual(column.active?.id, 3, "active window stays the same")

        column.activeIndex = 0
        s.remove(3)
        XCTAssertEqual(column.active?.id, 2)
    }

    // MARK: Windows that leave and come back (fullscreen video, minimise, hide)

    func testReturningWindowKeepsWidthAndPlace() {
        let s = strip([[1], [2], [3]])
        s.columns[1].widthFraction = 2.0 / 3.0
        s.focusedIndex = 1
        let memory = s.memory(of: 2)!
        s.remove(2)

        s.restore(window(2), from: memory, isFocusedWindow: true)

        XCTAssertEqual(s.columns.map { $0.windows[0].id }, [1, 2, 3])
        XCTAssertEqual(s.columns[1].widthFraction, 2.0 / 3.0, accuracy: 0.0001, "not reset to the default width")
        XCTAssertEqual(s.focusedColumn?.windows.first?.id, 2)
    }

    func testReturningFirstColumnGoesBackFirst() {
        let s = strip([[1], [2]])
        s.columns[0].isFullWidth = true
        let memory = s.memory(of: 1)!
        s.remove(1)
        s.focusedIndex = 0

        s.restore(window(1), from: memory, isFocusedWindow: false)

        XCTAssertEqual(s.columns.map { $0.windows[0].id }, [1, 2])
        XCTAssertTrue(s.columns[0].isFullWidth)
        XCTAssertEqual(s.focusedColumn?.windows.first?.id, 2, "focus stays on the same window")
    }

    func testReturningWindowWhoseNeighbourClosedOpensBesideFocus() {
        let s = strip([[1], [2], [3]])
        let memory = s.memory(of: 2)!
        s.remove(2)
        s.remove(1)
        s.focusedIndex = 0

        s.restore(window(2), from: memory, isFocusedWindow: false)

        XCTAssertEqual(s.columns.map { $0.windows[0].id }, [3, 2])
        XCTAssertEqual(s.columns[1].widthFraction, memory.widthFraction)
    }

    func testReturningWindowRejoinsItsStackAtItsRow() {
        let s = strip([[1], [2, 3, 4]])
        s.columns[1].activeIndex = 2 // window 4 active
        s.columns[1].windows[1].heightWeight = 2
        let memory = s.memory(of: 3)!
        s.remove(3)

        s.restore(window(3), from: memory, isFocusedWindow: false)

        XCTAssertEqual(s.columns.count, 2, "no extra column")
        XCTAssertEqual(s.columns[1].windows.map(\.id), [2, 3, 4])
        XCTAssertEqual(s.columns[1].active?.id, 4, "the same window stays active")
        XCTAssertEqual(s.columns[1].windows[1].heightWeight, 2)
    }

    func testFocusedReturningWindowBecomesActiveInStack() {
        let s = strip([[1], [2, 3]])
        s.focusedIndex = 0
        let memory = s.memory(of: 2)!
        s.remove(2)

        s.restore(window(2), from: memory, isFocusedWindow: true)

        XCTAssertEqual(s.columns[1].windows.map(\.id), [2, 3], "goes back on top")
        XCTAssertEqual(s.columns[1].active?.id, 2)
        XCTAssertEqual(s.focusedIndex, 1)
    }

    func testWholeStackLeavingComesBackTogether() {
        let s = strip([[1], [2, 3]])
        let m2 = s.memory(of: 2)!
        s.remove(2)
        let m3 = s.memory(of: 3)!
        s.remove(3)

        s.restore(window(3), from: m3, isFocusedWindow: false)
        s.restore(window(2), from: m2, isFocusedWindow: false)

        XCTAssertEqual(s.columns.count, 2)
        XCTAssertEqual(s.columns[1].windows.map(\.id), [2, 3])
    }

    // MARK: Displays that drop out and come back

    private func ids(_ s: Strip) -> [[CGWindowID]] { s.columns.map { $0.windows.map(\.id) } }

    func testColumnsReturnWithTheirDisplay() {
        let main = strip([[1], [2]])
        let side = Strip(displayID: 2)
        side.columns = strip([[3, 4], [5]]).columns
        side.columns[0].isTabbed = true
        side.columns[1].widthFraction = 0.7
        side.focusedIndex = 1
        main.focusedIndex = 1

        main.shelter(side)
        XCTAssertEqual(ids(main), [[1], [2], [3, 4], [5]])
        XCTAssertEqual(ids(side), [])

        side.reclaim(from: main)
        XCTAssertEqual(ids(main), [[1], [2]])
        XCTAssertEqual(ids(side), [[3, 4], [5]])
        XCTAssertTrue(side.columns[0].isTabbed)
        XCTAssertEqual(side.columns[1].widthFraction, 0.7)
        XCTAssertEqual(side.focusedIndex, 1)
        XCTAssertEqual(main.focusedIndex, 1)
    }

    func testReclaimKeepsFocusOnTheSameColumn() {
        let main = strip([[1], [2]])
        let side = Strip(displayID: 2)
        side.columns = strip([[3]]).columns
        main.shelter(side)
        main.columns.swapAt(0, 2) // 3, 2, 1
        main.focusedIndex = 2
        side.reclaim(from: main)
        XCTAssertEqual(ids(main), [[2], [1]])
        XCTAssertEqual(main.focusedIndex, 1)
    }

    func testColumnsFindTheirOwnDisplayAfterTwoDropOut() {
        let a = Strip(displayID: 2), b = Strip(displayID: 3), c = Strip(displayID: 4)
        a.columns = strip([[1]]).columns
        b.columns = strip([[2]]).columns
        c.columns = strip([[3]]).columns
        b.shelter(a)
        c.shelter(b)
        XCTAssertEqual(ids(c), [[3], [2], [1]])
        b.reclaim(from: c)
        XCTAssertEqual(ids(b), [[2]])
        a.reclaim(from: c)
        XCTAssertEqual(ids(a), [[1]])
        XCTAssertEqual(ids(c), [[3]])
    }

    func testLockedOrSwitchedOutSessionIsAway() {
        XCTAssertFalse(UserSession.isAway(["kCGSSessionOnConsoleKey": true]))
        XCTAssertTrue(UserSession.isAway(["kCGSSessionOnConsoleKey": true, "CGSSessionScreenIsLocked": true]))
        XCTAssertTrue(UserSession.isAway(["kCGSSessionOnConsoleKey": false]))
        XCTAssertFalse(UserSession.isAway([:]))
    }

    func testRemoveUnknownIsNoop() {
        let s = strip([[1]])
        XCTAssertNil(s.remove(42))
        XCTAssertEqual(s.columns.count, 1)
    }

    func testRemoveLastWindowEmptiesStrip() {
        let s = strip([[1]])
        s.remove(1)
        XCTAssertTrue(s.columns.isEmpty)
        XCTAssertEqual(s.focusedIndex, 0)
        XCTAssertNil(s.focusedColumn)
    }
}

final class StripLayoutTests: XCTestCase {
    typealias Spec = StripLayout.ColumnSpec

    private func specs(_ fractions: [CGFloat]) -> [Spec] {
        fractions.map { Spec(fraction: $0, isFullWidth: false) }
    }

    func testColumnWidthWithGaps() {
        // Two 50% columns plus one gap fill the area exactly.
        let w = StripLayout.columnWidth(fraction: 0.5, isFullWidth: false, areaWidth: 1000, gap: 10)
        XCTAssertEqual(w, 495)
        XCTAssertEqual(w * 2 + 10, 1000)
        XCTAssertEqual(StripLayout.columnWidth(fraction: 1, isFullWidth: false, areaWidth: 1000, gap: 10), 1000)
        XCTAssertEqual(StripLayout.columnWidth(fraction: 0.3, isFullWidth: true, areaWidth: 1000, gap: 10), 1000)
        XCTAssertEqual(StripLayout.columnWidth(fraction: 0.01, isFullWidth: false, areaWidth: 1000, gap: 10), 100, "minimum width")
    }

    func testOffsetsAndTotal() {
        let r = StripLayout.compute(columns: specs([0.5, 0.5, 0.5]), focusedIndex: 0, currentScroll: 0,
                                    areaWidth: 1000, gap: 10, centerMode: .never, centerRequested: false)
        XCTAssertEqual(r.xs, [0, 505, 1010])
        XCTAssertEqual(r.widths, [495, 495, 495])
        XCTAssertEqual(r.total, 1505)
    }

    func testNeverModeScrollsJustEnoughToShowFocused() {
        let cols = specs([0.5, 0.5, 0.5, 0.5])
        var r = StripLayout.compute(columns: cols, focusedIndex: 2, currentScroll: 0, areaWidth: 1000, gap: 10,
                                    centerMode: .never, centerRequested: false)
        // Column 2 spans 1010…1505 → viewport must end at 1505.
        XCTAssertEqual(r.scroll, 505)
        XCTAssertGreaterThanOrEqual(r.xs[2], r.scroll)
        XCTAssertLessThanOrEqual(r.xs[2] + r.widths[2], r.scroll + 1000)

        // Moving back left only scrolls when the column leaves the viewport.
        r = StripLayout.compute(columns: cols, focusedIndex: 1, currentScroll: 505, areaWidth: 1000, gap: 10,
                                centerMode: .never, centerRequested: false)
        XCTAssertEqual(r.scroll, 505)
        r = StripLayout.compute(columns: cols, focusedIndex: 0, currentScroll: 505, areaWidth: 1000, gap: 10,
                                centerMode: .never, centerRequested: false)
        XCTAssertEqual(r.scroll, 0)
    }

    func testNeverModeClampsScroll() {
        let r = StripLayout.compute(columns: specs([0.5, 0.5]), focusedIndex: 1, currentScroll: 9999,
                                    areaWidth: 1000, gap: 10, centerMode: .never, centerRequested: false)
        XCTAssertEqual(r.scroll, 0, "strip narrower than the screen never scrolls")
        let r2 = StripLayout.compute(columns: specs([0.5, 0.5, 0.5]), focusedIndex: 0, currentScroll: -300,
                                     areaWidth: 1000, gap: 10, centerMode: .never, centerRequested: false)
        XCTAssertEqual(r2.scroll, 0)
    }

    func testAlwaysModeCentres() {
        let r = StripLayout.compute(columns: specs([0.5, 0.5, 0.5]), focusedIndex: 1, currentScroll: 0,
                                    areaWidth: 1000, gap: 10, centerMode: .always, centerRequested: false)
        let center = r.xs[1] + r.widths[1] / 2
        XCTAssertEqual(center - r.scroll, 500, accuracy: 0.5)
    }

    func testOnOverflowCentresOnlyWhenOverflowing() {
        let fits = StripLayout.compute(columns: specs([0.33, 0.33]), focusedIndex: 1, currentScroll: 0,
                                       areaWidth: 1000, gap: 10, centerMode: .onOverflow, centerRequested: false)
        XCTAssertEqual(fits.scroll, 0)
        let overflow = StripLayout.compute(columns: specs([0.5, 0.5, 0.5]), focusedIndex: 1, currentScroll: 0,
                                           areaWidth: 1000, gap: 10, centerMode: .onOverflow, centerRequested: false)
        XCTAssertEqual(overflow.xs[1] + overflow.widths[1] / 2 - overflow.scroll, 500, accuracy: 0.5)
    }

    func testOneShotCentreRequest() {
        let r = StripLayout.compute(columns: specs([0.5, 0.5, 0.5]), focusedIndex: 1, currentScroll: 0,
                                    areaWidth: 1000, gap: 10, centerMode: .never, centerRequested: true)
        // Centred then clamped into the valid range (0…505).
        let expected = min(max(505 + 495 / 2 - 500, 0), 505)
        XCTAssertEqual(r.scroll, CGFloat(expected), accuracy: 0.5)
    }

    func testFullWidthColumnFillsViewport() {
        let cols = [Spec(fraction: 0.5, isFullWidth: false), Spec(fraction: 0.5, isFullWidth: true), Spec(fraction: 0.5, isFullWidth: false)]
        let r = StripLayout.compute(columns: cols, focusedIndex: 1, currentScroll: 0, areaWidth: 1000, gap: 10,
                                    centerMode: .never, centerRequested: false)
        XCTAssertEqual(r.widths[1], 1000)
        XCTAssertEqual(r.scroll, r.xs[1])
    }

    // MARK: Neighbours (no reserved peek)

    /// Visible width of column `i` inside the viewport.
    private func visibleWidth(_ r: StripLayout.Result, _ i: Int, area: CGFloat) -> CGFloat {
        max(0, min(r.xs[i] + r.widths[i], r.scroll + area) - max(r.xs[i], r.scroll))
    }

    func testTwoColumnsThatFillTheScreenStayFullyVisibleWithAThirdBeyond() {
        // Presets 2/3 + 1/3 fill the screen exactly; a third column must not steal any of it.
        let cols = specs([2.0 / 3.0, 1.0 / 3.0, 0.5])
        for fi in [0, 1] {
            let r = StripLayout.compute(columns: cols, focusedIndex: fi, currentScroll: 0, areaWidth: 1000,
                                        gap: 10, centerMode: .never, centerRequested: false)
            XCTAssertEqual(r.scroll, 0, "focused \(fi)")
            XCTAssertEqual(visibleWidth(r, 0, area: 1000), r.widths[0], accuracy: 0.5, "2/3 fully visible (focused \(fi))")
            XCTAssertEqual(visibleWidth(r, 1, area: 1000), r.widths[1], accuracy: 0.5, "1/3 fully visible (focused \(fi))")
            XCTAssertEqual(visibleWidth(r, 2, area: 1000), 0, accuracy: 0.5, "third column off screen (focused \(fi))")
        }
    }

    func testLeftoverSpaceShowsTheNextColumn() {
        // Presets 1/3 + 1/3 leave a third of the screen free, where the third column starts.
        let r = StripLayout.compute(columns: specs([1.0 / 3.0, 1.0 / 3.0, 0.5]), focusedIndex: 1, currentScroll: 0,
                                    areaWidth: 1000, gap: 10, centerMode: .never, centerRequested: false)
        XCTAssertEqual(r.scroll, 0)
        XCTAssertEqual(r.widths[2], 495, "the third column keeps its own width; nothing is capped")
        XCTAssertGreaterThan(visibleWidth(r, 2, area: 1000), 50)
    }

    func testFocusingAColumnScrollsOnlyAsFarAsNeeded() {
        let cols = specs([2.0 / 3.0, 1.0 / 3.0, 0.5])
        let r = StripLayout.compute(columns: cols, focusedIndex: 2, currentScroll: 0, areaWidth: 1000,
                                    gap: 10, centerMode: .never, centerRequested: false)
        XCTAssertEqual(r.scroll, r.xs[2] + r.widths[2] - 1000, accuracy: 0.5, "flush right, no extra margin")
        XCTAssertEqual(r.widths, [663, 327, 495], "preset widths are kept, not capped")
    }

    func testEndsOfStripStayFlush() {
        let cols = specs([1.0, 1.0, 1.0])
        let first = StripLayout.compute(columns: cols, focusedIndex: 0, currentScroll: 0, areaWidth: 1000, gap: 10,
                                        centerMode: .never, centerRequested: false)
        XCTAssertEqual(first.scroll, 0)
        let last = StripLayout.compute(columns: cols, focusedIndex: 2, currentScroll: 0, areaWidth: 1000, gap: 10,
                                       centerMode: .never, centerRequested: false)
        XCTAssertEqual(last.scroll, last.total - 1000, accuracy: 0.5)
    }

    // MARK: Windows that keep their own width

    func testNextColumnStartsWhereAWiderWindowEnds() {
        // The middle window would not shrink to 495 and kept 700.
        var cols = specs([0.5, 0.5, 0.5])
        cols[1].overrides = [.init(requested: 495, actual: 700)]
        let r = StripLayout.compute(columns: cols, focusedIndex: 0, currentScroll: 0,
                                    areaWidth: 1000, gap: 10, centerMode: .never, centerRequested: false)
        XCTAssertEqual(r.requested, [495, 495, 495])
        XCTAssertEqual(r.widths, [495, 700, 495])
        XCTAssertEqual(r.xs, [0, 505, 1215])
        XCTAssertEqual(r.total, 1710)
    }

    func testLastColumnFlushRightBesideAWiderWindow() {
        // Focusing the last column scrolls far enough that the wide window ends
        // one gap before it, instead of sitting underneath it.
        var cols = specs([0.5, 0.5])
        cols[0].overrides = [.init(requested: 495, actual: 700)]
        let r = StripLayout.compute(columns: cols, focusedIndex: 1, currentScroll: 0,
                                    areaWidth: 1000, gap: 10, centerMode: .never, centerRequested: false)
        let firstEnd = r.xs[0] + r.widths[0] - r.scroll
        let lastStart = r.xs[1] - r.scroll
        XCTAssertEqual(lastStart - firstEnd, 10)
        XCTAssertEqual(lastStart + r.widths[1], 1000, "last column flush with the right edge")
    }

    func testOverrideForAnotherWidthIsIgnored() {
        // Learned at 495; after switching the column to a 0.75 preset it asks for a
        // new width, and the app gets to try that one.
        var cols = specs([0.75])
        cols[0].overrides = [.init(requested: 495, actual: 700)]
        let r = StripLayout.compute(columns: cols, focusedIndex: 0, currentScroll: 0,
                                    areaWidth: 1000, gap: 10, centerMode: .never, centerRequested: false)
        XCTAssertEqual(r.widths, [748])
    }

    func testWiderWindowCanMakeTheStripOverflow() {
        // Two halves fit, but one keeps 700: the strip now overflows and scrolls.
        var cols = specs([0.5, 0.5])
        cols[0].overrides = [.init(requested: 495, actual: 700)]
        let r = StripLayout.compute(columns: cols, focusedIndex: 1, currentScroll: 0,
                                    areaWidth: 1000, gap: 10, centerMode: .never, centerRequested: false)
        XCTAssertEqual(r.total, 1205)
        XCTAssertEqual(r.scroll, 205)
    }

    func testEmptyStrip() {
        let r = StripLayout.compute(columns: [], focusedIndex: 0, currentScroll: 123, areaWidth: 1000, gap: 10,
                                    centerMode: .always, centerRequested: true)
        XCTAssertEqual(r.scroll, 0)
        XCTAssertTrue(r.xs.isEmpty)
    }

    func testFocusedIndexOutOfRangeDoesNotCrash() {
        let r = StripLayout.compute(columns: specs([0.5]), focusedIndex: 5, currentScroll: 0, areaWidth: 1000, gap: 10,
                                    centerMode: .never, centerRequested: false)
        XCTAssertEqual(r.scroll, 0)
    }

    // MARK: Placement

    let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
    var area: CGRect { screen.insetBy(dx: 10, dy: 10) }

    func testFullyVisibleColumnIsPlaced() {
        let rect = CGRect(x: 10, y: 10, width: 485, height: 780)
        XCTAssertEqual(StripLayout.placement(of: rect, area: area, screenFrame: screen, otherScreens: []), .place)
    }

    func testPartlyVisibleColumnIsPlacedOnSingleDisplay() {
        let left = CGRect(x: -300, y: 10, width: 485, height: 780)
        let right = CGRect(x: 800, y: 10, width: 485, height: 780)
        XCTAssertEqual(StripLayout.placement(of: left, area: area, screenFrame: screen, otherScreens: []), .place)
        XCTAssertEqual(StripLayout.placement(of: right, area: area, screenFrame: screen, otherScreens: []), .place)
    }

    func testPartlyVisibleColumnIsParkedWhenItWouldSpillOntoNeighbour() {
        let neighbour = CGRect(x: 1000, y: 0, width: 1200, height: 800)
        let right = CGRect(x: 800, y: 10, width: 485, height: 780)
        XCTAssertEqual(StripLayout.placement(of: right, area: area, screenFrame: screen, otherScreens: [neighbour]), .park(.right))
        // The left side has no neighbour, so a left column still stays.
        let left = CGRect(x: -300, y: 10, width: 485, height: 780)
        XCTAssertEqual(StripLayout.placement(of: left, area: area, screenFrame: screen, otherScreens: [neighbour]), .place)
    }

    /// Placements of three columns whose middle one is focused and full width, on a
    /// 1920×1080 display with no neighbours.
    private func placementsAroundFullWidth(overrides: [StripLayout.WidthOverride]) -> [StripLayout.Placement] {
        let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let area = display.insetBy(dx: 10, dy: 10)
        var cols = specs([0.5, 0.5, 0.5])
        cols[1].isFullWidth = true
        cols[1].overrides = overrides
        let r = StripLayout.compute(columns: cols, focusedIndex: 1, currentScroll: 955,
                                    areaWidth: area.width, gap: 10, centerMode: .never, centerRequested: false)
        return cols.indices.map { i in
            let rect = CGRect(x: area.minX + r.xs[i] - r.scroll, y: area.minY, width: r.widths[i], height: area.height)
            return StripLayout.placement(of: rect, area: area, screenFrame: display, otherScreens: [])
        }
    }

    func testFullWidthColumnLeavesNoRoomForNeighbours() {
        XCTAssertEqual(placementsAroundFullWidth(overrides: []), [.park(.left), .place, .park(.right)])
    }

    func testNeighbourShowsBesideFullWidthColumnThatStaysNarrower() {
        // Screen Sharing keeps the remote screen's shape: 1738 wide when asked for 1900.
        XCTAssertEqual(placementsAroundFullWidth(overrides: [.init(requested: 1900, actual: 1738)]),
                       [.park(.left), .place, .place])
    }

    // MARK: Hanging over a neighbouring display

    /// A 1920×1080 display with a taller one on its left, as in the report that led to this.
    private let display = CGRect(x: 2560, y: 0, width: 1920, height: 1080)
    private let tallLeft = CGRect(x: 0, y: 0, width: 2560, height: 1440)

    /// A column 1738 wide of which `visible` points show at the display's left edge.
    private func leftColumn(visible: CGFloat) -> CGRect {
        CGRect(x: display.minX + visible - 1738, y: 40, width: 1738, height: 1030)
    }

    private func placement(visible: CGFloat, separateSpaces: Bool = true, canPin: Bool) -> StripLayout.Placement {
        let rect = leftColumn(visible: visible)
        let offLimits = StripLayout.offLimits(for: [rect], screenFrame: display, otherScreens: [tallLeft],
                                              separateSpaces: separateSpaces, canPin: canPin)
        return StripLayout.placement(of: rect, area: display.insetBy(dx: 10, dy: 10), screenFrame: display,
                                     otherScreens: offLimits)
    }

    func testColumnMostlyOnItsOwnDisplayMayHangOverTheNextOne() {
        XCTAssertNil(StripLayout.displayHolding(mostOf: leftColumn(visible: 955), screenFrame: display, otherScreens: [tallLeft]))
        XCTAssertEqual(placement(visible: 955, canPin: false), .place)
    }

    func testColumnMostlyOverTheNextDisplayIsPlacedOnlyIfItCanBePinned() {
        XCTAssertEqual(StripLayout.displayHolding(mostOf: leftColumn(visible: 573), screenFrame: display, otherScreens: [tallLeft]),
                       tallLeft)
        XCTAssertEqual(placement(visible: 573, canPin: true), .place)
        XCTAssertEqual(placement(visible: 573, canPin: false), .park(.left))
    }

    func testColumnStaysOffTheNextDisplayWhenDisplaysShareSpaces() {
        XCTAssertEqual(placement(visible: 955, separateSpaces: false, canPin: true), .park(.left))
    }

    func testColumnWithNothingToShowIsParkedEvenIfItCanBePinned() {
        XCTAssertEqual(placement(visible: -20, canPin: true), .park(.left))
    }

    func testAlmostHalfOverTheNextDisplayCountsAsMost() {
        // 869 is half: a window a few points wider than its column would change hands.
        XCTAssertNotNil(StripLayout.displayHolding(mostOf: leftColumn(visible: 875), screenFrame: display, otherScreens: [tallLeft]))
    }

    func testPinnedWindowFitsTheHeightOfTheDisplayItHangsOver() {
        let frame = CGRect(x: 2160, y: 40, width: 1265, height: 1328)
        let shorter = CGRect(x: 2560, y: 30, width: 1920, height: 1050)
        XCTAssertEqual(StripLayout.pinnedFrame(for: frame, over: shorter), CGRect(x: 2160, y: 40, width: 1265, height: 1040))
        let taller = CGRect(x: 0, y: 30, width: 2560, height: 1410)
        XCTAssertEqual(StripLayout.pinnedFrame(for: leftColumn(visible: 573), over: taller), leftColumn(visible: 573))
    }

    func testOffscreenColumnsAreParkedOnTheirSide() {
        let farLeft = CGRect(x: -2000, y: 10, width: 485, height: 780)
        let farRight = CGRect(x: 3000, y: 10, width: 485, height: 780)
        XCTAssertEqual(StripLayout.placement(of: farLeft, area: area, screenFrame: screen, otherScreens: []), .park(.left))
        XCTAssertEqual(StripLayout.placement(of: farRight, area: area, screenFrame: screen, otherScreens: []), .park(.right))
    }

    func testParkedWindowKeepsItsColumnSizeWithOnlyThePeekShowing() {
        // 1000: a window that kept more than its column asked for; the column carries that width.
        for width in [485, 1000] as [CGFloat] {
            let column = CGRect(x: -3000, y: 10, width: width, height: 780)
            let left = StripLayout.parkedFrame(for: column, side: .left, screenFrame: screen, otherScreens: [])
            XCTAssertEqual(left, CGRect(x: screen.minX + StripLayout.peek - width, y: 10, width: width, height: 780))
            let right = StripLayout.parkedFrame(for: column, side: .right, screenFrame: screen, otherScreens: [])
            XCTAssertEqual(right, CGRect(x: screen.maxX - StripLayout.peek, y: 10, width: width, height: 780))
        }
    }

    func testParkingAvoidsNeighbouringDisplays() {
        let column = CGRect(x: -2000, y: 10, width: 485, height: 780)
        // Shorter than this screen, so there is room under its bottom corners.
        let leftDisplay = CGRect(x: -1200, y: 0, width: 1200, height: 600)
        let rightDisplay = CGRect(x: 1000, y: 0, width: 1200, height: 600)
        let otherEdge = StripLayout.parkedFrame(for: column, side: .left, screenFrame: screen, otherScreens: [leftDisplay])
        XCTAssertEqual(otherEdge.minX, screen.maxX - StripLayout.peek)
        let tucked = StripLayout.parkedFrame(for: column, side: .left, screenFrame: screen,
                                             otherScreens: [leftDisplay, rightDisplay])
        XCTAssertEqual(tucked.origin, CGPoint(x: screen.maxX - 1, y: screen.maxY - 1))
    }

    // MARK: Stacks

    func testStackHeightsFillColumn() {
        for weights: [CGFloat] in [[1], [1, 1], [1, 1, 1], [2, 1], [1.25, 0.8, 1], [0, 5]] {
            let heights = StripLayout.stackHeights(weights: weights, height: 781, gap: 10)
            XCTAssertEqual(heights.count, weights.count)
            XCTAssertEqual(heights.reduce(0, +) + 10 * CGFloat(weights.count - 1), 781, accuracy: 0.001)
            XCTAssertTrue(heights.allSatisfy { $0 > 0 })
        }
    }

    func testStackHeightsRespectWeights() {
        let heights = StripLayout.stackHeights(weights: [2, 1], height: 610, gap: 10)
        XCTAssertEqual(heights, [400, 200])
    }

    func testStackHeightsEmpty() {
        XCTAssertEqual(StripLayout.stackHeights(weights: [], height: 500, gap: 10), [])
    }

    // MARK: Cycle width

    func testCycleWidthProgression() {
        let presets: [CGFloat] = [0.33, 0.5, 0.66, 1.0]
        var w: CGFloat = 0.5
        var seen: [CGFloat] = []
        for _ in 0..<4 {
            w = StripLayout.nextWidth(current: w, isFullWidth: false, presets: presets)!
            seen.append(w)
        }
        XCTAssertEqual(seen, [0.66, 1.0, 0.33, 0.5])
    }

    func testCycleWidthFromFullWidthWraps() {
        XCTAssertEqual(StripLayout.nextWidth(current: 0.5, isFullWidth: true, presets: [0.33, 0.5, 1.0]), 0.33)
    }

    func testCycleWidthUnsortedAndInvalidPresets() {
        XCTAssertEqual(StripLayout.nextWidth(current: 0.4, isFullWidth: false, presets: [1.0, 0.5, -1, 3]), 0.5)
        XCTAssertNil(StripLayout.nextWidth(current: 0.4, isFullWidth: false, presets: [0, 2]))
    }
}
