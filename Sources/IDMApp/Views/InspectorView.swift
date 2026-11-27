import AppKit
import SwiftUI

/// Properties of the selected download (IDM's "File properties").
struct InspectorView: View {
    let items: [DownloadItem]

    var body: some View {
        if items.count == 1, let item = items.first {
            DownloadProperties(item: item)
        } else {
            ContentUnavailableView(
                items.isEmpty ? "No Selection" : "\(items.count) Downloads Selected",
                systemImage: "info.circle",
                description: Text(items.isEmpty ? "Select a download to see its details." : "")
            )
        }
    }
}

struct DownloadProperties: View {
    @Environment(\.openWindow) private var openWindow
    let item: DownloadItem

    var body: some View {
        Form {
            Section {
                HStack(spacing: 10) {
                    Image(nsImage: FileIcon.icon(forFileName: item.fileName))
                        .resizable()
                        .frame(width: 40, height: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.fileName)
                            .font(.headline)
                            .textSelection(.enabled)
                            .lineLimit(3)
                        Text(item.category.title)
                            .foregroundStyle(.secondary)
                    }
                }
                SegmentBar(segments: item.segments, total: item.totalBytes, received: item.receivedBytes, isDone: item.isFinished)
                    .frame(height: 10)
                Text(item.statusLine)
                    .font(.callout)
                    .foregroundStyle(item.isFailed ? .red : .secondary)
                    .textSelection(.enabled)
            }

            Section("Source") {
                LabeledContent("Address") {
                    Text(item.url.absoluteString)
                        .textSelection(.enabled)
                        .lineLimit(4)
                        .truncationMode(.middle)
                }
                if let host = item.url.host() {
                    LabeledContent("Server", value: host)
                }
                if let referrer = item.referrer {
                    LabeledContent("Referrer") {
                        Text(referrer).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                    }
                }
                if !item.headers.isEmpty {
                    LabeledContent("From browser", value: "Yes")
                }
            }

            Section("File") {
                LabeledContent("Saved to") {
                    Button(item.directory.path(percentEncoded: false).abbreviatingHome) {
                        if let file = item.completedFile, item.fileExists {
                            NSWorkspace.shared.activateFileViewerSelecting([file])
                        } else {
                            NSWorkspace.shared.open(item.directory)
                        }
                    }
                    .buttonStyle(.link)
                    .lineLimit(2)
                    .truncationMode(.middle)
                }
                LabeledContent("Size", value: item.totalBytes.map { $0.formatted(.byteCount(style: .file)) } ?? "Unknown")
                LabeledContent("Downloaded", value: item.receivedBytes.formatted(.byteCount(style: .file)))
                LabeledContent("Resumable", value: item.isFinished ? "—" : (item.canResume ? "Yes" : "No"))
                LabeledContent("Connections", value: "\(item.connections)")
            }

            Section("History") {
                LabeledContent("Added", value: item.dateAdded.formatted(date: .abbreviated, time: .shortened))
                if let lastTry = item.lastTry {
                    LabeledContent("Last try", value: lastTry.formatted(date: .abbreviated, time: .shortened))
                }
                if let completed = item.dateCompleted {
                    LabeledContent("Completed", value: completed.formatted(date: .abbreviated, time: .shortened))
                }
                if item.activeSeconds > 0 {
                    LabeledContent("Time spent", value: DownloadItem.duration(item.activeSeconds))
                }
                if let average = item.averageSpeed {
                    LabeledContent("Average speed", value: DownloadItem.speed(average))
                }
            }

            if let error = item.errorMessage {
                Section("Error") {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
            }

            if !item.isFinished {
                Section {
                    Button("Show Progress Window") { openWindow(id: "progress", value: item.id) }
                }
            }
        }
        .formStyle(.grouped)
    }
}

extension String {
    /// `/Users/me/Downloads` → `~/Downloads`.
    var abbreviatingHome: String { (self as NSString).abbreviatingWithTildeInPath }
}
