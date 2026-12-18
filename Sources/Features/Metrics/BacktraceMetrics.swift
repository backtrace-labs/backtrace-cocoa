import Foundation

/// Native metrics with immutable per-event attributes and bounded delivery retries.
@objc open class BacktraceMetrics: NSObject {
    private let api: BacktraceApi
    private let breadcrumbs: BreadcrumbsInfo
    private let senderQueue: DispatchQueue?
    private let httpConfiguration: URLSessionConfiguration
    private let lock = NSLock()
    private var engine: BacktraceMetricsEngine?
    private var http: BacktraceMetricsHTTP?
    private var sdkAttributes = [String: String]()
    private var startupAttributes = [String: String]()
    private var shutdownRequested = false

    init(
        api: BacktraceApi, senderQueue: DispatchQueue? = nil,
        httpConfiguration: URLSessionConfiguration = .ephemeral,
        breadcrumbs: BreadcrumbsInfo = BreadcrumbsInfo()
    ) {
        self.api = api
        self.breadcrumbs = breadcrumbs
        self.senderQueue = senderQueue
        self.httpConfiguration = httpConfiguration.copy() as! URLSessionConfiguration
        super.init()
    }

    deinit { http?.shutdown() }

    /// HTTP-level batch acknowledgements in the current metrics session.
    @objc public var acceptedBatchCount: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return engine?.snapshot().acceptedBatches ?? 0
    }

    /// Terminal delivery failures in the current metrics session.
    @objc public var failedBatchCount: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return engine?.snapshot().failedBatches ?? 0
    }

    @objc public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return engine?.snapshot().retainedRecords ?? 0
    }

    @objc public func enable(settings: BacktraceMetricsSettings) {
        _ = enable(settings: settings, attributes: [:])
    }

    /// Installs a new session only if its credentials and both startup events are valid.
    /// A failed replacement leaves the active session intact.
    @discardableResult
    @objc public func enable(settings: BacktraceMetricsSettings, attributes: Attributes) -> Bool {
        guard !isShutdown else { return false }
        // enable replaces the metrics session, as in the upstream Cocoa API.
        // Snapshot SDK device/session defaults here on the initializing thread.
        let defaults = UniqueEvent.initialAttributes(AttributesProvider(breadcrumbs: breadcrumbs))
        var initial = defaults
        initial.merge(Self.strings(attributes)) { _, supplied in supplied }
        guard let urls = try? submissionURLs(settings: settings) else {
            BacktraceLogger.error("Unable to prepare summed metrics submission")
            BacktraceLogger.error("Unable to prepare unique metrics submission")
            return false
        }
        var configuration = BacktraceMetricsEngine.Configuration()
        configuration.maximumRecords = settings.maxEventsCount
        configuration.interval = TimeInterval(settings.timeInterval)
        configuration.retryBase = TimeInterval(settings.retryInterval)
        configuration.retryLimit = settings.retryLimit
        let now = Int64(Date().timeIntervalSince1970)
        guard
            let launch = BacktraceMetricRecord(
                kind: .summed, name: "Application Launches", timestamp: now, attributes: initial),
            let user = BacktraceMetricRecord(kind: .unique, name: "guid", timestamp: now, attributes: initial)
        else {
            return false
        }
        let maximumPayloadBytes = configuration.maximumBatchBytes + 64 * 1024
        let transport = BacktraceMetricsHTTP(configuration: httpConfiguration)
        let candidate = BacktraceMetricsEngine(configuration: configuration, senderQueue: senderQueue) {
            kind, records, completion in
            do {
                let data: Data
                let encoder = JSONEncoder()
                switch kind {
                case .summed:
                    data = try encoder.encode(SummedEventsPayload(events: records.map(Self.summed)))
                case .unique:
                    data = try encoder.encode(UniqueEventsPayload(events: records.map(Self.unique)))
                }
                guard data.count <= maximumPayloadBytes,
                    let url = urls[kind]
                else {
                    completion(.permanentFailure)
                    return {}
                }
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = data
                return transport.send(request, completion: completion)
            } catch {
                completion(.permanentFailure)
                return {}
            }
        }
        guard candidate.add(launch), candidate.add(user) else {
            candidate.shutdown()
            transport.shutdown()
            return false
        }
        lock.lock()
        guard !shutdownRequested else {
            lock.unlock()
            candidate.shutdown()
            transport.shutdown()
            return false
        }
        let previous = engine
        let previousHTTP = http
        engine = candidate
        http = transport
        sdkAttributes = defaults
        startupAttributes = initial
        lock.unlock()
        previous?.shutdown()
        previousHTTP?.shutdown()
        candidate.start()
        return true
    }

    @objc public func addUniqueEvent(name: String) { _ = admit(kind: .unique, name: name, scope: nil) }

    @objc public func addSummedEvent(name: String) { _ = admit(kind: .summed, name: name, scope: nil) }

    /// Registers a nonempty value from attributes[name].
    /// Each name and value pair is retained once for periodic delivery. False means no new record was accepted.
    @objc public func addUniqueEvent(name: String, attributes: Attributes) -> Bool {
        admit(kind: .unique, name: name, scope: attributes)
    }

    /// Queues one occurrence with a snapshot of the supplied attributes and SDK defaults.
    /// The return value indicates local admission. A retry can repeat a server-side event.
    @objc public func addSummedEvent(name: String, attributes: Attributes) -> Bool {
        admit(kind: .summed, name: name, scope: attributes)
    }

    /// Requests an asynchronous send while respecting endpoint retry delays.
    @objc public func requestSend() {
        lock.lock()
        let current = engine
        lock.unlock()
        current?.requestSend()
    }

    @objc public func clearSummedEvents() {
        lock.lock()
        let current = engine
        lock.unlock()
        current?.clearPendingSummedEvents()
    }

    @objc public func getSummedEvents() -> [Any] {
        lock.lock()
        defer { lock.unlock() }
        return engine?.snapshot().pendingSummed.map { Self.summed($0) as Any } ?? []
    }

    @objc public func getUniqueEvents() -> [Any] {
        lock.lock()
        defer { lock.unlock() }
        return engine?.snapshot().unique.map { Self.unique($0) as Any } ?? []
    }
    internal var isShutdown: Bool {
        lock.lock()
        defer { lock.unlock() }
        return shutdownRequested
    }

    @objc internal func shutdownForNativeBridge() {
        lock.lock()
        shutdownRequested = true
        let current = engine
        let transport = http
        engine = nil
        http = nil
        sdkAttributes.removeAll()
        startupAttributes.removeAll()
        lock.unlock()
        current?.shutdown()
        transport?.shutdown()
    }

    private func admit(kind: BacktraceMetricRecord.Kind, name: String, scope: Attributes?) -> Bool {
        lock.lock()
        guard !shutdownRequested, let current = engine else {
            lock.unlock()
            return false
        }
        // Removed application fields must not come back from the initial scope.
        var values = scope == nil ? startupAttributes : sdkAttributes
        lock.unlock()
        // A caller's description can reenter metrics, including count and shutdown.
        if let scope = scope { values.merge(Self.strings(scope)) { _, supplied in supplied } }
        guard
            let record = BacktraceMetricRecord(
                kind: kind, name: name,
                timestamp: Int64(Date().timeIntervalSince1970), attributes: values)
        else { return false }
        return current.add(record)
    }

    private static func strings(_ values: Attributes) -> [String: String] {
        values.mapValues { "\($0)" }
    }
    private static func summed(_ record: BacktraceMetricRecord) -> SummedEvent {
        SummedEvent(capturedName: record.name, timestamp: record.timestamp, attributes: record.attributes)
    }
    private static func unique(_ record: BacktraceMetricRecord) -> UniqueEvent {
        UniqueEvent(capturedName: record.name, timestamp: record.timestamp, attributes: record.attributes)
    }

    private func submissionURLs(settings: BacktraceMetricsSettings) throws -> [BacktraceMetricRecord.Kind: URL] {
        let base = settings.customSubmissionUrl.isEmpty ? defaultMetricsBaseUrlString : settings.customSubmissionUrl
        guard var parts = URLComponents(string: base), parts.scheme?.lowercased() == "https",
            parts.host?.isEmpty == false,
            parts.user == nil, parts.password == nil, parts.fragment == nil, parts.query == nil
        else {
            throw BacktraceUrlParsingError.invalidInput("invalid_metrics_endpoint")
        }
        let token = try api.credentials.getSubmissionToken()
        let universe = try api.credentials.getUniverseName()
        guard !token.isEmpty, !universe.isEmpty else {
            throw BacktraceUrlParsingError.invalidInput("invalid_metrics_credentials")
        }
        if !parts.path.hasSuffix("/") { parts.path += "/" }
        return try Dictionary(
            uniqueKeysWithValues: BacktraceMetricRecord.Kind.allCases.map { kind in
                var destination = parts
                destination.path += kind == .summed ? "summed-events/submit" : "unique-events/submit"
                destination.queryItems = [
                    URLQueryItem(name: "token", value: token), URLQueryItem(name: "universe", value: universe),
                ]
                guard let url = destination.url else {
                    throw BacktraceUrlParsingError.invalidInput("invalid_metrics_endpoint")
                }
                return (kind, url)
            })
    }
}
