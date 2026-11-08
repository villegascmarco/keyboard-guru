import XCTest
@testable import KeyboardGuru

final class HintControllerTests: XCTestCase {
    func testToggleStartsWhenIdle() {
        XCTAssertEqual(HintController.toggleDecision(hasOverlay: false, isScanning: false), .start)
    }

    func testToggleWhileScanningKeepsWaiting() {
        // The loading overlay is already up while scanning; a second press must not cancel.
        XCTAssertEqual(HintController.toggleDecision(hasOverlay: true, isScanning: true), .keepWaiting)
        XCTAssertEqual(HintController.toggleDecision(hasOverlay: false, isScanning: true), .keepWaiting)
    }

    func testToggleDismissesShownHints() {
        XCTAssertEqual(HintController.toggleDecision(hasOverlay: true, isScanning: false), .cancel)
    }
}
