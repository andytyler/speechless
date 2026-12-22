import AppKit
import AVFoundation
import SwiftUI

/// The same window is used by first launch, Settings and Playground. Only a
/// first-time setup shows the introduction before choosing missing models.
struct Onboarding: View {
    @ObservedObject var setup: ModelSetup
    @ObservedObject var session: PracticeSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var choosing = false

    private enum Step { case welcome, models, permissions, playground }

    private var step: Step {
        if setup.showing { return setup.offersWelcome && !choosing ? .welcome : .models }
        return session.needsPermission ? .permissions : .playground
    }

    var body: some View {
        ZStack {
            SetupBackdrop()
            switch step {
            case .welcome: WelcomeView { choosing = true }
            case .models:
                ModelPicker(setup: setup, back: setup.offersWelcome ? { choosing = false } : nil)
            case .permissions: PermissionView(session: session)
            case .playground: PracticeView(session: session)
            }
        }
        .frame(width: 660, height: 570)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .tint(.white)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: step)
    }
}

struct SetupBackdrop: View {
    var body: some View {
        RadialGradient(colors: [Color(white: 0.153), Color(white: 0.090), Color(white: 0.052)],
                       center: UnitPoint(x: 0.5, y: 0.34), startRadius: 0, endRadius: 408)
    }
}

struct SetupAction: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 14, weight: .semibold))
            .padding(.horizontal, 22).frame(minWidth: 170, minHeight: 42)
            .foregroundStyle(.black)
            .background(.white, in: Capsule())
            .contentShape(Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.40)
    }
}

private struct Wordmark: View {
    var body: some View {
        HStack(spacing: 7) {
            Image(nsImage: SpeechlessMark.image(active: false)).accessibilityHidden(true)
            Text("Speechless").font(.system(size: 16, weight: .semibold)).tracking(-0.3)
        }
        .frame(height: 26).padding(.top, 30)
    }
}

struct WelcomeView: View {
    let proceed: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pose = LipPose.rest

    var body: some View {
        VStack(spacing: 0) {
            Wordmark()
            Spacer()
            PracticeLips(pose: pose, active: false, warming: false)
                .frame(width: 400, height: 160)
            Text("Type without a sound.")
                .font(.system(size: 41, weight: .semibold)).tracking(-1.4)
                .accessibilityAddTraits(.isHeader)
            Text("Speechless reads your lips with your Mac’s camera.")
                .font(.system(size: 17)).foregroundStyle(Color(white: 0.79))
                .padding(.top, 11)
            HStack(spacing: 6) {
                Text("Hold")
                Text("Right Option ⌥")
                    .font(.system(size: 14, weight: .medium))
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.21)))
                Text("to dictate. Release to paste.")
            }
            .font(.system(size: 15)).padding(.top, 18)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Hold Right Option to dictate. Release to paste.")
            Spacer()
            Button(action: proceed) {
                HStack(spacing: 8) {
                    Text("Choose models")
                    Image(systemName: "arrow.right").font(.system(size: 12, weight: .semibold))
                }
            }.buttonStyle(SetupAction()).keyboardShortcut(.defaultAction)
            Text("English   ·   Apple silicon   ·   macOS 14 or later")
                .font(.system(size: 12)).foregroundStyle(Color(white: 0.66))
                .padding(.top, 20).padding(.bottom, 28)
        }
        // A short illustration of the headline, independent of camera input.
        .task(id: reduceMotion) {
            pose = .rest
            guard !reduceMotion else { return }
            let stops: [(Int, LipPose)] = [
                (450, .init(width: 0.77, opening: 0.55, roundness: 0.09)),
                (175, .rest),
                (115, .init(width: 0.39, opening: 0.24, roundness: 0.76)),
                (125, .init(width: 0.80, opening: 0.17, roundness: 0.05)),
                (140, .init(width: 0.67, opening: 0.71, roundness: 0.35)),
                (120, .init(width: 0.45, opening: 0.27, roundness: 0.74)),
                (120, .init(width: 0.65, opening: 0.24, roundness: 0.07)),
                (115, .init(width: 0.71, opening: 0.08, roundness: 0.06)),
                (170, .init(width: 0.68, opening: 0.70, roundness: 0.25)),
                (180, .init(width: 0.45, opening: 0.31, roundness: 0.70)),
                (160, .rest)
            ]
            for (ms, next) in stops {
                do { try await Task.sleep(for: .milliseconds(ms)) } catch { return }
                pose = next
            }
        }
    }
}

struct SetupAccess: Equatable {
    let needsAccessibility: Bool
    let camera: AVAuthorizationStatus

    var action: String {
        if needsAccessibility { return "Enable Accessibility" }
        switch camera {
        case .notDetermined: return "Allow camera access"
        case .authorized: return "Check Right Option"
        default: return "Open camera settings"
        }
    }

    var instruction: String {
        if needsAccessibility {
            return "In Privacy & Security → Accessibility, turn on Speechless."
        }
        switch camera {
        case .notDetermined: return "Click Allow when macOS asks for camera access."
        case .authorized: return "If Right Option doesn’t connect, quit Speechless and open it again."
        case .restricted: return "Camera access is restricted on this Mac. Check with your administrator."
        default: return "In Privacy & Security → Camera, turn on Speechless."
        }
    }
}

private struct PermissionView: View {
    @ObservedObject var session: PracticeSession

    var body: some View {
        // Re-evaluate after a trip to System Settings, even if its window
        // remains active. This never requests permission or starts capture.
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let access = SetupAccess(needsAccessibility: session.needsAccessibility(),
                                     camera: AVCaptureDevice.authorizationStatus(for: .video))
            SetupAccessView(access: access) { session.onPermissions?() }
        }
    }
}

struct SetupAccessView: View {
    let access: SetupAccess
    let enable: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Wordmark()
            Spacer()
            Text("Set up permissions.")
                .font(.system(size: 36, weight: .semibold)).tracking(-1)
                .accessibilityAddTraits(.isHeader)
            Text("Your Mac reads your lips locally. The microphone stays off.")
                .font(.system(size: 15)).foregroundStyle(Color(white: 0.76))
                .padding(.top, 9).padding(.bottom, 31)
            VStack(spacing: 0) {
                Divider()
                accessRow("Accessibility", symbol: "option", granted: !access.needsAccessibility,
                          detail: "Detects Right Option and pastes into your active text field.")
                Divider()
                accessRow("Camera", symbol: "camera", granted: access.camera == .authorized,
                          detail: "Starts when you press Right Option to dictate.")
                Divider()
            }.frame(width: 530)
            Spacer()
            Text(access.instruction).font(.system(size: 14))
                .foregroundStyle(Color(white: 0.79)).multilineTextAlignment(.center)
                .lineSpacing(2).frame(width: 450, height: 44)
            Button(access.action, action: enable)
                .buttonStyle(SetupAction()).keyboardShortcut(.defaultAction)
                .padding(.top, 15).padding(.bottom, 42)
        }
    }

    private func accessRow(_ name: String, symbol: String, granted: Bool, detail: String) -> some View {
        HStack(spacing: 17) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
                .frame(width: 40, height: 38)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.13)))
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.system(size: 16, weight: .medium))
                Text(detail).font(.system(size: 14)).foregroundStyle(Color(white: 0.72))
            }
            Spacer()
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 19)).foregroundStyle(.white.opacity(granted ? 0.95 : 0.34))
        }
        .frame(height: 84)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), \(granted ? "allowed" : "not enabled"). \(detail)")
    }
}
