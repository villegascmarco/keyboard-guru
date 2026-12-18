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

    func testWindowShownOnAnotherDisplayIsCorrectedEvenAtItsTarget() {
        var snap = SnapBack()
        for _ in 1...SnapBack.maxAttempts {
            XCTAssertEqual(snap.check(actual: target, target: target, misplaced: true), .correct)
            XCTAssertEqual(snap.check(actual: target, target: target), .settled, "a success starts the count again")
        }
        XCTAssertEqual(snap.check(actual: target, target: target, misplaced: true), .correct)
        XCTAssertEqual(snap.check(actual: target, target: target, misplaced: true), .accept, "correcting it changed nothing")
    }

    // MARK: - Dropped on another display

    private let displays: [SnapBack.Display] = [
        .init(id: 1, frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080)),
        .init(id: 2, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080)),
        .init(id: 3, frame: CGRect(x: 1920, y: 0, width: 1920, height: 1080)),
    ]

    func testWindowMostlyOnAnotherDisplayHandsOver() {
        let dropped = CGRect(x: 1700, y: 100, width: 800, height: 600) // 220 pt on 2, 580 on 3
        XCTAssertEqual(SnapBack.handoverDisplay(for: dropped, current: 2, displays: displays), 3)
    }

    func testWindowMostlyOnItsOwnDisplayStays() {
        let dragged = CGRect(x: 1400, y: 100, width: 800, height: 600) // 520 on 2, 280 on 3
        XCTAssertNil(SnapBack.handoverDisplay(for: dragged, current: 2, displays: displays))
    }

    func testWindowOffAllDisplaysStays() {
        let lost = CGRect(x: 9000, y: 9000, width: 800, height: 600)
        XCTAssertNil(SnapBack.handoverDisplay(for: lost, current: 2, displays: displays))
    }
}
