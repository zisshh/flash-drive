import Foundation

/// Follows one rclone `--use-json-log` file and yields its new lines (06 §5).
/// - Only lines **after the starting offset** are reported: by default the file's size when the tailer is made,
///   so old runs' lines in an appended log are never re-reported.
/// - A truncated file (size below the offset) or a rotated one (the first bytes changed, or the file vanished)
///   is read again from the top.
/// - Plain-text lines are tolerated (06 §6 item 11). Every message passes through `Redactor`.
/// - All file access goes through `FileSystemProbing`; polling sleeps on `clock`.
public struct JSONLogTailer: Sendable {
    private let cursor: LogCursor
    private let clock: any Clock
    private let pollInterval: Duration

    /// `startOffset` nil = the file's current size (0 if it does not exist yet).
    public init(file: URL, fs: any FileSystemProbing, clock: any Clock = SystemClock(),
                pollInterval: Duration = .milliseconds(500), startOffset: Int64? = nil) {
        cursor = LogCursor(file: file, fs: fs, startOffset: startOffset)
        self.clock = clock
        self.pollInterval = pollInterval
    }

    /// A new stream of lines written after the starting offset. Each stream polls on its own; dropping or
    /// cancelling it stops the polling.
    public func lines() -> AsyncStream<RcloneLogLine> {
        let (stream, sink) = AsyncStream.makeStream(of: RcloneLogLine.self, bufferingPolicy: .bufferingNewest(4096))
        let start = cursor
        let sleeper = clock
        let interval = pollInterval
        let task = Task {
            var reader = start
            while !Task.isCancelled {
                for line in reader.readNewLines() { sink.yield(line) }
                do { try await sleeper.sleep(for: interval) } catch { break }
            }
            sink.finish()
        }
        sink.onTermination = { _ in task.cancel() }
        return stream
    }

    /// One line of text → `RcloneLogLine`, or nil for a blank line.
    /// - JSON: `level` (lowercased), `msg` (trimmed; rclone leaves a trailing newline on some), `time` (RFC 3339).
    /// - Plain text with rclone's prefix (`[YYYY/MM/DD HH:MM:SS ]LEVEL : msg`): that level and the rest.
    /// - Anything else: level "" and the whole line.
    public static func parse(_ text: String) -> RcloneLogLine? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("{"), let line = parseJSON(trimmed) { return line }
        return parsePlain(trimmed)
    }

    // MARK: - Internals

    private static func parseJSON(_ text: String) -> RcloneLogLine? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let message = object["msg"] as? String
        else { return nil }
        let level = (object["level"] as? String)?.lowercased() ?? ""
        let time = (object["time"] as? String).flatMap(parseTime)
        return RcloneLogLine(level: level, message: clean(message), time: time)
    }

    private static func parsePlain(_ text: String) -> RcloneLogLine {
        let ns = text as NSString
        guard let match = plainPrefix.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return RcloneLogLine(level: "", message: clean(text))
        }
        let level = ns.substring(with: match.range(at: 1)).lowercased()
        return RcloneLogLine(level: level, message: clean(ns.substring(with: match.range(at: 2))))
    }

    private static func clean(_ message: String) -> String {
        Redactor.redact(message.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func parseTime(_ text: String) -> Date? {
        if let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
            return date
        }
        return try? Date(text, strategy: Date.ISO8601FormatStyle())
    }

    /// rclone's text log prefix. Levels are upper case there, so cobra's `Error: …` usage line is not matched.
    private static let plainPrefix: NSRegularExpression = {
        let date = #"(?:\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}(?:\.\d+)? )?"#
        let pattern = "^" + date + #"(DEBUG|INFO|NOTICE|WARNING|ERROR|CRITICAL|ALERT|EMERGENCY) ?: ?(.*)$"#
        // A compile-time constant; a failure is a programming error caught by JSONLogTailerTests.
        // swiftlint:disable:next force_try
        return try! NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
    }()
}

/// The synchronous core of `JSONLogTailer`: where we are in the file, and how to notice truncation or rotation
/// using only `FileSystemProbing` (`fileSize`, `readFile`). `ActivityMonitor` drives one per mount on its own tick.
struct LogCursor: Sendable {
    /// How many leading bytes identify "the same file" (a JSON line's first bytes include its microsecond time).
    static let headLength = 64

    let file: URL
    let fs: any FileSystemProbing
    private(set) var offset: Int64
    private var head: Data
    private let chunkSize: Int
    private let maxLineLength: Int

    /// `startOffset` nil = the file's current size (0 if it does not exist yet).
    init(file: URL, fs: any FileSystemProbing, startOffset: Int64? = nil, chunkSize: Int = 1 << 20,
         maxLineLength: Int = 1 << 20) {
        self.file = file
        self.fs = fs
        self.chunkSize = max(1, chunkSize)
        self.maxLineLength = max(1, maxLineLength)
        let size = fs.fileSize(file)
        offset = max(0, min(startOffset ?? size ?? 0, size ?? 0))
        head = Data()
        if let size, size > 0 {
            head = (try? fs.readFile(file, offset: 0, maxLength: min(Self.headLength, Int(size)))) ?? Data()
        }
    }

    /// Complete lines written since the last call. A trailing partial line waits for its newline (unless it is
    /// longer than `maxLineLength`). A read error reports nothing and keeps the position.
    mutating func readNewLines() -> [RcloneLogLine] {
        guard let size = fs.fileSize(file) else {
            restart()                                       // gone (rotated away): the next file starts fresh
            return []
        }
        if size < offset || !sameFile(size: size) { restart() }
        refreshHead(size: size)
        guard size > offset else { return [] }

        var lines: [RcloneLogLine] = []
        var buffer = Data()
        var position = offset
        while position < size {
            let length = Int(min(Int64(chunkSize), size - position))
            guard let chunk = try? fs.readFile(file, offset: position, maxLength: length), !chunk.isEmpty else { break }
            buffer.append(chunk)
            position += Int64(chunk.count)
            consume(&buffer, into: &lines)
        }
        if buffer.count >= maxLineLength {
            lines += parsed(buffer)
            offset += Int64(buffer.count)
        }
        return lines
    }

    // MARK: - Internals

    private mutating func restart() {
        offset = 0
        head = Data()
    }

    /// The bytes we remember from the top of the file are still there.
    private func sameFile(size: Int64) -> Bool {
        guard !head.isEmpty else { return true }
        guard size >= Int64(head.count) else { return false }
        guard let current = try? fs.readFile(file, offset: 0, maxLength: head.count) else { return true }
        return current == head
    }

    private mutating func refreshHead(size: Int64) {
        guard head.count < Self.headLength, size > Int64(head.count) else { return }
        if let bytes = try? fs.readFile(file, offset: 0, maxLength: min(Self.headLength, Int(size))) {
            head = bytes
        }
    }

    /// Moves every complete line out of `buffer`, advancing `offset` past it.
    private mutating func consume(_ buffer: inout Data, into lines: inout [RcloneLogLine]) {
        guard let last = buffer.lastIndex(of: UInt8(ascii: "\n")) else { return }
        let complete = buffer[buffer.startIndex...last]
        lines += parsed(Data(complete))
        offset += Int64(complete.count)
        buffer = Data(buffer[buffer.index(after: last)...])
    }

    private func parsed(_ data: Data) -> [RcloneLogLine] {
        String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { JSONLogTailer.parse(String($0)) }
    }
}
