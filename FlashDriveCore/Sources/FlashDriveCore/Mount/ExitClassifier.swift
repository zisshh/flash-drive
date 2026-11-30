import Foundation

/// Turns an rclone mount exit into an `ExitReport` (01-architecture.md §3.5).
///
/// It reads the process's own JSON log file from the byte offset recorded at launch, following rotation, because
/// stderr stays empty once `--log-file` is open (review round 1; Fixtures/exit-logs/README.md). Plain-text stderr
/// lines are added, because usage errors and pre-logging lines are not JSON (06 §6 item 11).
///
/// This keeps its own copy of the verified exit strings: slices do not share classifier code (§7 "Exit vs running").
public struct ExitClassifier: Sendable {
    /// `logSummary` byte limit.
    static let summaryLimit = 2048
    /// Per-line character limit inside the summary.
    static let lineLimit = 600
    /// At most this many bytes are read from each log file (rclone rotates at 10M).
    static let readLimit: Int64 = 4 << 20

    let fs: any FileSystemProbing

    public init(fs: any FileSystemProbing) {
        self.fs = fs
    }

    public func report(code: Int32, logFile: URL, fromOffset: Int64, stderr: [String], mountStillPresent: Bool,
                       lastKnownPending: Int) -> ExitReport {
        let log = Self.parse(readSinceLaunch(logFile, offset: fromOffset))
        let critical = log.filter { $0.level == "critical" || $0.level == "fatal" }.map(\.message)
        var problems: [LogLine] = log.filter { Self.problemLevels.contains($0.level) }
        for line in stderr where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            problems.append(LogLine(level: "", message: line))
        }
        let cause = Self.cause(code: code, critical: critical,
                               others: problems.filter { $0.level != "critical" && $0.level != "fatal" }.map(\.message),
                               all: log.map(\.message) + stderr)
        return ExitReport(code: code, cause: cause, logSummary: Self.summary(problems),
                          mountStillPresent: mountStillPresent, lastKnownPending: lastKnownPending)
    }

    // MARK: - Classification

    struct LogLine: Equatable {
        var level: String     // lowercased JSON level; "" for a plain-text line
        var message: String
    }

    static let problemLevels: Set<String> = ["critical", "fatal", "error", ""]

    static let authExpiredStrings = ["invalid_grant", "oauth2: cannot fetch token", "token expired",
                                     "invalid_access_token", "expired_access_token"]

    /// Critical lines win; then error and plain lines; then the exit code (§3.5 "verified match strings").
    static func cause(code: Int32, critical: [String], others: [String], all: [String]) -> ExitCause {
        if let found = matchedCause(critical) { return found }
        if let found = matchedCause(others) { return found }
        if code == 2 { return .usageError }
        if all.contains(where: { $0.lowercased().contains("unmount detected") }) { return .unmountDetected }
        if code >= 129, critical.isEmpty { return .signalled(code - 128) }
        return .other
    }

    /// The string rules, in priority order. `fuseInitRace` is checked before `fuseMissing` and excludes it (07 D1).
    static func matchedCause(_ lines: [String]) -> ExitCause? {
        let lowered = lines.map { $0.lowercased() }
        func any(_ test: (String) -> Bool) -> Bool { lowered.contains(where: test) }
        if any({ $0.contains("failed to start remote control") && $0.contains("address already in use") }) {
            return .portInUse
        }
        if any({ $0.contains("password command failed") || $0.contains("unable to decrypt configuration") }) {
            return .configPasswordUnavailable
        }
        if any({ $0.contains("mount stopped before calling init") && !$0.contains("cannot find fuse") }) {
            return .fuseInitRace
        }
        if any({ $0.contains("cannot find fuse") }) { return .fuseMissing }
        if any({ $0.contains("exit status 66") }) { return .mountPointMissing }
        if any({ $0.contains("didn't find section in config file") }) { return .unknownRemote }
        if any({ line in authExpiredStrings.contains { line.contains($0) } }) { return .authExpired }
        return nil
    }

    // MARK: - Summary

    /// Redacted, de-duplicated problem lines joined by newlines, at most 2 KB. When too long, critical lines are
    /// kept first, then the most recent other lines; the original order is preserved.
    static func summary(_ problems: [LogLine]) -> String {
        var seen = Set<String>()
        var lines: [(text: String, critical: Bool)] = []
        for line in problems {
            var clean = Redactor.redact(line.message.trimmingCharacters(in: .whitespacesAndNewlines))
            if clean.count > lineLimit { clean = String(clean.prefix(lineLimit)) + "…" }
            guard !clean.isEmpty, seen.insert(clean).inserted else { continue }
            lines.append((clean, line.level == "critical" || line.level == "fatal"))
        }
        var keep = Set<Int>()
        var used = 0
        // In two typed steps so the Command Line Tools compiler (Swift 6.2) can tell the two `reversed()`s apart.
        let critical: [Int] = lines.indices.filter { lines[$0].critical }
        let others: [Int] = lines.indices.filter { !lines[$0].critical }
        let order = Array(critical.reversed()) + Array(others.reversed())
        for index in order {
            let cost = lines[index].text.utf8.count + (keep.isEmpty ? 0 : 1)
            guard used + cost <= summaryLimit else { continue }
            keep.insert(index)
            used += cost
        }
        let text = lines.indices.filter(keep.contains).map { lines[$0].text }.joined(separator: "\n")
        return clip(text, toBytes: summaryLimit)
    }

    static func clip(_ text: String, toBytes limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var out = ""
        var used = 0
        for character in text {
            let size = String(character).utf8.count
            guard used + size <= limit else { break }
            out.append(character)
            used += size
        }
        return out
    }

    // MARK: - Reading the log

    /// One `LogLine` per line. Non-JSON lines are kept with level "" (06 §6 item 11).
    static func parse(_ text: String) -> [LogLine] {
        struct Raw: Decodable {
            var level: String?
            var msg: String?
        }
        let decoder = JSONDecoder()
        return text.split(whereSeparator: \.isNewline).compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.hasPrefix("{"), let decoded = try? decoder.decode(Raw.self, from: Data(trimmed.utf8)) {
                return LogLine(level: (decoded.level ?? "").lowercased(), message: decoded.msg ?? "")
            }
            return LogLine(level: "", message: trimmed)
        }
    }

    /// The text this run wrote. If the file is now shorter than the launch offset, rclone rotated it
    /// (`--log-file-max-size`): the run's earlier lines are in the newest backup `<stem>-<timestamp>.log`.
    func readSinceLaunch(_ logFile: URL, offset: Int64) -> String {
        let size = fs.fileSize(logFile) ?? 0
        guard size < offset else { return read(logFile, from: offset, size: size) }
        var text = ""
        if let backup = newestBackup(of: logFile), let backupSize = fs.fileSize(backup) {
            text = read(backup, from: backupSize >= offset ? offset : 0, size: backupSize)
            if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        }
        return text + read(logFile, from: 0, size: size)
    }

    func newestBackup(of logFile: URL) -> URL? {
        let stem = logFile.deletingPathExtension().lastPathComponent + "-"
        let ext = "." + logFile.pathExtension
        let entries = (try? fs.contentsOfDirectory(logFile.deletingLastPathComponent())) ?? []
        return entries.filter {
            let name = $0.lastPathComponent
            return name.hasPrefix(stem) && name.hasSuffix(ext)
        }.max { $0.lastPathComponent < $1.lastPathComponent }
    }

    func read(_ url: URL, from offset: Int64, size: Int64) -> String {
        guard size > offset else { return "" }
        let start = max(offset, size - Self.readLimit)
        guard let data = try? fs.readFile(url, offset: start, maxLength: Int(size - start)) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
