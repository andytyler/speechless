import Combine
import SwiftUI
import AVFoundation

struct Phrase: Identifiable {
    let id: Int
    var text: String
    var model: String
    var phase: String
    let time: Date
    var done: Bool { phase == "final" }
}

/// Bridges the camera delivery queue and main-thread shortcut decisions.
/// The only reader writes happen after the hold or double tap is confirmed.
final class CaptureOnset {
    // 400 ms at 30 fps, twice the normal 200 ms dwell.
    static let limit = 12
    private enum Phase { case provisional, confirmed, discarded }
    private let lock = NSLock()
    private let earliestUS: UInt64
    private let send: (Data, UInt64, Bool) -> Void
    private var phase = Phase.provisional
    private var buffer: [(Data, UInt64)] = []
    private var lastTimestamp: UInt64?
    private var admitted = 0
    var hasFirstFrame: Bool { lock.withLock { lastTimestamp != nil } }

    init(pressedAt: Double, send: @escaping (Data, UInt64, Bool) -> Void) {
        earliestUS = UInt64(ceil(pressedAt * 1_000_000))
        self.send = send
    }

    /// Returns true for exactly the first retained sample.
    func receive(_ data: Data, timestampUS: UInt64) -> Bool {
        lock.withLock {
            guard phase != .discarded, timestampUS >= earliestUS,
                  (6...8_000_000).contains(data.count) else { return false }
            if let lastTimestamp, timestampUS <= lastTimestamp { return false }
            let first = lastTimestamp == nil
            if phase == .provisional {
                guard buffer.count < Self.limit else { return false }
                buffer.append((data, timestampUS))
            } else {
                send(data, timestampUS, admitted < Self.limit)
            }
            admitted += 1
            lastTimestamp = timestampUS
            return first
        }
    }

    func confirm() {
        lock.withLock {
            guard phase == .provisional else { return }
            for (data, time) in buffer { send(data, time, true) }
            buffer.removeAll()
            phase = .confirmed
        }
    }

    func discard() {
        lock.withLock {
            phase = .discarded
            buffer.removeAll()
            lastTimestamp = nil
        }
    }
}

final class Studio: ObservableObject {
    let reader = Reader()
    private(set) lazy var camera = Camera()
    var onEvent: ((ReaderEvent) -> Void)?
    var onReplayEnd: (() -> Void)?
    var onFirstFrame: (() -> Void)?
    private var onset: CaptureOnset?
    var preparing: Bool { onset != nil && !cameraRequested }
    var hasFirstFrame: Bool { onset?.hasFirstFrame ?? false }
    @Published var ready = false
    @Published var failed = false
    @Published var warning = ""
    @Published var phrases: [Phrase] = []
    @Published var llm = "off"
    @Published var active = false
    @Published var found = false
    @Published var motion = 0.0
    @Published var cameraRequested = false
    @Published var replay: Replay?
    private var started = false
    private var cancelCamera: Any?
    var live: Bool { cameraRequested || replay != nil }

    func boot() {
        guard !started else { return }
        started = true
        signal(SIGPIPE, SIG_IGN)
        reader.receive = { [weak self] event in self?.consume(event) }

        cancelCamera = camera.$error.compactMap { $0 }.receive(on:DispatchQueue.main).sink { [weak self] text in
            guard let self, self.camera.error == text else { return }
            if self.preparing { self.discardPreparation() }
            else if self.cameraRequested { self.stop() }
            self.warning = text
        }
        restart()
    }
    func restart() {
        stop(1)
        ready = false; failed = false; llm = "off"; warning = ""
        do { try reader.start() }
        catch { failed = true; warning = error.localizedDescription }
    }
    func prepareCapture(at pressedAt: Double) {
        guard ready, !live, onset == nil else { return }
        let gate = CaptureOnset(pressedAt: pressedAt) { [weak reader] data, timestampUS, early in
            reader?.frame(data, timestampUS: timestampUS, onset: early)
        }
        onset = gate
        camera.onJPEG = { [weak self, weak gate] data, timestampUS in
            guard let gate, gate.receive(data, timestampUS: timestampUS) else { return }
            DispatchQueue.main.async {
                guard let self, self.onset === gate else { return }
                self.onFirstFrame?()
            }
        }
        camera.start()
    }
    func discardPreparation() {
        if preparing { closeCapture() }
    }
    private func closeCapture() {
        guard let onset else { return }
        camera.onJPEG = nil
        onset.discard()
        self.onset = nil
        camera.stop()
        cameraRequested = false
    }
    func toggle() {
        guard !live else { stop(); return }
        guard ready else { discardPreparation(); return }
        if onset == nil { prepareCapture(at: ProcessInfo.processInfo.systemUptime) }
        warning = ""
        cameraRequested = true
        // clear() has enqueued the reader reset. This synchronous handoff
        // orders the entire onset before any subsequently arriving frame.
        onset?.confirm()
    }
    func stop(_ opcode: UInt32 = 0) {
        closeCapture()
        replay?.cancel(); replay = nil
        if opcode == 1 { clear() }
        else if ready { reader.command(opcode) }
        active = false; motion = 0; found = false
    }
    func shutdown() {
        stop(1); reader.stop()
    }
    func clear() {
        if ready { reader.command(1) }
        phrases.removeAll()
        active = false
    }
    func play(_ url: URL) {
        guard ready else { return }
        stop()
        warning = ""
        let player = Replay()
        replay = player
        player.play(url) { [weak self, weak player] data, timestampUS in
            DispatchQueue.main.async {
                guard let self, let player, self.replay === player else { return }
                self.reader.frame(data, timestampUS: timestampUS)
            }
        } end: { [weak self, weak player] error in
            DispatchQueue.main.async {
                guard let self, let player, self.replay === player else { return }
                self.stop(5)
                self.onReplayEnd?()
                if let error { self.warning = error }
            }
        }
    }
    func consume(_ event: ReaderEvent) {
        defer { onEvent?(event) }
        let text = event.text ?? ""
        switch event.event {
        case "ready":
            ready = true
        case "reset": phrases.removeAll()
        case "llm":
            llm = text
            if llm == "failed" { warning = "FLARE-LLM couldn’t load. Using FLARE instead." }
        case "error", "status": warning = text
        case "exited":
            ready = false; failed = true
            if warning.isEmpty { warning = text }
            stop(1)
        case "face":
            guard live else { return }
            active = event.active ?? false; motion = event.motion ?? 0; found = event.found ?? false
        case "partial","pending","final":
            guard let id = event.id else { return }
            if event.event == "final" && text.isEmpty {
                phrases.removeAll { $0.id == id }
                return
            }
            let row = Phrase(id:id,text:text,model:event.model ?? "",phase:event.event,time:Date())
            if let i = phrases.firstIndex(where: { $0.id == id }) {
                phrases[i].text = text; phrases[i].model = row.model; phrases[i].phase = row.phase
            } else if row.phase != "final" { phrases.append(row) }
        default: break
        }
    }
}
