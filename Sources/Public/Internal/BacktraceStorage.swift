import Foundation

/// A snapshot of one client's report store. A nil layout selects the original SDK paths.
struct BacktraceStorage {
    let root: URL
    let database: URL
    let metadata: URL
    let breadcrumbs: URL
    let crashes: URL

    init(root url: URL) throws {
        guard url.isFileURL, url.baseURL == nil, url.path.hasPrefix("/"), url.path != "/",
              url.host?.isEmpty != false, url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil, !url.path.utf8.contains(0),
              !url.pathComponents.contains(".."), !url.pathComponents.contains(".") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }

        // Permit system aliases such as /var and /tmp.
        // Do not follow a link at the selected directory itself or at any of the SDK's storage boundaries.
        try Self.createDirectory(url)
        let root = url.resolvingSymlinksInPath()
        guard root.path != "/" else { throw CocoaError(.fileWriteInvalidFileName) }
        self.root = root
        database = root.appendingPathComponent("database", isDirectory: true)
        metadata = root.appendingPathComponent("metadata", isDirectory: true)
        breadcrumbs = root.appendingPathComponent("breadcrumbs", isDirectory: true)
        crashes = root.appendingPathComponent("native-crashes", isDirectory: true)
        for directory in [database, metadata, breadcrumbs, crashes] {
            try Self.createDirectory(directory)
            try BacktraceFileManager.excludeFromBackup(directory)
        }
        // Validate existing entries before opening SQLite, leases or legacy sidecars.
        for name in ["Model.sqlite", "Model.sqlite-shm", "Model.sqlite-wal", "Model.sqlite-journal",
                     "Model.sqlite.backtrace.lock"] {
            try Self.validateItem(database.appendingPathComponent(name), type: .typeRegular)
        }
        for name in ["BacktraceAttachments", "BacktraceReportMetadata", "BacktraceReportLocks",
                     "BacktraceReportLocks/Leases", "BacktraceReportMetadata/PendingMetadata",
                     "BacktraceReportMetadata/DeadLetters", "BacktraceReportMetadata/PersistedRowDeadLetters"] {
            try Self.validateItem(database.appendingPathComponent(name), type: .typeDirectory)
        }
        for name in ["BacktraceOomState.plist", "oom_report.plist", "oom_report_attachments.plist",
                     "live_report.plist", "live_report_attachments.plist"] {
            try Self.validateItem(metadata.appendingPathComponent(name), type: .typeRegular)
        }
    }

    static func validateItem(_ url: URL, type: FileAttributeType) throws {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if attributes[.type] as? FileAttributeType != type {
                throw CocoaError(.fileWriteInvalidFileName)
            }
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            // The SDK creates the item on first use.
        }
    }

    private static func createDirectory(_ url: URL) throws {
        try validateItem(url, type: .typeDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// Check the location PLCrashReporter actually chose, including any app-specific suffix.
    func validateCrashPath(_ path: String) throws -> URL {
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let file = URL(fileURLWithPath: path).standardizedFileURL
        let base = crashes.pathComponents
        guard file.pathComponents.count > base.count, file.pathComponents.starts(with: base) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        var parent = crashes
        for name in file.pathComponents.dropFirst(base.count).dropLast() {
            parent.appendPathComponent(name)
            try Self.validateItem(parent, type: .typeDirectory)
        }
        try Self.validateItem(file, type: .typeRegular)
        try Self.validateItem(parent.appendingPathComponent("io.backtrace.crash-snapshots"), type: .typeDirectory)
        return file
    }
}
