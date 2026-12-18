import Foundation

/// Backtrace error-free metrics settings
@objc public class BacktraceMetricsSettings: NSObject {

    /// Maximum retained event records. Reaching the threshold requests a batch.
    @objc public var maxEventsCount: Int = 350

    /// Interval in seconds between scheduled send attempts. Zero leaves startup, explicit and threshold sends enabled.
    /// Default: 30 minutes (1800 seconds)
    @objc public var timeInterval: Int = 1800

    /// Time interval in seconds between retries of sending metrics reports. Some backoff and fuzzing is applied.
    /// Default: 10 seconds
    @objc public var retryInterval: Int = 10

    /// Maximum number of retries. Default `3`.
    @objc public var retryLimit: Int = 3

    /// Custom submission URL. An empty value uses the default HTTPS metrics service.
    @objc public var customSubmissionUrl: String = ""
}
