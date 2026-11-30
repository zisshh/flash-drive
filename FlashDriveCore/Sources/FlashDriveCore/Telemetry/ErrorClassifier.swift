import Foundation

/// Maps rclone text (a JSON log line's `msg`, or `core/stats.lastError`) to a `ClassifiedError`
/// (01-architecture.md §7). Matching is case-insensitive substring, in a fixed order:
/// the verified start-up strings first, then `authExpired`, then `dailyUploadLimit` **before** `rateLimited` and
/// `quotaExceeded` (07 D11), then `network`.
///
/// This classifies a **running** mount's text. An exited process is S4's `ExitClassifier`, which keeps its own
/// copy of the verified strings (slices cannot import each other).
///
/// Every `.other(text)` this returns has passed through `Redactor` and is at most `maxOtherLength` characters.
public enum ErrorClassifier {
    /// The longest text an `.other` case carries.
    public static let maxOtherLength = 512

    /// A log line's `msg`. nil = no class matched (benign or unknown text).
    /// The one exception is the FUSE-T start race, `mount stopped before calling Init` **without**
    /// `cannot find FUSE` (07 D1): that is `.other(msg)`, never `.fuseMissing`.
    public static func classify(logMessage: String) -> ClassifiedError? {
        let text = logMessage.lowercased()
        if let match = match(text) { return match }
        if text.contains("mount stopped before calling init") { return other(logMessage) }
        return nil
    }

    /// `core/stats.lastError`. It is always an error, so unmatched non-blank text is `.other(redacted text)`.
    /// The caller classifies it only when `core/stats.errors` grew: `lastError` is sticky for the process lifetime.
    public static func classify(lastError: String) -> ClassifiedError? {
        if let match = classify(logMessage: lastError) { return match }
        return lastError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : other(lastError)
    }

    /// A whole log line, with rclone's level taken into account:
    /// - `unmount detected` is logged at **info**, so it counts at every level;
    /// - other classes count at `warning` and above, and on plain-text lines (level "", 06 §6 item 11);
    /// - an `error`/`critical` line that matches nothing is `.other(redacted msg)`.
    public static func classify(line: RcloneLogLine) -> ClassifiedError? {
        let level = line.level.lowercased()
        guard let match = classify(logMessage: line.message) else {
            return errorLevels.contains(level) ? other(line.message) : nil
        }
        if match == .unmountDetected || level.isEmpty || warningAndAbove.contains(level) { return match }
        return nil
    }

    /// A line that proves uploads work again (06 §5): it clears a held error class.
    public static func isSuccess(_ line: RcloneLogLine) -> Bool {
        let text = line.message.lowercased()
        return successMarkers.contains { text.contains($0) }
    }

    /// The `MountHealth` a class means for a running mount, or nil if it does not change health.
    /// `dailyUploadLimit` is `.rateLimited` (rclone backs off and keeps the files; no restart, 07 D11).
    public static func health(for error: ClassifiedError) -> MountHealth? {
        switch error {
        case .authExpired: return .authExpired
        case .rateLimited, .dailyUploadLimit: return .rateLimited
        case .quotaExceeded: return .quotaExceeded
        case .network: return .offline
        case .fuseMissing, .portInUse, .mountPointMissing, .unknownRemote, .configPasswordUnavailable,
             .unmountDetected, .other:
            return nil
        }
    }

    // MARK: - Internals

    private static let errorLevels: Set<String> = ["error", "critical", "alert", "emergency"]
    private static let warningAndAbove: Set<String> = errorLevels.union(["warning"])
    private static let successMarkers = ["upload succeeded", "copied (new)", "copied (replaced existing)"]

    /// Ordered rules; substrings are lowercase. The first rule with a matching substring wins.
    private static let rules: [(ClassifiedError, [String])] = [
        // Verified (06 §5, review round 1).
        (.configPasswordUnavailable, ["password command failed", "unable to decrypt configuration"]),
        (.unknownRemote, ["didn't find section in config file"]),
        (.fuseMissing, ["cgofuse: cannot find fuse"]),
        (.portInUse, ["bind: address already in use"]),
        (.mountPointMissing, ["exit status 66"]),
        (.unmountDetected, ["unmount detected"]),
        // UNVERIFIED wording (06 §7); fixtures are replaced in M-11.
        (.authExpired, ["invalid_grant", "oauth2: cannot fetch token", "token expired",
                        "invalid_access_token", "expired_access_token"]),
        (.dailyUploadLimit, ["uploadlimitexceeded", "dailylimitexceeded"]),
        (.rateLimited, ["ratelimitexceeded", "too_many_requests"]),
        (.quotaExceeded, ["storagequotaexceeded", "insufficient_space", "quotaexceeded"]),
        (.network, ["no such host", "network is unreachable", "connection refused", "i/o timeout"]),
    ]

    /// `429` as a number on its own, so `IMG_4290.jpg` or `v1.429a` do not count.
    private static let status429 = regex(#"(?<![a-z0-9_./-])429(?![a-z0-9_./-])"#)

    private static func match(_ lowercased: String) -> ClassifiedError? {
        // Drive's per-file download cap is not "storage full"; keep it out of quotaExceeded.
        let text = lowercased.replacingOccurrences(of: "downloadquotaexceeded", with: "")
        if let rule = rules.first(where: { rule in rule.1.contains { text.contains($0) } }) { return rule.0 }
        let range = NSRange(text.startIndex..., in: text)
        return status429.firstMatch(in: text, range: range) == nil ? nil : .rateLimited
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // A compile-time constant; a failure is a programming error caught by ErrorClassifierTests.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern)
    }

    private static func other(_ text: String) -> ClassifiedError {
        let redacted = Redactor.redact(text.trimmingCharacters(in: .whitespacesAndNewlines))
        return .other(String(redacted.prefix(maxOtherLength)))
    }
}
