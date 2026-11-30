import Foundation
import Synchronization

/// Lists and adds remotes **through rclone itself**, one encrypted config file per remote (01 §3.3, §4.4, §5).
///
/// - `add` runs `config encryption set` on the new `<id>.conf`, checks that the file really is encrypted, and only
///   then runs `config create` into it. There is no create-then-encrypt fallback, because `config create` into a
///   new file writes plaintext (review round 1). The check matters: with a failing helper, `encryption set` still
///   exits 0 and leaves an empty, unencrypted file (verified on v1.76.0 in S5).
/// - **Single flight** (08 D2): at most one OAuth child (`config create` or `config reconnect`) app-wide, because
///   rclone's OAuth port 53682 is fixed. A second `add` or `reconnect` finishes at once with `.oauthPortBusy`,
///   unless the flight in the slot was cancelled and is only stopping its child: then the second waits for that
///   flight to end and runs, so *Sign in* right after *Cancel* works. It waits at most `cancelledFlightWait` on the
///   clock and then finishes with `.oauthPortBusy`: the old flight ends only once its child has exited and closed
///   its output, and a grandchild (the password helper at a Keychain question) can keep that output open. A cancel
///   of the waiting flight ends its wait at once, with a `CancellationError`; it never launches rclone.
/// - **Cancel:** cancel the task that consumes the stream. The stream's termination handler marks the flight as
///   stopping and cancels its task; `runOAuth`'s cancellation handler sends the child SIGTERM (SIGKILL after
///   `terminateGrace`), and `add`'s catch deletes the half-written `<id>.conf` before the slot is freed. After
///   `signInTimeout` the child is stopped the same way and the stream fails with `.browserTimedOut`.
/// - The output of `config create` / `config reconnect` is secret (it ends with the remote section, secrets
///   included). Only `AuthOutputParser` events are kept; no raw line is logged, stored or returned.
/// - Nothing here logs. Errors carry fixed texts, or a `Redactor`-masked rclone line for the non-OAuth commands.
public actor RemoteStore: RemoteStoring {
    public typealias Progress = AsyncThrowingStream<AuthProgress, any Error>

    /// Between SIGTERM and SIGKILL for a sign-in child that will not stop.
    public static let terminateGrace: Duration = .seconds(5)
    /// How long a new sign-in waits for a cancelled one to end: the SIGKILL comes `terminateGrace` after the
    /// SIGTERM, plus a margin for the child to exit and its output to close.
    public static let cancelledFlightWait: Duration = terminateGrace + .seconds(2)
    /// For `encryption set`, `listremotes` and `about`. Long, because the helper may be waiting on a Keychain prompt.
    static let shortCommandTimeout: Duration = .seconds(120)

    private let runner: any ProcessRunning
    private let locator: any RcloneLocating
    private let paths: AppPaths
    private let fs: any FileSystemProbing
    private let helperExecutable: URL
    private let clock: any Clock
    private let signInTimeout: Duration
    private let index: RemoteIndex
    private let flight = Mutex(Flight())

    public init(runner: any ProcessRunning, locator: any RcloneLocating, paths: AppPaths,
                fs: any FileSystemProbing, helperExecutable: URL, clock: any Clock,
                signInTimeout: Duration = .seconds(300)) {
        self.runner = runner
        self.locator = locator
        self.paths = paths
        self.fs = fs
        self.helperExecutable = helperExecutable
        self.clock = clock
        self.signInTimeout = signInTimeout
        self.index = RemoteIndex(file: paths.remotesIndex, fs: fs)
    }

    /// True while an `add` or `reconnect` holds the single sign-in slot.
    public nonisolated var isSignInInFlight: Bool { flight.withLock { $0.owner != nil } }

    // MARK: - RemoteStoring

    /// The index, keeping only remotes whose own config file exists and lists them (`rclone listremotes --long`).
    public func list() async throws -> [RemoteRecord] {
        let present = try index.load().filter { fs.exists(paths.configFile(for: $0.id)) }
        guard !present.isEmpty else { return [] }
        let commands = try await commands()
        var listed: [RemoteRecord] = []
        for record in present {
            let result = try await runShort(commands.listRemotes(record.id))
            guard result.exitCode == 0 else { throw Self.failure(result, command: "listremotes") }
            if Self.remoteNames(result.stdout).contains(record.id) { listed.append(record) }
        }
        return listed
    }

    public nonisolated func add(_ new: NewRemote) -> Progress {
        signIn { store, continuation in try await store.performAdd(new, continuation) }
    }

    public nonisolated func reconnect(_ id: RemoteID) -> Progress {
        signIn { store, continuation in try await store.performReconnect(id, continuation) }
    }

    /// The caller guarantees the remote is unmounted and its upload queue is empty.
    public func remove(_ id: RemoteID) async throws {
        var records = try index.load()
        let conf = paths.configFile(for: id)
        guard records.contains(where: { $0.id == id }) || fs.exists(conf) else { throw RemoteStoreError.notFound(id) }
        if fs.exists(conf) { try fs.removeItem(conf) }
        records.removeAll { $0.id == id }
        try index.save(records)
    }

    /// Display only: the id, the config file and the cache key never change.
    public func rename(_ id: RemoteID, displayName: String) async throws {
        let name = try ValidatedRemote.name(displayName)
        var records = try index.load()
        guard let position = records.firstIndex(where: { $0.id == id }) else { throw RemoteStoreError.notFound(id) }
        records[position].displayName = name
        try index.save(records)
    }

    /// `rclone about <id>: --json` on the remote's own config. **Only while `<id>` is not mounted**: a mounted remote
    /// answers `RcClienting.about(fs:)` over its own rc, so two processes never refresh the same OAuth token
    /// (01 §3.3). While `run/<id>.json` exists the remote counts as mounted and this returns nil without running
    /// rclone. nil also means the backend has no usage to report.
    public func spaceUsage(_ id: RemoteID) async throws -> SpaceUsage? {
        guard try index.load().contains(where: { $0.id == id }), fs.exists(paths.configFile(for: id)) else {
            throw RemoteStoreError.notFound(id)
        }
        if fs.exists(paths.runFile(for: id)) { return nil }
        let result = try await runShort(try await commands().about(id))
        guard result.exitCode == 0 else {
            if Self.lines(result.stderr).contains(where: { $0.contains("doesn't support about") }) { return nil }
            throw Self.failure(result, command: "about")
        }
        do {
            return try JSONDecoder().decode(SpaceUsage.self, from: result.stdout)
        } catch {
            throw RemoteStoreError.rcloneFailed(exitCode: 0, summary: "rclone about printed unreadable JSON")
        }
    }

    // MARK: - Sign-in flows

    private nonisolated func signIn(_ body: @escaping @Sendable (RemoteStore, Progress.Continuation) async throws -> Void)
        -> Progress {
        let (stream, continuation) = Progress.makeStream()
        let ticket = flight.withLock { f -> UInt64 in
            f.tickets += 1
            return f.tickets
        }
        let first = flight.withLock { $0.claim(ticket) }
        if case .busy = first {
            continuation.finish(throwing: RemoteStoreError.oauthPortBusy)
            return stream
        }
        let task = Task {
            if case .after(let stopping) = first {
                // true: the cancelled flight has stopped its child and released the slot
                let ended = await Self.ended(stopping, within: Self.cancelledFlightWait, on: self.clock)
                guard !Task.isCancelled else { return continuation.finish(throwing: CancellationError()) }
                guard ended, case .claimed = self.flight.withLock({ $0.claim(ticket) }) else {
                    return continuation.finish(throwing: RemoteStoreError.oauthPortBusy)
                }
            }
            var failure: (any Error)?
            do {
                try await body(self, continuation)
            } catch {
                failure = error
            }
            self.flight.withLock { $0.release(ticket) }   // before finishing, so a follow-up sign-in is accepted
            continuation.finish(throwing: failure)
        }
        continuation.onTermination = { termination in
            guard case .cancelled = termination else { return }
            self.flight.withLock { $0.stopping(ticket, task) }
            task.cancel()
        }
        return stream
    }

    /// Whether `task` ends within `limit` on `clock`. Returns false at once when the calling task is cancelled.
    private static func ended(_ task: Task<Void, Never>, within limit: Duration, on clock: any Clock) async -> Bool {
        let outcome = FirstOutcome()
        Task { await task.value; outcome.settle(true) }   // runs on until `task` ends; settling late changes nothing
        let timer = Task {
            do { try await clock.sleep(for: limit) } catch { return }
            outcome.settle(false)
        }
        let ended = await withTaskCancellationHandler {
            await outcome.value()
        } onCancel: {
            outcome.settle(false)
        }
        timer.cancel()
        return ended
    }

    private func performAdd(_ new: NewRemote, _ progress: Progress.Continuation) async throws {
        let remote = try ValidatedRemote(new)
        let commands = try await commands()
        let id = uniqueID(for: remote.displayName)
        let conf = paths.configFile(for: id)
        progress.yield(.starting)
        do {
            try fs.createDirectory(paths.remotesDir)
            try await encrypt(id, commands)
            try Task.checkCancellation()
            try await runOAuth(commands.create(id, remote), verb: "create", progress)
            progress.yield(.saving)
            let record = RemoteRecord(id: id, displayName: remote.displayName, provider: remote.provider,
                                      autoMount: true, createdAt: Self.wholeSeconds(clock.now()),
                                      rootPath: remote.rootPath)
            try index.save(try index.load() + [record])   // re-read: a rename may have run meanwhile
            progress.yield(.finished(record))
        } catch {
            if fs.exists(conf) { try? fs.removeItem(conf) }
            throw error
        }
    }

    private func performReconnect(_ id: RemoteID, _ progress: Progress.Continuation) async throws {
        guard try index.load().contains(where: { $0.id == id }), fs.exists(paths.configFile(for: id)) else {
            throw RemoteStoreError.notFound(id)
        }
        let commands = try await commands()
        progress.yield(.starting)
        try await runOAuth(commands.reconnect(id), verb: "reconnect", progress)
        progress.yield(.saving)
        guard let record = try index.load().first(where: { $0.id == id }) else { throw RemoteStoreError.notFound(id) }
        progress.yield(.finished(record))
    }

    /// Step 1 of `add`: an empty encrypted file, verified before anything is written into it.
    private func encrypt(_ id: RemoteID, _ commands: RcloneConfigCommands) async throws {
        let result = try await runShort(commands.encryptionSet(id))
        // The "password command failed" line goes to stdout, the ERROR lines to stderr (verified). This stdout holds
        // no secret: the file is still empty.
        if (Self.lines(result.stdout) + Self.lines(result.stderr)).contains(where: AuthOutputParser.isConfigPasswordFailure) {
            throw RemoteStoreError.configPasswordUnavailable
        }
        guard result.exitCode == 0 else { throw Self.failure(result, command: "config encryption set") }
        guard isEncrypted(paths.configFile(for: id)) else {
            throw RemoteStoreError.rcloneFailed(exitCode: 0, summary: "rclone left the new config file not encrypted")
        }
    }

    /// Runs one OAuth child to its end: auth URL → `.openBrowser`, timeout, cancel, exit classification.
    private func runOAuth(_ spec: ProcessSpec, verb: String, _ progress: Progress.Continuation) async throws {
        let child: any RunningProcess
        do {
            child = try runner.launch(spec)
        } catch let error as ProcessError {
            throw Self.launchFailure(error)
        }
        let watch = SignInWatch(child: child, clock: clock, grace: Self.terminateGrace)
        let timer = Task { [clock, signInTimeout] in
            do { try await clock.sleep(for: signInTimeout) } catch { return }
            watch.timeOut()
        }
        let code = await withTaskCancellationHandler {
            async let out: Void = Self.read(child.stdoutLines, watch, progress)
            async let err: Void = Self.read(child.stderrLines, watch, progress)
            let code = await child.waitForExit()
            _ = await (out, err)
            return code
        } onCancel: {
            watch.terminate()
        }
        watch.exited()
        timer.cancel()

        try Task.checkCancellation()
        if code == 0 { return }
        let seen = watch.seen
        if seen.timedOut { throw RemoteStoreError.browserTimedOut }
        if seen.portBusy { throw RemoteStoreError.oauthPortBusy }
        if seen.passwordFailure { throw RemoteStoreError.configPasswordUnavailable }
        if let code = seen.providerError { throw RemoteStoreError.providerRejected(code) }
        throw RemoteStoreError.rcloneFailed(exitCode: code, summary: "rclone config \(verb) exited with code \(code)")
    }

    /// Every line goes through the parser and is then dropped; only its event survives.
    private static func read(_ lines: AsyncStream<String>, _ watch: SignInWatch, _ progress: Progress.Continuation) async {
        for await line in lines {
            if AuthOutputParser.isConfigPasswordFailure(line) { watch.notePasswordFailure() }
            switch AuthOutputParser.parse(line) {
            case .authURL(let url)?:
                if watch.claimAuthURL() {
                    progress.yield(.openBrowser(url))
                    progress.yield(.waitingForBrowser)
                }
            case .portBusy?:
                watch.notePortBusy()
            case .providerRejected(let code)?:
                watch.noteProviderError(code)
            case nil:
                break
            }
        }
    }

    // MARK: - Helpers

    private func commands() async throws -> RcloneConfigCommands {
        let rclone: URL
        switch await locator.locate(override: nil) {
        case .success(let install):
            rclone = install.url
        case .failure(.homebrewBuild(let url)):
            rclone = url   // cannot mount, but config commands work
        case .failure(let problem):
            throw RemoteStoreError.rcloneFailed(exitCode: -1, summary: Self.describe(problem))
        }
        return RcloneConfigCommands(rclone: rclone, paths: paths, helperExecutable: helperExecutable)
    }

    private func runShort(_ spec: ProcessSpec) async throws -> ProcessResult {
        do {
            return try await runner.run(spec, stdin: nil, timeout: Self.shortCommandTimeout)
        } catch let error as ProcessError {
            throw Self.launchFailure(error)
        }
    }

    /// Unique against the index and against config files left in `remotes/` without an index entry.
    private func uniqueID(for displayName: String) -> RemoteID {
        var taken = Set(((try? index.load()) ?? []).map(\.id))
        if fs.isDirectory(paths.remotesDir), let files = try? fs.contentsOfDirectory(paths.remotesDir) {
            taken.formUnion(files.filter { $0.pathExtension == "conf" }.map { $0.deletingPathExtension().lastPathComponent })
        }
        return RemoteIDSlugger.slug(for: displayName, existing: taken)
    }

    /// rclone writes `# Encrypted rclone configuration File`, a blank line, then `RCLONE_ENCRYPT_V0:` (verified).
    private func isEncrypted(_ url: URL) -> Bool {
        guard let head = try? fs.readFile(url, offset: 0, maxLength: 4096) else { return false }
        let firstContent = String(decoding: head, as: UTF8.self).split(whereSeparator: \.isNewline)
            .first { !$0.hasPrefix("#") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return firstContent?.hasPrefix("RCLONE_ENCRYPT_V0:") == true
    }

    /// `remotes.json` stores ISO 8601 whole seconds; the record handed out must equal the one `list()` reads back.
    static func wholeSeconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }

    static func lines(_ data: Data) -> [String] {
        String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
    }

    /// `listremotes --long` prints `name:  type  [description]` per line.
    static func remoteNames(_ stdout: Data) -> Set<String> {
        Set(lines(stdout).compactMap { line in
            line.split(whereSeparator: \.isWhitespace).first.flatMap { $0.hasSuffix(":") ? String($0.dropLast()) : nil }
        })
    }

    /// For commands whose output holds no secrets: the last stderr line, timestamp stripped, redacted, capped.
    static func failure(_ result: ProcessResult, command: String) -> RemoteStoreError {
        let lines = lines(result.stderr)
        if lines.contains(where: AuthOutputParser.isConfigPasswordFailure) { return .configPasswordUnavailable }
        guard let last = lines.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return .rcloneFailed(exitCode: result.exitCode, summary: "rclone \(command) exited with code \(result.exitCode)")
        }
        let text = last.replacingOccurrences(of: #"^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2} "#, with: "",
                                             options: .regularExpression)
        return .rcloneFailed(exitCode: result.exitCode, summary: String(Redactor.redact(text).prefix(200)))
    }

    static func launchFailure(_ error: ProcessError) -> RemoteStoreError {
        switch error {
        case .timedOut: .rcloneFailed(exitCode: -1, summary: "rclone did not finish in time")
        case .executableMissing, .launchFailed: .rcloneFailed(exitCode: -1, summary: "rclone could not be started")
        }
    }

    static func describe(_ problem: RcloneProblem) -> String {
        switch problem {
        case .notFound: "rclone was not found"
        case .quarantined: "rclone is blocked by macOS (quarantined)"
        case .homebrewBuild: "this rclone build cannot be used"
        case let .tooOld(found, minimum):
            "rclone \(found.major).\(found.minor).\(found.patch) is older than \(minimum.major).\(minimum.minor).\(minimum.patch)"
        case .unrunnable: "rclone could not run"
        }
    }
}

/// What one sign-in child has shown so far, plus its SIGTERM → SIGKILL escalation. Thread-safe.
private final class SignInWatch: Sendable {
    struct Seen {
        var authURLSent = false
        var portBusy = false
        var passwordFailure = false
        var providerError: String?
        var timedOut = false
        var exited = false
        var terminated = false
        var escalation: Task<Void, Never>?
    }

    private let child: any RunningProcess
    private let clock: any Clock
    private let grace: Duration
    private let state = Mutex(Seen())

    init(child: any RunningProcess, clock: any Clock, grace: Duration) {
        self.child = child
        self.clock = clock
        self.grace = grace
    }

    var seen: Seen { state.withLock { $0 } }

    func claimAuthURL() -> Bool {
        state.withLock { s in
            defer { s.authURLSent = true }
            return !s.authURLSent
        }
    }

    func notePortBusy() { state.withLock { $0.portBusy = true } }
    func notePasswordFailure() { state.withLock { $0.passwordFailure = true } }
    func noteProviderError(_ code: String) { state.withLock { $0.providerError = $0.providerError ?? code } }

    func timeOut() {
        state.withLock { $0.timedOut = true }
        terminate()
    }

    /// SIGTERM once; SIGKILL if the child is still alive after the grace.
    func terminate() {
        let first = state.withLock { s -> Bool in
            guard !s.exited, !s.terminated else { return false }
            s.terminated = true
            return true
        }
        guard first else { return }
        child.signal(.terminate)
        let escalation = Task { [clock, grace, child] in
            do { try await clock.sleep(for: grace) } catch { return }
            if !self.seen.exited { child.signal(.kill) }
        }
        let alreadyExited = state.withLock { s -> Bool in
            s.escalation = escalation
            return s.exited
        }
        if alreadyExited { escalation.cancel() }
    }

    func exited() {
        let escalation = state.withLock { s -> Task<Void, Never>? in
            s.exited = true
            return s.escalation
        }
        escalation?.cancel()
    }
}

/// The first of several outcomes to settle wins; `value()` waits for it. Thread-safe.
private final class FirstOutcome: Sendable {
    private let state = Mutex<(value: Bool?, waiter: CheckedContinuation<Bool, Never>?)>((nil, nil))

    func settle(_ value: Bool) {
        let waiter = state.withLock { s -> CheckedContinuation<Bool, Never>? in
            guard s.value == nil else { return nil }
            s.value = value
            defer { s.waiter = nil }
            return s.waiter
        }
        waiter?.resume(returning: value)
    }

    func value() async -> Bool {
        await withCheckedContinuation { continuation in
            let settled = state.withLock { s -> Bool? in
                if s.value == nil { s.waiter = continuation }
                return s.value
            }
            if let settled { continuation.resume(returning: settled) }
        }
    }
}

/// The single sign-in slot (08 D2). Each `add` or `reconnect` takes a ticket; the owner holds the slot. Once the
/// owner's consumer has cancelled, `stopping` is the task that is stopping its child, and a new flight waits for it.
/// Only the owner's ticket marks or frees the slot, so a late cancel from a flight that has released it, or from a
/// waiter that never owned it, cannot let a new flight in while one is really running.
struct Flight {
    enum Claim { case claimed, busy, after(Task<Void, Never>) }

    var tickets: UInt64 = 0
    var owner: UInt64?
    var stopping: Task<Void, Never>?

    mutating func claim(_ ticket: UInt64) -> Claim {
        if owner == nil {
            owner = ticket
            stopping = nil
            return .claimed
        }
        if let stopping { return .after(stopping) }
        return .busy
    }

    mutating func release(_ ticket: UInt64) {
        guard owner == ticket else { return }
        owner = nil
        stopping = nil
    }

    mutating func stopping(_ ticket: UInt64, _ task: Task<Void, Never>) {
        if owner == ticket { stopping = task }
    }
}
