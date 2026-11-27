import SwiftUI

/// A sidebar entry: a status filter or an IDM file category.
enum LibraryFilter: Hashable {
    case all
    case downloading
    case queued
    case unfinished
    case finished
    case category(FileCategory)

    static let statuses: [LibraryFilter] = [.all, .downloading, .queued, .unfinished, .finished]
    static let categories: [LibraryFilter] = FileCategory.allCases.map { .category($0) }

    var title: String {
        switch self {
        case .all: "All Downloads"
        case .downloading: "Downloading"
        case .queued: "Queued"
        case .unfinished: "Unfinished"
        case .finished: "Finished"
        case .category(let category): category.title
        }
    }

    var symbol: String {
        switch self {
        case .all: "tray.full"
        case .downloading: "arrow.down.circle"
        case .queued: "list.bullet.clipboard"
        case .unfinished: "pause.circle"
        case .finished: "checkmark.circle"
        case .category(let category): category.symbol
        }
    }

    @MainActor func matches(_ item: DownloadItem) -> Bool {
        switch self {
        case .all: true
        case .downloading: item.isActive
        case .queued: item.isQueued
        case .unfinished: item.isUnfinished
        case .finished: item.isFinished
        case .category(let category): item.category == category
        }
    }
}

extension FocusedValues {
    /// Downloads selected in the focused library window, for menu commands.
    @Entry var selectedDownloads: Set<UUID>?
    /// Presents the add-download sheet in the focused library window.
    @Entry var showAddDownload: Binding<Bool>?
}
