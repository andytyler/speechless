import SwiftUI

struct PracticeView: View {
    @ObservedObject var session: PracticeSession
    @Environment(\.accessibilityReduceMotion) private var reduce
    private let secondary = Color(white: 0.73)
    private let muted = Color(white: 0.62)
    private var guided: Bool { session.page == .prompt }
    private var ready: Bool { session.cue == .recording }
    private var starting: Bool { session.active && !ready }
    private var needsRetry: Bool {
        !session.message.isEmpty && !session.needsPermission && !session.active && !session.processing
    }
    private var animation: Animation? { reduce ? nil : .easeOut(duration: 0.19) }

    var body: some View {
        Group {
            switch session.page {
            case .playground, .prompt: exercise
            case .complete, .finished: completion
            case .share: sharing
            }
        }
        .font(.system(size: 14))
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .frame(width: 660, height: 570)
        .background { SetupBackdrop() }
        .animation(animation, value: session.page)
        .preferredColorScheme(.dark)
        .tint(.white)
    }

    private var exercise: some View {
        VStack(spacing: 0) {
            ZStack {
                if session.training {
                    Text("Training").font(.system(size: 15, weight: .semibold))
                } else {
                    HStack(spacing: 1) {
                        mode("Playground", selected: !guided, action: session.playground)
                        mode("Practice", selected: guided, action: session.start)
                    }
                    .padding(3)
                    .background(.black.opacity(0.3), in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.08)))
                    .disabled(session.busy)
                }
                HStack {
                    Spacer()
                    Button(session.training ? "Discard clips" : "Done") { session.onClose?() }
                        .buttonStyle(.plain).foregroundStyle(secondary)
                        .disabled(session.busy)
                }.padding(.trailing, 25)
            }
            .frame(height: 40)
            .padding(.top, 30)

            ZStack {
                if guided { progress }
            }.frame(height: 61)
            PracticeLips(pose: session.pose, active: ready, warming: starting || !session.readerReady)
                .frame(width: 328, height: 130)

            VStack(spacing: 0) {
                Text(headline)
                    .font(.system(size: headline.count <= 21 ? 42 : 33, weight: .semibold))
                    .tracking(headline.count <= 21 ? -1.5 : -0.98)
                    .lineLimit(guided ? 2 : 3)
                    .truncationMode(.head)
                    .minimumScaleFactor(0.68)
                    .frame(width: 548, height: 96)
                    .id(guided ? session.index : -1)
                    .transition(.opacity)
                    .animation(animation, value: session.index)
                Text(detail)
                    .font(.system(size: 15))
                    .foregroundStyle(needsRetry ? .white : secondary)
                    .lineSpacing(3).lineLimit(2).minimumScaleFactor(0.87)
                    .frame(width: 530, height: 48, alignment: .top)
                status.frame(height: 56).padding(.top, 6)
            }
            Spacer()
            VStack(spacing: 10) {
                if !guided {
                    Button {
                        session.start()
                    } label: {
                        HStack(spacing: 7) {
                            Text(session.index == 0 ? "Practise six phrases" : "Resume practice")
                            Image(systemName: "arrow.right").font(.system(size: 11, weight: .semibold))
                        }.font(.system(size: 14, weight: .medium))
                    }.buttonStyle(.plain).disabled(session.busy)
                }
                Text(privacyNote)
                    .foregroundStyle(muted).font(.system(size: 12))
            }.padding(.bottom, 24)
        }
    }

    private var privacyNote: String {
        if session.training {
            return "Silent mouth clips stay on your Mac until you choose to share. Esc cancels a take."
        }
        return guided ? "Practice stays on this Mac. Video and captions aren’t saved or pasted."
                      : "Playground stays on this Mac. Video and captions aren’t saved or pasted."
    }

    private func mode(_ name: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(selected ? .white : secondary)
                .frame(width: 101, height: 29)
                .background(selected ? .white.opacity(0.14) : .clear, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(selected ? 0.08 : 0)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var progress: some View {
        HStack(spacing: 11) {
            HStack(spacing: 4) {
                ForEach(session.phrases.indices, id: \.self) { i in
                    Capsule().fill(.white.opacity(i < session.index ? 0.93 : i == session.index ? 0.52 : 0.15))
                        .frame(width: 20, height: 3)
                }
            }
            Text("\(session.index + 1) of \(session.phrases.count)")
                .font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Phrase \(session.index + 1) of \(session.phrases.count)")
        .animation(animation, value: session.index)
    }

    private var headline: String {
        if guided { return session.phrase.text }
        if session.transcript.isEmpty { return "Say anything." }
        let text = session.transcript
        if text.count <= 108 { return text }
        return "…" + text.suffix(106)
    }

    private var detail: String {
        if session.readerFailed { return "The local reader stopped." }
        if !session.message.isEmpty && !session.processing { return session.message }
        if session.processing { return guided ? "Checking the phrase…" : "Finishing your words…" }
        if starting { return "Wait for the red flash." }
        if ready { return guided ? "Say the phrase, then pause." : "Release Right Option when you’re finished." }
        if session.matched { return "That matched. Here’s the next one." }
        if guided { return "Wait for the red flash, then say this phrase very quietly." }
        if !session.transcript.isEmpty { return "Try another sentence, or practise with a prompt." }
        return "Wait for the red flash, then speak very quietly and naturally."
    }

    @ViewBuilder private var status: some View {
        if session.needsPermission {
            Button("Enable access") { session.onPermissions?() }.buttonStyle(PracticeButton())
        } else if session.readerFailed {
            Button("Restart reader") { session.onRestart?() }.buttonStyle(PracticeButton())
        } else if session.processing || !session.readerReady || starting {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(session.processing ? (session.needsRelease ? "Release Right Option" : "Reading…")
                     : session.cue?.title ?? "Loading reader…")
            }.fontWeight(.medium)
        } else if ready {
            HStack(spacing: 9) {
                Circle().fill(Color(red: 1, green: 0.26, blue: 0.24)).frame(width: 8, height: 8)
                Text("Speak now").font(.system(size: 16, weight: .semibold))
            }
        } else if session.needsRelease {
            Text("Release Right Option").fontWeight(.medium)
        } else {
            HStack(spacing: 8) {
                Text("Hold")
                Text("Right Option ⌥")
                    .font(.system(size: 15, weight: .semibold))
                    .padding(.horizontal, 11).padding(.vertical, 6)
                    .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.24)))
                    .shadow(color: .black.opacity(0.28), radius: 2, y: 2)
                if needsRetry { Text("to try again") }
            }.font(.system(size: 16, weight: .medium))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(needsRetry ? "Hold Right Option to try again" : "Hold Right Option")
        }
    }

    private var completion: some View {
        VStack(spacing: 0) {
            Spacer()
            PracticeLips(pose: .rest, active: false, warming: false).frame(width: 272, height: 108)
            Text(session.page == .finished ? "Thanks for sharing." : "Six phrases matched.")
                .font(.system(size: 37, weight: .semibold)).tracking(-1.2).padding(.top, 18)
            Text(session.page == .finished ? "You shared \(session.sharedCount) \(session.sharedCount == 1 ? "clip" : "clips") for training."
                 : "Hold Right Option to dictate in any text field.")
                .font(.system(size: 16)).foregroundStyle(secondary).padding(.top, 10)
            HStack(spacing: 12) {
                if session.page == .complete {
                    Button("Practise six more", action: session.practiseAgain)
                        .buttonStyle(PracticeButton(primary: false))
                }
                Button(session.needsRelease ? "Release Right Option" : "Done") { session.onClose?() }
                    .buttonStyle(PracticeButton()).keyboardShortcut(.defaultAction)
            }.padding(.top, 32).disabled(session.needsRelease)
            Spacer()
            if session.page == .complete && session.uploader.configured {
                Divider().frame(width: 500).padding(.bottom, 21)
                Text("Optional training").font(.system(size: 15, weight: .semibold))
                Text("Record six new phrases as silent mouth clips on your Mac.\nReview before sharing with an invitation code.")
                    .font(.system(size: 13)).foregroundStyle(secondary).lineSpacing(2).padding(.top, 6)
                Button("Record six training clips", action: session.startTraining)
                    .buttonStyle(PracticeButton(primary: false))
                    .disabled(session.needsRelease).padding(.top, 15)
                Text("Shared clips may help improve Speechless. We don’t save your everyday dictation.")
                    .font(.system(size: 12)).foregroundStyle(muted).padding(.top, 16).padding(.bottom, 24)
            } else {
                Text("Hold Right Option to dictate. Double-tap for hands-free. Esc cancels.")
                    .font(.system(size: 12)).foregroundStyle(muted).padding(.bottom, 24)
            }
        }
    }

    private var sharing: some View {
        VStack(spacing: 0) {
            Text("Review training clips").font(.system(size: 30, weight: .semibold)).tracking(-0.75)
                .padding(.top, 45)
            Text(session.needsRelease ? "Release Right Option to continue." : "Choose which clips to share. An invitation code is required.")
                .foregroundStyle(secondary).padding(.top, 6)
            VStack(spacing: 0) {
                ForEach(session.accepted, id: \.phrase.id) { take in
                    Toggle(isOn: Binding(get: { session.included.contains(take.phrase.id) }, set: { selected in
                        if selected { session.included.insert(take.phrase.id) }
                        else { session.included.remove(take.phrase.id) }
                        session.consent = false
                    })) {
                        HStack {
                            Text(take.phrase.text)
                            Spacer()
                            Text(String(format: "%.1f s", take.clip.duration))
                                .font(.system(size: 12)).monospacedDigit().foregroundStyle(secondary)
                        }
                    }.toggleStyle(.checkbox).frame(height: 30).disabled(session.uploadUncertain)
                }
            }.padding(.top, 19).padding(.bottom, 13)
            Divider()
            HStack(spacing: 10) {
                SecureField("Invitation code", text: $session.invite)
                    .textFieldStyle(.roundedBorder).labelsHidden().multilineTextAlignment(.leading)
                Button("Paste code") {
                    if let code = NSPasteboard.general.string(forType: .string) { session.invite = code }
                }
            }.padding(.vertical, 16)
            Toggle("I agree to share these clips to train Speechless.", isOn: $session.consent)
                .toggleStyle(.checkbox).frame(maxWidth: .infinity, alignment: .leading)
            Text("The silent mouth clips, phrase labels and a random contributor ID are stored privately in Amsterdam.")
                .foregroundStyle(muted).font(.system(size: 12)).lineSpacing(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading).padding(.top, 8)
            Text(session.message).font(.system(size: 12)).lineLimit(2).frame(height: 36)
            HStack(spacing: 14) {
                Button(session.uploadUncertain ? "Close" : "Discard clips") { session.onClose?() }
                    .buttonStyle(PracticeButton(primary: false))
                Button(session.sending ? "Sending…" : "Share \(session.included.count) \(session.included.count == 1 ? "clip" : "clips")") {
                    session.share()
                }.buttonStyle(PracticeButton()).disabled(!session.canShare)
            }
            Spacer()
        }.frame(width: 484).disabled(session.sending || session.needsRelease)
    }
}

private struct PracticeButton: ButtonStyle {
    var primary = true
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 14, weight: .semibold))
            .padding(.horizontal, 18).frame(minWidth: 176, minHeight: 42)
            .foregroundStyle(primary ? .black : .white)
            .background(primary ? Color.white : Color.white.opacity(0.09), in: Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.35)
            .contentShape(Capsule())
    }
}
