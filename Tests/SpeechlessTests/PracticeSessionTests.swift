import AppKit
import XCTest
@testable import Speechless

private final class PracticeSubmissionStub: PracticeSubmitting {
    var configured = true
    var offline = false
    var attempts: [[PracticePhrase]] = []
    var files: [[URL]] = []
    func send(_ items: [(PracticePhrase, PracticeClip)]) async throws {
        attempts.append(items.map { $0.0 })
        files.append(items.map { $0.1.url })
        if offline { throw URLError(.notConnectedToInternet) }
    }
}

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

    private func session(recorder: PracticeRecorder = PracticeRecorder(), reader: Reader? = nil,
                         client: PracticeSubmissionStub = PracticeSubmissionStub()) -> PracticeSession {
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
    private func take(_ practice: PracticeSession, _ recorder: PracticeRecorder,
                      releaseFirst: Bool = false) throws {
        let prompt = practice.phrase
        hold(practice, recorder)
        if releaseFirst { practice.release() }
        practice.receive(.init(event: "final", id: 1, text: prompt.text))
        recorder.onComplete?(.success(try clip()))
        practice.receive(.init(event: "boundary"))
    }

    @MainActor
    private func settle(_ practice: PracticeSession) async throws {
        for _ in 0..<200 where practice.sending { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertFalse(practice.sending)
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
        recorder.onComplete?(.success(try clip()))
        practice.receive(.init(event: "final", id: 1, text: "good evening everyone"))
        practice.receive(.init(event: "boundary"))
        reader.route(.init(event: "formatted", id: 1, text: "Good evening, everyone."))
        XCTAssertTrue(practice.message.contains("Good evening, everyone."))
        XCTAssertEqual(practice.index, 0)
        hold(practice, recorder)
        practice.release()
        recorder.onComplete?(.success(try clip()))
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
        practice.start()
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
        practice.start()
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
        practice.confirmHold()
        XCTAssertFalse(practice.active)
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
            practice.start()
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
            practice.start()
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
        practice.start()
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
    func testSixMatchesSendExactlyOnceAfterBothLastReleaseAndFinal() async throws {
        for releaseFirst in [false, true] {
            let recorder = PracticeRecorder()
            let client = PracticeSubmissionStub()
            let practice = session(recorder: recorder, client: client)
            defer { practice.dispose() }
            practice.start()
            XCTAssertEqual(practice.page, .prompt)
            XCTAssertTrue(practice.recordsClip)
            let set = practice.phrases
            XCTAssertEqual(set.count, 6)
            for i in 0..<6 {
                XCTAssertEqual(practice.phrase, set[i])
                try take(practice, recorder, releaseFirst: releaseFirst)
                if i < 5 || !releaseFirst {
                    XCTAssertFalse(practice.sending)
                    XCTAssertEqual(practice.page, .prompt)
                    XCTAssertTrue(client.attempts.isEmpty)
                }
                if !releaseFirst {
                    XCTAssertTrue(practice.needsRelease)
                    if i == 5 {
                        XCTAssertTrue(practice.processing)
                        XCTAssertEqual(practice.accepted.count, 5)
                    }
                    practice.release()
                }
            }
            XCTAssertTrue(practice.sending)
            XCTAssertFalse(practice.recordsClip)
            XCTAssertEqual(practice.page, .transfer)
            XCTAssertEqual(practice.accepted.map { $0.phrase }, set)
            practice.release()
            practice.confirmHold()
            practice.retryUpload()
            practice.press(at: ProcessInfo.processInfo.systemUptime)
            XCTAssertFalse(practice.active)
            try await settle(practice)
            XCTAssertEqual(practice.page, .finished)
            XCTAssertEqual(client.attempts, [set])
            XCTAssertTrue(practice.accepted.isEmpty)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
            practice.press(at: ProcessInfo.processInfo.systemUptime)
            practice.release()
            XCTAssertFalse(practice.active)
            XCTAssertFalse(practice.sending)
        }
    }

    @MainActor
    func testPlaygroundHoldAndStaleEventsCannotCarryIntoPractice() throws {
        let recorder = PracticeRecorder()
        let practice = session(recorder: recorder)
        defer { practice.dispose() }
        hold(practice, recorder)
        practice.start()
        XCTAssertEqual(practice.page, .playground)
        XCTAssertFalse(practice.recordsClip)
        let unexpected = try clip()
        recorder.onComplete?(.success(unexpected))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unexpected.url.path))
        practice.cancelTake()
        practice.start()
        XCTAssertEqual(practice.page, .prompt)
        practice.press(at: 0)
        practice.confirmHold()
        practice.receive(.init(event: "final", id: 1, text: practice.phrase.text))
        practice.receive(.init(event: "boundary"))
        XCTAssertFalse(practice.active)
        XCTAssertTrue(practice.accepted.isEmpty)
        XCTAssertEqual(practice.index, 0)
        practice.cue = .starting
        let tap = try clip()
        recorder.onComplete?(.success(tap))
        practice.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: tap.url.path))
        XCTAssertTrue(practice.accepted.isEmpty)
        XCTAssertFalse(practice.busy)
    }

    @MainActor
    func testSkippingWithSixthMatchAwaitingKeyUpDiscardsAllClips() throws {
        let recorder = PracticeRecorder()
        let client = PracticeSubmissionStub()
        let practice = session(recorder: recorder, client: client)
        var closed = false
        practice.onClose = { closed = true }
        practice.start()
        for _ in 0..<5 { try take(practice, recorder, releaseFirst: true) }
        try take(practice, recorder)
        XCTAssertTrue(practice.processing)
        XCTAssertTrue(practice.needsRelease)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 6)
        practice.skip()
        XCTAssertTrue(closed)
        practice.release()
        practice.retryUpload()
        XCTAssertTrue(practice.accepted.isEmpty)
        XCTAssertTrue(client.attempts.isEmpty)
        XCTAssertFalse(practice.sending)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @MainActor
    func testEscapeDuringSixthMatchRequiresNewTakeAndSkipCancelsActiveCapture() throws {
        let recorder = PracticeRecorder()
        let client = PracticeSubmissionStub()
        let practice = session(recorder: recorder, client: client)
        practice.start()
        for _ in 0..<5 { try take(practice, recorder, releaseFirst: true) }
        try take(practice, recorder)
        practice.cancelTake()
        practice.release()
        XCTAssertEqual(practice.accepted.count, 5)
        XCTAssertEqual(practice.index, 5)
        XCTAssertFalse(practice.sending)
        hold(practice, recorder)
        practice.skip()
        let late = try clip()
        recorder.onComplete?(.success(late))
        practice.release()
        XCTAssertFalse(practice.busy)
        XCTAssertTrue(client.attempts.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @MainActor
    func testFailedUploadWaitsForExplicitRetryOrSkip() async throws {
        for retry in [false, true] {
            let recorder = PracticeRecorder()
            let client = PracticeSubmissionStub()
            client.offline = true
            let practice = session(recorder: recorder, client: client)
            defer { practice.dispose() }
            practice.start()
            for _ in 0..<6 { try take(practice, recorder, releaseFirst: true) }
            try await settle(practice)
            XCTAssertEqual(practice.page, .transfer)
            XCTAssertFalse(practice.message.isEmpty)
            XCTAssertEqual(practice.accepted.count, 6)
            practice.release()
            practice.release()
            XCTAssertFalse(practice.sending)
            XCTAssertEqual(client.attempts.count, 1)
            if retry {
                client.offline = false
                practice.retryUpload()
                practice.retryUpload()
                try await settle(practice)
                XCTAssertEqual(client.attempts.count, 2)
                XCTAssertEqual(client.files.first, client.files.last)
                XCTAssertEqual(practice.page, .finished)
            } else {
                practice.skip()
                practice.retryUpload()
                XCTAssertFalse(practice.sending)
                XCTAssertEqual(client.attempts.count, 1)
            }
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        }
    }

    @MainActor
    func testPracticeNoticeMatchesUploaderBeforeAndDuringPractice() {
        let configured = session(client: PracticeSubmissionStub())
        let local = PracticeSession(reader: Reader(), prefs: prefs,
            uploader: PracticeUpload(endpoint: nil, directory: root))
        defer { configured.dispose(); local.dispose() }
        XCTAssertFalse(configured.recordsClip)
        XCTAssertTrue(configured.practiceNotice.contains("six silent mouth clips"))
        XCTAssertTrue(local.practiceNotice.contains("stays on this Mac"))
        configured.start()
        local.start()
        XCTAssertTrue(configured.recordsClip)
        XCTAssertTrue(configured.practiceNotice.contains("uploads"))
        XCTAssertTrue(configured.practiceNotice.contains("Skip"))
        XCTAssertFalse(local.recordsClip)
        XCTAssertTrue(local.practiceNotice.contains("stays on this Mac"))
    }

    @MainActor
    func testReopeningSkipsPreviousPracticeAndStartsInPrivatePlayground() {
        let practice = session()
        practice.start()
        let previous = Set(practice.phrases.map(\.id))
        practice.skip()
        let next = session()
        defer { next.dispose() }
        XCTAssertEqual(next.page, .playground)
        XCTAssertFalse(next.recordsClip)
        next.start()
        XCTAssertTrue(previous.isDisjoint(with: next.phrases.map(\.id)))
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
        }
        XCTAssertEqual(practice.page, .complete)
        XCTAssertFalse(practice.sending)
        XCTAssertFalse(practice.recordsClip)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
