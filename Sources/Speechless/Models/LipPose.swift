import Foundation

/// Three dimensionless controls are all the renderer receives from Vision.
struct LipPose: Equatable, Sendable {
    let width: Double
    let opening: Double
    let roundness: Double

    static let rest = LipPose(width: 0.64, opening: 0, roundness: 0.08)

    init(width: Double, opening: Double, roundness: Double) {
        func unit(_ x: Double) -> Double { x.isFinite ? min(1, max(0, x)) : 0 }
        self.width = unit(width)
        self.opening = unit(opening)
        self.roundness = unit(roundness)
    }

    /// Measurements are roll-corrected and expressed in units of eye spacing,
    /// so moving closer to the camera doesn't open or stretch the sculpture.
    static func measured(span: Double, gap: Double, innerSpan: Double) -> LipPose {
        let narrowing = min(1, max(0, (0.86 - span) / 0.31))
        let aspect = max(0, gap - 0.02) / max(0.16, innerSpan)
        return LipPose(width: (span - 0.47) / 0.54, opening: (gap - 0.018) / 0.395,
                       roundness: 0.62 * narrowing + 0.85 * aspect)
    }
}
