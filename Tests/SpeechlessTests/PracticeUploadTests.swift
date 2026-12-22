import CryptoKit
import Foundation
import XCTest
@testable import Speechless

/// Isolate all requests, including redirects, from the network.
private final class PracticeTransport: URLProtocol {
    static var respond: ((URLRequest, String, String) throws -> (Int, [String: Any]))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            let ticket = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Receipt"))
            let id = SHA256.hash(data: Data(ticket.utf8)).map { String(format: "%02x", $0) }.joined()
            let (status, reply) = try XCTUnwrap(Self.respond)(request, ticket, id)
            let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: reply))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

final class PracticeUploadTests: XCTestCase {
    private let endpoint = URL(string: "https://speechless.invalid/v1/practice")!
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var directory: URL { root.appendingPathComponent("receipts") }
    private let video = Data(repeating: 0xaf, count: 780)
    private let grant = (UUID().uuidString + UUID().uuidString).lowercased().replacingOccurrences(of: "-", with: "")

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        PracticeTransport.respond = nil
        try FileManager.default.removeItem(at: root)
    }

    private func client(synthetic: Bool = false) -> PracticeUpload {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PracticeTransport.self]
        return PracticeUpload(endpoint: endpoint, directory: directory,
                              session: URLSession(configuration: config), synthetic: synthetic)
    }

    private func item(_ index: Int) throws -> (PracticePhrase, PracticeClip) {
        let file = root.appendingPathComponent("clip-\(index).mp4")
        try Data(repeating: 0xaf + UInt8(index), count: video.count).write(to: file)
        return (PracticeCorpus.all[index], PracticeClip(url: file, duration: 1, frameCount: 25,
                                                       width: 256, height: 160, fps: 25))
    }

    private func batch(startingAt start: Int = 0) throws -> [(PracticePhrase, PracticeClip)] {
        try (start..<(start + 6)).map(item)
    }

    private func payload(_ request: URLRequest, digest: String? = nil, bytes: String? = nil) throws -> [String: Any] {
        let body: Data
        if let data = request.httpBody {
            body = data
        } else {
            let stream = try XCTUnwrap(request.httpBodyStream)
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            var collected = Data()
            while true {
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count < 0 { throw URLError(.cannotDecodeContentData) }
                if count == 0 { break }
                collected.append(contentsOf: bytes.prefix(count))
            }
            body = collected
        }
        if let bytes { XCTAssertEqual(bytes, String(body.count)) }
        if let digest {
            XCTAssertEqual(SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined(), digest)
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    private func expectFailure(_ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("The unconfirmed operation must fail")
        } catch { XCTAssertTrue(error is LocalizedError) }
    }

    func testReservationBeforePostAndVerifiedRetryAcrossRelaunch() async throws {
        let takes = try batch()
        let take = takes[0]
        var attempts = 0
        var removals = 0
        var tickets = Set<String>()
        var digests = Set<String>()
        var uploadBytes: String?
        PracticeTransport.respond = { [self] request, ticket, id in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Synthetic"), "1")
            XCTAssertEqual(ticket.count, 64)
            XCTAssertTrue(ticket.allSatisfy(\.isHexDigit))
            tickets.insert(ticket)
            if request.url?.path == "/v1/ticket" {
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Consent"), "speechless-training-v2")
                uploadBytes = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Upload-Bytes"))
                XCTAssertNil(request.httpBody)
                XCTAssertNil(request.httpBodyStream)
                digests.insert(try XCTUnwrap(request.value(forHTTPHeaderField: "X-Content-SHA256")))
                return (200, ["ticket": grant, "expiresIn": 300])
            }
            XCTAssertEqual(request.url, endpoint)
            let file = directory.appendingPathComponent("checks.json")
            let disk = try String(contentsOf: file, encoding: .utf8)
            XCTAssertTrue(disk.contains(ticket))
            XCTAssertFalse(disk.contains(grant))
            XCTAssertFalse(disk.contains(video.base64EncodedString()))
            XCTAssertFalse(disk.contains(take.0.text))
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            if request.httpMethod == "DELETE" {
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                removals += 1
                return (200, ["removed": removals > 1, "id": id])
            }
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + grant)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let json = try payload(request, digest: XCTUnwrap(digests.first), bytes: XCTUnwrap(uploadBytes))
            XCTAssertEqual(json["consent"] as? String, "speechless-training-v2")
            XCTAssertEqual(json["version"] as? String, PracticeCorpus.version)
            XCTAssertTrue(disk.contains(try XCTUnwrap(json["speaker"] as? String)))
            let clips = try XCTUnwrap(json["clips"] as? [[String: Any]])
            XCTAssertEqual(clips.count, takes.count)
            XCTAssertEqual(clips[0]["id"] as? String, take.0.id)
            XCTAssertEqual(clips[0]["frames"] as? Int, take.1.frameCount)
            XCTAssertEqual(clips[0]["video"] as? String, video.base64EncodedString())
            attempts += 1
            switch attempts {
            case 1: throw URLError(.timedOut)
            case 2: return (201, ["id": "wrong", "count": takes.count])
            case 3: return (201, ["id": id, "count": takes.count - 1])
            default: return (201, ["id": id, "count": takes.count])
            }
        }
        XCTAssertFalse(client(synthetic: true).hasReceipts)
        for _ in 1...3 {
            do {
                try await client(synthetic: true).send(takes)
                XCTFail("Unconfirmed upload should be reported")
            } catch {
                XCTAssertTrue(error is PracticeUpload.MissingConfirmation)
            }
            XCTAssertTrue(client(synthetic: true).hasReceipts)
        }
        let upload = client(synthetic: true)
        try await upload.send(takes)
        XCTAssertFalse(client().hasReceipts)
        await expectFailure { try await upload.withdrawAll() }
        XCTAssertTrue(client(synthetic: true).hasReceipts)
        try await client(synthetic: true).withdrawAll()
        XCTAssertFalse(client(synthetic: true).hasReceipts)
        XCTAssertEqual(tickets.count, 1)
        XCTAssertEqual(digests.count, 1)
        XCTAssertEqual(removals, 2)
    }

    func testPartialWithdrawalAndSpeakerReset() async throws {
        let upload = client()
        var speakers = Set<String>()
        var outstanding = Set<String>()
        var deletions = 0
        PracticeTransport.respond = { [self] request, ticket, id in
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Synthetic"))
            if request.url?.path == "/v1/ticket" {
                return (200, ["ticket": grant, "expiresIn": 300])
            }
            if request.httpMethod == "POST" {
                let json = try payload(request)
                let speaker = try XCTUnwrap(json["speaker"] as? String)
                XCTAssertTrue(speaker.range(of: "^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$",
                                            options: .regularExpression) != nil)
                speakers.insert(speaker)
                outstanding.insert(ticket)
                return (201, ["count": 6, "id": id])
            }
            deletions += 1
            if deletions == 2 { return (200, ["id": "wrong", "removed": true]) }
            XCTAssertNotNil(outstanding.remove(ticket))
            return (200, ["id": id, "removed": true])
        }
        try await upload.send(batch())
        try await upload.send(batch(startingAt: 6))
        XCTAssertEqual(speakers.count, 1)
        XCTAssertEqual(outstanding.count, 2)
        await expectFailure { try await upload.withdrawAll() }
        XCTAssertEqual(outstanding.count, 1)
        XCTAssertTrue(upload.hasReceipts)
        try await client().withdrawAll()
        XCTAssertFalse(upload.hasReceipts)
        XCTAssertEqual(deletions, 3)
        try await upload.send(batch())
        XCTAssertEqual(speakers.count, 2)
    }

    func testRefusedOrLostTicketDoesNotSaveAReceiptOrChangeBinding() async throws {
        let upload = client()
        XCTAssertTrue(upload.configured)
        let takes = try batch()
        var tickets = Set<String>()
        var hashes = Set<String>()
        var requests = 0
        PracticeTransport.respond = { [self] request, ticket, _ in
            XCTAssertEqual(request.url?.path, "/v1/ticket")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            tickets.insert(ticket)
            hashes.insert(try XCTUnwrap(request.value(forHTTPHeaderField: "X-Content-SHA256")))
            requests += 1
            if requests == 1 { throw URLError(.timedOut) }
            if requests == 2 { return (401, [:]) }
            if requests == 3 { return (409, [:]) }
            if requests == 4 { return (429, [:]) }
            if requests == 5 { return (200, ["ticket": grant, "expiresIn": 0]) }
            if requests == 6 { return (200, ["ticket": grant, "expiresIn": 301]) }
            return (200, ["ticket": "bad", "expiresIn": 300])
        }
        for _ in 0..<7 {
            await expectFailure { try await upload.send(takes) }
            XCTAssertFalse(upload.hasReceipts)
        }
        XCTAssertEqual(tickets.count, 1)
        XCTAssertEqual(hashes.count, 1)
        XCTAssertEqual(requests, 7)
    }

    func testFreshClientRequestsTicketForExactEncodedSubmissionThenSendsClips() async throws {
        let upload = client()
        let clips = try batch()
        var paths: [String] = []
        var digest: String?
        var size: String?
        var receipt: String?
        PracticeTransport.respond = { [self] request, binding, id in
            paths.append(try XCTUnwrap(request.url?.path))
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Synthetic"))
            if request.url?.path == "/v1/ticket" {
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertNil(request.httpBody)
                XCTAssertNil(request.httpBodyStream)
                XCTAssertFalse(upload.hasReceipts)
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Consent"), "speechless-training-v2")
                digest = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Content-SHA256"))
                size = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Upload-Bytes"))
                receipt = binding
                return (200, ["ticket": grant, "expiresIn": 300])
            }
            XCTAssertEqual(request.url, endpoint)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + grant)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Length"), size)
            XCTAssertEqual(binding, receipt)
            XCTAssertTrue(upload.hasReceipts)
            let json = try payload(request, digest: XCTUnwrap(digest), bytes: XCTUnwrap(size))
            XCTAssertEqual(json["consent"] as? String, "speechless-training-v2")
            let sent = try XCTUnwrap(json["clips"] as? [[String: Any]])
            XCTAssertEqual(sent.compactMap { $0["id"] as? String }, clips.map { $0.0.id })
            return (201, ["id": id, "count": sent.count])
        }
        try await upload.send(clips)
        XCTAssertEqual(paths, ["/v1/ticket", "/v1/practice"])
        XCTAssertTrue(client().hasReceipts)
    }

    func testExistingRemovalReceiptsStillWorkWithoutNewSubmission() async throws {
        let receipt = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        let digest = SHA256.hash(data: video).map { String(format: "%02x", $0) }.joined()
        let data = try JSONSerialization.data(withJSONObject: [
            "speaker": UUID().uuidString.lowercased(), "removals": [digest: receipt]
        ])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("receipts.json"))
        var deletions = 0
        PracticeTransport.respond = { [self] request, binding, id in
            XCTAssertEqual(request.url, endpoint)
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Consent"))
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Upload-Bytes"))
            XCTAssertEqual(binding, receipt)
            deletions += 1
            return (200, ["id": id, "removed": true])
        }
        try await client().withdrawAll()
        XCTAssertEqual(deletions, 1)
        XCTAssertFalse(client().hasReceipts)
    }

    func testNoNetworkOrReceiptForInvalidInputs() async throws {
        let upload = client()
        let takes = try batch()
        XCTAssertFalse(PracticeUpload(endpoint: URL(string:"http://speechless.invalid/v1/practice"),
                                      directory: directory).configured)
        XCTAssertTrue(PracticeUpload(endpoint: endpoint, directory: directory).configured)
        PracticeTransport.respond = { _, _, _ in
            XCTFail("Invalid batch reached the ticket service")
            return (400, [:])
        }
        await expectFailure { try await upload.send([]) }
        await expectFailure { try await upload.send(Array(takes.dropLast())) }
        await expectFailure { try await upload.send(takes + [item(6)]) }
        var duplicates = takes
        duplicates[1].0 = takes[0].0
        await expectFailure { try await upload.send(duplicates) }
        // Different files and prompt IDs must still carry different video data.
        try video.write(to: takes[1].1.url)
        await expectFailure { try await upload.send(takes) }
        try FileManager.default.removeItem(at: takes[0].1.url)
        await expectFailure { try await upload.send(takes) }
        XCTAssertFalse(upload.hasReceipts)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testSizeLimitAccountsForBase64BeforeTicketRequest() async throws {
        let upload = client()
        let takes = try batch()
        for (_, clip) in takes {
            let file = try FileHandle(forWritingTo: clip.url)
            try file.truncate(atOffset: 3 * 1024 * 1024)
            try file.close()
        }
        do {
            try await upload.send(takes)
            XCTFail("The encoded payload exceeds the service limit")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The recordings are too large. Try shorter takes.")
        }
        XCTAssertFalse(upload.hasReceipts)
    }
}
