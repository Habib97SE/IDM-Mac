import Foundation
import IDMTestServer
import Testing

@testable import IDMCore

/// End-to-end tests over real loopback TCP against the throttled test server.
@Suite struct LiveServerTests {
    let directory: URL
    let mb = 1_000_000

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "IDMLiveTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func startServer(_ configuration: TestHTTPServer.Configuration) async throws -> TestHTTPServer {
        let server = try TestHTTPServer(configuration)
        try await server.start()
        return server
    }

    private func leftoverFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".idmpart") || $0.hasSuffix(".idmstate") }
    }

    private func resumeFile() throws -> URL? {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .first { $0.hasSuffix(".idmstate") }
            .map { directory.appending(path: $0) }
    }

    @Test func eachWorkerUsesItsOwnTCPConnection() async throws {
        let server = try await startServer(.init(fileSize: 4 * mb, bytesPerSecondPerConnection: 4 * mb))
        defer { server.stop() }

        let result = try await Downloader().download(from: server.url, to: directory, options: .init(connections: 4))
        #expect(result.tcpConnections >= 4)
        #expect(try TestHTTPServer.firstMismatch(in: result.fileURL, size: 4 * mb) == nil)
        #expect(try leftoverFiles().isEmpty)
    }

    @Test func slowConnectionsAreTakenOver() async throws {
        // Connections 2 and 4 run at 0.2 MB/s. With plain halving, their 2 MB
        // segments alone would take 10 s.
        let server = try await startServer(
            .init(fileSize: 8 * mb, bytesPerSecondPerConnection: 2 * mb, slowConnectionEvery: 2)
        )
        defer { server.stop() }

        let result = try await Downloader().download(from: server.url, to: directory, options: .init(connections: 4))
        #expect(result.duration < .seconds(6))
        #expect(try TestHTTPServer.firstMismatch(in: result.fileURL, size: 8 * mb) == nil)
    }

    @Test func fileChangedMidDownloadIsDetected() async throws {
        let server = try await startServer(
            .init(fileSize: 8 * mb, bytesPerSecondPerConnection: 2 * mb, slowConnectionEvery: 2)
        )
        defer { server.stop() }

        let downloader = Downloader()
        let task = Task { try await downloader.download(from: server.url, to: directory, options: .init(connections: 2)) }
        try await Task.sleep(for: .milliseconds(300))
        server.version = 2  // Later ranged requests carry If-Range: "v1" and get a full 200.

        await #expect(throws: DownloadError.fileChanged) { try await task.value }
        #expect(try leftoverFiles().isEmpty)
    }

    @Test func pauseAndResumeContinuesWithoutRestarting() async throws {
        let size = 8 * mb
        let server = try await startServer(.init(fileSize: size, bytesPerSecondPerConnection: 2 * mb))
        defer { server.stop() }

        let downloader = Downloader()
        let task = Task { try await downloader.download(from: server.url, to: directory, options: .init(connections: 2)) }
        try await Task.sleep(for: .milliseconds(1200))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }

        let resumeFile = try #require(try resumeFile())
        let sentBeforePause = server.stats.bodyBytesSent
        #expect(sentBeforePause > size / 5)

        let result = try await downloader.resume(from: resumeFile, options: .init(connections: 2))
        #expect(try TestHTTPServer.firstMismatch(in: result.fileURL, size: size) == nil)
        #expect(try leftoverFiles().isEmpty)
        // Only the missing part was fetched again (plus a little in-flight data lost at pause).
        #expect(server.stats.bodyBytesSent < size + size / 10)
    }

    @Test func resumeAfterServerChangeDiscardsPartial() async throws {
        let server = try await startServer(.init(fileSize: 8 * mb, bytesPerSecondPerConnection: 2 * mb))
        defer { server.stop() }

        let downloader = Downloader()
        let task = Task { try await downloader.download(from: server.url, to: directory, options: .init(connections: 2)) }
        try await Task.sleep(for: .milliseconds(700))
        task.cancel()
        _ = try? await task.value

        let resumeFile = try #require(try resumeFile())
        server.version = 2
        await #expect(throws: DownloadError.fileChanged) { try await downloader.resume(from: resumeFile) }
        #expect(try leftoverFiles().isEmpty)
    }

    @Test func rangelessServerFallsBackToSingleStream() async throws {
        let server = try await startServer(.init(fileSize: 2 * mb, supportsRanges: false))
        defer { server.stop() }

        let downloader = Downloader()
        let result = try await downloader.download(from: server.url, to: directory, options: .init(connections: 8))
        #expect(try TestHTTPServer.firstMismatch(in: result.fileURL, size: 2 * mb) == nil)
        // The probe's own response body became the download: one request in total.
        #expect(server.stats.requests == 1)
    }
}

/// Browser handoff: cookies, referrer and user agent must reach the server,
/// but never follow a redirect to another host.
@Suite struct BrowserHeaderTests {
    let directory: URL
    let browserHeaders = ["Cookie": "session=secret", "Referer": "https://example.com/page", "User-Agent": "TestBrowser/1.0"]

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "IDMHeaderTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    @Test func browserHeadersAreSentWithEveryRequest() async throws {
        let server = try TestHTTPServer(.init(fileSize: 4_000_000, bytesPerSecondPerConnection: 4_000_000))
        try await server.start()
        defer { server.stop() }

        let result = try await Downloader().download(
            from: server.url, to: directory, fileName: "from-browser.bin", headers: browserHeaders, options: .init(connections: 4))
        #expect(result.fileURL.lastPathComponent == "from-browser.bin")
        let requests = server.stats.requestHeaders
        #expect(requests.count >= 4)
        for headers in requests {
            #expect(headers["cookie"] == "session=secret")
            #expect(headers["referer"] == "https://example.com/page")
            #expect(headers["user-agent"] == "TestBrowser/1.0")
        }
    }

    @Test func cookiesAreDroppedOnCrossHostRedirect() async throws {
        let server = try TestHTTPServer(.init(fileSize: 1_000_000, crossHostRedirectPath: "/go"))
        try await server.start()
        defer { server.stop() }
        let start = URL(string: server.url.absoluteString.replacingOccurrences(of: "/file.bin", with: "/go"))!

        let result = try await Downloader().download(from: start, to: directory, headers: browserHeaders, options: .init(connections: 2))
        #expect(try TestHTTPServer.firstMismatch(in: result.fileURL, size: 1_000_000) == nil)

        let requests = server.stats.requestHeaders
        let toRedirect = requests.filter { $0["host"]?.hasPrefix("127.0.0.1") == true }
        let toLocalhost = requests.filter { $0["host"]?.hasPrefix("localhost") == true }
        #expect(toRedirect.allSatisfy { $0["cookie"] == "session=secret" })
        #expect(!toLocalhost.isEmpty)
        #expect(toLocalhost.allSatisfy { $0["cookie"] == nil })
        // Non-secret headers still apply after the redirect.
        #expect(toLocalhost.allSatisfy { $0["user-agent"] == "TestBrowser/1.0" })
    }
}
