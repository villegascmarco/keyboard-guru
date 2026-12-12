import CoreGraphics
import XCTest
@testable import KeyboardGuru

final class SnapBackTests: XCTestCase {
    private let target = CGRect(x: 100, y: 50, width: 600, height: 800)

    private func moved(by dx: CGFloat) -> CGRect { target.offsetBy(dx: dx, dy: 0) }

    func testWindowAtItsTargetIsSettled() {
        var snap = SnapBack()
        XCTAssertEqual(snap.check(actual: target, target: target), .settled)
    }

    func testSmallDifferencesCountAsSettled() {
        var snap = SnapBack()
        let nearly = CGRect(x: 102, y: 49, width: 603, height: 797)
        XCTAssertEqual(snap.check(actual: nearly, target: target), .settled)
    }

    func testMovedWindowIsPutBack() {
        var snap = SnapBack()
        XCTAssertEqual(snap.check(actual: moved(by: 200), target: target), .correct)
    }

    func testIgnoredCorrectionIsAccepted() {
        var snap = SnapBack()
        let insisted = CGRect(x: 100, y: 50, width: 640, height: 800) // e.g. a minimum width
        XCTAssertEqual(snap.check(actual: insisted, target: target), .correct)
        XCTAssertEqual(snap.check(actual: insisted, target: target), .accept)
        XCTAssertEqual(snap.check(actual: insisted, target: target), .settled, "accepted frames are left alone")
    }

    func testGivesUpOnAWindowThatKeepsChanging() {
        var snap = SnapBack()
        for attempt in 1...SnapBack.maxAttempts {
            XCTAssertEqual(snap.check(actual: moved(by: CGFloat(attempt) * 50), target: target), .correct)
        }
        XCTAssertEqual(snap.check(actual: moved(by: 500), target: target), .accept)
    }

    func testMovingAwayFromAnAcceptedFrameIsCorrectedAgain() {
        var snap = SnapBack()
        let insisted = moved(by: 20)
        _ = snap.check(actual: insisted, target: target)
        XCTAssertEqual(snap.check(actual: insisted, target: target), .accept)
        XCTAssertEqual(snap.check(actual: moved(by: 300), target: target), .correct)
    }

    func testReachingTheTargetForgetsTheAcceptedFrame() {
        var snap = SnapBack()
        let insisted = moved(by: 20)
        _ = snap.check(actual: insisted, target: target)
        XCTAssertEqual(snap.check(actual: insisted, target: target), .accept)
        XCTAssertEqual(snap.check(actual: target, target: target), .settled)
        XCTAssertEqual(snap.check(actual: insisted, target: target), .correct)
    }
}
