import Foundation

#if BACKTRACE_UNITY_PREFIXED_PLCRASHREPORTER
import BTUnityCrashReporter
#else
import CrashReporter
#endif
import Darwin

/// Loads optional crash-time sidecars without making them a prerequisite for crash ingestion.
struct BacktracePendingCrashMetadata {
    static let attributesErrorKey = "backtrace.pending.attributes.error"
    static let invalidAttributeValuesKey = "backtrace.pending.attributes.invalid_values"
    static let invalidBookmarksKey = "backtrace.pending.attachments.invalid_bookmarks"
    static let missingAttachmentsKey = "backtrace.pending.attachments.missing_files"
    static let sidecarPreservationErrorKey = "backtrace.pending.sidecars.preservation_error"
    static let deadLetterMissingSidecarsKey = "backtrace.pending.dead_letter.sidecars.missing"
    static let deadLetterSidecarCopyFailuresKey = "backtrace.pending.dead_letter.sidecars.copy_failures"

    let attributes: Attributes
    let attachmentPaths: [String]
    let rawSidecarPaths: [String]
    let diagnostics: Attributes

    static func load(fileName: String, directoryUrl: URL? = nil) -> BacktracePendingCrashMetadata {
        var attributes = Attributes()
        var diagnostics = Attributes()
        var rawSidecarPaths = [String]()

        do {
            let config = try AttributesStorage.AttributesConfig(fileName: fileName, directoryUrl: directoryUrl)
            if FileManager.default.fileExists(atPath: config.fileUrl.path) {
                rawSidecarPaths.append(config.fileUrl.path)
            }
            attributes = try AttributesStorage.retrieve(fileName: fileName, directoryUrl: directoryUrl)
        } catch FileError.fileNotExists {
            // A crash may occur before the first attributes sidecar is written.
        } catch {
            diagnostics[attributesErrorKey] = String(describing: type(of: error))
            BacktraceLogger.warning("Pending crash attributes could not be decoded; ingesting the crash without them.")
        }

        var attachmentPaths = [String]()
        do {
            let config = try AttachmentsStorage.AttachmentsConfig(fileName: fileName, directoryUrl: directoryUrl)
            if FileManager.default.fileExists(atPath: config.fileUrl.path) {
                rawSidecarPaths.append(config.fileUrl.path)
            }
            let dictionary = try ReportMetadataStorageImpl.retrieveFromFile(config: config)
            guard let bookmarks = dictionary as? Bookmarks else {
                throw AttachmentsStorageError.invalidDictionary
            }
            let recovery = AttachmentBookmarkHandlerImpl.recoverAttachmentUrls(bookmarks)
            var missingAttachmentCount = 0
            for attachment in recovery.attachments {
                if FileManager.default.fileExists(atPath: attachment.path) {
                    attachmentPaths.append(attachment.path)
                } else {
                    missingAttachmentCount += 1
                }
            }
            if recovery.invalidBookmarkCount > 0 {
                diagnostics[invalidBookmarksKey] = recovery.invalidBookmarkCount
            }
            if missingAttachmentCount > 0 {
                diagnostics[missingAttachmentsKey] = missingAttachmentCount
            }
        } catch FileError.fileNotExists {
            // Attachments are optional.
        } catch {
            diagnostics[invalidBookmarksKey] = -1
            BacktraceLogger.warning("Pending crash attachment bookmarks could not be decoded; ingesting the crash without them.")
        }

        attributes += diagnostics

        return BacktracePendingCrashMetadata(attributes: attributes,
                                             attachmentPaths: attachmentPaths,
                                             rawSidecarPaths: rawSidecarPaths,
                                             diagnostics: diagnostics)
    }
}

enum BacktracePendingCrashError: Error {
    case invalidPayload(data: Data, rawSidecarPaths: [String], diagnostics: Attributes, underlying: Error)
}

/// A wrapper around `PLCrashReporter`.
@objc public class BacktraceCrashReporter: NSObject {
    private let reporter: PLCrashReporter
    static private let crashName = "live_report"
    private let snapshot: BacktraceCrashSnapshot
    private static let installationLock = NSLock()
    // PLCrashReporter installs a process-wide handler.
    // Keep ownership after a partial installation, even if a different client is constructed later.
    private static var installationClaimed = false
    private let installationStateLock = NSLock()
    private var installationWasAttempted = false

    /// Indicates that PLCrashReporter handler installation was entered for this instance.
    /// Native wrappers use this to distinguish retryable pre-enable initialization failures from a potentially partial process-wide handler installation.
    @objc public var handlerInstallationAttempted: Bool {
        installationStateLock.lock()
        defer { installationStateLock.unlock() }
        return installationWasAttempted
    }

    /// Creates an instance of a crash reporter.
    /// - Parameter config: A `PLCrashReporterConfig` configuration to use.
    @objc public convenience init(config: PLCrashReporterConfig = PLCrashReporterConfig(signalHandlerType: .BSD, symbolicationStrategy: .all)) {
        self.init(reporter: PLCrashReporter(configuration: config))
    }

    /// Keep a caller's native settings and installation state, 
    /// but require the same pending source as the retry database.
    /// A different path could release an unpurged row on startup.
    static func resolve(_ supplied: BacktraceCrashReporter? = nil, storage: BacktraceStorage?) throws -> BacktraceCrashReporter {
        guard let storage = storage else { return supplied ?? BacktraceCrashReporter() }
        guard let config = PLCrashReporterConfig(signalHandlerType: .BSD, symbolicationStrategy: .all,
                                                 basePath: storage.crashes.path),
              let reporter = PLCrashReporter(configuration: config),
              let path = reporter.crashReportPath() else {
            throw CocoaError(.fileWriteUnknown)
        }
        let expected = try storage.validateCrashPath(path)
        guard let supplied = supplied else { return BacktraceCrashReporter(reporter: reporter) }
        guard let actual = supplied.reporter.crashReportPath(),
              try storage.validateCrashPath(actual) == expected else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        return supplied
    }

    /// Creates an instance of a crash reporter.
    /// - Parameter reporter: An instance of `PLCrashReporter` to use.
    @objc public convenience init(reporter: PLCrashReporter) {
        let snapshot = BacktraceCrashSnapshot(crashReportPath: reporter.crashReportPath())
        self.init(reporter: reporter, snapshot: snapshot)
    }

    internal init(reporter: PLCrashReporter, snapshot: BacktraceCrashSnapshot) {
        self.snapshot = snapshot
        self.reporter = reporter
        super.init()
    }
}

extension BacktraceCrashReporter: CrashReporting {
    func publishScope(attributes: Attributes, attachments: Attachments) {
        snapshot.prepare(attributes: attributes, attachments: attachments)
    }

    func generateLiveReport(exception: NSException? = nil,
                            attributes: Attributes,
                            attachmentPaths: [String] = []) throws -> BacktraceReport {
        
        return try generateLiveReport(exception: exception,
                                          thread: mach_thread_self(),
                                          attributes: attributes,
                                          attachmentPaths: attachmentPaths)
    }
    
    func generateLiveReport(exception: NSException? = nil,
                            thread: mach_port_t,
                            attributes: Attributes,
                            attachmentPaths: [String] = []) throws -> BacktraceReport {
        
        defer { mach_port_deallocate(mach_task_self_, thread) }
        let reportData = try reporter.generateLiveReport(withThread: thread, exception: exception)
        
        return try BacktraceReport(report: reportData, attributes: attributes, attachmentPaths: attachmentPaths)
    }

    func enableCrashReporting() throws {
        Self.installationLock.lock()
        let alreadyClaimed = Self.installationClaimed
        Self.installationClaimed = true
        Self.installationLock.unlock()
        guard !alreadyClaimed else {
            throw NSError(domain: "io.backtrace.crash-reporter", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Native crash reporting has already been enabled."])
        }
        installationStateLock.lock()
        installationWasAttempted = true
        installationStateLock.unlock()
        snapshot.activate(preservingPendingSource: reporter.hasPendingCrashReport())
        reporter.customData = snapshot.marker
        try reporter.enableAndReturnError()
    }

    // This function retrieves, constructs, and sends the pending crash report
    func pendingCrashReport(storage: BacktraceStorage? = nil) throws -> BacktraceReport {
        let report = try recoverPendingReport(data: reporter.loadPendingCrashReportDataAndReturnError(),
                                              directoryUrl: storage?.metadata)
        BacktraceOomStorage(storage: storage).clean()
        return report
    }

    /// The original payload identifies the originating process.
    /// Legacy metadata is consulted only for unmarked pending sources and for dead-letter recovery.
    func recoverPendingReport(data reportData: Data,
                              legacyFileName: String = BacktraceCrashReporter.crashName,
                              directoryUrl: URL? = nil) throws -> BacktraceReport {
        do {
            let report = try BacktraceReport(pendingReport: reportData, attributes: [:], attachmentPaths: [])
            let marker = report.plCrashReport.customData
            if BacktraceCrashSnapshot.hasMarkerNamespace(marker) {
                // Versions we cannot decode must never inherit another session's legacy metadata.
                if let source = BacktraceCrashSnapshot.identifier(marker) {
                    let recovered = snapshot.recover(source)
                    report.attributes = recovered.attributes
                    report.attachmentPaths = recovered.paths
                } else {
                    report.attributes = BacktraceCrashSnapshot.unavailable
                }
                if report.attributes["error.message"] == nil, let signal = report.plCrashReport.signalInfo?.name {
                    report.attributes["error.message"] = signal
                }
            } else {
                let metadata = BacktracePendingCrashMetadata.load(fileName: legacyFileName, directoryUrl: directoryUrl)
                // The original reader applied the payload's JSON after loading the legacy sidecar.
                report.attributes = metadata.attributes + report.attributes
                report.attachmentPaths += metadata.attachmentPaths
                report.pendingMetadataFilePaths = metadata.rawSidecarPaths
            }
            return report
        } catch {
            let metadata = BacktracePendingCrashMetadata.load(fileName: legacyFileName, directoryUrl: directoryUrl)
            throw BacktracePendingCrashError.invalidPayload(data: reportData,
                                                            rawSidecarPaths: metadata.rawSidecarPaths,
                                                            diagnostics: metadata.diagnostics,
                                                            underlying: error)
        }
    }
    

    func hasPendingCrashes() -> Bool {
        return reporter.hasPendingCrashReport()
    }

    func purgePendingCrashReport(storage: BacktraceStorage? = nil) throws {
        // Keep metadata available if PLCrashReporter itself cannot purge. A later launch can then repeat the deterministic repository upsert without losing attributes or attachment ownership evidence.
        try reporter.purgePendingCrashReportAndReturnError()

        do {
            try AttributesStorage.remove(fileName: BacktraceCrashReporter.crashName, directoryUrl: storage?.metadata)
        } catch {
            BacktraceLogger.warning("Purged pending crash payload but could not remove its attributes sidecar.")
        }
        do {
            try AttachmentsStorage.remove(fileName: BacktraceCrashReporter.crashName, directoryUrl: storage?.metadata)
        } catch {
            BacktraceLogger.warning("Purged pending crash payload but could not remove its attachment-bookmark sidecar.")
        }
    }
}
