import Foundation
import Testing
@testable import FlashDriveCore

// ExitClassifier (01-architecture.md §3.5): real rclone v1.76.0 exit logs (Fixtures/exit-logs/README.md) → ExitCause.

private let logFile = URL(fileURLWithPath: "/Users/tester/Library/Logs/FlashDrive/fd1.log")

private func jsonLine(_ level: String, _ msg: String) -> String {
    let escaped = msg.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    return "{\"time\":\"2026-11-27T12:00:00.000000+00:00\",\"level\":\"\(level)\",\"msg\":\"\(escaped)\",\"source\":\"x.go:1\"}\n"
}

struct ExitFixture: Sendable, CustomTestStringConvertible {
    var name: String
    var code: Int32
    var cause: ExitCause
    var mustMention: String
    var testDescription: String { name }
}

private let fixtures: [ExitFixture] = [
    ExitFixture(name: "port-in-use", code: 1, cause: .portInUse, mustMention: "address already in use"),
    ExitFixture(name: "password-failed", code: 1, cause: .configPasswordUnavailable, mustMention: "password command failed"),
    ExitFixture(name: "no-password", code: 1, cause: .configPasswordUnavailable,
                mustMention: "unable to decrypt configuration"),
    ExitFixture(name: "fuse-missing", code: 1, cause: .fuseMissing, mustMention: "cannot find FUSE"),
    ExitFixture(name: "fuse-init-race", code: 1, cause: .fuseInitRace, mustMention: "mount stopped before calling Init"),
    ExitFixture(name: "mountpoint-missing", code: 1, cause: .mountPointMissing, mustMention: "exit status 66"),
    ExitFixture(name: "unknown-remote", code: 1, cause: .unknownRemote, mustMention: "didn't find section in config file"),
    ExitFixture(name: "unmount-detected", code: 0, cause: .unmountDetected, mustMention: ""),
    ExitFixture(name: "sigterm-clean", code: 143, cause: .signalled(15), mustMention: ""),
]

@Suite("ExitClassifier")
struct ExitClassifierTests {
    let fs = FakeFileSystem()

    private func classify(code: Int32, offset: Int64 = 0, stderr: [String] = [], present: Bool = false,
                          pending: Int = 0) -> ExitReport {
        ExitClassifier(fs: fs).report(code: code, logFile: logFile, fromOffset: offset, stderr: stderr,
                                      mountStillPresent: present, lastKnownPending: pending)
    }

    @Test(arguments: fixtures)
    func fixtureMapsToItsCause(_ fixture: ExitFixture) throws {
        let url = try #require(Bundle.module.resourceURL).appending(path: "Fixtures/exit-logs/\(fixture.name).jsonl")
        fs.addFile(logFile, data: try Data(contentsOf: url))
        let report = classify(code: fixture.code, present: true, pending: 4)
        #expect(report.cause == fixture.cause)
        #expect(report.code == fixture.code)
        #expect(report.mountStillPresent)
        #expect(report.lastKnownPending == 4)
        if fixture.mustMention.isEmpty {
            #expect(report.logSummary.isEmpty, "a clean exit has no error lines: \(report.logSummary)")
        } else {
            #expect(report.logSummary.contains(fixture.mustMention))
        }
        #expect(!report.logSummary.contains("cappass"), "rc password must never reach the summary")
    }

    @Test func fuseMissingIsNeverTheRace() throws {
        fs.addFile(logFile, data: Data(jsonLine("critical", "mount stopped before calling Init: cgofuse: CANNOT FIND FUSE").utf8))
        #expect(classify(code: 1).cause == .fuseMissing)
    }

    @Test func onlyLinesAfterTheOffsetCount() {
        let earlier = jsonLine("critical", "Failed to start remote control: listen tcp: bind: address already in use")
        let later = jsonLine("info", "unmount detected") + jsonLine("error", "later problem")
        fs.addFile(logFile, data: Data((earlier + later).utf8))
        let report = classify(code: 0, offset: Int64(earlier.utf8.count))
        #expect(report.cause == .unmountDetected)
        #expect(!report.logSummary.contains("remote control"))
        #expect(report.logSummary.contains("later problem"))
    }

    @Test func criticalLinesWinOverEverythingElse() {
        let text = jsonLine("error", "Failed to start remote control: address already in use")
            + jsonLine("info", "unmount detected")
            + jsonLine("critical", "Failed to create file system for \"x:\": didn't find section in config file (\"x\")")
        fs.addFile(logFile, data: Data(text.utf8))
        #expect(classify(code: 137).cause == .unknownRemote)
    }

    @Test func errorLinesAreUsedWhenNoCriticalLineMatches() {
        fs.addFile(logFile, data: Data(jsonLine("error", "oauth2: cannot fetch token: invalid_grant").utf8))
        #expect(classify(code: 1).cause == .authExpired)
    }

    @Test(arguments: ["invalid_grant", "oauth2: cannot fetch token", "Token Expired", "invalid_access_token",
                      "expired_access_token"])
    func authExpiredStrings(_ text: String) {
        fs.addFile(logFile, data: Data(jsonLine("critical", "Failed to create file system: \(text)").utf8))
        #expect(classify(code: 1).cause == .authExpired)
    }

    @Test func infoLinesOtherThanUnmountDetectedAreIgnored() {
        fs.addFile(logFile, data: Data(jsonLine("info", "address already in use; Failed to start remote control").utf8))
        let report = classify(code: 1)
        #expect(report.cause == .other)
        #expect(report.logSummary.isEmpty)
    }

    @Test func exitTwoIsAUsageErrorAndPlainStderrIsKept() {
        let report = classify(code: 2, stderr: ["Error: unknown flag: --frobnicate", "", "Usage:"])
        #expect(report.cause == .usageError)
        #expect(report.logSummary.contains("unknown flag: --frobnicate"))
    }

    @Test func nonJSONLogLinesAreToleratedAndKept() {
        let text = "panic: runtime error: index out of range\n" + "{not json\n" + jsonLine("notice", "fine")
        fs.addFile(logFile, data: Data(text.utf8))
        let report = classify(code: 1)
        #expect(report.cause == .other)
        #expect(report.logSummary.contains("panic: runtime error"))
    }

    @Test func signalledNeedsNoCriticalLine() {
        fs.addFile(logFile, data: Data(jsonLine("error", "some upload failed").utf8))
        #expect(classify(code: 137).cause == .signalled(9))
        fs.addFile(logFile, data: Data(jsonLine("critical", "something unrecognised").utf8))
        #expect(classify(code: 137).cause == .other)
        #expect(classify(code: 128).cause == .other)
    }

    @Test func missingLogFileFallsBackToStderrAndCode() {
        let report = classify(code: 1, stderr: ["didn't find section in config file (\"fd1\")"])
        #expect(report.cause == .unknownRemote)
        #expect(classify(code: 1).cause == .other)
        #expect(classify(code: 0).cause == .other)
    }

    @Test func summaryIsRedacted() {
        let text = jsonLine("error", "rc login failed: --rc-pass hunter2secret, pass = s3cr3tvalue")
            + jsonLine("critical", "Authorization: Bearer abc.def.ghi failed")
        fs.addFile(logFile, data: Data(text.utf8))
        let summary = classify(code: 1, stderr: ["RCLONE_CONFIG_PASS=stderrsecret"]).logSummary
        for secret in ["hunter2secret", "s3cr3tvalue", "abc.def.ghi", "stderrsecret"] {
            #expect(!summary.contains(secret), "\(secret) leaked: \(summary)")
        }
        #expect(summary.contains(Redactor.mask))
    }

    @Test func summaryIsAtMostTwoKilobytesAndKeepsTheFatalLine() {
        var text = ""
        for index in 0..<400 { text += jsonLine("error", "upload \(index) failed: ünïcödé retry later") }
        text += jsonLine("critical", "Failed to load config file: password command failed: exit status 1")
        fs.addFile(logFile, data: Data(text.utf8))
        let report = classify(code: 1)
        #expect(report.logSummary.utf8.count <= 2048)
        #expect(report.logSummary.contains("password command failed"))
        #expect(report.cause == .configPasswordUnavailable)
    }

    @Test func rotationIsFollowed() {
        // rclone rotated fd1.log at 10M: the run's early lines are in the newest backup, the rest in a fresh file.
        let head = jsonLine("info", "Using --user u --pass XXXX as authenticated user")
        let backup = head + jsonLine("critical", "Fatal error: failed to mount FUSE fs: mount: x: exit status 66")
        let logs = logFile.deletingLastPathComponent()
        fs.addFile(logs.appending(path: "fd1-2026-11-26T10-00-00.000.log"), data: Data(jsonLine("critical", "old").utf8))
        fs.addFile(logs.appending(path: "fd1-2026-11-27T11-59-00.000.log"), data: Data(backup.utf8))
        fs.addFile(logs.appending(path: "fd2-2026-11-27T11-59-30.000.log"), data: Data(jsonLine("critical", "other").utf8))
        fs.addFile(logFile, data: Data(jsonLine("notice", "x").utf8))
        let report = classify(code: 1, offset: Int64(head.utf8.count))
        #expect(report.cause == .mountPointMissing)
        #expect(!report.logSummary.contains("old"))
        #expect(!report.logSummary.contains("other"))
    }
}
