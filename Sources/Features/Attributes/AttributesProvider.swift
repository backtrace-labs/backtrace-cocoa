import Foundation

protocol AttributesSource {
    var immutable: [String: Any?] { get }
    var mutable: [String: Any?] { get }
    var attachments: Attachments { get }
}

extension AttributesSource {
    var immutable: [String: Any?] { return [:] }
    var mutable: [String: Any?] { return [:] }
    var attachments: Attachments { return [] }
}

final class AttributesProvider {

    // The reporter and low-memory watcher share the provider and its lazy defaults.
    let scopeLock = NSRecursiveLock()

    func reportScope() -> (attributes: Attributes, attachments: Attachments) {
        scopeLock.lock()
        defer { scopeLock.unlock() }
        // A concurrent disable or re-enable must not pair one cursor with a different file.
        let captured = breadcrumbs.snapshot
        return (attributes + immutable + dynamicAttributes(breadcrumbId: captured.id),
                allAttachments(breadcrumbFile: captured.file))
    }

    // attributes can be modified on runtime
    var attributes: Attributes = [:]
    var attachments: Attachments = []
    let breadcrumbs: BreadcrumbsInfo
    private let attributesSources: [AttributesSource]
    private let faultInfo: FaultInfo

    lazy var immutable: Attributes = {
        return attributesSources.map(\.immutable).merging()
    }()

    init(reportHostName: Bool = false, breadcrumbs: BreadcrumbsInfo = BreadcrumbsInfo()) {
        self.breadcrumbs = breadcrumbs
        faultInfo = FaultInfo()
        attributesSources = [ProcessorInfo(reportHostName: reportHostName),
                             Device(),
                             ScreenInfo(),
                             LocaleInfo(),
                             NetworkInfo(),
                             LibInfo(),
                             faultInfo,
                             ApplicationInfo()]
    }
}

extension AttributesProvider: SignalContext {
    func set(faultMessage: String?) {
        self.faultInfo.faultMessage = faultMessage
    }

    var attachmentPaths: [String] {
        return allAttachments.map(\.path)
    }

    var allAttachments: Attachments {
        allAttachments(breadcrumbFile: breadcrumbs.snapshot.file)
    }

    private func allAttachments(breadcrumbFile: URL?) -> Attachments {
        var files = attachments + attributesSources.map(\.attachments).reduce([], +)
        if let file = breadcrumbFile { files.append(file) }
        return files
    }
    
    var scopedAttributes: Attributes {
        return immutable + attributes;
    }
    var dynamicAttributes: Attributes {
        dynamicAttributes(breadcrumbId: breadcrumbs.snapshot.id)
    }

    private func dynamicAttributes(breadcrumbId: Int?) -> Attributes {
        var values = attributesSources.map(\.mutable).merging()
        if let identifier = breadcrumbId { values["breadcrumbs.lastId"] = identifier }
        return values
    }

    var allAttributes: Attributes {
        return attributes + defaultAttributes
    }

    var defaultAttributes: Attributes {
        return immutable + dynamicAttributes
    }
}

extension AttributesProvider: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String {
        return allAttributes.compactMap { "\($0.key): \($0.value)"}.joined(separator: "\n")
    }

    var debugDescription: String {
        return description
    }
}

extension Array where Element == [String: Any?] {
    func merging() -> [String: Any] {
        let keyValuePairs = reduce([:], +).compactMap({ (key: String, value: Any?) -> (key: String, value: Any)? in
            guard let value = value else {
                return nil
            }
            return (key, value)
        })
        return Dictionary(keyValuePairs) { (lhs, _) in lhs }
    }
}
