import AVFoundation
import Combine
import CoreImage
import SwiftUI

extension CMSampleBuffer {
    /// Use the presentation clock before JPEG encoding, queuing or inference.
    var presentationMicroseconds: UInt64? {
        let time = CMSampleBufferGetPresentationTimeStamp(self)
            .convertScale(1_000_000, method: .roundHalfAwayFromZero)
        guard time.isNumeric, time.value >= 0 else { return nil }
        return UInt64(time.value)
    }
}

/// The preview is mirrored independently of the images delivered to the local reader.
final class Camera: NSObject, ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var error: String?
    @Published var devices: [AVCaptureDevice] = []
    @Published private(set) var selectedID = ""

    fileprivate let session = AVCaptureSession()
    private let configuration = DispatchQueue(label: "Speechless.camera.session", qos: .userInitiated)
    private let frames = DispatchQueue(label: "Speechless.camera.frames", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let lock = NSLock()
    private var handler: ((Data, UInt64) -> Void)?
    private var activeOutput: AVCaptureVideoDataOutput?
    private var request = 0
    // Access only on configuration. A stopped session can reuse its graph
    // without keeping the device running between presses.
    private var configured: (device: String, output: AVCaptureVideoDataOutput)?
    private var wantsCamera = false
    private var subscriptions = Set<AnyCancellable>()

    var onJPEG: ((Data, UInt64) -> Void)? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }

    override init() {
        super.init()
        refreshDevices()
        let center = NotificationCenter.default
        center.publisher(for: AVCaptureDevice.wasConnectedNotification)
            .merge(with: center.publisher(for: AVCaptureDevice.wasDisconnectedNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshDevices() }
            .store(in: &subscriptions)
        center.publisher(for: AVCaptureSession.runtimeErrorNotification, object: session)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, self.wantsCamera else { return }
                let issue = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
                self.fail(issue?.localizedDescription ?? "The camera stopped. Try starting it again.")
            }
            .store(in: &subscriptions)
    }

    private func refreshDevices() {
        devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified
        ).devices
        guard !devices.contains(where: { $0.uniqueID == selectedID }) else { return }
        if wantsCamera && !selectedID.isEmpty {
            fail("The camera disconnected. Choose a camera and start again.")
        }
        selectedID = devices.first?.uniqueID ?? ""
    }

    func select(_ id: String) {
        guard selectedID != id, devices.contains(where: { $0.uniqueID == id }) else { return }
        selectedID = id
        error = nil
        if wantsCamera { start() }
    }

    func start() {
        let token = resetOutput()
        wantsCamera = true
        error = nil
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            connect(token)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.request == token else { return }
                    if granted { self.connect(token) }
                    else { self.fail(Self.permissionMessage) }
                }
            }
        default:
            fail(Self.permissionMessage)
        }
    }

    private static let permissionMessage =
        "Allow camera access for Speechless in System Settings → Privacy & Security → Camera."

    private func resetOutput() -> Int {
        lock.withLock {
            request &+= 1
            activeOutput = nil
            return request
        }
    }

    private func connect(_ token: Int) {
        if devices.isEmpty { refreshDevices() }
        guard let device = devices.first(where: { $0.uniqueID == selectedID }) else {
            fail("No camera found. Connect a camera and try again.")
            return
        }
        configuration.async { [weak self] in
            guard let self, self.lock.withLock({ self.request == token }) else { return }
            do {
                let output: AVCaptureVideoDataOutput
                if let cached = self.configured, cached.device == device.uniqueID {
                    output = cached.output
                } else {
                    self.disconnect()
                    output = try self.configure(device)
                    self.configured = (device.uniqueID, output)
                }
                // Some cameras deliver their first samples inside startRunning.
                // Only admit them for the press that requested this session.
                guard self.lock.withLock({
                    guard self.request == token else { return false }
                    self.activeOutput = output
                    return true
                }) else { return }
                self.session.startRunning()
                let started = self.session.isRunning
                DispatchQueue.main.async {
                    guard self.request == token else { return }
                    guard started else {
                        self.fail("Couldn’t start this camera. Choose another camera or try again.")
                        return
                    }
                    self.running = true
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.request == token else { return }
                    self.fail(error.localizedDescription)
                }
            }
        }
    }

    // Only the configuration queue touches the session's inputs, outputs and running state.
    private func configure(_ device: AVCaptureDevice) throws -> AVCaptureVideoDataOutput {
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { throw CameraFailure.unsupported }
        session.addInput(input)
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        guard session.canAddOutput(output) else { throw CameraFailure.unsupported }
        session.addOutput(output)
        guard let link = output.connection(with: .video) else { throw CameraFailure.unsupported }
        if link.isVideoMirroringSupported {
            link.automaticallyAdjustsVideoMirroring = false
            link.isVideoMirrored = false
        }
        if link.isVideoMinFrameDurationSupported {
            link.videoMinFrameDuration = CMTime(value: 1, timescale: 30)
        }
        output.setSampleBufferDelegate(self, queue: frames)
        return output
    }

    func stop() {
        _ = resetOutput()
        wantsCamera = false
        running = false
        configuration.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    private func disconnect() {
        configured = nil
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        for output in session.outputs { session.removeOutput(output) }
        for input in session.inputs { session.removeInput(input) }
        session.commitConfiguration()
    }

    private func fail(_ message: String) {
        stop()
        configuration.async { [weak self] in self?.disconnect() }
        error = message
    }

    private enum CameraFailure: LocalizedError {
        case unsupported
        var errorDescription: String? { "This camera doesn’t support video capture. Try another camera." }
    }
}

extension Camera: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let token = lock.withLock({ output === activeOutput && handler != nil ? request : nil }),
              let clock = session.synchronizationClock,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // Match CGEvent.timestamp's monotonic host clock, including when an
        // external camera uses its own presentation clock.
        let pts = CMSyncConvertTime(CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                                    from: clock, to: CMClockGetHostTimeClock())
            .convertScale(1_000_000, method: .roundTowardZero)
        guard pts.isNumeric, pts.value >= 0 else { return }
        let timestampUS = UInt64(pts.value)
        autoreleasepool {
            var image = CIImage(cvPixelBuffer: pixelBuffer)
            if image.extent.width > 1280 {
                let factor = 1280 / image.extent.width
                image = image.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
            }
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            guard let data = context.jpegRepresentation(of: image, colorSpace: colorSpace,
                                                        options: [quality: 0.9]) else { return }
            // Enqueue the last frame before stop() can clear the handler and flush.
            lock.withLock {
                if output === activeOutput && request == token { handler?(data, timestampUS) }
            }
        }
    }
}

struct CameraPreview: NSViewRepresentable {
    @ObservedObject var camera: Camera

    final class Preview: NSView {
        let preview = AVCaptureVideoPreviewLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = true
            preview.videoGravity = .resizeAspectFill
            layer?.addSublayer(preview)
        }

        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            preview.frame = bounds
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> Preview { Preview(frame: .zero) }

    func updateNSView(_ view: Preview, context: Context) {
        if view.preview.session !== camera.session { view.preview.session = camera.session }
        guard camera.running, let link = view.preview.connection, link.isVideoMirroringSupported else { return }
        link.automaticallyAdjustsVideoMirroring = false
        link.isVideoMirrored = true
    }

    static func dismantleNSView(_ view: Preview, coordinator: ()) {
        view.preview.session = nil
    }
}
