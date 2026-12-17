import Darwin
import Foundation

/// Ordinary-thread publication of crash context.
/// A marker is installed once, before the native handler starts.
/// Mutating PLCrashReporter's customData after enabling would race the native writer in the crash-handler.
final class BacktraceCrashSnapshot {
    static let maxBytes = 512 * 1024
    static let maxAttachments = 20
    private static let namespace = "io.backtrace.crash-scope"
    private static let prefix = namespace + ".v1/"
    private static let maxBookmarkBytes = 16 * 1024
    static let unavailable = ["backtrace.crash_metadata": "unavailable"]
    private let directory: URL
    private let id = UUID()
    private let lock = NSLock()
    private var prepared: Data?
    private var active = false

    // A process may use a custom crash store. Unsandboxed apps also share the user's cache root.
    // Follow PLCrashReporter's app-specific path so one store cannot clean up another's snapshots.
    convenience init(crashReportPath: String) {
        self.init(directory: URL(fileURLWithPath: crashReportPath).deletingLastPathComponent()
            .appendingPathComponent("io.backtrace.crash-snapshots", isDirectory: true))
    }

    init(directory: URL) {
        self.directory = directory
    }

    var marker: Data { Data((Self.prefix + id.uuidString).utf8) }

    static func hasMarkerNamespace(_ marker: Data?) -> Bool {
        return marker?.starts(with: namespace.utf8) == true
    }

    static func identifier(_ marker: Data?) -> UUID? {
        guard let marker = marker, marker.count == prefix.utf8.count + 36,
              let value = String(data: marker, encoding: .utf8), value.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(value.dropFirst(prefix.count)))
    }

    func prepare(attributes: Attributes, attachments: [URL]) {
        lock.lock()
        var bookmarks = [Data]()
        for url in attachments.prefix(Self.maxAttachments) where url.isFileURL && Self.isRegularFile(url) {
            if let bytes = try? url.bookmarkData(options: .minimalBookmark), bytes.count <= Self.maxBookmarkBytes {
                bookmarks.append(bytes)
            }
        }
        let object: [String: Any] = ["version": 1, "id": id.uuidString, "attributes": attributes, "bookmarks": bookmarks]
        if PropertyListSerialization.propertyList(object, isValidFor: .binary),
           let data = try? PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0),
           data.count <= Self.maxBytes {
            prepared = data
        } else {
            // An unsupported or oversized mutation invalidates the previous scope.
            prepared = nil
        }
        let warn = active && publishLocked()
        lock.unlock()
        if warn { BacktraceLogger.warning("Could not publish crash metadata.") }
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values?.isRegularFile == true && values?.isSymbolicLink == false
    }

    private var hasSnapshotDirectory: Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path)
        return attributes?[.type] as? FileAttributeType == .typeDirectory
    }

    func activate(preservingPendingSource: Bool) {
        lock.lock()
        let manager = FileManager.default
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                     attributes: [.posixPermissions: 0o700])
        // A failed purge must leave the originating snapshot available on the next launch.
        if !preservingPendingSource, hasSnapshotDirectory,
           let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for url in files where url.pathExtension == "plist" {
                guard let source = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                      source != id, url.lastPathComponent == fileURL(source).lastPathComponent,
                      readSnapshot(source) != nil else { continue }
                // A leaf replaced by a directory must never lead to recursive removal.
                _ = unlink(url.path)
            }
        }
        active = true
        let warn = publishLocked()
        lock.unlock()
        if warn { BacktraceLogger.warning("Could not publish crash metadata.") }
    }

    // Only emit the first warning in a failure streak. Logging destinations can re-enter the client.
    private var warnedAboutStorage = false

    private func publishLocked() -> Bool {
        let path = fileURL(id)
        if hasSnapshotDirectory {
            do {
                if let data = prepared {
                    try data.write(to: path, options: .atomic)
                } else if unlink(path.path) != 0 && errno != ENOENT {
                    throw CocoaError(.fileWriteUnknown)
                }
                warnedAboutStorage = false
                return false
            } catch {
                // Invalidate a previous generation even if a replacement could not be written.
                _ = unlink(path.path)
            }
        }
        let warn = !warnedAboutStorage
        warnedAboutStorage = true
        return warn
    }

    private func fileURL(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("plist")
    }

    private func readSnapshot(_ source: UUID) -> (attributes: Attributes, bookmarks: [Data])? {
        let url = fileURL(source)
        guard hasSnapshotDirectory, Self.isRegularFile(url),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.maxBytes,
              let data = try? Data(contentsOf: url), data.count <= Self.maxBytes,
              let object = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? Attributes,
              (object["version"] as? Int) == 1, (object["id"] as? String) == source.uuidString,
              let attributes = object["attributes"] as? Attributes, let bookmarks = object["bookmarks"] as? [Data],
              bookmarks.count <= Self.maxAttachments else { return nil }
        return (attributes, bookmarks)
    }

    func recover(_ source: UUID) -> (attributes: Attributes, paths: [String]) {
        guard let (attributes, bookmarks) = readSnapshot(source) else { return (Self.unavailable, []) }
        var paths = [String]()
        for bookmark in bookmarks where bookmark.count <= Self.maxBookmarkBytes {
            var stale = false
            if let target = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
               !stale, target.isFileURL, Self.isRegularFile(target) {
                paths.append(target.path)
            }
        }
        return (attributes, paths)
    }
}
