import XCTest
@testable import Speechless

final class PracticeMatchTests: XCTestCase {
    private func matches(_ transcript: String, _ id: String) -> Bool {
        PracticeMatch.matches(transcript, phrase: PracticeCorpus.all.first { $0.id == id }!)
    }

    func testEveryPromptMatchesOnlyItselfAcrossTheCorpus() {
        for phrase in PracticeCorpus.all {
            let heard = "  “" + phrase.text.uppercased().replacingOccurrences(of: " ", with: "\n  ") + "” "
            let hits = PracticeCorpus.all.filter { PracticeMatch.matches(heard, phrase: $0) }
            XCTAssertEqual(hits, [phrase], phrase.id)
        }
    }

    func testCommonSpellingAndContractions() {
        for (id, text) in [
            ("a01", "good morning every one"),
            ("p05", "Make a back-up before you begin"),
            ("p15", "I ’ll be back in a moment"),
            ("v04", "let us review the figures over lunch"),
            ("v06", "we have got enough food for the week end"),
            ("v07", "The video freezes half way through"),
            ("v10", "who is looking after the volunteers"),
            ("v13", "You’ll find the full list below"),
            ("c02", "I can’t make it on Monday"),
            ("c02", "I cannot make it on Monday."),
            ("c02", "I can not make it on Monday."),
            ("c02", "I ca n't make it on Monday."),
            ("c06", "we should not send the update today"),
            ("c10", "That isn't the file I was looking for.")
        ] {
            XCTAssertTrue(matches(text, id), text)
        }
    }

    func testWrittenNumbersKeepTheirMeaning() {
        XCTAssertTrue(matches("The 1st train leaves at 6:15.", "n03"))
        XCTAssertTrue(matches("Change the date to the 3rd of May", "n05"))
        XCTAssertTrue(matches("It costs £20 a month.", "n07"))
        XCTAssertTrue(matches("The final score was 2-0.", "n13"))
        XCTAssertTrue(matches("Set a timer for 15 minutes", "n15"))
        XCTAssertFalse(matches("Set a timer for 50 minutes", "n15"))
        XCTAssertFalse(matches("Set a timer for -15 minutes", "n15"))
        XCTAssertFalse(matches("The total came to £30.", "n09"))
        XCTAssertFalse(matches("Change the date to the 3 of May", "n05"))
        XCTAssertFalse(matches("Meet me on platform for", "n11"))
    }

    func testSilenceNegationDirectionAndOrderAreNeverInferred() {
        for (id, text) in [
            ("a01", ""), ("a01", "…  !"), ("a01", "Good morning"),
            ("a01", "Good morning again everyone"),
            ("a01", "Good good morning everyone"),
            ("a01", "Good mourning everyone"),
            ("a02", "Could you move meeting to Friday?"),
            ("p13", "Can we swap the bottom and top rows?"),
            ("v08", "Turn the volume up a little."),
            ("c01", "I can't make it on Monday"),
            ("c02", "I can make it on Monday"),
            ("c06", "We should send the update today"),
            ("c09", "That is not the file I was looking for."),
            ("c14", "Keep the light on for now")
        ] {
            XCTAssertFalse(matches(text, id), text)
        }
    }
}
