import XCTest
@testable import KeyboardGuru

final class HintPlacementTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
    private let label = CGSize(width: 22, height: 16)

    private func item(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> HintPlacement.Item {
        .init(target: CGRect(x: x, y: y, width: w, height: h), labelSize: label)
    }

    func testPlacesLabelLeftOfElementWhenFree() {
        let rects = HintPlacement.place([item(100, 100, 24, 24)], in: screen)
        XCTAssertEqual(rects[0].maxX, 100 - HintPlacement.gap)
        XCTAssertEqual(rects[0].midY, 112)
    }

    func testLabelNeverCoversItsOwnElementWhenThereIsRoom() {
        let items = [item(100, 100, 24, 24), item(126, 100, 24, 24), item(152, 100, 24, 24)]
        let rects = HintPlacement.place(items, in: screen)
        for (i, r) in rects.enumerated() {
            for it in items { XCTAssertFalse(r.intersects(it.target), "label \(i) covers a target") }
            for (j, other) in rects.enumerated() where j != i { XCTAssertFalse(r.intersects(other)) }
        }
    }

    func testAdjacentElementsPushLabelAbove() {
        // Second button sits right after the first, so its left side is taken by the first button.
        let rects = HintPlacement.place([item(100, 100, 24, 24), item(126, 100, 24, 24)], in: screen)
        XCTAssertEqual(rects[1].maxY, 100 - HintPlacement.gap)
        XCTAssertEqual(rects[1].minX, 126)
    }

    func testMenuBarItemsGoBelowWhenTopEdgeIsTaken() {
        let rects = HintPlacement.place([item(0, 0, 40, 24), item(40, 0, 50, 24)], in: screen)
        XCTAssertEqual(rects[0].minY, 24 + HintPlacement.gap)
        XCTAssertEqual(rects[1].minY, 24 + HintPlacement.gap)
    }

    func testContainerDoesNotBlockLabelOfElementInsideIt() {
        let row = item(50, 50, 400, 100)
        let button = item(200, 80, 24, 24)
        let rects = HintPlacement.place([row, button], in: screen)
        XCTAssertEqual(rects[1].maxX, 200 - HintPlacement.gap)
    }

    func testFallsBackInsideElementWhenSurrounded() {
        let items = [item(0, 0, 1000, 800)] // fills the screen: no room outside
        let rects = HintPlacement.place(items, in: screen)
        XCTAssertEqual(rects[0].origin, CGPoint(x: 0, y: 392))
    }
}

extension HintPlacementTests {
    func testCrowdedElementPrefersCoveringNeighboursOverItself() {
        // Middle item of a tight menu-bar-like row, with more targets below: every outside spot
        // touches something, but the label must still stay off its own element.
        let items = [item(0, 0, 40, 24), item(40, 0, 40, 24), item(80, 0, 40, 24),
                     item(0, 25, 200, 20)]
        let rects = HintPlacement.place(items, in: screen)
        XCTAssertFalse(rects[1].intersects(items[1].target))
    }
}
