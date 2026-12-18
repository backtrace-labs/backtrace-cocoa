import Foundation

enum BacktraceBreadcrumbFileError: Error {
    case invalidFormat
    case invalidPath
}

@objc class BacktraceBreadcrumbFile: NSObject {

    private static let minimumQueueFileSizeBytes = 4096
    private let maximumIndividualBreadcrumbSize: Int
    private let maxQueueFileSizeBytes: Int
    private let queue: Queue<BreadcrumbRecord>
    let breadcrumbLogURL: URL
    private let usesCustomDirectory: Bool
    private let dispatchQueue = DispatchQueue(label: "io.backtrace.BacktraceBreadcrumbFile@\(UUID().uuidString)")

    init(_ breadcrumbSettings: BacktraceBreadcrumbSettings, directory: URL? = nil) throws {
        usesCustomDirectory = directory != nil
        if let directory = directory {
            let name = breadcrumbSettings.breadcrumbLogFileName
            guard !name.isEmpty, name != ".", name != "..",
                  !name.contains("/"), !name.contains("\\"), !name.contains("\0") else {
                throw BacktraceBreadcrumbFileError.invalidPath
            }
            let file = directory.appendingPathComponent(name, isDirectory: false)
            try Self.validateDestination(file)
            breadcrumbLogURL = file
        } else {
            breadcrumbLogURL = try breadcrumbSettings.getBreadcrumbLogPath()
        }
        self.queue = Queue<BreadcrumbRecord>()
        self.maximumIndividualBreadcrumbSize = breadcrumbSettings.maxIndividualBreadcrumbSizeBytes
        self.maxQueueFileSizeBytes = breadcrumbSettings.maxQueueFileSizeBytes

        super.init()
    }

    private static func validateDestination(_ file: URL) throws {
        let manager = FileManager.default
        let directory = try manager.attributesOfItem(atPath: file.deletingLastPathComponent().path)
        guard directory[.type] as? FileAttributeType == .typeDirectory else {
            throw BacktraceBreadcrumbFileError.invalidPath
        }
        try BacktraceStorage.validateItem(file, type: .typeRegular)
    }

    func addBreadcrumb(_ breadcrumb: [String: Any]) -> Bool {
        guard let breadcrumbJsonData = try? JSONSerialization.data(withJSONObject: breadcrumb) else {
            BacktraceLogger.warning("Error when converting breadcrumb to data")
            return false
        }
        guard let breadcrumbJsonString = String(data: breadcrumbJsonData, encoding: .utf8) else {
            BacktraceLogger.warning("Error when converting breadcrumb to string")
            return false
        }
        let breadcrumbSize = breadcrumbJsonData.count
        // Check if breadcrumb size is larger than the maximum specified
        if breadcrumbSize > maximumIndividualBreadcrumbSize {
            BacktraceLogger.warning(
                "Discarding breadcrumb that was larger than the maximum specified (\(maximumIndividualBreadcrumbSize).")
            return false
        }
        return dispatchQueue.sync {
            let entry = BreadcrumbRecord(size: breadcrumbSize, json: breadcrumbJsonString)
            let entries = queue.allElements() + [entry]
            // Build the bounded image first. A failed write must not change the in-memory history.
            var size = 2 // JSON brackets
            var retained = [String]()
            for record in entries.reversed() {
                size += record.size + (retained.isEmpty ? 0 : 1)
                guard size <= maxQueueFileSizeBytes else { break }
                retained.append(record.json)
            }
            guard !retained.isEmpty, write("[\(retained.joined(separator: ","))]") else { return false }
            let removed = entries.count - retained.count
            if removed > 0 { queue.removeSubrange(range: 0...(removed - 1)) }
            queue.enqueue(entry)
            return true
        }
    }

    func clear() -> Bool {
        return dispatchQueue.sync {
            guard write("") else { return false }
            queue.clear()
            return true
        }
    }

    private func write(_ contents: String) -> Bool {
        do {
            if usesCustomDirectory { try Self.validateDestination(breadcrumbLogURL) }
            try contents.write(to: breadcrumbLogURL, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }
}
