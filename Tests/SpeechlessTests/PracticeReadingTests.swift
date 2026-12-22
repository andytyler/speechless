import Foundation
import XCTest
@testable import Speechless

final class PracticeReadingTests: XCTestCase {
    func testLongPlaygroundCaptionsKeepVisibleWordsAndFullRecognition() {
        var result = PracticeReadingResult()
        let first = String(repeating: "keep this context ", count: 80)
        let latest = "can we go tomorrow"
        result.consume(.init(event: "final", id: 1, text: first))
        result.consume(.init(event: "partial", id: 2, text: latest))
        XCTAssertEqual(result.transcript, first + latest)
        XCTAssertLessThanOrEqual(result.caption.count, 220)
        XCTAssertTrue(result.caption.hasSuffix(result.transcript.suffix(108)))
        XCTAssertTrue(result.transcript.hasSuffix(" " + result.caption))
    }

    func testRefinementsSupersedeDraftsInPhraseOrderAndWaitForBoundary() {
        var result = PracticeReadingResult()
        result.consume(.init(event: "face", active: false))
        result.consume(.init(event: "partial", id: 4, text: "First"))
        XCTAssertFalse(result.endedPhrase)
        result.consume(.init(event: "pending", id: 4, text: "First draft"))
        XCTAssertTrue(result.endedPhrase)
        result.consume(.init(event: "pending", id: 5, text: "next"))
        result.consume(.init(event: "final", id: 5, text: " second. "))
        XCTAssertEqual(result.transcript, "First draft second.")
        XCTAssertFalse(result.complete)
        result.consume(.init(event: "boundary"))
        XCTAssertFalse(result.complete)
        result.consume(.init(event: "final", id: 4, text: "First,"))
        result.consume(.init(event: "partial", id: 4, text: "Stale draft"))
        XCTAssertEqual(result.transcript, "First, second.")
        XCTAssertTrue(result.complete)
    }

    func testEmptyFinalAndNoDetectionBothCompleteAtBoundary() {
        var result = PracticeReadingResult()
        result.consume(.init(event: "pending", id: 1, text: "Uncertain"))
        result.consume(.init(event: "final", id: 1, text: ""))
        XCTAssertFalse(result.complete)
        result.consume(.init(event: "boundary"))
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.transcript, "")
        result.consume(.init(event: "reset"))
        XCTAssertFalse(result.complete)
        XCTAssertFalse(result.endedPhrase)
        result.consume(.init(event: "boundary"))
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.transcript, "")
    }

    func testRapidRetakeAndOrdinaryResetWaitForTheirOwnAcknowledgements() {
        let reader = Reader()
        var ordinary: [String] = [], current: [String] = []
        reader.receive = { ordinary.append($0.event) }
        reader.command(1)
        let first = reader.beginPractice { _ in XCTFail("Obsolete take received an event") }
        first.finish()
        first.cancel()
        let second = reader.beginPractice { current.append($0.event) }
        first.cancel()
        reader.command(1) // An unrelated Studio clear cannot affect practice.
        for _ in 0..<3 { // Earlier ordinary reset, first practice reset and its cleanup.
            for name in ["reset", "face", "partial", "pending", "boundary", "final"] {
                reader.route(.init(event: name))
            }
        }
        XCTAssertTrue(ordinary.isEmpty)
        XCTAssertTrue(current.isEmpty)
        let events = ["reset", "face", "partial", "pending", "boundary", "final"]
        for name in events { reader.route(.init(event: name)) }
        XCTAssertEqual(current, events)
        second.cancel()
        reader.command(1)
        for name in ["final", "boundary", "reset", "face"] { reader.route(.init(event: name)) }
        XCTAssertTrue(ordinary.isEmpty)
        for name in events { reader.route(.init(event: name)) }
        XCTAssertEqual(ordinary, events)
        XCTAssertEqual(current, events)
        reader.stop()
    }

    func testCleanupIsPrivateAndExitInvalidatesUnacknowledgedReads() {
        let reader = Reader()
        var ordinary: [String] = [], practice: [String] = []
        reader.receive = { ordinary.append($0.event) }
        let take = reader.beginPractice { practice.append($0.event) }
        reader.route(.init(event: "reset"))
        take.finish()
        take.cancel()
        for name in ["pending", "final", "boundary", "reset", "face"] { reader.route(.init(event: name)) }
        XCTAssertEqual(practice, ["reset"])
        XCTAssertTrue(ordinary.isEmpty)
        let obsolete = reader.beginPractice { _ in XCTFail("Old reader received a callback") }
        let global = ["ready", "status", "llm", "error", "exited"]
        for name in global { reader.route(.init(event: name)) }
        XCTAssertEqual(ordinary, global)
        let newest = reader.beginPractice { practice.append($0.event) }
        obsolete.cancel()
        reader.route(.init(event: "reset"))
        reader.route(.init(event: "partial"))
        XCTAssertEqual(practice, ["reset", "reset", "partial"])
        newest.cancel()
        reader.stop()
    }

    func testOnlyAdmittedFramesPrecedeASingleFinishAndReset() {
        let pipe = Pipe()
        let reader = Reader(input: pipe.fileHandleForWriting)
        let jpeg = Data(repeating: 7, count: 6)
        let first = reader.beginPractice { _ in }
        reader.frame(jpeg)
        reader.command(5)
        first.frame(jpeg, timestampUS: 11, onset: true)
        first.frame(jpeg, timestampUS: 12, onset: false)
        first.finish()
        first.finish()
        first.frame(jpeg, timestampUS: 13, onset: false)
        first.cancel()
        first.cancel()
        let second = reader.beginPractice { _ in }
        first.frame(jpeg, timestampUS: 14, onset: false)
        first.cancel()
        second.frame(jpeg, timestampUS: 15, onset: true)
        second.cancel()
        reader.stop()
        var expected = Data([0, 0, 0, 1])
        func appendFrame(_ timestamp: UInt8) {
            expected.append(contentsOf: [128, 0, 0, 6, 0, 0, 0, 0, 0, 0, 0, timestamp])
            expected.append(jpeg)
        }
        appendFrame(11)
        appendFrame(12)
        expected.append(contentsOf: [0, 0, 0, 5, 0, 0, 0, 1, 0, 0, 0, 1])
        appendFrame(15)
        expected.append(contentsOf: [0, 0, 0, 1])
        XCTAssertEqual(pipe.fileHandleForReading.readDataToEndOfFile(), expected)
    }
}
