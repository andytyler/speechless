import AVFoundation
import CoreImage
import XCTest
@testable import Speechless

final class PracticeRecorderTests: XCTestCase {
    private let unused = URL(fileURLWithPath: "/unused.mp4")

    private func samples(count: Int, interval: UInt64, moving: Bool = true) throws -> PracticeStats {
        var stats = PracticeStats()
        for i in 0..<count {
            let opening = moving && i % 7 < 3 ? 0.2 : 0.01
            try stats.record(pts: 9_000_000_000 + UInt64(i)*interval, opening: opening)
        }
        return stats
    }

    func testMeasuredArticulationOpensAndNarrowsWithoutExposingLandmarks() {
        let closed = LipPose.measured(span: 0.82, gap: 0.009, innerSpan: 0.55)
        let rounded = LipPose.measured(span: 0.63, gap: 0.20, innerSpan: 0.32)
        XCTAssertEqual(closed.opening, 0)
        XCTAssertGreaterThan(rounded.opening, closed.opening)
        XCTAssertGreaterThan(rounded.roundness, closed.roundness)
        XCTAssertLessThan(rounded.width, closed.width)
        let extreme = LipPose(width: .nan, opening: -1, roundness: 2)
        XCTAssertEqual(extreme, LipPose(width: 0, opening: 0, roundness: 1))
    }

    func testEncodedMovieContainsOnlyTheCroppedVideoTrack() async throws {
        // Exercise the same writer used by practice with a generated shape.
        // No camera permission, face fixture or remote endpoint is needed.
        let take = try PracticeTake()
        defer { try? FileManager.default.removeItem(at: take.url) }
        let context = CIContext(options: [.cacheIntermediates: false])
        let background = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 256, height: 160))
        for i in 0..<25 {
            let height = 4 + i % 8
            let bar = CIImage(color: .white).cropped(to: CGRect(x: 78, y: 80, width: 100, height: height))
            try take.append(bar.composited(over: background), pts: UInt64(i)*40_000,
                            opening: Double(height)/100, context: context)
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        let clip = try take.stats.clip(at: take.url)
        let ok = await withCheckedContinuation { continuation in
            take.finish(duration: clip.duration) { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(ok)
        let asset = AVURLAsset(url: clip.url)
        let tracks = try await asset.load(.tracks)
        XCTAssertEqual(tracks.map(\.mediaType), [.video])
        let video = try XCTUnwrap(tracks.first)
        let size = try await video.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 256, height: 160))
        let formats = try await video.load(.formatDescriptions)
        XCTAssertEqual(formats.first?.mediaSubType, .h264)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 1, accuracy: 0.02)
        let attributes = try FileManager.default.attributesOfItem(atPath: clip.url.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testTimingUsesCaptureTimestampsAtDifferentFrameRates() throws {
        let normal = try samples(count: 50, interval: 40_000).clip(at: unused)
        XCTAssertEqual(normal.frameCount, 50)
        XCTAssertEqual(normal.fps, 25, accuracy: 0.01)
        XCTAssertEqual(normal.duration, 2, accuracy: 0.001)
        XCTAssertEqual(normal.width, 256)
        XCTAssertEqual(normal.height, 160)
        let last = try samples(count: 300, interval: 33_334).clip(at: unused)
        XCTAssertEqual(last.duration, 10)
    }

    func testRejectsShortSlowAndMotionlessTakes() throws {
        XCTAssertThrowsError(try PracticeStats().clip(at: unused)) { XCTAssertEqual($0 as? PracticeIssue, .noFace) }
        XCTAssertThrowsError(try samples(count: 8, interval: 33_333).clip(at: unused)) {
            XCTAssertEqual($0 as? PracticeIssue, .tooShort)
        }
        XCTAssertThrowsError(try samples(count: 30, interval: 66_667).clip(at: unused)) {
            XCTAssertEqual($0 as? PracticeIssue, .frameRate)
        }
        var staticFace = try samples(count: 45, interval: 40_000, moving: false)
        // A single spurious landmark displacement cannot qualify a still take.
        try staticFace.record(pts: 9_001_800_000, opening: 0.9)
        XCTAssertThrowsError(try staticFace.clip(at: unused)) { XCTAssertEqual($0 as? PracticeIssue, .movement) }
    }

    func testTimestampGapsAndOutOfOrderFramesInvalidateTake() throws {
        var stats = PracticeStats()
        try stats.record(pts: 800_000, opening: 0.01)
        for pts: UInt64 in [799_999, 800_000, 1_000_000] {
            XCTAssertThrowsError(try stats.record(pts: pts, opening: 0.04)) {
                XCTAssertEqual($0 as? PracticeIssue, .trackingLost)
            }
        }
        XCTAssertEqual(stats.timestamps, [800_000])
    }
}
