import Foundation
import XCTest
import CrashReporter
@testable import Backtrace

final class BacktraceNativeOwnershipTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testContainerMoveRepairsPendingAttachmentsBeforeOrphanCleanup() throws {
        typealias Store = PersistentRepository<BacktraceReport>
        let manager = FileManager.default
        let homes = directory.appendingPathComponent("Containers/Data/Application")
        let old = homes.appendingPathComponent(UUID().uuidString)
        let new = homes.appendingPathComponent(UUID().uuidString)
        let support = "Library/Application Support"
        let input = directory.appendingPathComponent("source.txt")
        let original = Data("capture".utf8)
        try original.write(to: input)
        let payload = try BacktraceCrashReporter().generateLiveReport(attributes: [:]).reportData
        let pending = try BacktraceReport(pendingReport: payload, attributes: ["session": "old"], attachmentPaths: [input.path])
        let writer = try Store(settings: BacktraceDatabaseSettings(), storeDirectoryUrl: old.appendingPathComponent(support))
        try writer.savePending(pending)
        try writer.promoteAfterSourcePurge(pending)
        let path = try XCTUnwrap(pending.attachmentPaths.first)
        writer.shutdownForNativeBridge()
        try manager.moveItem(at: old, to: new)
        try Data("changed".utf8).write(to: input)
        let moved = path.replacingOccurrences(of: old.path, with: new.path)
        let location = new.appendingPathComponent(support)
        XCTAssertThrowsError(try Store(settings: BacktraceDatabaseSettings(),
                                       contextSave: { _ in throw CocoaError(.fileWriteUnknown) },
                                       storeDirectoryUrl: location))
        XCTAssertTrue(manager.fileExists(atPath: moved))
        // Open twice to cover both initial migration and subsequent startup with the committed path.
        for _ in 0..<2 {
            let reader = try Store(settings: BacktraceDatabaseSettings(), storeDirectoryUrl: location)
            defer { reader.shutdownForNativeBridge() }
            let rows = try reader.getInitialSubmission(count: 2)
            XCTAssertEqual(rows.map(\.identifier), [pending.identifier])
            let row = try XCTUnwrap(rows.first)
            XCTAssertEqual(row.reportData, payload)
            XCTAssertEqual(row.attributes["session"] as? String, "old")
            XCTAssertEqual(row.attachmentPaths, [moved])
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: moved)), original)
        }
    }

    func testContainerRelocationRejectsForeignAndUnsafePaths() throws {
        let homes = directory.appendingPathComponent("Containers/Data/Application")
        let old = homes.appendingPathComponent(UUID().uuidString)
        let new = homes.appendingPathComponent(UUID().uuidString)
        let store = try RepositoryAttachmentStore(
            databaseUrl: new.appendingPathComponent("Library/Application Support/Model.sqlite"))
        let owner = UUID()
        let folder = store.rootUrl.appendingPathComponent(owner.uuidString).appendingPathComponent(UUID().uuidString)
        let file = folder.appendingPathComponent("0-file")
        let saved = file.path.replacingOccurrences(of: new.path, with: old.path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("sample".utf8).write(to: file)
        XCTAssertEqual(try store.relocatedPath(saved, reportIdentifier: owner), file.path)
        XCTAssertEqual(try store.relocatedPath(saved, reportIdentifier: UUID()), saved)
        for invalid in [saved.replacingOccurrences(of: old.lastPathComponent, with: "not-a-container"),
                        saved.replacingOccurrences(of: "/Containers/", with: "/External/"),
                        saved.replacingOccurrences(of: folder.lastPathComponent, with: UUID().uuidString),
                        saved.replacingOccurrences(of: "/0-file", with: "/../0-file")] {
            XCTAssertEqual(try store.relocatedPath(invalid, reportIdentifier: owner), invalid)
        }
        let link = folder.appendingPathComponent("1-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let reference = saved.replacingOccurrences(of: "0-file", with: "1-link")
        XCTAssertEqual(try store.relocatedPath(reference, reportIdentifier: owner), reference)
    }

    func testSessionAndAttachmentRecoveryWithoutCrashCallbacks() throws {
        let writer = BacktraceCrashSnapshot(directory: directory)
        let id = try XCTUnwrap(BacktraceCrashSnapshot.identifier(writer.marker))
        let file = directory.appendingPathComponent("payload.bin")
        try Data([0, 4, 255]).write(to: file)
        writer.prepare(attributes: ["user": "original"], attachments: [file])
        writer.activate(preservingPendingSource: false)
        let reader = BacktraceCrashSnapshot(directory: directory)
        let recovered = reader.recover(id)
        XCTAssertEqual(recovered.attributes["user"] as? String, "original")
        XCTAssertEqual(recovered.paths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }, [file.resolvingSymlinksInPath()])
        XCTAssertEqual(reader.recover(UUID()).paths, [])
        XCTAssertNil(reader.recover(UUID()).attributes["user"])
    }

    func testRealPLCrashMarkerRestoresTheOriginatingSession() throws {
        let old = BacktraceCrashSnapshot(directory: directory)
        old.prepare(attributes: ["source": "A"], attachments: [])
        old.activate(preservingPendingSource: false)
        let native = try XCTUnwrap(PayloadReporter(configuration: PLCrashReporterConfig(signalHandlerType: .BSD, symbolicationStrategy: [])))
        native.customData = old.marker
        let next = BacktraceCrashSnapshot(directory: directory)
        next.prepare(attributes: ["source": "D"], attachments: [])
        next.activate(preservingPendingSource: true)
        let wrapper = BacktraceCrashReporter(reporter: native, snapshot: next)
        let captured = try wrapper.generateLiveReport(attributes: [:])
        let recovered = try wrapper.recoverPendingReport(data: captured.reportData)
        XCTAssertEqual(recovered.attributes["source"] as? String, "A")
        XCTAssertEqual(recovered.reportData, captured.reportData)
    }

    func testCustomCrashStoresIsolatePublicationCleanupAndRecovery() throws {
        let first = try XCTUnwrap(PayloadReporter(configuration: PLCrashReporterConfig(
            signalHandlerType: .BSD, symbolicationStrategy: [], basePath: directory.appendingPathComponent("one").path)))
        let second = try XCTUnwrap(PayloadReporter(configuration: PLCrashReporterConfig(
            signalHandlerType: .BSD, symbolicationStrategy: [], basePath: directory.appendingPathComponent("two").path)))
        let writer = BacktraceCrashSnapshot(crashReportPath: first.crashReportPath())
        writer.prepare(attributes: ["session": "first"], attachments: [])
        writer.activate(preservingPendingSource: false)
        first.customData = writer.marker
        let original = BacktraceCrashReporter(reporter: first)
        let payload = try original.generateLiveReport(attributes: [:]).reportData

        let other = BacktraceCrashSnapshot(crashReportPath: second.crashReportPath())
        other.prepare(attributes: ["session": "second"], attachments: [])
        other.activate(preservingPendingSource: false)
        let unrelated = try BacktraceCrashReporter(reporter: second).recoverPendingReport(data: payload)
        XCTAssertNil(unrelated.attributes["session"])
        XCTAssertEqual(unrelated.attributes["backtrace.crash_metadata"] as? String, "unavailable")
        let recovered = try original.recoverPendingReport(data: payload)
        XCTAssertEqual(recovered.attributes["session"] as? String, "first")
    }

    func testReservedMarkersNeverRecoverLegacySidecarsAndLegacyJSONStillWins() throws {
        let name = "legacy-\(UUID().uuidString)"
        let file = directory.appendingPathComponent("legacy.txt")
        try Data([1, 2, 3]).write(to: file)
        defer {
            try? AttributesStorage.remove(fileName: name)
            try? AttachmentsStorage.remove(fileName: name)
        }
        try AttributesStorage.store(["session": "legacy", "conflict": "sidecar"], fileName: name)
        try AttachmentsStorage.store([file], fileName: name)
        let native = try XCTUnwrap(PayloadReporter(configuration: PLCrashReporterConfig(
            signalHandlerType: .BSD, symbolicationStrategy: [])))
        let wrapper = BacktraceCrashReporter(reporter: native, snapshot: BacktraceCrashSnapshot(directory: directory))
        for marker in ["io.backtrace.crash-scope.v1/bad", "io.backtrace.crash-scope.v2/\(UUID().uuidString)",
                       "io.backtrace.crash-scope.v1/\(UUID().uuidString)"] {
            native.customData = Data(marker.utf8)
            let payload = try wrapper.generateLiveReport(attributes: [:]).reportData
            let result = try wrapper.recoverPendingReport(data: payload, legacyFileName: name)
            XCTAssertEqual(result.attributes["backtrace.crash_metadata"] as? String, "unavailable")
            XCTAssertNil(result.attributes["session"])
            XCTAssertTrue(result.attachmentPaths.isEmpty)
            XCTAssertTrue(result.pendingMetadataFilePaths.isEmpty)
        }
        native.customData = try JSONSerialization.data(withJSONObject: ["conflict": "payload"])
        let payload = try wrapper.generateLiveReport(attributes: [:]).reportData
        let result = try wrapper.recoverPendingReport(data: payload, legacyFileName: name)
        XCTAssertEqual(result.attributes["session"] as? String, "legacy")
        XCTAssertEqual(result.attributes["conflict"] as? String, "payload")
        XCTAssertEqual(result.attachmentPaths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() },
                       [file.resolvingSymlinksInPath()])
        XCTAssertEqual(result.pendingMetadataFilePaths.count, 2)
    }

    func testMissingAttachmentAndMismatchedOrOversizedSidecars() throws {
        let writer = BacktraceCrashSnapshot(directory: directory)
        let identifier = try XCTUnwrap(BacktraceCrashSnapshot.identifier(writer.marker))
        let path = directory.appendingPathComponent(identifier.uuidString).appendingPathExtension("plist")
        let file = directory.appendingPathComponent("temporary.txt")
        try Data([1]).write(to: file)
        writer.prepare(attributes: ["session": "origin"], attachments: [file])
        writer.activate(preservingPendingSource: false)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(writer.recover(identifier).attributes["session"] as? String, "origin")
        XCTAssertTrue(writer.recover(identifier).paths.isEmpty)
        let unrelated = UUID()
        let stale = directory.appendingPathComponent(unrelated.uuidString).appendingPathExtension("plist")
        try FileManager.default.copyItem(at: path, to: stale)
        XCTAssertEqual(writer.recover(unrelated).attributes["backtrace.crash_metadata"] as? String, "unavailable")
        try Data(repeating: 1, count: BacktraceCrashSnapshot.maxBytes + 1).write(to: path)
        XCTAssertEqual(writer.recover(identifier).attributes["backtrace.crash_metadata"] as? String, "unavailable")
    }

    func testActivationOnlyRemovesOwnedRegularFiles() throws {
        let manager = FileManager.default
        let external = directory.appendingPathComponent("other")
        let writer = BacktraceCrashSnapshot(directory: external)
        writer.prepare(attributes: ["session": "external"], attachments: [])
        writer.activate(preservingPendingSource: false)
        let source = try XCTUnwrap(BacktraceCrashSnapshot.identifier(writer.marker))
        let name = source.uuidString + ".plist"
        let link = directory.appendingPathComponent(name)
        try manager.createSymbolicLink(at: link, withDestinationURL: external.appendingPathComponent(name))
        let folder = directory.appendingPathComponent(UUID().uuidString + ".plist")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let unrelated = directory.appendingPathComponent(UUID().uuidString + ".plist")
        try Data([1, 2, 3]).write(to: unrelated)
        let alias = directory.appendingPathComponent("alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: external)
        for root in [directory!, alias] {
            let reader = BacktraceCrashSnapshot(directory: root)
            reader.activate(preservingPendingSource: false)
            XCTAssertNil(reader.recover(source).attributes["session"])
        }
        XCTAssertTrue(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
        XCTAssertTrue(manager.fileExists(atPath: folder.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([1, 2, 3]))
        XCTAssertEqual(writer.recover(source).attributes["session"] as? String, "external")
    }

    func testOversizedUnsupportedAndTornInputCannotRestoreOldScope() throws {
        let writer = BacktraceCrashSnapshot(directory: directory)
        let id = try XCTUnwrap(BacktraceCrashSnapshot.identifier(writer.marker))
        writer.activate(preservingPendingSource: false)
        writer.prepare(attributes: ["secret": "first"], attachments: [])
        writer.prepare(attributes: ["large": String(repeating: "x", count: 600_000)], attachments: [])
        XCTAssertNil(writer.recover(id).attributes["secret"])
        writer.prepare(attributes: ["unsupported": NSObject()], attachments: [])
        XCTAssertEqual(writer.recover(id).attributes["backtrace.crash_metadata"] as? String, "unavailable")
        let path = directory.appendingPathComponent(id.uuidString).appendingPathExtension("plist")
        try Data([0x00, 0xff]).write(to: path)
        XCTAssertEqual(writer.recover(id).attributes["backtrace.crash_metadata"] as? String, "unavailable")
        writer.prepare(attributes: [:], attachments: [])
        XCTAssertTrue(writer.recover(id).attributes.isEmpty)
    }

    func testConcurrentReadersReceiveOnlyACompleteGeneration() throws {
        let writer = BacktraceCrashSnapshot(directory: directory)
        let id = try XCTUnwrap(BacktraceCrashSnapshot.identifier(writer.marker))
        writer.prepare(attributes: ["a": -1, "b": -1], attachments: [])
        writer.activate(preservingPendingSource: false)
        DispatchQueue.concurrentPerform(iterations: 80) { generation in
            writer.prepare(attributes: ["a": generation, "b": generation], attachments: [])
            let attributes = writer.recover(id).attributes
            XCTAssertNotNil(attributes["a"] as? Int)
            XCTAssertEqual(attributes["a"] as? Int, attributes["b"] as? Int)
        }
    }

    func testNewSessionCannotOverrideThePendingSession() throws {
        let old = BacktraceCrashSnapshot(directory: directory)
        let oldID = try XCTUnwrap(BacktraceCrashSnapshot.identifier(old.marker))
        old.prepare(attributes: ["session": "old"], attachments: [])
        old.activate(preservingPendingSource: false)
        let new = BacktraceCrashSnapshot(directory: directory)
        new.prepare(attributes: ["session": "new"], attachments: [])
        new.activate(preservingPendingSource: true)
        XCTAssertEqual(new.recover(oldID).attributes["session"] as? String, "old")
        XCTAssertEqual(new.recover(try XCTUnwrap(BacktraceCrashSnapshot.identifier(new.marker))).attributes["session"] as? String, "new")
        let clean = BacktraceCrashSnapshot(directory: directory)
        clean.activate(preservingPendingSource: false)
        XCTAssertNil(clean.recover(oldID).attributes["session"])
    }

    func testStoredAttributesWinOverRawPLCrashReportThroughReopen() throws {
        let native = PayloadReporter(configuration: PLCrashReporterConfig(signalHandlerType: .BSD, symbolicationStrategy: []))!
        native.customData = try JSONSerialization.data(withJSONObject: ["filtered": "private", "keep": "old"])
        let actual = try BacktraceCrashReporter(reporter: native).generateLiveReport(attributes: [:])
        XCTAssertEqual(actual.attributes["filtered"] as? String, "private")
        XCTAssertNotNil(actual.plCrashReport.customData)
        let store = directory.appendingPathComponent("database")
        var database: PersistentRepository<BacktraceReport>? = try PersistentRepository(settings: BacktraceDatabaseSettings(), storeDirectoryUrl: store)
        actual.attributes = [:]
        try database?.save(actual)
        database = nil
        let reader = try PersistentRepository<BacktraceReport>(settings: BacktraceDatabaseSettings(), storeDirectoryUrl: store)
        let row = try XCTUnwrap(try reader.getAll().first)
        XCTAssertEqual(row.reportData, actual.reportData)
        XCTAssertNil(row.attributes["filtered"])
        XCTAssertNil(row.attributes["keep"])
    }


    func testFilterRunsBeforeSubmissionAndReplayedDiskScopeStaysAuthoritative() throws {
        let credentials = BacktraceCredentials(endpoint: URL(string: "https://test.invalid")!, token: "local")
        let config = BacktraceClientConfiguration(credentials: credentials)
        let session = URLSessionMock()
        session.response = MockConnectionErrorResponse()
        let api = BacktraceApi(credentials: credentials, session: session, reportsPerMin: 30)
        let driver = PreparedCaptureDriver()
        let sdk = try BacktraceReporter(reporter: driver, api: api, dbSettings: config.dbSettings, oomMode: .none,
                                        networkAvailabilityCheck: { false })
        try sdk.repository.clear()
        let dispatcher = PreparedCaptureDispatcher()
        let client = try BacktraceClient(configuration: config, debugger: DetachedDebuggerCheckerMock.self,
                                         reporter: sdk, dispatcher: dispatcher, api: api)
        defer { client.shutdownForNativeBridge() }
        var statuses = [BacktraceReportStatus]()
        config.prepareHandledAttributes = { _ in nil }
        client.send(message: "drop") { statuses.append($0.backtraceStatus) }
        XCTAssertEqual(statuses, [.filtered])
        XCTAssertEqual(dispatcher.admissions, 0)
        XCTAssertEqual(try sdk.repository.countResources(), 0)
        config.prepareHandledAttributes = { _ in ["keep": "final"] }
        client.send(message: "replace") { statuses.append($0.backtraceStatus) }
        XCTAssertEqual(dispatcher.admissions, 1)
        XCTAssertEqual(statuses.count, 2)
        let rows = try sdk.repository.getAll()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.attributes["keep"] as? String, "final")
        XCTAssertNil(rows.first?.attributes["filtered"])
        XCTAssertTrue(session.requestCount > 0)
        try sdk.repository.clear()
    }

}

// PLCrashReporter's setter mutates the process-wide signal writer even on an unenabled instance.
// Supply the marker to its real live-report encoder without mutating an installed process handler.
private final class PayloadReporter: PLCrashReporter {
    private var payload: Data?
    override var customData: Data! {
        get { return payload }
        set { payload = newValue }
    }
}

private final class PreparedCaptureDriver: CrashReporting {
    func publishScope(attributes: Attributes, attachments: Attachments) {}
    func hasPendingCrashes() -> Bool { false }
    func enableCrashReporting() throws {}
    func purgePendingCrashReport(storage: BacktraceStorage?) throws {}
    func pendingCrashReport(storage: BacktraceStorage?) throws -> BacktraceReport { throw CocoaError(.fileNoSuchFile) }
    func generateLiveReport(exception: NSException?, attributes: Attributes, attachmentPaths: [String]) throws -> BacktraceReport {
        let native = PayloadReporter(configuration: PLCrashReporterConfig(signalHandlerType: .BSD, symbolicationStrategy: []))!
        native.customData = try JSONSerialization.data(withJSONObject: ["filtered":"original-private"])
        return try BacktraceCrashReporter(reporter: native).generateLiveReport(attributes: attributes, attachmentPaths: attachmentPaths)
    }
}

private final class PreparedCaptureDispatcher: Dispatching {
    var admissions = 0
    func dispatch(_ block: @escaping () -> Void, completion: @escaping () -> Void) {
        admissions += 1
        block()
        completion()
    }
    func shutdown() {}
}
