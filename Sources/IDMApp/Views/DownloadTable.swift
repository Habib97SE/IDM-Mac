import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A table row: a snapshot of the sortable values, plus the live item for the cells.
struct LibraryRow: Identifiable {
    let item: DownloadItem
    let id: UUID
    let name: String
    let size: Int64
    let progress: Double
    let status: String
    let speed: Double
    let timeLeft: Double
    let added: Date
    let lastTry: Date

    @MainActor init(_ item: DownloadItem) {
        self.item = item
        id = item.id
        name = item.fileName
        size = item.totalBytes ?? -1
        progress = item.fractionCompleted ?? 0
        status = item.statusTitle
        speed = item.isActive ? item.bytesPerSecond : 0
        timeLeft = item.secondsRemaining ?? .infinity
        added = item.dateAdded
        lastTry = item.dateCompleted ?? item.lastTry ?? item.dateAdded
    }
}

struct DownloadTable: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(\.openWindow) private var openWindow
    let items: [DownloadItem]
    @Binding var selection: Set<UUID>
    let onOpen: (DownloadItem) -> Void
    let onRemove: ([DownloadItem]) -> Void

    @State private var sortOrder = [KeyPathComparator(\LibraryRow.added, order: .reverse)]
    @SceneStorage("libraryColumns") private var columns = TableColumnCustomization<LibraryRow>()

    private var rows: [LibraryRow] {
        items.map(LibraryRow.init).sorted(using: sortOrder)
    }

    var body: some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder, columnCustomization: $columns) {
            TableColumn("File Name", value: \.name, comparator: .localizedStandard) { row in
                NameCell(item: row.item)
            }
            .width(min: 180, ideal: 300)
            .customizationID("name")
            .disabledCustomizationBehavior(.visibility)

            TableColumn("Size", value: \.size) { row in
                Text(row.size >= 0 ? row.size.formatted(.byteCount(style: .file)) : "—")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 80)
            .customizationID("size")

            TableColumn("Status", value: \.progress) { row in
                ProgressCell(item: row.item)
            }
            .width(min: 120, ideal: 170)
            .customizationID("status")

            TableColumn("Speed", value: \.speed) { row in
                Text(row.speed > 0 ? DownloadItem.speed(row.speed) : "")
                    .monospacedDigit()
            }
            .width(min: 60, ideal: 85)
            .customizationID("speed")

            TableColumn("Time Left", value: \.timeLeft) { row in
                Text(row.timeLeft.isFinite ? DownloadItem.duration(row.timeLeft) : "")
                    .monospacedDigit()
            }
            .width(min: 60, ideal: 75)
            .customizationID("timeLeft")

            TableColumn("Date Added", value: \.added) { row in
                Text(row.added.formatted(date: .abbreviated, time: .shortened))
                    .foregroundStyle(.secondary)
            }
            .width(min: 100, ideal: 140)
            .customizationID("added")

            TableColumn("Last Try", value: \.lastTry) { row in
                Text(row.lastTry.formatted(.relative(presentation: .named)))
                    .foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 110)
            .customizationID("lastTry")
            .defaultVisibility(.hidden)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            contextMenu(for: manager.items(ids))
        } primaryAction: { ids in
            if let first = manager.items(ids).first { onOpen(first) }
        }
        .onDeleteCommand {
            onRemove(manager.items(selection))
        }
    }

    @ViewBuilder private func contextMenu(for targets: [DownloadItem]) -> some View {
        if targets.count == 1, let item = targets.first {
            if let file = item.completedFile, item.fileExists {
                Button("Open") { NSWorkspace.shared.open(file) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            } else {
                Button("Show Progress") { openWindow(id: "progress", value: item.id) }
            }
            Divider()
        }
        if targets.contains(where: { $0.isUnfinished || $0.isQueued }) {
            Button("Resume Now") { manager.resume(targets) }
        }
        if targets.contains(where: { $0.isUnfinished }) {
            Button("Add to Queue") { manager.enqueue(targets.filter(\.isUnfinished)) }
        }
        if targets.contains(where: \.isActive) {
            Button("Pause") { manager.pause(targets.filter(\.isActive)) }
        }
        if targets.contains(where: \.isQueued) {
            Button("Remove from Queue") { manager.pause(targets.filter(\.isQueued)) }
        }
        if targets.count == 1, let item = targets.first, item.isFinished {
            Button("Download Again") { manager.redownload(item) }
        }
        Divider()
        Button(targets.count == 1 ? "Copy Address" : "Copy Addresses") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(targets.map(\.url.absoluteString).joined(separator: "\n"), forType: .string)
        }
        Divider()
        Button("Remove…", role: .destructive) { onRemove(targets) }
    }
}

/// File icon and name.
private struct NameCell: View {
    let item: DownloadItem

    var body: some View {
        HStack(spacing: 6) {
            Image(nsImage: FileIcon.icon(forFileName: item.fileName))
                .resizable()
                .frame(width: 16, height: 16)
            Text(item.fileName)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(item.isFinished && !item.fileExists ? .secondary : .primary)
        }
        .help(item.url.absoluteString)
    }
}

/// A slim progress bar with a percentage while unfinished, the status otherwise.
private struct ProgressCell: View {
    let item: DownloadItem

    var body: some View {
        switch item.state {
        case .downloading, .paused, .queued:
            HStack(spacing: 6) {
                SegmentBar(segments: item.segments, total: item.totalBytes, received: item.receivedBytes, isDone: false)
                    .frame(height: 6)
                    .opacity(item.isActive ? 1 : 0.5)
                Text(percentText)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 58, alignment: .trailing)
            }
        case .completed:
            Label(item.statusTitle, systemImage: item.fileExists ? "checkmark.circle.fill" : "questionmark.folder")
                .foregroundStyle(item.fileExists ? .green : .orange)
        case .failed(let message):
            Label("Error", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .help(message)
        case .cancelled:
            Label("Cancelled", systemImage: "xmark.circle")
                .foregroundStyle(.secondary)
        }
    }

    private var percentText: String {
        if item.isQueued { return "Queued" }
        if item.state == .paused { return "Paused" }
        return item.fractionCompleted.map { $0.formatted(.percent.precision(.fractionLength(1))) } ?? "—"
    }
}

@MainActor
enum FileIcon {
    private static var cache: [String: NSImage] = [:]

    static func icon(forFileName name: String) -> NSImage {
        let ext = (name as NSString).pathExtension.lowercased()
        if let cached = cache[ext] { return cached }
        let type = UTType(filenameExtension: ext) ?? .data
        let image = NSWorkspace.shared.icon(for: type)
        cache[ext] = image
        return image
    }
}
