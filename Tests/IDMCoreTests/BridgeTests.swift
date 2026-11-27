import Foundation
import IDMBridge
import Testing

struct BridgeTests {
    /// Short path: sockaddr_un.sun_path is limited to 104 bytes.
    private func socketURL() -> URL {
        URL(filePath: "/tmp/idm-test-\(UUID().uuidString.prefix(8)).sock")
    }

    @Test func requestRoundTripsThroughSocket() async throws {
        let url = socketURL()
        let received = Received()
        let server = BridgeServer(socketURL: url) { request in
            await received.set(request)
            return BridgeReply(accepted: request.type == .download)
        }
        try server.start()
        defer { server.stop() }

        let request = BridgeRequest(
            type: .download, url: "https://example.com/a.zip", fileName: "a.zip", referrer: "https://example.com/",
            userAgent: "UA", cookies: "s=1", mime: "application/zip", totalBytes: 42)
        let reply = try await Task.detached { try BridgeClient.send(request, socketURL: url) }.value
        #expect(reply == BridgeReply(accepted: true))
        #expect(await received.value == request)
    }

    @Test func socketIsOwnerOnly() throws {
        let url = socketURL()
        let server = BridgeServer(socketURL: url) { _ in BridgeReply(accepted: true) }
        try server.start()
        defer { server.stop() }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
    }

    @Test func secondServerRefusesToStealSocket() throws {
        let url = socketURL()
        let first = BridgeServer(socketURL: url) { _ in BridgeReply(accepted: true) }
        try first.start()
        defer { first.stop() }
        let second = BridgeServer(socketURL: url) { _ in BridgeReply(accepted: false) }
        #expect(throws: BridgeError.alreadyRunning) { try second.start() }
    }

    @Test func clientReportsAppNotRunning() {
        #expect(throws: BridgeError.appNotRunning) {
            try BridgeClient.send(BridgeRequest(type: .ping), socketURL: socketURL())
        }
    }

    @Test func browserHeadersOmitEmptyValues() {
        let request = BridgeRequest(type: .download, url: "https://x", referrer: "", userAgent: "UA", cookies: "a=b")
        #expect(request.browserHeaders == ["User-Agent": "UA", "Cookie": "a=b"])
    }

    @Test func decodesExtensionJSON() throws {
        // Exactly what background.js sends, including fields the app ignores.
        let json =
            #"{"type":"download","url":"https://e.com/f.iso","referrer":"","userAgent":"Mozilla/5.0","cookies":"","fileName":"","mime":"application/octet-stream","totalBytes":-1,"extra":true}"#
        let request = try JSONDecoder().decode(BridgeRequest.self, from: Data(json.utf8))
        #expect(request.type == .download)
        #expect(request.totalBytes == -1)
    }

    @Test func nativeMessagingFraming() throws {
        let pipe = Pipe()
        let messages = [Data(#"{"type":"ping"}"#.utf8), Data(repeating: 0x41, count: 100_000)]
        // Write from another thread: 100 KB exceeds the pipe buffer.
        let writer = pipe.fileHandleForWriting
        Thread.detachNewThread {
            for message in messages { try? NativeMessaging.write(message, to: writer) }
            try? writer.close()
        }

        #expect(try NativeMessaging.read(from: pipe.fileHandleForReading) == messages[0])
        #expect(try NativeMessaging.read(from: pipe.fileHandleForReading) == messages[1])
        #expect(try NativeMessaging.read(from: pipe.fileHandleForReading) == nil)  // EOF
    }
}

private actor Received {
    var value: BridgeRequest?
    func set(_ request: BridgeRequest) { value = request }
}

struct BridgeRobustnessTests {
    @Test func peerHangingUpDoesNotKillTheServer() async throws {
        let url = URL(filePath: "/tmp/idm-test-\(UUID().uuidString.prefix(8)).sock")
        let server = BridgeServer(socketURL: url) { _ in BridgeReply(accepted: true) }
        try server.start()
        defer { server.stop() }

        // A client that sends garbage and leaves before the reply: the server's
        // write hits a closed socket, which must not raise SIGPIPE.
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(url.path.utf8) + [0]) }
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        _ = "not json\n".withCString { write(fd, $0, 9) }
        close(fd)
        try await Task.sleep(for: .milliseconds(200))

        // Still serving.
        let reply = try await Task.detached { try BridgeClient.send(BridgeRequest(type: .ping), socketURL: url) }.value
        #expect(reply.accepted)
    }
}
