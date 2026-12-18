import XCTest

import Nimble
import Quick
import CrashReporter
@testable import Backtrace

final class BacktraceClientTests: QuickSpec {

    // swiftlint:disable function_body_length
    override func spec() {

        describe("Backtrace client") {
            throwingContext("given default values") {
                guard let endpoint = URL(string: "https://wwww.backtrace.io") else { fail(); return }
                let token = "token"
                let credentials = BacktraceCredentials(endpoint: endpoint, token: token)

                it("has default database settings") {
                    let defaultDbSettings = BacktraceDatabaseSettings()
                    expect(defaultDbSettings.maxDatabaseSize).to(equal(0))
                    expect(defaultDbSettings.maxRecordCount).to(equal(0))
                    expect(defaultDbSettings.retryInterval).to(equal(5))
                    expect(defaultDbSettings.retryLimit).to(equal(3))
                    expect(defaultDbSettings.retryBehaviour.rawValue).to(equal(RetryBehaviour.interval.rawValue))
                    expect(defaultDbSettings.retryOrder.rawValue).to(equal(RetryOrder.queue.rawValue))
                    expect(defaultDbSettings.maxDatabaseSizeInBytes).to(equal(0))
                }

                it("has default configuration") {
                    let dbSettings = BacktraceDatabaseSettings()
                    let reportsPerMin = 3
                    let configuration = BacktraceClientConfiguration(credentials: credentials, dbSettings: dbSettings,
                                                                     reportsPerMin: reportsPerMin,
                                                                     oomMode: .none)
                    expect(configuration.credentials).to(be(credentials))
                    expect(configuration.reportsPerMin).to(equal(reportsPerMin))
                    expect(configuration.dbSettings).to(be(dbSettings))
                    expect(configuration.loggingDestinations).to(beNil())
                    expect(configuration.delegate).to(beNil())
                }

                throwingIt("can create an inactive BacktraceClient without installing a crash handler") {
                    let configuration = BacktraceClientConfiguration(credentials: credentials)
                    let api = BacktraceApi(credentials: credentials,
                                           reportsPerMin: configuration.reportsPerMin)
                    let crashReporter = BacktraceCrashReporter()
                    let reporter = try BacktraceReporter(reporter: crashReporter,
                                                         api: api,
                                                         dbSettings: configuration.dbSettings,
                                                         oomMode: configuration.oomMode)

                    let client = try BacktraceClient(configuration: configuration,
                                                     debugger: AttachedDebuggerCheckerMock.self,
                                                     reporter: reporter,
                                                     dispatcher: Dispatcher(),
                                                     api: api)

                    expect(client.configuration).to(beIdenticalTo(configuration))
                    expect(crashReporter.handlerInstallationAttempted).to(beFalse())
                    client.shutdownForNativeBridge()
                }

                it("installs the configured delegate before startup repository replay") {
                    let session = URLSessionMock()
                    session.response = MockOkResponse()
                    let api = BacktraceApi(credentials: credentials, session: session, reportsPerMin: 30)
                    let dbSettings = BacktraceDatabaseSettings()
                    dbSettings.retryBehaviour = .interval
                    dbSettings.retryInterval = 3_600
                    let pendingReport = try BacktraceCrashReporter().generateLiveReport(attributes: [:])
                    let crashReporting = StartupCrashReportingMock(report: pendingReport)
                    let reporter = try BacktraceReporter(reporter: crashReporting,
                                                         api: api,
                                                         dbSettings: dbSettings,
                                                         oomMode: .none,
                                                         networkAvailabilityCheck: { true })
                    try reporter.repository.clear()
                    try reporter.repository.save(pendingReport)
                    let startupDelegate = BacktraceClientDelegateSpy()
                    let configuration = BacktraceClientConfiguration(credentials: credentials,
                                                                     dbSettings: dbSettings,
                                                                     oomMode: .none)
                    configuration.delegate = startupDelegate

                    let client = try BacktraceClient(configuration: configuration,
                                                     debugger: DetachedDebuggerCheckerMock.self,
                                                     reporter: reporter,
                                                     dispatcher: Dispatcher(),
                                                     api: api)

                    // Drain the exact serial queue used by startup replay instead of relying on
                    // a wall-clock timeout for a background-QoS queue on constrained simulators.
                    reporter.watcher.queue.sync {}

                    expect(startupDelegate.calledWillSend).to(beTrue())
                    expect(startupDelegate.calledWillSendRequest).to(beTrue())
                    expect(startupDelegate.calledServerDidRespond).to(beTrue())
                    expect(session.requestCount).to(equal(1))
                    expect(try reporter.repository.countResources()).to(equal(0))
                    expect(crashReporting.enableCalls).to(equal(1))
                    client.shutdownForNativeBridge()
                }

                it("preserves an injected API delegate when configuration delegate is nil") {
                    let api = BacktraceApi(credentials: credentials, reportsPerMin: 30)
                    let injectedDelegate = BacktraceClientDelegateSpy()
                    api.delegate = injectedDelegate
                    let reporter = try BacktraceReporter(reporter: BacktraceCrashReporter(),
                                                         api: api,
                                                         dbSettings: BacktraceDatabaseSettings(),
                                                         oomMode: .none)
                    let client = try BacktraceClient(configuration: BacktraceClientConfiguration(
                                                        credentials: credentials),
                                                     debugger: AttachedDebuggerCheckerMock.self,
                                                     reporter: reporter,
                                                     dispatcher: Dispatcher(),
                                                     api: api)

                    expect(api.delegate).to(beIdenticalTo(injectedDelegate))
                    client.shutdownForNativeBridge()
                }

                it("idempotently forwards native bridge shutdown to Cocoa background activity") {
                    let api = BacktraceApi(credentials: credentials, reportsPerMin: 30)
                    let reporter = try BacktraceReporter(reporter: BacktraceCrashReporter(),
                                                         api: api,
                                                         dbSettings: BacktraceDatabaseSettings(),
                                                         oomMode: .full)
                    let dispatcher = ShutdownDispatchingSpy()
                    let client = try BacktraceClient(configuration: BacktraceClientConfiguration(
                                                        credentials: credentials),
                                                     debugger: AttachedDebuggerCheckerMock.self,
                                                     reporter: reporter,
                                                     dispatcher: dispatcher,
                                                     api: api)
#if os(iOS) || os(OSX) || targetEnvironment(macCatalyst)
                    client.enableBreadcrumbs()
#endif

                    client.shutdownForNativeBridge()
                    client.shutdownForNativeBridge()

                    expect(client.isShutdown).to(beTrue())
                    expect(reporter.isShutdown).to(beTrue())
                    expect(api.isShutdown).to(beTrue())
                    expect(client.metrics.isShutdown).to(beTrue())
#if os(iOS) || os(OSX) || targetEnvironment(macCatalyst)
                    expect(client.breadcrumbs.isShutdown).to(beTrue())
                    expect(client.breadcrumbs.isBreadcrumbsEnabled).to(beFalse())
#endif
                    expect(dispatcher.shutdownCalls).to(equal(1))
                }

                it("waits for an in-progress concurrent native shutdown to finish") {
                    let api = BacktraceApi(credentials: credentials, reportsPerMin: 30)
                    let reporter = try BacktraceReporter(reporter: BacktraceCrashReporter(),
                                                         api: api,
                                                         dbSettings: BacktraceDatabaseSettings(),
                                                         oomMode: .none)
                    let dispatcher = BlockingShutdownDispatchingSpy()
                    let client = try BacktraceClient(configuration: BacktraceClientConfiguration(
                                                        credentials: credentials),
                                                     debugger: AttachedDebuggerCheckerMock.self,
                                                     reporter: reporter,
                                                     dispatcher: dispatcher,
                                                     api: api)
                    let firstReturned = DispatchSemaphore(value: 0)
                    let secondReturned = DispatchSemaphore(value: 0)

                    DispatchQueue.global().async {
                        client.shutdownForNativeBridge()
                        firstReturned.signal()
                    }
                    expect(dispatcher.entered.wait(timeout: .now() + .seconds(2))).to(equal(.success))
                    DispatchQueue.global().async {
                        client.shutdownForNativeBridge()
                        secondReturned.signal()
                    }

                    expect(secondReturned.wait(timeout: .now() + .milliseconds(100))).to(equal(.timedOut))
                    dispatcher.release.signal()
                    expect(firstReturned.wait(timeout: .now() + .seconds(2))).to(equal(.success))
                    expect(secondReturned.wait(timeout: .now() + .seconds(2))).to(equal(.success))
                    expect(client.isShutdown).to(beTrue())
                    expect(reporter.isShutdown).to(beTrue())
                }

                it("returns promptly, persists an in-flight cancellation, and completes exactly once") {
                    let session = HangingURLSession()
                    let api = BacktraceApi(credentials: credentials, session: session, reportsPerMin: 30)
                    let reporter = try BacktraceReporter(reporter: BacktraceCrashReporter(),
                                                         api: api,
                                                         dbSettings: BacktraceDatabaseSettings(),
                                                         oomMode: .none)
                    try reporter.repository.clear()
                    let storeDirectoryUrl = reporter.repository.url.deletingLastPathComponent()
                    var verificationRepository: PersistentRepository<BacktraceReport>?
                    defer {
                        try? verificationRepository?.clear()
                        verificationRepository?.shutdownForNativeBridge()
                        verificationRepository = nil
                    }
                    let dispatcher = UserInitiatedTestDispatcher()
                    DynamicDebuggerCheckerMock.setAttached(true)
                    defer { DynamicDebuggerCheckerMock.setAttached(true) }
                    let client = try BacktraceClient(configuration: BacktraceClientConfiguration(
                                                        credentials: credentials),
                                                     debugger: DynamicDebuggerCheckerMock.self,
                                                     reporter: reporter,
                                                     dispatcher: dispatcher,
                                                     api: api)
                    DynamicDebuggerCheckerMock.setAttached(false)
                    let completionLock = NSLock()
                    var completionResults = [BacktraceResult]()
                    client.send(message: "stalled report") { result in
                        completionLock.lock()
                        completionResults.append(result)
                        completionLock.unlock()
                    }

                    expect(session.started.wait(timeout: .now() + .seconds(2))).to(equal(.success))
                    let shutdownReturned = DispatchSemaphore(value: 0)
                    DispatchQueue.global().async {
                        client.shutdownForNativeBridge()
                        shutdownReturned.signal()
                    }
                    expect(shutdownReturned.wait(timeout: .now() + .seconds(2))).to(equal(.success))

                    expect(session.cancelled.wait(timeout: .now() + .seconds(2))).to(equal(.success))
                    // Shutdown returns before the cancelled submission finishes persisting.
                    // Both the send and its fallback completion run on this dispatcher.
                    // Drain them before counting callbacks or reopening the store.
                    guard dispatcher.waitUntilFinished(timeout: .now() + .seconds(15)) == .success else {
                        fail("Cancelled submission did not finish")
                        return
                    }
                    completionLock.lock()
                    let results = completionResults
                    completionLock.unlock()
                    expect(results.count).to(equal(1))
                    expect(results.first?.backtraceStatus).to(equal(.unknownError))
                    // Native shutdown detaches the retained reporter's Core Data store after
                    // admitted cancellation persistence finishes. Reopen the same durable store
                    // to verify the report instead of querying the closed repository instance.
                    verificationRepository = try PersistentRepository<BacktraceReport>(
                        settings: BacktraceDatabaseSettings(),
                        startupReconciliation: { _ in },
                        storeDirectoryUrl: storeDirectoryUrl
                    )
                    expect(try verificationRepository?.countResources()).to(equal(1))
                }

                it("modifies the default values") {
                    let customDbSettings = BacktraceDatabaseSettings()
                    let maxRecordCount = 10
                    let maxDatabaseSize = 10
                    let retryInterval = 10
                    let retryBehaviour = RetryBehaviour.interval
                    let retryOrder = RetryOrder.stack
                    let retryLimit = 10

                    customDbSettings.maxRecordCount = maxRecordCount
                    customDbSettings.maxDatabaseSize = maxDatabaseSize
                    customDbSettings.retryInterval = retryInterval
                    customDbSettings.retryBehaviour = retryBehaviour
                    customDbSettings.retryOrder = retryOrder
                    customDbSettings.retryLimit = retryLimit

                    expect(customDbSettings.maxDatabaseSize).to(equal(maxDatabaseSize))
                    expect(customDbSettings.maxRecordCount).to(equal(maxRecordCount))
                    expect(customDbSettings.retryInterval).to(equal(retryInterval))
                    expect(customDbSettings.retryLimit).to(equal(retryLimit))
                    expect(customDbSettings.retryBehaviour.rawValue).to(equal(retryBehaviour.rawValue))
                    expect(customDbSettings.retryOrder.rawValue).to(equal(retryOrder.rawValue))
                    expect(customDbSettings.maxDatabaseSizeInBytes).to(equal(1024 * 1024 * maxDatabaseSize))
                }
            }
        }
    }
    // swiftlint:enable function_body_length
}

private enum DynamicDebuggerCheckerMock: DebuggerChecking {
    private static let lock = NSLock()
    private static var attached = true

    static func setAttached(_ value: Bool) {
        lock.lock()
        attached = value
        lock.unlock()
    }

    static func isAttached() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return attached
    }
}

private final class StartupCrashReportingMock: CrashReporting {
    private let report: BacktraceReport
    private(set) var enableCalls = 0

    init(report: BacktraceReport) {
        self.report = report
    }

    func generateLiveReport(exception: NSException?,
                            attributes: Attributes,
                            attachmentPaths: [String]) throws -> BacktraceReport {
        return report
    }

    func pendingCrashReport(storage: BacktraceStorage?) throws -> BacktraceReport { return report }
    func purgePendingCrashReport(storage: BacktraceStorage?) throws {}
    func hasPendingCrashes() -> Bool { return false }
    func enableCrashReporting() throws { enableCalls += 1 }
    func publishScope(attributes: Attributes, attachments: Attachments) {}
}

private final class ShutdownDispatchingSpy: Dispatching {
    private(set) var shutdownCalls = 0

    func dispatch(_ block: @escaping () -> Void, completion: @escaping () -> Void) {
        block()
        completion()
    }

    func shutdown() {
        shutdownCalls += 1
    }
}

/// Runs the in-flight cancellation fixture independently from the SDK's intentionally
/// background-priority dispatcher, which can be deferred by constrained simulators.
private final class UserInitiatedTestDispatcher: Dispatching {
    private let queue = DispatchQueue(label: "backtrace.client.in-flight-cancellation.tests",
                                      qos: .userInitiated)
    private let dispatched = DispatchGroup()

    func waitUntilFinished(timeout: DispatchTime) -> DispatchTimeoutResult {
        dispatched.wait(timeout: timeout)
    }

    func dispatch(_ block: @escaping () -> Void, completion: @escaping () -> Void) {
        queue.async(group: dispatched) {
            block()
            completion()
        }
    }

    func shutdown() {}
}

private final class BlockingShutdownDispatchingSpy: Dispatching {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)

    func dispatch(_ block: @escaping () -> Void, completion: @escaping () -> Void) {
        block()
        completion()
    }

    func shutdown() {
        entered.signal()
        release.wait()
    }
}
