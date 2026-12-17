import XCTest

import Nimble
import Quick
@testable import Backtrace

private final class StartupMetricProtocol: URLProtocol {
    static let lock = NSLock()
    private static var counts = [0, 0]
    static func reset() { lock.lock(); counts = [0, 0]; lock.unlock() }
    static func count(_ index: Int) -> Int { lock.lock(); defer { lock.unlock() }; return counts[index] }
    private static func record(_ index: Int) { lock.lock(); counts[index] += 1; lock.unlock() }
    static var configuration: URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StartupMetricProtocol.self]
        return config
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        if url.path.contains("/hold/") {
            Self.record(0)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        if request.url?.path.contains("/hold/") == true { Self.record(1) }
    }
}

final class BacktraceMetricsTests: QuickSpec {

    // swiftlint:disable:next function_body_length
    override func spec() {
        describe("Backtrace Metrics") {
            let urlSession = URLSessionMock()
            urlSession.response = MockOkResponse()
            let credentials = BacktraceCredentials(endpoint: URL(string: "https://yourteam.backtrace.io")!, token: "local-test-token")
            let backtraceApi = BacktraceApi(credentials: credentials, session: urlSession, reportsPerMin: 30)

            let summedEventName = "view-changed"
            let uniqueEventName = "guid"
            let applicationLaunchEventName = "Application Launches"
            
            var metrics: BacktraceMetrics?

            context("Events operation") {
                
                beforeEach {
                    metrics = BacktraceMetrics(api: backtraceApi, httpConfiguration: StartupMetricProtocol.configuration)
                }
                
                afterEach {
                    metrics?.shutdownForNativeBridge()
                    metrics = nil
                }

                it("clears the summed event after enabling") {
                    metrics?.enable(settings: BacktraceMetricsSettings())
                    
                    metrics?.clearSummedEvents()
                    
                    let summedEvents = try XCTUnwrap(metrics?.getSummedEvents())
                    
                    expect { summedEvents.count }.to(equal(0))
                }
                
                it("can add and store summed event") {
                    metrics?.enable(settings: BacktraceMetricsSettings())

                    // An empty queue alone can still have a startup request in flight.
                    expect { metrics?.acceptedBatchCount }.toEventually(
                        equal(2),
                        timeout: .seconds(10),
                        pollInterval: .milliseconds(10)
                    )
                    
                    metrics?.addSummedEvent(name: summedEventName)
                    
                    let summedEvents = try XCTUnwrap(metrics?.getSummedEvents() as? [SummedEvent])
                    
                    let filteredEvents = summedEvents.filter { event in
                        return event.name == summedEventName
                    }
                    
                    expect {filteredEvents.count}.to(equal(1))
                }
                
                it("can add and store application launch event") {
                    let queue = DispatchQueue(label: "backtrace.metrics.launch.tests")
                    queue.suspend()
                    let subject = BacktraceMetrics(api: backtraceApi, senderQueue: queue,
                                                   httpConfiguration: StartupMetricProtocol.configuration)
                    defer {
                        subject.shutdownForNativeBridge()
                        queue.resume()
                    }
                    subject.enable(settings: BacktraceMetricsSettings())
                    let summedEvents = try XCTUnwrap(subject.getSummedEvents() as? [SummedEvent])
                    
                    let filteredEvents = summedEvents.filter { event in
                        return event.name == applicationLaunchEventName
                    }
                    
                    expect {filteredEvents.count}.to(equal(1))
                }
                
                it("can add and store unique event") {
                    
                    metrics?.enable(settings: BacktraceMetricsSettings())
                    
                    let uniqueEvents = try XCTUnwrap(metrics?.getUniqueEvents() as? [UniqueEvent])
                    
                    let filteredEvents = uniqueEvents.filter { event in
                        return event.name.contains(uniqueEventName)
                    }
                    
                    expect {filteredEvents.count}.to(equal(1))
                }

                it("replaces and stops the previous startup sender when enabled again") {
                    let replacementMetrics = BacktraceMetrics(api: backtraceApi, httpConfiguration: StartupMetricProtocol.configuration)

                    replacementMetrics.enable(settings: BacktraceMetricsSettings())
                    replacementMetrics.enable(settings: BacktraceMetricsSettings())
                    replacementMetrics.shutdownForNativeBridge()

                    expect(replacementMetrics.isShutdown).to(beTrue())
                    replacementMetrics.enable(settings: BacktraceMetricsSettings())
                    replacementMetrics.addUniqueEvent(name: "ignored-after-replacement-shutdown")
                    expect(replacementMetrics.count).to(equal(0))
                }

                it("cancels in-flight startup metrics and rejects future work after native shutdown") {
                    StartupMetricProtocol.reset()
                    let senderQueue = DispatchQueue(label: "backtrace.metrics.shutdown.tests")
                    let shutdownMetrics = BacktraceMetrics(api: backtraceApi, senderQueue: senderQueue,
                                                           httpConfiguration: StartupMetricProtocol.configuration)
                    let settings = BacktraceMetricsSettings()
                    settings.customSubmissionUrl = "https://metrics.test.invalid/hold/"
                    shutdownMetrics.enable(settings: settings)
                    expect { StartupMetricProtocol.count(0) }.toEventually(equal(2))
                    shutdownMetrics.shutdownForNativeBridge()
                    expect { StartupMetricProtocol.count(1) }.toEventually(equal(2))
                    shutdownMetrics.addUniqueEvent(name: "ignored-after-shutdown")
                    shutdownMetrics.addSummedEvent(name: "ignored-after-shutdown")
                    expect(shutdownMetrics.isShutdown).to(beTrue())
                    expect(shutdownMetrics.count).to(equal(0))
                }
            }

            context("Logging") {
                it("does not expose malformed credential input") {
                    let sentinel = "sentinel-metrics-token-5c8e2a"
                    let invalidCredentials = BacktraceCredentials(submissionUrl: URL(string: sentinel)!)
                    let invalidApi = BacktraceApi(credentials: invalidCredentials,
                                                  session: urlSession,
                                                  reportsPerMin: 30)
                    let destination = CapturingBacktraceDestination()
                    let previousDestinations = BacktraceLogger.destinations
                    BacktraceLogger.setDestinations([destination])
                    defer { BacktraceLogger.setDestinations(previousDestinations) }

                    let invalidMetrics = BacktraceMetrics(api: invalidApi, httpConfiguration: StartupMetricProtocol.configuration)
                    expect(invalidMetrics.enable(settings: BacktraceMetricsSettings(), attributes: [:])).to(beFalse())

                    let messages = destination.messages
                    expect(messages.filter {
                        $0 == "Unable to prepare summed metrics submission"
                    }.count).to(equal(1))
                    expect(messages.filter {
                        $0 == "Unable to prepare unique metrics submission"
                    }.count).to(equal(1))
                    expect(messages.filter { $0.contains(sentinel) }).to(beEmpty())
                    invalidMetrics.shutdownForNativeBridge()
                }
            }
        }
    }
}
