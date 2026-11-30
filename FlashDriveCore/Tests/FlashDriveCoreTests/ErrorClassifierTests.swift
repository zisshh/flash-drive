import Foundation
import Testing
@testable import FlashDriveCore

/// `ErrorClassifier` against the `Fixtures/logs/*.jsonl` lines (see the README there for which lines are real)
/// and the verified fatal strings of 06 §5 and review round 1 (01-architecture.md §7).
@Suite("ErrorClassifier")
struct ErrorClassifierTests {
    /// `msg` and `level` of every row in a fixture. Plain-text rows come back with level "".
    static func fixtureMessages(_ name: String) throws -> [(level: String, message: String)] {
        let url = try #require(Bundle.module.resourceURL).appending(path: "Fixtures/logs/\(name).jsonl")
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        return text.split(separator: "\n").map { row in
            guard let object = try? JSONSerialization.jsonObject(with: Data(row.utf8)) as? [String: Any],
                  let message = object["msg"] as? String
            else { return (level: "", message: String(row)) }
            return (level: (object["level"] as? String) ?? "", message: message)
        }
    }

    // MARK: - Fixture classes

    struct FixtureCase: Sendable, CustomTestStringConvertible {
        var file: String
        var expected: ClassifiedError
        var testDescription: String { file }
    }

    static let fixtureCases: [FixtureCase] = [
        FixtureCase(file: "auth-expired", expected: .authExpired),
        FixtureCase(file: "rate-limited", expected: .rateLimited),
        FixtureCase(file: "daily-upload-limit", expected: .dailyUploadLimit),
        FixtureCase(file: "quota", expected: .quotaExceeded),
        FixtureCase(file: "network", expected: .network),
        FixtureCase(file: "password-failed", expected: .configPasswordUnavailable),
        FixtureCase(file: "unmount-detected", expected: .unmountDetected),
    ]

    @Test("every line of a class fixture classifies to that class", arguments: fixtureCases)
    func fixtureLinesClassify(_ fixture: FixtureCase) throws {
        let rows = try Self.fixtureMessages(fixture.file)
        #expect(!rows.isEmpty)
        for row in rows {
            #expect(ErrorClassifier.classify(logMessage: row.message) == fixture.expected, "\(row.message)")
            #expect(ErrorClassifier.classify(lastError: row.message) == fixture.expected, "\(row.message)")
        }
    }

    @Test func benignLinesDoNotTrigger() throws {
        let rows = try Self.fixtureMessages("benign")
        #expect(rows.count >= 10)
        for row in rows {
            #expect(ErrorClassifier.classify(logMessage: row.message) == nil, "\(row.message)")
        }
    }

    @Test("false alarms on shutdown paths match no class (06 §5, §6 item 12)", arguments: [
        "Fatal error: failed to umount FUSE fs: accept tcp 127.0.0.1:53111: use of closed network connection",
        "Failed to unmount: failed to umount the NFS volume",
        "Statfs failed: directory not found",
        "vfs cache: queuing for upload in 5s",
        "",
    ])
    func falseAlarmsMatchNothing(_ message: String) {
        #expect(ErrorClassifier.classify(logMessage: message) == nil)
    }

    // MARK: - Verified fatal strings (06 §5, review round 1)

    @Test("verified fatal lines", arguments: [
        ("Fatal error: failed to mount FUSE fs: mount stopped before calling Init: mount failed: cgofuse: cannot find FUSE",
         ClassifiedError.fuseMissing),
        ("Failed to start remote control: failed to init server: listen tcp 127.0.0.1:53111: bind: address already in use",
         .portInUse),
        ("Fatal error: failed to mount FUSE fs: mount: /Users/x/FlashDrive/gd: invalid file system.: "
            + "failed to mount NFS volume: exit status 66",
         .mountPointMissing),
        (#"Failed to create file system for "nosuchremote:": didn't find section in config file ("nosuchremote")"#,
         .unknownRemote),
        ("password command failed: exit status 1", .configPasswordUnavailable),
        ("unable to decrypt configuration and not allowed to ask for password", .configPasswordUnavailable),
        ("unmount detected", .unmountDetected),
    ])
    func verifiedFatalLines(_ message: String, _ expected: ClassifiedError) {
        #expect(ErrorClassifier.classify(logMessage: message) == expected)
    }

    @Test func fuseInitRaceWithoutCannotFindFuseIsOtherNotFuseMissing() {
        let race = "Fatal error: failed to mount FUSE fs: mount stopped before calling Init: mount failed: fskit: timeout"
        let result = ErrorClassifier.classify(logMessage: race)
        #expect(result != .fuseMissing)
        #expect(result == .other(race))
    }

    // MARK: - Daily upload limit (07 D11)

    @Test("daily upload limit wins over rate limit and quota", arguments: [
        "googleapi: Error 403: rateLimitExceeded while uploadLimitExceeded",
        "googleapi: Error 403: storageQuotaExceeded, dailyLimitExceeded",
        "UPLOADLIMITEXCEEDED",
    ])
    func dailyUploadLimitIsCheckedFirst(_ message: String) {
        let result = ErrorClassifier.classify(logMessage: message)
        #expect(result == .dailyUploadLimit)
        #expect(result != .rateLimited)
        #expect(result != .quotaExceeded)
    }

    // MARK: - Matching rules

    @Test("matching is case-insensitive", arguments: [
        ("INVALID_GRANT", ClassifiedError.authExpired),
        ("Token Expired", .authExpired),
        ("RateLimitExceeded", .rateLimited),
        ("NO SUCH HOST", .network),
        ("CGOFUSE: CANNOT FIND FUSE", .fuseMissing),
        ("Unmount Detected", .unmountDetected),
    ])
    func caseInsensitive(_ message: String, _ expected: ClassifiedError) {
        #expect(ErrorClassifier.classify(logMessage: message) == expected)
    }

    @Test("429 counts only as a standalone number", arguments: [
        ("HTTP 429 Too Many Requests", Optional(ClassifiedError.rateLimited)),
        ("got status 429", .rateLimited),
        ("Error 429: slow down", .rateLimited),
        ("vfs cache: failed to upload IMG_4290.jpg", nil),
        ("size 14295 bytes", nil),
        ("object v1.429a", nil),
    ])
    func status429(_ message: String, _ expected: ClassifiedError?) {
        #expect(ErrorClassifier.classify(logMessage: message) == expected)
    }

    @Test func downloadQuotaIsNotStorageFull() {
        let message = "googleapi: Error 403: The download quota for this file has been exceeded., downloadQuotaExceeded"
        #expect(ErrorClassifier.classify(logMessage: message) != .quotaExceeded)
    }

    @Test func rcAuthFailureIsNotAnExpiredToken() {
        #expect(ErrorClassifier.classify(logMessage: "127.0.0.1:53111: Unauthorized request from someone") == nil)
    }

    // MARK: - lastError

    @Test func unmatchedLastErrorIsOther() {
        #expect(ErrorClassifier.classify(lastError: "something odd happened") == .other("something odd happened"))
        #expect(ErrorClassifier.classify(lastError: "  ") == nil)
    }

    @Test func otherTextIsRedacted() throws {
        let raw = #"upload failed: Authorization: Bearer FIXTURE-SECRET-1 rejected, refresh_token=FIXTURE-SECRET-2"#
        let result = try #require(ErrorClassifier.classify(lastError: raw))
        guard case .other(let text) = result else {
            Issue.record("expected .other, got \(result)")
            return
        }
        #expect(!text.contains("FIXTURE-SECRET"))
        #expect(text.contains(Redactor.mask))
    }

    @Test func otherTextIsCapped() throws {
        let long = "weird failure " + String(repeating: "x", count: 5000)
        let result = try #require(ErrorClassifier.classify(lastError: long))
        guard case .other(let text) = result else {
            Issue.record("expected .other, got \(result)")
            return
        }
        #expect(text.count <= ErrorClassifier.maxOtherLength)
    }

    // MARK: - Log lines with a level

    @Test("specific classes count only at warning and above; unmount detected at any level", arguments: [
        (RcloneLogLine(level: "error", message: "invalid_grant"), Optional(ClassifiedError.authExpired)),
        (RcloneLogLine(level: "critical", message: "no such host"), .network),
        (RcloneLogLine(level: "warning", message: "rateLimitExceeded"), .rateLimited),
        (RcloneLogLine(level: "info", message: "invalid_grant mentioned in passing"), nil),
        (RcloneLogLine(level: "debug", message: "pacer: low level retry 1/10 (error googleapi: Error 403: rateLimitExceeded)"), nil),
        (RcloneLogLine(level: "info", message: "unmount detected"), .unmountDetected),
        (RcloneLogLine(level: "", message: "ERRORISH plain text: invalid_grant"), .authExpired),
        (RcloneLogLine(level: "error", message: "Statfs failed: directory not found"), .other("Statfs failed: directory not found")),
        (RcloneLogLine(level: "info", message: "Copied (new)"), nil),
        (RcloneLogLine(level: "", message: "Usage:"), nil),
    ])
    func classifyLine(_ line: RcloneLogLine, _ expected: ClassifiedError?) {
        #expect(ErrorClassifier.classify(line: line) == expected)
    }

    @Test("success lines are recognised", arguments: [
        ("vfs cache: upload succeeded try #1", true),
        ("Copied (new)", true),
        ("Copied (replaced existing)", true),
        ("vfs cache: queuing for upload in 5s", false),
        ("vfs cache: failed to upload try #1", false),
    ])
    func successLines(_ message: String, _ expected: Bool) {
        #expect(ErrorClassifier.isSuccess(RcloneLogLine(level: "info", message: message)) == expected)
    }

    // MARK: - Health mapping

    @Test("health for each class", arguments: [
        (ClassifiedError.authExpired, Optional(MountHealth.authExpired)),
        (.rateLimited, .rateLimited),
        (.dailyUploadLimit, .rateLimited),
        (.quotaExceeded, .quotaExceeded),
        (.network, .offline),
        (.unmountDetected, nil),
        (.fuseMissing, nil),
        (.other("x"), nil),
    ])
    func healthMapping(_ error: ClassifiedError, _ expected: MountHealth?) {
        #expect(ErrorClassifier.health(for: error) == expected)
    }
}
