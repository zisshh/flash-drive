import Foundation

/// Reads the output of `rclone config create` / `config reconnect` one line at a time and keeps only what the
/// sign-in flow needs (01 §3.3). That output is **secret**: on success rclone prints the finished remote section,
/// `client_secret` and `token = {…}` included (review round 1, finding 7). So every line that is not one of the
/// recognised kinds below is dropped, and an event never carries text copied from the line except the auth URL
/// (loopback only) and an OAuth error code from a fixed list.
public enum AuthOutputParser {
    public enum Event: Equatable, Sendable {
        /// `http://127.0.0.1:<port>/auth?…` (or `localhost`): the page the user must open to sign in.
        case authURL(URL)
        /// rclone could not bind its fixed OAuth port 53682: another sign-in holds it.
        case portBusy
        /// The provider refused the client or the consent; carries only the OAuth error code.
        case providerRejected(String)
    }

    /// OAuth 2 error codes (RFC 6749 §4.1.2.1, §5.2) plus Google's redirect mismatch.
    public static let providerErrorCodes = [
        "invalid_client", "unauthorized_client", "access_denied", "invalid_grant", "invalid_scope",
        "redirect_uri_mismatch",
    ]

    public static func parse(_ line: String) -> Event? {
        if let url = authURL(in: line) { return .authURL(url) }
        if line.range(of: "address already in use", options: .caseInsensitive) != nil { return .portBusy }
        if let code = providerErrorCodes.first(where: { line.contains($0) }) { return .providerRejected(code) }
        return nil
    }

    /// rclone could not get the config password: the helper failed, no helper was allowed to ask, or the password
    /// does not decrypt the file (verified wording, 01 §5.2 and S5). Maps to `.configPasswordUnavailable` (F14).
    public static func isConfigPasswordFailure(_ line: String) -> Bool {
        let markers = ["password command failed", "--password-command returned", "unable to decrypt configuration",
                       "Couldn't decrypt configuration"]
        return markers.contains { line.range(of: $0, options: .caseInsensitive) != nil }
    }

    // MARK: - Internals

    private static let authURLPattern: NSRegularExpression = {
        // A compile-time constant; AuthOutputParserTests would catch a typo.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: #"http://(?:127\.0\.0\.1|localhost):[0-9]{1,5}/auth\?[A-Za-z0-9_.~%=&+-]+"#)
    }()

    private static func authURL(in line: String) -> URL? {
        let range = NSRange(line.startIndex..., in: line)
        guard let match = authURLPattern.firstMatch(in: line, range: range),
              let swiftRange = Range(match.range, in: line) else { return nil }
        let end = swiftRange.upperBound
        // `http://127.0.0.1:53682/auth?…` must end the token: a following character such as `.evil` is not loopback.
        if end < line.endIndex, !line[end].isWhitespace, !"\"'".contains(line[end]) { return nil }
        return URL(string: String(line[swiftRange]))
    }
}
