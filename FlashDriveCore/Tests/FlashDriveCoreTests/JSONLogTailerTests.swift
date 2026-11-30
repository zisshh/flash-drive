import Foundation
import Testing
@testable import FlashDriveCore

/// `JSONLogTailer` and its `LogCursor`: parsing rclone's JSON log lines (06 §5), tolerating plain text
/// (06 §6 item 11), reporting only lines after the starting offset, and surviving truncation and rotation.
@Suite("JSONLogTailer")
struct JSONLogTailerTests {
    static let log = URL(fileURLWithPath: "/logs/gd.log")

    static func jsonLine(_ level: String, _ msg: String) -> String {
        #"{"time":"2026-11-27T13:25:55.081204+05:30","level":"\#(level)","msg":"\#(msg)","source":"x.go:1"}"# + "\n"
    }

    static func write(_ fs: FakeFileSystem, _ text: String) {
        fs.addFile(log, data: Data(text.utf8))
    }

    static func append(_ fs: FakeFileSystem, _ text: String) {
        let old = (try? fs.readFile(log)) ?? Data()
        fs.addFile(log, data: old + Data(text.utf8))
    }

    // MARK: - Parsing

    @Test func parsesAJSONLine() throws {
        let line = try #require(JSONLogTailer.parse(
            #"{"time":"2026-11-27T13:25:55.081204+05:30","level":"notice","#
                + #""msg":"Serving remote control on http://127.0.0.1:53111/","source":"rcserver/rcserver.go:124"}"#))
        #expect(line.level == "notice")
        #expect(line.message == "Serving remote control on http://127.0.0.1:53111/")
        let time = try #require(line.time)
        #expect(abs(time.timeIntervalSince1970 - 1_795_766_155.081204) < 0.001)
    }

    @Test func parsesATimeWithoutFraction() throws {
        let line = try #require(JSONLogTailer.parse(#"{"time":"2026-11-27T13:25:55+05:30","level":"info","msg":"x"}"#))
        #expect(line.time.map { $0.timeIntervalSince1970 } == 1_795_766_155)
    }

    @Test func trimsTheTrailingNewlineInsideMsg() throws {
        let line = try #require(JSONLogTailer.parse(#"{"level":"notice","msg":"NFS Server running at 127.0.0.1:53112\n"}"#))
        #expect(line.message == "NFS Server running at 127.0.0.1:53112")
        #expect(line.time == nil)
    }

    @Test func plainTextWithALevelPrefix() throws {
        let line = try #require(JSONLogTailer.parse(
            #"DEBUG : Setting --rc-pass "FIXTURE-SECRET-1" from environment variable RCLONE_RC_PASS=FIXTURE-SECRET-1"#))
        #expect(line.level == "debug")
        #expect(line.message.hasPrefix("Setting --rc-pass"))
        #expect(!line.message.contains("FIXTURE-SECRET"))
    }

    @Test func plainTextWithADateAndLevel() throws {
        let line = try #require(JSONLogTailer.parse("2026/11/27 13:25:55 ERROR : gd: Statfs failed: directory not found"))
        #expect(line.level == "error")
        #expect(line.message == "gd: Statfs failed: directory not found")
    }

    @Test("plain text without a level keeps the whole line and level \"\"", arguments: [
        "Error: invalid argument \"x\" for \"--vfs-cache-mode\" flag",
        "Usage:",
        "{not json at all",
    ])
    func plainTextWithoutLevel(_ text: String) throws {
        let line = try #require(JSONLogTailer.parse(text))
        #expect(line.level == "")
        #expect(line.message == text)
    }

    @Test("blank lines are skipped", arguments: ["", "   ", "\r"])
    func blankLines(_ text: String) {
        #expect(JSONLogTailer.parse(text) == nil)
    }

    @Test func messagesAreRedacted() throws {
        let line = try #require(JSONLogTailer.parse(
            #"{"level":"error","msg":"request failed: Authorization: Bearer FIXTURE-SECRET-2 refresh_token=FIXTURE-SECRET-3"}"#))
        #expect(!line.message.contains("FIXTURE-SECRET"))
        #expect(line.message.contains(Redactor.mask))
    }

    @Test func everyBenignFixtureRowParses() throws {
        let url = try #require(Bundle.module.resourceURL).appending(path: "Fixtures/logs/benign.jsonl")
        let rows = String(decoding: try Data(contentsOf: url), as: UTF8.self).split(separator: "\n")
        let parsed = rows.compactMap { JSONLogTailer.parse(String($0)) }
        #expect(parsed.count == rows.count)
        #expect(parsed.first?.level == "notice")
        #expect(parsed.allSatisfy { !$0.message.contains("FIXTURE-SECRET") })
    }

    // MARK: - Cursor: starting offset, partial lines

    @Test func startsAtTheEndOfAnExistingFile() {
        let fs = FakeFileSystem()
        Self.write(fs, Self.jsonLine("error", "old run: invalid_grant"))
        var cursor = LogCursor(file: Self.log, fs: fs)
        #expect(cursor.readNewLines().isEmpty)

        Self.append(fs, Self.jsonLine("error", "new line"))
        #expect(cursor.readNewLines().map(\.message) == ["new line"])
        #expect(cursor.readNewLines().isEmpty)
    }

    @Test func anExplicitStartOffsetIsHonoured() {
        let fs = FakeFileSystem()
        let first = Self.jsonLine("info", "first")
        Self.write(fs, first + Self.jsonLine("info", "second"))
        var fromZero = LogCursor(file: Self.log, fs: fs, startOffset: 0)
        #expect(fromZero.readNewLines().map(\.message) == ["first", "second"])
        var fromSecond = LogCursor(file: Self.log, fs: fs, startOffset: Int64(first.utf8.count))
        #expect(fromSecond.readNewLines().map(\.message) == ["second"])
    }

    @Test func aMissingFileStartsAtZeroOnceItAppears() {
        let fs = FakeFileSystem()
        var cursor = LogCursor(file: Self.log, fs: fs)
        #expect(cursor.readNewLines().isEmpty)
        Self.write(fs, Self.jsonLine("info", "hello"))
        #expect(cursor.readNewLines().map(\.message) == ["hello"])
    }

    @Test func aPartialLineWaitsForItsNewline() {
        let fs = FakeFileSystem()
        var cursor = LogCursor(file: Self.log, fs: fs, startOffset: 0)
        let whole = Self.jsonLine("error", "split in two")
        let cut = whole.index(whole.startIndex, offsetBy: 30)
        Self.write(fs, String(whole[..<cut]))
        #expect(cursor.readNewLines().isEmpty)
        Self.append(fs, String(whole[cut...]))
        #expect(cursor.readNewLines().map(\.message) == ["split in two"])
    }

    @Test func smallChunksGiveTheSameLines() {
        let fs = FakeFileSystem()
        let text = (1...20).map { Self.jsonLine("info", "line \($0)") }.joined()
        Self.write(fs, text)
        var cursor = LogCursor(file: Self.log, fs: fs, startOffset: 0, chunkSize: 17)
        #expect(cursor.readNewLines().map(\.message) == (1...20).map { "line \($0)" })
    }

    @Test func anOverlongLineWithoutNewlineIsStillReported() {
        let fs = FakeFileSystem()
        var cursor = LogCursor(file: Self.log, fs: fs, startOffset: 0, maxLineLength: 64)
        Self.write(fs, "ERROR : " + String(repeating: "y", count: 100))
        let lines = cursor.readNewLines()
        #expect(lines.count == 1)
        #expect(lines.first?.level == "error")
    }

    @Test func aReadFailureReportsNothingAndKeepsTheOffset() {
        let fs = FakeFileSystem()
        var cursor = LogCursor(file: Self.log, fs: fs, startOffset: 0)
        Self.write(fs, Self.jsonLine("info", "kept"))
        fs.setFailure(CocoaError(.fileReadNoPermission), for: Self.log)
        #expect(cursor.readNewLines().isEmpty)
        fs.setFailure(nil, for: Self.log)
        #expect(cursor.readNewLines().map(\.message) == ["kept"])
    }

    // MARK: - Cursor: truncation and rotation

    @Test func truncationRestartsFromTheTop() {
        let fs = FakeFileSystem()
        Self.write(fs, Self.jsonLine("info", "a long old line that sets a big offset") + Self.jsonLine("info", "more"))
        var cursor = LogCursor(file: Self.log, fs: fs)
        Self.write(fs, Self.jsonLine("error", "after truncate"))
        #expect(cursor.readNewLines().map(\.message) == ["after truncate"])
    }

    @Test func truncationToEmptyThenNewLines() {
        let fs = FakeFileSystem()
        Self.write(fs, Self.jsonLine("info", "old"))
        var cursor = LogCursor(file: Self.log, fs: fs)
        Self.write(fs, "")
        #expect(cursor.readNewLines().isEmpty)
        Self.write(fs, Self.jsonLine("error", "fresh"))
        #expect(cursor.readNewLines().map(\.message) == ["fresh"])
    }

    @Test func rotationToALongerFileIsDetectedByItsHead() {
        let fs = FakeFileSystem()
        let old = #"{"time":"2026-11-27T10:00:00.000001+05:30","level":"info","msg":"old"}"# + "\n"
        Self.write(fs, old)
        var cursor = LogCursor(file: Self.log, fs: fs)
        // A new file, longer than the old offset: size alone cannot tell; the head can.
        let rotated = #"{"time":"2026-11-27T11:00:00.000002+05:30","level":"error","msg":"rotated one"}"# + "\n"
            + #"{"time":"2026-11-27T11:00:00.000003+05:30","level":"error","msg":"rotated two"}"# + "\n"
        Self.write(fs, rotated)
        #expect(cursor.readNewLines().map(\.message) == ["rotated one", "rotated two"])
    }

    @Test func rotationThroughAMissingFile() {
        let fs = FakeFileSystem()
        Self.write(fs, Self.jsonLine("info", "old"))
        var cursor = LogCursor(file: Self.log, fs: fs)
        try? fs.removeItem(Self.log)
        #expect(cursor.readNewLines().isEmpty)
        Self.write(fs, Self.jsonLine("info", "new file"))
        #expect(cursor.readNewLines().map(\.message) == ["new file"])
    }

    @Test func growingFileIsNotMistakenForRotation() {
        let fs = FakeFileSystem()
        var cursor = LogCursor(file: Self.log, fs: fs, startOffset: 0)
        Self.write(fs, "INFO : x\n")                 // shorter than the 64-byte head
        #expect(cursor.readNewLines().map(\.message) == ["x"])
        Self.append(fs, Self.jsonLine("info", "grown past the head"))
        #expect(cursor.readNewLines().map(\.message) == ["grown past the head"])
        Self.append(fs, Self.jsonLine("info", "and again"))
        #expect(cursor.readNewLines().map(\.message) == ["and again"])
    }

    // MARK: - lines()

    @Test func linesStreamPollsWithTheClock() async throws {
        let fs = FakeFileSystem()
        let clock = FakeClock()
        Self.write(fs, Self.jsonLine("info", "before start"))
        let tailer = JSONLogTailer(file: Self.log, fs: fs, clock: clock, pollInterval: .seconds(1))
        var iterator = tailer.lines().makeAsyncIterator()

        #expect(await clock.waitForSleepers(1))
        Self.append(fs, Self.jsonLine("error", "one") + Self.jsonLine("info", "two"))
        clock.advance(by: .seconds(1))
        #expect(await iterator.next()?.message == "one")
        #expect(await iterator.next()?.message == "two")
        #expect(clock.sleepCalls.allSatisfy { $0 == .seconds(1) })
    }

    @Test func droppingTheStreamStopsPolling() async throws {
        let fs = FakeFileSystem()
        let clock = FakeClock()
        let tailer = JSONLogTailer(file: Self.log, fs: fs, clock: clock, pollInterval: .seconds(1))
        do {
            let stream = tailer.lines()
            #expect(await clock.waitForSleepers(1))
            _ = stream
        }
        // The stream is gone: its task is cancelled, so its sleep ends.
        var stopped = false
        for _ in 0..<10_000 where !stopped {
            stopped = clock.sleeperCount == 0
            await Task.yield()
        }
        #expect(stopped)
    }
}
