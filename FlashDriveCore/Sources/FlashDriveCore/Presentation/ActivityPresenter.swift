import Foundation

/// The activity window for one remote: its upload queue and its recent errors (01-architecture.md §6.2, §7 F4, F12,
/// F13). Problems are fixed sentences per error class; the error list shows rclone's own log lines, always through
/// `Redactor` (§5.5).
public struct ActivityModel: Equatable, Sendable {
    public var title: String
    public var summary: String
    public var uploads: [UploadRow]
    /// Plain sentences about what is wrong right now, most important first.
    public var problems: [String]
    /// Error and critical log lines, newest first.
    public var errors: [ActivityError]
    /// `.showLog` for this remote's full log file.
    public var logAction: UIAction

    public init(title: String, summary: String, uploads: [UploadRow] = [], problems: [String] = [],
                errors: [ActivityError] = [], logAction: UIAction) {
        self.title = title
        self.summary = summary
        self.uploads = uploads
        self.problems = problems
        self.errors = errors
        self.logAction = logAction
    }
}

public struct ActivityError: Equatable, Identifiable, Sendable {
    public var id: Int
    /// "2 min ago"; empty when the line had no time.
    public var when: String
    /// The redacted log message.
    public var text: String

    public init(id: Int, when: String, text: String) {
        self.id = id
        self.when = when
        self.text = text
    }
}

public enum ActivityPresenter {
    public static let maxErrors = 10
    public static let noErrorsText = "No errors recently."
    public static let uploadsHeading = "Uploads"
    public static let errorsHeading = "Recent errors"

    /// `log` is the remote's recent log tail (`JSONLogTailer`), oldest first; `activity` is nil while not mounted.
    public static func model(remote: RemoteRecord, activity: RemoteActivity?, log: [RcloneLogLine], now: Date) -> ActivityModel {
        ActivityModel(title: remote.displayName,
                      summary: summary(remote: remote, activity: activity),
                      uploads: MenuPresenter.uploadRows(activity),
                      problems: problems(activity),
                      errors: errors(log, now: now),
                      logAction: .showLog(AppPaths.standard(home: URL.homeDirectory).logFile(for: remote.id)))
    }

    private static func summary(remote: RemoteRecord, activity: RemoteActivity?) -> String {
        guard let activity else { return "\(remote.displayName) isn't mounted. Its uploads show here while it is." }
        if activity.queue.isEmpty { return "Everything is uploaded." }
        let uploading = activity.queue.filter(\.uploading).count
        return "\(uploading) uploading, \(activity.queue.count - uploading) waiting"
    }

    private static func problems(_ activity: RemoteActivity?) -> [String] {
        guard let activity else { return [] }
        var problems: [String] = []
        if let error = activity.lastError, let text = problemText(error) { problems.append(text) }
        if activity.erroredFiles > 0 {
            problems.append("\(StatusText.files(activity.erroredFiles)) couldn't upload yet. rclone keeps trying.")
        }
        if activity.cacheOutOfSpace { problems.append("The disk holding the cache is full. Free up space on this Mac.") }
        return problems
    }

    /// A fixed sentence for each class a user can act on or should know about. The classes that end or restart a
    /// mount are shown by the row's chip instead (nil here). `.other` is never quoted.
    public static func problemText(_ error: ClassifiedError) -> String? {
        switch error {
        case .authExpired: "The sign-in has expired. Choose Sign in again in the menu."
        case .dailyUploadLimit: "Daily upload limit reached: uploads resume after Google's reset"
        case .rateLimited: "The provider is limiting requests. rclone slows down and retries by itself."
        case .quotaExceeded: "Your storage is full. Free up space to keep uploading."
        case .network: "The provider can't be reached. Uploads resume when you're back online."
        case .configPasswordUnavailable: StatusText.passwordBannerText
        case .other: "rclone reported a problem. The recent errors below have the details."
        case .fuseMissing, .portInUse, .mountPointMissing, .unknownRemote, .unmountDetected: nil
        }
    }

    private static func errors(_ log: [RcloneLogLine], now: Date) -> [ActivityError] {
        let serious = log.enumerated().filter { ["error", "critical"].contains($0.element.level.lowercased()) }
        return serious.suffix(maxErrors).reversed().map { index, line in
            ActivityError(id: index, when: age(of: line.time, now: now), text: Redactor.redact(line.message))
        }
    }

    /// "just now", "42 s ago", "5 min ago", "2 h ago", "1 day ago".
    public static func age(of date: Date?, now: Date) -> String {
        guard let date else { return "" }
        let seconds = max(Int(now.timeIntervalSince(date)), 0)
        switch seconds {
        case ..<10: return "just now"
        case ..<60: return "\(seconds) s ago"
        case ..<3600: return "\(seconds / 60) min ago"
        case ..<86_400: return "\(seconds / 3600) h ago"
        default:
            let days = seconds / 86_400
            return days == 1 ? "1 day ago" : "\(days) days ago"
        }
    }
}
