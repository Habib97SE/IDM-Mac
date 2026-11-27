import Foundation
import Network

/// A loopback HTTP/1.1 server for tests and benchmarks.
///
/// It serves one synthetic file whose bytes are a pure function of
/// `(offset, version)`, so clients can verify downloads without storing a copy.
/// It supports `Range`, `If-Range` and keep-alive, and can cap each TCP
/// connection's speed to imitate servers that throttle per connection.
public final class TestHTTPServer: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var fileSize: Int
        public var path: String
        public var supportsRanges: Bool
        /// Speed cap per TCP connection; nil means unlimited.
        public var bytesPerSecondPerConnection: Int?
        /// Every Nth accepted connection (1-based) runs at `slowFactor` of the cap.
        public var slowConnectionEvery: Int?
        public var slowFactor: Double
        /// Requests to this path get a 302 to the file on `localhost` instead of
        /// `127.0.0.1`: same server, different host, for cross-host redirect tests.
        public var crossHostRedirectPath: String?

        public init(
            fileSize: Int,
            path: String = "/file.bin",
            supportsRanges: Bool = true,
            bytesPerSecondPerConnection: Int? = nil,
            slowConnectionEvery: Int? = nil,
            slowFactor: Double = 0.1,
            crossHostRedirectPath: String? = nil
        ) {
            self.crossHostRedirectPath = crossHostRedirectPath
            self.fileSize = fileSize
            self.path = path
            self.supportsRanges = supportsRanges
            self.bytesPerSecondPerConnection = bytesPerSecondPerConnection
            self.slowConnectionEvery = slowConnectionEvery
            self.slowFactor = slowFactor
        }
    }

    public struct Stats: Sendable {
        public var connectionsAccepted = 0
        public var requests = 0
        public var bodyBytesSent = 0
        /// Headers of every request, lowercased names, in arrival order.
        public var requestHeaders: [[String: String]] = []
    }

    public let configuration: Configuration
    private let listener: NWListener
    private let queue = DispatchQueue(label: "TestHTTPServer")
    private let lock = NSLock()
    private var connections: [Int: NWConnection] = [:]
    private var _stats = Stats()
    private var _version = 1

    public init(_ configuration: Configuration) throws {
        self.configuration = configuration
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
    }

    /// Starts listening and returns once a port is bound.
    public func start() async throws {
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = LockedFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.set() { continuation.resume() }
                case .failed(let error):
                    if resumed.set() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    public func stop() {
        listener.cancel()
        let open = lock.withLock { connections.values }
        for connection in open { connection.cancel() }
    }

    public var url: URL {
        URL(string: "http://127.0.0.1:\(listener.port?.rawValue ?? 0)\(configuration.path)")!
    }

    public var stats: Stats { lock.withLock { _stats } }

    /// Changing the version changes both the content and the ETag, as if the
    /// file had been replaced on the server.
    public var version: Int {
        get { lock.withLock { _version } }
        set { lock.withLock { _version = newValue } }
    }

    public static func etag(version: Int) -> String { "\"v\(version)\"" }

    public static func byte(at offset: Int, version: Int) -> UInt8 {
        let x = UInt64(truncatingIfNeeded: offset) &* 0x9E37_79B9_7F4A_7C15 &+ UInt64(truncatingIfNeeded: version) &* 0xBF58_476D_1CE4_E5B9
        return UInt8(truncatingIfNeeded: x >> 56)
    }

    /// Returns the first mismatching offset in `file`, or nil if it matches.
    public static func firstMismatch(in file: URL, size: Int, version: Int = 1) throws -> Int? {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var offset = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            for (i, value) in chunk.enumerated() where value != byte(at: offset + i, version: version) {
                return offset + i
            }
            offset += chunk.count
        }
        return offset == size ? nil : offset
    }

    // MARK: - Connection handling

    private func accept(_ connection: NWConnection) {
        let index = lock.withLock {
            _stats.connectionsAccepted += 1
            connections[_stats.connectionsAccepted] = connection
            return _stats.connectionsAccepted
        }
        connection.start(queue: DispatchQueue(label: "TestHTTPServer.connection.\(index)"))
        Task {
            await serve(connection, index: index)
            connection.cancel()
            _ = lock.withLock { connections.removeValue(forKey: index) }
        }
    }

    private func rate(forConnection index: Int) -> Double? {
        guard let cap = configuration.bytesPerSecondPerConnection else { return nil }
        if let every = configuration.slowConnectionEvery, every > 0, index % every == 0 {
            return Double(cap) * configuration.slowFactor
        }
        return Double(cap)
    }

    private func serve(_ connection: NWConnection, index: Int) async {
        var buffer = Data()
        let separator = Data("\r\n\r\n".utf8)
        let rate = rate(forConnection: index)
        do {
            while true {
                while buffer.range(of: separator) == nil {
                    guard let data = try await connection.receiveChunk() else { return }
                    buffer.append(data)
                }
                let headerEnd = buffer.range(of: separator)!
                let head = String(decoding: buffer[buffer.startIndex..<headerEnd.lowerBound], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex..<headerEnd.upperBound)

                let request = Request(head)
                lock.withLock {
                    _stats.requests += 1
                    _stats.requestHeaders.append(request.headers)
                }
                try await respond(to: request, on: connection, rate: rate)
                if request.headers["connection"]?.lowercased() == "close" { return }
            }
        } catch {
            return  // Client went away; normal when a download splits or is cancelled.
        }
    }

    private func respond(to request: Request, on connection: NWConnection, rate: Double?) async throws {
        if let redirect = configuration.crossHostRedirectPath, request.path == redirect {
            let location = "http://localhost:\(listener.port?.rawValue ?? 0)\(configuration.path)"
            try await connection.sendData(Data("HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\n\r\n".utf8))
            return
        }
        guard request.path == configuration.path else {
            try await connection.sendData(Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".utf8))
            return
        }
        let version = self.version
        let size = configuration.fileSize
        let etag = Self.etag(version: version)

        var range: ClosedRange<Int>?
        if configuration.supportsRanges, let header = request.headers["range"], let parsed = Self.parseRange(header, size: size) {
            let ifRange = request.headers["if-range"]
            if ifRange == nil || ifRange == etag {
                guard parsed.lowerBound < size else {
                    try await connection.sendData(
                        Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\n\r\n".utf8))
                    return
                }
                range = parsed
            }
        }

        let body = range ?? 0...(size - 1)
        var head = range == nil ? "HTTP/1.1 200 OK\r\n" : "HTTP/1.1 206 Partial Content\r\n"
        head += "Content-Length: \(size == 0 ? 0 : body.count)\r\n"
        head += "ETag: \(etag)\r\n"
        head += "Content-Type: application/octet-stream\r\n"
        if configuration.supportsRanges { head += "Accept-Ranges: bytes\r\n" }
        if let range { head += "Content-Range: bytes \(range.lowerBound)-\(range.upperBound)/\(size)\r\n" }
        head += "\r\n"
        try await connection.sendData(Data(head.utf8))
        guard size > 0 else { return }

        let chunkSize = 16 * 1024
        let clock = ContinuousClock()
        let started = clock.now
        var offset = body.lowerBound
        var sent = 0
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        while offset <= body.upperBound {
            let count = min(chunkSize, body.upperBound - offset + 1)
            for i in 0..<count { chunk[i] = Self.byte(at: offset + i, version: version) }
            try await connection.sendData(Data(chunk[0..<count]))
            offset += count
            sent += count
            lock.withLock { _stats.bodyBytesSent += count }
            if let rate {
                let due = started + .seconds(Double(sent) / rate)
                if due > clock.now { try await Task.sleep(until: due, clock: clock) }
            }
        }
    }

    static func parseRange(_ header: String, size: Int) -> ClosedRange<Int>? {
        guard header.hasPrefix("bytes=") else { return nil }
        let bounds = header.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2, let lower = Int(bounds[0]) else { return nil }
        let upper = bounds[1].isEmpty ? size - 1 : Int(bounds[1])
        guard let upper, lower <= upper else { return nil }
        return lower...min(upper, max(size - 1, lower))
    }
}

private struct Request {
    var path = ""
    var headers: [String: String] = [:]

    init(_ head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        if parts.count >= 2 { path = String(parts[1]) }
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    /// Returns true the first time it's called.
    func set() -> Bool {
        lock.withLock {
            defer { value = true }
            return !value
        }
    }
}

extension NWConnection {
    fileprivate func receiveChunk() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(returning: isComplete ? nil : Data())
                }
            }
        }
    }

    fileprivate func sendData(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(
                content: data,
                completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
        }
    }
}
