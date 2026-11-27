import Foundation
import IDMTestServer
import Testing

@testable import IDMApp

/// The app's library: categories, persistence of older stores, the queue and category folders.
@MainActor @Suite struct AppLibraryTests {
    let directory: URL
    let defaults: UserDefaults
    let mb = 1_000_000

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "IDMAppTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: "IDMAppTests-\(UUID().uuidString)")!
        defaults.set(directory.appending(path: "Downloads").path, forKey: SettingsKey.downloadDirectory)
    }

    private func makeManager() -> DownloadManager {
        DownloadManager(storeURL: directory.appending(path: "downloads.json"), defaults: defaults, startBridge: false)
    }

    private func startServer(_ configuration: TestHTTPServer.Configuration) async throws -> TestHTTPServer {
        let server = try TestHTTPServer(configuration)
        try await server.start()
        return server
    }

    private func waitUntil(timeout: Duration = .seconds(20), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func categoriesFollowFileExtensions() {
        #expect(FileCategory.of(fileName: "movie.MKV") == .video)
        #expect(FileCategory.of(fileName: "backup.tar.gz") == .compressed)
        #expect(FileCategory.of(fileName: "report.pdf") == .documents)
        #expect(FileCategory.of(fileName: "song.flac") == .music)
        #expect(FileCategory.of(fileName: "Installer.dmg") == .programs)
        #expect(FileCategory.of(fileName: "README") == .other)
        #expect(FileCategory.guess(for: URL(string: "https://example.com/a/b.zip?x=1")!) == .compressed)
        #expect(FileCategory.guess(for: URL(string: "https://example.com/download")!) == nil)
    }

    @Test func storesWrittenBeforeTheLibraryStillLoad() throws {
        let legacy = """
            [{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","url":"https://example.com/a.zip","connections":8,
              "fileName":"a.zip","totalBytes":10,"receivedBytes":10,"status":"completed",
              "completedFile":"file:///tmp/a.zip"}]
            """
        try Data(legacy.utf8).write(to: directory.appending(path: "downloads.json"))
        let manager = makeManager()
        let item = try #require(manager.items.first)
        #expect(item.isFinished)
        #expect(item.directory.path == "/tmp")
        #expect(item.category == .compressed)

        // Round-trips with the new fields.
        manager.save()
        let reloaded = makeManager()
        #expect(reloaded.items.first?.dateAdded == item.dateAdded)
    }

    @Test func downloadsGoToTheirCategoryFolder() {
        let manager = makeManager()
        manager.stopQueue()
        let base = manager.settings.downloadDirectory
        let video = manager.add(URL(string: "https://example.com/clip.mp4")!, queue: true)
        #expect(video.directory.path == base.appending(path: "Video").path)
        #expect(!video.autoCategorize)

        let unknown = manager.add(URL(string: "https://example.com/get?id=4")!, queue: true)
        #expect(unknown.directory.path == base.path)
        #expect(unknown.autoCategorize)

        let named = manager.add(URL(string: "https://example.com/get?id=5")!, fileName: "song.mp3", queue: true)
        #expect(named.directory.path == base.appending(path: "Music").path)

        defaults.set(false, forKey: SettingsKey.useCategoryFolders)
        let flat = manager.add(URL(string: "https://example.com/clip2.mp4")!, queue: true)
        #expect(flat.directory.path == base.path)
        #expect(!flat.autoCategorize)
    }

    @Test func queueRunsAtMostMaxConcurrentAndPromotesWaitingDownloads() async throws {
        let server = try await startServer(.init(fileSize: 1 * mb, path: "/data.zip", bytesPerSecondPerConnection: 1 * mb))
        defer { server.stop() }
        defaults.set(2, forKey: SettingsKey.maxConcurrent)
        let manager = makeManager()

        let items = (0..<3).map { _ in manager.add(server.url, connections: 1, queue: true) }
        #expect(manager.runningCount == 2)
        #expect(manager.queuedCount == 1)

        var peak = 0
        try await waitUntil {
            peak = max(peak, manager.runningCount)
            return items.allSatisfy(\.isFinished)
        }
        #expect(peak == 2)
        for item in items {
            let file = try #require(item.completedFile)
            #expect(try TestHTTPServer.firstMismatch(in: file, size: 1 * mb) == nil)
        }
        // Three copies of data.zip, all in Compressed with distinct names.
        #expect(Set(items.compactMap(\.completedFile)).count == 3)
        #expect(items.allSatisfy { $0.directory.lastPathComponent == "Compressed" })
    }

    @Test func stoppedQueueStartsNothing() async throws {
        let server = try await startServer(.init(fileSize: 256 * 1024, path: "/a.bin"))
        defer { server.stop() }
        let manager = makeManager()
        manager.stopQueue()
        let item = manager.add(server.url, queue: true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(item.isQueued)
        #expect(manager.runningCount == 0)

        manager.startQueue()
        try await waitUntil { item.isFinished }
    }

    @Test func finishedFileIsMovedIntoItsCategoryFolder() async throws {
        let server = try await startServer(.init(fileSize: 512 * 1024, path: "/pack.zip"))
        defer { server.stop() }
        let manager = makeManager()
        let base = manager.settings.downloadDirectory
        let compressed = base.appending(path: "Compressed")
        try FileManager.default.createDirectory(at: compressed, withIntermediateDirectories: true)
        try Data("existing".utf8).write(to: compressed.appending(path: "pack.zip"))

        manager.stopQueue()
        let item = manager.add(server.url, directory: base, queue: true)
        item.autoCategorize = true  // as if the type had only been known at the end
        manager.startQueue()
        try await waitUntil { item.isFinished }

        let file = try #require(item.completedFile)
        #expect(file.path == compressed.appending(path: "pack (1).zip").path)
        #expect(item.fileName == "pack (1).zip")
        #expect(!FileManager.default.fileExists(atPath: base.appending(path: "pack.zip").path))
        #expect(try TestHTTPServer.firstMismatch(in: file, size: 512 * 1024) == nil)
    }

    @Test func removingWithDeleteMovesTheFileToTrash() async throws {
        let server = try await startServer(.init(fileSize: 64 * 1024, path: "/note.txt"))
        defer { server.stop() }
        let manager = makeManager()
        let item = manager.add(server.url)
        try await waitUntil { item.isFinished }
        let file = try #require(item.completedFile)
        #expect(item.fileExists)

        manager.remove(item, deleteFile: true)
        #expect(manager.items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
