import AppKit
import SwiftUI

@main
struct IDMApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var manager = DownloadManager()

    var body: some Scene {
        Window("IDM", id: "main") {
            MainWindow()
                .environment(manager)
                .onAppear { appDelegate.manager = manager }
        }
        .defaultSize(width: 1180, height: 640)
        .commands { LibraryCommands(manager: manager) }

        WindowGroup("Download Progress", id: "progress", for: UUID.self) { $id in
            if let id {
                ProgressWindow(id: id).environment(manager)
            }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        WindowGroup("Download Complete", id: "complete", for: UUID.self) { $id in
            if let id {
                CompletionWindow(id: id).environment(manager)
            }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Settings {
            SettingsView().environment(manager)
        }

        MenuBarExtra {
            MenuBarContent().environment(manager)
        } label: {
            Image(systemName: manager.activeCount > 0 ? "arrow.down.circle.fill" : "arrow.down.circle")
        }
        .menuBarExtraStyle(.window)
    }
}

struct LibraryCommands: Commands {
    let manager: DownloadManager
    @FocusedValue(\.selectedDownloads) private var selection
    @FocusedValue(\.showAddDownload) private var showAdd

    private var selected: [DownloadItem] { manager.items(selection ?? []) }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Download…") { showAdd?.wrappedValue = true }
                .keyboardShortcut("n")
                .disabled(showAdd == nil)
        }
        CommandMenu("Downloads") {
            Button("Resume") { manager.resume(selected) }
                .keyboardShortcut("r")
                .disabled(!selected.contains { $0.isUnfinished || $0.isQueued })
            Button("Pause") { manager.pause(selected) }
                .keyboardShortcut(".")
                .disabled(!selected.contains { $0.isActive || $0.isQueued })
            Button("Add to Queue") { manager.enqueue(selected.filter(\.isUnfinished)) }
                .disabled(!selected.contains(where: \.isUnfinished))
            Divider()
            Button("Resume All") { manager.resumeAll() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Pause All") { manager.pauseAll() }
                .keyboardShortcut(".", modifiers: [.command, .shift])
            Divider()
            if manager.queueRunning {
                Button("Stop Queue") { manager.stopQueue() }
            } else {
                Button("Start Queue") { manager.startQueue() }
            }
            Divider()
            Button("Remove Finished from List") { manager.removeFinished() }
                .disabled(!manager.items.contains(where: \.isFinished))
        }
    }
}

/// The menu bar panel: running downloads and totals, like IDM's tray icon.
struct MenuBarContent: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(\.openWindow) private var openWindow

    private var shown: [DownloadItem] {
        Array(manager.items.filter { $0.isActive || $0.isQueued }.prefix(6))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("IDM").font(.headline)
                Spacer()
                if manager.activeCount > 0 {
                    Text(DownloadItem.speed(manager.totalBytesPerSecond)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if shown.isEmpty {
                Text("No active downloads").foregroundStyle(.secondary)
            } else {
                ForEach(shown) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.fileName).lineLimit(1).truncationMode(.middle)
                        SegmentBar(segments: item.segments, total: item.totalBytes, received: item.receivedBytes, isDone: false)
                            .frame(height: 5)
                        Text(item.statusLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { show("progress", item.id) }
                }
            }
            Divider()
            HStack {
                Button("Show Downloads") {
                    openWindow(id: "main")
                    NSApp.activate()
                }
                Spacer()
                Button("Pause All") { manager.pauseAll() }
                    .disabled(manager.activeCount == 0)
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(12)
        .frame(width: 320)
    }

    private func show(_ window: String, _ id: UUID) {
        openWindow(id: window, value: id)
        NSApp.activate()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor weak var manager: DownloadManager?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `swift run` launches a bare executable with no app bundle; without this
        // it gets no Dock icon and its window can't take keyboard focus.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    /// Keep running (in the menu bar) while downloads are active or queued, like IDM.
    @MainActor func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard let manager else { return true }
        return manager.activeCount == 0 && !(manager.queueRunning && manager.queuedCount > 0)
    }
}
