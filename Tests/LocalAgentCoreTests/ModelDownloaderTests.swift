import Foundation
import XCTest

@testable import LocalAgentCore

#if canImport(Darwin)
    /// Serves canned Hugging Face responses for the host `stub.invalid` (URLSession.shared only).
    final class StubHubProtocol: URLProtocol {
        nonisolated(unsafe) static var responses: [String: (status: Int, body: String)] = [:]
        nonisolated(unsafe) static var requestedPaths: [String] = []

        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "stub.invalid" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else { return }
            Self.requestedPaths.append(url.path)
            let (status, body) = Self.responses[url.path] ?? (404, "")
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)
            if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    final class ModelDownloaderTests: XCTestCase {
        private var modelsDirectory: URL!

        override func setUp() {
            super.setUp()
            modelsDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            StubHubProtocol.requestedPaths = []
            StubHubProtocol.responses = [
                "/api/models/org/new-model/tree/main": (
                    200,
                    #"[{"type":"file","path":"config.json","size":120},{"type":"file","path":"model.safetensors","size":31000000000,"lfs":{"oid":"abc","size":31000000000}}]"#
                ),
                "/org/new-model/resolve/main/config.json": (200, #"{"model_type": "qwen4_moe"}"#),
            ]
            URLProtocol.registerClass(StubHubProtocol.self)
        }

        override func tearDown() {
            URLProtocol.unregisterClass(StubHubProtocol.self)
            try? FileManager.default.removeItem(at: modelsDirectory)
            super.tearDown()
        }

        private func downloader(supports: @escaping @Sendable (String) async -> Bool) throws -> ModelDownloader {
            ModelDownloader(
                modelsDirectory: modelsDirectory, endpoint: try XCTUnwrap(URL(string: "https://stub.invalid")),
                supportsArchitecture: supports)
        }

        func testUnsupportedArchitectureIsRefusedBeforeAnyFileIsDownloaded() async throws {
            let downloader = try downloader { $0 == "gemma4" }
            do {
                _ = try await downloader.download(repo: "org/new-model") { _ in }
                XCTFail("the download should have been refused")
            } catch let error as DownloadError {
                XCTAssertEqual(error, .unsupportedArchitecture(repo: "org/new-model", modelType: "qwen4_moe"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: downloader.directory(for: "org/new-model").path))
            XCTAssertFalse(StubHubProtocol.requestedPaths.contains { $0.hasSuffix(".safetensors") })
        }

        func testRemoteArchitectureReadsConfigAndToleratesMissingConfig() async throws {
            let downloader = try downloader { _ in true }
            let found = await downloader.remoteArchitecture(repo: "org/new-model")
            XCTAssertEqual(found, "qwen4_moe")
            let missing = await downloader.remoteArchitecture(repo: "org/other-model")
            XCTAssertNil(missing)
        }
    }
#endif
