import XCTest
@testable import KeyboardGuru

final class LooseWindowsTests: XCTestCase {
    private let on: CGDirectDisplayID = 1, off: CGDirectDisplayID = 2

    func testWindowOnADisplayThatIsOffIsLeftAlone() {
        var loose = LooseWindows()
        XCTAssertEqual(loose.check(7, on: off, off: [off], waiting: false), .leave)
        XCTAssertTrue(loose.contains(7))
    }

    func testNewWindowOnADisplayThatIsOnOpens() {
        var loose = LooseWindows()
        XCTAssertEqual(loose.check(7, on: on, off: [off], waiting: true), .open)
        XCTAssertFalse(loose.contains(7))
    }

    func testWindowDraggedOverJoinsOnceDropped() {
        var loose = LooseWindows()
        _ = loose.check(7, on: off, off: [off], waiting: false)
        XCTAssertEqual(loose.check(7, on: on, off: [off], waiting: true), .leave, "still being dragged")
        XCTAssertEqual(loose.check(7, on: on, off: [off], waiting: false), .join)
        XCTAssertFalse(loose.contains(7))
    }

    func testWindowJoinsWhenItsDisplayIsSwitchedOn() {
        var loose = LooseWindows()
        _ = loose.check(7, on: off, off: [off], waiting: false)
        XCTAssertEqual(loose.check(7, on: off, off: [], waiting: false), .join)
    }

    func testWindowOfADisplayThatDroppedOutStaysLoose() {
        var loose = LooseWindows()
        _ = loose.check(7, on: off, off: [off], waiting: false)
        XCTAssertEqual(loose.check(7, on: on, off: [], waiting: true), .leave, "macOS moved it for now")
        XCTAssertEqual(loose.check(7, on: off, off: [off], waiting: false), .leave, "the display is back")
    }

    func testKeepOnlyForgetsClosedWindows() {
        var loose = LooseWindows()
        loose.insert(7, on: off)
        loose.insert(8, on: off)
        loose.keepOnly([8])
        XCTAssertEqual(loose.ids, [8])
    }
}
