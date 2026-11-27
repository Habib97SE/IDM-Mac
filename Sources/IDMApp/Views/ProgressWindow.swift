import AppKit
import IDMCore
import SwiftUI

/// IDM's per-download progress dialog: status, a large segment bar and one row per connection.
struct ProgressWindow: View {
    @Environment(DownloadManager.self) private var manager
    let id: UUID

    var body: some View {
        if let item = manager.item(id) {
            ProgressDetails(item: item)
                .navigationTitle(titleText(item))
        } else {
            ContentUnavailableView("Download Removed", systemImage: "trash")
                .frame(width: 520, height: 300)
        }
    }

    private func titleText(_ item: DownloadItem) -> String {
        if let fraction = item.fractionCompleted, !item.isFinished {
            return "\(fraction.formatted(.percent.precision(.fractionLength(0)))) \(item.fileName)"
        }
        return item.fileName
    }
}

private struct ProgressDetails: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(\.dismiss) private var dismiss
    @AppStorage("closeProgressWhenDone") private var closeWhenDone = false
    let item: DownloadItem

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                row("Address", item.url.absoluteString)
                row("Status", item.statusTitle)
                row("File size", item.totalBytes.map { $0.formatted(.byteCount(style: .file)) } ?? "Unknown")
                row("Downloaded", downloadedText)
                row("Transfer rate", item.isActive && item.bytesPerSecond > 0 ? DownloadItem.speed(item.bytesPerSecond) : "—")
                row("Time left", item.secondsRemaining.map(DownloadItem.duration) ?? "—")
                row("Resume capability", item.canResume ? "Yes" : (item.isFinished ? "—" : "No"))
            }
            .font(.callout)

            SegmentBar(segments: item.segments, total: item.totalBytes, received: item.receivedBytes, isDone: item.isFinished)
                .frame(height: 16)

            if let error = item.errorMessage {
                Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled)
            }

            Text("Connections").font(.headline)
            let ordered = item.segments.sorted { $0.start < $1.start }
            Table(ordered) {
                TableColumn("#") { segment in
                    Text("\((ordered.firstIndex { $0.id == segment.id } ?? 0) + 1)").monospacedDigit()
                }
                .width(30)
                TableColumn("Downloaded") { segment in
                    Text(segment.received.formatted(.byteCount(style: .file))).monospacedDigit()
                }
                TableColumn("Remaining") { segment in
                    Text(segment.remaining.formatted(.byteCount(style: .file))).monospacedDigit()
                }
                TableColumn("Speed") { segment in
                    Text(segment.isActive ? (segment.bytesPerSecond.map(DownloadItem.speed) ?? "measuring…") : "—")
                        .monospacedDigit()
                }
                TableColumn("Info") { segment in
                    Text(segmentInfo(segment)).foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 120)

            HStack {
                Toggle("Close this window when the download finishes", isOn: $closeWhenDone)
                Spacer()
                buttons
            }
        }
        .padding(16)
        .frame(minWidth: 560, idealWidth: 600, minHeight: 440)
        .onChange(of: item.isFinished) { _, finished in
            if finished && closeWhenDone { dismiss() }
        }
    }

    @ViewBuilder private var buttons: some View {
        switch item.state {
        case .downloading:
            Button("Pause") { manager.pause(item) }
            Button("Cancel", role: .destructive) { manager.cancel(item) }
        case .queued:
            Button("Start Now") { manager.resume(item) }
            Button("Remove from Queue") { manager.pause(item) }
        case .paused, .failed, .cancelled:
            Button(item.canResume ? "Resume" : "Retry") { manager.resume(item) }
                .keyboardShortcut(.defaultAction)
            if item.state == .paused {
                Button("Cancel", role: .destructive) { manager.cancel(item) }
            }
        case .completed(let file):
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                .disabled(!item.fileExists)
            Button("Open") { NSWorkspace.shared.open(file) }
                .keyboardShortcut(.defaultAction)
                .disabled(!item.fileExists)
        }
    }

    private var downloadedText: String {
        let received = item.receivedBytes.formatted(.byteCount(style: .file))
        guard let fraction = item.fractionCompleted else { return received }
        return "\(received) (\(fraction.formatted(.percent.precision(.fractionLength(2)))))"
    }

    private func segmentInfo(_ segment: SegmentSnapshot) -> String {
        if segment.remaining == 0 { return "Done" }
        return segment.isActive ? "Receiving data…" : "Waiting"
    }

    @ViewBuilder private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        }
    }
}

/// IDM's "Download complete" dialog.
struct CompletionWindow: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(\.dismiss) private var dismiss
    let id: UUID

    var body: some View {
        if let item = manager.item(id), let file = item.completedFile {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(nsImage: FileIcon.icon(forFileName: item.fileName))
                        .resizable()
                        .frame(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Download complete").font(.headline)
                        Text(item.fileName).lineLimit(2).truncationMode(.middle)
                    }
                }
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    GridRow {
                        Text("Size").foregroundStyle(.secondary)
                        Text(item.totalBytes.map { $0.formatted(.byteCount(style: .file)) } ?? "—")
                    }
                    GridRow {
                        Text("Saved as").foregroundStyle(.secondary)
                        Text(file.path(percentEncoded: false).abbreviatingHome).lineLimit(2).truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    if let average = item.averageSpeed {
                        GridRow {
                            Text("Average speed").foregroundStyle(.secondary)
                            Text(DownloadItem.speed(average))
                        }
                    }
                }
                .font(.callout)
                HStack {
                    Spacer()
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("Open Folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                        dismiss()
                    }
                    Button("Open") {
                        NSWorkspace.shared.open(file)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
            .frame(width: 440)
        } else {
            ContentUnavailableView("Download Removed", systemImage: "trash").frame(width: 360, height: 160)
        }
    }
}
