import Foundation

#if BACKTRACE_UNITY_PREFIXED_PLCRASHREPORTER
import BTUnityCrashReporter
#else
import CrashReporter
#endif
import MachO

/// Keep the marker and sidecars in the same client scope during both startup and recovery.
struct BacktraceOomStorage {
    let storage: BacktraceStorage?
    let oomFileURL: URL?

    init(storage: BacktraceStorage? = nil, fallbackDirectory: URL? = nil) {
        self.storage = storage
        let directory = storage?.metadata ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        oomFileURL = (directory ?? fallbackDirectory)?.appendingPathComponent("BacktraceOomState.plist")
    }

    var reportAttributes: Attributes? {
        get { try? AttributesStorage.retrieve(fileName: "oom_report", directoryUrl: storage?.metadata) }
        nonmutating set {
            do {
                if let newValue = newValue {
                    try AttributesStorage.store(newValue, fileName: "oom_report", directoryUrl: storage?.metadata)
                } else {
                    try AttributesStorage.remove(fileName: "oom_report", directoryUrl: storage?.metadata)
                }
            } catch {
                BacktraceLogger.error("Unable to update stored OOM report attributes")
            }
        }
    }

    var reportAttachments: Attachments? {
        get { try? AttachmentsStorage.retrieve(fileName: "oom_report", directoryUrl: storage?.metadata) }
        nonmutating set {
            do {
                if let newValue = newValue {
                    try AttachmentsStorage.store(newValue, fileName: "oom_report", directoryUrl: storage?.metadata)
                } else {
                    try AttachmentsStorage.remove(fileName: "oom_report", directoryUrl: storage?.metadata)
                }
            } catch {
                BacktraceLogger.error("Unable to update stored OOM report attachments")
            }
        }
    }

    /// Removes persisted OOM flag + cached attrs/attachments.
    func clean() {
        if let url = oomFileURL { _ = unlink(url.path) }
        reportAttributes  = nil
        reportAttachments = nil
    }
}

/// Handles low‑memory warnings and, on the next launch, decides if the previous session ended in an OOM crash.
///
/// **Thread‑safety:**
/// Every public entry‑point hops onto a dedicated serial `queue` : `DispatchQueue`
/// Callers may invoke the watcher from *any* context without risk of races.
/// Internal helpers prefixed with `_` expect to already be on that queue.
final class BacktraceOomWatcher {

    /// Milliseconds after handling a low‑memory warning during which further warnings are ignored.
    /// default is 60 seconds
    var quietTimeInMillis: Int = 60_000

    // MARK: Dependencies

    private let store: BacktraceOomStorage
    private let crashReporter: CrashReporting
    private(set) var attributesProvider: AttributesProvider
    let submissionCoordinator: BacktraceSubmissionCoordinator<PersistentRepository<BacktraceReport>>
    let repository: PersistentRepository<BacktraceReport>
    private let oomMode: BacktraceOomMode

    // MARK: Concurrency

    /// Serial queue for all heavy or file‑system work to keep launch fast and avoid races.
    internal let queue: DispatchQueue
    private let lifecycleLock = NSLock()
    private let stateIOLock = NSRecursiveLock()
    private var shutdownRequested = false
    private let currentSessionIdentifier: String

    // MARK: Application State (persisted across launches)

    internal struct ApplicationInfo: Codable {
        var state: ApplicationState = .active
        var debugger: Bool          = DebuggerChecker.isAttached()
        var appVersion: String      = BacktraceOomWatcher.appVersion()
        var osVersion: String       = ProcessInfo.processInfo.operatingSystemVersionString
        var memoryWarningReceived   = false
        var memoryWarningTimestamp: Int?
        /// Identifies the process session that owns this marker.
        /// Older marker files decode this as `nil`, which deliberately prevents a new client from deleting them during Disable.
        var sessionIdentifier: String? = UUID().uuidString
    }

    internal enum ApplicationState: String, Codable { case active, inactive, background }

    /// In‑memory copy of the current session’s state (serialised to disk on mutation).
    internal var state: ApplicationInfo

    // MARK: Init / Deinit

    init(repository: PersistentRepository<BacktraceReport>,
         crashReporter: CrashReporting,
         attributes: AttributesProvider,
         submissionCoordinator: BacktraceSubmissionCoordinator<PersistentRepository<BacktraceReport>>,
         oomMode: BacktraceOomMode,
         storage: BacktraceStorage? = nil,
         qos: DispatchQoS = .utility) {

        self.repository       = repository
        self.crashReporter    = crashReporter
        self.attributesProvider = attributes
        self.submissionCoordinator = submissionCoordinator
        self.oomMode          = oomMode
        self.queue            = DispatchQueue(label: "com.backtrace.oom", qos: qos)
        let sessionIdentifier = UUID().uuidString
        self.currentSessionIdentifier = sessionIdentifier
        self.state = ApplicationInfo(sessionIdentifier: sessionIdentifier)

        self.store = BacktraceOomStorage(storage: storage, fallbackDirectory: repository.url.deletingLastPathComponent())
    }

    convenience init(repository: PersistentRepository<BacktraceReport>,
                     crashReporter: CrashReporting,
                     attributes: AttributesProvider,
                     backtraceApi: BacktraceApi,
                     oomMode: BacktraceOomMode,
                     qos: DispatchQoS = .utility) {
        let coordinator = BacktraceSubmissionCoordinator(api: backtraceApi,
                                                         repository: repository,
                                                         retryLimit: repository.settings.retryLimit)
        self.init(repository: repository,
                  crashReporter: crashReporter,
                  attributes: attributes,
                  submissionCoordinator: coordinator,
                  oomMode: oomMode,
                  qos: qos)
    }

    // MARK: Public API (non-blocking)

    internal var isShutdown: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return shutdownRequested
    }

    func start() {
        guard oomMode != .none, !isShutdown else { return }
        
        queue.async { [weak self] in
            guard let self = self, !self.isShutdown else { return }
            if self._sendPendingOomReports() {
                self._saveState()
            }
        }
    }

    func appChangedState(_ newState: ApplicationState) {
        guard !isShutdown else { return }
        queue.async { [weak self] in
            guard let self = self, !self.isShutdown else { return }
            self.state.state = newState
            self._saveState()
        }
    }

    /// A normal termination wipes the OOM marker
    func handleTermination() {
        guard !isShutdown else { return }
        queue.async { [weak self] in
            guard let self = self, !self.isShutdown else { return }
            self.store.clean()
        }
    }

    func handleLowMemoryWarning() {
        guard !isShutdown else { return }
        queue.async { [weak self] in
            guard let self = self, !self.isShutdown else { return }
            let now = Date().millisecondsSince1970
            // ignore if within quiet window
            if let last = self.state.memoryWarningTimestamp,
               now - last < self.quietTimeInMillis {
                return
            }
            
            self.state.memoryWarningTimestamp = now
            self.state.memoryWarningReceived  = true
            
            // Capture the same generation before acquiring the OOM file lock.
            let scope = self.attributesProvider.reportScope()
            var attrs = scope.attributes
            attrs["error.message"] = "Out of memory detected."
            attrs["error.type"] = "Low Memory"
            attrs["memory.warning.timestamp"] = now
            attrs["state"] = self.state.state.rawValue
            
            if let footprint = Self.currentMemoryFootprint() {
                attrs["memory.footprint.bytes"] = footprint
            }
            
            self.stateIOLock.lock()
            defer { self.stateIOLock.unlock() }
            guard !self.isShutdown else { return }
            self.store.reportAttributes = attrs
            self.store.reportAttachments = scope.attachments
            self._saveState()
        }
    }

    // MARK: Private – only run on `queue`
    @discardableResult
    // swiftlint:disable:next identifier_name
    internal func _sendPendingOomReports() -> Bool {
        guard !isShutdown else { return false }
        guard let url = store.oomFileURL,
              FileManager.default.fileExists(atPath: url.path),
              let previousState = _loadPreviousState() else { return true }
        guard !isShutdown else { return false }

        guard _shouldReportOom(previousState) else {
            return cleanPendingStateIfActive()
        }

        guard _reportOom() else {
            BacktraceLogger.error("Unable to submit or persist pending OOM report; retaining its state")
            return false
        }
        // A terminal server response or durable repository handoff owns this report now.
        // Clean the previous-session marker even when Disable raced after transport completion.
        return cleanPendingStateAfterDurableSubmission()
    }

    private func _shouldReportOom(_ prev: ApplicationInfo) -> Bool {
        
        guard prev.memoryWarningReceived else { return false }
        guard !prev.debugger else { return false }
        guard prev.osVersion == ProcessInfo.processInfo.operatingSystemVersionString else { return false }
        guard prev.appVersion == Self.appVersion() else { return false }
        return true
    }

    private func _reportOom() -> Bool {
        // oomMode to use [.light, .full]
        // never called if oomMode == .none.
        switch oomMode {
        case .light:
            if _sendLightweightOom() { return true }
            BacktraceLogger.warning("Lightweight OOM capture failed – retrying with full report.")
            // fall back on .full if .light fails
            fallthrough
        case .full:
            return _sendFullOom()
            // edge case (watcher not created in `.none`)
        case .none:
            return true
        }
    }

    // MARK: Report styles

    /// .light path: current thread only, no symbolication – returns `true` on success.
    private func _sendLightweightOom() -> Bool {
        // PLCrashReporterSymbolicationStrategyNone = [] due to how Swift interoperates with objc
        // because PLCrashReporterSymbolicationStrategy is defined as an NS_OPTIONS.
        let cfg: PLCrashReporterConfig?
        if let storage = store.storage {
            cfg = PLCrashReporterConfig(signalHandlerType: .BSD, symbolicationStrategy: [], basePath: storage.crashes.path)
        } else {
            cfg = PLCrashReporterConfig(signalHandlerType: .BSD, symbolicationStrategy: [])
        }
        guard let cfg = cfg else { return false }
        let lightReporter = PLCrashReporter(configuration: cfg)
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }

        guard let data = try? lightReporter?.generateLiveReport(withThread: thread, exception: nil),
              let report = try? BacktraceReport(report: data,
                                                attributes: self.store.reportAttributes ?? [:],
                                                attachmentPaths: self.store.reportAttachments?.map(\.path) ?? []) else {
            return false
        }
        return sendOrPersist(report)
    }

    /// Full path: legacy behaviour (all threads, symbolicated).
    private func _sendFullOom() -> Bool {
        guard let live = try? crashReporter.generateLiveReport(exception: nil,
                                                               attributes: [:],
                                                               attachmentPaths: [])
        else {
            BacktraceLogger.warning("Unable to construct full OOM crash report.")
            return false
        }
        
        guard let report = try? BacktraceReport(report: live.reportData,
                                                attributes: self.store.reportAttributes ?? [:],
                                                attachmentPaths: self.store.reportAttachments?.map(\.path) ?? []) else {
            return false
        }
        return sendOrPersist(report)
    }

    private func sendOrPersist(_ report: BacktraceReport) -> Bool {
        guard !isShutdown else { return false }
        return submissionCoordinator.submit(report, origin: .outOfMemory).isDurable
    }

    // MARK: State persistence
    // swiftlint:disable:next identifier_name
    internal func _loadPreviousState() -> ApplicationInfo? {
        guard let url = store.oomFileURL,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListDecoder().decode(ApplicationInfo.self, from: data)
    }

    private func _saveState() {
        stateIOLock.lock()
        defer { stateIOLock.unlock() }
        guard !isShutdown else { return }
        guard let url = store.oomFileURL,
              let data = try? PropertyListEncoder().encode(state) else { return }
        try? data.write(to: url, options: .atomic)
    }

    // MARK: Helpers

    /// Makes queued and in-flight OOM continuations observe shutdown before transport cancellation can unblock them.
    /// This phase never waits for the OOM queue.
    internal func prepareForShutdown() {
        lifecycleLock.lock()
        shutdownRequested = true
        lifecycleLock.unlock()
    }

    /// Removes only this process session's marker.
    /// A previous-session marker is preserved so a Disable racing startup OOM replay cannot lose a report that has not yet been submitted or durably persisted.
    internal func finishShutdown() {
        stateIOLock.lock()
        cleanCurrentSessionStateLocked()
        stateIOLock.unlock()
    }

    /// Stops queued OOM submission and state work without waiting for a possibly blocked queue.
    internal func shutdown() {
        prepareForShutdown()
        finishShutdown()
    }

    private func cleanCurrentSessionState() {
        stateIOLock.lock()
        cleanCurrentSessionStateLocked()
        stateIOLock.unlock()
    }

    private func cleanCurrentSessionStateLocked() {
        guard let markerURL = store.oomFileURL,
              let markerData = try? Data(contentsOf: markerURL),
              let markerState = try? PropertyListDecoder().decode(ApplicationInfo.self, from: markerData),
              markerState.sessionIdentifier == currentSessionIdentifier else {
            return
        }
        store.clean()
    }

    private func cleanPendingStateIfActive() -> Bool {
        stateIOLock.lock()
        defer { stateIOLock.unlock() }
        guard !isShutdown else { return false }
        store.clean()
        return true
    }

    private func cleanPendingStateAfterDurableSubmission() -> Bool {
        stateIOLock.lock()
        defer { stateIOLock.unlock() }
        store.clean()
        return true
    }

    internal static func appVersion() -> String {
        let dict = Bundle.main.infoDictionary
        // appVersion is also known as the marketing version as shown on the app store buildVersion is usually the build number
        let app  = dict?["CFBundleShortVersionString"] as? String ?? ""
        let build = dict?["CFBundleVersion"]           as? String ?? ""
        return app + "-" + build
    }

    /// Returns the resident size of the current process in bytes or `nil` if unavailable.
    private static func currentMemoryFootprint() -> UInt64? {
        var info  = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info)) / 4
        let kerr  = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kerr == KERN_SUCCESS ? UInt64(info.resident_size) : nil
    }
}
