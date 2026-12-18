import Foundation

@objc public enum BacktraceBreadcrumbType: Int {

    case manual = 1
    case log = 2
    case navigation = 3
    case http = 4
    case system = 5
    case user = 6
    case configuration = 7

    public var description: String {
        switch self {
        case .manual:
            return "manual"
        case .log:
            return "log"
        case .navigation:
            return "navigation"
        case .http:
            return "http"
        case .system:
            return "system"
        case .user:
            return "user"
        case .configuration:
            return "configuration"
        }
    }

    public static let all: [BacktraceBreadcrumbType] = [.manual, .log, .navigation, .http, .system, .user, .configuration]

    public static let none: [BacktraceBreadcrumbType] = []
}

@objc public enum BacktraceBreadcrumbLevel: Int {

    case debug = 1
    case info = 2
    case warning = 3
    case error = 4
    case fatal = 5

    public var description: String {
        switch self {
        case .debug:
            return "debug"
        case .info:
            return "info"
        case .warning:
            return "warning"
        case .error:
            return "error"
        case .fatal:
            return "fatal"
        }
    }
}

@objc public class BacktraceBreadcrumbs: NSObject {

    private var breadcrumbsLogManager: BacktraceBreadcrumbsLogManager?
    private var backtraceNotificationObserver: BacktraceNotificationObserver?
    private var breadcrumbLevel: BacktraceBreadcrumbLevel?
    private var breadcrumbTypes: [BacktraceBreadcrumbType]?
    private(set) var isBreadcrumbsEnabled: Bool = false
    private let lifecycleLock = NSRecursiveLock()
    var scopeDidChange: (() -> Void)?
    private var shutdownRequested = false
    private var retainedShutdownObserver: BacktraceNotificationObserver?
    private let directory: URL?
    private let info: BreadcrumbsInfo

    public override convenience init() {
        self.init(directory: nil, info: BreadcrumbsInfo())
    }

    init(directory: URL?, info: BreadcrumbsInfo) {
        self.directory = directory
        self.info = info
        super.init()
    }

    public func enableBreadcrumbs(_ breadcrumbSettings: BacktraceBreadcrumbSettings = BacktraceBreadcrumbSettings()) {
        lifecycleLock.lock()
        guard !shutdownRequested else {
            lifecycleLock.unlock()
            return
        }
        do {
            let manager = try BacktraceBreadcrumbsLogManager(breadcrumbSettings: breadcrumbSettings,
                                                            directory: directory, info: info)
            backtraceNotificationObserver?.disableNotificationObserver()
            backtraceNotificationObserver = nil
            breadcrumbLevel = breadcrumbSettings.breadcrumbLevel
            breadcrumbTypes = breadcrumbSettings.breadcrumbTypes
            breadcrumbsLogManager = manager
            isBreadcrumbsEnabled = true
            if breadcrumbSettings.breadcrumbTypes.contains(.system) {
                backtraceNotificationObserver = BacktraceNotificationObserver(breadcrumbs: self)
                backtraceNotificationObserver?.enableNotificationObserver()
            }
            if allowBreadcrumbsToAdd(.info) {
                _ = manager.addBreadcrumb("Breadcrumbs enabled.", attributes: nil, type: .system, level: .info)
            }
        } catch {
            disableLocked()
            BacktraceLogger.warning("Could not enable breadcrumb collection.")
        }
        lifecycleLock.unlock()
        scopeDidChange?()
    }

    public func disableBreadcrumbs() {
        lifecycleLock.lock()
        let changed = isBreadcrumbsEnabled
        if changed { disableLocked() }
        lifecycleLock.unlock()
        if changed { scopeDidChange?() }
    }

    private func disableLocked() {
        isBreadcrumbsEnabled = false
        backtraceNotificationObserver?.disableNotificationObserver()
        backtraceNotificationObserver = nil
        breadcrumbsLogManager = nil
        breadcrumbTypes = nil
        breadcrumbLevel = nil
        info.update(id: nil, file: nil)
    }

    public func addBreadcrumb(_ message: String,
                       attributes: [String: String]? = nil,
                       type: BacktraceBreadcrumbType = BacktraceBreadcrumbType.manual,
                       level: BacktraceBreadcrumbLevel = BacktraceBreadcrumbLevel.info) -> Bool {
        lifecycleLock.lock()
        let added = !shutdownRequested && allowBreadcrumbsToAdd(level)
            && breadcrumbsLogManager?.addBreadcrumb(message, attributes: attributes, type: type, level: level) == true
        lifecycleLock.unlock()
        if added { scopeDidChange?() }
        return added
    }

    func allowBreadcrumbsToAdd(_ level: BacktraceBreadcrumbLevel) -> Bool {
        guard let breadcrumbLevel = self.breadcrumbLevel else {
            return false
        }

        return isBreadcrumbsEnabled && breadcrumbLevel.rawValue <= level.rawValue
    }

    public func clear() -> Bool {
        lifecycleLock.lock()
        let cleared = !shutdownRequested && breadcrumbsLogManager?.clear() == true
        lifecycleLock.unlock()
        if cleared { scopeDidChange?() }
        return cleared
    }

    public var getCurrentBreadcrumbId: Int? {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard !shutdownRequested else { return nil }
        return breadcrumbsLogManager?.getCurrentBreadcrumbId
    }

    internal var isShutdown: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return shutdownRequested
    }

    /// Permanently stops breadcrumb collection for a client retained solely to own a native crash-handler callback.
    /// Public `disableBreadcrumbs()` remains restartable.
    internal func shutdownForNativeBridge() {
        lifecycleLock.lock()
        guard !shutdownRequested else {
            lifecycleLock.unlock()
            return
        }
        shutdownRequested = true
        // Some platform notification APIs use an unretained callback context.
        // Keep the stopped observer tree alive with the process-lifetime bridge client so an already-running callback cannot dereference released memory after Disable.
        retainedShutdownObserver = backtraceNotificationObserver
        let changed = isBreadcrumbsEnabled
        if changed { disableLocked() }
        lifecycleLock.unlock()
        if changed { scopeDidChange?() }
    }
}
