import AppKit
import IDMCore
import SwiftUI

struct AddDownloadSheet: View {
    @Environment(DownloadManager.self) private var manager
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SettingsKey.connections) private var connections = SettingsDefault.connections
    @State private var urlText = ""
    @State private var fileName = ""
    /// nil = detect from the URL.
    @State private var category: FileCategory?
    /// nil = the category's folder.
    @State private var customFolder: URL?

    /// Called with the added download, or the existing one for "Show Existing".
    let onAdded: (DownloadItem) -> Void

    private var url: URL? {
        guard let url = URL(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines)),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            url.host() != nil
        else { return nil }
        return url
    }

    private var effectiveCategory: FileCategory? {
        category ?? (fileName.isEmpty ? nil : FileCategory.of(fileName: fileName)).flatMap { $0 == .other ? nil : $0 }
            ?? url.flatMap(FileCategory.guess(for:))
    }

    private var folder: URL {
        customFolder ?? effectiveCategory.map { manager.settings.folder(for: $0) } ?? manager.settings.downloadDirectory
    }

    private var duplicate: DownloadItem? { url.flatMap(manager.existing(url:)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    TextField("Address", text: $urlText, prompt: Text("https://example.com/file.zip"))
                    TextField("File name", text: $fileName, prompt: Text(url.map { $0.lastPathComponent } ?? "From the server"))
                }
                Section {
                    Picker("Category", selection: $category) {
                        Text(autoLabel).tag(FileCategory?.none)
                        Divider()
                        ForEach(FileCategory.allCases) { category in
                            Label(category.title, systemImage: category.symbol).tag(FileCategory?.some(category))
                        }
                    }
                    LabeledContent("Save to") {
                        HStack {
                            Text(folder.path(percentEncoded: false).abbreviatingHome)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(.secondary)
                            Button("Choose…", action: chooseFolder)
                        }
                    }
                    Stepper("Connections: \(connections)", value: $connections, in: 1...DownloadOptions.maxConnections)
                }
                if let duplicate {
                    Section {
                        HStack {
                            Label(
                                "This address is already in your downloads (\(duplicate.statusTitle.lowercased())).",
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .foregroundStyle(.orange)
                            Spacer()
                            Button("Show Existing") {
                                onAdded(duplicate)
                                dismiss()
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Add to Queue") { add(queue: true) }
                    .disabled(url == nil)
                Button("Download Now") { add(queue: false) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(url == nil)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 520)
        .onAppear {
            // Prefill from the clipboard when it holds a link.
            if let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
                text.hasPrefix("http://") || text.hasPrefix("https://")
            {
                urlText = text
            }
        }
    }

    private var autoLabel: String {
        if let guessed = url.flatMap(FileCategory.guess(for:)) { "Automatic (\(guessed.title))" } else { "Automatic" }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let chosen = panel.url { customFolder = chosen }
    }

    private func add(queue: Bool) {
        guard let url else { return }
        // A folder is passed only when the user picked one or a category; otherwise
        // the manager decides and may sort the file when it finishes.
        let directory = customFolder ?? category.map { manager.settings.folder(for: $0) }
        let item = manager.add(
            url, connections: connections, fileName: fileName.trimmingCharacters(in: .whitespaces), directory: directory,
            queue: queue)
        onAdded(item)
        dismiss()
    }
}
