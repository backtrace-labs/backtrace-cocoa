// swiftlint:disable function_body_length
import XCTest
import Nimble
import Quick

@testable import Backtrace

// swiftlint:disable type_body_length file_length
/** Module test, not unit test. Tests the entire breadcrumbs module */
final class BacktraceBreadcrumbTests: QuickSpec {

    let breadcrumbLogFileName = "bt-breadcrumbs-0"

    func breadcrumbLogPath(_ create: Bool) throws -> String {
        var fileURL = try FileManager.default.url(for: .documentDirectory,
                                                  in: .userDomainMask,
                                                  appropriateFor: nil,
                                                  create: create)
        fileURL.appendPathComponent(breadcrumbLogFileName)
        return fileURL.path
    }

    func readBreadcrumbText() -> String? {
        do {
            let path = try breadcrumbLogPath(true)
            let fileURL = URL(fileURLWithPath: path)
            let content = try String(contentsOf: fileURL, encoding: .ascii)
            return content
        } catch {
            return nil
        }
    }

// swiftlint:disable cyclomatic_complexity
    override func spec() {
        describe("BreadcrumbsLogManager") {
            var manager: BacktraceBreadcrumbsLogManager?
            beforeEach {
                do {
                    let setting = BacktraceBreadcrumbSettings(maxQueueFileSizeBytes: 8192)
                    try manager = BacktraceBreadcrumbsLogManager(breadcrumbSettings: setting)
                    _ = manager?.clear()
                } catch {
                    fail("\(error.localizedDescription)")
                }
            }
            context("when constructed") {
                it("Clears the file") {
                    expect { manager?.addBreadcrumb("this is a Breadcrumb",
                                                    attributes: nil,
                                                    type: BacktraceBreadcrumbType.system,
                                                    level: BacktraceBreadcrumbLevel.debug)}.to(beTrue())

                    expect { self.readBreadcrumbText() }.to(contain("this is a Breadcrumb"))

                    expect { manager?.clear() }.to(beTrue())

                    expect { self.readBreadcrumbText() }.toNot(contain("this is a Breadcrumb"))

                    expect { manager?.addBreadcrumb("this is a Breadcrumb",
                                                    attributes: nil,
                                                    type: BacktraceBreadcrumbType.system,
                                                    level: BacktraceBreadcrumbLevel.debug)}.to(beTrue())

                    expect { self.readBreadcrumbText() }.to(contain("this is a Breadcrumb"))
                }
            }
        }
        describe("BacktraceBreadcrumbs") {
            let breadcrumbs = BacktraceBreadcrumbs()

            afterEach {
                _ = breadcrumbs.clear()
                breadcrumbs.disableBreadcrumbs()
            }
            context("client storage directories") {
                it("keeps the cursor and attachment local to each client across writes, clear and disable") {
                    let manager = FileManager.default
                    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    let first = root.appendingPathComponent("first")
                    let second = root.appendingPathComponent("second")
                    let settings = BacktraceBreadcrumbSettings(
                        breadcrumbLogFileName: UUID().uuidString, breadcrumbTypes: [.manual])
                    let legacyFile = try settings.getBreadcrumbLogPath()
                    defer {
                        breadcrumbs.disableBreadcrumbs()
                        try? manager.removeItem(at: root)
                        try? manager.removeItem(at: legacyFile)
                    }
                    try manager.createDirectory(at: first, withIntermediateDirectories: true)
                    try manager.createDirectory(at: second, withIntermediateDirectories: true)
                    breadcrumbs.enableBreadcrumbs(settings)
                    XCTAssertTrue(breadcrumbs.addBreadcrumb("legacy marker"))
                    let legacyId = try XCTUnwrap(breadcrumbs.getCurrentBreadcrumbId)
                    let legacyBytes = try Data(contentsOf: legacyFile)

                    let left = AttributesProvider(breadcrumbs: BreadcrumbsInfo(isolated: true))
                    let right = AttributesProvider(breadcrumbs: BreadcrumbsInfo(isolated: true))
                    let firstLog = BacktraceBreadcrumbs(directory: first, info: left.breadcrumbs)
                    let secondLog = BacktraceBreadcrumbs(directory: second, info: right.breadcrumbs)
                    XCTAssertTrue(left.reportScope().attachments.isEmpty)
                    XCTAssertNil(left.allAttributes["breadcrumbs.lastId"])
                    firstLog.enableBreadcrumbs(settings)
                    secondLog.enableBreadcrumbs(settings)
                    XCTAssertTrue(firstLog.addBreadcrumb("first marker"))
                    XCTAssertTrue(secondLog.addBreadcrumb("second marker"))
                    let firstFile = first.appendingPathComponent(settings.breadcrumbLogFileName)
                    let secondFile = second.appendingPathComponent(settings.breadcrumbLogFileName)
                    let scope = left.reportScope()
                    XCTAssertEqual(scope.attributes["breadcrumbs.lastId"] as? Int, firstLog.getCurrentBreadcrumbId)
                    XCTAssertEqual(scope.attachments, [firstFile])
                    XCTAssertEqual(right.attachmentPaths, [secondFile.path])
                    XCTAssertFalse(try String(contentsOf: firstFile, encoding: .utf8).contains("second marker"))
                    let secondBytes = try Data(contentsOf: secondFile)
                    XCTAssertTrue(firstLog.clear())
                    firstLog.disableBreadcrumbs()
                    XCTAssertNil(left.allAttributes["breadcrumbs.lastId"])
                    XCTAssertTrue(left.allAttachments.isEmpty)
                    XCTAssertEqual(right.reportScope().attachments, [secondFile])
                    XCTAssertEqual(try Data(contentsOf: secondFile), secondBytes)
                    secondLog.shutdownForNativeBridge()
                    XCTAssertNil(right.breadcrumbs.snapshot.id)
                    XCTAssertEqual(AttributesProvider().reportScope().attachments, [legacyFile])
                    XCTAssertEqual(BreadcrumbsInfo.currentBreadcrumbsId, legacyId)
                    XCTAssertEqual(try Data(contentsOf: legacyFile), legacyBytes)
                }

                it("does not publish an old session's log before the first successful write") {
                    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    defer { try? FileManager.default.removeItem(at: root) }
                    let settings = BacktraceBreadcrumbSettings(breadcrumbTypes: [.manual], breadcrumbLevel: .error)
                    let file = root.appendingPathComponent(settings.breadcrumbLogFileName)
                    let previous = Data("previous session".utf8)
                    try previous.write(to: file)
                    let info = BreadcrumbsInfo(isolated: true)
                    let log = BacktraceBreadcrumbs(directory: root, info: info)
                    log.enableBreadcrumbs(settings)
                    XCTAssertFalse(log.addBreadcrumb("ignored"))
                    XCTAssertNil(info.snapshot.file)
                    XCTAssertNil(info.snapshot.id)
                    XCTAssertEqual(try Data(contentsOf: file), previous)
                    XCTAssertTrue(log.addBreadcrumb("current session", level: .error))
                    XCTAssertEqual(info.snapshot.file, file)
                    XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("previous session"))
                }

                it("rejects escaping paths and links without falling back to default storage") {
                    let manager = FileManager.default
                    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    let directory = root.appendingPathComponent("breadcrumbs")
                    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                    defer { try? manager.removeItem(at: root) }
                    let sentinel = root.appendingPathComponent("outside")
                    let bytes = Data("untouched".utf8)
                    try bytes.write(to: sentinel)
                    try manager.createSymbolicLink(at: directory.appendingPathComponent("link"), withDestinationURL: sentinel)
                    let info = BreadcrumbsInfo(isolated: true)
                    let log = BacktraceBreadcrumbs(directory: directory, info: info)
                    for name in ["", ".", "..", "../outside", "folder/name", "a\\b", "a\0b", "link"] {
                        let settings = BacktraceBreadcrumbSettings(breadcrumbLogFileName: name, breadcrumbTypes: [.manual])
                        log.enableBreadcrumbs(settings)
                        XCTAssertFalse(log.isBreadcrumbsEnabled)
                        XCTAssertFalse(log.addBreadcrumb("rejected"))
                        XCTAssertNil(info.snapshot.file)
                    }
                    XCTAssertEqual(try Data(contentsOf: sentinel), bytes)
                    XCTAssertEqual(try manager.contentsOfDirectory(atPath: directory.path), ["link"])
                }
            }

            context("publishing the crash snapshot") {
                it("publishes only successful cursor changes and stops after shutdown") {
                    let observed = BacktraceBreadcrumbs()
                    let settings = BacktraceBreadcrumbSettings(
                        breadcrumbLogFileName: "scope-\(UUID().uuidString)", breadcrumbTypes: [.manual])
                    let url = try settings.getBreadcrumbLogPath()
                    defer { try? FileManager.default.removeItem(at: url) }
                    var publications = 0
                    observed.scopeDidChange = { publications += 1 }
                    observed.enableBreadcrumbs(settings)
                    let first = try XCTUnwrap(observed.getCurrentBreadcrumbId)
                    XCTAssertEqual(publications, 1)
                    XCTAssertFalse(observed.addBreadcrumb(String(repeating: "x", count: 5000)))
                    XCTAssertEqual(observed.getCurrentBreadcrumbId, first)
                    XCTAssertEqual(publications, 1)
                    XCTAssertTrue(observed.addBreadcrumb("recorded"))
                    XCTAssertEqual(observed.getCurrentBreadcrumbId, first + 1)
                    XCTAssertEqual(publications, 2)
                    XCTAssertTrue(observed.clear())
                    XCTAssertEqual(publications, 3)
                    observed.shutdownForNativeBridge()
                    XCTAssertEqual(publications, 4)
                    XCTAssertFalse(observed.addBreadcrumb("after shutdown"))
                    XCTAssertFalse(observed.clear())
                    XCTAssertEqual(publications, 4)
                }

                it("keeps failed writes out of the file, cursor and publication callback") {
                    let observed = BacktraceBreadcrumbs()
                    let settings = BacktraceBreadcrumbSettings(
                        breadcrumbLogFileName: "blocked-\(UUID().uuidString)", breadcrumbTypes: [.manual])
                    let url = try settings.getBreadcrumbLogPath()
                    // A directory in place of the log file rejects atomic writes even as a privileged user.
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                    defer {
                        observed.disableBreadcrumbs()
                        try? FileManager.default.removeItem(at: url)
                    }
                    var publications = 0
                    observed.scopeDidChange = { publications += 1 }
                    observed.enableBreadcrumbs(settings)
                    let first = try XCTUnwrap(observed.getCurrentBreadcrumbId)
                    XCTAssertFalse(observed.addBreadcrumb("rejected"))
                    XCTAssertFalse(observed.clear())
                    XCTAssertEqual(publications, 1)
                    XCTAssertEqual(observed.getCurrentBreadcrumbId, first)
                    try FileManager.default.removeItem(at: url)
                    XCTAssertTrue(observed.addBreadcrumb("accepted"))
                    XCTAssertEqual(publications, 2)
                    XCTAssertEqual(observed.getCurrentBreadcrumbId, first + 1)
                    let data = try Data(contentsOf: url)
                    let entries = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
                    XCTAssertEqual(entries.compactMap { $0["message"] as? String }, ["accepted"])
                }
            }

            context("breadcrumbs are not enabled") {
                it("fails to add breadcrumb") {
                    breadcrumbs.disableBreadcrumbs()
                    expect { breadcrumbs.isBreadcrumbsEnabled }.to(beFalse())
                    expect { breadcrumbs.getCurrentBreadcrumbId }.to(beNil())
                    expect { breadcrumbs.addBreadcrumb("Breadcrumb submit test") }.to(beFalse())
                    expect { self.readBreadcrumbText() }.toNot(contain("Breadcrumb submit test"))
                }

                it("permanently stops collection for a retained native bridge client") {
                    let shutdownBreadcrumbs = BacktraceBreadcrumbs()
                    shutdownBreadcrumbs.enableBreadcrumbs()

                    shutdownBreadcrumbs.shutdownForNativeBridge()
                    shutdownBreadcrumbs.shutdownForNativeBridge()
                    shutdownBreadcrumbs.enableBreadcrumbs()

                    expect(shutdownBreadcrumbs.isShutdown).to(beTrue())
                    expect(shutdownBreadcrumbs.isBreadcrumbsEnabled).to(beFalse())
                    expect(shutdownBreadcrumbs.addBreadcrumb("ignored after native shutdown")).to(beFalse())
                }
            }
            context("breadcrumbs are enabled") {
                it("fails to add breadcrumb for lower breadcrumb level") {
                    breadcrumbs.enableBreadcrumbs(BacktraceBreadcrumbSettings(breadcrumbLevel: BacktraceBreadcrumbLevel.error))
                    expect { breadcrumbs.allowBreadcrumbsToAdd(.info) }.to(beFalse())
                    expect { breadcrumbs.addBreadcrumb("Info Breadcrumb", level: .info) }.to(beFalse())
                    expect { self.readBreadcrumbText() }.toNot(contain("Info Breadcrumb"))
                }
                it("able to add breadcrumb for higher breadcrumb level") {
                    breadcrumbs.enableBreadcrumbs(BacktraceBreadcrumbSettings(breadcrumbLevel: BacktraceBreadcrumbLevel.error))
                    expect { breadcrumbs.allowBreadcrumbsToAdd(.fatal) }.to(beTrue())
                    expect { breadcrumbs.addBreadcrumb("Fatal Breadcrumb", level: .fatal) }.to(beTrue())
                    let breadcrumbText = self.readBreadcrumbText()
                    expect { breadcrumbText }.toNot(beNil())
                    expect { breadcrumbText }.to(contain("Fatal Breadcrumb"))
                    expect { breadcrumbText }.to(contain("\"level\":\"fatal\""))
                }
                it("Able to add breadcrumbs and they are all added to the breadcrumb file without overflowing") {
                    breadcrumbs.enableBreadcrumbs()
                    expect { breadcrumbs.isBreadcrumbsEnabled }.to(beTrue())
                    expect { BreadcrumbsInfo.currentBreadcrumbsId }.toNot(beNil())
                    expect { breadcrumbs.getCurrentBreadcrumbId }.toNot(beNil())
                    expect { BreadcrumbsInfo.currentBreadcrumbsId }.to(equal(breadcrumbs.getCurrentBreadcrumbId))

                    //  50 iterations won't overflow the file yet
                    for index in 0...50 {
                        expect { breadcrumbs.addBreadcrumb("this is Breadcrumb number \(index)") }.to(beTrue())
                    }

                    let breadcrumbText = self.readBreadcrumbText()
                    for index in 0...50 {
                        expect { breadcrumbText }.to(contain("this is Breadcrumb number \(index)"))
                    }
                }
                it("Able to add breadcrumbs with all possible options (level, type, attributes)") {
                    breadcrumbs.enableBreadcrumbs()

                    expect { breadcrumbs.addBreadcrumb("this is a Breadcrumb ",
                                                       attributes: ["a": "b", "c": "1"],
                                                       type: .navigation,
                                                       level: .fatal) }.to(beTrue())

                    let breadcrumbText = self.readBreadcrumbText()
                    expect { breadcrumbText }.to(contain("this is a Breadcrumb"))
                    expect { breadcrumbText }.to(contain("\"type\":\"navigation\""))
                    expect { breadcrumbText }.to(contain("\"level\":\"fatal\""))
                    expect { breadcrumbText }.to(contain("\"attributes\":{"))
                    expect { breadcrumbText }.to(contain("\"a\":\"b\""))
                    expect { breadcrumbText }.to(contain("\"c\":\"1\""))
                }
                it("Too long breadcrumb (>4kB) gets rejected") {
                    breadcrumbs.enableBreadcrumbs()

                    var text = "this is a Breadcrumb"
                    while text.utf8.count < 4096 {
                        text += text
                    }

                    expect { breadcrumbs.addBreadcrumb(text)}.to(beFalse())

                    let breadcrumbText = self.readBreadcrumbText()
                    expect { breadcrumbText }.notTo(contain("this is a Breadcrumb"))
                }
                it("Again disable breadcrumb") {
                    breadcrumbs.disableBreadcrumbs()
                    expect { breadcrumbs.isBreadcrumbsEnabled }.to(beFalse())
                    expect { breadcrumbs.getCurrentBreadcrumbId }.to(beNil())
                }
            }
            context("rollover and async tests") {
                it("should remove old breadcrumb and add a new one") {
                    let settings = BacktraceBreadcrumbSettings()
                    let maximumNumberOfBreadcrumbs = 4
                    let breadcrumbMessage = "this is test"
                    let breadcrumbLevel = BacktraceBreadcrumbLevel.debug
                    let breadcrumbType =  BacktraceBreadcrumbType.log
                    let breadcrumb: [String: Any] = ["timestamp":  Date().millisecondsSince1970,
                                                     "id": 1,
                                                     "level": breadcrumbLevel.description,
                                                     "type": breadcrumbType.description,
                                                     "message": breadcrumbMessage]
                    
                    let breadcrumbJsonData = try JSONSerialization.data(withJSONObject: breadcrumb)
                    let breadcrumbJsonString = String(data: breadcrumbJsonData, encoding: .utf8)
                    let breadcrumbSize = breadcrumbJsonString!.count
                    
                    
                    settings.maxQueueFileSizeBytes = breadcrumbSize * maximumNumberOfBreadcrumbs + maximumNumberOfBreadcrumbs
                    breadcrumbs.enableBreadcrumbs(settings)
                    
                    for index in (0...maximumNumberOfBreadcrumbs) {
                        _ = breadcrumbs.addBreadcrumb("\(breadcrumbMessage)\(index)", type: breadcrumbType, level: breadcrumbLevel)
                    }
                    
                    // expect to clean up the file
                    _ = breadcrumbs.addBreadcrumb("\(breadcrumbMessage)cleanup", type: breadcrumbType, level: breadcrumbLevel)
                    let breadcrumbText = self.readBreadcrumbText()
                    expect { breadcrumbText }.notTo(contain("\(breadcrumbMessage)0"))
                    expect { breadcrumbText }.to(contain("\(breadcrumbMessage)cleanup"))
                }
                
                it("rolls over after enough breadcrumbs are added to get to the maximum file size") {
                    let settings = BacktraceBreadcrumbSettings()
                    settings.maxQueueFileSizeBytes = 32 * 1024
                    breadcrumbs.enableBreadcrumbs(settings)

                    let group = DispatchGroup()

                    // intentionally write over allowed bytes, causing the file to overflow and rotate
                    var writeIndex = 0
                    while writeIndex < 1000 {
                        _ = "this is Breadcrumb number \(writeIndex)"
                        writeIndex += 1
                    }

                    group.wait()

                    let breadcrumbText = self.readBreadcrumbText()!

                    // Not very scientific, but this is apparently when the file wraps
                    let wrapIndex = 742
                    for readIndex in 0...wrapIndex {
                        // should have been rolled away
                        expect { breadcrumbText }.toNot(contain("\"this is Breadcrumb number \(readIndex)\""))
                    }

                    var matches = 0
                    if writeIndex < wrapIndex {
                        fail("\(writeIndex) is smaller than \(wrapIndex)")
                    } else {
                        for readIndex in wrapIndex...writeIndex {
                            let match = breadcrumbText.contains("\"this is Breadcrumb number \(readIndex)\"")
                            if match {
                                matches += 1
                            }
                        }

                        let attr = try FileManager.default.attributesOfItem(atPath: self.breadcrumbLogPath(false))
                        let fileSize = attr[FileAttributeKey.size] as? Int
                        let requestedSize = settings.maxQueueFileSizeBytes
                        expect { fileSize }.to(beLessThanOrEqualTo(requestedSize))
                    }
                }
            }
        }
        describe("BacktraceNotificationObserver") {
            let backtraceBreadcrumbs = BacktraceBreadcrumbs()

            afterEach {
                _ = backtraceBreadcrumbs.clear()
                backtraceBreadcrumbs.disableBreadcrumbs()
            }
            context("when notifications are enabled") {
                it("notification startObserving called for each observer") {
                    let backtraceObserverMock1 = BacktraceObserverMock()
                    let backtraceObserverMock2 = BacktraceObserverMock()
                    BacktraceNotificationObserver(breadcrumbs: backtraceBreadcrumbs, handlerDelegates: [
                        backtraceObserverMock1,
                        backtraceObserverMock2]).enableNotificationObserver()

                    expect { backtraceObserverMock1.startObservingCalled }.to(beTrue())
                    expect { backtraceObserverMock2.startObservingCalled }.to(beTrue())
                }

                it("notification stopObserving called for each observer") {
                    let backtraceObserverMock1 = BacktraceObserverMock()
                    let backtraceObserverMock2 = BacktraceObserverMock()
                    let observer = BacktraceNotificationObserver(
                        breadcrumbs: backtraceBreadcrumbs,
                        handlerDelegates: [backtraceObserverMock1, backtraceObserverMock2])
                    observer.enableNotificationObserver()

                    observer.disableNotificationObserver()

                    expect(backtraceObserverMock1.stopObservingCalled).to(beTrue())
                    expect(backtraceObserverMock2.stopObservingCalled).to(beTrue())
                    expect(backtraceObserverMock1.delegate).to(beNil())
                    expect(backtraceObserverMock2.delegate).to(beNil())
                }
            }
#if os(iOS) && !targetEnvironment(macCatalyst)
            describe("when iOS notifications update") {
                context("for memory warning notification") {
                    it("iOS breadcrumb added") {
                        backtraceBreadcrumbs.enableBreadcrumbs()

                        // Simulate memory event:
                        // https://stackoverflow.com/questions/4717138/ios-development-how-can-i-induce-low-memory-warnings-on-device
                        // Can't seem to control much of the levels (warning vs fatal, etc), so we just test the warning level
                        UIControl().sendAction(Selector(("_performMemoryWarning")), to: UIApplication.shared, for: nil)

                        expect { self.readBreadcrumbText() }.toEventually(contain("Warning level memory pressure event"))
                    }
                }

                context("for orientation notification") {
                    class OverriddenOrientationNotificationObsrvr: BacktraceOrientationNotificationObserver {
                        var mockOrientation: UIDeviceOrientation?

                        override var orientation: UIDeviceOrientation { mockOrientation ?? super.orientation }
                    }

                    it("iOS breadcrumb added") {
                        backtraceBreadcrumbs.enableBreadcrumbs()

                        let backtraceObserver = OverriddenOrientationNotificationObsrvr()

                        let backtraceNotificationObserver = BacktraceNotificationObserver(breadcrumbs: backtraceBreadcrumbs,
                                                      handlerDelegates: [backtraceObserver])
                        backtraceNotificationObserver.enableNotificationObserver()

                        NotificationCenter.default.post(name: UIDevice.orientationDidChangeNotification,
                                                        object: nil)

                        expect { self.readBreadcrumbText() }.toNot(contain("Orientation changed"))

                        backtraceObserver.mockOrientation = UIDeviceOrientation.landscapeLeft
                        NotificationCenter.default.post(name: UIDevice.orientationDidChangeNotification,
                                                        object: nil)

                        expect { self.readBreadcrumbText() }.to(contain("Orientation changed"))
                        expect { self.readBreadcrumbText() }.to(contain("\"orientation\":\"landscape\""))

                        backtraceObserver.mockOrientation = UIDeviceOrientation.portraitUpsideDown
                        NotificationCenter.default.post(name: UIDevice.orientationDidChangeNotification,
                                                        object: nil)

                        expect { self.readBreadcrumbText() }.to(contain("\"orientation\":\"portrait\""))
                    }

                    it("same breadcrumb in row not allow to add") {
                        backtraceBreadcrumbs.enableBreadcrumbs()

                        let backtraceObserver = OverriddenOrientationNotificationObsrvr()

                        let backtraceNotificationObserver = BacktraceNotificationObserver(breadcrumbs: backtraceBreadcrumbs,
                                                      handlerDelegates: [backtraceObserver])
                        backtraceNotificationObserver.enableNotificationObserver()

                        backtraceObserver.mockOrientation = UIDeviceOrientation.portrait
                        NotificationCenter.default.post(name: UIDevice.orientationDidChangeNotification,
                                                        object: nil)

                        var breadcrumbsText = self.readBreadcrumbText()
                        var count = self.countOccurrencesOfSubstring(str: breadcrumbsText,
                                                                substr: "\"orientation\":\"portrait\"")
                        expect { count }.to(equal(1))

                        backtraceObserver.mockOrientation = UIDeviceOrientation.portrait
                        NotificationCenter.default.post(name: UIDevice.orientationDidChangeNotification,
                                                        object: nil)

                        breadcrumbsText = self.readBreadcrumbText()
                        count = self.countOccurrencesOfSubstring(str: breadcrumbsText,
                                                                substr: "\"orientation\":\"portrait\"")
                        expect { count }.toNot(equal(2))
                    }
                }

                context("for battery state notification") {
                    // On simulator, we don't expected an actual batteryLevel according to:
                    // https://stackoverflow.com/questions/11801523/ios-how-to-get-correctly-battery-level
                    // So, override and set it manually
                    class OverriddenBatteryNotificationObserver: BacktraceBatteryNotificationObserver {
                        var mockBatteryLevel: Float?
                        var mockBatteryState: UIDevice.BatteryState?

                        override var batteryLevel: Float { mockBatteryLevel ?? super.batteryLevel }
                        override var batteryState: UIDevice.BatteryState { mockBatteryState ?? super.batteryState }
                    }

                    it("iOS breadcrumb added") {
                        let backtraceObserver = OverriddenBatteryNotificationObserver()

                        backtraceBreadcrumbs.enableBreadcrumbs()

                        let backtraceNotificationObserver = BacktraceNotificationObserver(breadcrumbs: backtraceBreadcrumbs,
                                                      handlerDelegates: [backtraceObserver])
                        backtraceNotificationObserver.enableNotificationObserver()

                        NotificationCenter.default.post(name: UIDevice.batteryLevelDidChangeNotification,
                                                        object: nil)
                        expect { self.readBreadcrumbText() }.to(contain("Unknown battery level"))

                        backtraceObserver.mockBatteryLevel = 0.25
                        backtraceObserver.mockBatteryState = UIDevice.BatteryState.charging
                        NotificationCenter.default.post(name: UIDevice.batteryLevelDidChangeNotification,
                                                        object: nil)
                        expect { self.readBreadcrumbText() }.to(contain("Charging battery level: 25.0%"))

                        backtraceObserver.mockBatteryLevel = 0.5
                        backtraceObserver.mockBatteryState = UIDevice.BatteryState.unplugged
                        NotificationCenter.default.post(name: UIDevice.batteryLevelDidChangeNotification,
                                                        object: nil)
                        expect { self.readBreadcrumbText() }.to(contain("Unplugged battery level: 50.0%"))

                        backtraceObserver.mockBatteryLevel = 1
                        backtraceObserver.mockBatteryState = UIDevice.BatteryState.full
                        NotificationCenter.default.post(name: UIDevice.batteryLevelDidChangeNotification,
                                                        object: nil)
                        expect { self.readBreadcrumbText() }.to(contain("Full battery level: 100.0%"))
                    }

                    it("same breadcrumb in row not allow to add") {
                        let backtraceObserver = OverriddenBatteryNotificationObserver()

                        backtraceBreadcrumbs.enableBreadcrumbs()

                        let backtraceNotificationObserver = BacktraceNotificationObserver(breadcrumbs: backtraceBreadcrumbs,
                                                      handlerDelegates: [backtraceObserver])
                        backtraceNotificationObserver.enableNotificationObserver()

                        backtraceObserver.mockBatteryLevel = 1
                        backtraceObserver.mockBatteryState = UIDevice.BatteryState.full
                        NotificationCenter.default.post(name: UIDevice.batteryLevelDidChangeNotification,
                                                        object: nil)
                        var breadcrumbsText = self.readBreadcrumbText()
                        var count = self.countOccurrencesOfSubstring(str: breadcrumbsText,
                                                                substr: "Full battery level: 100.0%")
                        expect { count }.to(equal(1))

                        backtraceObserver.mockBatteryLevel = 1
                        backtraceObserver.mockBatteryState = UIDevice.BatteryState.full
                        NotificationCenter.default.post(name: UIDevice.batteryLevelDidChangeNotification,
                                                        object: nil)
                        breadcrumbsText = self.readBreadcrumbText()
                        count = self.countOccurrencesOfSubstring(str: breadcrumbsText,
                                                                substr: "Full battery level: 100.0%")
                        expect { count }.toNot(equal(2))
                    }
                }

                context("for app state notification") {
                    it("iOS breadcrumb added") {
                        backtraceBreadcrumbs.enableBreadcrumbs()

                        NotificationCenter.default.post(name: Application.willEnterForegroundNotification,
                                                        object: nil)

                        expect { self.readBreadcrumbText() }.to(contain("Application will enter in foreground"))

                        NotificationCenter.default.post(name: Application.didEnterBackgroundNotification,
                                                        object: nil)

                        expect { self.readBreadcrumbText() }.to(contain("Application did enter in background"))
                    }

                    it("same breadcrumb in row not allow to add") {
                        backtraceBreadcrumbs.enableBreadcrumbs()

                        NotificationCenter.default.post(name: Application.didEnterBackgroundNotification,
                                                        object: nil)
                        var breadcrumbsText = self.readBreadcrumbText()
                        var count = self.countOccurrencesOfSubstring(str: breadcrumbsText,
                                                                substr: "Application did enter in background")
                        expect { count }.to(equal(1))

                        NotificationCenter.default.post(name: Application.didEnterBackgroundNotification,
                                                        object: nil)
                        breadcrumbsText = self.readBreadcrumbText()
                        count = self.countOccurrencesOfSubstring(str: breadcrumbsText,
                                                                substr: "Application did enter in background")
                        expect { count }.toNot(equal(2))
                    }
                }
                
                context("iOS call incoming/outgoing") {
                    it("iOS breadcrumb added") {
                        class OverriddenCallNotificationObserver: BacktraceCallNotificationObserver {
                            var mockIsOutgoingCall: Bool?
                            var mockHasConnectedCall: Bool?
                            var mockHasEndedCall: Bool?

                            override var isOutgoingCall: Bool { mockIsOutgoingCall ?? super.isOutgoingCall }
                            override var hasConnectedCall: Bool { mockHasConnectedCall ?? super.hasConnectedCall }
                            override var hasEndedCall: Bool { mockHasEndedCall ?? super.hasEndedCall }
                        }

                        let backtraceObserver = OverriddenCallNotificationObserver()

                        backtraceBreadcrumbs.enableBreadcrumbs()

                        let backtraceNotificationObserver = BacktraceNotificationObserver(breadcrumbs: backtraceBreadcrumbs,
                                                      handlerDelegates: [backtraceObserver])
                        backtraceNotificationObserver.enableNotificationObserver()

                        backtraceObserver.mockIsOutgoingCall = false
                        backtraceObserver.mockHasConnectedCall = false
                        backtraceObserver.mockHasEndedCall = false
                        backtraceObserver.callStateChanged()
                        expect { self.readBreadcrumbText() }.toEventually(contain("Incoming call ringing."))

                        backtraceObserver.mockHasConnectedCall = true
                        backtraceObserver.callStateChanged()
                        expect { self.readBreadcrumbText() }.toEventually(contain("Incoming call in process."))

                        backtraceObserver.mockHasEndedCall = true
                        backtraceObserver.callStateChanged()
                        expect { self.readBreadcrumbText() }.toEventually(contain("Incoming call ended."))

                        backtraceObserver.mockIsOutgoingCall = true
                        backtraceObserver.mockHasConnectedCall = false
                        backtraceObserver.mockHasEndedCall = false
                        backtraceObserver.callStateChanged()
                        expect { self.readBreadcrumbText() }.toEventually(contain("Detect a dialing outgoing call."))

                        backtraceObserver.mockHasConnectedCall = true
                        backtraceObserver.callStateChanged()
                        expect { self.readBreadcrumbText() }.toEventually(contain("Outgoing call in process."))

                        backtraceObserver.mockHasEndedCall = true
                        backtraceObserver.callStateChanged()
                        expect { self.readBreadcrumbText() }.toEventually(contain("Outgoing call ended."))
                    }
                }

            }
#elseif os(macOS)
            describe("when macOS notifications update") {
                context("for memory warning notification") {
                    class OverriddenMemoryNotificationObserver: BacktraceMemoryNotificationObserver {
                        var mockMemoryPressureEvent: DispatchSource.MemoryPressureEvent?

                        override var memoryPressureEvent: DispatchSource.MemoryPressureEvent? {
                            mockMemoryPressureEvent ?? super.memoryPressureEvent
                        }
                    }

                    it("macOS breadcrumb added") {

                        let backtraceObserver = OverriddenMemoryNotificationObserver()

                        backtraceBreadcrumbs.enableBreadcrumbs()

                        let backtraceNotificationObserver = BacktraceNotificationObserver(breadcrumbs: backtraceBreadcrumbs,
                                                      handlerDelegates: [backtraceObserver])
                        backtraceNotificationObserver.enableNotificationObserver()

                        backtraceObserver.mockMemoryPressureEvent = .warning
                        backtraceObserver.memoryPressureEventHandler()

                        expect { self.readBreadcrumbText() }.toEventually(contain("Warning level memory pressure event"))

                        backtraceObserver.mockMemoryPressureEvent = .critical
                        backtraceObserver.memoryPressureEventHandler()

                        expect { self.readBreadcrumbText() }.toEventually(contain("Critical level memory pressure event"))
                    }

                    it("same breadcrumb in row not allow to add") {
                        let backtraceObserver = OverriddenMemoryNotificationObserver()

                        backtraceBreadcrumbs.enableBreadcrumbs()

                        let backtraceNotificationObserver = BacktraceNotificationObserver(breadcrumbs: backtraceBreadcrumbs,
                                                      handlerDelegates: [backtraceObserver])
                        backtraceNotificationObserver.enableNotificationObserver()

                        backtraceObserver.mockMemoryPressureEvent = .warning
                        backtraceObserver.memoryPressureEventHandler()

                        var breadcrumbsText = self.readBreadcrumbText()
                        var count = self.countOccurrencesOfSubstring(str: breadcrumbsText,
                                                                substr: "Warning level memory pressure event")
                        expect { count }.to(equal(1))

                        backtraceObserver.mockMemoryPressureEvent = .warning
                        backtraceObserver.memoryPressureEventHandler()
                        breadcrumbsText = self.readBreadcrumbText()
                        count = self.countOccurrencesOfSubstring(str: breadcrumbsText, substr: "Warning level memory pressure event")
                        expect { count }.toNot(equal(2))
                    }
                }

                context("for battery state notification") {
                    class OverriddenBatteryNotificationObserver: BacktraceBatteryNotificationObserver {

                        var isMockCharging: Bool?
                        var mockBatteryLevel: Int?

                        override var isCharging: Bool? {
                            return isMockCharging ?? super.isCharging
                        }

                        override var batteryLevel: Int? {
                            return mockBatteryLevel ?? super.batteryLevel
                        }
                    }

                    it("macOS breadcrumb added") {
                        let backtraceObserver = OverriddenBatteryNotificationObserver()

                        backtraceBreadcrumbs.enableBreadcrumbs()

                        let backtraceNotificationObserver = BacktraceNotificationObserver(breadcrumbs: backtraceBreadcrumbs,
                                                      handlerDelegates: [backtraceObserver])
                        backtraceNotificationObserver.enableNotificationObserver()

                        backtraceObserver.isMockCharging = true
                        backtraceObserver.mockBatteryLevel = 50
                        backtraceObserver.powerSourceChanged()

                        expect { self.readBreadcrumbText() }.toEventually(contain("charging battery level : 50%"))

                        backtraceObserver.isMockCharging = false
                        backtraceObserver.mockBatteryLevel = 74
                        backtraceObserver.powerSourceChanged()

                        expect { self.readBreadcrumbText() }.toEventually(contain("unplugged battery level : 74%"))
                    }

                    it("same breadcrumb in row not allow to add") {
                        let backtraceObserver = OverriddenBatteryNotificationObserver()

                        backtraceBreadcrumbs.enableBreadcrumbs()

                        let backtraceNotificationObserver = BacktraceNotificationObserver(breadcrumbs: backtraceBreadcrumbs,
                                                      handlerDelegates: [backtraceObserver])
                        backtraceNotificationObserver.enableNotificationObserver()

                        backtraceObserver.isMockCharging = true
                        backtraceObserver.mockBatteryLevel = 50
                        backtraceObserver.powerSourceChanged()

                        var breadcrumbsText = self.readBreadcrumbText()
                        var count = self.countOccurrencesOfSubstring(str: breadcrumbsText, substr: "charging battery level : 50%")
                        expect { count }.to(equal(1))

                        backtraceObserver.isMockCharging = true
                        backtraceObserver.mockBatteryLevel = 50
                        backtraceObserver.powerSourceChanged()
                        breadcrumbsText = self.readBreadcrumbText()
                        count = self.countOccurrencesOfSubstring(str: breadcrumbsText, substr: "charging battery level : 50%")
                        expect { count }.toNot(equal(2))
                    }
                }
            }
#endif
        }
    }

    func countOccurrencesOfSubstring(str: String?, substr: String) -> Int {
        guard let str = str else {
            return 0
        }
        return { $0.isEmpty ? 0 : $0.count - 1 }( str.components(separatedBy: substr))
    }
}
