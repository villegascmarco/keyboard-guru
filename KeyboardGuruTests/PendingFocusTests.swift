import CoreGraphics
import XCTest
@testable import KeyboardGuru

final class PendingFocusTests: XCTestCase {
    private let old: CGWindowID = 1
    private let new: CGWindowID = 2
    private let start = Date(timeIntervalSinceReferenceDate: 1000)

    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    func testNothingIsStaleWithoutARequest() {
        var focus = PendingFocus()
        XCTAssertFalse(focus.isStale(old, at: start))
        XCTAssertEqual(focus.focused(reported: old, at: start), old)
    }

    func testReportsOfThePreviousWindowAreStaleUntilTheTargetIsReported() {
        var focus = PendingFocus()
        focus.request(new, at: start)
        // The app being left is still frontmost for a moment.
        XCTAssertTrue(focus.isStale(old, at: at(0.03)))
        XCTAssertTrue(focus.isStale(nil, at: at(0.04)))
        XCTAssertFalse(focus.isStale(new, at: at(0.05)), "the requested window is a real report")
        XCTAssertNil(focus.target, "the request ends once it lands")
        XCTAssertFalse(focus.isStale(old, at: at(0.2)), "after that, the user moving focus counts again")
    }

    func testTheRequestedWindowCountsAsFocusedWhilePending() {
        var focus = PendingFocus()
        focus.request(new, at: start)
        XCTAssertEqual(focus.focused(reported: old, at: at(0.03)), new)
        XCTAssertEqual(focus.focused(reported: nil, at: at(0.03)), new)
    }

    func testARequestTheAppNeverHonoursTimesOut() {
        var focus = PendingFocus()
        focus.request(new, at: start)
        let late = at(PendingFocus.timeout + 0.01)
        XCTAssertEqual(focus.focused(reported: old, at: late), old)
        XCTAssertFalse(focus.isStale(old, at: late))
        XCTAssertNil(focus.target)
    }

    func testANewRequestReplacesThePendingOne() {
        var focus = PendingFocus()
        focus.request(new, at: start)
        let third: CGWindowID = 3
        focus.request(third, at: at(0.1))
        XCTAssertTrue(focus.isStale(new, at: at(0.12)), "the first target is now the old window")
        XCTAssertEqual(focus.focused(reported: new, at: at(0.12)), third)
        // The timeout counts from the latest request.
        XCTAssertTrue(focus.isStale(old, at: at(0.1 + PendingFocus.timeout - 0.01)))
    }
}
