import Foundation

struct ReaderEvent: Decodable {
    let event: String
    var id: Int?
    var text: String?
    var model: String?
    var found: Bool?
    var active: Bool?
    var motion: Double?
    var x: Double?
    var y: Double?
}

final class Reader {
    var receive: ((ReaderEvent) -> Void)?
    var usePunctuation = true {
        didSet {
            guard usePunctuation != oldValue else { return }
            if !usePunctuation {
                lastPreview = nil
                finishFormat(nil)
            }
            // Boot sets the initial state via the environment. Later changes
            // warm or release the same worker before another hold starts.
            if process?.isRunning == true { command(usePunctuation ? 8 : 7) }
        }
    }
    // All formatting state lives on the main queue. There is one visible
    // caption at a time, and only its newest revision may reach the screen.
    private struct FormatRequest {
        let id: Int
        let source: String
        let live: Bool
        var publish: (String) -> Void
    }
    private var formatID = 0
    private var formatting: FormatRequest?
    private var lastPreview: (source: String, display: String)?
    private var process: Process?
    private let tx = DispatchQueue(label: "Speechless.writer", qos: .userInitiated)
    private let rx = DispatchQueue(label: "Speechless.reader", qos: .userInitiated)
    private let capacity = DispatchSemaphore(value: 3)
    // The first frames arrive as a burst when Option becomes a confirmed
    // hold. Do not let the live three-frame backpressure truncate that burst.
    private let onsetCapacity = DispatchSemaphore(value: CaptureOnset.limit)
    private var input: FileHandle?
    private var generation = 0
    // The camera submits JPEGs off-main. A change of owner or a finish must
    // enter the serial writer in the same critical section as frame admission.
    private let admission = NSLock()
    private var practice: PracticeReading?
    private var finishingPractice = false
    // Commands, lifecycle and event delivery run on main. live.py acknowledges
    // each reset in order, after invalidating work from the previous session.
    private var outstandingResets = 0
    private var suppressCleanup = false
    private var practiceReceive: ((ReaderEvent) -> Void)?

    init(input: FileHandle? = nil) {
        self.input = input
    }

    func start() throws {
        stop()
        let ticket = generation
        let base = URL.applicationSupportDirectory.appending(path: "Speechless", directoryHint: .isDirectory)
        guard let resources = Bundle.main.resourceURL else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let embedded = resources.appending(path:"Runtime/bin/python3")
        let engine = resources.appending(path:"Engine/live.py")
        let hasRuntime = FileManager.default.isExecutableFile(atPath: embedded.path)
        let distribution = Bundle.main.object(forInfoDictionaryKey:"SpeechlessEmbeddedRuntime") as? Bool == true
        // A damaged distribution must never launch code out of a writable
        // support folder. Source checkouts can still use setup_runtime.sh.
        guard !distribution || hasRuntime else { throw CocoaError(.fileReadCorruptFile) }
        let proc = Process()
        let source = Pipe(), sink = Pipe()
        proc.currentDirectoryURL = base
        var env = ProcessInfo.processInfo.environment
        if hasRuntime {
            proc.executableURL = embedded
            // Isolated mode excludes the working directory and user site packages.
            let start = "import os,runpy,sys; p=sys.argv[1]; sys.path.insert(0,os.path.dirname(p)); sys.argv=sys.argv[1:]; runpy.run_path(p,run_name='__main__')"
            proc.arguments = ["-I","-B","-u","-c",start,engine.path]
            env = env.filter { ["HOME","TMPDIR","LANG","LC_CTYPE","USER","LOGNAME","PATH","__CF_USER_TEXT_ENCODING"].contains($0.key) }
            env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        } else {
            let local = base.appending(path:"Runtime/bin/python3")
            let useLocal = FileManager.default.isExecutableFile(atPath:local.path)
            proc.executableURL = useLocal ? local : URL(fileURLWithPath:"/Library/Frameworks/Python.framework/Versions/3.12/bin/python3")
            proc.arguments = ["-B","-u",engine.path]
            env["PYTHONPATH"] = useLocal ? "" : base.path+"/flib:"+base.path+"/lib"
        }
        env["SPEECHLESS_PUNCTUATION"] = usePunctuation ? "1" : "0"
        env["SPEECHLESS_ASSETS"] = resources.appending(path: "FLARE", directoryHint: .isDirectory).path
        env["MPLCONFIGDIR"] = base.appendingPathComponent("mpl").path
        env["PYTORCH_ENABLE_MPS_FALLBACK"] = "1"
        env["OMP_NUM_THREADS"] = "5"
        proc.environment = env
        proc.standardInput = source
        proc.standardOutput = sink
        proc.standardError = FileHandle.standardError
        proc.terminationHandler = { [weak self] p in
            DispatchQueue.main.async {
                guard let self, self.generation == ticket else { return }
                self.route(ReaderEvent(event: "exited", text: "The local reader stopped (code \(p.terminationStatus)). Restart it to continue."))
            }
        }
        try proc.run()
        process = proc
        tx.async { self.input = source.fileHandleForWriting }
        let out = sink.fileHandleForReading
        rx.async { [weak self] in
            var buffer = Data()
            let decoder = JSONDecoder()
            // The reader stays alive between holds. Drain Foundation's
            // temporary objects before blocking for the next batch of events.
            while true {
                let received = autoreleasepool {
                    let chunk = out.availableData
                    guard !chunk.isEmpty else { return false }
                    buffer.append(chunk)
                    while let ix = buffer.firstIndex(of: 10) {
                        let line = buffer[..<ix]
                        buffer.removeSubrange(...ix)
                        guard let event = try? decoder.decode(ReaderEvent.self, from: line) else { continue }
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.generation == ticket else { return }
                            self.route(event)
                        }
                    }
                    if buffer.isEmpty { buffer = Data() }
                    return true
                }
                if !received { break }
            }
        }
    }

    func route(_ event: ReaderEvent) {
        switch event.event {
        case "formatted":
            if event.id == formatting?.id { finishFormat(event.text) }
            return
        case "exited":
            stop()
            receive?(event)
            return
        case "ready", "status", "error":
            receive?(event)
            return
        case "reset":
            guard outstandingResets > 0 else { return }
            outstandingResets -= 1
        default: break
        }
        // Only the most recently requested session can still own the UI.
        // Ignore all buffered events up to its acknowledgement, even when
        // multiple retakes were requested before the first one arrived.
        guard outstandingResets == 0 else { return }
        if suppressCleanup {
            // live.py emits an empty face immediately after every reset.
            // Keep both cleanup events out of Studio and its paste pipeline.
            if event.event == "face" { suppressCleanup = false }
            return
        }
        if let practiceReceive { practiceReceive(event) }
        else { receive?(event) }
    }

    func beginPractice(_ receive: @escaping (ReaderEvent) -> Void) -> PracticeReading {
        let reading = PracticeReading(reader: self)
        reset(to: reading, receive: receive)
        return reading
    }

    func finishPractice(_ reading: PracticeReading) {
        admission.withLock {
            guard practice === reading, !finishingPractice else { return }
            finishingPractice = true
            tx.async { self.write(5, Data()) }
        }
    }

    func cancelPractice(_ reading: PracticeReading) {
        guard practice === reading else { return }
        reset(cleanup: true)
    }

    private func reset(to reading: PracticeReading? = nil, receive: ((ReaderEvent) -> Void)? = nil,
                       cleanup: Bool = false) {
        formatting = nil
        lastPreview = nil
        outstandingResets += 1
        suppressCleanup = cleanup
        practiceReceive = receive
        admission.withLock {
            practice = reading
            finishingPractice = false
            tx.async { self.write(1, Data()) }
        }
    }

    func frame(_ data: Data, timestampUS: UInt64? = nil, onset: Bool = false, from reading: PracticeReading? = nil) {
        admission.lock()
        defer { admission.unlock() }
        guard practice === reading, !finishingPractice else { return }
        let slots = onset ? onsetCapacity : capacity
        guard (6...8_000_000).contains(data.count), slots.wait(timeout: .now()) == .success else { return }
        tx.async {
            defer { slots.signal() }
            self.write(UInt32(data.count), data, timestampUS: timestampUS)
        }
    }
    func command(_ opcode: UInt32) {
        // Only punctuation changes are global across the two camera paths.
        switch opcode {
        case 0, 1, 4, 5: guard practice == nil else { return }
        case 7, 8: break
        default: return
        }
        if opcode == 1 { reset() }
        else { tx.async { self.write(opcode, Data()) } }
    }

    /// A draft is only for display. Never let a late preview interrupt a paste.
    func preview(_ text: String, completion: @escaping (String) -> Void) {
        guard formatting?.live != false else { return }
        if formatting?.source == text {
            // A pending or final event often repeats the last partial verbatim.
            formatting?.publish = completion
            return
        }
        requestFormat(text, live: true, completion: completion)
    }

    /// Only a completed dictation can enter the paste pipeline.
    func format(_ text: String, completion: @escaping (String) -> Void) {
        guard practice == nil else { completion(text); return }
        requestFormat(text, live: false, completion: completion)
    }

    private func requestFormat(_ text: String, live: Bool, completion: @escaping (String) -> Void) {
        formatting = nil
        let cached = lastPreview
        lastPreview = nil
        guard usePunctuation, !text.isEmpty else { completion(text); return }
        if let cached, cached.source == text {
            if live { lastPreview = cached }
            completion(cached.display)
            return
        }
        formatID += 1
        let id = formatID
        guard let body = try? JSONSerialization.data(withJSONObject: ["id": id, "text": text]),
              body.count <= 1_048_576 else { completion(text); return }
        formatting = FormatRequest(id: id, source: text, live: live, publish: completion)
        tx.async {
            var bytes = Data()
            withUnsafeBytes(of: UInt32(body.count).bigEndian) { bytes.append(contentsOf: $0) }
            bytes.append(body)
            self.write(6, bytes)
        }
        // Show the original draft if the local worker stalls. Never hold a
        // caption until the next model update, typically ~460 ms later.
        DispatchQueue.main.asyncAfter(deadline: .now() + (live ? 0.12 : 0.6)) { [weak self] in
            if self?.formatting?.id == id { self?.finishFormat(nil) }
        }
    }

    private func finishFormat(_ candidate: String?) {
        guard let request = formatting else { return }
        formatting = nil
        guard let candidate, Self.sameWords(request.source, candidate) else {
            request.publish(request.source)
            return
        }
        if request.live { lastPreview = (request.source, candidate) }
        request.publish(candidate)
    }

    static func sameWords(_ original: String, _ formatted: String) -> Bool {
        // Strip only sentence marks on the outside of words. This preserves
        // apostrophes, hyphens, decimals, URLs and the order of all tokens.
        func words(_ text: String) -> [String] {
            text.lowercased().split(whereSeparator: { $0.isWhitespace }).map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,?!"))
            }
        }
        return !formatted.isEmpty && words(original) == words(formatted)
    }
    private func write(_ length: UInt32, _ payload: Data, timestampUS: UInt64? = nil) {
        // The high bit announces an eight-byte source PTS before the JPEG.
        // The count covers the JPEG alone. Commands and legacy frames stay unchanged.
        let header = timestampUS == nil ? length : length | 0x8000_0000
        var bytes = Data(capacity: 12 + payload.count)
        withUnsafeBytes(of: header.bigEndian) { bytes.append(contentsOf: $0) }
        if let timestampUS {
            withUnsafeBytes(of: timestampUS.bigEndian) { bytes.append(contentsOf: $0) }
        }
        bytes.append(payload)
        do { try input?.write(contentsOf: bytes) } catch { input = nil }
    }
    func stop() {
        generation += 1
        formatting = nil
        lastPreview = nil
        let p = process
        process = nil
        outstandingResets = 0
        suppressCleanup = false
        practiceReceive = nil
        admission.withLock {
            practice = nil
            finishingPractice = false
            tx.async { try? self.input?.close(); self.input = nil }
        }
        if let p, p.isRunning { p.terminate() }
    }
}
