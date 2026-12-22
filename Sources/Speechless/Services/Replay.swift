import AVFoundation
import AppKit
import CoreImage

/// Read only the video track and deliver frames at their original times.
final class Replay {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.withLock { stopped = true } }

    func play(_ url: URL, frame: @escaping (Data, UInt64) -> Void, end: @escaping (String?) -> Void) {
        Task.detached(priority: .userInitiated) { [self] in
            do {
                let asset = AVURLAsset(url: url)
                guard let track = try await asset.loadTracks(withMediaType: .video).first else { end("Choose a file with a video track."); return }
                let transform = try await track.load(.preferredTransform)
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
                output.alwaysCopiesSampleData = false
                reader.add(output)
                guard reader.startReading() else { end("This video can’t be opened."); return }
                let context = CIContext(options: [.cacheIntermediates:false])
                let space = CGColorSpaceCreateDeviceRGB()
                var offset: Double?
                var last = -1.0
                while !lock.withLock({ stopped }), let sample = output.copyNextSampleBuffer() {
                    guard let timestampUS = sample.presentationMicroseconds else { continue }
                    let t = Double(timestampUS) / 1_000_000
                    guard t-last > 0.028 else { continue }
                    last = t
                    if offset == nil { offset = ProcessInfo.processInfo.systemUptime - t }
                    let wait = offset! + t - ProcessInfo.processInfo.systemUptime
                    if wait > 0 { try await Task.sleep(nanoseconds: UInt64(min(wait, 1.0)*1e9)) }
                    guard !lock.withLock({ stopped }), let pix = CMSampleBufferGetImageBuffer(sample) else { break }
                    autoreleasepool {
                        let ci = CIImage(cvPixelBuffer:pix).transformed(by:transform)
                        let scale = min(1,1280/max(ci.extent.width,ci.extent.height))
                        if let data = context.jpegRepresentation(of:ci.transformed(by:.init(scaleX:scale,y:scale)),colorSpace:space,options:[CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String):0.9]) { frame(data, timestampUS) }
                    }
                }
                if !lock.withLock({ stopped }) { end(reader.error?.localizedDescription) }
            } catch { end(error.localizedDescription) }
        }
    }
}
