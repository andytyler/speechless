import CryptoKit
import XCTest
@testable import Speechless

// This protocol handles every request inside the disposable test session.
// It has no real host, shared cache, or connection to a model publisher.
private final class ModelStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let status = url.path == "/denied" ? 403 : 200
        let partial = url.path == "/wait"
        let headers = partial ? ["Content-Length": "300000"] : nil
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body = partial ? Data(repeating: 65, count: 100_000) : Data(url.lastPathComponent.utf8)
        client?.urlProtocol(self, didLoad: body)
        if !partial { client?.urlProtocolDidFinishLoading(self) }
    }
}

final class ModelFilesTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func item(_ path: String, _ payload: String, expected: String? = nil,
                      group: ModelGroup = .reader, scheme: String = "https") -> ModelFiles.Artifact {
        let body = Data((expected ?? payload).utf8)
        let hash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        return ModelFiles.Artifact(group: group, path: path, source: URL(string: "\(scheme)://example.invalid/\(payload)")!,
                                   bytes: Int64(body.count), sha256: hash)
    }

    private func models(_ items: [ModelFiles.Artifact]) -> ModelFiles {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ModelStub.self]
        return ModelFiles(root: root, artifacts: items, configuration: config)
    }

    func testPinnedCatalogAndEmptyFolderTotals() {
        let files = ModelFiles(root: root)
        XCTAssertEqual(files.size(.reader), 203_436_164)
        XCTAssertEqual(files.size(.tracking), 3_758_596)
        XCTAssertEqual(files.size(.flare), 801_271_034)
        XCTAssertEqual(files.size(.punctuation), 210_120_830)
        XCTAssertEqual(Set(ModelFiles.manifest.map(\.path)).count, 8)
        for group in ModelGroup.allCases { XCTAssertEqual(files.missing(group), files.size(group)) }
        for model in ModelFiles.manifest {
            XCTAssertEqual(model.source.scheme, "https")
            XCTAssertFalse(model.source.path.contains("/main/"))
            XCTAssertEqual(model.sha256.count, 64)
            XCTAssertTrue(model.sha256.allSatisfy(\.isHexDigit))
        }
    }

    func testSharedEncoderLinkMustResolveToACompleteRegularFile() throws {
        let files = models([item("encoder", "abc", group: .flare)])
        let target = root.appending(path: "shared")
        try FileManager.default.createSymbolicLink(at: root.appending(path: "encoder"), withDestinationURL: target)
        XCTAssertEqual(files.missing(.flare), 3)
        try Data("ab".utf8).write(to: target)
        XCTAssertEqual(files.missing(.flare), 3)
        try Data("abc".utf8).write(to: target)
        XCTAssertEqual(files.missing(.flare), 0)
    }

    func testRetrySkipsVerifiedFilesAndOnlyReportsNewBytes() async throws {
        let first = item("first", "abc")
        let optional = item("other", "abc", group: .punctuation)
        let failed = models([first, item("folder/second", "denied"), optional])
        do {
            try await failed.download([.reader]) { _ in }
            XCTFail("An HTTP error must fail the download")
        } catch ModelFiles.InstallError.source { }
        XCTAssertEqual(failed.missing(.reader), 6)
        // This URL would fail if the successful first file were fetched again.
        let retry = models([item("first", "denied", expected: "abc"), item("folder/second", "123456"), optional])
        var progress = [Int64]()
        try await retry.download([.reader]) { progress.append($0) }
        XCTAssertEqual(progress.last, 6)
        XCTAssertEqual(progress, progress.sorted())
        XCTAssertEqual(retry.missing(.reader), 0)
        XCTAssertEqual(retry.missing(.punctuation), 3)
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "folder/second")), Data("123456".utf8))
        try await retry.download([.reader]) { _ in XCTFail("Already installed") }
    }

    func testWrongDigestOrLengthCannotReplaceAnExistingFile() async throws {
        let url = root.appending(path: "weights")
        let old = Data("old".utf8)
        try old.write(to: url)
        for payload in ["altered", "short"] {
            let files = models([item("weights", payload, expected: "correct")])
            do {
                try await files.download([.reader]) { _ in }
                XCTFail("Unverified data should never be installed")
            } catch ModelFiles.InstallError.integrity { }
            XCTAssertEqual(try Data(contentsOf: url), old)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["weights"])
        }
        try await models([item("weights", "correct")]).download([.reader]) { _ in }
        XCTAssertEqual(try Data(contentsOf: url), Data("correct".utf8))
    }

    func testNonHTTPSRejectedBeforeFetching() async throws {
        do {
            try await models([item("file", "abc", scheme: "http")]).download([.reader]) { _ in }
            XCTFail("Unencrypted source must be rejected")
        } catch ModelFiles.InstallError.source { }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testCancellingDuringTransferLeavesNoPartialFile() async throws {
        let files = models([item("file", "wait", expected: String(repeating: "A", count: 300_000))])
        let progress = expectation(description: "Partial response arrived")
        let task = Task {
            try await files.download([.reader]) { bytes in
                XCTAssertGreaterThan(bytes, 0)
                XCTAssertLessThan(bytes, 300_000)
                progress.fulfill()
            }
        }
        await fulfillment(of: [progress], timeout: 3)
        task.cancel()
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError { }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
