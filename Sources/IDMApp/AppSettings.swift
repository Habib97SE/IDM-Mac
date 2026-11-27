import Foundation

/// UserDefaults keys and defaults shared by the views (`@AppStorage`) and `DownloadManager`.
enum SettingsKey {
    static let downloadDirectory = "downloadDirectory"
    static let connections = "connections"
    static let maxConcurrent = "maxConcurrent"
    static let browserAddsToQueue = "browserAddsToQueue"
    static let startQueueOnLaunch = "startQueueOnLaunch"
    static let useCategoryFolders = "useCategoryFolders"
    static let notifyOnCompletion = "notifyOnCompletion"
    static let notifyOnFailure = "notifyOnFailure"
    static let showCompletionDialog = "showCompletionDialog"

    static func categoryFolder(_ category: FileCategory) -> String { "categoryFolder.\(category.rawValue)" }
}

enum SettingsDefault {
    static let connections = 8
    static let maxConcurrent = 3
    static let browserAddsToQueue = false
    static let startQueueOnLaunch = true
    static let useCategoryFolders = true
    static let notifyOnCompletion = true
    static let notifyOnFailure = true
    static let showCompletionDialog = false
}

/// Typed read access to the settings, for code that isn't a view.
struct AppSettings {
    let defaults: UserDefaults

    private func bool(_ key: String, _ fallback: Bool) -> Bool {
        defaults.object(forKey: key) as? Bool ?? fallback
    }

    private func int(_ key: String, _ fallback: Int) -> Int {
        defaults.object(forKey: key) as? Int ?? fallback
    }

    var downloadDirectory: URL {
        get {
            defaults.string(forKey: SettingsKey.downloadDirectory).flatMap {
                $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory)
            }
                ?? .downloadsDirectory
        }
        nonmutating set { defaults.set(newValue.path, forKey: SettingsKey.downloadDirectory) }
    }

    var connections: Int { int(SettingsKey.connections, SettingsDefault.connections) }
    var maxConcurrent: Int { max(1, int(SettingsKey.maxConcurrent, SettingsDefault.maxConcurrent)) }
    var browserAddsToQueue: Bool { bool(SettingsKey.browserAddsToQueue, SettingsDefault.browserAddsToQueue) }
    var startQueueOnLaunch: Bool { bool(SettingsKey.startQueueOnLaunch, SettingsDefault.startQueueOnLaunch) }
    var useCategoryFolders: Bool { bool(SettingsKey.useCategoryFolders, SettingsDefault.useCategoryFolders) }
    var notifyOnCompletion: Bool { bool(SettingsKey.notifyOnCompletion, SettingsDefault.notifyOnCompletion) }
    var notifyOnFailure: Bool { bool(SettingsKey.notifyOnFailure, SettingsDefault.notifyOnFailure) }
    var showCompletionDialog: Bool { bool(SettingsKey.showCompletionDialog, SettingsDefault.showCompletionDialog) }

    /// Folder for a category: the user's override, else `<download folder>/<Category>`
    /// when category folders are on, else the download folder.
    func folder(for category: FileCategory) -> URL {
        let base = downloadDirectory
        guard useCategoryFolders else { return base }
        if let custom = defaults.string(forKey: SettingsKey.categoryFolder(category)), !custom.isEmpty {
            return URL(filePath: custom, directoryHint: .isDirectory)
        }
        return category.defaultFolderName.map { base.appending(path: $0, directoryHint: .isDirectory) } ?? base
    }
}
