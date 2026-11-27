import AppKit
import IDMCore
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            CategorySettings().tabItem { Label("Categories", systemImage: "folder") }
            NotificationSettings().tabItem { Label("Notifications", systemImage: "bell") }
            BrowserSettings().tabItem { Label("Browser", systemImage: "globe") }
        }
        .frame(width: 520)
    }
}

@MainActor private func chooseFolder(startingAt url: URL) -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.directoryURL = url
    panel.prompt = "Choose"
    return panel.runModal() == .OK ? panel.url : nil
}

private struct GeneralSettings: View {
    @Environment(DownloadManager.self) private var manager
    @AppStorage(SettingsKey.downloadDirectory) private var directory = ""
    @AppStorage(SettingsKey.connections) private var connections = SettingsDefault.connections
    @AppStorage(SettingsKey.maxConcurrent) private var maxConcurrent = SettingsDefault.maxConcurrent
    @AppStorage(SettingsKey.browserAddsToQueue) private var browserAddsToQueue = SettingsDefault.browserAddsToQueue
    @AppStorage(SettingsKey.startQueueOnLaunch) private var startQueueOnLaunch = SettingsDefault.startQueueOnLaunch

    var body: some View {
        Form {
            Section("Downloads") {
                LabeledContent("Download folder") {
                    HStack {
                        Text(manager.settings.downloadDirectory.path(percentEncoded: false).abbreviatingHome)
                            .lineLimit(1).truncationMode(.middle)
                        Button("Choose…") {
                            if let url = chooseFolder(startingAt: manager.settings.downloadDirectory) { directory = url.path }
                        }
                    }
                }
                Stepper("Connections per download: \(connections)", value: $connections, in: 1...DownloadOptions.maxConnections)
            }
            Section("Queue") {
                Stepper("Simultaneous downloads: \(maxConcurrent)", value: $maxConcurrent, in: 1...10)
                    .onChange(of: maxConcurrent) { manager.pump() }
                Toggle("Start the queue when IDM opens", isOn: $startQueueOnLaunch)
                Picker("Downloads from the browser", selection: $browserAddsToQueue) {
                    Text("Start immediately").tag(false)
                    Text("Add to the queue").tag(true)
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct CategorySettings: View {
    @Environment(DownloadManager.self) private var manager
    @AppStorage(SettingsKey.useCategoryFolders) private var useCategoryFolders = SettingsDefault.useCategoryFolders
    /// Bumped after a folder change so the rows re-read the settings.
    @State private var revision = 0

    var body: some View {
        Form {
            Section {
                Toggle("Save downloads into category folders", isOn: $useCategoryFolders)
            } footer: {
                Text(
                    "Video goes to Downloads/Video, archives to Downloads/Compressed, and so on. A file whose type is only known once it finishes is moved when it completes."
                )
                .foregroundStyle(.secondary)
            }
            Section("Folders") {
                ForEach(FileCategory.allCases) { category in
                    LabeledContent {
                        HStack {
                            Text(manager.settings.folder(for: category).path(percentEncoded: false).abbreviatingHome)
                                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            Button("Choose…") {
                                if let url = chooseFolder(startingAt: manager.settings.folder(for: category)) {
                                    UserDefaults.standard.set(url.path, forKey: SettingsKey.categoryFolder(category))
                                    revision += 1
                                }
                            }
                            Button {
                                UserDefaults.standard.removeObject(forKey: SettingsKey.categoryFolder(category))
                                revision += 1
                            } label: {
                                Image(systemName: "arrow.uturn.backward")
                            }
                            .help("Use the default folder")
                            .disabled(UserDefaults.standard.string(forKey: SettingsKey.categoryFolder(category)) == nil)
                        }
                    } label: {
                        Label(category.title, systemImage: category.symbol)
                    }
                }
            }
            .disabled(!useCategoryFolders)
            .id(revision)
        }
        .formStyle(.grouped)
    }
}

private struct NotificationSettings: View {
    @AppStorage(SettingsKey.notifyOnCompletion) private var notifyOnCompletion = SettingsDefault.notifyOnCompletion
    @AppStorage(SettingsKey.notifyOnFailure) private var notifyOnFailure = SettingsDefault.notifyOnFailure
    @AppStorage(SettingsKey.showCompletionDialog) private var showCompletionDialog = SettingsDefault.showCompletionDialog

    var body: some View {
        Form {
            Section {
                Toggle("Notify when a download completes", isOn: $notifyOnCompletion)
                Toggle("Notify when a download fails", isOn: $notifyOnFailure)
            } footer: {
                if !Notifier.systemNotificationsAvailable {
                    Text("System notifications need the installed IDM.app; they're unavailable when running with `swift run`.")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("Show the “Download complete” window", isOn: $showCompletionDialog)
            }
        }
        .formStyle(.grouped)
    }
}

private struct BrowserSettings: View {
    @Environment(DownloadManager.self) private var manager

    var body: some View {
        Form {
            Section("Chrome extension") {
                LabeledContent("Browser bridge") {
                    Label(
                        manager.bridgeRunning ? "Listening" : "Not running",
                        systemImage: manager.bridgeRunning ? "checkmark.circle.fill" : "xmark.circle.fill"
                    )
                    .foregroundStyle(manager.bridgeRunning ? .green : .red)
                }
                Text(
                    "To take over Chrome downloads, run `Scripts/install-browser-bridge.sh` and load `BrowserExtension/chrome` as an unpacked extension. The extension's popup turns the hand-off on and off and sets the minimum file size."
                )
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
