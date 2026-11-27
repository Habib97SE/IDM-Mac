import Foundation

public enum DownloadError: Error, Equatable, LocalizedError {
    case notHTTP
    case badStatus(Int)
    /// The server answered a ranged request with the whole file (`200`).
    case rangeNotHonored
    case unexpectedContentRange
    /// The connection ended before the requested range was fully received.
    case connectionClosedEarly
    case incomplete
    /// The file on the server is no longer the one being downloaded.
    case fileChanged
    /// The saved partial download is missing or damaged.
    case cannotResume

    public var errorDescription: String? {
        switch self {
        case .notHTTP: "The server response was not HTTP."
        case .badStatus(let code): "The server responded with HTTP \(code)."
        case .rangeNotHonored: "The server ignored a byte-range request."
        case .unexpectedContentRange: "The server returned a different byte range than requested."
        case .connectionClosedEarly: "The connection closed before the data was complete."
        case .incomplete: "The download finished with missing data."
        case .fileChanged: "The file changed on the server during the download."
        case .cannotResume: "The partial download is missing or damaged."
        }
    }

    var isRetryable: Bool {
        switch self {
        case .connectionClosedEarly: true
        case .badStatus(let code): code == 408 || code == 429 || code >= 500
        default: false
        }
    }

    /// Whether the partial file is still worth keeping for a later resume.
    var preservesPartial: Bool {
        switch self {
        case .fileChanged, .rangeNotHonored, .unexpectedContentRange, .incomplete, .cannotResume: false
        default: true
        }
    }
}

public struct DownloadOptions: Sendable {
    public static let maxConnections = 32

    /// Parallel connections for one download, clamped to `1...maxConnections`.
    public var connections: Int
    /// Segments are never split into parts smaller than this.
    public var minimumSplitSize: Int64
    /// Speed-aware splitting and slow-connection takeover; false halves the
    /// largest remaining segment (the classic approach), for comparison.
    public var adaptiveSplitting: Bool
    /// Retries per segment without progress before the download fails.
    public var maxRetries: Int
    /// Bytes buffered per connection before each disk write.
    public var bufferSize: Int
    public var progressInterval: Duration
    /// How often resume state is flushed to disk.
    public var persistInterval: Duration

    public init(
        connections: Int = 8,
        minimumSplitSize: Int64 = 512 * 1024,
        adaptiveSplitting: Bool = true,
        maxRetries: Int = 5,
        bufferSize: Int = 256 * 1024,
        progressInterval: Duration = .milliseconds(250),
        persistInterval: Duration = .seconds(1)
    ) {
        self.connections = min(max(connections, 1), Self.maxConnections)
        self.minimumSplitSize = max(1, minimumSplitSize)
        self.adaptiveSplitting = adaptiveSplitting
        self.maxRetries = max(0, maxRetries)
        self.bufferSize = max(1, bufferSize)
        self.progressInterval = progressInterval
        self.persistInterval = persistInterval
    }
}

public struct DownloadProgress: Sendable {
    public let fileName: String
    public let totalBytes: Int64?
    public let receivedBytes: Int64
    public let segments: [SegmentSnapshot]
    /// Pass to `Downloader.resume(from:)` to continue after a pause or relaunch.
    /// Nil when the server doesn't support ranges, so the download can't resume.
    public let resumeFile: URL?
}

public struct DownloadResult: Sendable {
    public let fileURL: URL
    public let bytes: Int64
    /// Time spent in this call (after a resume, only the resumed part).
    public let duration: Duration
    /// Distinct TCP connections used (0 when not observable, e.g. in tests).
    public let tcpConnections: Int
    public let httpProtocols: [String]
}

/// Downloads a URL with parallel, dynamically split byte-range connections,
/// falling back to a single stream when the server doesn't support ranges.
///
/// Cancelling the calling task pauses a segmented download: the partial file
/// and its resume state are kept and `DownloadProgress.resumeFile` points to
/// them. Use `discardPartialDownload(resumeFile:)` to throw them away.
public struct Downloader: Sendable {
    private let configuration: ConfigurationBox

    public init(configuration: URLSessionConfiguration = .default) {
        let config = configuration.copy() as! URLSessionConfiguration
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        // Idle timeout: a stalled connection fails and is retried from where it stopped.
        config.timeoutIntervalForRequest = 15
        self.configuration = ConfigurationBox(config)
    }

    // MARK: - Public API

    /// Downloads `url` into `directory`.
    ///
    /// - Parameters:
    ///   - fileName: Overrides the name derived from the response (e.g. the name
    ///     a browser already determined).
    ///   - headers: Sent with every request, e.g. a browser's `Cookie`, `Referer`
    ///     and `User-Agent`. `Cookie` and `Authorization` are dropped when a
    ///     redirect leads to a different host.
    public func download(
        from url: URL,
        to directory: URL,
        fileName: String? = nil,
        headers: [String: String] = [:],
        options: DownloadOptions = DownloadOptions(),
        progress: @escaping @Sendable (DownloadProgress) -> Void = { _ in }
    ) async throws -> DownloadResult {
        let started = ContinuousClock.now
        let pool = ClientPool(configuration, headers: headers, credentialHost: url.host())
        defer { pool.invalidateAll() }
        let probeClient = pool.make()
        let (probe, openBody) = try await ServerProbe.probe(url, client: probeClient)
        let name = fileName.map(ServerProbe.sanitize).flatMap { $0 == "download" ? nil : $0 } ?? probe.suggestedFilename
        let id = UUID().uuidString.prefix(8)
        let partURL = directory.appending(path: ".\(name).\(id).idmpart")

        guard probe.acceptsRanges, let total = probe.contentLength, total > 0 else {
            return try await singleStream(
                probe, fileName: name, openBody: openBody, client: probeClient, partURL: partURL, options: options, progress: progress,
                started: started,
                pool: pool)
        }

        let job = Job(
            state: ResumeState(
                originalURL: url, fileName: name, partFileName: partURL.lastPathComponent,
                totalLength: total, etag: probe.etag, lastModified: probe.lastModified, segments: []
            ),
            directory: directory,
            finalURL: probe.finalURL
        )
        let file = try PartFile(creating: partURL, length: total)
        let scheduler = SegmentScheduler(
            totalLength: total, minimumSplitSize: options.minimumSplitSize,
            tuning: .init(adaptive: options.adaptiveSplitting)
        )
        return try await segmented(
            job, file: file, scheduler: scheduler, firstClient: probeClient, pool: pool, options: options, progress: progress,
            started: started)
    }

    /// Continues a paused or interrupted download from its resume file.
    /// Throws `fileChanged` (and discards the partial file) if the file on the
    /// server is no longer the same.
    /// Pass the same `headers` as the original download (they aren't saved in
    /// the resume file, which sits next to the download, because they may hold cookies).
    public func resume(
        from resumeFile: URL,
        headers: [String: String] = [:],
        options: DownloadOptions = DownloadOptions(),
        progress: @escaping @Sendable (DownloadProgress) -> Void = { _ in }
    ) async throws -> DownloadResult {
        let started = ContinuousClock.now
        guard let state = try? ResumeState.load(from: resumeFile) else { throw DownloadError.cannotResume }
        let directory = resumeFile.deletingLastPathComponent()
        let pool = ClientPool(configuration, headers: headers, credentialHost: state.originalURL.host())
        defer { pool.invalidateAll() }
        let probeClient = pool.make()
        let (probe, openBody) = try await ServerProbe.probe(state.originalURL, client: probeClient)
        openBody?.cancel()

        let job = Job(state: state, directory: directory, finalURL: probe.finalURL)
        guard state.matches(probe) else {
            job.discardFiles()
            throw DownloadError.fileChanged
        }
        let file: PartFile
        do {
            file = try PartFile(resuming: job.partURL, length: state.totalLength)
        } catch {
            job.discardFiles()
            throw DownloadError.cannotResume
        }
        let scheduler = SegmentScheduler(
            totalLength: state.totalLength, minimumSplitSize: options.minimumSplitSize,
            resuming: state.segments, tuning: .init(adaptive: options.adaptiveSplitting)
        )
        return try await segmented(
            job, file: file, scheduler: scheduler, firstClient: probeClient, pool: pool, options: options, progress: progress,
            started: started)
    }

    /// Deletes a paused download's partial file and resume file.
    public static func discardPartialDownload(resumeFile: URL) {
        if let state = try? ResumeState.load(from: resumeFile) {
            try? FileManager.default.removeItem(at: resumeFile.deletingLastPathComponent().appending(path: state.partFileName))
        }
        try? FileManager.default.removeItem(at: resumeFile)
    }

    // MARK: - Segmented

    private func segmented(
        _ job: Job,
        file: PartFile,
        scheduler: SegmentScheduler,
        firstClient: HTTPClient,
        pool: ClientPool,
        options: DownloadOptions,
        progress: @escaping @Sendable (DownloadProgress) -> Void,
        started: ContinuousClock.Instant
    ) async throws -> DownloadResult {
        let report: @Sendable () async -> Void = {
            let segments = await scheduler.snapshot()
            progress(
                DownloadProgress(
                    fileName: job.state.fileName, totalBytes: job.state.totalLength,
                    receivedBytes: segments.reduce(0) { $0 + $1.received }, segments: segments, resumeFile: job.stateURL
                ))
        }
        // Snapshot first, then fsync: everything the snapshot calls written was
        // pwritten before it was committed, so the sync covers it.
        let persist: @Sendable () async -> Void = {
            var state = job.state
            state.segments = await scheduler.durableRanges()
            file.sync()
            try? state.save(to: job.stateURL)
        }

        await persist()
        let reporter = Task {
            let clock = ContinuousClock()
            var lastPersist = clock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: options.progressInterval)
                await report()
                if clock.now - lastPersist >= options.persistInterval {
                    lastPersist = clock.now
                    await persist()
                }
            }
        }

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for index in 0..<options.connections {
                    let client = index == 0 ? firstClient : pool.make()
                    group.addTask {
                        var previous: Int?
                        while true {
                            if let id = await scheduler.claim(after: previous) {
                                try await fetchSegment(id, job: job, client: client, scheduler: scheduler, file: file, options: options)
                                previous = id
                            } else if await scheduler.hasUnfinishedWork {
                                // Nothing to take yet; a slow segment may become worth taking over.
                                try await Task.sleep(for: .milliseconds(200))
                            } else {
                                return
                            }
                        }
                    }
                }
                // Workers waiting for takeover opportunities only notice completion
                // on their next poll; stop them as soon as every byte is on disk.
                // (Leaving the group cancels them and discards their errors.)
                for try await _ in group where await scheduler.isComplete {
                    group.cancelAll()
                    return
                }
            }
            guard await scheduler.isComplete else { throw DownloadError.incomplete }
        } catch {
            // Stop the reporter before touching the files so it can't recreate them.
            reporter.cancel()
            await reporter.value
            let error = Self.normalize(error)
            if (error as? DownloadError)?.preservesPartial ?? true {
                await persist()
                file.close()
            } else {
                file.close()
                job.discardFiles()
            }
            throw error
        }

        reporter.cancel()
        await reporter.value
        await report()
        file.close()
        let destination = try Self.moveToUniqueDestination(job.partURL, job.directory.appending(path: job.state.fileName))
        try? FileManager.default.removeItem(at: job.stateURL)
        return pool.result(fileURL: destination, bytes: job.state.totalLength, started: started)
    }

    /// Downloads one segment to completion, retrying from the last written
    /// byte on transient failures.
    private func fetchSegment(
        _ id: Int,
        job: Job,
        client: HTTPClient,
        scheduler: SegmentScheduler,
        file: PartFile,
        options: DownloadOptions
    ) async throws {
        var failures = 0
        while true {
            try Task.checkCancellation()
            let (position, end) = await scheduler.bounds(of: id)
            guard position < end else {
                await scheduler.release(id)
                return
            }
            do {
                try await streamRange(
                    id, job: job, start: position, end: end, client: client, scheduler: scheduler, file: file, options: options)
            } catch {
                if Task.isCancelled { throw CancellationError() }
                guard Self.isRetryable(error) else { throw error }
                if await scheduler.bounds(of: id).position > position { failures = 0 }
                failures += 1
                guard failures <= options.maxRetries else { throw error }
                try await Task.sleep(for: .milliseconds(500 * failures))
            }
        }
    }

    /// Streams `[start, end)` into the segment. Returns early (closing the
    /// connection) once the segment's end, which a split may have moved, is reached.
    private func streamRange(
        _ id: Int,
        job: Job,
        start: Int64,
        end: Int64,
        client: HTTPClient,
        scheduler: SegmentScheduler,
        file: PartFile,
        options: DownloadOptions
    ) async throws {
        var request = URLRequest(url: job.finalURL)
        request.setValue("bytes=\(start)-\(end - 1)", forHTTPHeaderField: "Range")
        if let ifRange = job.state.ifRange {
            request.setValue(ifRange, forHTTPHeaderField: "If-Range")
        }
        let response = try await client.send(request)
        defer { response.cancel() }

        let http = response.http
        switch http.statusCode {
        case 206: break
        // With If-Range, a full 200 response means the validator no longer matches.
        case 200: throw job.state.ifRange != nil ? DownloadError.fileChanged : DownloadError.rangeNotHonored
        default: throw DownloadError.badStatus(http.statusCode)
        }
        guard let range = http.value(forHTTPHeaderField: "Content-Range").flatMap(ContentRange.init) else {
            throw DownloadError.unexpectedContentRange
        }
        if let total = range.total, total != job.state.totalLength { throw DownloadError.fileChanged }
        if let expected = job.state.etag, let etag = http.value(forHTTPHeaderField: "ETag"), etag != expected {
            throw DownloadError.fileChanged
        }
        guard range.first == start else { throw DownloadError.unexpectedContentRange }

        var buffer = Data()
        buffer.reserveCapacity(options.bufferSize)

        // Writes the buffer; returns false once the segment is finished.
        func flush() async throws -> Bool {
            let (offset, allowed, remaining) = await scheduler.reserve(id, count: buffer.count)
            try buffer.withUnsafeBytes { raw in
                try file.write(UnsafeRawBufferPointer(rebasing: raw[..<allowed]), at: offset)
            }
            await scheduler.commit(id, upTo: offset + Int64(allowed))
            buffer.removeAll(keepingCapacity: true)
            return remaining > 0
        }

        // Flush on size or time: a slow connection must notice promptly when its
        // segment was split or taken over, and its speed is sampled on flushes.
        let clock = ContinuousClock()
        var lastFlush = clock.now
        for try await chunk in response.body {
            buffer.append(chunk)
            if buffer.count >= options.bufferSize || clock.now - lastFlush >= .milliseconds(200) {
                lastFlush = clock.now
                if try await !flush() { return }
            }
        }
        if !buffer.isEmpty, try await !flush() { return }

        let (position, segmentEnd) = await scheduler.bounds(of: id)
        if position < segmentEnd { throw DownloadError.connectionClosedEarly }
    }

    // MARK: - Single stream

    /// Used when the server can't serve ranges. Can't resume, so no retries,
    /// and the partial file is deleted on failure or cancellation.
    private func singleStream(
        _ probe: ProbeResult,
        fileName: String,
        openBody: HTTPClient.Response?,
        client: HTTPClient,
        partURL: URL,
        options: DownloadOptions,
        progress: @escaping @Sendable (DownloadProgress) -> Void,
        started: ContinuousClock.Instant,
        pool: ClientPool
    ) async throws -> DownloadResult {
        let file = try PartFile(creating: partURL, length: nil)
        var received: Int64 = 0
        do {
            let response: HTTPClient.Response
            if let openBody {
                response = openBody
            } else {
                response = try await client.send(URLRequest(url: probe.finalURL))
                guard response.http.statusCode == 200 else {
                    response.cancel()
                    throw DownloadError.badStatus(response.http.statusCode)
                }
            }
            defer { response.cancel() }
            let http = response.http
            let total = http.expectedContentLength >= 0 ? http.expectedContentLength : probe.contentLength

            let clock = ContinuousClock()
            var lastReport = clock.now
            func emit() {
                let segment = SegmentSnapshot(
                    id: 0, start: 0, position: received, end: total ?? received, isActive: true, bytesPerSecond: nil)
                progress(
                    DownloadProgress(
                        fileName: fileName, totalBytes: total, receivedBytes: received,
                        segments: [segment], resumeFile: nil
                    ))
            }

            for try await chunk in response.body {
                try chunk.withUnsafeBytes { try file.write($0, at: received) }
                received += Int64(chunk.count)
                if clock.now - lastReport >= options.progressInterval {
                    lastReport = clock.now
                    emit()
                }
            }
            if let total, received != total { throw DownloadError.incomplete }
            emit()
        } catch {
            file.close()
            try? FileManager.default.removeItem(at: partURL)
            throw Self.normalize(error)
        }
        file.close()
        let destination = try Self.moveToUniqueDestination(partURL, partURL.deletingLastPathComponent().appending(path: fileName))
        return pool.result(fileURL: destination, bytes: received, started: started)
    }

    // MARK: - Helpers

    private static func isRetryable(_ error: Error) -> Bool {
        if let error = error as? DownloadError { return error.isRetryable }
        if let error = error as? URLError { return error.code != .cancelled }
        return false
    }

    /// Reports cancellation uniformly, whichever layer noticed it first.
    private static func normalize(_ error: Error) -> Error {
        if error is CancellationError { return error }
        if Task.isCancelled, (error as? URLError)?.code == .cancelled { return CancellationError() }
        return error
    }

    /// Moves `source` to `name.ext`, else `name (1).ext`, `name (2).ext`, … whichever is free.
    /// The rename refuses to replace an existing file (`RENAME_EXCL`), so two downloads
    /// of the same name finishing at once can't overwrite each other.
    public static func moveToUniqueDestination(_ source: URL, _ url: URL) throws -> URL {
        let directory = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        var n = 0
        while true {
            let name = n == 0 ? url.lastPathComponent : (ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            let candidate = directory.appending(path: name)
            if renamex_np(source.path, candidate.path, UInt32(RENAME_EXCL)) == 0 { return candidate }
            let code = errno
            guard code == EEXIST else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)])
            }
            n += 1
        }
    }
}

/// Per-download facts shared by every worker.
private struct Job: Sendable {
    let state: ResumeState
    let directory: URL
    let finalURL: URL

    var partURL: URL { directory.appending(path: state.partFileName) }
    var stateURL: URL {
        directory.appending(path: (state.partFileName as NSString).deletingPathExtension + ".idmstate")
    }

    func discardFiles() {
        try? FileManager.default.removeItem(at: partURL)
        try? FileManager.default.removeItem(at: stateURL)
    }
}

/// `URLSessionConfiguration` isn't Sendable; it is only ever copied, never mutated.
private final class ConfigurationBox: @unchecked Sendable {
    private let configuration: URLSessionConfiguration
    init(_ configuration: URLSessionConfiguration) { self.configuration = configuration }
    func make() -> URLSessionConfiguration { configuration.copy() as! URLSessionConfiguration }
}

/// Tracks a download's clients so they can be invalidated and their stats merged.
private final class ClientPool: @unchecked Sendable {
    private let configuration: ConfigurationBox
    private let headers: [String: String]
    private let credentialHost: String?
    private let lock = NSLock()
    private var clients: [HTTPClient] = []

    init(_ configuration: ConfigurationBox, headers: [String: String], credentialHost: String?) {
        self.configuration = configuration
        self.headers = headers
        self.credentialHost = credentialHost
    }

    func make() -> HTTPClient {
        let client = HTTPClient(configuration: configuration.make(), headers: headers, credentialHost: credentialHost)
        lock.withLock { clients.append(client) }
        return client
    }

    func invalidateAll() {
        for client in lock.withLock({ clients }) { client.invalidate() }
    }

    func result(fileURL: URL, bytes: Int64, started: ContinuousClock.Instant) -> DownloadResult {
        let stats = lock.withLock { clients.map(\.stats) }
        return DownloadResult(
            fileURL: fileURL, bytes: bytes, duration: ContinuousClock.now - started,
            tcpConnections: stats.reduce(into: Set<Int>()) { $0.formUnion($1.localPorts) }.count,
            httpProtocols: stats.reduce(into: Set<String>()) { $0.formUnion($1.protocols) }.sorted()
        )
    }
}
