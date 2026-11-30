import Foundation

/// Builds the value of rclone's `--password-command` (S3, 01-architecture.md §4.2).
///
/// rclone parses that flag as a SpaceSepList: fields separated by single spaces, CSV-quoted [R2]
/// ("if the path to the executable contains a space, it must be quoted too"). The rule here is RFC 4180
/// with ' ' as the separator, which is what Go's encoding/csv reads:
/// - a field is wrapped in double quotes if it is empty or contains whitespace or a double quote;
/// - inside quotes, a double quote is written twice.
///
/// The result is ONE argv element (no shell is involved), so nothing else is escaped.
public enum PasswordCommandQuoting {
    public static func quote(_ executable: URL, _ args: [String]) -> String {
        ([executable.path] + args).map(quoteField).joined(separator: " ")
    }

    static func quoteField(_ field: String) -> String {
        let needsQuotes = field.isEmpty || field.contains { $0 == "\"" || $0.isWhitespace }
        guard needsQuotes else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
