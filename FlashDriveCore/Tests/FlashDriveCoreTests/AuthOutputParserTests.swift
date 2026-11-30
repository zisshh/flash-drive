import Foundation
import Testing
@testable import FlashDriveCore

/// The `Fixtures/config-create/` files (S5). `success.txt` is the remote section `rclone config create` prints on
/// stdout when it succeeds; its shape (`[name]`, `type = …`, one `key = value` per line) was verified on rclone
/// v1.76.0 with a `local` remote (review round 1 and S5), and the Drive keys follow 01 §4.4 with fake values.
/// The NOTICE lines in `drive-auth-url.txt` and the bind error in `port-busy.txt` follow rclone's oauthutil
/// wording; they were never captured from a real Drive sign-in (no cloud account), so the parser keys only on the
/// stable parts: an `http://127.0.0.1:<port>/auth?…` URL and "address already in use".
enum ConfigCreateFixture {
    static let secrets = ["FIXTURE-SECRET-1", "FIXTURE-SECRET-2", "FIXTURE-SECRET-3"]
    static let authURL = "http://127.0.0.1:53682/auth?state=FIXTUREstate0123456789"

    static func lines(_ name: String) throws -> [String] {
        let base = try #require(Bundle.module.resourceURL)
        let url = base.appending(path: "Fixtures/config-create/\(name).txt")
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init).filter { !$0.isEmpty }
    }
}

@Suite("AuthOutputParser")
struct AuthOutputParserTests {
    @Test func findsTheAuthURLInTheDriveFixture() throws {
        let events = try ConfigCreateFixture.lines("drive-auth-url").compactMap(AuthOutputParser.parse)
        #expect(events == [.authURL(try #require(URL(string: ConfigCreateFixture.authURL)))])
    }

    @Test func theRedirectHintIsNotTheAuthURL() {
        let line = #"2026/11/27 12:00:00 NOTICE: Make sure your Redirect URL is set to "http://127.0.0.1:53682/" in your custom config."#
        #expect(AuthOutputParser.parse(line) == nil)
    }

    @Test func acceptsLocalhostAndAnyLoopbackPort() throws {
        #expect(AuthOutputParser.parse("go to: http://localhost:53682/auth?state=abc") ==
            .authURL(try #require(URL(string: "http://localhost:53682/auth?state=abc"))))
        #expect(AuthOutputParser.parse("http://127.0.0.1:4000/auth?state=x_y-z") ==
            .authURL(try #require(URL(string: "http://127.0.0.1:4000/auth?state=x_y-z"))))
    }

    @Test(arguments: [
        "go to https://accounts.google.com/o/oauth2/auth?client_id=x",
        "http://evil.example.com:53682/auth?state=abc",
        "http://127.0.0.1.evil.example/auth?state=abc",
        "http://127.0.0.1:53682/other?state=abc",
    ])
    func refusesNonLoopbackOrNonAuthURLs(line: String) {
        #expect(AuthOutputParser.parse(line) == nil)
    }

    @Test func portBusy() throws {
        let events = try ConfigCreateFixture.lines("port-busy").compactMap(AuthOutputParser.parse)
        #expect(events == [.portBusy])
        #expect(AuthOutputParser.parse("listen tcp 127.0.0.1:53682: bind: Address already in use") == .portBusy)
    }

    @Test(arguments: ["invalid_client", "access_denied", "invalid_grant", "unauthorized_client", "redirect_uri_mismatch"])
    func providerRejectionsCarryOnlyTheErrorCode(code: String) {
        let line = #"CRITICAL: Failed to create remote: oauth2: "\#(code)" "The OAuth client secret FIXTURE-SECRET-1 was not found.""#
        #expect(AuthOutputParser.parse(line) == .providerRejected(code))
    }

    @Test func dropsEveryLineOfTheSecretSuccessSection() throws {
        let lines = try ConfigCreateFixture.lines("success")
        #expect(lines.count == 7)
        for line in lines {
            #expect(AuthOutputParser.parse(line) == nil, "\(line)")
        }
    }

    @Test func dropsOrdinaryNoise() {
        for line in ["", "Read password using --password-command", "NOTICE: Waiting for code...", "Got code",
                     "--------------------", "y) Yes this is OK (default)"] {
            #expect(AuthOutputParser.parse(line) == nil)
        }
    }

    @Test func recognisesConfigPasswordFailures() {
        let failures = [
            #"2026/11/27 14:41:42 CRITICAL: Failed to load config file "/x/fd1.conf": password command failed: exit status 1"#,
            "Failed to read new password with --password-command: password command failed: exit status 1",
            "CRITICAL: Failed to load config file \"/x\": unable to decrypt configuration and not allowed to ask for password",
            "Couldn't decrypt configuration, most likely wrong password.",
            "2026/11/27 14:56:10 ERROR : Using --password-command returned: exit status 1",
        ]
        for line in failures {
            #expect(AuthOutputParser.isConfigPasswordFailure(line), "\(line)")
        }
        #expect(!AuthOutputParser.isConfigPasswordFailure("ERROR : --password-command stderr: whatever"))
        #expect(!AuthOutputParser.isConfigPasswordFailure("NOTICE: Waiting for code..."))
    }
}
