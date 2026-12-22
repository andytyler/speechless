import ApplicationServices
import Carbon.HIToolbox
import XCTest
@testable import Speechless

final class InstantCaptureTests: XCTestCase {
    private let jpeg = Data(repeating: 1, count: 32)

    func testNoFramesBeforePressAndNoReaderWritesBeforeConfirmation() {
        var times: [UInt64] = []
        var priority: [Bool] = []
        let gate = CaptureOnset(pressedAt: 1) { _, time, early in
            times.append(time)
            priority.append(early)
        }
        XCTAssertFalse(gate.receive(jpeg, timestampUS: 999_999))
        XCTAssertFalse(gate.receive(Data(), timestampUS: 1_000_000))
        XCTAssertFalse(gate.hasFirstFrame)
        XCTAssertTrue(gate.receive(jpeg, timestampUS: 1_000_001))
        XCTAssertTrue(gate.hasFirstFrame)
        XCTAssertFalse(gate.receive(jpeg, timestampUS: 1_000_001))
        XCTAssertFalse(gate.receive(jpeg, timestampUS: 1_000_000))
        let remainder = (1...12).map { 1_000_001 + UInt64($0) * 33_333 }
        for time in remainder.prefix(5) { XCTAssertFalse(gate.receive(jpeg, timestampUS: time)) }
        XCTAssertTrue(times.isEmpty)
        gate.confirm()
        gate.confirm()
        for time in remainder.dropFirst(5) { XCTAssertFalse(gate.receive(jpeg, timestampUS: time)) }
        XCTAssertEqual(times, [1_000_001] + remainder)
        XCTAssertEqual(priority, Array(repeating: true, count: 12) + [false])
    }

    func testColdStartReportsOnlyFirstFrameAfterConfirmation() {
        var received = 0
        let gate = CaptureOnset(pressedAt: 0) { _, _, _ in received += 1 }
        gate.confirm()
        XCTAssertFalse(gate.hasFirstFrame)
        XCTAssertTrue(gate.receive(jpeg, timestampUS: 300_000))
        XCTAssertFalse(gate.receive(jpeg, timestampUS: 333_333))
        gate.discard()
        XCTAssertFalse(gate.hasFirstFrame)
        XCTAssertFalse(gate.receive(jpeg, timestampUS: 366_666))
        XCTAssertEqual(received, 2)
    }

    func testDiscardErasesPendingFramesEvenIfConfirmationArrivesLate() {
        let gate = CaptureOnset(pressedAt: 0) { _, _, _ in XCTFail("Discarded frame reached reader") }
        XCTAssertTrue(gate.receive(jpeg, timestampUS: 10))
        gate.discard()
        XCTAssertFalse(gate.hasFirstFrame)
        gate.confirm()
        XCTAssertFalse(gate.receive(jpeg, timestampUS: 20))
    }

    func testBacklogBoundKeepsTheBeginningInsteadOfReplacingIt() {
        var received: [UInt64] = []
        let gate = CaptureOnset(pressedAt: 0) { _, t, _ in received.append(t) }
        for t in 0..<80 { _ = gate.receive(jpeg, timestampUS: UInt64(t)) }
        gate.confirm()
        XCTAssertEqual(received, (0..<CaptureOnset.limit).map(UInt64.init))
    }

    func testArmBeforeHoldAndRouteOnlyConfirmedFrames() {
        let shortcut = CaptureShortcut()
        var events: [String] = []
        shortcut.onArm = { time in events.append("arm \(time)") }
        shortcut.onStart = { locked in events.append(locked ? "lock" : "hold"); return true }
        shortcut.onDisarm = { events.append("discard") }
        shortcut.onUp = { events.append("finish") }
        shortcut.onCancel = { events.append("cancel") }

        shortcut.route(.arm, at: 10)
        XCTAssertEqual(events, ["arm 10.0"])
        shortcut.route(.cancel, at: 10.04)
        shortcut.route(.release, at: 10.1)
        XCTAssertEqual(events, ["arm 10.0", "discard"])
        events.removeAll()
        shortcut.route(.arm, at: 11)
        shortcut.dispatch(.startHeld)
        shortcut.dispatch(.endHeld)
        shortcut.clearSession()
        XCTAssertEqual(events, ["arm 11.0", "hold", "finish"])
        events.removeAll()
        for time in [12.0, 12.22, 16.0] {
            shortcut.route(.arm, at: time)
            shortcut.route(.release, at: time + 0.07)
        }
        XCTAssertEqual(events, ["arm 12.0", "discard", "arm 12.22", "lock", "finish"])
    }

    func testRejectedHoldEscapeAndSleepAlwaysEndPreparation() throws {
        let shortcut = CaptureShortcut()
        var discards = 0
        shortcut.onDisarm = { discards += 1 }
        shortcut.onStart = { _ in false }
        shortcut.onUp = { XCTFail("Never paste") }
        shortcut.route(.arm, at: 0)
        shortcut.dispatch(.startHeld)
        shortcut.route(.release, at: 1)
        XCTAssertEqual(discards, 1)
        shortcut.route(.arm, at: 2)
        let escape = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Escape), keyDown: true))
        _ = shortcut.handleEscape(.keyDown, escape)
        XCTAssertEqual(discards, 2)
        shortcut.route(.arm, at: 3)
        shortcut.clearSession()
        shortcut.clearSession()
        XCTAssertEqual(discards, 3)
    }
}
