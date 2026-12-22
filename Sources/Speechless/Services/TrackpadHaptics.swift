import AppKit

/// Feedback belongs to one user-initiated take. AppKit decides whether the
/// current trackpad and the user's settings allow each individual tap.
@MainActor
final class TrackpadHaptics {
    typealias Pattern = NSHapticFeedbackManager.FeedbackPattern
    private enum Phase { case idle, waiting, recording }
    private var phase = Phase.idle
    private var secondTap: Task<Void, Never>?
    private let perform: (Pattern) -> Void
    var enabled: Bool {
        didSet { if !enabled { reset() } }
    }

    init(enabled: Bool = true, perform: @escaping (Pattern) -> Void = {
        NSHapticFeedbackManager.defaultPerformer.perform($0, performanceTime: .now)
    }) {
        self.enabled = enabled
        self.perform = perform
    }

    func begin() {
        reset()
        if enabled { phase = .waiting }
    }

    func ready() {
        guard phase == .waiting else { return }
        phase = .recording
        perform(.generic)
    }

    func finish() {
        let recorded = phase == .recording
        reset()
        if recorded { perform(.alignment) }
    }

    /// Escape can also cancel refinement after the recording has finished.
    func cancelled() {
        reset()
        guard enabled else { return }
        perform(.alignment)
        secondTap = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            guard !Task.isCancelled, let self, self.enabled else { return }
            self.secondTap = nil
            self.perform(.alignment)
        }
    }

    func reset() {
        secondTap?.cancel()
        secondTap = nil
        phase = .idle
    }

    func preview() {
        guard enabled, phase == .idle else { return }
        perform(.generic)
    }
}
