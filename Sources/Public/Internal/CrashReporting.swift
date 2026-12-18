import Foundation

protocol CrashReporting {
    func generateLiveReport(exception: NSException?,
                            attributes: Attributes,
                            attachmentPaths: [String]) throws -> BacktraceReport
    func pendingCrashReport(storage: BacktraceStorage?) throws -> BacktraceReport
    func purgePendingCrashReport(storage: BacktraceStorage?) throws
    func hasPendingCrashes() -> Bool
    func enableCrashReporting() throws
    func publishScope(attributes: Attributes, attachments: Attachments)
}
