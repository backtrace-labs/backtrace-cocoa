// swiftlint:disable force_try function_body_length

import XCTest
import Nimble
import Quick

@testable import Backtrace

extension BacktraceOomWatcher {
    /// BacktraceOomWatcher now performs all work asynchronously on its dedicated serial queue.
    /// The original unit‑tests assume that the start(), handleLowMemoryWarning() and appChangedState(_:) invocations finish synchronously, so their assertions run before the queue has persisted state or updated the static attributes/attachments.
    /// **test‑only**
    /// Blocks until all queued tasks have completed.
    func flushQueue() {
        queue.sync(flags: .barrier) { }
    }
}

class BacktraceOomWatcherTests: QuickSpec {

    override class func spec() {
        describe("BacktraceOomWatcher") {
            var oomWatcher: BacktraceOomWatcher?
            let urlSession = URLSessionMock()
            let credentials =
                BacktraceCredentials(endpoint: URL(string: "https://yourteam.backtrace.io")!, token: "")
            let backtraceApi = BacktraceApi(credentials: credentials, session: urlSession, reportsPerMin: 30)
            let crashReporter = BacktraceCrashReporter()
            let repository = try! PersistentRepository<BacktraceReport>(settings: BacktraceDatabaseSettings())
            let newFile = URL(fileURLWithPath: "newfile")

            throwingBeforeEach {
                let attributesProvider = AttributesProvider()

                try "".write(to: newFile, atomically: true, encoding: .utf8)
                attributesProvider.attachments.append(newFile)

                oomWatcher = BacktraceOomWatcher(repository: repository,
                                                 crashReporter: crashReporter,
                                                 attributes: attributesProvider,
                                                 backtraceApi: backtraceApi,
                                                 oomMode: .full)
                try repository.clear()
                BacktraceOomWatcher.clean()

                urlSession.response = MockConnectionErrorResponse()
            }

            context("when enabled") {
                it("it saves the state with properties set") {
                    oomWatcher?.start()
                    oomWatcher?.flushQueue()
                    let savedState = oomWatcher?._loadPreviousState()

                    expect { savedState?.state }.to(equal(BacktraceOomWatcher.ApplicationState.active))
                    expect { savedState?.appVersion }.to(equal(BacktraceOomWatcher.appVersion()))
                    expect { savedState?.osVersion }.to(equal(ProcessInfo.processInfo.operatingSystemVersionString))
                    expect { savedState?.debugger }.to(equal(DebuggerChecker.isAttached()))
                    expect { savedState?.memoryWarningReceived }.to(beFalse())
                    expect { BacktraceOomWatcher.reportAttributes }.to(beNil())
                    expect { BacktraceOomWatcher.reportAttachments }.to(beNil())
                }
                it("application state change results in updated state file") {

                    oomWatcher?.start()
                    oomWatcher?.appChangedState(BacktraceOomWatcher.ApplicationState.background)
                    oomWatcher?.flushQueue()
                    let savedState = oomWatcher?._loadPreviousState()

                    expect { savedState?.state }.to(equal(BacktraceOomWatcher.ApplicationState.background))
                }
                it("low memory warning results in updated state file with resource and attributes") {
                    oomWatcher?.start()
                    oomWatcher?.handleLowMemoryWarning()
                    oomWatcher?.flushQueue()
                    let savedState = oomWatcher?._loadPreviousState()

                    expect { savedState?.memoryWarningReceived }.to(beTrue())
                    expect { BacktraceOomWatcher.reportAttributes }.toNot(beNil())
                    expect { BacktraceOomWatcher.reportAttachments?.first?.path }.to(contain("newfile"))
                }
                it("calling handleLowMemory again within quiet times is noop") {

                    // Modify the quiet time so we can check if it re-saved the state after the quiet time expires
                    oomWatcher?.quietTimeInMillis = 500
                    oomWatcher?.attributesProvider.attachments.removeAll()

                    oomWatcher?.start()
                    oomWatcher?.handleLowMemoryWarning()
                    oomWatcher?.flushQueue()

                    let shouldNotBeAddedFile = URL(fileURLWithPath: "should-not-be-added")
                    try "".write(to: shouldNotBeAddedFile, atomically: true, encoding: .utf8)

                    oomWatcher?.attributesProvider.attachments.append(shouldNotBeAddedFile)
                    oomWatcher?.attributesProvider.attributes["should-not"] = "be-added"

                    // All these should be NOOPs
                    oomWatcher?.handleLowMemoryWarning()
                    oomWatcher?.handleLowMemoryWarning()
                    oomWatcher?.handleLowMemoryWarning()
                    oomWatcher?.handleLowMemoryWarning()
                    
                    oomWatcher?.flushQueue()

                    expect { BacktraceOomWatcher.reportAttachments }.to(beEmpty())
                    expect { BacktraceOomWatcher.reportAttributes?["should-not"] }.to(beNil())

                    // after sleeping for the quietTime interval, it should add new attachments and attributes
                    Thread.sleep(forTimeInterval: 0.5)

                    oomWatcher?.attributesProvider.attachments.removeAll()

                    let shouldBeAddedFile = URL(fileURLWithPath: "should-be-added")
                    try "".write(to: shouldBeAddedFile, atomically: true, encoding: .utf8)
                    oomWatcher?.attributesProvider.attachments.append(shouldBeAddedFile)
                    oomWatcher?.attributesProvider.attributes["should"] = "be-added"

                    oomWatcher?.handleLowMemoryWarning()
                    oomWatcher?.flushQueue()
                    expect { BacktraceOomWatcher.reportAttachments?.first?.path }.to(contain("should-be-added"))
                    expect { BacktraceOomWatcher.reportAttributes?["should"] }.toNot(beNil())
                }

                it("stops queued submission and future state work idempotently") {
                    urlSession.resetRequestCount()
                    oomWatcher?.start()
                    oomWatcher?.handleLowMemoryWarning()

                    oomWatcher?.shutdown()
                    oomWatcher?.shutdown()
                    oomWatcher?.start()
                    oomWatcher?.appChangedState(.background)
                    oomWatcher?.handleLowMemoryWarning()
                    oomWatcher?.flushQueue()

                    expect(oomWatcher?.isShutdown).to(beTrue())
                    expect(oomWatcher?._sendPendingOomReports()).to(beFalse())
                    expect(FileManager.default.fileExists(atPath: BacktraceOomWatcher.oomFileURL!.path))
                        .to(beFalse())
                    expect(BacktraceOomWatcher.reportAttributes).to(beNil())
                    expect(BacktraceOomWatcher.reportAttachments).to(beNil())
                    expect(urlSession.requestCount).to(equal(0))
                }

                it("preserves a previous-session OOM marker when shutdown wins startup replay") {
                    var previousState = BacktraceOomWatcher.ApplicationInfo()
                    previousState.debugger = false
                    previousState.memoryWarningReceived = true
                    previousState.sessionIdentifier = "previous-session"
                    let markerData = try PropertyListEncoder().encode(previousState)
                    try markerData.write(to: BacktraceOomWatcher.oomFileURL!, options: .atomic)
                    BacktraceOomWatcher.reportAttributes = ["previous": "pending"]

                    oomWatcher?.shutdown()
                    oomWatcher?.start()
                    oomWatcher?.flushQueue()

                    let retainedState = oomWatcher?._loadPreviousState()
                    expect(retainedState?.sessionIdentifier).to(equal("previous-session"))
                    expect(retainedState?.memoryWarningReceived).to(beTrue())
                    expect(BacktraceOomWatcher.reportAttributes?["previous"] as? String)
                        .to(equal("pending"))
                    expect(urlSession.requestCount).to(equal(0))
                }

                it("preserves a legacy previous-session marker without an owner identifier") {
                    var legacyState = BacktraceOomWatcher.ApplicationInfo()
                    legacyState.memoryWarningReceived = true
                    legacyState.sessionIdentifier = nil
                    let markerData = try PropertyListEncoder().encode(legacyState)
                    try markerData.write(to: BacktraceOomWatcher.oomFileURL!, options: .atomic)

                    oomWatcher?.shutdown()

                    let retainedState = oomWatcher?._loadPreviousState()
                    expect(retainedState?.sessionIdentifier).to(beNil())
                    expect(retainedState?.memoryWarningReceived).to(beTrue())
                    expect(FileManager.default.fileExists(atPath: BacktraceOomWatcher.oomFileURL!.path))
                        .to(beTrue())
                }

                it("cancels in-flight OOM transport and durably hands the report to retry storage") {
                    oomWatcher?.state.debugger = false
                    oomWatcher?.start()
                    oomWatcher?.handleLowMemoryWarning()
                    oomWatcher?.flushQueue()

                    let session = HangingURLSession()
                    let hangingApi = BacktraceApi(credentials: credentials,
                                                  session: session,
                                                  reportsPerMin: 30)
                    let report = try crashReporter.generateLiveReport(attributes: [:])
                    let pendingWatcher = BacktraceOomWatcher(repository: repository,
                                                             crashReporter: OomCrashReportingStub(report: report),
                                                             attributes: AttributesProvider(),
                                                             backtraceApi: hangingApi,
                                                             oomMode: .full)
                    let sendFinished = XCTestExpectation(description: "Pending OOM submission finished")
                    pendingWatcher.queue.async {
                        _ = pendingWatcher._sendPendingOomReports()
                        sendFinished.fulfill()
                    }

                    expect { session.startedCount }.toEventually(equal(1), timeout: .seconds(2))
                    let shutdownReturned = XCTestExpectation(description: "Shutdown returned")
                    DispatchQueue.global().async {
                        pendingWatcher.prepareForShutdown()
                        pendingWatcher.submissionCoordinator.prepareForShutdown()
                        hangingApi.shutdown()
                        pendingWatcher.finishShutdown()
                        pendingWatcher.submissionCoordinator.finishShutdown(whenQuiesced: {})
                        shutdownReturned.fulfill()
                    }
                    XCTAssertEqual(XCTWaiter.wait(for: [shutdownReturned, sendFinished], timeout: 2), .completed)

                    expect(session.cancellationCount).to(equal(1))
                    expect(try repository.countResources()).to(equal(1))
                    expect(FileManager.default.fileExists(atPath: BacktraceOomWatcher.oomFileURL!.path))
                        .to(beFalse())
                    expect(BacktraceOomWatcher.reportAttributes).to(beNil())
                }

                it("cleans the OOM marker after HTTP 200 even when shutdown races finalization") {
                    var previousState = BacktraceOomWatcher.ApplicationInfo()
                    previousState.debugger = false
                    previousState.memoryWarningReceived = true
                    previousState.sessionIdentifier = "previous-session"
                    let markerData = try PropertyListEncoder().encode(previousState)
                    try markerData.write(to: BacktraceOomWatcher.oomFileURL!, options: .atomic)
                    BacktraceOomWatcher.reportAttributes = ["previous": "pending"]

                    let raceSession = URLSessionMock()
                    raceSession.response = MockOkResponse()
                    let raceApi = BacktraceApi(credentials: credentials,
                                               session: raceSession,
                                               reportsPerMin: 30)
                    let barrier = OomFinalizationBarrier()
                    let coordinator = BacktraceSubmissionCoordinator(
                        api: raceApi,
                        repository: repository,
                        retryLimit: 3,
                        beforeFinalization: barrier.pause)
                    let report = try crashReporter.generateLiveReport(attributes: [:])
                    let pendingWatcher = BacktraceOomWatcher(repository: repository,
                                                             crashReporter: OomCrashReportingStub(report: report),
                                                             attributes: AttributesProvider(),
                                                             submissionCoordinator: coordinator,
                                                             oomMode: .full)
                    let sendFinished = XCTestExpectation(description: "Pending OOM submission finished")
                    pendingWatcher.queue.async {
                        _ = pendingWatcher._sendPendingOomReports()
                        sendFinished.fulfill()
                    }

                    XCTAssertEqual(XCTWaiter.wait(for: [barrier.reached], timeout: 2), .completed)
                    pendingWatcher.prepareForShutdown()
                    coordinator.prepareForShutdown()
                    raceApi.shutdown()
                    pendingWatcher.finishShutdown()
                    coordinator.finishShutdown(whenQuiesced: {})
                    barrier.release.signal()

                    XCTAssertEqual(XCTWaiter.wait(for: [sendFinished], timeout: 2), .completed)
                    expect(raceSession.requestCount).to(equal(1))
                    expect(try repository.countResources()).to(equal(0))
                    expect(FileManager.default.fileExists(atPath: BacktraceOomWatcher.oomFileURL!.path))
                        .to(beFalse())
                    expect(BacktraceOomWatcher.reportAttributes).to(beNil())
                }
            }
            
            context("when oomMode == .none") {
                it("does not create a state file or send reports") {
                    oomWatcher = BacktraceOomWatcher(repository: repository,
                                                     crashReporter: crashReporter,
                                                     attributes: AttributesProvider(),
                                                     backtraceApi: backtraceApi,
                                                     oomMode: .none)
                    
                    oomWatcher?.start()
                    oomWatcher?.flushQueue()
                    
                    expect(FileManager.default.fileExists(atPath: BacktraceOomWatcher.oomFileURL!.path)).to(beFalse())
                }
            }
            
            context("when oomMode == .light") {
                
                it("reports exactly once and off the main thread") {
                    urlSession.response = MockOkResponse()
                    var willSendCalls = 0
                    
                    let attrsProvider = AttributesProvider()
                    try "".write(to: newFile, atomically: true, encoding: .utf8)
                    attrsProvider.attachments.append(newFile)
                    
                    oomWatcher = BacktraceOomWatcher(repository: repository,
                                                     crashReporter: crashReporter,
                                                     attributes: attrsProvider,
                                                     backtraceApi: backtraceApi,
                                                     oomMode: .light)
                    
                    let delegate = BacktraceClientDelegateMock()
                    delegate.willSendClosure = { report in
                        willSendCalls += 1
                        return report
                    }
                    backtraceApi.delegate = delegate
                    
                    oomWatcher?.start()
                    oomWatcher?.state.debugger = false
                    oomWatcher?.handleLowMemoryWarning()
                    oomWatcher?.flushQueue()
                    oomWatcher?._sendPendingOomReports()
                    oomWatcher?.flushQueue()
                    
                    expect(willSendCalls).to(equal(1))
                }
            }
            
            context("with sending mocks") {
                var calledWillSend = 0
                var delegate = BacktraceClientDelegateMock()

                beforeEach {
                    urlSession.response = MockOkResponse()
                    calledWillSend = 0
                    delegate = BacktraceClientDelegateMock()

                    delegate.willSendClosure = { report in
                        calledWillSend += 1
                        expect { report.attachmentPaths.count }.to(equal(1))
                        expect { report.attachmentPaths.first }.to(contain(newFile.path))
                        // Oom specific attributes
                        expect { report.attributes["error.message"] as? String }.to(equal("Out of memory detected."))
                        expect { report.attributes["error.type"] as? String }.to(equal("Low Memory"))
                        expect { report.attributes["state"] as? String }.to(equal("active"))
                        // Random "generic" attribute
                        expect { report.attributes["guid"] as? String }.toNot(beNil())
                        return report
                    }
                }

                it("results in oom report being sent when oom requirements met") {
                    oomWatcher?.start()

                    // may be true when running in XCode: override bc otherwise won't send the report
                    oomWatcher?.state.debugger = false

                    oomWatcher?.handleLowMemoryWarning()
                    oomWatcher?.flushQueue()

                    backtraceApi.delegate = delegate
                    oomWatcher?._sendPendingOomReports()

                    expect { calledWillSend }.to(equal(1))
                 }

                it("persists an OOM report when the server returns a retryable failure") {
                    urlSession.response = MockHttpResponse(statusCode: 503)
                    oomWatcher?.start()
                    oomWatcher?.state.debugger = false
                    oomWatcher?.handleLowMemoryWarning()
                    oomWatcher?.flushQueue()

                    expect(oomWatcher?._sendPendingOomReports()).to(beTrue())

                    expect(try repository.countResources()).to(equal(1))
                    expect(FileManager.default.fileExists(atPath: BacktraceOomWatcher.oomFileURL!.path))
                        .to(beFalse())
                }

                it("persists an OOM report after a transient transport failure") {
                    urlSession.response = MockUrlErrorResponse(.timedOut)
                    let failureDelegate = BacktraceClientDelegateSpy()
                    backtraceApi.delegate = failureDelegate
                    oomWatcher?.start()
                    oomWatcher?.state.debugger = false
                    oomWatcher?.handleLowMemoryWarning()
                    oomWatcher?.flushQueue()

                    expect(oomWatcher?._sendPendingOomReports()).to(beTrue())

                    expect(try repository.countResources()).to(equal(1))
                    expect(failureDelegate.calledConnectionDidFail).to(beTrue())
                    expect(FileManager.default.fileExists(atPath: BacktraceOomWatcher.oomFileURL!.path))
                        .to(beFalse())
                }

                it("does not persist an OOM report after a permanent rejection") {
                    urlSession.response = Mock403Response()
                    oomWatcher?.start()
                    oomWatcher?.state.debugger = false
                    oomWatcher?.handleLowMemoryWarning()
                    oomWatcher?.flushQueue()

                    expect(oomWatcher?._sendPendingOomReports()).to(beTrue())

                    expect(try repository.countResources()).to(equal(0))
                    expect(FileManager.default.fileExists(atPath: BacktraceOomWatcher.oomFileURL!.path))
                        .to(beFalse())
                }

                it("does not persist an OOM report after a permanent URL configuration error") {
                    urlSession.response = MockUrlErrorResponse(.appTransportSecurityRequiresSecureConnection)
                    let failureDelegate = BacktraceClientDelegateSpy()
                    backtraceApi.delegate = failureDelegate
                    oomWatcher?.start()
                    oomWatcher?.state.debugger = false
                    oomWatcher?.handleLowMemoryWarning()
                    oomWatcher?.flushQueue()

                    expect(oomWatcher?._sendPendingOomReports()).to(beTrue())

                    expect(try repository.countResources()).to(equal(0))
                    expect(failureDelegate.calledConnectionDidFail).to(beTrue())
                    expect(FileManager.default.fileExists(atPath: BacktraceOomWatcher.oomFileURL!.path))
                        .to(beFalse())
                }
                
                 it("can handle missing attributes and attachments") {
                     urlSession.response = MockOkResponse()

                     oomWatcher?.start()

                     // may be true when running in XCode: override bc otherwise won't send the report
                     oomWatcher?.state.debugger = false

                     oomWatcher?.handleLowMemoryWarning()
                     oomWatcher?.flushQueue()

                     BacktraceOomWatcher.reportAttributes = nil
                     BacktraceOomWatcher.reportAttachments = nil

                     let delegate = BacktraceClientDelegateMock()
                     delegate.willSendClosure = { report in
                         calledWillSend += 1

                         expect { report.attributes }.to(beEmpty())
                         expect { report.attachmentPaths }.to(beEmpty())

                         return report
                     }

                     backtraceApi.delegate = delegate
                     oomWatcher?._sendPendingOomReports()
                     
                     expect { calledWillSend }.to(equal(1))
                 }
                 it("results in oom report NOT being sent when oom requirements NOT met: no warning") {
                     // debugger attached: no report.
                     oomWatcher?.start()
                     oomWatcher?.state.debugger = true
                     oomWatcher?.state.memoryWarningReceived = false
                     oomWatcher?.handleLowMemoryWarning()

                     backtraceApi.delegate = delegate
                     oomWatcher?._sendPendingOomReports()

                     expect { calledWillSend }.to(equal(0))
                 }
                it("results in oom report NOT being sent when oom requirements NOT met: no report") {
                    // no memory warning: no report.
                    oomWatcher?.start()
                    oomWatcher?.state.debugger = false

                    backtraceApi.delegate = delegate
                    oomWatcher?._sendPendingOomReports()

                    expect { calledWillSend }.to(equal(0))
                }
                it("results in oom report NOT being sent when oom requirements NOT met: other app version") {
                    // app version different: no report.
                    oomWatcher?.start()
                    oomWatcher?.state.debugger = false
                    oomWatcher?.state.appVersion = "1.2.3"
                    oomWatcher?.handleLowMemoryWarning()

                    backtraceApi.delegate = delegate
                    oomWatcher?._sendPendingOomReports()

                    expect { calledWillSend }.to(equal(0))
                }
                it("results in oom report NOT being sent when oom requirements NOT met: other OS version") {
                    // OS version different: no report.
                    oomWatcher?.start()
                    oomWatcher?.state.debugger = false
                    oomWatcher?.state.osVersion = "1.2.3"
                    oomWatcher?.handleLowMemoryWarning()

                    backtraceApi.delegate = delegate
                    oomWatcher?._sendPendingOomReports()

                    expect { calledWillSend }.to(equal(0))
                }
            }
        }
    }

}

private final class OomCrashReportingStub: CrashReporting {
    private let report: BacktraceReport

    init(report: BacktraceReport) {
        self.report = report
    }

    func generateLiveReport(exception: NSException?,
                            attributes: Attributes,
                            attachmentPaths: [String]) throws -> BacktraceReport {
        return report
    }

    func pendingCrashReport() throws -> BacktraceReport { return report }
    func purgePendingCrashReport() throws {}
    func hasPendingCrashes() -> Bool { return false }
    func enableCrashReporting() throws {}
    func signalContext(_ mutableContext: inout SignalContext) {}
    func setCustomData(data: Data) {}
}

private final class OomFinalizationBarrier {
    let reached = XCTestExpectation(description: "OOM submission reached finalization")
    let release = DispatchSemaphore(value: 0)

    func pause(_ outcome: BacktraceSubmissionOutcome) {
        _ = outcome
        reached.fulfill()
        release.wait()
    }
}
