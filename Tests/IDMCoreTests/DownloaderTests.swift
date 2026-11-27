import Foundation
import Testing

@testable import IDMCore

/// Each test uses its own host so tests can run in parallel against the shared registry.
@Suite struct DownloaderTests {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "IDMTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func makeDownloader() -> Downloader {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockServer.self]
        return Downloader(configuration: config)
    }

    private func randomData(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: .min ... .max) })
    }

    @Test func segmentedDownloadReassemblesFile() async throws {
        let url = URL(string: "https://ranges.test/video.mp4")!
        let data = randomData(1_000_003)
        MockServer.register(url, data: data, supportsRanges: true)

        let options = DownloadOptions(connections: 8, minimumSplitSize: 4096, bufferSize: 8192)
        let file = try await makeDownloader().download(from: url, to: directory, options: options).fileURL

        #expect(file.lastPathComponent == "video.mp4")
        #expect(try Data(contentsOf: file) == data)
        #expect(MockServer.rangeRequestCount(for: url) > 1)
    }

    @Test func fallsBackToSingleStreamWithoutRangeSupport() async throws {
        let url = URL(string: "https://norange.test/archive.zip")!
        let data = randomData(300_000)
        MockServer.register(url, data: data, supportsRanges: false)

        let file = try await makeDownloader().download(from: url, to: directory).fileURL
        #expect(try Data(contentsOf: file) == data)
    }

    @Test func retriesSegmentAfterDroppedConnection() async throws {
        let url = URL(string: "https://flaky.test/image.iso")!
        let data = randomData(200_000)
        MockServer.register(url, data: data, supportsRanges: true, dropFirstRangedResponses: 2)

        let options = DownloadOptions(connections: 2, minimumSplitSize: 4096, bufferSize: 4096)
        let file = try await makeDownloader().download(from: url, to: directory, options: options).fileURL
        #expect(try Data(contentsOf: file) == data)
    }

    @Test func existingFileIsNotOverwritten() async throws {
        let url = URL(string: "https://dupe.test/notes.txt")!
        let data = randomData(10_000)
        MockServer.register(url, data: data, supportsRanges: true)
        try Data("old".utf8).write(to: directory.appending(path: "notes.txt"))

        let file = try await makeDownloader().download(from: url, to: directory).fileURL
        #expect(file.lastPathComponent == "notes (1).txt")
    }

    @Test func finishedFilesNeverOverwriteEachOther() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "IDMMoveTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var results: [URL] = []
        for n in 0..<3 {
            let part = folder.appending(path: ".part\(n)")
            try Data("copy \(n)".utf8).write(to: part)
            results.append(try Downloader.moveToUniqueDestination(part, folder.appending(path: "data.zip")))
        }
        #expect(results.map(\.lastPathComponent) == ["data.zip", "data (1).zip", "data (2).zip"])
        for (n, file) in results.enumerated() {
            #expect(try String(contentsOf: file, encoding: .utf8) == "copy \(n)")
        }
    }
}

/// In-memory HTTP server that honors `Range: bytes=a-b` when enabled.
final class MockServer: URLProtocol, @unchecked Sendable {
    private struct Resource {
        let data: Data
        let supportsRanges: Bool
        var dropsRemaining: Int
        var rangeRequests = 0
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var resources: [URL: Resource] = [:]

    static func register(_ url: URL, data: Data, supportsRanges: Bool, dropFirstRangedResponses: Int = 0) {
        lock.withLock {
            resources[url] = Resource(data: data, supportsRanges: supportsRanges, dropsRemaining: dropFirstRangedResponses)
        }
    }

    static func rangeRequestCount(for url: URL) -> Int {
        lock.withLock { resources[url]?.rangeRequests ?? 0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let rangeHeader = request.value(forHTTPHeaderField: "Range")

        // Decide the response under the lock; deliver it outside.
        enum Plan {
            case missing
            case full(Data)
            case partial(Data, Int, Int, Int, drop: Bool)
            case unsatisfiable(Int)
        }
        let plan: Plan = Self.lock.withLock {
            guard var resource = Self.resources[url] else { return .missing }
            defer { Self.resources[url] = resource }
            guard resource.supportsRanges, let rangeHeader, let (lo, hi) = Self.parse(rangeHeader) else {
                return .full(resource.data)
            }
            let count = resource.data.count
            guard lo < count else { return .unsatisfiable(count) }
            let last = min(hi, count - 1)
            resource.rangeRequests += 1
            // Never drop the 1-byte probe.
            let drop = resource.dropsRemaining > 0 && last > lo
            if drop { resource.dropsRemaining -= 1 }
            return .partial(Data(resource.data[lo...last]), lo, last, count, drop: drop)
        }

        switch plan {
        case .missing:
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
        case .full(let data):
            respond(200, ["Content-Length": "\(data.count)"], body: data)
        case .unsatisfiable(let count):
            respond(416, ["Content-Range": "bytes */\(count)"], body: Data())
        case .partial(let body, let lo, let last, let count, let drop):
            let headers = ["Content-Range": "bytes \(lo)-\(last)/\(count)", "Content-Length": "\(body.count)", "Accept-Ranges": "bytes"]
            respond(206, headers, body: drop ? body.prefix(body.count / 2) : body, failAtEnd: drop)
        }
    }

    private func respond(_ status: Int, _ headers: [String: String], body: Data, failAtEnd: Bool = false) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        var offset = 0
        while offset < body.count {
            let end = min(offset + 16_384, body.count)
            client?.urlProtocol(self, didLoad: body.subdata(in: body.startIndex + offset..<body.startIndex + end))
            offset = end
        }
        if failAtEnd {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private static func parse(_ header: String) -> (Int, Int)? {
        guard header.hasPrefix("bytes=") else { return nil }
        let bounds = header.dropFirst(6).split(separator: "-", maxSplits: 1)
        guard bounds.count == 2, let lo = Int(bounds[0]), let hi = Int(bounds[1]), lo <= hi else { return nil }
        return (lo, hi)
    }
}
