import AppKit
import XCTest
@testable import Speechless

final class SpeechlessMarkTests: XCTestCase {
    @MainActor
    func testMenuBarStatesAtStandardAndRetinaScale() throws {
        for scale in [1, 2] {
            let idle = try mask(active: false, scale: scale)
            let recording = try mask(active: true, scale: scale)
            // Allow antialiasing differences while requiring a visible state change.
            let changed = zip(idle, recording).filter { abs($0.0 - $0.1) >= 128 }
            XCTAssertGreaterThan(changed.count, 8 * scale * scale, "\(scale)x")
        }
    }

    @MainActor
    private func mask(active: Bool, scale: Int) throws -> [Int] {
        let image = SpeechlessMark.image(active: active)
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(image.size, NSSize(width: 20, height: 18))
        XCTAssertEqual(image.accessibilityDescription, active ? "Speechless recording" : "Speechless")

        let width = 20 * scale, height = 18 * scale
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: NSRect(origin: .zero, size: image.size))

        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let alpha = (0..<(width * height)).map { Int(pixels[4 * $0 + 3]) }
        let ink = alpha.indices.filter { alpha[$0] >= 128 }
        XCTAssertGreaterThan(ink.count, 24 * scale * scale)
        XCTAssertTrue(ink.allSatisfy { index in
            (1..<(width - 1)).contains(index % width) && (1..<(height - 1)).contains(index / width)
        }, "Menu bar mark touches the bitmap edge at \(scale)x")
        return alpha
    }
}
