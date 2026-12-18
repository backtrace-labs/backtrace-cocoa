import XCTest
import Quick
import CrashReporter
@testable import Backtrace

final class BacktraceReporterThreadSpec: QuickSpec {
    
    override class func spec() {
        
        describe("Thread-aware live-report capture") {
            
            var backtraceReporter: BacktraceReporter!
            var mockPLCR: PLCrashReporterMock!
            var urlSession: URLSessionMock!
            var credentials: BacktraceCredentials!
            
            beforeEach {
                credentials = BacktraceCredentials(
                    endpoint: URL(string: "https://example.backtrace.io")!,
                    token: ""
                )
                urlSession = URLSessionMock()
                mockPLCR   = PLCrashReporterMock()
                
                let crashReporter = BacktraceCrashReporter(reporter: mockPLCR)
                
                let api = BacktraceApi(
                    credentials: credentials,
                    session: urlSession,
                    reportsPerMin: 30
                )
                
                backtraceReporter = try! BacktraceReporter(
                    reporter: crashReporter,
                    api: api,
                    dbSettings: BacktraceDatabaseSettings(),
                    oomMode: .full
                )
            }
            
            it("passes the calling thread to PLCrashReporter") {
                let callThread = mach_thread_self()
                defer { mach_port_deallocate(mach_task_self_, callThread) }
                let before = sendRefCount(callThread)
                let report = try backtraceReporter.generate()
                // The test runner can temporarily retain the calling thread too.
                XCTAssertLessThanOrEqual(sendRefCount(callThread), before + 2)
                XCTAssertTrue((1...2).contains(mockPLCR.threads.count))
                XCTAssertTrue(mockPLCR.threads.allSatisfy { $0 == callThread })
                try assertCapturedStack(in: report)
            }
            
            it("recaptures a malformed live report once with the original thread, exception and metadata") {
                let thread = mach_thread_self()
                defer { mach_port_deallocate(mach_task_self_, thread) }
                let exception = NSException(name: .decimalNumberOverflowException, reason: "Test")
                mockPLCR.corruptFirstCapture = true

                let reporter = BacktraceCrashReporter(reporter: mockPLCR)
                let report = try reporter.generateLiveReport(exception: exception,
                                                             attributes: ["test": "value"],
                                                             attachmentPaths: ["file.txt"])
                XCTAssertEqual(mockPLCR.threads, [thread, thread])
                XCTAssertTrue(mockPLCR.exceptions.allSatisfy { $0 === exception })
                try assertCapturedStack(in: report)
                XCTAssertEqual(report.plCrashReport.exceptionInfo?.exceptionReason, exception.reason)
                XCTAssertEqual(report.attributes["test"] as? String, "value")
                XCTAssertEqual(report.attachmentPaths, ["file.txt"])
            }

            it("propagates a second decoding failure without leaking the thread right") {
                let thread = makeMockThread()
                defer { mach_port_mod_refs(mach_task_self_, thread, MACH_PORT_RIGHT_RECEIVE, -1) }
                mockPLCR.captureFailure = {
                    XCTAssertEqual(sendRefCount(thread), 1)
                    return Data()
                }
                let reporter = BacktraceCrashReporter(reporter: mockPLCR)
                XCTAssertThrowsError(try reporter.generateLiveReport(thread: thread, attributes: [:])) { error in
                    XCTAssertEqual((error as NSError).domain, PLCrashReporterErrorDomain)
                    XCTAssertEqual((error as NSError).code, Int(PLCrashReporterErrorCrashReportInvalid.rawValue))
                }
                XCTAssertEqual(sendRefCount(thread), 0)
                XCTAssertEqual(mockPLCR.threads, [thread, thread])
            }

            it("does not retry generation errors even if their code matches a decoding error") {
                let failure = NSError(domain: PLCrashReporterErrorDomain,
                                      code: Int(PLCrashReporterErrorCrashReportInvalid.rawValue))
                mockPLCR.captureFailure = { throw failure }
                XCTAssertThrowsError(try backtraceReporter.generate()) { error in
                    XCTAssertEqual(error as NSError, failure)
                }
                XCTAssertEqual(mockPLCR.threads.count, 1)
            }
        }
    }
}

private final class PLCrashReporterMock: PLCrashReporter {
    private(set) var threads = [thread_t]()
    private(set) var exceptions = [NSException?]()
    var captureFailure: (() throws -> Data)?
    var corruptFirstCapture = false

    override func generateLiveReport(
        withThread thread: thread_t,
        exception: NSException?
    ) throws -> Data {
        threads.append(thread)
        exceptions.append(exception)
        if let captureFailure = captureFailure {
            return try captureFailure()
        }

        var data = try super.generateLiveReport(withThread: thread, exception: exception)
        if corruptFirstCapture && threads.count == 1 {
            // Append a thread that declares eight bytes but contains only four.
            data.append(contentsOf: [0x1A, 0x08, 0x08, 0x01, 0x18, 0x00])
        }
        return data
    }
}

private func assertCapturedStack(in report: BacktraceReport) throws {
    let threads = try XCTUnwrap(report.plCrashReport.threads as? [PLCrashReportThreadInfo])
    let captured = try XCTUnwrap(threads.first { $0.crashed })
    XCTAssertFalse(captured.stackFrames.isEmpty)
}

// Give the mock its own port so XCTest cannot affect the send-right count.
// The reporter consumes the send right. The test retains the receive right for inspection.
private func makeMockThread() -> thread_t {
    var port = mach_port_t()
    XCTAssertEqual(mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &port), KERN_SUCCESS)
    let makeSend = mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)
    XCTAssertEqual(mach_port_insert_right(mach_task_self_, port, port, makeSend), KERN_SUCCESS)
    return port
}

private func sendRefCount(_ thread: thread_t) -> mach_port_urefs_t {
    var refs: mach_port_urefs_t = 0
    let result = mach_port_get_refs(mach_task_self_, thread, MACH_PORT_RIGHT_SEND, &refs)
    XCTAssertEqual(result, KERN_SUCCESS)
    return refs
}
