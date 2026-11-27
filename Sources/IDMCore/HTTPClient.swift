import Foundation

/// A streaming HTTP client backed by its own `URLSession`.
///
/// The engine gives every worker its own instance. Sessions don't share
/// connection pools, so this guarantees one TCP connection per worker even on
/// HTTP/2, where a single shared session would multiplex every range over one
/// connection and lose the benefit of parallel connections.
///
/// Bodies are delivered as the `Data` chunks URLSession receives, rather than
/// byte by byte as with `URLSession.AsyncBytes`.
final class HTTPClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Response: Sendable {
        let http: HTTPURLResponse
        let body: AsyncThrowingStream<Data, Error>
        fileprivate let task: URLSessionDataTask

        /// Stops the transfer. Safe to call after it has finished.
        func cancel() { task.cancel() }
    }

    struct Stats: Sendable {
        var localPorts: Set<Int> = []
        var protocols: Set<String> = []
    }

    private struct Pending {
        var response: CheckedContinuation<HTTPURLResponse, Error>?
        let body: AsyncThrowingStream<Data, Error>.Continuation
    }

    private let headers: [String: String]
    /// Host the credential headers (`Cookie`, `Authorization`) belong to.
    private let credentialHost: String?
    static let credentialHeaders: Set<String> = ["cookie", "authorization"]
    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]
    private var _stats = Stats()
    private var session: URLSession!

    /// `headers` are added to every request unless the request sets them itself.
    /// Credential headers are only added for requests to `credentialHost`.
    init(configuration: URLSessionConfiguration, headers: [String: String] = [:], credentialHost: String? = nil) {
        self.headers = headers
        self.credentialHost = credentialHost?.lowercased()
        super.init()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    var stats: Stats { lock.withLock { _stats } }

    /// Sends the request and returns once response headers arrive.
    func send(_ request: URLRequest) async throws -> Response {
        var request = request
        let sameHost = request.url?.host()?.lowercased() == credentialHost
        for (name, value) in headers where request.value(forHTTPHeaderField: name) == nil {
            if Self.credentialHeaders.contains(name.lowercased()) && !sameHost { continue }
            request.setValue(value, forHTTPHeaderField: name)
        }
        if request.value(forHTTPHeaderField: "Cookie") != nil {
            // Otherwise URLSession may replace the browser's cookies with its own store's.
            request.httpShouldHandleCookies = false
        }
        let task = session.dataTask(with: request)
        let (body, bodyContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        bodyContinuation.onTermination = { _ in task.cancel() }
        let http = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPURLResponse, Error>) in
                lock.withLock { pending[task.taskIdentifier] = Pending(response: continuation, body: bodyContinuation) }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        return Response(http: http, body: body, task: task)
    }

    /// Must be called when done; a session retains its delegate until invalidated.
    func invalidate() {
        session.invalidateAndCancel()
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let continuation = lock.withLock {
            let continuation = pending[dataTask.taskIdentifier]?.response
            pending[dataTask.taskIdentifier]?.response = nil
            return continuation
        }
        guard let http = response as? HTTPURLResponse else {
            continuation?.resume(throwing: DownloadError.notHTTP)
            completionHandler(.cancel)
            return
        }
        continuation?.resume(returning: http)
        completionHandler(.allow)
    }

    /// Credentials meant for one host must not follow a redirect to another.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        var request = request
        if request.url?.host()?.lowercased() != task.currentRequest?.url?.host()?.lowercased() {
            for name in Self.credentialHeaders { request.setValue(nil, forHTTPHeaderField: name) }
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let body = lock.withLock { pending[dataTask.taskIdentifier]?.body }
        body?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.withLock {
            for transaction in metrics.transactionMetrics where transaction.resourceFetchType == .networkLoad {
                if let port = transaction.localPort { _stats.localPorts.insert(port) }
                if let name = transaction.networkProtocolName { _stats.protocols.insert(name) }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let entry = lock.withLock { pending.removeValue(forKey: task.taskIdentifier) }
        guard let entry else { return }
        entry.response?.resume(throwing: error ?? DownloadError.notHTTP)
        if let error {
            entry.body.finish(throwing: error)
        } else {
            entry.body.finish()
        }
    }
}
