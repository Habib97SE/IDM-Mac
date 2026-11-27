import Foundation

public struct ProbeResult: Sendable, Equatable {
    /// URL after redirects; segment requests go here directly.
    public let finalURL: URL
    /// Total size, if the server reported one.
    public let contentLength: Int64?
    /// Whether the server answered a `Range` request with `206 Partial Content`.
    public let acceptsRanges: Bool
    public let suggestedFilename: String
    public let etag: String?
    public let lastModified: String?
}

enum ServerProbe {
    /// Requests the first byte only. A `206` with a `Content-Range` total tells
    /// us both the size and that ranges work. A `200` means ranges are ignored;
    /// its still-open body is returned so the caller can use it as the download
    /// instead of making a second request.
    static func probe(_ url: URL, client: HTTPClient) async throws -> (ProbeResult, openBody: HTTPClient.Response?) {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let response = try await client.send(request)
        let http = response.http
        let finalURL = http.url ?? url
        func result(length: Int64?, ranges: Bool) -> ProbeResult {
            ProbeResult(
                finalURL: finalURL, contentLength: length, acceptsRanges: ranges,
                suggestedFilename: sanitize(filename(for: http, url: finalURL)),
                etag: http.value(forHTTPHeaderField: "ETag"),
                lastModified: http.value(forHTTPHeaderField: "Last-Modified")
            )
        }

        switch http.statusCode {
        case 206:
            // Drain the single byte so the connection stays reusable.
            for try await _ in response.body {}
            let total = http.value(forHTTPHeaderField: "Content-Range").flatMap(ContentRange.init)?.total
            return (result(length: total, ranges: total != nil), nil)
        case 200:
            let length = http.expectedContentLength >= 0 ? http.expectedContentLength : nil
            return (result(length: length, ranges: false), response)
        case 416:
            // Usually an empty file: byte 0 doesn't exist. Fall back to a plain GET.
            response.cancel()
            return (result(length: nil, ranges: false), nil)
        default:
            response.cancel()
            throw DownloadError.badStatus(http.statusCode)
        }
    }

    /// `suggestedFilename` honors `Content-Disposition`, but without that header it
    /// appends a MIME-derived extension (`video.mp4` → `video.mp4.txt`), so the
    /// URL path wins in that case.
    static func filename(for response: HTTPURLResponse, url: URL) -> String {
        if response.value(forHTTPHeaderField: "Content-Disposition") != nil,
            let suggested = response.suggestedFilename
        {
            return suggested
        }
        let last = url.lastPathComponent
        if !last.isEmpty, last != "/" { return last }
        return response.suggestedFilename ?? "download"
    }

    static func sanitize(_ name: String) -> String {
        let cleaned =
            name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned.hasPrefix(".") ? "download" + cleaned : cleaned
    }
}

/// Parsed `Content-Range: bytes first-last/total` header (`total` may be `*`).
struct ContentRange: Equatable {
    let first: Int64
    let last: Int64
    let total: Int64?

    init?(_ header: String) {
        let value = header.trimmingCharacters(in: .whitespaces)
        guard value.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = value.dropFirst(6).split(separator: "/", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let bounds = parts[0].split(separator: "-", maxSplits: 1)
        guard bounds.count == 2,
            let first = Int64(bounds[0].trimmingCharacters(in: .whitespaces)),
            let last = Int64(bounds[1].trimmingCharacters(in: .whitespaces)),
            first <= last
        else { return nil }
        let totalText = parts[1].trimmingCharacters(in: .whitespaces)
        if totalText == "*" {
            total = nil
        } else {
            guard let total = Int64(totalText), total > last else { return nil }
            self.total = total
        }
        self.first = first
        self.last = last
    }
}
