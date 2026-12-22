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
    enum Step { case accessibility, inputMonitoring, reconnect, camera, ready }

    let needsAccessibility: Bool
    let camera: AVAuthorizationStatus
    var needsInputMonitoring = false
    var needsShortcutRetry = false

    var step: Step {
        if needsAccessibility { return .accessibility }
        if needsInputMonitoring { return .inputMonitoring }
        if needsShortcutRetry { return .reconnect }
        return camera == .authorized ? .ready : .camera
    }

    var pane: String? {
        switch step {
        case .accessibility: return "Accessibility"
        case .inputMonitoring: return "Input Monitoring"
        default: return nil
        }
    }

    var action: String {
        if let pane { return "Open \(pane) Settings" }
        if step == .reconnect { return "Check Right Option" }
        if step == .ready { return "Continue" }
        return camera == .notDetermined ? "Allow camera access" : "Open camera settings"
    }

    var instruction: String {
        switch step {
        case .accessibility: return "Speechless uses this to detect Right Option and paste where you type."
        case .inputMonitoring: return "This lets Speechless detect Right Option while you use other apps."
        case .reconnect: return "Accessibility is on. Check the shortcut to continue."
        case .ready: return "All permissions are on."
        case .camera:
            switch camera {
            case .notDetermined: return "Click Allow when macOS asks for camera access."
            case .restricted: return "Camera access is restricted on this Mac. Check with your administrator."
            default: return "In Privacy & Security → Camera, turn on Speechless."
            }
        }
    }
}

extension SetupAccess.Step {
    var settingsURL: URL? {
        let pane: String
        switch self {
        case .accessibility: pane = "Privacy_Accessibility"
        case .inputMonitoring: pane = "Privacy_ListenEvent"
        case .camera: pane = "Privacy_Camera"
        case .reconnect, .ready: return nil
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane)
    }
}

private struct PermissionView: View {
    @ObservedObject var session: PracticeSession

    var body: some View {
        // Check the running process while System Settings is frontmost too.
        // Reading permission state never requests access or starts the camera.
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let access = SetupAccess(needsAccessibility: session.needsAccessibility(),
                                     camera: AVCaptureDevice.authorizationStatus(for: .video),
                                     needsInputMonitoring: session.needsInputMonitoring(),
                                     needsShortcutRetry: session.needsShortcutRetry())
            SetupAccessView(access: access) { session.onPermissions?() }
        }
    }
}

struct SetupAccessView: View {
    let access: SetupAccess
    let enable: () -> Void
    private let app = Bundle.main.bundleURL
    private var name: String { app.pathExtension == "app" ? app.lastPathComponent : "Speechless.app" }

    var body: some View {
        VStack(spacing: 0) {
            Wordmark()
            Spacer()
            if let pane = access.pane {
                guidance(for: pane)
            } else {
                remainingAccess
            }
        }
    }

    private func guidance(for pane: String) -> some View {
        Group {
            Text("Allow \(pane).")
                .font(.system(size: 36, weight: .semibold)).tracking(-1)
                .accessibilityAddTraits(.isHeader)
            Text(access.instruction)
                .font(.system(size: 15)).foregroundStyle(Color(white: 0.76))
                .multilineTextAlignment(.center).frame(width: 535).padding(.top, 10)
            // This is an illustration of the next action in System Settings.
            // Clicking anywhere on it opens the same pane as the primary button.
            Button(action: enable) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 9) {
                        Image(systemName: "gearshape.fill").font(.system(size: 15))
                        Text("Privacy & Security")
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        Text(pane).foregroundStyle(.white)
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color(white: 0.75)).frame(height: 46)
                    Divider()
                    HStack(spacing: 11) {
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable().scaledToFit().frame(width: 35, height: 35)
                        Text(name).lineLimit(1).truncationMode(.middle)
                            .font(.system(size: 15, weight: .medium))
                        Spacer()
                        Text("Turn on").font(.system(size: 13, weight: .medium))
                        Image(systemName: "arrow.right").font(.system(size: 13, weight: .semibold))
                        Capsule().fill(.white)
                            .frame(width: 38, height: 22)
                            .overlay(alignment: .trailing) {
                                Circle().fill(Color(white: 0.15)).frame(width: 18, height: 18)
                                    .padding(.trailing, 2)
                            }
                    }.frame(height: 68)
                }
                .padding(.horizontal, 20).frame(width: 445)
                .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.11)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(pane) Settings. Turn on the switch next to \(name).")
            .padding(.top, 32)
            Button(action: enable) {
                HStack(spacing: 8) {
                    Text(access.action)
                    Image(systemName: "arrow.up.right").font(.system(size: 12, weight: .semibold))
                }
            }.buttonStyle(SetupAction()).keyboardShortcut(.defaultAction).padding(.top, 28)
            Spacer()
            Text("If Speechless isn’t listed, click **+** in Settings to add it.")
                .font(.system(size: 13)).foregroundStyle(Color(white: 0.72))
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([app])
            } label: {
                HStack(spacing: 5) {
                    Text("Show \(name) in Finder").lineLimit(1).truncationMode(.middle)
                    Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold))
                }.font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(.plain).help(app.path)
            .padding(.top, 8).padding(.bottom, 35)
        }
    }

    private var remainingAccess: some View {
        Group {
            Text(access.step == .camera ? "Camera access." : "Right Option.")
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
