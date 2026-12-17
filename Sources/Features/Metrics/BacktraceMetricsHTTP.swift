import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Status-driven metrics transport. Retry classification consumes response headers only.
final class BacktraceMetricsHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Pending {
        let task: URLSessionDataTask
        let completion: (BacktraceMetricsOutcome) -> Void
    }
    private let lock = NSLock()
    private var tasks = [Int: Pending]()
    private var stopped = false
    private var session: URLSession!

    override convenience init() { self.init(configuration: .ephemeral) }

    // Configuration injection is used by native/portable URLProtocol tests.
    init(configuration: URLSessionConfiguration) {
        super.init()
        let config = configuration.copy() as! URLSessionConfiguration
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        config.httpMaximumConnectionsPerHost = 2
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func send(
        _ request: URLRequest,
        completion: @escaping (BacktraceMetricsOutcome) -> Void
    ) -> (() -> Void) {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            completion(.cancelled)
            return {}
        }
        // Do not create a task on an already invalidated session.
        let task = session.dataTask(with: request)
        tasks[task.taskIdentifier] = Pending(task: task, completion: completion)
        lock.unlock()
        task.resume()
        return { [weak self] in self?.cancel(task.taskIdentifier) }
    }

    private func cancel(_ id: Int) {
        lock.lock()
        let pending = tasks.removeValue(forKey: id)
        lock.unlock()
        pending?.task.cancel()
        pending?.completion(.cancelled)
    }

    func shutdown() {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        stopped = true
        let pending = Array(tasks.values)
        tasks.removeAll()
        lock.unlock()
        session.invalidateAndCancel()
        pending.forEach { $0.completion(.cancelled) }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        let pending = tasks.removeValue(forKey: dataTask.taskIdentifier)
        lock.unlock()
        // Status/Retry-After are all that this metrics contract consumes.
        // Cancel response-body delivery; didCompleteWithError cannot complete it twice.
        completionHandler(.cancel)
        if let response = response as? HTTPURLResponse {
            pending?.completion(Self.classify(response: response, error: nil))
        } else {
            pending?.completion(.permanentFailure)
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lock.lock()
        let pending = tasks.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        pending?.completion(Self.classify(response: nil, error: error))
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // No token forwarding, even to another HTTPS host.
        completionHandler(nil)
    }

    static func classify(response: HTTPURLResponse?, error: Error?, now: Date = Date()) -> BacktraceMetricsOutcome {
        if let response = response {
            switch response.statusCode {
            case 200...299: return .accepted  // HTTP acceptance, not aggregation verification.
            case 408, 425, 429, 500...599:
                let delay = retryDelay(response.value(forHTTPHeaderField: "Retry-After"), now: now)
                // Preserve even an excessive embargo. The scheduler may retire this batch,
                // but queued/periodic work must respect the endpoint deadline independently of the retired batch's retry budget.
                return .retryable(retryAfter: delay)
            default: return .permanentFailure
            }
        }
        if let error = error as? URLError {
            switch error.code {
            case .cancelled: return .cancelled
            case .badURL, .unsupportedURL, .userAuthenticationRequired,
                .secureConnectionFailed, .serverCertificateHasBadDate,
                .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                .serverCertificateNotYetValid, .clientCertificateRejected,
                .clientCertificateRequired:
                return .permanentFailure
            default: break
            }
        }
        return .retryable(retryAfter: nil)
    }

    static func retryDelay(_ text: String?, now: Date) -> TimeInterval? {
        guard let text = text, text.utf8.count <= 128 else { return nil }
        if let seconds = Double(text), seconds.isFinite, seconds >= 0 { return seconds }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        guard let date = parser.date(from: text) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }
}
