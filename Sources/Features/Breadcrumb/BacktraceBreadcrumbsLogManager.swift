import Foundation

@objc class BacktraceBreadcrumbsLogManager: NSObject {

    private var breadcrumbId: Int
    private let backtraceBreadcrumbFile: BacktraceBreadcrumbFile
    private let info: BreadcrumbsInfo

    init(breadcrumbSettings: BacktraceBreadcrumbSettings,
         directory: URL? = nil, info: BreadcrumbsInfo = BreadcrumbsInfo()) throws {
        self.info = info
        self.backtraceBreadcrumbFile = try BacktraceBreadcrumbFile(breadcrumbSettings, directory: directory)

        self.breadcrumbId = Date().millisecondsSince1970
        if directory == nil {
            info.update(id: breadcrumbId, file: backtraceBreadcrumbFile.breadcrumbLogURL)
        } else {
            // Until the first successful write a previous session's file may still be on disk.
            info.update(id: nil, file: nil)
        }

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
        info.update(id: breadcrumbId, file: backtraceBreadcrumbFile.breadcrumbLogURL)
        return true
    }

    func clear() -> Bool {
        let result = backtraceBreadcrumbFile.clear()
        if result {
            breadcrumbId = Date().millisecondsSince1970
            info.update(id: breadcrumbId, file: backtraceBreadcrumbFile.breadcrumbLogURL)
        }
        return result
    }

    internal var getCurrentBreadcrumbId: Int? {
        return breadcrumbId
    }
}
