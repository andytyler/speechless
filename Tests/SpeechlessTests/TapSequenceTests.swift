import XCTest
@testable import Speechless

final class TapSequenceTests: XCTestCase {
    private func lock() -> TapSequence {
        var s = TapSequence()
        XCTAssertEqual(s.down(at: 0), .none)
        XCTAssertEqual(s.up(at: 0.08), .none)
        XCTAssertEqual(s.down(at: 0.19), .none)
        XCTAssertFalse(s.locked)
        XCTAssertEqual(s.up(at: 0.27), .startLocked)
        XCTAssertTrue(s.locked)
        return s
    }

    func testDoubleTapStartsAndNextTapEndsOnRelease() {
        var s = lock()
        XCTAssertEqual(s.up(at: 0.28), .none)
        XCTAssertEqual(s.down(at: 1), .none)
        XCTAssertTrue(s.locked)
        XCTAssertEqual(s.up(at: 1.1), .endLocked)
        XCTAssertFalse(s.locked)
        XCTAssertEqual(s.up(at: 1.11), .none)
        XCTAssertEqual(s.down(at: 1.2), .none)
        XCTAssertEqual(s.up(at: 1.3), .none)
    }

    func testWindowRunsFromFirstReleaseToSecondPress() {
        var s = TapSequence()
        XCTAssertEqual(s.down(at: 0), .none)
        XCTAssertEqual(s.up(at: 0.15), .none)
        XCTAssertEqual(s.down(at: 0.551), .none)
        XCTAssertEqual(s.up(at: 0.65), .none)
        XCTAssertEqual(s.down(at: 1.05), .none)
        XCTAssertEqual(s.up(at: 1.2), .startLocked)
    }

    func testHoldWinsEvenAfterFirstTap() {
        for afterTap in [false, true] {
            var s = TapSequence()
            if afterTap {
                XCTAssertEqual(s.down(at: 0), .none)
                XCTAssertEqual(s.up(at: 0.08), .none)
            }
            XCTAssertEqual(s.down(at: 0.2), .none)
            XCTAssertEqual(s.dwell(), .startHeld)
            XCTAssertEqual(s.dwell(), .none)
            XCTAssertEqual(s.down(at: 0.5), .none)
            XCTAssertEqual(s.up(at: 1), .endHeld)
            XCTAssertEqual(s.up(at: 1.05), .none)
            XCTAssertFalse(s.locked)
        }
    }

    func testInterruptionClearsPendingTapsAndCancelsHoldOnlyOnce() {
        var s = TapSequence()
        XCTAssertEqual(s.down(at: 0), .none)
        XCTAssertEqual(s.up(at: 0.04), .none)
        XCTAssertEqual(s.interrupt(), .none)
        XCTAssertEqual(s.down(at: 0.1), .none)
        XCTAssertEqual(s.up(at: 0.14), .none)
        XCTAssertEqual(s.down(at: 0.2), .none)
        XCTAssertEqual(s.interrupt(), .none)
        XCTAssertEqual(s.up(at: 0.24), .none)
        XCTAssertEqual(s.dwell(), .none)
        XCTAssertEqual(s.down(at: 0.3), .none)
        XCTAssertEqual(s.dwell(), .startHeld)
        XCTAssertEqual(s.interrupt(), .cancelHeld)
        XCTAssertEqual(s.interrupt(), .none)
        XCTAssertEqual(s.up(at: 1), .none)
    }

    func testLockedSurvivesTypingChordsAndLongPress() {
        var s = lock()
        XCTAssertEqual(s.interrupt(), .none)
        XCTAssertEqual(s.down(at: 1), .none)
        XCTAssertEqual(s.interrupt(), .none)
        XCTAssertEqual(s.up(at: 1.1), .none)
        XCTAssertEqual(s.down(at: 2), .none)
        XCTAssertEqual(s.dwell(), .none)
        XCTAssertEqual(s.up(at: 3), .none)
        XCTAssertTrue(s.locked)
        XCTAssertEqual(s.down(at: 4), .none)
        XCTAssertEqual(s.up(at: 4.1), .endLocked)
    }

    func testResetForgetsActiveAndPendingGestures() {
        var s = lock()
        s.reset()
        XCTAssertFalse(s.locked)
        XCTAssertEqual(s.down(at: 0.3), .none)
        XCTAssertEqual(s.up(at: 0.34), .none)
        s.reset()
        XCTAssertEqual(s.down(at: 0.4), .none)
        XCTAssertEqual(s.up(at: 0.45), .none)
        XCTAssertEqual(s.down(at: 0.5), .none)
        XCTAssertEqual(s.dwell(), .startHeld)
        s.reset()
        XCTAssertEqual(s.up(at: 1), .none)
    }
}
