import Combine
import Foundation

protocol ModelLibrary {
    func missing(_ group: ModelGroup) -> Int64
    func size(_ group: ModelGroup) -> Int64
    func download(_ groups: Set<ModelGroup>, progress: @escaping (Int64) -> Void) async throws
}

extension ModelFiles: ModelLibrary {}

extension ModelGroup {
    var required: Bool { self == .reader || self == .tracking }
    var name: String {
        switch self {
        case .reader: return "Auto-AVSR"
        case .tracking: return "Face Landmarker"
        case .flare: return "FLARE Large"
        case .punctuation: return "Automatic punctuation"
        }
    }
}

/// Staged choices are independent from running preferences. A failed or
/// cancelled download never enables a partially installed model.
@MainActor
final class ModelSetup: ObservableObject {
    private let files: ModelLibrary
    private let prefs: UserDefaults
    private static let flareKey = "useFlare"
    private static let punctuationKey = "automaticPunctuation"
    private var task: Task<Void, Never>?
    private var generation = 0
    var onApply: (() -> Void)?
    var onBack: (() -> Void)?
    @Published private(set) var showing = false
    @Published private(set) var selected = Set<ModelGroup>()
    @Published private(set) var remaining: [ModelGroup: Int64] = [:]
    @Published private(set) var error = ""
    @Published private(set) var downloading = false
    @Published private(set) var bytes: Int64 = 0

    init(files: ModelLibrary = ModelFiles(), prefs: UserDefaults = .standard) {
        self.files = files
        self.prefs = prefs
        prefs.register(defaults: [Self.flareKey: true, Self.punctuationKey: true])
        refresh()
        selected = saved
    }

    var saved: Set<ModelGroup> {
        var groups: Set<ModelGroup> = [.reader, .tracking]
        if prefs.bool(forKey: Self.flareKey) { groups.insert(.flare) }
        if prefs.bool(forKey: Self.punctuationKey) { groups.insert(.punctuation) }
        return groups
    }

    var ready: Bool { installed(.reader) && installed(.tracking) }
    /// Existing users reach the picker directly from the menu. A missing
    /// optional model alone should never restart the introduction.
    var offersWelcome: Bool { !ready && !prefs.bool(forKey: "practiceIntroduced") }
    var needsSetup: Bool { saved.contains { !installed($0) } }
    var useFlare: Bool { saved.contains(.flare) && installed(.flare) }
    var usePunctuation: Bool { saved.contains(.punctuation) && installed(.punctuation) }
    var total: Int64 { selected.reduce(0) { $0 + (remaining[$1] ?? 0) } }
    var fraction: Double { total > 0 ? min(1, Double(bytes) / Double(total)) : 1 }
    var downloadAction: String {
        if !error.isEmpty { return "Retry" }
        guard total > 0 else { return "Continue" }
        if selected.allSatisfy({ $0 == .tracking || installed($0) }) {
            return "Download tracker from Google"
        }
        return "Download models from HF"
    }
    var hint: String {
        if !selected.contains(.flare) && !selected.contains(.punctuation) {
            return "You’ll get quick captions without FLARE refinement or punctuation."
        }
        if !selected.contains(.flare) { return "Speechless works best with FLARE for more accurate final captions." }
        if !selected.contains(.punctuation) { return "Captions and pasted text will keep the reader’s original punctuation and casing." }
        return ""
    }

    func installed(_ group: ModelGroup) -> Bool { remaining[group] == 0 }
    func size(_ group: ModelGroup) -> Int64 { files.size(group) }

    func refresh() {
        remaining = Dictionary(uniqueKeysWithValues: ModelGroup.allCases.map { ($0, files.missing($0)) })
    }

    func show(enablePunctuation: Bool = false) {
        guard !downloading else { return }
        refresh()
        if !showing { selected = saved }
        if enablePunctuation { selected.insert(.punctuation) }
        error = ""
        bytes = 0
        showing = true
    }

    func select(_ group: ModelGroup, _ enable: Bool) {
        guard !group.required, !downloading else { return }
        error = ""
        if enable { selected.insert(group) }
        else { selected.remove(group) }
    }

    // The menu can change a local setting immediately. A missing download
    // must be confirmed in the picker before the setting changes.
    @discardableResult
    func setPunctuation(_ enable: Bool) -> Bool {
        guard !showing else { return false }
        refresh()
        guard !enable || installed(.punctuation) else { return false }
        prefs.set(enable, forKey: Self.punctuationKey)
        selected = saved
        return true
    }

    func apply() {
        guard showing, !downloading else { return }
        refresh()
        error = ""
        bytes = 0
        guard total > 0 else { commit(); return }
        downloading = true
        generation += 1
        let ticket = generation
        task = Task { [weak self, files, selected] in
            do {
                try await files.download(selected) { [weak self] count in
                    Task { @MainActor in
                        guard let self, self.generation == ticket, self.downloading else { return }
                        self.bytes = min(self.total, max(count, self.bytes))
                    }
                }
                guard let self, self.generation == ticket else { return }
                self.refresh()
                self.bytes = 0
                self.downloading = false
                self.task = nil
                if self.total > 0 { self.error = "Some files are missing. Please retry." }
                else { self.commit() }
            } catch {
                guard let self, self.generation == ticket else { return }
                self.refresh()
                self.bytes = 0
                self.downloading = false
                self.task = nil
                self.error = Self.downloadError(error)
            }
        }
    }

    private static func downloadError(_ error: Error) -> String {
        if let network = error as? URLError {
            switch network.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return "The download stopped. Check your internet connection and retry."
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return "Speechless couldn’t reach the model provider. Try again in a moment."
            default: break
            }
        }
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace {
            return "Your Mac is low on storage. Free up some space and retry."
        }
        return error.localizedDescription
    }

    func cancelDownload() {
        generation += 1
        task?.cancel()
        task = nil
        downloading = false
        bytes = 0
        refresh()
    }

    func dismiss() {
        if downloading { cancelDownload() }
        selected = saved
        showing = false
        error = ""
    }

    private func commit() {
        prefs.set(selected.contains(.flare), forKey: Self.flareKey)
        prefs.set(selected.contains(.punctuation), forKey: Self.punctuationKey)
        if !selected.contains(.flare) { prefs.set(false, forKey: "deepModel") }
        showing = false
        onApply?()
    }
}
