import Foundation
import XCTest
@testable import Speechless

final class LivePunctuationTests: XCTestCase {
    // Deliver the worker's replies synchronously on the same thread as the UI.
    // Keep the pipe open until the reader's writer queue has finished.
    @MainActor
    private func withReader(_ body: (Reader) -> Void) {
        let pipe = Pipe()
        let reader = Reader(input: pipe.fileHandleForWriting)
        body(reader)
        reader.stop()
        _ = pipe.fileHandleForReading.readDataToEndOfFile()
    }

    @MainActor
    func testUpdatedWordsCanReviseEarlierPunctuationWithoutChangingWords() {
        withReader { reader in
            var captions = [String]()
            reader.preview("yes") { captions.append($0) }
            reader.route(.init(event: "formatted", id: 1, text: "Yes."))
            reader.preview("yes can we leave") { captions.append($0) }
            reader.route(.init(event: "formatted", id: 2, text: "Yes, can we leave?"))
            reader.preview("yes can we leave at five") { captions.append($0) }
            reader.route(.init(event: "formatted", id: 3, text: "Yes, can we leave at nine?"))
            XCTAssertEqual(captions, ["Yes.", "Yes, can we leave?", "yes can we leave at five"])
        }
    }

    @MainActor
    func testSupersededDraftCannotPublishBeforeOrAfterCurrentReply() {
        withReader { reader in
            var captions = [String]()
            reader.preview("are we") { _ in XCTFail("An old draft reached the screen") }
            reader.preview("are we there yet") { captions.append($0) }
            reader.route(.init(event: "formatted", id: 1, text: "Are we?"))
            reader.route(.init(event: "formatted", id: 2, text: "Are we there yet?"))
            reader.route(.init(event: "formatted", id: 1, text: "Are we?"))
            XCTAssertEqual(captions, ["Are we there yet?"])
        }
    }

    @MainActor
    func testOptOutShowsOriginalDraftImmediately() {
        withReader { reader in
            reader.usePunctuation = false
            var captions = [String]()
            reader.preview("raw text") { captions.append($0) }
            XCTAssertEqual(captions, ["raw text"])
            reader.route(.init(event: "formatted", id: 1, text: "Raw text."))
            XCTAssertEqual(captions, ["raw text"])
        }
    }

    @MainActor
    func testResetDropsPreviousHoldEvenWhenNextHoldRepeatsItsWords() {
        withReader { reader in
            reader.preview("start again") { _ in XCTFail("Cancelled hold updated the next one") }
            reader.command(1)
            reader.route(.init(event: "reset"))
            var captions = [String]()
            reader.preview("start again") { captions.append($0) }
            reader.route(.init(event: "formatted", id: 1, text: "Start again?"))
            reader.route(.init(event: "formatted", id: 2, text: "Start again."))
            XCTAssertEqual(captions, ["Start again."])
        }
    }

    @MainActor
    func testFinalDictationTakesPriorityOverPendingPreview() {
        withReader { reader in
            reader.preview("can you send") { _ in XCTFail("Preview took precedence over the final") }
            var results = [String]()
            reader.format("can you send it today") { results.append($0) }
            reader.route(.init(event: "formatted", id: 1, text: "Can you send?"))
            reader.route(.init(event: "formatted", id: 2, text: "Can you send it today?"))
            XCTAssertEqual(results, ["Can you send it today?"])
        }
    }

    @MainActor
    func testPracticeCanPreviewWithoutFormattingItsRawResultOrLeakingToDictation() {
        withReader { reader in
            reader.receive = { _ in XCTFail("Practice escaped to dictation") }
            var events = [String]()
            let take = reader.beginPractice { events.append($0.event) }
            reader.route(.init(event: "reset"))
            var captions = [String]()
            reader.preview("hello world") { captions.append($0) }
            reader.route(.init(event: "formatted", id: 1, text: "Hello, world."))
            XCTAssertEqual(captions, ["Hello, world."])
            var raw = ""
            reader.format("hello world") { raw = $0 }
            XCTAssertEqual(raw, "hello world")
            reader.preview("hello again") { _ in XCTFail("Cancelled practice updated the screen") }
            take.cancel()
            reader.route(.init(event: "formatted", id: 2, text: "Hello again."))
            XCTAssertEqual(events, ["reset"])
        }
    }
}
