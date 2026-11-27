import Foundation

/// Everything needed to continue a segmented download after a pause, quit or
/// crash. Saved as JSON next to the part file (`.<name>.<id>.idmstate`).
struct ResumeState: Codable {
    var formatVersion = 1
    let originalURL: URL
    let fileName: String
    /// Name of the part file, in the same folder as the state file.
    let partFileName: String
    let totalLength: Int64
    /// Validators from the first response. Sent as `If-Range` so a file that
    /// changed on the server can't be stitched together from two versions.
    let etag: String?
    let lastModified: String?
    var segments: [SegmentRange]

    static func load(from url: URL) throws -> ResumeState {
        try JSONDecoder().decode(ResumeState.self, from: Data(contentsOf: url))
    }

    func save(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    /// RFC 9110 forbids weak ETags in `If-Range`; fall back to Last-Modified.
    var ifRange: String? {
        if let etag, !etag.hasPrefix("W/") { return etag }
        return lastModified
    }

    /// Whether a fresh probe describes the same file this state was saved for.
    func matches(_ probe: ProbeResult) -> Bool {
        guard probe.acceptsRanges, probe.contentLength == totalLength else { return false }
        if let etag, let current = probe.etag, etag != current { return false }
        if let lastModified, let current = probe.lastModified, lastModified != current { return false }
        return true
    }
}
