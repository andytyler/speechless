import AVFoundation
import Combine

/// A practice take owns the local reader until its final result or cancellation.
/// Only an explicit training opt-in allows temporary silent mouth clips.
/// Playground and ordinary practice use in-memory landmark tracking.
final class PracticeSession: ObservableObject {
    enum Page: Equatable { case playground, prompt, complete, share, finished }
    typealias Take = (phrase: PracticePhrase, clip: PracticeClip)
    let uploader: PracticeUpload
    private static let practiceIDs = "lastPracticePromptIDs"
    private static let trainingIDs = "lastTrainingPromptIDs"
    private let prefs: UserDefaults
    private lazy var camera = Camera()
    private let deviceID: String?
    private let recorder: PracticeRecorder
    private let reader: Reader
    private var reading: PracticeReading?
    private var result = PracticeReadingResult()
    private var onset: CaptureOnset?
    private var pendingClip: PracticeClip?
    private var errors: AnyCancellable?
    private var upload: Task<Void,Never>?
    private var disposed = false
    private var hasRecordedFrame = false
    private var holdConfirmed = false
    private var watchdog: DispatchWorkItem?
    private var pressedAt: Double = 0
    var onCue: ((CaptureCue?) -> Void)?
    var onFinish: (() -> Void)?
    var onClose: (() -> Void)?
    var onPermissions: (() -> Void)?
    var needsAccessibility: () -> Bool = { true }
    var onRestart: (() -> Void)?
    @Published private(set) var page = Page.playground
    @Published private(set) var phrases: [PracticePhrase]
    @Published private(set) var training = false
    @Published private(set) var index = 0
    @Published var cue: CaptureCue?
    @Published var pose = LipPose.rest
    @Published var processing = false
    @Published var needsRelease = false
    @Published var readerReady = false
    @Published var readerFailed = false
    @Published var transcript = ""
    @Published var matched = false
    @Published private(set) var accepted: [Take] = []
    @Published var included: Set<String> = []
    @Published var consent = false
    @Published var sending = false
    @Published var invite = ""
    @Published var sharedCount = 0
    @Published var uploadUncertain = false
    @Published var message = ""
    @Published var needsPermission = false

    var phrase: PracticePhrase { phrases[index] }
    var active: Bool { cue != nil }
    var busy: Bool { active || processing || needsRelease }
    var recordsClip: Bool { !disposed && training && page == .prompt && uploader.configured }
    var canShare: Bool {
        !disposed && training && page == .share && !busy && !sending && consent &&
        !included.isEmpty && included.isSubset(of: accepted.map { $0.phrase.id }) &&
        uploader.configured && validInvite
    }
    var validInvite: Bool {
        cleanInvite.utf8.count == 32 && cleanInvite.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    var cleanInvite: String { invite.trimmingCharacters(in:.whitespacesAndNewlines).lowercased() }

    init(deviceID: String? = nil, reader: Reader, prefs: UserDefaults = .standard,
         uploader: PracticeUpload = PracticeUpload(), recorder: PracticeRecorder = PracticeRecorder()) {
        self.deviceID = deviceID
        self.reader = reader
        self.prefs = prefs
        self.uploader = uploader
        self.recorder = recorder
        phrases = Self.freshPrompts(prefs)
        recorder.onTracking = { [weak self] ok, hint in
            guard let self, self.active else { return }
            self.message = ok ? "" : hint
            if !ok { self.signal(.position) }
            else if self.cue == .position {
                self.signal(self.hasRecordedFrame && self.holdConfirmed ? .recording : .finding)
            }
        }
        recorder.onFirstFrame = { [weak self] in
            guard let self, self.active else { return }
            self.hasRecordedFrame = true
            if self.holdConfirmed { self.signal(.recording) }
        }
        recorder.onPose = { [weak self] pose in
            guard let self, self.active else { return }
            self.pose = pose
        }
        recorder.onComplete = { [weak self] outcome in
            guard let self, !self.disposed, self.active || self.processing else {
                if case .success(let clip) = outcome { Self.discard(clip) }
                return
            }
            switch outcome {
            case .success(let clip):
                guard self.recordsClip, self.pendingClip == nil else { Self.discard(clip); return }
                self.pendingClip = clip
                // The recorder may reach its ten-second limit before key-up.
                if self.active { self.endCapture(automatic: true) }
                self.resolve()
            case .failure(let error):
                self.fail(error.localizedDescription)
            }
        }
    }

    // Only IDs from the last two sets are remembered on this Mac. No
    // participant identity, transcript or recording is needed to vary them.
    private static func freshPrompts(_ prefs: UserDefaults) -> [PracticePhrase] {
        let recent = [practiceIDs, trainingIDs].flatMap { (prefs.stringArray(forKey: $0) ?? []).suffix(6) }
        return PracticeCorpus.session(excluding: Set(recent))
    }

    func start() {
        guard !disposed, !busy, !training, page == .playground else { return }
        if index == 0 { prefs.set(phrases.map(\.id), forKey: Self.practiceIDs) }
        clearFeedback()
        page = .prompt
    }

    func playground() {
        guard !disposed, !busy, !training, page == .prompt else { return }
        clearFeedback()
        page = .playground
    }

    func practiseAgain() {
        beginNextSet(forTraining: false)
    }

    /// Invoked only by the optional recording button after private practice.
    /// This permits local capture on Right Option, never an upload.
    func startTraining() {
        guard uploader.configured else { return }
        beginNextSet(forTraining: true)
    }

    private func beginNextSet(forTraining: Bool) {
        guard !disposed, !busy, page == .complete else { return }
        clearFeedback()
        index = 0
        phrases = Self.freshPrompts(prefs)
        training = forTraining
        prefs.set(phrases.map(\.id), forKey: training ? Self.trainingIDs : Self.practiceIDs)
        page = .prompt
    }

    func permissions(available: Bool, hint: String) {
        needsPermission = !available
        message = available ? "" : hint
        if available && !disposed { prepareCamera() }
    }

    private func prepareCamera() {
        guard errors == nil else { return }
        if let deviceID { camera.select(deviceID) }
        errors = camera.$error.compactMap { $0 }.receive(on:DispatchQueue.main).sink { [weak self] error in
            guard let self, self.active, self.camera.error == error else { return }
            self.fail(error)
        }
    }

    func updateReader(ready: Bool, failed: Bool) {
        readerReady = ready
        readerFailed = failed
        if failed { cancelTake() }
        if ready && cue == .warming { startCamera() }
    }

    // Only Right Option down in the focused practice window may start capture.
    func press(at time: Double) {
        guard !disposed, page == .playground || page == .prompt, !busy, !readerFailed else { return }
        guard !needsPermission, AVCaptureDevice.authorizationStatus(for:.video) == .authorized else {
            onPermissions?()
            return
        }
        clearFeedback()
        pressedAt = time
        hasRecordedFrame = false
        holdConfirmed = false
        if readerReady { startCamera() }
        else {
            signal(.warming)
            timeout(after: 30, message: "The reader is still starting. Try again in a moment.")
        }
    }

    private func startCamera() {
        guard !disposed else { return }
        prepareCamera()
        signal(.starting)
        let take = reader.beginPractice { [weak self] event in self?.receive(event) }
        reading = take
        recorder.begin(captureClip: recordsClip)
        // An old camera callback cannot feed a later take. Both consumers see
        // the same ordered, post-key-down frames, including the hold buffer.
        let gate = CaptureOnset(pressedAt: pressedAt) { [weak recorder] data, stamp, early in
            take.frame(data, timestampUS: stamp, onset: early)
            recorder?.ingest(data, timestampUS: stamp)
        }
        onset = gate
        if holdConfirmed { gate.confirm() }
        camera.onJPEG = { [weak gate] data, stamp in _ = gate?.receive(data, timestampUS: stamp) }
        camera.start()
        watchdog?.cancel()
        if page == .prompt {
            timeout(after: 16, message: "The camera stopped responding. Try again.")
        }
    }

    private func timeout(after seconds: Double, message: String) {
        watchdog?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.active || self.processing else { return }
            self.fail(message)
        }
        watchdog = task
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: task)
    }

    private func signal(_ state: CaptureCue) {
        guard cue != state else { return }
        cue = state
        onCue?(state)
    }

    func confirmHold() {
        guard active else { return }
        holdConfirmed = true
        onset?.confirm()
        if hasRecordedFrame && cue != .position { signal(.recording) }
    }

    func release() {
        needsRelease = false
        guard active else { return }
        if cue == .warming { cancelTake(); return }
        endCapture(automatic: false)
    }

    func receive(_ event: ReaderEvent) {
        guard !disposed, active || processing else { return }
        guard ["partial", "pending", "final", "boundary", "reset"].contains(event.event) else { return }
        result.consume(event)
        if page == .playground {
            let complete = processing && result.complete
            reader.preview(result.caption) { [weak self] caption in
                guard let self, !self.disposed, self.active || self.processing else { return }
                self.transcript = caption
                if complete {
                    self.finishReading()
                    self.message = caption.isEmpty ? "I couldn’t read that." : ""
                }
            }
            return
        }
        // A natural pause ends one guided phrase. A partial guess never passes.
        if page == .prompt, active, holdConfirmed, result.endedPhrase {
            endCapture(automatic: true)
        }
        resolve()
    }

    private func endCapture(automatic: Bool) {
        guard active else { return }
        needsRelease = automatic
        processing = true
        onFinish?()
        stopCamera()
        reading?.finish()
        if !recordsClip { recorder.cancel() }
        else if pendingClip == nil { recorder.finish() }
        timeout(after: 20, message: "I couldn’t finish reading that. Try again.")
    }

    // If enabled, clip encoding can finish before or after recognition.
    private func resolve() {
        guard page == .prompt, processing, result.complete, !recordsClip || pendingClip != nil else { return }
        let clip = pendingClip
        pendingClip = nil
        // Match only the reader's original words. Punctuation is for the
        // participant's feedback and never contributes to a training label.
        let words = result.transcript
        guard PracticeMatch.matches(words, phrase: phrase) else {
            if let clip { Self.discard(clip) }
            reader.preview(words) { [weak self] caption in
                guard let self, !self.disposed, self.processing else { return }
                self.finishReading()
                self.transcript = caption
                self.message = caption.isEmpty ? "I couldn’t read that." : "I read “\(caption)”"
            }
            return
        }
        finishReading()
        message = ""
        if let clip {
            accepted.append((phrase, clip))
            included.insert(phrase.id)
        }
        matched = true
        transcript = ""
        if index + 1 < phrases.count { index += 1 }
        else if training {
            invite = uploader.invite
            consent = false
            page = .share
        } else { page = .complete }
    }

    private func stopCamera() {
        onset?.discard()
        if onset != nil {
            camera.onJPEG = nil
            camera.stop()
            onset = nil
        }
        cue = nil
        onCue?(nil)
        pose = .rest
    }

    private func finishReading() {
        watchdog?.cancel()
        reading?.cancel()
        reading = nil
        result = PracticeReadingResult()
        processing = false
    }

    private func clearFeedback() {
        if !needsPermission { message = "" }
        transcript = ""
        matched = false
    }

    private func fail(_ reason: String) {
        let held = active || needsRelease
        cancelTake()
        needsRelease = held
        message = reason
    }

    func cancelTake() {
        needsRelease = false
        guard active || processing else { return }
        if active { stopCamera() }
        recorder.cancel()
        finishReading()
        if let pendingClip { Self.discard(pendingClip) }
        pendingClip = nil
        clearFeedback()
    }

    func share() {
        guard canShare, !disposed else { return }
        let clips = accepted.filter { included.contains($0.phrase.id) }
        guard !clips.isEmpty else { return }
        message = ""
        uploader.invite = cleanInvite
        sending = true
        upload = Task { @MainActor [weak self,uploader] in
            do {
                try await uploader.send(clips)
                guard let self, !self.disposed else { return }
                self.invite = ""
                self.uploadUncertain = false
                self.sharedCount = clips.count
                self.clearFiles()
                self.page = .finished
            } catch {
                if error is PracticeUpload.MissingConfirmation { self?.uploadUncertain = true }
                self?.message = error.localizedDescription
            }
            self?.sending = false
        }
    }

    func dispose() {
        disposed = true
        cancelTake()
        recorder.cancel()
        upload?.cancel()
        clearFiles()
    }

    private static func discard(_ clip: PracticeClip) {
        try? FileManager.default.removeItem(at: clip.url)
    }

    private func clearFiles() {
        for take in accepted { Self.discard(take.clip) }
        training = false
        accepted = []
        included = []
        consent = false
        invite = ""
        transcript = ""
        message = ""
    }
}
