import SwiftUI

private extension ModelGroup {
    var description: String {
        switch self {
        case .reader: return "Reads lips for live English captions."
        case .tracking: return "Tracks lip movement using Google’s model."
        case .flare: return "Refines captions as you speak."
        case .punctuation: return "Adds punctuation and capitals."
        }
    }

    var memory: String {
        switch self {
        case .reader: return "0.6–1.1 GB RAM with tracking"
        case .tracking: return "Included in reader RAM"
        case .flare: return "4–5 GB RAM with reader"
        case .punctuation: return "+0.2–0.3 GB RAM"
        }
    }

    var terms: (String, URL) {
        switch self {
        case .reader:
            return ("Non-commercial research", URL(string: "https://huggingface.co/eschmechel/auto-avsr-lrs3-vsr-int8-onnx")!)
        case .tracking:
            return ("Model card", URL(string: "https://ai.google.dev/edge/mediapipe/solutions/vision/face_landmarker")!)
        case .flare:
            return ("CC BY-NC 4.0", URL(string: "https://huggingface.co/krane5555/ghostwriter-flare/tree/373e73efcc3fc801af34ffcc9f6a1b2f72f83af0")!)
        case .punctuation:
            return ("Apache 2.0", URL(string: "https://huggingface.co/1-800-BAD-CODE/punctuation_fullstop_truecase_english")!)
        }
    }
}

struct ModelPicker: View {
    @ObservedObject var setup: ModelSetup
    var back: (() -> Void)?
    private let secondary = Color(white: 0.73)

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("On-device models")
                .font(.system(size: 30, weight: .semibold)).tracking(-0.75)
                .accessibilityAddTraits(.isHeader)
            Text("Download once from Hugging Face and Google, then dictate offline.")
                .foregroundStyle(secondary).font(.system(size: 14)).padding(.top, 6)
            groupTitle("Required")
            row(.reader)
            row(.tracking)
            groupTitle("Recommended  ·  Optional")
            row(.flare)
            row(.punctuation)
            status
            HStack(spacing: 18) {
                Text(setup.total > 0 ? "\(size(max(0, setup.total - setup.bytes))) remaining" : "Ready on this Mac")
                    .font(.system(size: 14, weight: .medium)).monospacedDigit()
                Spacer()
                if setup.downloading {
                    Button("Cancel download") { setup.cancelDownload() }
                        .buttonStyle(.plain).keyboardShortcut(.cancelAction)
                } else {
                    Button(back == nil ? "Cancel" : "Back") {
                        if let back { back() } else { setup.onBack?() }
                    }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                    Button(setup.downloadAction, action: setup.apply)
                        .buttonStyle(SetupAction()).keyboardShortcut(.defaultAction)
                }
            }.frame(height: 42)
        }
        .padding(.horizontal, 40).padding(.top, 14)
        .frame(width: 660, height: 570)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark).tint(.white)
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 7) {
            if setup.downloading {
                ProgressView(value: setup.fraction).accessibilityLabel("Downloading models")
                HStack {
                    Text("Downloaded \(size(setup.bytes)) of \(size(setup.total))")
                    Spacer()
                    Text(setup.fraction.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down)))
                }.monospacedDigit()
            } else if !setup.error.isEmpty {
                Label(setup.error, systemImage: "exclamationmark.triangle")
                    .lineLimit(2).help(setup.error)
            } else {
                Text("Auto-AVSR is for non-commercial research. FLARE weights are non-commercial.")
                Text(setup.hint.isEmpty ? "RAM estimates vary. You can change these choices in Settings → Models." : setup.hint)
            }
        }
        .font(.system(size: 12)).foregroundStyle(secondary)
        .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
    }

    private func groupTitle(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(secondary)
            .padding(.top, 19).padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ group: ModelGroup) -> some View {
        HStack(spacing: 13) {
            if group.required {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.secondary).frame(width: 17).accessibilityLabel("Required")
            } else {
                Toggle(group.name, isOn: Binding(get: { setup.selected.contains(group) },
                                                set: { setup.select(group, $0) }))
                    .labelsHidden().toggleStyle(.checkbox).disabled(setup.downloading)
                    .frame(width: 17)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 9) {
                    Text(group.name).font(.system(size: 15, weight: .medium))
                    Link(destination: group.terms.1) {
                        HStack(spacing: 3) {
                            Text(group.terms.0)
                            Image(systemName: "arrow.up.right").font(.system(size: 9))
                        }.font(.system(size: 11)).foregroundStyle(secondary)
                    }
                    .accessibilityLabel("\(group.name) terms, \(group.terms.0)")
                    .help("Model details and terms")
                }
                Text(group.description).font(.system(size: 13)).foregroundStyle(Color(white: 0.76))
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text((setup.installed(group) ? "Installed · " : "") + size(setup.size(group)))
                    .font(.system(size: 13, weight: .medium)).monospacedDigit()
                Text(group.memory).font(.system(size: 12)).foregroundStyle(secondary)
            }
        }.frame(height: 62)
            .overlay(alignment: .bottom) { Divider().opacity(0.52) }
    }
}
