import Foundation
import IDMCore
import Observation

@MainActor @Observable
final class DownloadItem: Identifiable {
    enum State: Equatable {
        case queued
        case downloading
        case paused
        case completed(URL)
        case failed(String)
        case cancelled
    }

    let id: UUID
    let url: URL
    var connections: Int
    /// Browser session headers (cookies, referrer, user agent) for handed-off
    /// downloads. Persisted only in the app's private store.
    let headers: [String: String]
    /// Name the browser determined, if any; overrides the server-derived one.
    let requestedFileName: String?
    var state: State
    var fileName: String
    var totalBytes: Int64?
    var receivedBytes: Int64 = 0
    var bytesPerSecond: Double = 0
    var segments: [SegmentSnapshot] = []
    /// Set once a segmented download has saved resume state.
    var resumeFile: URL?

    /// Folder the engine writes into.
    var directory: URL
    /// When true, the finished file is moved into its category folder
    /// (the category wasn't known when the download was added).
    var autoCategorize: Bool
    let dateAdded: Date
    /// When the download last started running.
    var lastTry: Date?
    var dateCompleted: Date?
    /// Time spent downloading, summed over all runs.
    var activeSeconds: Double = 0

    @ObservationIgnored private var lastSample: (date: Date, bytes: Int64)?
    @ObservationIgnored private var runStarted: Date?

    init(
        url: URL, connections: Int, headers: [String: String] = [:], fileName: String? = nil, directory: URL,
        autoCategorize: Bool = false, queued: Bool = false
    ) {
        self.id = UUID()
        self.url = url
        self.connections = connections
        self.headers = headers
        self.requestedFileName = fileName.flatMap { $0.isEmpty ? nil : $0 }
        self.state = queued ? .queued : .paused
        self.fileName = requestedFileName ?? (url.lastPathComponent.isEmpty ? (url.host() ?? "download") : url.lastPathComponent)
        self.directory = directory
        self.autoCategorize = autoCategorize
        self.dateAdded = Date()
    }

    // MARK: Derived values

    var fractionCompleted: Double? {
        if isFinished { return 1 }
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1, Double(receivedBytes) / Double(totalBytes))
    }

    var activeConnections: Int {
        segments.filter { $0.isActive && $0.remaining > 0 }.count
    }

    var secondsRemaining: Double? {
        guard isActive, let totalBytes, bytesPerSecond > 0 else { return nil }
        return Double(totalBytes - receivedBytes) / bytesPerSecond
    }

    /// Whether resume state exists on disk for this download.
    var canResume: Bool {
        resumeFile.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    var category: FileCategory { FileCategory.of(fileName: fileName) }

    var isActive: Bool { state == .downloading }
    var isQueued: Bool { state == .queued }

    var isFinished: Bool {
        if case .completed = state { true } else { false }
    }

    /// Paused, failed or cancelled: IDM's "Unfinished".
    var isUnfinished: Bool {
        switch state {
        case .paused, .failed, .cancelled: true
        default: false
        }
    }

    var isFailed: Bool {
        if case .failed = state { true } else { false }
    }

    var completedFile: URL? {
        if case .completed(let file) = state { file } else { nil }
    }

    /// For completed downloads: whether the file is still where it was saved.
    var fileExists: Bool {
        completedFile.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    /// Bytes per second over the whole download, once finished.
    var averageSpeed: Double? {
        guard activeSeconds > 0.05, let totalBytes, isFinished else { return nil }
        return Double(totalBytes) / activeSeconds
    }

    var errorMessage: String? {
        if case .failed(let message) = state { message } else { nil }
    }

    var referrer: String? { headers.first { $0.key.lowercased() == "referer" }?.value }

    var statusTitle: String {
        switch state {
        case .queued: "Queued"
        case .downloading: "Downloading"
        case .paused: "Paused"
        case .completed: fileExists ? "Complete" : "File missing"
        case .failed: "Error"
        case .cancelled: "Cancelled"
        }
    }

    /// One-line status, as the main list and the menu bar show it.
    var statusLine: String {
        let received = receivedBytes.formatted(.byteCount(style: .file))
        let total = totalBytes.map { $0.formatted(.byteCount(style: .file)) }
        let amount = total.map { "\(received) of \($0)" } ?? received
        switch state {
        case .queued: return receivedBytes > 0 ? "Queued · \(amount)" : "Queued"
        case .downloading:
            var parts = [amount]
            if bytesPerSecond > 0 { parts.append(Self.speed(bytesPerSecond)) }
            if let left = secondsRemaining { parts.append(Self.duration(left) + " left") }
            return parts.joined(separator: " · ")
        case .paused: return "Paused · \(amount)"
        case .completed: return fileExists ? "Complete · \(total ?? received)" : "File missing · moved or deleted"
        case .failed(let message): return "Error: \(message)"
        case .cancelled: return "Cancelled"
        }
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        Int64(bytesPerSecond).formatted(.byteCount(style: .file)) + "/s"
    }

    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "—" }
        return Duration.seconds(max(0, seconds.rounded())).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
    }

    // MARK: Run lifecycle

    func beginRun() {
        state = .downloading
        bytesPerSecond = 0
        lastSample = nil
        lastTry = Date()
        runStarted = Date()
    }

    /// Adds the time since `beginRun` to `activeSeconds`.
    func endRun() {
        if let runStarted { activeSeconds += Date().timeIntervalSince(runStarted) }
        runStarted = nil
        bytesPerSecond = 0
    }

    /// Forgets progress so the next run starts over.
    func resetProgress() {
        resumeFile = nil
        receivedBytes = 0
        segments = []
        dateCompleted = nil
        activeSeconds = 0
    }

    /// Applies engine progress. Returns true when a resume file first appears.
    @discardableResult
    func apply(_ progress: DownloadProgress) -> Bool {
        // Progress hops to the main actor asynchronously and may land after a state change.
        guard state == .downloading else { return false }
        fileName = progress.fileName
        totalBytes = progress.totalBytes
        receivedBytes = progress.receivedBytes
        segments = progress.segments

        let now = Date()
        if let last = lastSample {
            let elapsed = now.timeIntervalSince(last.date)
            if elapsed > 0 {
                let instant = max(0, Double(progress.receivedBytes - last.bytes) / elapsed)
                bytesPerSecond = bytesPerSecond == 0 ? instant : 0.7 * bytesPerSecond + 0.3 * instant
            }
        }
        lastSample = (now, progress.receivedBytes)

        let isNew = resumeFile == nil && progress.resumeFile != nil
        resumeFile = progress.resumeFile ?? resumeFile
        return isNew
    }

    // MARK: Persistence

    struct Record: Codable {
        var id: UUID
        var url: URL
        var connections: Int
        var fileName: String
        var totalBytes: Int64?
        var receivedBytes: Int64
        var status: String
        var completedFile: URL?
        var failure: String?
        var resumeFile: URL?
        var headers: [String: String]?
        var requestedFileName: String?
        // Added with the library UI; optional so older stores still decode.
        var directory: URL?
        var autoCategorize: Bool?
        var dateAdded: Date?
        var lastTry: Date?
        var dateCompleted: Date?
        var activeSeconds: Double?
    }

    var record: Record {
        var record = Record(
            id: id, url: url, connections: connections, fileName: fileName, totalBytes: totalBytes,
            receivedBytes: receivedBytes, status: "", resumeFile: resumeFile, headers: headers,
            requestedFileName: requestedFileName, directory: directory, autoCategorize: autoCategorize,
            dateAdded: dateAdded, lastTry: lastTry, dateCompleted: dateCompleted, activeSeconds: activeSeconds
        )
        switch state {
        case .queued: record.status = "queued"
        case .downloading: record.status = "downloading"
        case .paused: record.status = "paused"
        case .completed(let file):
            record.status = "completed"
            record.completedFile = file
        case .failed(let message):
            record.status = "failed"
            record.failure = message
        case .cancelled: record.status = "cancelled"
        }
        return record
    }

    /// - Parameter fallbackDate: `dateAdded` for records written before it existed.
    init(record: Record, fallbackDirectory: URL, fallbackDate: Date) {
        id = record.id
        url = record.url
        connections = record.connections
        headers = record.headers ?? [:]
        requestedFileName = record.requestedFileName
        fileName = record.fileName
        totalBytes = record.totalBytes
        receivedBytes = record.receivedBytes
        resumeFile = record.resumeFile
        directory =
            record.directory ?? record.completedFile?.deletingLastPathComponent() ?? record.resumeFile?.deletingLastPathComponent()
            ?? fallbackDirectory
        autoCategorize = record.autoCategorize ?? false
        dateAdded = record.dateAdded ?? fallbackDate
        lastTry = record.lastTry
        dateCompleted = record.dateCompleted
        activeSeconds = record.activeSeconds ?? 0
        switch record.status {
        case "completed":
            state = record.completedFile.map { .completed($0) } ?? .cancelled
        case "failed":
            state = .failed(record.failure ?? "Unknown error")
        case "cancelled":
            state = .cancelled
        case "queued":
            state = .queued
        default:
            // Downloads that were running when the app quit come back paused.
            state = .paused
        }
        if state == .paused, !canResume {
            state = .failed("Interrupted; the partial download can't be resumed.")
        }
    }
}
