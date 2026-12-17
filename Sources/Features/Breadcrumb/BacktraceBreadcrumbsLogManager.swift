import Foundation

@objc class BacktraceBreadcrumbsLogManager: NSObject {

    private var breadcrumbId: Int
    private let backtraceBreadcrumbFile: BacktraceBreadcrumbFile

    init(breadcrumbSettings: BacktraceBreadcrumbSettings) throws {
        self.backtraceBreadcrumbFile = try BacktraceBreadcrumbFile(breadcrumbSettings)

        self.breadcrumbId = Date().millisecondsSince1970
        BreadcrumbsInfo.update(id: breadcrumbId, file: backtraceBreadcrumbFile.breadcrumbLogURL)

        super.init()
    }

    func addBreadcrumb(_ message: String,
                       attributes: [String: String]? = nil,
                       type: BacktraceBreadcrumbType,
                       level: BacktraceBreadcrumbLevel) -> Bool {
        let time = Date().millisecondsSince1970
        var breadcrumb: [String: Any] = ["timestamp": time,
                                         "id": breadcrumbId + 1,
                                         "level": level.description,
                                         "type": type.description,
                                         "message": message]
        breadcrumb["attributes"] = attributes

        guard backtraceBreadcrumbFile.addBreadcrumb(breadcrumb) else { return false }
        breadcrumbId += 1
        BreadcrumbsInfo.update(id: breadcrumbId, file: backtraceBreadcrumbFile.breadcrumbLogURL)
        return true
    }

    func clear() -> Bool {
        let result = backtraceBreadcrumbFile.clear()
        if result {
            breadcrumbId = Date().millisecondsSince1970
            BreadcrumbsInfo.update(id: breadcrumbId, file: backtraceBreadcrumbFile.breadcrumbLogURL)
        }
        return result
    }

    internal var getCurrentBreadcrumbId: Int? {
        return breadcrumbId
    }
}
