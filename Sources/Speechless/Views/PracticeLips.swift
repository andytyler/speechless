import SwiftUI

/// A wire surface driven entirely by three scalar measurements. Idle and
/// warm-up only shift the reflection, never the articulation.
struct PracticeLips: View {
    let pose: LipPose
    let active: Bool
    let warming: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: active || reduceMotion)) { tick in
            let t = tick.date.timeIntervalSinceReferenceDate
            let light = active || reduceMotion ? 0 : sin(t * (warming ? 2.7 : 0.84)) * (warming ? 0.39 : 0.13)
            Contours(width: pose.width, opening: pose.opening, roundness: pose.roundness,
                     light: light, intensity: active ? 1 : (warming ? 0.76 : 0.89))
                .animation(reduceMotion ? nil : .interactiveSpring(response: 0.10, dampingFraction: 0.88), value: pose)
        }
        .accessibilityHidden(true)
    }

    private struct Contours: View, Animatable {
        var width: Double
        var opening: Double
        var roundness: Double
        let light: Double
        let intensity: Double

        var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
            get { .init(width, .init(opening, roundness)) }
            set { (width, opening, roundness) = (newValue.first, newValue.second.first, newValue.second.second) }
        }

        var body: some View {
            Canvas { context, size in
                let scale = min(size.width / 280, size.height / 112)
                context.translateBy(x: size.width / 2, y: size.height / 2 - 2 * scale)
                context.scaleBy(x: scale, y: scale)
                let reach = 68 + 52 * width - 26 * roundness
                let jaw = 0.8 + 20 * opening
                for lower in [false, true] {
                    for ring in 0...9 {
                        let v = Double(ring) / 9
                        let arc = v + sin(v * .pi * 2) * -0.053
                        let radius = reach * (1 - (1 - arc) * (0.09 + 0.48 * roundness + 0.06 * opening))
                        var path = Path()
                        for i in 0...88 {
                            let x = -cos(.pi * Double(i) / 88)
                            let f = max(0, 1 - x*x)
                            let aperture = jaw * pow(f, 1.50 - 0.99 * roundness)
                            let notch = exp(-x*x*34) * (1 - roundness)
                            let seam = (0.6 + 2.5 * notch - 1.15 * x) * f
                            let y: Double
                            if lower {
                                let fullness = (21 + 2 * roundness) * pow(f, 1.53 - 0.93 * roundness)
                                y = seam * (1 - arc) + aperture * 1.07 + arc * fullness
                            } else {
                                let bow = (21 - 6.5 * notch) * pow(f, 1.81 - 1.10 * roundness)
                                y = seam - aperture * 0.93 - arc * bow
                            }
                            let point = CGPoint(x: x * radius, y: y)
                            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                        }
                        let shine = reflection(radius: radius, arc: arc, lower: lower)
                        let weight = 0.65 + 0.46 * pow(sin(v * .pi), 2)
                        context.stroke(path, with: shine, style: StrokeStyle(lineWidth: weight, lineCap: .round))
                    }
                }
            }
        }

        // The two narrow reflected light sources bend in opposite directions
        // over the upper and lower surfaces. Muted endpoints soften the corners.
        private func reflection(radius: Double, arc: Double, lower: Bool) -> GraphicsContext.Shading {
            let curve = sin(arc * .pi - 0.48)
            let shift = light + (width - 0.58) * 0.26
            let sweep = (lower ? -0.2 : 0.16) * curve
            let primary = (lower ? 0.32 : -0.36) + sweep + shift
            let secondary = (lower ? -0.58 : 0.48) - sweep * 0.75 + shift
            let crown = lower ? 0.42 : 0.60
            let rim = exp(-pow((arc - crown) / 0.36, 2))
            var stops = [Gradient.Stop]()
            for i in 0...32 {
                let x = Double(i) / 16 - 1
                let key = exp(-pow((x - primary) / 0.27, 2))
                let strip = exp(-pow((x - secondary) / 0.16, 2))
                let endpoint = 0.55 * roundness * roundness
                let taper = min(1, endpoint + (1 - abs(x)) * 5.4)
                let peak = 0.27 + 0.22 * rim + 0.65 * key + 0.46 * strip
                let value = intensity * min(1, peak) * (0.45 + 0.55 * rim) * taper
                stops.append(.init(color: Color.white.opacity(value), location: Double(i) / 32))
            }
            return .linearGradient(Gradient(stops: stops), startPoint: CGPoint(x: -radius, y: 0),
                                   endPoint: CGPoint(x: radius, y: 0))
        }
    }
}
