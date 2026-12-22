import AppKit
import XCTest
@testable import Speechless

final class PracticeSessionTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let suite = "dev.ajt.speechless.practice.tests." + UUID().uuidString
    private var prefs: UserDefaults { UserDefaults(suiteName: suite)! }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        prefs.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    private func session(recorder:PracticeRecorder = PracticeRecorder(), reader: Reader? = nil) -> PracticeSession {
        let client = PracticeUpload(endpoint: URL(string:"https://speechless.invalid/v1/practice"),
                                    directory:root)
        // Synthetic, synchronous sessions have no punctuation worker by default.
        let local = reader ?? Reader()
        if reader == nil { local.usePunctuation = false }
        return PracticeSession(reader:local,prefs:prefs,uploader:client,recorder:recorder)
    }

    @MainActor
    func testPracticeWaitsForHoldAndFrameInEitherOrder() {
        for frameFirst in [false,true] {
            let recorder = PracticeRecorder()
            let practice = session(recorder:recorder)
            var taps: [NSHapticFeedbackManager.FeedbackPattern] = []
            let haptics = TrackpadHaptics { taps.append($0) }
            practice.onCue = { cue in if cue == .recording { haptics.ready() } }
            practice.onFinish = { haptics.finish() }
            practice.cue = .starting
            if frameFirst { recorder.onFirstFrame?() }
            XCTAssertEqual(practice.cue, .starting)
            haptics.begin()
            practice.confirmHold()
            if !frameFirst {
                XCTAssertTrue(taps.isEmpty)
                recorder.onFirstFrame?()
            }
            XCTAssertEqual(practice.cue,.recording)
            recorder.onTracking?(false,"Move into view")
            recorder.onTracking?(true,"")
            XCTAssertEqual(taps,[.generic])
            practice.release()
            practice.release()
            XCTAssertEqual(taps,[.generic,.alignment])
            practice.dispose()
        }
    }

    // Feed callbacks directly. No key event, camera, reader process or network.
    @MainActor
    private func hold(_ practice: PracticeSession, _ recorder: PracticeRecorder) {
        XCTAssertFalse(practice.busy)
        practice.cue = .starting
        practice.confirmHold()
        recorder.onFirstFrame?()
        XCTAssertEqual(practice.cue, .recording)
    }

    @MainActor
    private func completePractice(_ practice: PracticeSession, _ recorder: PracticeRecorder) {
        if practice.page == .playground { practice.start() }
        for prompt in practice.phrases {
            XCTAssertEqual(practice.phrase, prompt)
            XCTAssertFalse(practice.training)
            XCTAssertFalse(practice.recordsClip)
            hold(practice, recorder)
            practice.receive(.init(event: "final", id: 1, text: prompt.text))
            practice.receive(.init(event: "boundary"))
            XCTAssertTrue(practice.needsRelease)
            practice.startTraining()
            XCTAssertFalse(practice.training, "A held key must not arm training")
            practice.release()
            XCTAssertTrue(practice.accepted.isEmpty)
        }
        XCTAssertEqual(practice.page, .complete)
    }

    @MainActor
    private func startTraining(_ practice: PracticeSession, _ recorder: PracticeRecorder) {
        completePractice(practice, recorder)
        let originalIDs = Set(practice.phrases.map(\.id))
        practice.startTraining()
        XCTAssertEqual(practice.page, .prompt)
        XCTAssertTrue(practice.training)
        XCTAssertTrue(practice.recordsClip)
        XCTAssertFalse(practice.canShare)
        XCTAssertEqual(practice.index, 0)
        XCTAssertTrue(originalIDs.isDisjoint(with: practice.phrases.map(\.id)))
    }

    private func clip() throws -> PracticeClip {
        let file = root.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        try Data(repeating: 0, count: 820).write(to: file)
        return PracticeClip(url: file, duration: 2, frameCount: 60, width: 256, height: 160, fps: 30)
    }

    @MainActor
    func testPlaygroundShowsLiveAndFinalTextWithoutKeepingTakes() throws {
        let recorder = PracticeRecorder()
        let practice = session(recorder: recorder)
        defer { practice.dispose() }
        XCTAssertEqual(practice.page, .playground)
        hold(practice, recorder)
        practice.receive(ReaderEvent(event: "partial", id: 1, text: "Hello"))
        XCTAssertEqual(practice.transcript, "Hello")
        practice.receive(ReaderEvent(event: "final", id: 1, text: "Hello there"))
        XCTAssertTrue(practice.active)
        practice.release()
        practice.receive(ReaderEvent(event: "boundary"))
        XCTAssertEqual(practice.transcript, "Hello there")
        XCTAssertFalse(practice.busy)
        XCTAssertTrue(practice.accepted.isEmpty)
        XCTAssertTrue(practice.included.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        practice.start()
        XCTAssertEqual(practice.page, .prompt)
        XCTAssertTrue(practice.transcript.isEmpty)
    }

    @MainActor
    func testPlaygroundRevisesItsDisplayAndKeepsTheFormattedFinalAfterRelease() {
        let pipe = Pipe()
        let reader = Reader(input: pipe.fileHandleForWriting)
        let recorder = PracticeRecorder()
        let practice = session(recorder: recorder, reader: reader)
        defer { practice.dispose(); reader.stop(); _ = pipe.fileHandleForReading.readDataToEndOfFile() }
        hold(practice, recorder)
        practice.receive(.init(event: "partial", id: 4, text: "yes"))
        reader.route(.init(event: "formatted", id: 1, text: "Yes."))
        XCTAssertEqual(practice.transcript, "Yes.")
        practice.receive(.init(event: "partial", id: 4, text: "yes can we go"))
        practice.receive(.init(event: "face", found: true))
        XCTAssertEqual(practice.transcript, "Yes.", "No flash of raw words between revisions")
        reader.route(.init(event: "formatted", id: 2, text: "Yes, can we go?"))
        XCTAssertEqual(practice.transcript, "Yes, can we go?")
        practice.release()
        practice.receive(.init(event: "pending", id: 4, text: "yes can we go"))
        practice.receive(.init(event: "final", id: 4, text: "yes can we go now"))
        practice.receive(.init(event: "boundary"))
        reader.route(.init(event: "formatted", id: 3, text: "Yes, can we go now?"))
        XCTAssertEqual(practice.transcript, "Yes, can we go now?")
        XCTAssertFalse(practice.busy)
        XCTAssertTrue(practice.accepted.isEmpty)
        hold(practice, recorder)
        practice.receive(.init(event: "partial", id: 5, text: "cancel"))
        practice.cancelTake()
        reader.route(.init(event: "formatted", id: 4, text: "Cancel."))
        XCTAssertTrue(practice.transcript.isEmpty)
    }

    @MainActor
    func testRetryShowsPunctuationWithoutFeedingItIntoMatching() throws {
        let pipe = Pipe()
        let reader = Reader(input:pipe.fileHandleForWriting)
        let recorder = PracticeRecorder()
        let practice = session(recorder: recorder, reader: reader)
        defer { practice.dispose(); reader.stop(); _ = pipe.fileHandleForReading.readDataToEndOfFile() }
        practice.start()
        hold(practice, recorder)
        practice.release()
        practice.receive(.init(event: "final", id: 1, text: "good evening everyone"))
        practice.receive(.init(event: "boundary"))
        reader.route(.init(event: "formatted", id: 1, text: "Good evening, everyone."))
        XCTAssertTrue(practice.message.contains("Good evening, everyone."))
        XCTAssertEqual(practice.index, 0)
        hold(practice, recorder)
        practice.release()
        practice.receive(.init(event: "final", id: 2, text: practice.phrase.text.lowercased()))
        practice.receive(.init(event: "boundary"))
        XCTAssertEqual(practice.index, 1)
        XCTAssertFalse(practice.busy)
    }

    @MainActor
    func testMismatchDiscardsTakeAndSuccessfulRetryAdvances() throws {
        let recorder = PracticeRecorder()
        let practice = session(recorder: recorder)
        defer { practice.dispose() }
        startTraining(practice, recorder)
        let original = practice.phrase
        hold(practice, recorder)
        practice.release()
        practice.receive(ReaderEvent(event: "final", id: 1, text: "Good evening, everyone."))
        practice.receive(ReaderEvent(event: "boundary"))
        XCTAssertTrue(practice.processing)
        let rejected = try clip()
        recorder.onComplete?(.success(rejected))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rejected.url.path))
        XCTAssertEqual(practice.phrase, original)
        XCTAssertFalse(practice.matched)
        XCTAssertTrue(practice.message.contains("Good evening"))
        XCTAssertTrue(practice.accepted.isEmpty)

        hold(practice, recorder)
        practice.release()
        let retry = try clip()
        recorder.onComplete?(.success(retry))
        practice.receive(ReaderEvent(event: "final", id: 1, text: original.text))
        practice.receive(ReaderEvent(event: "boundary"))
        XCTAssertEqual(practice.index, 1)
        XCTAssertTrue(practice.matched)
        XCTAssertTrue(practice.message.isEmpty)
        XCTAssertEqual(practice.accepted.first?.clip.url, retry.url)
        XCTAssertEqual(practice.accepted.first?.phrase, original)
    }

    @MainActor
    func testNaturalPauseStopsOnceAndAdvancesBeforeKeyUp() throws {
        let recorder = PracticeRecorder()
        let practice = session(recorder: recorder)
        defer { practice.dispose() }
        startTraining(practice, recorder)
        var finishes = 0
        practice.onFinish = { finishes += 1 }
        hold(practice, recorder)
        let phrase = practice.phrase
        practice.receive(ReaderEvent(event: "partial", id: 1, text: phrase.text))
        XCTAssertTrue(practice.active)
        practice.receive(ReaderEvent(event: "pending", id: 1, text: phrase.text))
        XCTAssertFalse(practice.active)
        XCTAssertTrue(practice.needsRelease)
        XCTAssertTrue(practice.processing)
        practice.receive(ReaderEvent(event: "final", id: 1, text: phrase.text))
        practice.receive(ReaderEvent(event: "boundary"))
        XCTAssertEqual(practice.index, 0)
        let recorded = try clip()
        recorder.onComplete?(.success(recorded))
        XCTAssertEqual(practice.index, 1)
        XCTAssertTrue(practice.needsRelease)
        XCTAssertFalse(practice.processing)
        practice.playground()
        XCTAssertEqual(practice.page, .prompt)
        practice.receive(ReaderEvent(event: "final", id: 1, text: phrase.text))
        practice.receive(ReaderEvent(event: "boundary"))
        practice.release()
        practice.release()
        XCTAssertFalse(practice.busy)
        XCTAssertEqual(finishes, 1)
        XCTAssertEqual(practice.accepted.count, 1)
        XCTAssertEqual(practice.index, 1)
    }

    @MainActor
    func testEncoderFinishingFirstWaitsForBothBoundaryAndFinal() throws {
        for boundaryFirst in [false, true] {
            let recorder = PracticeRecorder()
            let practice = session(recorder: recorder)
            defer { practice.dispose() }
            startTraining(practice, recorder)
            hold(practice, recorder)
            practice.receive(ReaderEvent(event: "partial", id: 1, text: "Good"))
            let recorded = try clip()
            recorder.onComplete?(.success(recorded))
            XCTAssertTrue(practice.needsRelease)
            let final = ReaderEvent(event: "final", id: 1, text: practice.phrase.text)
            let boundary = ReaderEvent(event: "boundary")
            practice.receive(boundaryFirst ? boundary : final)
            XCTAssertTrue(practice.processing)
            XCTAssertTrue(practice.accepted.isEmpty)
            practice.receive(boundaryFirst ? final : boundary)
            XCTAssertEqual(practice.accepted.first?.clip.url, recorded.url)
            XCTAssertEqual(practice.index, 1)
            practice.release()
            XCTAssertFalse(practice.busy)
        }
    }

    @MainActor
    func testNoWordsOrRetractedPartialNeverMatch() throws {
        for partial in [false, true] {
            let recorder = PracticeRecorder()
            let practice = session(recorder: recorder)
            defer { practice.dispose() }
            startTraining(practice, recorder)
            hold(practice, recorder)
            if partial {
                practice.receive(ReaderEvent(event: "partial", id: 1, text: practice.phrase.text))
            }
            practice.release()
            let recorded = try clip()
            recorder.onComplete?(.success(recorded))
            practice.receive(ReaderEvent(event: "boundary"))
            if partial {
                XCTAssertTrue(practice.processing)
                XCTAssertTrue(practice.accepted.isEmpty)
                practice.receive(ReaderEvent(event: "final", id: 1, text: ""))
            }
            XCTAssertFalse(practice.busy)
            XCTAssertFalse(practice.matched)
            XCTAssertFalse(practice.message.isEmpty)
            XCTAssertTrue(practice.accepted.isEmpty)
            XCTAssertEqual(practice.index, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: recorded.url.path))
        }
    }

    @MainActor
    func testCancellationAndDisposalDeletePendingAndLateClips() throws {
        let recorder = PracticeRecorder()
        let practice = session(recorder: recorder)
        startTraining(practice, recorder)
        hold(practice, recorder)
        practice.release()
        let pending = try clip()
        recorder.onComplete?(.success(pending))
        practice.cancelTake()
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.url.path))
        XCTAssertFalse(practice.busy)
        practice.receive(ReaderEvent(event: "final", id: 1, text: practice.phrase.text))
        practice.receive(ReaderEvent(event: "boundary"))
        let late = try clip()
        recorder.onComplete?(.success(late))
        XCTAssertFalse(FileManager.default.fileExists(atPath: late.url.path))
        XCTAssertTrue(practice.accepted.isEmpty)

        hold(practice, recorder)
        practice.dispose()
        let afterClose = try clip()
        recorder.onComplete?(.success(afterClose))
        XCTAssertFalse(FileManager.default.fileExists(atPath: afterClose.url.path))
        XCTAssertFalse(practice.busy)
        XCTAssertTrue(practice.accepted.isEmpty)
    }

    @MainActor
    func testSixMatchesCompletePrivatelyAndShareRequiresSeparateConsent() throws {
        let recorder = PracticeRecorder()
        let practice = session(recorder: recorder)
        startTraining(practice, recorder)
        XCTAssertEqual(practice.phrases.count, 6)
        for phrase in practice.phrases {
            XCTAssertEqual(practice.page, .prompt)
            XCTAssertEqual(practice.phrase, phrase)
            hold(practice, recorder)
            practice.receive(ReaderEvent(event: "final", id: 1, text: phrase.text))
            let recorded = try clip()
            recorder.onComplete?(.success(recorded))
            practice.receive(ReaderEvent(event: "boundary"))
            XCTAssertTrue(practice.matched)
            XCTAssertTrue(practice.needsRelease)
            practice.release()
        }
        XCTAssertEqual(practice.page, .share)
        XCTAssertFalse(practice.recordsClip)
        XCTAssertFalse(practice.validInvite)
        XCTAssertEqual(practice.accepted.map { $0.phrase }, practice.phrases)
        XCTAssertFalse(practice.sending)
        XCTAssertFalse(practice.consent)
        XCTAssertFalse(practice.canShare)
        practice.invite = String(repeating: "a", count: 32)
        XCTAssertFalse(practice.canShare)
        practice.consent = true
        XCTAssertTrue(practice.canShare)
        practice.included = []
        XCTAssertFalse(practice.canShare)
        practice.included = [practice.phrases[0].id]
        for invalid in ["", "bad", String(repeating: "z", count: 32)] {
            practice.invite = invalid
            XCTAssertFalse(practice.canShare)
        }
        practice.dispose()
        XCTAssertTrue(practice.accepted.isEmpty)
        XCTAssertTrue(practice.included.isEmpty)
        XCTAssertFalse(practice.consent)
        XCTAssertFalse(practice.uploader.hasReceipts)
        XCTAssertEqual(practice.sharedCount, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @MainActor
    func testInvitationCannotArmRecordingDuringPrivatePractice() throws {
        let recorder = PracticeRecorder()
        let practice = session(recorder: recorder)
        defer { practice.dispose() }
        practice.uploader.invite = String(repeating: "a", count: 32)
        practice.startTraining()
        XCTAssertEqual(practice.page, .playground)
        XCTAssertFalse(practice.recordsClip)
        practice.start()
        practice.startTraining()
        XCTAssertFalse(practice.recordsClip)
        let unexpected = try clip()
        hold(practice, recorder)
        recorder.onComplete?(.success(unexpected))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unexpected.url.path))
        practice.cancelTake()
        completePractice(practice, recorder)
        XCTAssertTrue(practice.accepted.isEmpty)
        XCTAssertTrue(practice.invite.isEmpty)
        XCTAssertFalse(practice.sending)
        XCTAssertFalse(practice.canShare)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @MainActor
    func testReopeningSkipsPreviousTrainingAndPracticeWithoutRestoringConsent() {
        let recorder = PracticeRecorder()
        let practice = session(recorder: recorder)
        let previousPractice = Set(practice.phrases.map(\.id))
        startTraining(practice, recorder)
        let previousTraining = Set(practice.phrases.map(\.id))
        practice.dispose()

        let next = session(recorder: recorder)
        defer { next.dispose() }
        XCTAssertFalse(next.training)
        XCTAssertFalse(next.consent)
        XCTAssertTrue(previousPractice.union(previousTraining).isDisjoint(with: next.phrases.map(\.id)))
        startTraining(next, recorder)
        XCTAssertTrue(previousTraining.isDisjoint(with: next.phrases.map(\.id)))
        next.playground()
        XCTAssertEqual(next.page, .prompt, "Never carry capture consent into the playground")
        XCTAssertFalse(next.consent)
    }

    @MainActor
    func testOfflinePracticeAdvancesOnFinalTranscriptsWithoutRecordingClips() throws {
        let recorder = PracticeRecorder()
        let reader = Reader()
        reader.usePunctuation = false
        let practice = PracticeSession(reader: reader, prefs: prefs,
                                       uploader: PracticeUpload(endpoint: nil, directory: root), recorder: recorder)
        defer { practice.dispose() }
        XCTAssertFalse(practice.recordsClip)
        practice.start()
        XCTAssertFalse(practice.recordsClip)
        hold(practice, recorder)
        practice.release()
        practice.receive(.init(event: "final", id: 1, text: "wrong words"))
        practice.receive(.init(event: "boundary"))
        XCTAssertFalse(practice.busy)
        XCTAssertEqual(practice.index, 0)
        XCTAssertTrue(practice.message.contains("wrong words"))

        for (i, prompt) in practice.phrases.enumerated() {
            XCTAssertEqual(practice.phrase, prompt)
            XCTAssertFalse(practice.recordsClip)
            hold(practice, recorder)
            practice.receive(.init(event: "pending", id: i, text: prompt.text))
            XCTAssertTrue(practice.processing)
            XCTAssertTrue(practice.needsRelease)
            practice.receive(.init(event: "boundary"))
            XCTAssertEqual(practice.index, i)
            practice.receive(.init(event: "final", id: i, text: prompt.text))
            practice.release()
            XCTAssertTrue(practice.matched)
            XCTAssertFalse(practice.busy)
            XCTAssertTrue(practice.accepted.isEmpty)
            XCTAssertTrue(practice.included.isEmpty)
            if i == 0 {
                practice.playground()
                practice.start()
                XCTAssertEqual(practice.index, 1)
            }
        }
        XCTAssertEqual(practice.page, .complete)
        XCTAssertFalse(practice.canShare)
        practice.startTraining()
        XCTAssertEqual(practice.page, .complete)
        XCTAssertFalse(practice.training)
        let first = Set(practice.phrases.map(\.id))
        practice.practiseAgain()
        XCTAssertEqual(practice.page, .prompt)
        XCTAssertTrue(first.isDisjoint(with: practice.phrases.map(\.id)))
        XCTAssertFalse(practice.recordsClip)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
