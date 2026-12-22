import AppKit
import XCTest
@testable import Speechless

final class TrackpadHapticsTests: XCTestCase {
    private typealias Pattern = NSHapticFeedbackManager.FeedbackPattern

    @MainActor
    func testIdleAndEarlyFinishStaySilent() {
        var taps: [Pattern] = []
        let haptics = TrackpadHaptics { taps.append($0) }
        haptics.ready()
        haptics.finish()
        haptics.begin()
        haptics.finish()
        haptics.ready()
        XCTAssertTrue(taps.isEmpty)
    }

    @MainActor
    func testOneReadyAndFinishPerCapture() {
        var taps: [Pattern] = []
        let haptics = TrackpadHaptics { taps.append($0) }
        for _ in 0..<2 {
            haptics.begin()
            haptics.ready()
            haptics.ready()
            haptics.finish()
            haptics.finish()
        }
        XCTAssertEqual(taps, [.generic, .alignment, .generic, .alignment])
    }

    @MainActor
    func testDisabledStaysSilent() async throws {
        var taps: [Pattern] = []
        let haptics = TrackpadHaptics(enabled: false) { taps.append($0) }
        haptics.begin()
        haptics.ready()
        haptics.finish()
        haptics.cancelled()
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertTrue(taps.isEmpty)
    }

    @MainActor
    func testCancellationDuringRefinementAddsTwoSeparateTaps() async throws {
        var taps: [Pattern] = []
        let haptics = TrackpadHaptics { taps.append($0) }
        haptics.begin()
        haptics.ready()
        haptics.finish()
        haptics.cancelled()
        XCTAssertEqual(taps, [.generic, .alignment, .alignment])
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(taps, [.generic, .alignment, .alignment, .alignment])
    }

    @MainActor
    func testResetDisableAndNewCaptureEachSuppressPendingTap() async throws {
        let interruptions: [(TrackpadHaptics) -> Void] = [
            { $0.reset() }, { $0.enabled = false }, { $0.begin() }
        ]
        for interrupt in interruptions {
            var taps: [Pattern] = []
            let haptics = TrackpadHaptics { taps.append($0) }
            haptics.begin()
            haptics.cancelled()
            interrupt(haptics)
            try await Task.sleep(for: .milliseconds(180))
            XCTAssertEqual(taps, [.alignment])
        }
    }
}
