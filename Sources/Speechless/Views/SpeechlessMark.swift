import AppKit

enum SpeechlessMark {
    // Template ink lets the system tint the same artwork across appearances.
    private static let idle = makeImage(active: false)
    private static let recording = makeImage(active: true)

    static func image(active: Bool) -> NSImage {
        active ? recording : idle
    }

    private static func makeImage(active: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 18), flipped: true) { _ in
            // The tilted mercury drop from the app icon, drawn in menu bar points.
            let drop = NSBezierPath()
            drop.move(to: .init(x: 13.52, y: 1))
            drop.curve(to: .init(x: 18.04, y: 5.44),
                       controlPoint1: .init(x: 16.66, y: 0.96), controlPoint2: .init(x: 18.14, y: 2.38))
            drop.curve(to: .init(x: 11.38, y: 16.98),
                       controlPoint1: .init(x: 17.88, y: 10), controlPoint2: .init(x: 15.12, y: 16.98))
            drop.curve(to: .init(x: 1.96, y: 7.72),
                       controlPoint1: .init(x: 8.12, y: 16.98), controlPoint2: .init(x: 1.86, y: 11.61))
            drop.curve(to: .init(x: 13.52, y: 1),
                       controlPoint1: .init(x: 2.05, y: 4.14), controlPoint2: .init(x: 9.44, y: 1.05))
            drop.close()

            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSColor.black.set()
            if active {
                // Invert the reflection and taper its ends inside the solid drop.
                drop.windingRule = .evenOdd
                drop.move(to: .init(x: 3.8, y: 7.7))
                drop.curve(to: .init(x: 8.33, y: 8.4),
                           controlPoint1: .init(x: 5.3, y: 6.62), controlPoint2: .init(x: 6.43, y: 10.55))
                drop.curve(to: .init(x: 16.55, y: 4.7),
                           controlPoint1: .init(x: 11.58, y: 4.69), controlPoint2: .init(x: 14.71, y: 9.96))
                drop.curve(to: .init(x: 9.52, y: 10.38),
                           controlPoint1: .init(x: 15.23, y: 12.58), controlPoint2: .init(x: 12.1, y: 7.33))
                drop.curve(to: .init(x: 3.8, y: 7.7),
                           controlPoint1: .init(x: 6.37, y: 14.06), controlPoint2: .init(x: 5.47, y: 8.17))
                drop.close()
                drop.fill()
            } else {
                // Keep the outline inside the silhouette so the icon never shifts.
                drop.addClip()
                drop.lineWidth = 3.24
                drop.stroke()
                let reflection = NSBezierPath()
                reflection.move(to: .init(x: 2.4, y: 7.7))
                reflection.curve(to: .init(x: 8.69, y: 9.29),
                                 controlPoint1: .init(x: 5.2, y: 6.5), controlPoint2: .init(x: 6.25, y: 12.22))
                reflection.curve(to: .init(x: 17.04, y: 5.1),
                                 controlPoint1: .init(x: 11.95, y: 5.32), controlPoint2: .init(x: 14.99, y: 10.7))
                reflection.lineWidth = 1.6
                reflection.stroke()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = active ? "Speechless recording" : "Speechless"
        return image
    }
}
