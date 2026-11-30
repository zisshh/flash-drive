import Foundation
import Testing
@testable import FlashDriveCore

@Suite("Redactor")
struct RedactorTests {
    static let secret = "FIXTURE-SECRET-1"

    @Test("key=value forms are masked", arguments: [
        "client_secret=FIXTURE-SECRET-1",
        "app_secret=FIXTURE-SECRET-1",
        "token=FIXTURE-SECRET-1",
        "access_token=FIXTURE-SECRET-1",
        "refresh_token=FIXTURE-SECRET-1",
        "pass=FIXTURE-SECRET-1",
        "password=FIXTURE-SECRET-1",
        "rc-pass=FIXTURE-SECRET-1",
        "RCLONE_RC_PASS=FIXTURE-SECRET-1",
        "RCLONE_CONFIG_PASS=FIXTURE-SECRET-1",
        "--rc-pass=FIXTURE-SECRET-1",
        "client_secret = FIXTURE-SECRET-1",
        "CLIENT_SECRET=FIXTURE-SECRET-1"
    ])
    func keyValue(_ text: String) {
        let out = Redactor.redact(text)
        #expect(!out.contains(Self.secret), "\(out)")
        #expect(out.contains("***"))
    }

    @Test func keepsKeyNamesAndSurroundingText() {
        let out = Redactor.redact("rclone config create gd drive client_id=abc.apps.googleusercontent.com client_secret=FIXTURE-SECRET-1 scope=drive")
        #expect(out == "rclone config create gd drive client_id=abc.apps.googleusercontent.com client_secret=*** scope=drive")
    }

    @Test func jsonStringValues() {
        let out = Redactor.redact(#"{"client_secret": "FIXTURE-SECRET-1", "name": "gd", "password":"FIXTURE-SECRET-1"}"#)
        #expect(!out.contains(Self.secret))
        #expect(out.contains(#""name": "gd""#))
    }

    @Test func tokenBlobInConfigLine() {
        // swiftlint:disable:next line_length
        let line = #"token = {"access_token":"ya29.FIXTURE-SECRET-1","token_type":"Bearer","refresh_token":"1//FIXTURE-SECRET-1","expiry":"2026-11-27T10:00:00Z"}"#
        let out = Redactor.redact(line)
        #expect(!out.contains("FIXTURE-SECRET-1"), "\(out)")
        #expect(out.hasPrefix("token = "))
    }

    @Test func bareAccessTokenBlob() {
        let out = Redactor.redact(#"error: {"access_token": "ya29.FIXTURE-SECRET-1", "expires_in": 3599} rejected"#)
        #expect(!out.contains("FIXTURE-SECRET-1"), "\(out)")
        #expect(out.hasPrefix("error: "))
        #expect(out.hasSuffix(" rejected"))
    }

    @Test func rcloneDebugEnvironmentLine() {
        // Plain-text line rclone prints at DEBUG (06 §5, §6 item 10).
        // swiftlint:disable:next line_length
        let line = #"2026/11/27 13:00:00 DEBUG : Setting --rc-pass "FIXTURE-SECRET-1" from environment variable RCLONE_RC_PASS="FIXTURE-SECRET-1""#
        let out = Redactor.redact(line)
        #expect(!out.contains(Self.secret), "\(out)")
        #expect(out.contains("Setting --rc-pass"))
    }

    @Test func flagWithSpaceSeparatedValue() {
        #expect(Redactor.redact("--rc-pass FIXTURE-SECRET-1 --rc") == "--rc-pass *** --rc")
        #expect(!Redactor.redact("--drive-client-secret FIXTURE-SECRET-1").contains(Self.secret))
    }

    @Test func basicAuthorizationHeader() {
        let out = Redactor.redact("Authorization: Basic Zm9vOkZJWFRVUkUtU0VDUkVULTE=")
        #expect(!out.contains("Zm9vOkZJWFRVUkUtU0VDUkVULTE="))
    }

    @Test("benign text is untouched", arguments: [
        "token expired",
        "oauth2: cannot fetch token: 400 Bad Request",
        "vfs cache: queuing for upload in 5s",
        "--password-command \"/Applications/FlashDrive.app/Contents/MacOS/FlashDrive --rclone-config-password\"",
        "RCLONE_PASSWORD_COMMAND=/usr/bin/true",
        "bypass=1 passed=yes token_type=Bearer",
        "Copied (new)"
    ])
    func benign(_ text: String) {
        #expect(Redactor.redact(text) == text)
    }

    @Test func argumentsSeparateFlagValue() {
        let args = ["mount", "gd:", "/mnt", "--rc-pass", "FIXTURE-SECRET-1", "--rc-user", "u", "--vfs-cache-mode", "full"]
        let expected = ["mount", "gd:", "/mnt", "--rc-pass", "***", "--rc-user", "u", "--vfs-cache-mode", "full"]
        #expect(Redactor.redact(arguments: args) == expected)
    }

    @Test func argumentsKeyValue() {
        let args = ["config", "create", "gd", "drive", "client_id=x.apps.googleusercontent.com", "client_secret=FIXTURE-SECRET-1"]
        let out = Redactor.redact(arguments: args)
        #expect(out[4] == "client_id=x.apps.googleusercontent.com")
        #expect(out[5] == "client_secret=***")
    }

    @Test func argumentsKeepPasswordCommand() {
        let args = ["--password-command", "\"/x/FlashDrive\" --rclone-config-password", "--ask-password=false"]
        #expect(Redactor.redact(arguments: args) == args)
    }

    @Test func processSpecDescriptionHidesEnvValuesAndSecrets() {
        let spec = ProcessSpec(
            executable: URL(fileURLWithPath: "/usr/local/bin/rclone"),
            arguments: ["config", "create", "gd", "drive", "client_secret=FIXTURE-SECRET-1"],
            environment: ["RCLONE_RC_PASS": "FIXTURE-SECRET-1", "HOME": "/Users/x"])
        let text = spec.redactedDescription
        #expect(!text.contains(Self.secret), "\(text)")
        #expect(!text.contains("/Users/x"))
        #expect(text.contains("RCLONE_RC_PASS"))
        #expect(text.hasPrefix("/usr/local/bin/rclone config create gd drive client_secret=***"))
    }
}
