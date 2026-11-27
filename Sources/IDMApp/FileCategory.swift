import Foundation

/// IDM-style file categories, used for the sidebar and for category folders.
enum FileCategory: String, CaseIterable, Codable, Identifiable, Sendable {
    case compressed
    case documents
    case music
    case programs
    case video
    case images
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .compressed: "Compressed"
        case .documents: "Documents"
        case .music: "Music"
        case .programs: "Programs"
        case .video: "Video"
        case .images: "Images"
        case .other: "Other"
        }
    }

    var symbol: String {
        switch self {
        case .compressed: "doc.zipper"
        case .documents: "doc.text"
        case .music: "music.note"
        case .programs: "app.badge"
        case .video: "film"
        case .images: "photo"
        case .other: "doc"
        }
    }

    /// Default subfolder of the download folder. `nil` means the download folder itself.
    var defaultFolderName: String? {
        self == .other ? nil : title
    }

    var extensions: Set<String> {
        switch self {
        case .compressed:
            ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "tbz", "xz", "txz", "zst", "lz", "lzma", "z", "cab", "arj", "iso"]
        case .documents:
            [
                "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp", "rtf", "txt", "md", "csv", "epub",
                "pages", "numbers", "key",
            ]
        case .music: ["mp3", "m4a", "aac", "flac", "wav", "ogg", "oga", "opus", "wma", "aiff", "aif", "alac", "mid", "midi"]
        case .programs: ["dmg", "pkg", "mpkg", "app", "exe", "msi", "deb", "rpm", "apk", "appimage", "jar", "bin", "run"]
        case .video: ["mp4", "m4v", "mkv", "mov", "avi", "wmv", "flv", "webm", "mpg", "mpeg", "3gp", "ts", "m2ts", "vob", "ogv"]
        case .images: ["jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff", "webp", "heic", "heif", "svg", "ico", "raw", "psd"]
        case .other: []
        }
    }

    /// Classifies a file name by its extension. Handles `.tar.gz` style double extensions.
    static func of(fileName: String) -> FileCategory {
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return .other }
        return allCases.first { $0.extensions.contains(ext) } ?? .other
    }

    /// The category a URL's last path component suggests, or nil when it has no known extension.
    static func guess(for url: URL) -> FileCategory? {
        let category = of(fileName: url.lastPathComponent)
        return category == .other ? nil : category
    }
}
