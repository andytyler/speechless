/// Interprets unchorded Right Option events. The caller owns the dwell timer
/// and supplies both key timestamps in seconds from the same monotonic clock.
struct TapSequence {
    enum Action: Equatable {
        case none, startHeld, endHeld, startLocked, endLocked, cancelHeld
    }

    private enum Phase {
        case idle
        case firstTap(releasedAt: Double)
        case pressed(secondTap: Bool)
        case held
        case locked
        case stopPressed
    }

    private var phase: Phase = .idle
    private static let tapWindow = 0.4

    var locked: Bool {
        switch phase {
        case .locked, .stopPressed: return true
        default: return false
        }
    }

    mutating func down(at time: Double) -> Action {
        switch phase {
        case .idle:
            phase = .pressed(secondTap: false)
        case .firstTap(let released):
            let inWindow = time >= released && time <= released + Self.tapWindow
            phase = .pressed(secondTap: inWindow)
        case .locked:
            phase = .stopPressed
        case .pressed, .held, .stopPressed:
            break
        }
        return .none
    }

    mutating func up(at time: Double) -> Action {
        switch phase {
        case .pressed(secondTap: false):
            phase = .firstTap(releasedAt: time)
            return .none
        case .pressed(secondTap: true):
            phase = .locked
            return .startLocked
        case .held:
            phase = .idle
            return .endHeld
        case .stopPressed:
            phase = .idle
            return .endLocked
        case .idle, .firstTap, .locked:
            return .none
        }
    }

    mutating func dwell() -> Action {
        switch phase {
        case .pressed:
            phase = .held
            return .startHeld
        case .stopPressed:
            // A long press is not a stop tap.
            phase = .locked
            return .none
        default:
            return .none
        }
    }

    mutating func interrupt() -> Action {
        if locked {
            phase = .locked
            return .none
        }
        defer { reset() }
        if case .held = phase { return .cancelHeld }
        return .none
    }

    mutating func reset() {
        phase = .idle
    }
}
