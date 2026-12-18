import Foundation
import XCTest
import CrashReporter
@testable import Backtrace

final class BacktraceStorageTests: XCTestCase {
    private let manager = FileManager.default
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let credentials = BacktraceCredentials(endpoint: URL(string: "https://example.invalid")!, token: "")

    override func tearDownWithError() throws {
        if manager.fileExists(atPath: base.path) { try manager.removeItem(at: base) }
        try super.tearDownWithError()
    }

    private func store(_ name: String) throws -> BacktraceStorage {
        try BacktraceStorage(root: base.appendingPathComponent(name, isDirectory: true))
    }

    private func reporter(_ storage: BacktraceStorage, native: BacktraceCrashReporter) throws -> BacktraceReporter {
        XCTAssertTrue(try BacktraceCrashReporter.resolve(native, storage: storage) === native)
        let api = BacktraceApi(credentials: credentials, reportsPerMin: 30)
        return try BacktraceReporter(reporter: native, api: api, dbSettings: BacktraceDatabaseSettings(),
                                     oomMode: .full, storage: storage, networkAvailabilityCheck: { false })
    }

    func testDefaultAndConfiguredLocationsAreSelectedAtConstruction() throws {
        let config = BacktraceClientConfiguration(credentials: credentials)
        XCTAssertNil(config.storageDirectory)
        let first = base.appendingPathComponent("first")
        let second = base.appendingPathComponent("second")
        config.storageDirectory = first
        // Suppress handler installation and startup transport, retaining the actual client construction path.
        let client = try BacktraceClient(configuration: config, suppliedReporter: nil,
                                         debugger: AttachedDebuggerCheckerMock.self)
        defer { client.shutdownForNativeBridge() }
        config.storageDirectory = second
        XCTAssertTrue(manager.fileExists(atPath: first.appendingPathComponent("database/Model.sqlite").path))
        for name in ["database", "metadata", "breadcrumbs", "native-crashes"] {
            let child = first.appendingPathComponent(name, isDirectory: true)
            XCTAssertTrue(try child.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        }
#if os(iOS) || os(macOS) || targetEnvironment(macCatalyst)
        client.enableBreadcrumbs(BacktraceBreadcrumbSettings(breadcrumbLogFileName: "log", breadcrumbTypes: [.manual]))
        XCTAssertTrue(client.addBreadcrumb("first-only"))
        let log = try String(contentsOf: first.appendingPathComponent("breadcrumbs/log"), encoding: .utf8)
        XCTAssertTrue(log.contains("first-only"))
#endif
        XCTAssertFalse(manager.fileExists(atPath: second.path))
    }

    func testInvalidLocationFailsWithoutFallingBackToDefaults() throws {
        let config = BacktraceClientConfiguration(credentials: credentials)
        let file = base.appendingPathComponent("file")
        try manager.createDirectory(at: base, withIntermediateDirectories: true)
        try Data([42]).write(to: file)
        for url in [URL(string: "https://example.invalid/path")!, URL(string: "file://host/path")!,
                    URL(fileURLWithPath: "/"), file, base.appendingPathComponent("../other"),
                    URL(string: "file:///tmp/store?ignored")!] {
            config.storageDirectory = url
            XCTAssertThrowsError(try BacktraceClient(configuration: config, suppliedReporter: nil,
                                                      debugger: AttachedDebuggerCheckerMock.self))
        }
        XCTAssertEqual(try Data(contentsOf: file), Data([42]))
    }

    func testRejectsRedirectedStoreAndChildPaths() throws {
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        for child in ["", "metadata", "native-crashes", "database", "breadcrumbs", "database/Model.sqlite",
                      "database/Model.sqlite.backtrace.lock", "metadata/live_report.plist",
                      "database/BacktraceReportMetadata/PendingMetadata", "database/BacktraceReportMetadata/DeadLetters",
                      "database/BacktraceReportMetadata/PersistedRowDeadLetters"] {
            let root = base.appendingPathComponent(UUID().uuidString)
            let link = child.isEmpty ? root : root.appendingPathComponent(child)
            try manager.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: link, withDestinationURL: outside)
            XCTAssertThrowsError(try BacktraceStorage(root: root), child)
        }
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    func testMetadataCannotFollowAnotherStoresLinksOrRemoveDirectories() throws {
        let first = try store("first")
        let other = try store("other")
        let name = UUID().uuidString
        try AttributesStorage.store(["origin": "first"], fileName: name, directoryUrl: first.metadata)
        let target = first.metadata.appendingPathComponent(name + ".plist")
        let link = other.metadata.appendingPathComponent(name + ".plist")
        try manager.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try AttributesStorage.retrieve(fileName: name, directoryUrl: other.metadata))
        XCTAssertThrowsError(try AttributesStorage.remove(fileName: name, directoryUrl: other.metadata))
        XCTAssertEqual(try AttributesStorage.retrieve(fileName: name, directoryUrl: first.metadata)["origin"] as? String,
                       "first")
        let folder = other.metadata.appendingPathComponent("oom_report.plist")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let sentinel = folder.appendingPathComponent("untouched")
        try Data([42]).write(to: sentinel)
        XCTAssertThrowsError(try store("other"))
        XCTAssertThrowsError(try AttributesStorage.remove(fileName: "oom_report", directoryUrl: other.metadata))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data([42]))
    }

    func testInjectedReporterMustUseTheConfiguredCrashDirectory() throws {
        let selected = try store("selected")
        let native = try BacktraceCrashReporter.resolve(storage: selected)
        let config = BacktraceClientConfiguration(credentials: credentials)
        config.storageDirectory = base.appendingPathComponent("different")
        XCTAssertThrowsError(try BacktraceClient(configuration: config, suppliedReporter: native,
                                                  debugger: AttachedDebuggerCheckerMock.self))
        XCTAssertFalse(native.handlerInstallationAttempted)
        let unexpected = try XCTUnwrap(config.storageDirectory).appendingPathComponent("database/Model.sqlite")
        XCTAssertFalse(manager.fileExists(atPath: unexpected.path))
        let nested = selected.crashes.appendingPathComponent("other")
        let options = try XCTUnwrap(PLCrashReporterConfig(signalHandlerType: .BSD, symbolicationStrategy: [],
                                                          basePath: nested.path))
        XCTAssertThrowsError(try BacktraceCrashReporter.resolve(BacktraceCrashReporter(config: options), storage: selected))
        config.storageDirectory = selected.root
        let client = try BacktraceClient(configuration: config, suppliedReporter: native,
                                         debugger: AttachedDebuggerCheckerMock.self)
        client.shutdownForNativeBridge()
        XCTAssertFalse(native.handlerInstallationAttempted)
    }

    func testPendingIngestionAndPurgeUseOnlyTheSelectedStore() throws {
        let first = try store("first")
        let second = try store("second")
        for location in [first, second] {
            try AttributesStorage.store(["origin": location.root.lastPathComponent],
                                        fileName: "live_report", directoryUrl: location.metadata)
            let input = location.root.appendingPathComponent("example.txt")
            try Data(location.root.lastPathComponent.utf8).write(to: input)
            try AttachmentsStorage.store([input], fileName: "live_report", directoryUrl: location.metadata)
            let oom = BacktraceOomStorage(storage: location)
            oom.reportAttributes = ["origin": location.root.lastPathComponent]
            try Data([9]).write(to: XCTUnwrap(oom.oomFileURL))
        }
        let config = PLCrashReporterConfig(signalHandlerType: .BSD, symbolicationStrategy: [], basePath: first.crashes.path)
        let native = try XCTUnwrap(PLCrashReporter(configuration: config))
        let wrapper = BacktraceCrashReporter(reporter: native)
        let pending = URL(fileURLWithPath: try XCTUnwrap(native.crashReportPath()))
        let data = try wrapper.generateLiveReport(attributes: [:]).reportData
        try manager.createDirectory(at: pending.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: pending)
        let receiver = try reporter(first, native: wrapper)
        defer { receiver.shutdown() }
        XCTAssertTrue(wrapper.hasPendingCrashes())
        try receiver.handlePendingCrashes()
        XCTAssertFalse(wrapper.hasPendingCrashes())
        let row = try XCTUnwrap(receiver.repository.getInitialSubmission(count: 2).first)
        XCTAssertEqual(row.attributes["origin"] as? String, "first")
        let saved = try XCTUnwrap(row.attachmentPaths.first)
        XCTAssertTrue(saved.hasPrefix(first.database.path + "/"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: saved)), Data("first".utf8))
        XCTAssertThrowsError(try AttributesStorage.retrieve(fileName: "live_report", directoryUrl: first.metadata))
        XCTAssertThrowsError(try AttachmentsStorage.retrieve(fileName: "live_report", directoryUrl: first.metadata))
        XCTAssertNil(BacktraceOomStorage(storage: first).reportAttributes)
        XCTAssertEqual(try AttributesStorage.retrieve(fileName: "live_report", directoryUrl: second.metadata)["origin"] as? String,
                       "second")
        XCTAssertEqual(try AttachmentsStorage.retrieve(fileName: "live_report", directoryUrl: second.metadata).count, 1)
        XCTAssertEqual(BacktraceOomStorage(storage: second).reportAttributes?["origin"] as? String, "second")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(BacktraceOomStorage(storage: second).oomFileURL)), Data([9]))
    }

    func testMemoryWarningAndShutdownCannotClearAnotherSession() throws {
        let first = try store("one")
        let second = try store("two")
        let firstReporter = try reporter(first, native: BacktraceCrashReporter.resolve(storage: first))
        let secondReporter = try reporter(second, native: BacktraceCrashReporter.resolve(storage: second))
        defer {
            firstReporter.shutdown()
            secondReporter.shutdown()
        }
        for owner in [firstReporter, secondReporter] {
            let root = try XCTUnwrap(owner.storage?.root)
            let input = root.appendingPathComponent("input.txt")
            try Data(root.lastPathComponent.utf8).write(to: input)
            owner.attributes = ["source": root.lastPathComponent]
            owner.attachments = [input]
            owner.backtraceOomWatcher.handleLowMemoryWarning()
            owner.backtraceOomWatcher.flushQueue()
        }
        let left = BacktraceOomStorage(storage: first)
        let right = BacktraceOomStorage(storage: second)
        XCTAssertEqual(left.reportAttributes?["source"] as? String, "one")
        XCTAssertEqual(right.reportAttributes?["source"] as? String, "two")
        try assertBookmark(left, belongsTo: first)
        let original = try Data(contentsOf: XCTUnwrap(right.oomFileURL))
        firstReporter.backtraceOomWatcher.shutdown()
        XCTAssertNil(left.reportAttributes)
        XCTAssertNil(left.reportAttachments)
        XCTAssertFalse(manager.fileExists(atPath: try XCTUnwrap(left.oomFileURL).path))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(right.oomFileURL)), original)
        XCTAssertEqual(right.reportAttributes?["source"] as? String, "two")
        try assertBookmark(right, belongsTo: second)
    }

    private func assertBookmark(_ oom: BacktraceOomStorage, belongsTo store: BacktraceStorage) throws {
        let bookmark = try XCTUnwrap(oom.reportAttachments?.first)
        let expected = store.root.appendingPathComponent("input.txt")
        XCTAssertEqual(bookmark.resolvingSymlinksInPath().path, expected.resolvingSymlinksInPath().path)
        XCTAssertEqual(try Data(contentsOf: bookmark), Data(store.root.lastPathComponent.utf8))
    }
}
