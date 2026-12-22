import AVFoundation
import CoreImage
import Vision

struct PracticeClip {
    let url: URL
    let duration: Double
    let frameCount: Int
    let width: Int
    let height: Int
    let fps: Double
}

/// Explicit practice takes only. The caller owns the file after a successful completion.
final class PracticeRecorder {
    var onTracking: ((Bool, String) -> Void)?
    var onFirstFrame: (() -> Void)?
    var onPose: ((LipPose) -> Void)?
    var onComplete: ((Result<PracticeClip, Error>) -> Void)?

    private let queue = DispatchQueue(label: "Speechless.practice", qos: .userInitiated)
    // Cold first-use Vision and encoder setup can span several camera frames.
    // Buffer at most one second of in-flight JPEGs, only after explicit begin().
    private let capacity = DispatchSemaphore(value: 30)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let lock = NSLock()
    private var generation = 0
    private var accepting = false

    // Only touched on the serial processing queue.
    private var take: PracticeTake?
    private var previous: MouthCrop?
    private var lastHint: String?
    private var trackingOnly = false
    private var lastTrackedPTS: UInt64?

    static func removeStaleFiles() {
        let dir = PracticeTake.directory
        guard let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in urls where url.pathExtension == "mp4" && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func begin(captureClip: Bool = true) {
        lock.withLock {
            generation &+= 1
            accepting = true
            let id = generation
            queue.async { [weak self] in
                guard let self, self.isCurrent(id) else { return }
                self.reset()
                do {
                    self.trackingOnly = !captureClip
                    if captureClip { self.take = try PracticeTake() }
                    self.queue.asyncAfter(deadline: .now() + 4) { [weak self] in
                        guard let self, self.isCurrent(id), self.take != nil || self.trackingOnly,
                              self.lastTrackedPTS == nil else { return }
                        self.fail(.noFace, id: id)
                    }
                } catch { self.fail(.encoder, id: id) }
            }
        }
    }

    func ingest(_ jpeg: Data, timestampUS: UInt64) {
        lock.withLock {
            guard accepting, capacity.wait(timeout: .now()) == .success else { return }
            let id = generation
            queue.async { [weak self, capacity] in
                defer { capacity.signal() }
                guard let self, self.isCurrent(id), self.take != nil || self.trackingOnly else { return }
                autoreleasepool { self.process(jpeg, timestampUS, id: id) }
            }
        }
    }

    func finish() {
        lock.withLock {
            guard accepting else { return }
            accepting = false
            let id = generation
            // Drain just the frames submitted before release.
            queue.async { [weak self] in self?.finalize(id) }
        }
    }

    func cancel() {
        lock.withLock {
            generation &+= 1
            accepting = false
            queue.async { [weak self] in self?.reset() }
        }
    }

    private func isCurrent(_ id: Int) -> Bool { lock.withLock { id == generation } }

    private func reset() {
        take = nil
        previous = nil
        lastHint = nil
        trackingOnly = false
        lastTrackedPTS = nil
    }

    private func notify(_ id: Int, _ action: @escaping (PracticeRecorder) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(id) else { return }
            action(self)
        }
    }

    private func tracking(_ issue: PracticeIssue?, id: Int) {
        let hint = issue?.localizedDescription ?? "In frame"
        guard hint != lastHint else { return }
        lastHint = hint
        notify(id) { $0.onTracking?(issue == nil, hint) }
    }

    private func process(_ data: Data, _ pts: UInt64, id: Int) {
        if let first = take?.stats.timestamps.first, pts >= first, pts - first >= 10_000_000 {
            finalize(id)
            return
        }
        do {
            guard let source = CIImage(data: data) else { throw PracticeIssue.noFace }
            let crop = try MouthCrop(source: source, previous: previous)
            previous = crop
            if let take {
                let image = source.transformed(by: crop.transform).cropped(to: MouthCrop.bounds)
                try take.append(image, pts: pts, opening: crop.opening, context: context)
            }
            tracking(nil, id: id)
            if lastTrackedPTS == nil {
                notify(id) { $0.onFirstFrame?() }
                if !trackingOnly {
                    queue.asyncAfter(deadline: .now() + 10) { [weak self] in self?.finalize(id) }
                }
            }
            lastTrackedPTS = pts
            let pose = crop.pose
            notify(id) { $0.onPose?(pose) }
        } catch let issue as PracticeIssue {
            previous = nil
            if issue == .noFace || issue == .position {
                tracking(issue, id: id)
                if let last = lastTrackedPTS, pts > last, pts - last > 180_000 {
                    fail(.trackingLost, id: id)
                }
            } else {
                fail(issue, id: id)
            }
        } catch { fail(.encoder, id: id) }
    }

    private func fail(_ reason: PracticeIssue, id: Int) {
        lock.withLock { if generation == id { accepting = false } }
        reset()
        notify(id) { $0.onComplete?(.failure(reason)) }
    }

    private func finalize(_ id: Int) {
        guard isCurrent(id) else { return }
        guard let take else { reset(); return }
        lock.withLock { if generation == id { accepting = false } }
        reset()
        do {
            let clip = try take.stats.clip(at: take.url)
            take.finish(duration: clip.duration) { [weak self] success in
                DispatchQueue.main.async {
                    guard let self, self.isCurrent(id), let complete = self.onComplete else { return }
                    guard success else { complete(.failure(PracticeIssue.encoder)); return }
                    take.delivered = true
                    complete(.success(clip))
                }
            }
        } catch {
            notify(id) { $0.onComplete?(.failure(error)) }
        }
    }
}

enum PracticeIssue: LocalizedError {
    case noFace, multiple, position, tooShort, trackingLost, movement, frameRate, encoder

    var errorDescription: String? {
        switch self {
        case .noFace: return "Face the camera in good light and try again."
        case .multiple: return "Keep just one person in view."
        case .position: return "Move closer and centre your face."
        case .tooShort: return "Hold through the whole phrase, then release."
        case .trackingLost: return "Keep your mouth in view for the whole phrase."
        case .movement: return "We missed the movement. Try saying the words very quietly."
        case .frameRate: return "Too few clear frames. Try again in brighter light."
        case .encoder: return "Couldn’t save this take. Please try again."
        }
    }
}

private struct MouthCrop {
    static let bounds = CGRect(x: 0, y: 0, width: 256, height: 160)
    let center: CGPoint
    let spacing: CGFloat
    let roll: CGFloat
    let transform: CGAffineTransform
    let opening: Double
    let pose: LipPose

    init(source: CIImage, previous: MouthCrop?) throws {
        let handler = VNImageRequestHandler(ciImage: source)
        let faces = VNDetectFaceRectanglesRequest()
        try handler.perform([faces])
        guard let observations = faces.results, !observations.isEmpty else { throw PracticeIssue.noFace }
        guard observations.count == 1 else { throw PracticeIssue.multiple }
        let query = VNDetectFaceLandmarksRequest()
        query.inputFaceObservations = observations
        try handler.perform([query])
        guard let face = query.results?.first, let marks = face.landmarks,
              let mouth = marks.outerLips, let inner = marks.innerLips,
              let left = marks.leftEye, let right = marks.rightEye else { throw PracticeIssue.noFace }
        let size = source.extent.size
        func box(_ region: VNFaceLandmarkRegion2D) -> CGRect {
            region.pointsInImage(imageSize: size).reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        }
        let eyes = [box(left), box(right)].sorted { $0.midX < $1.midX }
        let lips = box(mouth)
        let dx = eyes[1].midX - eyes[0].midX
        let dy = eyes[1].midY - eyes[0].midY
        let span = hypot(dx, dy)
        guard span.isFinite, dx >= 54, lips.width >= 32, lips.width < 1.4 * span,
              abs(atan2(dy, dx)) < 0.5, abs(face.yaw?.doubleValue ?? 0) < 0.62 else { throw PracticeIssue.position }

        // Anchor scale to eye spacing, never the changing shape of the lips.
        // Bound lag so a quick head movement cannot expose another facial region.
        func smooth(_ current: CGFloat, _ prior: CGFloat?, limit: CGFloat) -> CGFloat {
            current + min(limit, max(-limit, ((prior ?? current) - current) * 0.55))
        }
        center = CGPoint(x: smooth(lips.midX, previous?.center.x, limit: span*0.05),
                         y: smooth(lips.midY, previous?.center.y, limit: span*0.05))
        spacing = smooth(span, previous?.spacing, limit: span*0.03)
        roll = smooth(atan2(dy, dx), previous?.roll, limit: 0.04)
        let bounds = Self.bounds
        let scale = bounds.width / (1.78 * spacing)
        let matrix = CGAffineTransform(translationX: bounds.midX, y: bounds.midY)
            .scaledBy(x: scale, y: scale).rotated(by: -roll)
            .translatedBy(x: -center.x, y: -center.y)
        // Validate the transformed geometry on EVERY frame, including smoothed
        // frames. An invalid observation never falls back to a previous crop.
        guard source.extent.contains(bounds.applying(matrix.inverted())),
              bounds.contains(lips.applying(matrix)),
              eyes.allSatisfy({ $0.applying(matrix).minY > bounds.maxY + 12 }) else { throw PracticeIssue.position }
        func alignedBox(_ region: VNFaceLandmarkRegion2D) -> CGRect {
            region.pointsInImage(imageSize: size).reduce(CGRect.null) {
                $0.union(CGRect(origin: $1.applying(matrix), size: .zero))
            }
        }
        let aperture = alignedBox(inner)
        guard !aperture.isNull else { throw PracticeIssue.position }
        let unit = spacing * scale
        transform = matrix
        opening = aperture.height / unit
        pose = .measured(span: alignedBox(mouth).width / unit, gap: opening, innerSpan: aperture.width / unit)
    }
}

struct PracticeStats {
    private(set) var timestamps = [UInt64]()
    private var openings = [Double]()

    mutating func record(pts: UInt64, opening: Double) throws {
        if let prior = timestamps.last {
            guard pts > prior, pts - prior <= 180_000 else { throw PracticeIssue.trackingLost }
        }
        guard opening.isFinite else { throw PracticeIssue.trackingLost }
        timestamps.append(pts)
        openings.append(opening)
    }

    func clip(at url: URL) throws -> PracticeClip {
        guard let first = timestamps.first, let last = timestamps.last else { throw PracticeIssue.noFace }
        let duration = Double(last - first) / 1e6
        guard duration >= 0.75 else { throw PracticeIssue.tooShort }
        let fps = Double(timestamps.count - 1) / duration
        guard fps >= 19.5 else { throw PracticeIssue.frameRate }
        let sorted = openings.sorted()
        let margin = sorted.count / 10
        guard sorted[sorted.count - margin - 1] - sorted[margin] >= 0.025 else { throw PracticeIssue.movement }
        return PracticeClip(url: url, duration: min(10, duration + 1 / fps), frameCount: timestamps.count,
                            width: Int(MouthCrop.bounds.width), height: Int(MouthCrop.bounds.height), fps: fps)
    }
}

final class PracticeTake {
    static let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SpeechlessPractice", isDirectory: true)
    let url: URL
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private(set) var stats = PracticeStats()
    var delivered = false

    init() throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        url = Self.directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let width = Int(MouthCrop.bounds.width), height = Int(MouthCrop.bounds.height)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 2_000_000, AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoAllowFrameReorderingKey: false, AVVideoMaxKeyFrameIntervalKey: 30
            ]
        ])
        input.expectsMediaDataInRealTime = true
        input.mediaTimeScale = 1_000_000
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ])
        guard writer.canAdd(input) else { throw PracticeIssue.encoder }
        writer.add(input)
        guard writer.startWriting() else { throw PracticeIssue.encoder }
        writer.startSession(atSourceTime: .zero)
    }

    func append(_ crop: CIImage, pts: UInt64, opening: Double, context: CIContext) throws {
        try stats.record(pts: pts, opening: opening)
        var buffer: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool,
              CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
              let buffer, input.isReadyForMoreMediaData else { throw PracticeIssue.encoder }
        context.render(crop, to: buffer)
        let time = CMTime(value: Int64(pts - (stats.timestamps.first ?? pts)), timescale: 1_000_000)
        guard adaptor.append(buffer, withPresentationTime: time) else { throw PracticeIssue.encoder }
    }

    func finish(duration: Double, completion: @escaping (Bool) -> Void) {
        writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: 1_000_000))
        input.markAsFinished()
        writer.finishWriting { [self] in
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            let bytes = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            guard writer.status == .completed, (1...6_000_000).contains(bytes) else { completion(false); return }
            do {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                completion(true)
            } catch { completion(false) }
        }
    }

    deinit {
        if writer.status == .writing { writer.cancelWriting() }
        if !delivered { try? FileManager.default.removeItem(at: url) }
    }
}
