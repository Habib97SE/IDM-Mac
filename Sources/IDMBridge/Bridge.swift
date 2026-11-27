import Foundation

/// Messages between the browser extension (relayed by `idm-native-host`) and
/// the IDM app. The JSON shape is shared with `BrowserExtension/chrome`.
public enum Bridge {
    /// Native Messaging host name; must match the extension and the host manifest.
    public static let hostName = "com.idm.bridge"
    /// Bundle identifier of the app bundle the installer creates.
    public static let appBundleIdentifier = "com.idm.mac"
    /// Unix socket the running app listens on. Only the same user may connect.
    public static var socketURL: URL {
        URL.applicationSupportDirectory.appending(path: "IDM/bridge.sock")
    }
}

public struct BridgeRequest: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// Status check; never launches the app.
        case ping
        case download
    }

    public var type: Kind
    public var url: String?
    public var fileName: String?
    public var referrer: String?
    public var userAgent: String?
    /// A ready-made `Cookie` header value for `url`.
    public var cookies: String?
    public var mime: String?
    public var totalBytes: Int64?

    public init(
        type: Kind, url: String? = nil, fileName: String? = nil, referrer: String? = nil, userAgent: String? = nil,
        cookies: String? = nil, mime: String? = nil, totalBytes: Int64? = nil
    ) {
        self.type = type
        self.url = url
        self.fileName = fileName
        self.referrer = referrer
        self.userAgent = userAgent
        self.cookies = cookies
        self.mime = mime
        self.totalBytes = totalBytes
    }

    /// Headers to send so the server sees the same session as the browser.
    public var browserHeaders: [String: String] {
        var headers: [String: String] = [:]
        if let cookies, !cookies.isEmpty { headers["Cookie"] = cookies }
        if let referrer, !referrer.isEmpty { headers["Referer"] = referrer }
        if let userAgent, !userAgent.isEmpty { headers["User-Agent"] = userAgent }
        return headers
    }
}

public struct BridgeReply: Codable, Sendable, Equatable {
    /// True when the app took over the download; the browser should cancel its own.
    public var accepted: Bool
    public var error: String?

    public init(accepted: Bool, error: String? = nil) {
        self.accepted = accepted
        self.error = error
    }
}

public enum BridgeError: Error, Equatable, LocalizedError {
    case appNotRunning
    case alreadyRunning
    case socketPathTooLong
    case io(Int32)
    case badMessage

    public var errorDescription: String? {
        switch self {
        case .appNotRunning: "The IDM app is not running."
        case .alreadyRunning: "Another IDM instance is already listening for the browser."
        case .socketPathTooLong: "The bridge socket path is too long."
        case .io(let code): "Bridge I/O error: \(String(cString: strerror(code)))."
        case .badMessage: "The bridge message could not be read."
        }
    }
}
