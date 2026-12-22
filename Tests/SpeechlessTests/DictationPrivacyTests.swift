import XCTest
@testable import Speechless

final class DictationPrivacyTests: XCTestCase {
    @MainActor private func activeStudio() -> Studio {
        // Synthetic events only. Do not boot a reader process or open a camera.
        let studio = Studio()
        studio.reader.receive = { [weak studio] in studio?.consume($0) }
        studio.reader.route(.init(event: "ready"))
        studio.reader.route(.init(event: "partial", id: 1, text: "first"))
        studio.reader.route(.init(event: "final", id: 1, text: "first line"))
        studio.reader.route(.init(event: "pending", id: 2, text: "next"))
        return studio
    }

    @MainActor func testFinalizationKeepsWordsUntilHandoffThenDiscardsThem() {
        let studio = activeStudio()
        studio.stop(5)
        studio.reader.route(.init(event: "final", id: 2, text: "next line"))
        XCTAssertEqual(studio.phrases.map(\.text), ["first line", "next line"])
        studio.clear()
        XCTAssertTrue(studio.phrases.isEmpty)
        studio.reader.route(.init(event: "partial", id: 3, text: "late"))
        XCTAssertTrue(studio.phrases.isEmpty, "A stale event must not restore a cleared transcript")
        // A new hold may start before the previous reset was acknowledged.
        studio.clear()
        studio.reader.route(.init(event: "reset"))
        studio.reader.route(.init(event: "pending", id: 4, text: "stale"))
        XCTAssertTrue(studio.phrases.isEmpty)
        studio.reader.route(.init(event: "reset"))
        studio.reader.route(.init(event: "partial", id: 5, text: "new"))
        XCTAssertEqual(studio.phrases.map(\.text), ["new"])
        studio.shutdown()
        XCTAssertTrue(studio.phrases.isEmpty)
    }

    @MainActor func testCancellationAndReaderExitDropDraftsAndFinalsImmediately() {
        let studio = activeStudio()
        studio.reader.preview("next") { _ in XCTFail("Cancelled formatting reached the HUD") }
        studio.stop(1)
        XCTAssertTrue(studio.phrases.isEmpty)
        studio.reader.route(.init(event: "formatted", id: 1, text: "Next."))
        studio.reader.route(.init(event: "reset"))
        studio.reader.route(.init(event: "partial", id: 4, text: "new words"))
        studio.reader.route(.init(event: "exited", text: "Reader stopped"))
        XCTAssertFalse(studio.ready)
        XCTAssertTrue(studio.phrases.isEmpty)
    }

    @MainActor func testDismissedOverlayHasNoCaptionLeft() {
        let bubble = Bubble()
        bubble.cue = .recording
        bubble.open = true
        bubble.title = "transient caption"
        bubble.detail = "feedback"
        bubble.dismiss()
        XCTAssertFalse(bubble.open)
        XCTAssertNil(bubble.cue)
        XCTAssertTrue(bubble.title.isEmpty)
        XCTAssertTrue(bubble.detail.isEmpty)
    }
}
