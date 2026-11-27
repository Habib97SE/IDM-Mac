import AppKit
import Foundation
import IDMBridge
import IDMCore
import Observation

@MainActor @Observable
final class DownloadManager {
    private(set) var items: [DownloadItem] = []
    /// When false, queued downloads wait; running ones continue.
    private(set) var queueRunning: Bool
    private(set) var bridgeRunning = false

    @ObservationIgnored private var runs: [UUID: Run] = [:]
    @ObservationIgnored private let downloader = Downloader()
    @ObservationIgnored private let storeURL: URL
    @ObservationIgnored private var bridge: BridgeServer?
    @ObservationIgnored let settings: AppSettings
    @ObservationIgnored var notifier: Notifier?

    /// Called when a browser hands off a download, so the UI can reveal it.
    @ObservationIgnored var onBrowserDownload: ((DownloadItem) -> Void)?

    private struct Run {
        let token: UUID
        let task: Task<Void, Never>
    }

    convenience init() {
        let folder = URL.applicationSupportDirectory.appending(path: "IDM")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.init(storeURL: folder.appending(path: "downloads.json"), defaults: .standard, startBridge: true)
        notifier = Notifier(settings: settings)
    }

    init(storeURL: URL, defaults: UserDefaults, startBridge: Bool) {
        self.storeURL = storeURL
        self.settings = AppSettings(defaults: defaults)
        self.queueRunning = settings.startQueueOnLaunch
        if let data = try? Data(contentsOf: storeURL),
            let records = try? JSONDecoder().decode([DownloadItem.Record].self, from: data)
        {
            let modified = (try? storeURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            let base = settings.downloadDirectory
            items = records.map { DownloadItem(record: $0, fallbackDirectory: base, fallbackDate: modified) }
        }
        if startBridge { startBrowserBridge() }
        updateBadge()
        pump()
    }

    // MARK: - Derived

    var activeCount: Int { items.count { $0.isActive } }
    var queuedCount: Int { items.count { $0.isQueued } }
    var totalBytesPerSecond: Double { items.filter(\.isActive).reduce(0) { $0 + $1.bytesPerSecond } }

    func item(_ id: UUID) -> DownloadItem? { items.first { $0.id == id } }
    func items(_ ids: Set<UUID>) -> [DownloadItem] { items.filter { ids.contains($0.id) } }
    func existing(url: URL) -> DownloadItem? { items.first { $0.url == url } }

    // MARK: - Browser hand-off

    private func startBrowserBridge() {
        let server = BridgeServer { [weak self] request in
            await self?.handleBrowserRequest(request) ?? BridgeReply(accepted: false, error: "IDM is shutting down.")
        }
        do {
            try server.start()
            bridge = server
            bridgeRunning = true
        } catch {
            // Most likely another IDM instance owns the socket; it will take the downloads.
            NSLog("IDM: browser bridge unavailable: \(error.localizedDescription)")
        }
    }

    private func handleBrowserRequest(_ request: BridgeRequest) -> BridgeReply {
        switch request.type {
        case .ping:
            return BridgeReply(accepted: true)
        case .download:
            guard let text = request.url, let url = URL(string: text),
                let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
            else {
                return BridgeReply(accepted: false, error: "Only http and https downloads can be taken over.")
            }
            let item = add(
                url, connections: settings.connections, headers: request.browserHeaders, fileName: request.fileName,
                queue: settings.browserAddsToQueue)
            NSApp.activate()
            onBrowserDownload?(item)
            return BridgeReply(accepted: true)
        }
    }

    // MARK: - Adding

    /// Adds a download. Without a `directory`, it goes to the category folder when the
    /// category can be told from the file name or URL, and is sorted on completion otherwise.
    @discardableResult
    func add(
        _ url: URL, connections: Int? = nil, headers: [String: String] = [:], fileName: String? = nil,
        directory: URL? = nil, queue: Bool = false
    ) -> DownloadItem {
        let target: URL
        var autoCategorize = false
        if let directory {
            target = directory
        } else {
            let known = fileName.map(FileCategory.of(fileName:)).flatMap { $0 == .other ? nil : $0 } ?? FileCategory.guess(for: url)
            if let known {
                target = settings.folder(for: known)
            } else {
                target = settings.downloadDirectory
                autoCategorize = settings.useCategoryFolders
            }
        }
        let item = DownloadItem(
            url: url, connections: connections ?? settings.connections, headers: headers, fileName: fileName,
            directory: target, autoCategorize: autoCategorize, queued: queue)
        items.insert(item, at: 0)
        if queue {
            save()
            pump()
        } else {
            start(item)
        }
        return item
    }

    // MARK: - Queue

    func startQueue() {
        queueRunning = true
        pump()
    }

    func stopQueue() {
        queueRunning = false
    }

    /// Puts downloads in the queue; they start as slots free up.
    func enqueue(_ targets: [DownloadItem]) {
        for item in targets where runs[item.id] == nil && !item.isFinished {
            item.state = .queued
        }
        save()
        pump()
    }

    /// Starts queued downloads, oldest first, while fewer than `maxConcurrent` run.
    func pump() {
        guard queueRunning else { return }
        let waiting = items.filter(\.isQueued).sorted { $0.dateAdded < $1.dateAdded }
        var free = settings.maxConcurrent - runs.count
        for item in waiting where free > 0 {
            prepareForRestart(item)
            start(item)
            free -= 1
        }
    }

    // MARK: - Actions

    /// Resumes a paused download, or retries a failed or cancelled one
    /// (continuing from the partial file when possible). Starts immediately.
    func resume(_ item: DownloadItem) {
        guard runs[item.id] == nil, !item.isFinished else { return }
        prepareForRestart(item)
        start(item)
    }

    func resume(_ targets: [DownloadItem]) {
        targets.forEach(resume)
    }

    /// Queues every unfinished download and starts the queue.
    func resumeAll() {
        enqueue(items.filter { $0.isUnfinished })
        startQueue()
    }

    /// Stops the download but keeps the partial file for `resume`. Takes a queued
    /// download out of the queue.
    func pause(_ item: DownloadItem) {
        if let run = runs[item.id] {
            run.task.cancel()
        } else if item.isQueued {
            item.state = item.canResume ? .paused : .cancelled
            save()
        }
    }

    func pause(_ targets: [DownloadItem]) {
        targets.forEach(pause)
    }

    /// Pauses every running download and stops the queue, like IDM's "Stop All".
    func pauseAll() {
        stopQueue()
        items.filter(\.isActive).forEach(pause)
    }

    /// Stops the download and deletes the partial file.
    func cancel(_ item: DownloadItem) {
        let task = runs.removeValue(forKey: item.id)?.task
        task?.cancel()
        let resumeFile = item.resumeFile
        item.resumeFile = nil
        if !item.isFinished {
            if item.isActive { item.endRun() }
            item.state = .cancelled
        }
        Task {
            // Let the engine finish saving its state before deleting it.
            await task?.value
            if let resumeFile { Downloader.discardPartialDownload(resumeFile: resumeFile) }
        }
        save()
        pump()
    }

    /// Removes downloads from the list. With `deleteFiles`, finished files are moved to the Trash.
    func remove(_ targets: [DownloadItem], deleteFiles: Bool = false) {
        for item in targets {
            if deleteFiles, let file = item.completedFile, FileManager.default.fileExists(atPath: file.path) {
                try? FileManager.default.trashItem(at: file, resultingItemURL: nil)
            }
            cancel(item)
        }
        let ids = Set(targets.map(\.id))
        items.removeAll { ids.contains($0.id) }
        save()
    }

    func remove(_ item: DownloadItem, deleteFile: Bool = false) {
        remove([item], deleteFiles: deleteFile)
    }

    func removeFinished() {
        remove(items.filter(\.isFinished))
    }

    /// Downloads a finished (or missing) file again from the start.
    func redownload(_ item: DownloadItem) {
        guard runs[item.id] == nil else { return }
        item.resetProgress()
        item.totalBytes = nil
        start(item)
    }

    // MARK: - Running

    private func prepareForRestart(_ item: DownloadItem) {
        if !item.canResume {
            item.resetProgress()
        }
    }

    private func start(_ item: DownloadItem) {
        let downloader = downloader
        let directory = item.directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let options = DownloadOptions(connections: item.connections)
        let resumeFile = item.canResume ? item.resumeFile : nil
        item.beginRun()
        save()

        let token = UUID()
        let progress: @Sendable (DownloadProgress) -> Void = { [weak self] update in
            Task { @MainActor in
                guard self?.runs[item.id]?.token == token else { return }
                if item.apply(update) { self?.save() }
            }
        }
        let task = Task {
            let outcome: Result<DownloadResult, any Error>
            do {
                let result =
                    if let resumeFile {
                        try await downloader.resume(from: resumeFile, headers: item.headers, options: options, progress: progress)
                    } else {
                        try await downloader.download(
                            from: item.url, to: directory, fileName: item.requestedFileName, headers: item.headers,
                            options: options, progress: progress)
                    }
                outcome = .success(result)
            } catch {
                outcome = .failure(error)
            }
            finish(item, token: token, outcome: outcome)
        }
        runs[item.id] = Run(token: token, task: task)
        updateBadge()
    }

    private func finish(_ item: DownloadItem, token: UUID, outcome: Result<DownloadResult, any Error>) {
        // A cancel (and maybe a restart) already took over this item.
        guard runs[item.id]?.token == token else { return }
        runs[item.id] = nil
        item.endRun()

        switch outcome {
        case .success(let result):
            item.receivedBytes = result.bytes
            item.totalBytes = result.bytes
            item.resumeFile = nil
            item.segments = []
            item.dateCompleted = Date()
            let file = sortIntoCategoryFolder(result.fileURL, item: item)
            item.fileName = file.lastPathComponent
            item.directory = file.deletingLastPathComponent()
            item.state = .completed(file)
            notifier?.downloadFinished(item)
        case .failure(let error):
            let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
            if item.state == .downloading {
                if cancelled {
                    item.state = item.canResume ? .paused : .cancelled
                } else {
                    item.state = .failed(error.localizedDescription)
                    notifier?.downloadFailed(item)
                }
            }
            if !item.canResume { item.resumeFile = nil }
        }
        save()
        pump()
    }

    /// Moves a finished file whose category wasn't known up front into its category folder.
    private func sortIntoCategoryFolder(_ file: URL, item: DownloadItem) -> URL {
        guard item.autoCategorize, settings.useCategoryFolders else { return file }
        let folder = settings.folder(for: FileCategory.of(fileName: file.lastPathComponent))
        guard folder.standardizedFileURL.path != file.deletingLastPathComponent().standardizedFileURL.path else { return file }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appending(path: file.lastPathComponent)
            if let moved = try? Downloader.moveToUniqueDestination(file, target) { return moved }
            // rename(2) can't cross volumes; a custom category folder may be elsewhere.
            let destination = Self.uniqueDestination(target)
            try FileManager.default.moveItem(at: file, to: destination)
            return destination
        } catch {
            NSLog("IDM: couldn't move \(file.lastPathComponent) to \(folder.path): \(error.localizedDescription)")
            return file
        }
    }

    /// `name.ext`, then `name (1).ext`, `name (2).ext`, … until unused (same scheme as the engine).
    /// Only for cross-volume moves; same-volume moves use the engine's atomic rename.
    static func uniqueDestination(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let folder = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        var n = 1
        while true {
            let name = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            let candidate = folder.appending(path: name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    // MARK: - Persistence

    func save() {
        updateBadge()
        guard let data = try? JSONEncoder().encode(items.map(\.record)) else { return }
        try? data.write(to: storeURL, options: .atomic)
        // An atomic write replaces the file with default permissions; it holds cookies.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storeURL.path)
    }

    private func updateBadge() {
        guard let app = NSApp else { return }
        let active = runs.count
        app.dockTile.badgeLabel = active > 0 ? "\(active)" : nil
    }

    /// Number of downloads with a running engine task (for tests).
    var runningCount: Int { runs.count }
}
