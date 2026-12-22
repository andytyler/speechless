import CryptoKit
import Darwin
import Foundation

enum ModelGroup: String, CaseIterable, Hashable {
    case reader, tracking, flare, punctuation
}

/// The manifest describes data artifacts only. Checking installation never
/// contacts a publisher. A download starts only on an explicit download call.
struct ModelFiles {
    struct Artifact {
        let group: ModelGroup
        let path: String
        let source: URL
        let bytes: Int64
        let sha256: String
    }

    private static let reader = "https://huggingface.co/eschmechel/auto-avsr-lrs3-vsr-int8-onnx/resolve/9359b251b8d9b8e2d63bada99013bb92eee3b087/"
    private static let flare = "https://huggingface.co/krane5555/ghostwriter-flare/resolve/373e73efcc3fc801af34ffcc9f6a1b2f72f83af0/flare-large/"
    private static let punctuation = "https://huggingface.co/1-800-BAD-CODE/punctuation_fullstop_truecase_english/resolve/b26fd1c40e88678859048898218ea4edcc24c84a/"

    static let manifest: [Artifact] = [
        Artifact(group: .reader, path: "tokens.json", source: URL(string: reader + "tokens.json")!,
                 bytes: 78_452, sha256: "97f0f20cfebadaf51f7cdb9e7a26835fa0fbd6a956701434e899a4f9934d979c"),
        Artifact(group: .reader, path: "lip.onnx", source: URL(string: reader + "lipread_ctc.int8.onnx")!,
                 bytes: 203_357_712, sha256: "da02d72ee472eb3d7d50f7dd309bfe81973acb4cac8bb770dd86aa97872f195b"),
        Artifact(group: .tracking, path: "landmarks.task",
                 source: URL(string: "https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task")!,
                 bytes: 3_758_596, sha256: "64184e229b263107bc2b804c6625db1341ff2bb731874b0bcc2fe6544e0bc9ff"),
        Artifact(group: .flare, path: "flare-large/manifest.json", source: URL(string: flare + "manifest.json")!,
                 bytes: 842, sha256: "3aae898292652f5f9962bbd28173d8998db76264a6c979000c237852831298b5"),
        Artifact(group: .flare, path: "flare-large/decoder.safetensors", source: URL(string: flare + "decoder.safetensors")!,
                 bytes: 114_976_376, sha256: "4210821511027777e797fc2123da04b68d7df90975fa4fcd80fe753c8c83ab49"),
        Artifact(group: .flare, path: "flare-large/encoder.safetensors", source: URL(string: flare + "encoder.safetensors")!,
                 bytes: 686_293_816, sha256: "d21732f1f63a4cd118e3de31b2e6b42563e75cb92f3ec6e5a26711e68b190728"),
        Artifact(group: .punctuation, path: "punctuation/english.model", source: URL(string: punctuation + "spe_32k_lc_en.model")!,
                 bytes: 587_902, sha256: "9e86d0263de80b3b68327a21f5350c8cdf846e4c4400253c9baf05e3d44871c3"),
        Artifact(group: .punctuation, path: "punctuation/english.onnx", source: URL(string: punctuation + "punct_cap_seg_en.onnx")!,
                 bytes: 209_532_928, sha256: "dd922d459da618cd324280889740608b76fb3e9e61d3f402291be1251f91421b")
    ]

    let root: URL
    private let artifacts: [Artifact]
    private let configuration: URLSessionConfiguration

    init(root: URL = URL.applicationSupportDirectory.appending(path: "Speechless", directoryHint: .isDirectory)) {
        self.init(root: root, artifacts: Self.manifest, configuration: .ephemeral)
    }

    init(root: URL, artifacts: [Artifact], configuration: URLSessionConfiguration) {
        self.root = root
        self.artifacts = artifacts
        self.configuration = configuration
    }

    func size(_ group: ModelGroup) -> Int64 {
        artifacts.filter { $0.group == group }.reduce(0) { $0 + $1.bytes }
    }

    func missing(_ group: ModelGroup) -> Int64 {
        artifacts.filter { $0.group == group && !installed($0) }.reduce(0) { $0 + $1.bytes }
    }

    private func installed(_ item: Artifact) -> Bool {
        // The FLARE and FLARE-LLM profiles may share an encoder via symlink.
        let file = root.appending(path: item.path).resolvingSymlinksInPath()
        guard let attrs = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              attrs.isRegularFile == true, let bytes = attrs.fileSize, Int64(bytes) == item.bytes else { return false }
        return FileManager.default.isReadableFile(atPath: file.path)
    }

    func download(_ groups: Set<ModelGroup>, progress: @escaping (Int64) -> Void) async throws {
        try Task.checkCancellation()
        let pending = artifacts.filter { groups.contains($0.group) && !installed($0) }
        guard !pending.isEmpty else { return }
        let config = configuration.copy() as! URLSessionConfiguration
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 7200
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var completed: Int64 = 0
        for item in pending {
            try Task.checkCancellation()
            let delegate = ModelTransfer(limit: item.bytes) { [completed] amount in progress(completed + amount) }
            do {
                try await install(item, session: session, delegate: delegate)
            } catch {
                try Task.checkCancellation()
                throw error
            }
            completed += item.bytes
            progress(completed)
        }
    }

    private func install(_ item: Artifact, session: URLSession, delegate: ModelTransfer) async throws {
        guard item.source.scheme == "https" else { throw InstallError.source(item.path) }
        let files = FileManager.default
        let destination = root.appending(path: item.path)
        let directory = destination.deletingLastPathComponent()
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        // URLSession streams to a temporary file. Never materialize a complete
        // model in memory or publish a partial file under its final name.
        let (temp, response) = try await session.download(for: URLRequest(url: item.source), delegate: delegate)
        defer { try? files.removeItem(at: temp) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme == "https" else {
            throw InstallError.source(item.path)
        }
        let stage = directory.appending(path: ".\(UUID().uuidString).part")
        try files.moveItem(at: temp, to: stage)
        defer { try? files.removeItem(at: stage) }
        try verify(stage, item: item)
        try Task.checkCancellation()
        // Same-directory rename is atomic even when replacing a truncated file.
        guard rename(stage.path, destination.path) == 0 else { throw InstallError.write(item.path) }
    }

    private func verify(_ url: URL, item: Artifact) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard try file.seekToEnd() == UInt64(item.bytes) else { throw InstallError.integrity(item.path) }
        try file.seek(toOffset: 0)
        var checksum = SHA256()
        while let data = try file.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            checksum.update(data: data)
        }
        let digest = checksum.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == item.sha256 else { throw InstallError.integrity(item.path) }
    }

    enum InstallError: LocalizedError {
        case source(String), integrity(String), write(String)
        var errorDescription: String? {
            switch self {
            case .source(let path): return "The publisher couldn’t provide \(path). Try again later."
            case .integrity(let path): return "The download for \(path) failed verification. Please retry."
            case .write(let path): return "Couldn’t install \(path). Check your free space and folder permissions."
            }
        }
    }
}

/// One instance per file. KVO exposes bytes received for async URLSession
/// downloads without buffering the response or polling the main run loop.
private final class ModelTransfer: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let limit: Int64
    private let report: (Int64) -> Void
    private var observation: NSKeyValueObservation?
    private var lastUpdate: TimeInterval = 0

    init(limit: Int64, report: @escaping (Int64) -> Void) {
        self.limit = limit
        self.report = report
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.observe(\.countOfBytesReceived) { [weak self] task, _ in
            guard let self else { return }
            let bytes = task.countOfBytesReceived
            if bytes > self.limit { task.cancel(); return }
            let now = ProcessInfo.processInfo.systemUptime
            // Reserve the last byte until the integrity and rename steps succeed.
            if bytes > 0, bytes < self.limit, now - self.lastUpdate >= 0.10 {
                self.lastUpdate = now
                self.report(bytes)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? request : nil)
    }
}
