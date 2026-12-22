import CryptoKit
import Foundation
import os

/// Called only for the takes a participant has explicitly agreed to share.
/// The receipt is a removal capability. It never accompanies ordinary dictation.
final class PracticeUpload {
    struct MissingConfirmation: LocalizedError {
        var errorDescription: String? {
            "Upload unconfirmed. Retry with the same clips to check."
        }
    }
    private struct Settings: Decodable {
        let endpoint: String
    }
    private struct Grant: Decodable {
        let ticket: String
        let expiresIn: Int
    }
    private struct Clip: Codable {
        let id: String
        let frames: Int
        let video: Data
    }
    private struct Submission: Codable {
        let version: String
        let consent: String
        let speaker: String
        let clips: [Clip]
    }
    private struct Confirmation: Decodable {
        let id: String
        let count: Int?
        let removed: Bool?
    }
    private struct Receipts: Codable {
        let speaker: String
        var removals: [String: String]
    }

    private enum Issue: LocalizedError {
        case unavailable, invalid, busy, storage, offline, refused, unconfirmed, invite, used, oversized
        var errorDescription: String? {
            switch self {
            case .unavailable: return "Sharing is unavailable in this build."
            case .invalid: return "A take is missing or invalid. Please record it again."
            case .busy: return "Another request is in progress. Try again shortly."
            case .storage: return "Couldn’t access your removal receipts on this Mac."
            case .offline: return "Couldn’t reach Speechless. Check your connection and retry."
            case .refused: return "Speechless couldn’t accept these takes. Please check the recordings."
            case .unconfirmed: return "Speechless didn’t confirm the request. Please retry."
            case .invite: return "Check your invitation code."
            case .used: return "This invitation has already been used. Enter a new code."
            case .oversized: return "Select fewer clips and try again."
            }
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private let endpoint: URL?
    private let invitation: OSAllocatedUnfairLock<String>
    private let inviteFile: URL
    private let receiptFile: URL
    private let synthetic: Bool
    private let session: URLSession
    // A ticket response can be lost before any video leaves the Mac. Keep
    // the same binding for retries without persisting an unapproved receipt.
    private lazy var newSpeaker = UUID().uuidString.lowercased()
    private var pending: (digest: String, receipt: String)?
    // One writer across menu and onboarding windows. Never queue a removal
    // behind a new consent, or send while a withdrawal is in progress.
    private static let inFlight = OSAllocatedUnfairLock(initialState: Set<URL>())

    private func beginRequest() throws {
        guard Self.inFlight.withLock({ $0.insert(receiptFile).inserted }) else { throw Issue.busy }
    }

    private func endRequest() {
        Self.inFlight.withLock { _ = $0.remove(receiptFile) }
    }

    var configured: Bool { endpoint != nil }
    var hasReceipts: Bool { FileManager.default.fileExists(atPath: receiptFile.path) }
    var invite: String {
        get { invitation.withLock { $0 } }
        set { invitation.withLock { $0 = Self.clean(newValue) } }
    }

    convenience init() {
        let settings = Bundle.main.url(forResource: "Practice", withExtension: "plist")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? PropertyListDecoder().decode(Settings.self, from: $0) }
        let directory = URL.applicationSupportDirectory.appending(path: "Speechless/Practice", directoryHint: .isDirectory)
        self.init(endpoint: settings.flatMap { URL(string: $0.endpoint) }, directory: directory)
    }

    init(endpoint: URL?, publishKey: String? = nil, directory: URL, session: URLSession? = nil, synthetic: Bool = false) {
        if let endpoint, endpoint.scheme == "https", endpoint.host?.isEmpty == false,
           endpoint.path == "/v1/practice", endpoint.user == nil, endpoint.password == nil,
           endpoint.query == nil, endpoint.fragment == nil {
            self.endpoint = endpoint
        } else {
            self.endpoint = nil
        }
        self.synthetic = synthetic
        receiptFile = directory.appendingPathComponent(synthetic ? "checks.json" : "receipts.json")
        let file = directory.appendingPathComponent("invite.txt")
        inviteFile = file
        let code = publishKey ?? (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        invitation = OSAllocatedUnfairLock(initialState: Self.clean(code))
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 120
        self.session = session ?? URLSession(configuration: config)
    }

    func send(_ items: [(PracticePhrase, PracticeClip)]) async throws {
        guard configured else { throw Issue.unavailable }
        try beginRequest()
        defer { endRequest() }
        let code = invite
        guard Self.validHex(code, count: 32) else { throw Issue.invite }
        guard (1...6).contains(items.count), Set(items.map { $0.0.id }).count == items.count else {
            throw Issue.invalid
        }
        var receipts = try loadReceipts()
        let clips = try items.map { phrase, clip -> Clip in
            try Task.checkCancellation()
            guard PracticeCorpus.all.contains(phrase), clip.width == 256, clip.height == 160,
                  (8...650).contains(clip.frameCount), clip.url.isFileURL,
                  let data = try? Data(contentsOf: clip.url, options: .mappedIfSafe),
                  (501...6_291_456).contains(data.count) else { throw Issue.invalid }
            return Clip(id: phrase.id, frames: clip.frameCount, video: data)
        }
        let submission = Submission(version: PracticeCorpus.version, consent: "speechless-training-v1",
                                    speaker: receipts.speaker, clips: clips)
        let limit = 24 * 1024 * 1024
        let base64Bytes = clips.reduce(0) { $0 + 4 * (($1.video.count + 2) / 3) }
        guard base64Bytes < limit else { throw Issue.oversized }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = try encoder.encode(submission)
        guard body.count <= limit else { throw Issue.oversized }
        let fingerprint = Self.digest(body)
        let retry = pending?.digest == fingerprint ? pending?.receipt : nil
        let receipt = receipts.removals[fingerprint] ?? retry ?? (UUID().uuidString + UUID().uuidString)
            .replacingOccurrences(of: "-", with: "").lowercased()
        pending = (fingerprint, receipt)
        try Task.checkCancellation()
        let grantData = try await request(.ticket(code, fingerprint), receipt: receipt)
        guard let grant = try? JSONDecoder().decode(Grant.self, from: grantData),
              Self.validHex(grant.ticket, count: 64), (1...300).contains(grant.expiresIn)
        else { throw Issue.unconfirmed }
        try Task.checkCancellation()
        // Persist only after invitation approval, before sending the videos.
        // The invitation and upload ticket never enter the receipt store.
        if receipts.removals[fingerprint] == nil {
            receipts.removals[fingerprint] = receipt
            try save(receipts)
            // From here the file owns this speaker. If another window later
            // withdraws the final set, never revive the prior identifier.
            newSpeaker = UUID().uuidString.lowercased()
        }
        do {
            let data = try await request(.upload(grant.ticket, body), receipt: receipt)
            let response = try confirmation(data, receipt: receipt)
            guard response.count == clips.count else { throw Issue.unconfirmed }
        } catch Issue.offline, Issue.unconfirmed {
            // The server may already hold the clips. Keep the receipt and
            // avoid presenting a local cleanup as an unshared session.
            throw MissingConfirmation()
        }
        pending = nil
        invitation.withLock { if $0 == code { $0 = "" } }
        if let saved = try? String(contentsOf: inviteFile, encoding: .utf8), Self.clean(saved) == code {
            try? FileManager.default.removeItem(at: inviteFile)
        }
    }

    func withdrawAll() async throws {
        try beginRequest()
        defer { endRequest() }
        if hasReceipts {
            var receipts = try loadReceipts()
            for (fingerprint, receipt) in receipts.removals {
                try Task.checkCancellation()
                let data = try await request(.withdraw, receipt: receipt)
                guard try confirmation(data, receipt: receipt).removed == true else { throw Issue.unconfirmed }
                receipts.removals.removeValue(forKey: fingerprint)
                try save(receipts)
            }
        }
        pending = nil
        newSpeaker = UUID().uuidString.lowercased()
    }

    private enum Action {
        case ticket(String, String)
        case upload(String, Data)
        case withdraw
    }

    private func request(_ action: Action, receipt: String) async throws -> Data {
        guard let endpoint else { throw Issue.unavailable }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(receipt, forHTTPHeaderField: "X-Receipt")
        if synthetic { request.setValue("1", forHTTPHeaderField: "X-Synthetic") }
        var expected = 200
        switch action {
        case .ticket(let code, let digest):
            request.url = endpoint.deletingLastPathComponent().appendingPathComponent("ticket")
            request.httpMethod = "POST"
            request.setValue("Bearer " + code, forHTTPHeaderField: "Authorization")
            request.setValue(digest, forHTTPHeaderField: "X-Content-SHA256")
        case .upload(let grant, let body):
            expected = 201
            request.httpMethod = "POST"
            request.setValue("Bearer " + grant, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
            request.httpBody = body
        case .withdraw:
            request.httpMethod = "DELETE"
        }
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request, delegate: NoRedirects()) }
        catch {
            if Task.isCancelled { throw CancellationError() }
            throw Issue.offline
        }
        guard let http = response as? HTTPURLResponse else { throw Issue.unconfirmed }
        switch http.statusCode {
        case 401, 403: throw Issue.invite
        case 409:
            if case .withdraw = action { throw Issue.busy }
            throw Issue.used
        case 429: throw Issue.busy
        case 413: throw Issue.oversized
        case 415, 422: throw Issue.refused
        default: break
        }
        guard http.statusCode == expected else { throw Issue.unconfirmed }
        return data
    }

    private func confirmation(_ data: Data, receipt: String) throws -> Confirmation {
        guard let result = try? JSONDecoder().decode(Confirmation.self, from: data),
              result.id == Self.digest(Data(receipt.utf8)) else { throw Issue.unconfirmed }
        return result
    }

    private static func clean(_ code: String) -> String {
        code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func validHex(_ text: String, count: Int) -> Bool {
        text.utf8.count == count && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private func loadReceipts() throws -> Receipts {
        guard hasReceipts else { return Receipts(speaker: newSpeaker, removals: [:]) }
        guard let data = try? Data(contentsOf: receiptFile),
              let local = try? JSONDecoder().decode(Receipts.self, from: data),
              UUID(uuidString: local.speaker) != nil, !local.removals.isEmpty,
              local.removals.values.allSatisfy({ Self.validHex($0, count: 64) })
        else { throw Issue.storage }
        return local
    }

    private func save(_ receipts: Receipts) throws {
        let files = FileManager.default
        let directory = receiptFile.deletingLastPathComponent()
        do {
            if receipts.removals.isEmpty {
                // Removing the final confirmed receipt also forgets the speaker.
                try files.removeItem(at: receiptFile)
                return
            }
            try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            let temp = directory.appendingPathComponent(UUID().uuidString)
            defer { try? files.removeItem(at: temp) }
            let data = try JSONEncoder().encode(receipts)
            guard files.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]),
                  rename(temp.path, receiptFile.path) == 0 else { throw Issue.storage }
        } catch { throw Issue.storage }
    }
}
