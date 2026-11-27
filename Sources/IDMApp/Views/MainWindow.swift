import AppKit
import SwiftUI

struct MainWindow: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(\.openWindow) private var openWindow
    @State private var filter: LibraryFilter? = .all
    @State private var selection = Set<UUID>()
    @State private var searchText = ""
    @State private var showingAdd = false
    @State private var showInspector = false
    @State private var pendingRemoval: [DownloadItem] = []
    @State private var confirmingRemoval = false

    private var selectedItems: [DownloadItem] { manager.items(selection) }

    private var visibleItems: [DownloadItem] {
        let filter = filter ?? .all
        let query = searchText.trimmingCharacters(in: .whitespaces)
        return manager.items.filter { item in
            guard filter.matches(item) else { return false }
            guard !query.isEmpty else { return true }
            return item.fileName.localizedCaseInsensitiveContains(query)
                || item.url.absoluteString.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 260)
        } detail: {
            DownloadTable(
                items: visibleItems, selection: $selection,
                onOpen: open, onRemove: requestRemoval
            )
            .overlay { emptyState }
            .safeAreaInset(edge: .bottom, spacing: 0) { StatusBar() }
            .inspector(isPresented: $showInspector) {
                InspectorView(items: selectedItems)
                    .inspectorColumnWidth(min: 260, ideal: 300, max: 420)
            }
        }
        .navigationTitle(filter?.title ?? "Downloads")
        .navigationSubtitle(subtitle)
        .searchable(text: $searchText, placement: .toolbar, prompt: "Search downloads")
        .toolbar { toolbar }
        .sheet(isPresented: $showingAdd) {
            AddDownloadSheet { item in
                filter = .all
                selection = [item.id]
            }
        }
        .confirmationDialog(removalTitle, isPresented: $confirmingRemoval, presenting: pendingRemoval) { targets in
            Button("Remove from List") { manager.remove(targets) }
            if targets.contains(where: { $0.fileExists }) {
                Button("Remove and Move Files to Trash", role: .destructive) { manager.remove(targets, deleteFiles: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { targets in
            if targets.contains(where: { !$0.isFinished }) {
                Text("Unfinished downloads are stopped and their partial files are deleted.")
            }
        }
        .focusedSceneValue(\.selectedDownloads, selection)
        .focusedSceneValue(\.showAddDownload, $showingAdd)
        .onChange(of: manager.items.map(\.id)) { _, ids in
            selection.formIntersection(ids)
        }
        .onAppear {
            manager.onBrowserDownload = { item in
                if !(filter ?? .all).matches(item) { filter = .all }
                selection = [item.id]
            }
            manager.notifier?.showCompletionWindow = { id in openWindow(id: "complete", value: id) }
        }
        .frame(minWidth: 820, minHeight: 420)
    }

    // MARK: Sidebar

    private var sidebar: some View {
        List(selection: $filter) {
            Section("Downloads") {
                ForEach(LibraryFilter.statuses, id: \.self, content: sidebarRow)
            }
            Section("Categories") {
                ForEach(LibraryFilter.categories, id: \.self, content: sidebarRow)
            }
        }
        .listStyle(.sidebar)
    }

    private func sidebarRow(_ filter: LibraryFilter) -> some View {
        let count = manager.items.count { filter.matches($0) }
        return Label(filter.title, systemImage: filter.symbol)
            .badge(count)
            .tag(filter)
    }

    private var subtitle: String {
        let count = visibleItems.count
        return count == 1 ? "1 item" : "\(count) items"
    }

    @ViewBuilder private var emptyState: some View {
        if visibleItems.isEmpty {
            if !searchText.isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else if manager.items.isEmpty {
                ContentUnavailableView {
                    Label("No Downloads", systemImage: "arrow.down.circle")
                } description: {
                    Text("Add a URL, or download a file in Chrome with the IDM extension installed.")
                } actions: {
                    Button("Add Download…") { showingAdd = true }
                }
            } else {
                ContentUnavailableView(
                    "Nothing Here", systemImage: (filter ?? .all).symbol,
                    description: Text("No downloads in \((filter ?? .all).title)."))
            }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                showingAdd = true
            } label: {
                Label("Add URL", systemImage: "plus")
            }
            .help("Add a download (⌘N)")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                manager.resume(selectedItems)
            } label: {
                Label("Resume", systemImage: "play.fill")
            }
            .help("Resume the selected downloads")
            .disabled(!selectedItems.contains { $0.isUnfinished || $0.isQueued })
            Button {
                manager.pause(selectedItems)
            } label: {
                Label("Pause", systemImage: "pause.fill")
            }
            .help("Pause the selected downloads")
            .disabled(!selectedItems.contains { $0.isActive || $0.isQueued })
            Button {
                manager.pauseAll()
            } label: {
                Label("Pause All", systemImage: "stop.fill")
            }
            .help("Pause every download and stop the queue")
            .disabled(manager.activeCount == 0 && !manager.queueRunning)
            Button {
                requestRemoval(selectedItems)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .help("Remove the selected downloads")
            .disabled(selection.isEmpty)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if manager.queueRunning {
                Button {
                    manager.stopQueue()
                } label: {
                    Label("Stop Queue", systemImage: "list.bullet.rectangle.portrait.fill")
                }
                .help("Stop starting queued downloads (running ones continue)")
            } else {
                Button {
                    manager.startQueue()
                } label: {
                    Label("Start Queue", systemImage: "list.bullet.rectangle.portrait")
                }
                .help("Start queued downloads, \(manager.settings.maxConcurrent) at a time")
            }
            Button {
                NSWorkspace.shared.open(manager.settings.downloadDirectory)
            } label: {
                Label("Open Download Folder", systemImage: "folder")
            }
            .help("Open the download folder in Finder")
            Button {
                showInspector.toggle()
            } label: {
                Label("Inspector", systemImage: "sidebar.trailing")
            }
            .help("Show download properties (⌥⌘I)")
            .keyboardShortcut("i", modifiers: [.command, .option])
        }
    }

    // MARK: Actions

    private func open(_ item: DownloadItem) {
        if let file = item.completedFile, item.fileExists {
            NSWorkspace.shared.open(file)
        } else {
            openWindow(id: "progress", value: item.id)
        }
    }

    private func requestRemoval(_ targets: [DownloadItem]) {
        guard !targets.isEmpty else { return }
        pendingRemoval = targets
        confirmingRemoval = true
    }

    private var removalTitle: String {
        pendingRemoval.count == 1 ? "Remove “\(pendingRemoval[0].fileName)”?" : "Remove \(pendingRemoval.count) downloads?"
    }
}

/// Totals along the bottom of the library window.
struct StatusBar: View {
    @Environment(DownloadManager.self) private var manager

    var body: some View {
        HStack(spacing: 16) {
            Label("\(manager.activeCount) downloading", systemImage: "arrow.down.circle")
            Label("\(manager.queuedCount) queued", systemImage: "list.bullet")
            if !manager.queueRunning {
                Text("Queue stopped").foregroundStyle(.orange)
            }
            Spacer()
            if manager.activeCount > 0 {
                Label(DownloadItem.speed(manager.totalBytesPerSecond), systemImage: "speedometer")
                    .monospacedDigit()
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}
