import Foundation

private final class BacktraceCompletionGate {
    private let lock = NSLock()
    private var completion: ((BacktraceResult) -> Void)?

    init(_ completion: @escaping (BacktraceResult) -> Void) {
        self.completion = completion
    }

    func callAsFunction(_ result: BacktraceResult) {
        lock.lock()
        let callback = completion
        completion = nil
        lock.unlock()
        callback?(result)
    }
}

/// Provides the default implementation of `BacktraceClientProtocol` protocol.
@objc open class BacktraceClient: NSObject {

    /// Shared instance of BacktraceClient class. Should be created before sending any reports.
    @objc public static var shared: BacktraceClientProtocol?

    /// `BacktraceClient`'s configuration. Allows to configure `BacktraceClient` in a custom way.
    @objc public let configuration: BacktraceClientConfiguration

    /// Error-free metrics class instance
    @objc private let metricsInstance: BacktraceMetrics

#if os(iOS) || os(OSX) || targetEnvironment(macCatalyst)
    /// Breadcrumbs class instance
    @objc private let breadcrumbsInstance: BacktraceBreadcrumbs
#endif

    private let reporter: BacktraceReporter
    private let dispatcher: Dispatching
    private let reportingPolicy: ReportingPolicy
    private enum LifecycleState {
        case active
        case shuttingDown
        case shutDown
    }
    private let lifecycleCondition = NSCondition()
    private var lifecycleState = LifecycleState.active
    private let shutdownThreadKey = "io.backtrace.client.shutdown.\(UUID().uuidString)"

    /// Initialize `BacktraceClient` with credentials. To learn more about credentials, see
    /// https://help.backtrace.io/troubleshooting/what-is-a-submission-url
    /// and https://help.backtrace.io/troubleshooting/what-is-a-submission-token .
    ///
    /// - Parameter credentials: Credentials to register in Backtrace services.
    /// - Parameter crashReporter: Instance of the crash reporter to inject.
    /// - Throws: throws an error in case of failure.
    @objc public convenience init(credentials: BacktraceCredentials,
                                  crashReporter: BacktraceCrashReporter = BacktraceCrashReporter()) throws {
        try self.init(configuration: BacktraceClientConfiguration(credentials: credentials), crashReporter: crashReporter)
    }

    /// Initialize `BacktraceClient` with credentials. To learn more about credentials, see
    /// https://help.backtrace.io/troubleshooting/what-is-a-submission-url
    /// and https://help.backtrace.io/troubleshooting/what-is-a-submission-token .
    ///
    /// - Parameter credentials: Credentials to register in Backtrace services.
    /// - Throws: throws an error in case of failure.
    @objc public convenience init(credentials: BacktraceCredentials) throws {
        try self.init(configuration: BacktraceClientConfiguration(credentials: credentials),
                      crashReporter: BacktraceCrashReporter())
    }

    /// Initialize `BacktraceClient` with `BacktraceClientConfiguration` instance. Allows to configure `BacktraceClient`
    /// in a custom way.
    ///
    /// - Parameter configuration: `BacktraceClient`s configuration.
    /// - Throws: throws an error in case of failure.
    @objc public convenience init(configuration: BacktraceClientConfiguration) throws {
        try self.init(configuration: configuration, suppliedReporter: nil)
    }

    /// Initialize `BacktraceClient` with `BacktraceClientConfiguration` instance. Allows to configure `BacktraceClient`
    /// in a custom way.
    ///
    /// - Parameter configuration: `BacktraceClient`s configuration.
    /// - Parameter crashReporter: Instance of the crash reporter to inject.
    /// - Throws: throws an error in case of failure.
    @objc public convenience init(configuration: BacktraceClientConfiguration, crashReporter: BacktraceCrashReporter) throws {
        try self.init(configuration: configuration, suppliedReporter: crashReporter)
    }

    convenience init(configuration: BacktraceClientConfiguration, suppliedReporter: BacktraceCrashReporter?,
                     debugger: DebuggerChecking.Type = DebuggerChecker.self) throws {
        if let loggingDestinations = configuration.loggingDestinations {
            BacktraceLogger.setDestinations(loggingDestinations)
        }
        let storage = try configuration.storageDirectory.map { try BacktraceStorage(root: $0) }
        let crashReporter = try BacktraceCrashReporter.resolve(suppliedReporter, storage: storage)
        let api = BacktraceApi(credentials: configuration.credentials,
                               reportsPerMin: configuration.reportsPerMin)
        let reporter = try BacktraceReporter(reporter: crashReporter, api: api,
                                             dbSettings: configuration.dbSettings, oomMode: configuration.oomMode,
                                             storage: storage)

        try self.init(configuration: configuration, debugger: debugger, reporter: reporter,
                      dispatcher: Dispatcher(), api: api)
    }

    init(configuration: BacktraceClientConfiguration, debugger: DebuggerChecking.Type = DebuggerChecker.self,
         reporter: BacktraceReporter, dispatcher: Dispatching = Dispatcher(),
         api: BacktraceApi) throws {

        self.dispatcher = dispatcher
        self.reporter = reporter
        self.configuration = configuration
        self.reportingPolicy = ReportingPolicy(configuration: configuration, debuggerChecker: debugger)
        let breadcrumbs = reporter.attributesProvider.breadcrumbs
        self.metricsInstance = BacktraceMetrics(api: api, breadcrumbs: breadcrumbs)
#if os(iOS) || os(OSX) || targetEnvironment(macCatalyst)
        self.breadcrumbsInstance = BacktraceBreadcrumbs(directory: reporter.storage?.breadcrumbs, info: breadcrumbs)
#endif

        super.init()
        if let delegate = configuration.delegate {
            api.delegate = delegate
            reporter.delegate = delegate
        }
#if os(iOS) || os(OSX) || targetEnvironment(macCatalyst)
        breadcrumbsInstance.scopeDidChange = { [weak reporter] in reporter?.refreshCrashSnapshot() }
#endif
        try startCrashReporter()
    }

    internal var isShutdown: Bool {
        lifecycleCondition.lock()
        defer { lifecycleCondition.unlock() }
        return lifecycleState != .active
    }

    /// Stops non-fatal SDK work while preserving the process-wide native crash handler.
    /// Intended for native wrappers whose underlying crash reporter cannot be uninstalled.
    @objc internal func shutdownForNativeBridge() {
        lifecycleCondition.lock()
        switch lifecycleState {
        case .active:
            lifecycleState = .shuttingDown
            lifecycleCondition.unlock()
        case .shuttingDown:
            if Thread.current.threadDictionary[shutdownThreadKey] != nil {
                lifecycleCondition.unlock()
                return
            }
            while lifecycleState == .shuttingDown {
                lifecycleCondition.wait()
            }
            lifecycleCondition.unlock()
            return
        case .shutDown:
            lifecycleCondition.unlock()
            return
        }

        Thread.current.threadDictionary[shutdownThreadKey] = true
        defer {
            Thread.current.threadDictionary.removeObject(forKey: shutdownThreadKey)
            lifecycleCondition.lock()
            lifecycleState = .shutDown
            lifecycleCondition.broadcast()
            lifecycleCondition.unlock()
        }

        dispatcher.shutdown()
        metricsInstance.shutdownForNativeBridge()
#if os(iOS) || os(OSX) || targetEnvironment(macCatalyst)
        breadcrumbsInstance.shutdownForNativeBridge()
#endif
        reporter.shutdown()
    }
}

// MARK: - BacktraceClientProviding
extension BacktraceClient: BacktraceClientCustomizing {

    /// The object that acts as the delegate object of the `BacktraceClient`.
    @objc public var delegate: BacktraceClientDelegate? {
        get {
            return reporter.delegate
        } set {
            reporter.delegate = newValue
        }
    }

    /// Additional attributes which are automatically added to each report.
    @objc public var attributes: Attributes {
        get {
            return reporter.attributes
        } set {
            reporter.attributes = newValue
        }
    }

    /// Additional file attachments which are automatically added to each report.
    @objc public var attachments: Attachments {
        get {
            return reporter.attachments
        } set {
            reporter.attachments = newValue
        }
    }
}

// MARK: - BacktraceReporting
extension BacktraceClient: BacktraceReporting {

    @objc public func send(error: Error,
                           attachmentPaths: [String] = [],
                           completion: @escaping ((BacktraceResult) -> Void)) {
        reportCrash(faultMessage: error.localizedDescription, attachmentPaths: attachmentPaths, completion: completion)
    }

    @objc public func send(message: String,
                           attachmentPaths: [String] = [],
                           completion: @escaping ((BacktraceResult) -> Void)) {
        reportCrash(faultMessage: message, attachmentPaths: attachmentPaths, completion: completion)
    }

    @objc public func send(exception: NSException?,
                           attachmentPaths: [String] = [],
                           completion: @escaping ((_ result: BacktraceResult) -> Void)) {
        reportCrash(faultMessage: exception?.name.rawValue ?? "Unknown exception", exception: exception,
                    attachmentPaths: attachmentPaths, completion: completion)
    }

    @objc public func send(attachmentPaths: [String] = [],
                           completion: @escaping ((_ result: BacktraceResult) -> Void)) {
        reportCrash(attachmentPaths: attachmentPaths, completion: completion)
    }

    private func reportCrash(faultMessage: String? = nil, exception: NSException? = nil, attachmentPaths: [String] = [],
                             completion: @escaping ((_ result: BacktraceResult) -> Void)) {
        let completionGate = BacktraceCompletionGate(completion)
        guard !isShutdown else {
            completionGate(BacktraceResult(.unknownError))
            return
        }
        guard reportingPolicy.allowsReporting else {
            completionGate(BacktraceResult(.debuggerAttached))
            return
        }

        guard let resource = try? reporter.generate(exception: exception,
                                                    attachmentPaths: attachmentPaths,
                                                    faultMessage: faultMessage) else {
            completionGate(BacktraceResult(.unknownError))
            return
        }

        if let filter = configuration.prepareHandledAttributes {
            guard let attributes = filter(resource.attributes),
                  PropertyListSerialization.propertyList(attributes, isValidFor: .binary),
                  let data = try? PropertyListSerialization.data(fromPropertyList: attributes, format: .binary, options: 0),
                  let copy = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? Attributes else {
                completionGate(BacktraceResult(.filtered))
                return
            }
            resource.attributes = copy
            resource.hasPreparedAttributes = true
        }
        dispatcher.dispatch({ [weak self] in
            guard let self = self else {
                completionGate(BacktraceResult(.unknownError, report: resource))
                return
            }
            guard !self.isShutdown else {
                completionGate(BacktraceResult(.unknownError, report: resource))
                return
            }
            let result = self.reporter.send(resource: resource)
            completionGate(result)
        }, completion: { [weak self] in
            // OperationQueue invokes its completion block for operations cancelled before they start.
            // The once-only gate therefore also supplies cancellation completion without duplicating a result from an operation that did run.
            completionGate(BacktraceResult(.unknownError, report: resource))
            if let self = self, !self.isShutdown {
                BacktraceLogger.debug("Finished sending an error report.")
            }
        })
    }

    func startCrashReporter() throws {
        guard reportingPolicy.allowsReporting else {
            return
        }

        // A pending PLCrashReporter payload must be durably handed to the retry repository before the current session enables capture. Enabling first can overwrite the only copy of the old report.
        try reporter.handlePendingCrashes()
        try reporter.enableCrashReporter()
        BacktraceLogger.debug("Started error reporter.")

        if self.configuration.oomMode != .none {
            dispatcher.dispatch({ [weak self] in
                guard let self = self, !self.isShutdown else { return }
                self.reporter.enableOomWatcher()
                }, completion: { [weak self] in
                    guard let self = self, !self.isShutdown else { return }
                    BacktraceLogger.debug("Started OOM Watcher.")
            })
        }
    }
}

// MARK: - BacktraceLogging
extension BacktraceClient: BacktraceLogging {

    /// A collection of logging destinations.
    public var loggingDestinations: Set<BacktraceBaseDestination> {
        get {
            return BacktraceLogger.destinations
        }
        set {
            BacktraceLogger.setDestinations(newValue)
        }
    }
}

// MARK: - BacktraceMetricsProtocol
extension BacktraceClient: BacktraceMetricsProtocol {
    /// Error-free metrics class instance
    @objc public var metrics: BacktraceMetrics {
        return self.metricsInstance
    }
}

// MARK: - BacktraceBreadcrumbProtocol
#if os(iOS) || os(OSX) || targetEnvironment(macCatalyst)
extension BacktraceClient: BacktraceBreadcrumbProtocol {
    @objc public var breadcrumbs: BacktraceBreadcrumbs {
        return self.breadcrumbsInstance
    }

    @objc public func enableBreadcrumbs() {
        breadcrumbsInstance.enableBreadcrumbs()
    }

    @objc public func enableBreadcrumbs(_ breadcrumbSettings: BacktraceBreadcrumbSettings) {
        breadcrumbsInstance.enableBreadcrumbs(breadcrumbSettings)
    }

    @objc public func addBreadcrumb(_ message: String,
                                    attributes: [String: String],
                                    type: BacktraceBreadcrumbType,
                                    level: BacktraceBreadcrumbLevel) -> Bool {
        return breadcrumbsInstance.addBreadcrumb(message, attributes: attributes, type: type, level: level)
    }

    @objc public func addBreadcrumb(_ message: String) -> Bool {
        return breadcrumbsInstance.addBreadcrumb(message)
    }

    @objc public func addBreadcrumb(_ message: String, attributes: [String: String]) -> Bool {
        return breadcrumbsInstance.addBreadcrumb(message, attributes: attributes)
    }

    @objc public func addBreadcrumb(_ message: String, type: BacktraceBreadcrumbType, level: BacktraceBreadcrumbLevel) -> Bool {
        return breadcrumbsInstance.addBreadcrumb(message, type: type, level: level)
    }

    @objc public func addBreadcrumb(_ message: String, level: BacktraceBreadcrumbLevel) -> Bool {
        return breadcrumbsInstance.addBreadcrumb(message, level: level)
    }

    @objc public func addBreadcrumb(_ message: String, type: BacktraceBreadcrumbType) -> Bool {
        return breadcrumbsInstance.addBreadcrumb(message, type: type)
    }

    @objc public func clearBreadcrumbs() -> Bool {
        return breadcrumbsInstance.clear()
    }
}
#endif
