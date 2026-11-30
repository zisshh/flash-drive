// S1. The authoritative FSKit check (01-architecture.md §3.2): mount an empty on-the-fly `:local:` folder, list it,
// stop rclone, and classify the outcome from the probe's own JSON log. No cloud account, no rc, no user config.
import Foundation
import Synchronization

public struct MountProbe: MountProbing {
    /// Mount and list must both finish within this: the FSKit startup watch (§3.2, §3.5; 07 D1). FUSE timings are
    /// UNVERIFIED, hence generous.
    public static let timeout: Duration = .seconds(60)
    /// Wait before the single re-run after the FUSE-T start race (§3.2; 07 L1).
    public static let raceRetryDelay: Duration = .seconds(5)
    /// After SIGTERM, how long rclone gets before SIGKILL.
    public static let stopGrace: Duration = .seconds(5)
    /// After rclone exits, how long the volume may take to leave the mount table.
    public static let unmountGrace: Duration = .seconds(2)

    /// Lower-cased fragments of an error/critical line that mean "the FSKit module is not enabled". UNVERIFIED
    /// wording: I4 run with the extension off captures the real line (F3 fixture) and should replace these.
    static let extensionDisabledMarkers = ["disabled", "not enabled", "enable the", "login items"]

    private let runner: any ProcessRunning
    private let fs: any FileSystemProbing
    private let clock: any Clock
    private let home: URL
    private let pollInterval: Duration

    /// - Parameters:
    ///   - home: the child's `HOME` (§4.1); defaults to the current user's. rclone's config and cache never default
    ///     to it: the argv always carries `--config` and `--cache-dir` inside `scratch`.
    ///   - pollInterval: how often the mount table, the listing and the child are checked.
    public init(runner: any ProcessRunning, fs: any FileSystemProbing, clock: any Clock,
                home: URL = FileManager.default.homeDirectoryForCurrentUser, pollInterval: Duration = .milliseconds(100)) {
        self.runner = runner
        self.fs = fs
        self.clock = clock
        self.home = home
        self.pollInterval = pollInterval
    }

    /// Exactly the §3.2 command line, with the probe's config, cache and log inside `scratch` and the same JSON log
    /// flags as a real mount (§4.2). No `--rc`, no `--password-command` (probe.conf is never encrypted).
    public static func arguments(scratch: URL) -> [String] {
        let s = scratch.standardizedFileURL.path
        return [
            "mount", ":local:\(s)/src", "\(s)/mnt",
            "--config", "\(s)/probe.conf", "--cache-dir", "\(s)/cache",
            "-o", "backend=fskit", "--vfs-cache-mode", "off",
            "--log-file", "\(s)/probe.log", "--log-level", "INFO", "--use-json-log",
            "--log-file-max-size", "10M", "--log-file-max-backups", "3",
        ]
    }

    /// The §4.1 environment plus the runtime's library; no `RCLONE_RC_*`.
    func environment(for runtime: FuseRuntime) -> [String: String] {
        var env = RcloneLocator.childEnvironment(home: home)
        env["CGOFUSE_LIBFUSE_PATH"] = runtime.libraryPath.path
        return env
    }

    /// Creates `scratch/{src,mnt,cache}` and writes `scratch/probe.log`; the caller owns `scratch` and removes it.
    /// rclone is always stopped before this returns (SIGTERM, then SIGKILL), and a volume left behind is unmounted.
    /// If the log shows the FUSE-T start race (`mount stopped before calling Init` without `cannot find FUSE`), the
    /// probe waits `raceRetryDelay` and runs once more; the second outcome is reported (§3.2; 07 L1).
    public func probe(runtime: FuseRuntime, rclone: RcloneInstall, scratch: URL) async -> ProbeResult {
        guard rclone.supportsMount else {
            return .failed(detail: "this rclone build cannot mount (go/tags: \(rclone.goTags.joined(separator: " ")))")
        }
        let first = await runOnce(runtime: runtime, rclone: rclone, scratch: scratch)
        guard first.sawStartRace, case .failed = first.result else { return first.result }
        do { try await clock.sleep(for: Self.raceRetryDelay) } catch { return first.result }
        return await runOnce(runtime: runtime, rclone: rclone, scratch: scratch).result
    }

    private func runOnce(runtime: FuseRuntime, rclone: RcloneInstall,
                         scratch: URL) async -> (result: ProbeResult, sawStartRace: Bool) {
        let root = scratch.standardizedFileURL
        let mnt = root.appending(path: "mnt", directoryHint: .isDirectory)
        let log = root.appending(path: "probe.log")
        do {
            for name in ["src", "mnt", "cache"] {
                try fs.createDirectory(root.appending(path: name, directoryHint: .isDirectory))
            }
            if fs.exists(log) { try fs.removeItem(log) }   // a stale log would be misread
        } catch {
            return (.failed(detail: "could not prepare the probe folder: \(Redactor.redact(error.localizedDescription))"), false)
        }

        let spec = ProcessSpec(executable: rclone.url, arguments: Self.arguments(scratch: root),
                               environment: environment(for: runtime))
        let child: any RunningProcess
        do {
            child = try runner.launch(spec)
        } catch {
            return (.failed(detail: RcloneLocator.describe(error)), false)
        }
        let watcher = ChildWatcher(child)
        let stage = await mountAndList(mnt: mnt, watcher: watcher)
        let exited = await stop(child, watcher: watcher)
        let leftMounted = exited ? await unmountIfLeft(mnt) : false

        let logText = (try? fs.readFile(log)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let lines = Self.parseLog(logText)
        let stderr = watcher.stderr
        let result = Self.classify(stage: stage, exited: exited, leftMounted: leftMounted, log: lines, stderr: stderr)
        return (result, Self.isStartRace(lines.map(\.message) + stderr))
    }

    /// The FUSE-T start race (§3.5 `fuseInitRace`, 07 D1): the verified missing-runtime line also BEGINS with
    /// `mount stopped before calling Init` (06 §5), so the rule keys on the absence of `cannot find FUSE`.
    static func isStartRace(_ lines: [String]) -> Bool {
        lines.contains { $0.contains("mount stopped before calling Init") }
            && !lines.contains { $0.contains("cannot find FUSE") }
    }

    // MARK: - Steps

    enum Stage: Equatable {
        case listed(MountEntry)
        case listingFailed(String)
        case exited(Int32, mounted: Bool)
        case timedOut
    }

    private enum MountEvent {
        case mounted(MountEntry), exited(Int32)
    }

    private enum ListEvent {
        case listed, listingFailed(String), exited(Int32)
    }

    private enum ListingOutcome: Sendable {
        case listed, failed(String)
    }

    private func mountAndList(mnt: URL, watcher: ChildWatcher) async -> Stage {
        let deadline = clock.now().addingTimeInterval(Self.seconds(Self.timeout))
        // 1. The mount table is THE mounted signal (06 §6 item 2), never rclone's output.
        let first: MountEvent? = await poll(until: deadline) {
            if let entry = fs.mountEntry(at: mnt) { return MountEvent.mounted(entry) }
            if let code = watcher.exitCode { return MountEvent.exited(code) }
            return nil
        }
        let entry: MountEntry
        switch first {
        case nil: return .timedOut
        case .exited(let code)?: return .exited(code, mounted: false)
        case .mounted(let found)?: entry = found
        }

        // 2. List it off the caller's task: a wedged FUSE volume can block the call forever.
        let listing = Slot<ListingOutcome>()
        let files = fs
        Task.detached {
            do {
                _ = try files.contentsOfDirectory(mnt)
                listing.set(.listed)
            } catch {
                listing.set(.failed(error.localizedDescription))
            }
        }
        let second: ListEvent? = await poll(until: deadline) {
            switch listing.value {
            case .listed?: return ListEvent.listed
            case .failed(let message)?: return ListEvent.listingFailed(message)
            case nil: break
            }
            if let code = watcher.exitCode { return ListEvent.exited(code) }
            return nil
        }
        switch second {
        case nil: return .timedOut
        case .listed?: return .listed(entry)
        case .listingFailed(let message)?: return .listingFailed(message)
        case .exited(let code)?: return .exited(code, mounted: true)
        }
    }

    /// SIGTERM (rclone unmounts and exits 143, 06 §4.4), then SIGKILL after the grace. False if it never exits.
    private func stop(_ child: any RunningProcess, watcher: ChildWatcher) async -> Bool {
        if watcher.exitCode != nil { return true }
        child.signal(.terminate)
        if await poll(until: clock.now().addingTimeInterval(Self.seconds(Self.stopGrace)), { watcher.exitCode }) != nil {
            return true
        }
        child.signal(.kill)
        return await poll(until: clock.now().addingTimeInterval(Self.seconds(Self.stopGrace)), { watcher.exitCode }) != nil
    }

    /// True if the volume was still mounted after rclone exited (an `umount` is attempted so nothing is left behind).
    private func unmountIfLeft(_ mnt: URL) async -> Bool {
        let deadline = clock.now().addingTimeInterval(Self.seconds(Self.unmountGrace))
        if await poll(until: deadline, { fs.mountEntry(at: mnt) == nil ? true : nil }) != nil { return false }
        let umount = ProcessSpec(executable: URL(fileURLWithPath: "/sbin/umount"), arguments: [mnt.path],
                                 environment: RcloneLocator.childEnvironment(home: home))
        _ = try? await runner.run(umount, stdin: nil, timeout: .seconds(10))
        return true
    }

    /// Checks `condition` now and then every `pollInterval` until it yields a value or `deadline` passes.
    /// Cancellation ends the wait like a timeout, so the caller still stops rclone.
    private func poll<T>(until deadline: Date, _ condition: () -> T?) async -> T? {
        while true {
            if let value = condition() { return value }
            if clock.now() >= deadline { return nil }
            do { try await clock.sleep(for: pollInterval) } catch { return nil }
        }
    }

    // MARK: - Classification (from probe.log; stderr stays empty once --log-file is open, §3.5)

    static func classify(stage: Stage, exited: Bool, leftMounted: Bool,
                         log: [RcloneLogLine], stderr: [String]) -> ProbeResult {
        let problems = problemLines(log: log, stderr: stderr)
        if let line = problems.first(where: isExtensionDisabled) {
            return .extensionDisabled(detail: summarise([line]))
        }
        if stage == .timedOut { return .timedOut }
        if !exited {
            return .failed(detail: summarise(problems, fallback: "rclone did not exit after SIGTERM and SIGKILL"))
        }
        if leftMounted {
            return .failed(detail: "the probe volume stayed mounted after rclone exited; it was unmounted")
        }
        switch stage {
        case .listed(let entry):
            return .ok(fsTypeName: entry.fsTypeName.isEmpty ? nil : entry.fsTypeName)
        case .listingFailed(let message):
            let fallback = "could not list the probe volume: " + message
            return .failed(detail: summarise(problems, fallback: fallback, prefix: true))
        case .exited(let code, let mounted):
            let when = mounted ? "while the probe volume was mounted" : "before the volume appeared"
            return .failed(detail: summarise(problems, fallback: "rclone exited with code \(code) " + when))
        case .timedOut:
            return .timedOut
        }
    }

    /// Error and critical log lines, plain-text log lines (level ""), then non-blank stderr lines.
    static func problemLines(log: [RcloneLogLine], stderr: [String]) -> [String] {
        let levels: Set<String> = ["error", "critical", ""]
        var lines: [String] = []
        for line in log where levels.contains(line.level) {
            lines.append(line.message)
        }
        for line in stderr where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.append(line)
        }
        return lines
    }

    static func isExtensionDisabled(_ line: String) -> Bool {
        let lowered = line.lowercased()
        for marker in extensionDisabledMarkers where lowered.contains(marker) {
            return true
        }
        return false
    }

    /// Redacted, de-duplicated, at most 3 lines and 500 characters. `prefix` puts the fallback first.
    static func summarise(_ lines: [String], fallback: String = "", prefix: Bool = false) -> String {
        var seen = Set<String>()
        var picked: [String] = []
        for line in lines {
            let clean = Redactor.redact(line.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !clean.isEmpty, seen.insert(clean).inserted else { continue }
            picked.append(clean)
            if picked.count == 3 { break }
        }
        if (picked.isEmpty || prefix) && !fallback.isEmpty { picked.insert(fallback, at: 0) }
        let text = picked.joined(separator: " | ")
        return text.count > 500 ? String(text.prefix(500)) + "…" : text
    }

    /// One `RcloneLogLine` per line; non-JSON lines are kept with level "" (06 §6 item 11).
    static func parseLog(_ text: String) -> [RcloneLogLine] {
        struct Raw: Decodable { var level: String?; var msg: String? }
        let decoder = JSONDecoder()
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.hasPrefix("{"), let raw = try? decoder.decode(Raw.self, from: Data(trimmed.utf8)) {
                return RcloneLogLine(level: (raw.level ?? "").lowercased(), message: raw.msg ?? "")
            }
            return RcloneLogLine(level: "", message: trimmed)
        }
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}

/// Drains a child's output and records its exit, so the probe can poll without blocking on either.
private final class ChildWatcher: Sendable {
    private struct State {
        var exitCode: Int32?
        var stderr: [String] = []
    }

    private let state = Mutex(State())

    init(_ child: any RunningProcess) {
        Task { for await line in child.stderrLines { self.state.withLock { $0.stderr.append(line) } } }
        Task { for await _ in child.stdoutLines {} }
        Task {
            let code = await child.waitForExit()
            self.state.withLock { $0.exitCode = code }
        }
    }

    var exitCode: Int32? { state.withLock { $0.exitCode } }
    var stderr: [String] { state.withLock { $0.stderr } }
}

/// A value set once from another task.
private final class Slot<Value: Sendable>: Sendable {
    private let storage = Mutex<Value?>(nil)
    var value: Value? { storage.withLock { $0 } }
    func set(_ value: Value) { storage.withLock { $0 = value } }
}
