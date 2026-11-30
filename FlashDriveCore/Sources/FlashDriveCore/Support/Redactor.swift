import Foundation

/// Masks secrets in text before it is logged, shown or stored (01-architecture.md §3.0, §5.5).
/// Every log line, error message and UI string built from process output passes through here.
public enum Redactor {
    /// The replacement for a masked value.
    public static let mask = "***"

    /// Masks values for keys: client_secret, app_secret, token, access_token, refresh_token, pass, password,
    /// rc-pass, RCLONE_RC_PASS, RCLONE_CONFIG_PASS; and any JSON {"access_token": …} blob.
    /// Also masks `--…-pass/-password/-secret/-token <value>` flags, any `RCLONE_…PASS|PASSWORD|SECRET|TOKEN=` env
    /// assignment, and `Authorization: Basic|Bearer …` headers. Boolean values (`--ask-password=false`) are kept.
    public static func redact(_ text: String) -> String {
        var out = text
        out = replace(Pattern.accessTokenBlob, in: out) { _ in "{\(mask)}" }
        out = replace(Pattern.authorizationHeader, in: out) { $0[1] + mask }
        out = replace(Pattern.jsonStringValue, in: out) { $0[1] + mask + $0[2] }
        out = replace(Pattern.keyValue, in: out) { $0[1] + $0[2] + masked($0[3]) }
        out = replace(Pattern.flagValue, in: out) { $0[1] + $0[2] + masked($0[3]) }
        return out
    }

    /// Element-wise: a sensitive flag's separate value argument is masked whole; every other element goes
    /// through `redact(_:)`.
    public static func redact(arguments: [String]) -> [String] {
        var out: [String] = []
        out.reserveCapacity(arguments.count)
        for (index, arg) in arguments.enumerated() {
            if index > 0, isSensitiveFlag(arguments[index - 1]), !isBoolean(arg) {
                out.append(mask)
            } else {
                out.append(redact(arg))
            }
        }
        return out
    }

    // MARK: - Internals

    private static let keys = "client_secret|app_secret|access_token|refresh_token|token|password|pass|rc-pass|rc_pass"
    private static let flagSuffix = "pass|password|secret|token"
    private static let quoted = #""(?:[^"\\]|\\.)*""#

    private enum Pattern {
        static let accessTokenBlob = regex(#"\{[^{}]*"access_token"[^{}]*\}"#)
        static let authorizationHeader = regex(#"(Authorization:\s*(?:Basic|Bearer)\s+)[^\s"',;]+"#)
        static let jsonStringValue = regex(#"("(?:\#(keys))"\s*:\s*")(?:[^"\\]|\\.)*(")"#)
        static let keyValue = regex(
            #"((?<![A-Za-z0-9_-])(?:--)?(?:\#(keys))|(?<![A-Za-z0-9_])RCLONE_[A-Z0-9_]*(?:PASS|PASSWORD|SECRET|TOKEN))"#
                + #"(\s*=\s*)(?!(?:true|false)\b)(\#(quoted)|\{[^{}]*\}|[^\s,;&"']+)"#
        )
        static let flagValue = regex(
            #"((?<![A-Za-z0-9_-])--[A-Za-z0-9-]*(?:\#(flagSuffix)))(\s+)(?!(?:true|false)\b)(\#(quoted)|[^\s"'\-][^\s"']*)"#
        )
        static let sensitiveFlag = regex(#"^--[A-Za-z0-9-]*(?:\#(flagSuffix))$"#)
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // The patterns are compile-time constants; a failure here is a programming error caught by RedactorTests.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static func masked(_ value: String) -> String {
        value.hasPrefix("\"") ? "\"\(mask)\"" : mask
    }

    private static func isSensitiveFlag(_ arg: String) -> Bool {
        let range = NSRange(arg.startIndex..., in: arg)
        return Pattern.sensitiveFlag.firstMatch(in: arg, range: range) != nil
    }

    private static func isBoolean(_ arg: String) -> Bool {
        arg.lowercased() == "true" || arg.lowercased() == "false"
    }

    /// Replaces every match; `build` receives the capture groups (index 0 = whole match, missing groups = "").
    private static func replace(_ regex: NSRegularExpression, in text: String,
                                build: ([String]) -> String) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        var cursor = 0
        for match in matches {
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let groups = (0..<match.numberOfRanges).map { index -> String in
                let range = match.range(at: index)
                return range.location == NSNotFound ? "" : ns.substring(with: range)
            }
            result += build(groups)
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }
}
