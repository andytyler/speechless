import XCTest
import AppKit
@testable import Speechless

private final class TestRenderer: GlassRendering {
    let draw: () -> CGImage?
    init(_ draw: @escaping () -> CGImage?) { self.draw=draw }
    func render(_ pose: SIMD4<Float>, _ state: SIMD4<Float>) -> CGImage? { draw() }
}

final class RendererRecoveryTests: XCTestCase {
    private func pixel() throws -> CGImage {
        try XCTUnwrap(CGContext(data:nil, width:1, height:1, bitsPerComponent:8,
                                bytesPerRow:4, space:CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
    }

    @MainActor
    func testRendererRecoversFromInitializationAndFrameFailures() throws {
        let image = try pixel()
        var attempts = 0
        let pearl = Pearl {
            attempts += 1
            switch attempts {
            case 1: throw GlassRenderer.Problem.unavailable
            case 2: return TestRenderer { nil }
            default: return TestRenderer { image }
            }
        }
        defer { pearl.stop() }
        let recovered = expectation(description:"renderer recreated")
        let sub = pearl.$frame.compactMap { $0 }.first().sink { _ in recovered.fulfill() }
        defer { sub.cancel() }
        pearl.start()
        wait(for:[recovered],timeout:3)
        XCTAssertEqual(attempts,3)
    }

    @MainActor
    func testLateFrameCannotEnterNewCapture() throws {
        let stale = try pixel(), fresh = try pixel()
        let submitted = expectation(description:"render submitted")
        let resume = DispatchSemaphore(value:0)
        var first = true
        let pearl = Pearl {
            TestRenderer {
                if first {
                    first=false
                    submitted.fulfill()
                    _ = resume.wait(timeout:.now()+2)
                    return stale
                }
                return fresh
            }
        }
        defer { pearl.stop() }
        pearl.start()
        wait(for:[submitted],timeout:1)
        pearl.stop()
        let received = expectation(description:"new capture receives only fresh frame")
        let sub = pearl.$frame.compactMap { $0 }.first().sink { image in
            XCTAssertTrue(image === fresh)
            received.fulfill()
        }
        defer { sub.cancel() }
        pearl.start()
        resume.signal()
        wait(for:[received],timeout:2)
    }
}
