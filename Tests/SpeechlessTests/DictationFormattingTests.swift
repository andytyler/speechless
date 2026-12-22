import Foundation
import XCTest
@testable import Speechless

final class DictationFormattingTests: XCTestCase {
    @MainActor func testWireFormatAcceptsOnlyPunctuationAndCase() throws {
        let pipe = Pipe()
        let reader = Reader(input: pipe.fileHandleForWriting)
        var replies = [String]()
        reader.format("can i go") { replies.append($0) }
        reader.route(.init(event: "formatted", id: 8, text: "Stale."))
        XCTAssertTrue(replies.isEmpty)
        reader.route(.init(event: "formatted", id: 1, text: "Can I go?"))
        reader.route(.init(event: "formatted", id: 1, text: "Duplicate!"))
        XCTAssertEqual(replies, ["Can I go?"])
        reader.stop()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        XCTAssertEqual(Array(data.prefix(4)), [0,0,0,6])
        XCTAssertEqual(data[4..<8].reduce(0) { $0 * 256 + Int($1) }, data.count - 8)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data.dropFirst(8)) as? [String: Any])
        XCTAssertEqual(body["id"] as? Int, 1)
        XCTAssertEqual(body["text"] as? String, "can i go")
        XCTAssertFalse(Reader.sameWords("do not send it", "Do send it."))
        XCTAssertFalse(Reader.sameWords("send 3.14 now", "Send 314 now."))
        XCTAssertFalse(Reader.sameWords("I can't do it", "I can do it."))
        XCTAssertFalse(Reader.sameWords("week end", "Weekend."))
    }

    @MainActor func testOptOutNeverWritesAndPracticeAndResetsSuppressLateReplies() {
        let pipe = Pipe()
        let reader = Reader(input: pipe.fileHandleForWriting)
        reader.usePunctuation = false
        var output = ""
        reader.format("untouched") { output = $0 }
        XCTAssertEqual(output, "untouched")
        reader.stop()
        XCTAssertTrue(pipe.fileHandleForReading.readDataToEndOfFile().isEmpty)
        reader.usePunctuation = true
        reader.format("first") { _ in XCTFail("Cancelled formatting") }
        let take = reader.beginPractice { _ in XCTFail("Formatting escaped to practice") }
        reader.route(.init(event: "formatted", id: 1, text: "First."))
        reader.format("free play") { output = $0 }
        XCTAssertEqual(output, "free play")
        take.cancel()
        reader.format("call me tomorrow") { output = $0 }
        reader.route(.init(event: "formatted", id: 2, text: "Call me today."))
        XCTAssertEqual(output, "call me tomorrow")
        reader.stop()
    }

    @MainActor func testUnavailableModelTimesOutToRawOnlyOnce() async {
        let reader = Reader()
        let done = expectation(description: "raw fallback")
        var output = [String]()
        reader.format("no change") { output.append($0); done.fulfill() }
        await fulfillment(of: [done], timeout: 2)
        reader.route(.init(event: "formatted", id: 1, text: "No change."))
        XCTAssertEqual(output, ["no change"])
        reader.stop()
    }
}
