import Foundation

/// The app side of the bridge: a Unix domain socket that accepts one JSON line
/// per connection and answers with one JSON line.
///
/// The socket file is created with mode 0600 and every peer's uid is checked,
/// so only processes of the same user can hand downloads to the app. (A
/// localhost TCP port would let any web page reach it.)
public final class BridgeServer: @unchecked Sendable {
    public typealias Handler = @Sendable (BridgeRequest) async -> BridgeReply

    private let path: String
    private let handler: Handler
    private let lock = NSLock()
    private var source: DispatchSourceRead?

    public init(socketURL: URL = Bridge.socketURL, handler: @escaping Handler) {
        self.path = socketURL.path
        self.handler = handler
    }

    public func start() throws {
        // A reply to a peer that already hung up must fail with EPIPE, not kill
        // the app. SO_NOSIGPIPE (set below too) proved insufficient in tests.
        signal(SIGPIPE, SIG_IGN)
        // Don't steal the socket from another live instance; remove a stale one.
        if (try? BridgeClient.connect(path: path)).map({ close($0) }) != nil {
            throw BridgeError.alreadyRunning
        }
        unlink(path)
        try FileManager.default.createDirectory(
            at: URL(filePath: path).deletingLastPathComponent(), withIntermediateDirectories: true)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BridgeError.io(errno) }
        do {
            var address = try SocketAddress(path: path)
            guard address.withPointer({ bind(fd, $0, $1) }) == 0 else { throw BridgeError.io(errno) }
            guard chmod(path, 0o600) == 0, listen(fd, 16) == 0 else { throw BridgeError.io(errno) }
        } catch {
            close(fd)
            throw error
        }

        // A dispatch source rather than a thread blocked in accept(): on macOS,
        // closing a listening socket doesn't wake a blocked accept().
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "IDM bridge"))
        source.setEventHandler { [handler] in Self.acceptPending(fd, handler: handler) }
        source.setCancelHandler { close(fd) }
        lock.withLock { self.source = source }
        source.resume()
    }

    public func stop() {
        let source = lock.withLock {
            defer { self.source = nil }
            return self.source
        }
        guard let source else { return }
        source.cancel()
        unlink(path)
    }

    deinit { stop() }

    private static func acceptPending(_ fd: Int32, handler: @escaping Handler) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return  // EAGAIN: nothing more pending.
            }
            // Accepted sockets inherit O_NONBLOCK on BSD; the per-connection I/O is blocking.
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            SocketIO.disableSigpipe(client)
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                close(client)
                continue
            }
            DispatchQueue.global().async { [handler] in
                SocketIO.setTimeout(client, seconds: 5)
                guard let line = try? SocketIO.readLine(client),
                    let request = try? JSONDecoder().decode(BridgeRequest.self, from: line)
                else {
                    SocketIO.writeReply(BridgeReply(accepted: false, error: BridgeError.badMessage.localizedDescription), to: client)
                    close(client)
                    return
                }
                Task {
                    let reply = await handler(request)
                    SocketIO.writeReply(reply, to: client)
                    close(client)
                }
            }
        }
    }
}

/// The client side, used by `idm-native-host`.
public enum BridgeClient {
    /// Sends one request and waits for the reply. Throws `appNotRunning` when
    /// nothing is listening.
    public static func send(_ request: BridgeRequest, socketURL: URL = Bridge.socketURL, timeout: Int = 10) throws -> BridgeReply {
        let fd = try connect(path: socketURL.path)
        defer { close(fd) }
        SocketIO.setTimeout(fd, seconds: timeout)
        var line = try JSONEncoder().encode(request)
        line.append(0x0A)
        try SocketIO.writeAll(fd, line)
        let reply = try SocketIO.readLine(fd)
        guard let decoded = try? JSONDecoder().decode(BridgeReply.self, from: reply) else { throw BridgeError.badMessage }
        return decoded
    }

    static func connect(path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BridgeError.io(errno) }
        SocketIO.disableSigpipe(fd)
        var address = try SocketAddress(path: path)
        guard address.withPointer({ Darwin.connect(fd, $0, $1) }) == 0 else {
            close(fd)
            throw BridgeError.appNotRunning
        }
        return fd
    }
}

private struct SocketAddress {
    var storage = sockaddr_un()

    init(path: String) throws {
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: storage.sun_path) else { throw BridgeError.socketPathTooLong }
        storage.sun_family = sa_family_t(AF_UNIX)
        storage.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &storage.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
    }

    mutating func withPointer<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        withUnsafePointer(to: &storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}

enum SocketIO {
    static let maxLine = 1 << 20

    /// Without this, writing to a peer that already hung up raises SIGPIPE and
    /// kills the whole process (the app, or the native host).
    static func disableSigpipe(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    static func setTimeout(_ fd: Int32, seconds: Int) {
        var value = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Reads up to (not including) the first newline.
    static func readLine(_ fd: Int32) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= maxLine {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw BridgeError.io(errno)
            }
            if n == 0 { break }
            if let newline = buffer[0..<n].firstIndex(of: 0x0A) {
                data.append(contentsOf: buffer[0..<newline])
                return data
            }
            data.append(contentsOf: buffer[0..<n])
        }
        guard !data.isEmpty, data.count <= maxLine else { throw BridgeError.badMessage }
        return data
    }

    static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw BridgeError.io(errno)
                }
                offset += n
            }
        }
    }

    static func writeReply(_ reply: BridgeReply, to fd: Int32) {
        guard var line = try? JSONEncoder().encode(reply) else { return }
        line.append(0x0A)
        try? writeAll(fd, line)
    }
}
