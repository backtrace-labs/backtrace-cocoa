import Foundation
import XCTest
@testable import Backtrace

final class BacktraceMetricDeliveryTests: XCTestCase {
    func testUniqueRegistrationUsesIdentifierAndValue() throws {
        let engine = BacktraceMetricsEngine(configuration: .init(), automaticScheduling: false) { _, _, done in
            done(.accepted)
            return {}
        }
        defer { engine.shutdown() }
        func add(_ value: String) throws -> Bool {
            engine.add(
                try XCTUnwrap(
                    BacktraceMetricRecord(kind: .unique, name: "user", timestamp: 0, attributes: ["user": value])))
        }
        XCTAssertTrue(try add("A"))
        XCTAssertFalse(try add("A"))
        XCTAssertTrue(try add("B"))
        XCTAssertEqual(engine.snapshot().unique.compactMap { $0.attributes["user"] }, ["A", "B"])
    }
}

private extension BacktraceMetricDeliveryTests {
    enum Failure: Error { case assertion(String) }
    func requireMetric(
        _ value: @autoclosure () throws -> Bool, _ message: String = "assertion failed",
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        if try !value() {
            XCTFail(message, file: file, line: line)
            throw Failure.assertion(message)
        }
    }
    final class Clock { var now: TimeInterval = 0 }
    final class Recorder {
        struct Request {
            let kind: BacktraceMetricRecord.Kind
            let records: [BacktraceMetricRecord]
            let completion: (BacktraceMetricsOutcome) -> Void
        }
        var requests = [Request]()
        var cancelled = 0
        func send(
            _ kind: BacktraceMetricRecord.Kind, _ records: [BacktraceMetricRecord],
            _ completion: @escaping (BacktraceMetricsOutcome) -> Void
        ) -> (() -> Void) {
            requests.append(Request(kind: kind, records: records, completion: completion))
            return { self.cancelled += 1 }
        }
    }
    func make(
        _ kind: BacktraceMetricRecord.Kind = .summed, _ name: String = "match.end",
        _ attributes: [String: String] = ["build_id": "test", "user.id": "user-a"]
    ) -> BacktraceMetricRecord {
        BacktraceMetricRecord(kind: kind, name: name, timestamp: 42, attributes: attributes)!
    }
    func engine(_ config: BacktraceMetricsEngine.Configuration = .init(), _ clock: Clock, _ record: Recorder)
        -> BacktraceMetricsEngine
    {
        BacktraceMetricsEngine(
            configuration: config, automaticScheduling: false,
            clock: { clock.now }, jitter: { 0 }, transport: record.send)
    }
    final class LocalMetricProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            guard let url = request.url else { return }
            if url.path == "/hang" { return }
            let code = Int(url.lastPathComponent) ?? 200
            let response = HTTPURLResponse(
                url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "15"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
    final class Results {
        let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var values = [BacktraceMetricsOutcome]()
        func append(_ value: BacktraceMetricsOutcome) {
            lock.lock()
            values.append(value)
            lock.unlock()
            semaphore.signal()
        }
        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return values.count
        }
        var first: BacktraceMetricsOutcome? {
            lock.lock()
            defer { lock.unlock() }
            return values.first
        }
    }
    func localHTTP() -> BacktraceMetricsHTTP {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LocalMetricProtocol.self]
        return BacktraceMetricsHTTP(configuration: configuration)
    }

}

extension BacktraceMetricDeliveryTests {

    func testMetricsRecordRequiresValidUniqueAttributeAndBoundedName() throws {
        try requireMetric(BacktraceMetricRecord(kind: .unique, name: "missing", timestamp: 0, attributes: [:]) == nil)
        try requireMetric(BacktraceMetricRecord(kind: .summed, name: "\n", timestamp: 0, attributes: [:]) == nil)
        try requireMetric(
            BacktraceMetricRecord(
                kind: .summed, name: "valid", timestamp: 0, attributes: ["v": String(repeating: "x", count: 300000)])
                == nil)
    }

    func testStartupSendsOnceALaterCustomEventSendsOnInterval() throws {
        let c = Clock(), r = Recorder()
        var config = BacktraceMetricsEngine.Configuration()
        config.interval = 10
        let e = engine(config, c, r)
        try requireMetric(e.add(make(.summed, "Application Launches")))
        try requireMetric(e.add(make(.unique, "user.id")))
        e.start()
        e.start()
        e.tick()
        try requireMetric(r.requests.count == 2)
        r.requests.forEach { $0.completion(.accepted) }
        try requireMetric(e.add(make(.summed, "level.finished")))
        c.now = 9
        e.tick()
        try requireMetric(r.requests.count == 2)
        c.now = 10
        e.tick()
        try requireMetric(r.requests.count == 4)
        try requireMetric(r.requests[2].records.first?.name == "level.finished")
        try requireMetric(!r.requests[2].records.contains { $0.name == "Application Launches" })
        e.shutdown()
    }

    func testZeroIntervalStillSupportsExplicitAndThresholdSends() throws {
        let c = Clock(), r = Recorder()
        var config = BacktraceMetricsEngine.Configuration()
        config.interval = 0

        config.maximumRecords = 3
        let e = engine(config, c, r)
        e.start()
        e.tick()
        try requireMetric(e.add(make()))
        c.now = 99999
        e.tick()
        try requireMetric(r.requests.isEmpty)
        e.requestSend()
        e.tick()
        try requireMetric(r.requests.count == 1)
        r.requests[0].completion(.accepted)
        for _ in 0..<3 { try requireMetric(e.add(make())) }
        e.tick()
        try requireMetric(r.requests.count == 2)
        e.shutdown()
    }

    func testInFlightSummedRecordsRemainInTheCapacityBudget() throws {
        let c = Clock(), r = Recorder()
        var config = BacktraceMetricsEngine.Configuration()
        config.maximumRecords = 2
        let e = engine(config, c, r)
        try requireMetric(e.add(make()))
        try requireMetric(e.add(make()))
        e.start()

        e.tick()
        try requireMetric(!e.add(make()))
        try requireMetric(e.snapshot().retainedRecords == 2)
        r.requests[0].completion(.accepted)
        try requireMetric(e.snapshot().retainedRecords == 0)
        try requireMetric(e.add(make()))
        e.shutdown()
    }

    func testBatchSplittingDrainsWithoutDuplicatingTheUniqueHeartbeat() throws {
        let c = Clock(), r = Recorder()
        var config = BacktraceMetricsEngine.Configuration()

        config.maximumBatchRecords = 2
        let e = engine(config, c, r)
        for _ in 0..<5 { try requireMetric(e.add(make())) }

        try requireMetric(e.add(make(.unique, "user.id")))
        e.start()
        e.tick()
        try requireMetric(r.requests.count == 2)
        r.requests[0].completion(.accepted)
        r.requests[1].completion(.accepted)
        e.tick()
        try requireMetric(r.requests.count == 3)
        try requireMetric(r.requests[2].records.count == 2)
        r.requests[2].completion(.accepted)
        e.tick()
        try requireMetric(r.requests.count == 4)
        try requireMetric(r.requests[3].records.count == 1)
        r.requests[3].completion(.accepted)
        try requireMetric(e.snapshot().retainedRecords == 1)
        e.shutdown()
    }

    func testRetryUsesImmutableBatchAndBoundedExponentialBackoff() throws {
        let c = Clock(), r = Recorder()
        var config = BacktraceMetricsEngine.Configuration()
        config.retryBase = 10

        config.retryLimit = 2
        let e = engine(config, c, r)
        try requireMetric(e.add(make()))
        e.start()
        e.tick()
        r.requests[0].completion(.retryable(retryAfter: 25))
        c.now = 24
        e.tick()

        try requireMetric(r.requests.count == 1)
        c.now = 25
        e.tick()
        try requireMetric(r.requests.count == 2)
        try requireMetric(r.requests[0].records.first?.timestamp == r.requests[1].records.first?.timestamp)
        r.requests[1].completion(.retryable(retryAfter: nil))
        c.now = 44
        e.tick()

        try requireMetric(r.requests.count == 2)
        c.now = 45
        e.tick()
        try requireMetric(r.requests.count == 3)
        r.requests[2].completion(.retryable(retryAfter: nil))
        try requireMetric(e.snapshot().failedBatches == 1)
        try requireMetric(e.snapshot().retainedRecords == 0)
        e.shutdown()
    }

    func testLateAndDuplicateCompletionsCannotAcknowledgeANewAttempt() throws {
        let c = Clock(), r = Recorder()
        var config = BacktraceMetricsEngine.Configuration()
        config.retryBase = 1

        config.requestTimeout = 5
        let e = engine(config, c, r)
        try requireMetric(e.add(make()))
        e.start()
        e.tick()
        c.now = 5
        e.tick()
        try requireMetric(r.cancelled == 1)
        c.now = 6
        e.tick()
        try requireMetric(r.requests.count == 2)
        r.requests[0].completion(.accepted)
        try requireMetric(e.snapshot().retainedRecords == 1)
        r.requests[1].completion(.accepted)
        r.requests[1].completion(.accepted)
        try requireMetric(e.snapshot().acceptedBatches == 1)
        try requireMetric(e.snapshot().retainedBytes == 0)

        e.shutdown()
    }

    func testPermanentFailureDiscardsSummedBatchAndUnblocksQueue() throws {
        let c = Clock(), r = Recorder()
        var config = BacktraceMetricsEngine.Configuration()

        config.maximumBatchRecords = 1
        let e = engine(config, c, r)
        try requireMetric(e.add(make()))
        try requireMetric(e.add(make()))
        e.start()

        e.tick()
        r.requests[0].completion(.permanentFailure)
        e.tick()
        try requireMetric(r.requests.count == 2)
        try requireMetric(e.snapshot().droppedRecords == 1)
        r.requests[1].completion(.accepted)
        e.shutdown()
    }

    func testClearingQueuedSummedEventsDoesNotCancelInFlightOwnership() throws {
        let c = Clock(), r = Recorder()
        var config = BacktraceMetricsEngine.Configuration()

        config.maximumBatchRecords = 1
        let e = engine(config, c, r)
        for _ in 0..<3 { try requireMetric(e.add(make())) }
        e.start()
        e.tick()

        e.clearPendingSummedEvents()
        try requireMetric(e.snapshot().retainedRecords == 1)
        r.requests[0].completion(.accepted)
        try requireMetric(e.snapshot().retainedRecords == 0)
        e.shutdown()
    }

    func testShutdownCancelsRequestsAndRejectsFutureAdmission() throws {
        let c = Clock(), r = Recorder()
        let e = engine(.init(), c, r)
        try requireMetric(e.add(make()))
        e.start()

        e.tick()
        e.shutdown()
        e.shutdown()
        try requireMetric(r.cancelled == 1)
        try requireMetric(!e.add(make()))
        r.requests[0].completion(.accepted)
        e.requestSend()
        e.tick()
        try requireMetric(r.requests.count == 1)
        try requireMetric(e.snapshot().retainedRecords == 0)
        try requireMetric(e.snapshot().stopped)
    }

    func testSynchronousTransportCompletionDoesNotDeadlock() throws {
        let e = BacktraceMetricsEngine(configuration: .init(), automaticScheduling: false) { _, _, done in
            done(.accepted)
            return {}
        }
        try requireMetric(e.add(make()))
        e.start()
        e.tick()
        try requireMetric(e.snapshot().acceptedBatches == 1)

        e.shutdown()
    }

    func testReentrantShutdownFromTransportCancelsReturnedHandle() throws {
        var e: BacktraceMetricsEngine!
        var cancelled = 0
        e = BacktraceMetricsEngine(configuration: .init(), automaticScheduling: false) { _, _, _ in
            e.shutdown()
            return { cancelled += 1 }
        }
        try requireMetric(e.add(make()))
        e.start()
        e.tick()
        try requireMetric(cancelled == 1)

        try requireMetric(e.snapshot().stopped)
    }

    func testDuplicateUniqueRegistrationKeepsTheFirstRecord() throws {
        let c = Clock(), r = Recorder()
        let e = engine(.init(), c, r)
        let attrs = ["user.id": "one"]
        let first = make(.unique, "user.id", attrs)
        try requireMetric(e.add(first))
        try requireMetric(!e.add(make(.unique, "user.id", attrs)))
        e.start()
        e.tick()
        try requireMetric(r.requests[0].records[0].attributes["user.id"] == "one")
        e.shutdown()
    }

    func testParallelProducerAdmissionRespectsFixedCapacity() throws {
        var cfg = BacktraceMetricsEngine.Configuration()
        cfg.maximumRecords = 1000
        let e = BacktraceMetricsEngine(configuration: cfg, automaticScheduling: false) { _, _, _ in return {} }
        DispatchQueue.concurrentPerform(iterations: 10000) { _ in _ = e.add(make()) }
        try requireMetric(e.snapshot().retainedRecords == 1000)
        try requireMetric(e.snapshot().droppedRecords == 9000)

        e.shutdown()
    }

    func testHTTPSuccessRetryRefusalAndCancellationAreDistinct() throws {
        let url = URL(string: "https://invalid.example/submit")!
        for status in [200, 202, 204] {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            if case .accepted = BacktraceMetricsHTTP.classify(response: response, error: nil) {
            } else {
                throw Failure.assertion("success")
            }
        }
        for status in [408, 425, 429, 500, 503] {
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": "10"])!
            if case .retryable(let delay) = BacktraceMetricsHTTP.classify(response: response, error: nil) {
                try requireMetric(delay == 10)
            } else {
                throw Failure.assertion("retry")
            }
        }
        for status in [301, 400, 401, 403, 413] {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            if case .permanentFailure = BacktraceMetricsHTTP.classify(response: response, error: nil) {
            } else {
                throw Failure.assertion("permanent")
            }
        }
        if case .cancelled = BacktraceMetricsHTTP.classify(response: nil, error: URLError(.cancelled)) {
        } else {
            throw Failure.assertion("cancel")
        }
        if case .permanentFailure = BacktraceMetricsHTTP.classify(
            response: nil, error: URLError(.serverCertificateUntrusted))
        {
        } else {
            throw Failure.assertion("TLS")
        }
    }

    func testServerRetryEmbargoIsHonoredAndExcessiveRetentionRefused() throws {
        let clock = Clock(), requests = Recorder()
        var config = BacktraceMetricsEngine.Configuration()
        config.retryBase = 1
        let engine = BacktraceMetricsEngine(
            configuration: config, automaticScheduling: false,
            clock: { clock.now }, jitter: { 0 }, transport: requests.send)
        _ = engine.add(make(.summed, "Long Retry"))
        engine.start()
        engine.tick()
        requests.requests[0].completion(.retryable(retryAfter: 3600))
        clock.now = 3599
        engine.tick()
        try requireMetric(requests.requests.count == 1)
        clock.now = 3600
        engine.tick()
        try requireMetric(requests.requests.count == 2)
        requests.requests[1].completion(.retryable(retryAfter: 86401))
        try requireMetric(engine.snapshot().failedBatches == 1 && engine.snapshot().retainedRecords == 0)
        let response = HTTPURLResponse(
            url: URL(string: "https://invalid.example")!, statusCode: 429,
            httpVersion: nil, headerFields: ["Retry-After": "86401"])!
        if case .retryable(let delay) = BacktraceMetricsHTTP.classify(response: response, error: nil) {
            try requireMetric(delay == 86401)
        } else {
            throw Failure.assertion("preserve endpoint embargo after retiring the current batch")
        }
    }

    func testRetiredUniqueBatchCannotBypassALongServerEmbargo() throws {
        let clock = Clock(), requests = Recorder()
        var config = BacktraceMetricsEngine.Configuration()
        config.interval = 10
        let e = engine(config, clock, requests)
        try requireMetric(e.add(make(.unique, "user.id")))
        e.start()
        e.tick()
        let response = HTTPURLResponse(
            url: URL(string: "https://invalid.example")!, statusCode: 429,
            httpVersion: nil, headerFields: ["Retry-After": "172800"])!
        requests.requests[0].completion(BacktraceMetricsHTTP.classify(response: response, error: nil))
        clock.now = 10
        e.tick()
        e.requestSend()
        e.tick()
        try requireMetric(requests.requests.count == 1)
        clock.now = 172799
        e.tick()
        try requireMetric(requests.requests.count == 1)
        clock.now = 172800
        e.tick()
        try requireMetric(requests.requests.count == 2)
        e.shutdown()
    }

    func testRetryExhaustionPreservesEndpointEmbargoForSummedBacklog() throws {
        let clock = Clock(), requests = Recorder()
        var config = BacktraceMetricsEngine.Configuration()
        config.interval = 0
        config.retryLimit = 0
        config.maximumBatchRecords = 1
        let e = engine(config, clock, requests)
        try requireMetric(e.add(make()))
        try requireMetric(e.add(make()))
        e.start()
        e.tick()
        requests.requests[0].completion(.retryable(retryAfter: 30))
        e.tick()
        clock.now = 29
        e.tick()
        try requireMetric(requests.requests.count == 1)
        clock.now = 30
        e.tick()
        try requireMetric(requests.requests.count == 2)
        e.shutdown()
    }

    func testRetryAfterIsParsedWithoutShorteningAServerEmbargo() throws {
        let now = Date(timeIntervalSince1970: 0)
        try requireMetric(BacktraceMetricsHTTP.retryDelay("9000", now: now) == 9000)
        try requireMetric(BacktraceMetricsHTTP.retryDelay("NaN", now: now) == nil)
        try requireMetric(BacktraceMetricsHTTP.retryDelay("Thu, 01 Jan 1970 00:01:00 GMT", now: now) == 60)
        try requireMetric(BacktraceMetricsHTTP.retryDelay(String(repeating: "x", count: 129), now: now) == nil)
    }

    func testURLSessionHTTPDelegateAcknowledgesStatusExactlyOnce() throws {
        let http = localHTTP(), result = Results()
        defer { http.shutdown() }
        let cancel = http.send(URLRequest(url: URL(string: "https://invalid.example/202")!), completion: result.append)
        try requireMetric(result.semaphore.wait(timeout: .now() + 3) == .success)
        if case .accepted? = result.first {} else { throw Failure.assertion("missing accepted status") }
        cancel()
        http.shutdown()
        try requireMetric(result.count == 1)
    }

    func testURLSessionHTTPDelegateReturnsRetryHeaders() throws {
        let http = localHTTP(), result = Results()
        defer { http.shutdown() }
        _ = http.send(URLRequest(url: URL(string: "https://invalid.example/429")!), completion: result.append)
        try requireMetric(result.semaphore.wait(timeout: .now() + 3) == .success)
        if case .retryable(let delay)? = result.first {
            try requireMetric(delay == 15)
        } else {
            throw Failure.assertion("retry not recorded")
        }
        http.shutdown()
        try requireMetric(result.count == 1)
    }

    func testURLSessionCancellationCallbackCannotDoubleComplete() throws {
        let http = localHTTP(), result = Results()
        defer { http.shutdown() }
        let cancel = http.send(URLRequest(url: URL(string: "https://invalid.example/hang")!), completion: result.append)
        cancel()
        cancel()
        http.shutdown()
        try requireMetric(result.semaphore.wait(timeout: .now() + 3) == .success)
        if case .cancelled? = result.first {} else { throw Failure.assertion("cancel not recorded") }
        try requireMetric(result.count == 1)
    }

    func testShutdownRejectsTaskCreationOnInvalidatedURLSession() throws {
        let http = localHTTP(), result = Results()
        http.shutdown()
        _ = http.send(URLRequest(url: URL(string: "https://invalid.example/200")!), completion: result.append)
        try requireMetric(result.count == 1)
        if case .cancelled? = result.first {} else { throw Failure.assertion("should cancel") }
    }

    func testShutdownResolvesMultipleOutstandingTransportCallbacks() throws {
        let http = localHTTP(), result = Results()
        for _ in 0..<20 {
            _ = http.send(URLRequest(url: URL(string: "https://invalid.example/hang")!), completion: result.append)
        }
        http.shutdown()
        try requireMetric(result.count == 20)
    }
}

extension BacktraceMetricDeliveryTests {
    private func makeMetrics(on queue: DispatchQueue) -> BacktraceMetrics {
        let credentials = BacktraceCredentials(endpoint: URL(string: "https://metrics.invalid")!, token: "fixture")
        let api = BacktraceApi(credentials: credentials, session: URLSessionMock(), reportsPerMin: 30)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LocalMetricProtocol.self]
        return BacktraceMetrics(api: api, senderQueue: queue, httpConfiguration: config)
    }

    func testAdmissionCopiesMutableValuesAndDoesNotRestoreRemovedScope() throws {
        let queue = DispatchQueue(label: "metrics.snapshot")
        queue.suspend()
        let metrics = makeMetrics(on: queue)
        defer {
            metrics.shutdownForNativeBridge()
            queue.resume()
        }
        let name = NSMutableString(string: "A")
        XCTAssertTrue(metrics.enable(settings: BacktraceMetricsSettings(), attributes: ["startup": "old"]))
        XCTAssertTrue(metrics.addSummedEvent(name: "checkout", attributes: ["user": name]))
        XCTAssertTrue(metrics.addUniqueEvent(name: "user", attributes: ["user": name]))
        XCTAssertFalse(metrics.addUniqueEvent(name: "user", attributes: ["user": "A"]))
        XCTAssertTrue(metrics.addUniqueEvent(name: "account", attributes: ["account": "A"]))
        name.setString("B")
        XCTAssertTrue(metrics.addUniqueEvent(name: "user", attributes: ["user": name]))
        let summed = try XCTUnwrap(metrics.getSummedEvents() as? [SummedEvent])
        XCTAssertEqual(summed.last?.attributes["user"], "A")
        XCTAssertNil(summed.last?.attributes["startup"])
        let unique = try XCTUnwrap(metrics.getUniqueEvents() as? [UniqueEvent])
        XCTAssertEqual(unique.compactMap { $0.attributes["user"] }, ["A", "B"])
    }

    func testInvalidStartupCannotReplaceAnActiveSession() throws {
        let queue = DispatchQueue(label: "metrics.startup")
        queue.suspend()
        let metrics = makeMetrics(on: queue)
        defer {
            metrics.shutdownForNativeBridge()
            queue.resume()
        }
        let settings = BacktraceMetricsSettings()
        XCTAssertTrue(metrics.enable(settings: settings, attributes: ["startup": "original"]))
        XCTAssertFalse(metrics.enable(settings: settings, attributes: ["large": String(repeating: "x", count: 300000)]))
        XCTAssertFalse(metrics.enable(settings: settings, attributes: ["guid": ""]))
        XCTAssertEqual(metrics.count, 2)
        let startup = try XCTUnwrap(metrics.getSummedEvents().first as? SummedEvent)
        XCTAssertEqual(startup.attributes["startup"], "original")
    }

    func testAttributeDescriptionCanReadMetricsWithoutDeadlocking() {
        struct Observer: CustomStringConvertible {
            let metrics: BacktraceMetrics
            var description: String { String(metrics.count) }
        }
        let queue = DispatchQueue(label: "metrics.reentry")
        let metrics = makeMetrics(on: queue)
        XCTAssertTrue(metrics.enable(settings: BacktraceMetricsSettings(), attributes: [:]))
        let completed = expectation(description: "Reentrant attribute conversion")
        DispatchQueue.global().async {
            let observer = Observer(metrics: metrics)
            XCTAssertTrue(metrics.addSummedEvent(name: "play", attributes: ["count": observer]))
            metrics.shutdownForNativeBridge()
            completed.fulfill()
        }
        wait(for: [completed], timeout: 3)
    }

    func testShortSubmissionURLsFailWithoutIndexingMissingPathComponents() {
        for input in ["https://submit.backtrace.io", "https://submit.backtrace.io/example/"] {
            let credentials = BacktraceCredentials(submissionUrl: URL(string: input)!)
            XCTAssertThrowsError(try credentials.getUniverseName())
            XCTAssertThrowsError(try credentials.getSubmissionToken())
        }
    }

    func testPermanentUniqueFailureReleasesCapacityAndStopsHeartbeatsForRejectedValues() throws {
        let clock = Clock(), recorder = Recorder()
        var config = BacktraceMetricsEngine.Configuration()
        config.interval = 10
        let subject = engine(config, clock, recorder)
        defer { subject.shutdown() }
        XCTAssertTrue(subject.add(make(.unique, "user.id")))
        subject.start()
        subject.tick()
        try XCTUnwrap(recorder.requests.first).completion(.permanentFailure)
        XCTAssertEqual(subject.snapshot().retainedBytes, 0)
        XCTAssertEqual(subject.snapshot().retainedRecords, 0)
        XCTAssertEqual(subject.snapshot().droppedRecords, 1)
        XCTAssertTrue(subject.add(make(.unique, "user.id", ["user.id": "user-b"])))
        subject.requestSend()
        subject.tick()
        try XCTUnwrap(recorder.requests.last).completion(.accepted)
        clock.now = 10
        subject.tick()
        XCTAssertEqual(recorder.requests.count, 3)
        XCTAssertEqual(recorder.requests.last?.records.compactMap { $0.attributes["user.id"] }, ["user-b"])
    }

    func testHeartbeatIncludesPreviouslyAcceptedAndNewValuesWithoutRestartingSplitBatches() throws {
        let clock = Clock(), recorder = Recorder()
        var config = BacktraceMetricsEngine.Configuration()
        config.maximumBatchRecords = 1
        config.interval = 10
        let subject = engine(config, clock, recorder)
        defer { subject.shutdown() }
        XCTAssertTrue(subject.add(make(.unique, "user.id", ["user.id": "A"])))
        subject.start()
        subject.tick()
        try XCTUnwrap(recorder.requests.last).completion(.accepted)
        XCTAssertTrue(subject.add(make(.unique, "user.id", ["user.id": "B"])))
        clock.now = 10
        subject.tick()
        try XCTUnwrap(recorder.requests.last).completion(.accepted)
        subject.requestSend()
        subject.tick()
        try XCTUnwrap(recorder.requests.last).completion(.accepted)
        subject.tick()
        XCTAssertEqual(
            recorder.requests.flatMap { $0.records }.compactMap { $0.attributes["user.id"] }, ["A", "A", "B"])
    }

    func testRepeatedSendRequestsCoalesceOnABusySenderQueue() {
        let queue = DispatchQueue(label: "metrics.busy")
        var reads = 0
        let subject = BacktraceMetricsEngine(
            configuration: .init(), senderQueue: queue,
            clock: {
                reads += 1
                return 0
            }
        ) { _, _, _ in return {} }
        queue.suspend()
        subject.start()
        for _ in 0..<10000 { subject.requestSend() }
        queue.resume()
        queue.sync {
            subject.shutdown()
            // One clock read at startup and one scheduled tick. Allow a timer tick on slow machines.
            XCTAssertLessThanOrEqual(reads, 3)
        }
    }
}
