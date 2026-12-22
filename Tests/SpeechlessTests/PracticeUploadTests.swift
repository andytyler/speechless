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
    private let code = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    private let grant = (UUID().uuidString + UUID().uuidString).lowercased().replacingOccurrences(of: "-", with: "")

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        PracticeTransport.respond = nil
        try FileManager.default.removeItem(at: root)
    }

    private func client(synthetic: Bool = false, fromDisk: Bool = false) -> PracticeUpload {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PracticeTransport.self]
        return PracticeUpload(endpoint: endpoint, publishKey: fromDisk ? nil : code, directory: directory,
                              session: URLSession(configuration: config), synthetic: synthetic)
    }

    private func item(_ index: Int) throws -> (PracticePhrase, PracticeClip) {
        let file = root.appendingPathComponent("clip-\(index).mp4")
        try video.write(to: file)
        return (PracticeCorpus.all[index], PracticeClip(url: file, duration: 1, frameCount: 25,
                                                       width: 256, height: 160, fps: 25))
    }

    private func payload(_ request: URLRequest, digest: String? = nil) throws -> [String: Any] {
        let body: Data
        if let data = request.httpBody {
            body = data
        } else {
            let stream = try XCTUnwrap(request.httpBodyStream)
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            let count = stream.read(&bytes, maxLength: bytes.count)
            body = Data(bytes.prefix(max(count, 0)))
        }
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
        let take = try item(0)
        var attempts = 0
        var removals = 0
        var tickets = Set<String>()
        var digests = Set<String>()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let invitation = directory.appendingPathComponent("invite.txt")
        try "  \(code)\n".write(to: invitation, atomically: true, encoding: .utf8)
        PracticeTransport.respond = { [self] request, ticket, id in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Synthetic"), "1")
            XCTAssertEqual(ticket.count, 64)
            XCTAssertTrue(ticket.allSatisfy(\.isHexDigit))
            tickets.insert(ticket)
            if request.url?.path == "/v1/ticket" {
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + code)
                XCTAssertNil(request.httpBody)
                digests.insert(try XCTUnwrap(request.value(forHTTPHeaderField: "X-Content-SHA256")))
                return (200, ["ticket": grant, "expiresIn": 300])
            }
            XCTAssertEqual(request.url, endpoint)
            let file = directory.appendingPathComponent("checks.json")
            let disk = try String(contentsOf: file, encoding: .utf8)
            XCTAssertTrue(disk.contains(ticket))
            XCTAssertFalse(disk.contains(code))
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
            let json = try payload(request, digest: XCTUnwrap(digests.first))
            XCTAssertEqual(json["consent"] as? String, "speechless-training-v1")
            XCTAssertEqual(json["version"] as? String, PracticeCorpus.version)
            XCTAssertTrue(disk.contains(try XCTUnwrap(json["speaker"] as? String)))
            let clips = try XCTUnwrap(json["clips"] as? [[String: Any]])
            XCTAssertEqual(clips.count, 1)
            XCTAssertEqual(clips[0]["id"] as? String, take.0.id)
            XCTAssertEqual(clips[0]["frames"] as? Int, take.1.frameCount)
            XCTAssertEqual(clips[0]["video"] as? String, video.base64EncodedString())
            attempts += 1
            switch attempts {
            case 1: throw URLError(.timedOut)
            case 2: return (201, ["id": "wrong", "count": 1])
            case 3: return (201, ["id": id, "count": 2])
            default: return (201, ["id": id, "count": 1])
            }
        }
        XCTAssertFalse(client(synthetic: true).hasReceipts)
        for _ in 1...3 {
            do {
                try await client(synthetic: true, fromDisk: true).send([take])
                XCTFail("Unconfirmed upload should be reported")
            } catch {
                XCTAssertTrue(error is PracticeUpload.MissingConfirmation)
            }
            XCTAssertTrue(client(synthetic: true).hasReceipts)
            XCTAssertTrue(FileManager.default.fileExists(atPath: invitation.path))
        }
        let upload = client(synthetic: true, fromDisk: true)
        XCTAssertEqual(upload.invite, code)
        try await upload.send([take])
        XCTAssertEqual(upload.invite, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: invitation.path))
        XCTAssertFalse(client().hasReceipts)
        await expectFailure { try await upload.withdrawAll() }
        XCTAssertTrue(client(synthetic: true).hasReceipts)
        try await client(synthetic: true, fromDisk: true).withdrawAll()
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
                return (201, ["count": 1, "id": id])
            }
            deletions += 1
            if deletions == 2 { return (200, ["id": "wrong", "removed": true]) }
            XCTAssertNotNil(outstanding.remove(ticket))
            return (200, ["id": id, "removed": true])
        }
        try await upload.send([item(0)])
        upload.invite = code
        try await upload.send([item(1)])
        XCTAssertEqual(speakers.count, 1)
        XCTAssertEqual(outstanding.count, 2)
        await expectFailure { try await upload.withdrawAll() }
        XCTAssertEqual(outstanding.count, 1)
        XCTAssertTrue(upload.hasReceipts)
        try await client().withdrawAll()
        XCTAssertFalse(upload.hasReceipts)
        XCTAssertEqual(deletions, 3)
        upload.invite = code
        try await upload.send([item(0)])
        XCTAssertEqual(speakers.count, 2)
    }

    func testRefusedOrLostTicketDoesNotSaveAReceiptOrChangeBinding() async throws {
        let upload = client(fromDisk: true)
        XCTAssertTrue(upload.configured)
        let take = try item(0)
        var tickets = Set<String>()
        var hashes = Set<String>()
        var requests = 0
        PracticeTransport.respond = { request, ticket, _ in
            XCTAssertEqual(request.url?.path, "/v1/ticket")
            tickets.insert(ticket)
            hashes.insert(try XCTUnwrap(request.value(forHTTPHeaderField: "X-Content-SHA256")))
            requests += 1
            if requests == 1 { throw URLError(.timedOut) }
            if requests == 2 { return (401, [:]) }
            if requests == 3 { return (409, [:]) }
            return (200, ["ticket": "bad", "expiresIn": 300])
        }
        await expectFailure { try await upload.send([take]) }
        XCTAssertEqual(requests, 0)
        upload.invite = code
        for _ in 0..<4 {
            await expectFailure { try await upload.send([take]) }
            XCTAssertFalse(upload.hasReceipts)
        }
        XCTAssertEqual(tickets.count, 1)
        XCTAssertEqual(hashes.count, 1)
        XCTAssertEqual(requests, 4)
    }

    func testAReplacementInvitationSurvivesConfirmation() async throws {
        let upload = client()
        let invitation = directory.appendingPathComponent("invite.txt")
        let nextCode = String(code.reversed())
        PracticeTransport.respond = { [self] request, _, id in
            if request.url?.path == "/v1/ticket" {
                return (200, ["ticket": grant, "expiresIn": 300])
            }
            try nextCode.write(to: invitation, atomically: true, encoding: .utf8)
            upload.invite = nextCode
            return (201, ["id": id, "count": 1])
        }
        try await upload.send([item(0)])
        XCTAssertEqual(upload.invite, nextCode)
        XCTAssertEqual(client(fromDisk: true).invite, nextCode)
    }

    func testNoNetworkOrReceiptForInvalidInputs() async throws {
        let upload = client()
        let take = try item(0)
        XCTAssertFalse(PracticeUpload(endpoint: URL(string:"http://speechless.invalid/v1/practice"),
                                      publishKey: "invalid", directory: directory).configured)
        XCTAssertTrue(PracticeUpload(endpoint: endpoint, directory: directory).configured)
        await expectFailure { try await upload.send([]) }
        await expectFailure { try await upload.send([take, take]) }
        try FileManager.default.removeItem(at: take.1.url)
        await expectFailure { try await upload.send([take]) }
        XCTAssertFalse(upload.hasReceipts)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testSizeLimitAccountsForBase64BeforeTicketRequest() async throws {
        let upload = client()
        let clip = try item(0).1
        let file = try FileHandle(forWritingTo: clip.url)
        try file.truncate(atOffset: 6 * 1024 * 1024)
        try file.close()
        do {
            try await upload.send(PracticeCorpus.all.prefix(3).map { ($0, clip) })
            XCTFail("The encoded payload exceeds the service limit")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Select fewer clips and try again.")
        }
        XCTAssertFalse(upload.hasReceipts)
    }
}
