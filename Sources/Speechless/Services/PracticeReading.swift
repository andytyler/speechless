import Foundation

/// A single practice take on the shared local reader. The handle itself is
/// its ownership token, so even a delayed camera callback cannot join a retake.
final class PracticeReading {
    private weak var reader: Reader?

    init(reader: Reader) { self.reader = reader }

    func frame(_ data: Data, timestampUS: UInt64, onset: Bool) {
        reader?.frame(data, timestampUS: timestampUS, onset: onset, from: self)
    }

    /// Stop admitting frames, keeping the callback for the final refinement.
    func finish() { reader?.finishPractice(self) }

    /// Release the callback and clear the engine, even after a successful take.
    func cancel() { reader?.cancelPractice(self) }
}

struct PracticeReadingResult {
    private var phrases: [Int: String] = [:]
    private var finalized: Set<Int> = []
    private var boundary = false
    private(set) var endedPhrase = false

    var transcript: String {
        phrases.keys.sorted().compactMap { phrases[$0] }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    // Playground displays the last 108 characters. Include extra context for
    // casing and sentence boundaries without exceeding the model's token limit
    // on long holds. The full recognition result remains available for matching.
    var caption: String {
        let text = transcript
        let tail = text.suffix(220)
        guard tail.startIndex != text.startIndex, let space = tail.firstIndex(of: " ") else { return text }
        return String(tail[tail.index(after: space)...])
    }

    // A boundary only confirms the last input frame. Refinements may land on
    // either side of it. No detected speech completes with an empty transcript.
    var complete: Bool { boundary && phrases.count == finalized.count }

    mutating func consume(_ event: ReaderEvent) {
        switch event.event {
        case "reset":
            self = Self()
        case "boundary":
            boundary = true
        case "partial", "pending", "final":
            guard let id = event.id, !finalized.contains(id) else { return }
            if event.event != "partial" { endedPhrase = true }
            if event.event == "final" { finalized.insert(id) }
            // A missing draft preserves the previous preview. A blank final
            // explicitly retracts it, including weak motion with no words.
            let text = event.text ?? (event.event == "final" ? "" : phrases[id] ?? "")
            phrases[id] = text.trimmingCharacters(in: .whitespacesAndNewlines)
        default: break
        }
    }
}
