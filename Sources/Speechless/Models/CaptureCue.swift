import SwiftUI

/// The camera light alone is not evidence that a mouth crop can be decoded.
enum CaptureCue: Equatable {
    case warming, starting, finding, position, recording
    var ready: Bool { self == .recording }
    var title: String {
        switch self {
        case .warming: return "Wait · Loading reader"
        case .starting: return "Wait · Starting camera"
        case .finding: return "Wait · Finding your face"
        case .position: return "Face the camera"
        case .recording: return "Speak now"
        }
    }
    var color: Color {
        Color(white:ready ? 1 : 0.82)
    }
}
