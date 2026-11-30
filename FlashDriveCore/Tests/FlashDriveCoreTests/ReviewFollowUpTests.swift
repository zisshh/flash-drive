import Darwin
import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

// The seven findings review1 left open, each closed test-first (slice/review1, second round).

/// `DiagnosticLogging` that keeps every line, for tests.
final class RecordingDiagnosticLog: DiagnosticLogging {
    private let lines = Mutex<[String]>([])
    var errors: [String] { lines.withLock { $0 } }
    func error(_ message: String) { lines.withLock { $0.append(message) } }
}

/// An ordered record of what happened, shared by the wrappers below.
final class EventTrail: Sendable {
    private let events = Mutex<[String]>([])
    var all: [String] { events.withLock { $0 } }
    func add(_ event: String) { events.withLock { $0.append(event) } }
}

/// `RemoteStoring` whose `spaceUsage` (an `rclone about`) runs until it is cancelled, like a slow network.
final class HangingSpaceStore: RemoteStoring {
    let inner: FakeRemoteStore
    let trail: EventTrail
    init(_ inner: FakeRemoteStore, trail: EventTrail) {
        self.inner = inner
        self.trail = trail
    }
    func list() async throws -> [RemoteRecord] { try await inner.list() }
    func add(_ new: NewRemote) -> AsyncThrowingStream<AuthProgress, any Error> { inner.add(new) }
    func reconnect(_ id: RemoteID) -> AsyncThrowingStream<AuthProgress, any Error> { inner.reconnect(id) }
    func remove(_ id: RemoteID) async throws { try await inner.remove(id) }
    func rename(_ id: RemoteID, displayName: String) async throws { try await inner.rename(id, displayName: displayName) }
    func spaceUsage(_ id: RemoteID) async throws -> SpaceUsage? {
        trail.add("about \(id) start")
        defer { trail.add("about \(id) end") }
        try await Task.sleep(for: .seconds(3600))
        return nil
    }
}

/// `MountManaging` over `FakeMountManager` that notes each `mount` in the trail.
final class TrailMounts: MountManaging {
    let inner: FakeMountManager
    let trail: EventTrail
    init(_ inner: FakeMountManager, trail: EventTrail) {
        self.inner = inner
        self.trail = trail
    }
    var updates: AsyncStream<[RemoteID: MountStatus]> { inner.updates }
    func statuses() async -> [RemoteID: MountStatus] { await inner.statuses() }
    func mount(_ id: RemoteID) async {
        trail.add("mount \(id)")
        await inner.mount(id)
    }
    func eject(_ id: RemoteID, waitForUploads: Bool, reason: UnmountReason) async {
        await inner.eject(id, waitForUploads: waitForUploads, reason: reason)
    }
    func forceEject(_ id: RemoteID) async { await inner.forceEject(id) }
    func unmountAll(reason: UnmountReason) async { await inner.unmountAll(reason: reason) }
    func restart(_ id: RemoteID, reason: UnmountReason) async { await inner.restart(id, reason: reason) }
    func recheckBlocked() async { await inner.recheckBlocked() }
    func rcClient(for id: RemoteID) async -> (any RcClienting)? { await inner.rcClient(for: id) }
    func report(_ id: RemoteID, health: MountHealth) async { await inner.report(id, health: health) }
    func handle(_ event: SystemEvent) async { await inner.handle(event) }
    func adoptOrCleanOrphans() async { await inner.adoptOrCleanOrphans() }
}

/// `FileSystemProbing` over `FakeFileSystem` that counts every change made inside one folder.
final class CountingFileSystem: FileSystemProbing {
    let inner = FakeFileSystem()
    let watched: URL
    private let count = Mutex(0)
    init(watching folder: URL) { watched = folder }

    var changesInWatched: Int { count.withLock { $0 } }
    private func note(_ url: URL) {
        if url.path == watched.path || url.path.hasPrefix(watched.path + "/") { count.withLock { $0 += 1 } }
    }

    func exists(_ url: URL) -> Bool { inner.exists(url) }
    func isDirectory(_ url: URL) -> Bool { inner.isDirectory(url) }
    func isExecutable(_ url: URL) -> Bool { inner.isExecutable(url) }
    func contentsOfDirectory(_ url: URL) throws -> [URL] { try inner.contentsOfDirectory(url) }
    func mountEntry(at url: URL) -> MountEntry? { inner.mountEntry(at: url) }
    func extendedAttribute(_ name: String, of url: URL) -> Data? { inner.extendedAttribute(name, of: url) }
    func createDirectory(_ url: URL) throws {
        note(url)
        try inner.createDirectory(url)
    }
    func removeItem(_ url: URL) throws {
        note(url)
        try inner.removeItem(url)
    }
    func directorySize(_ url: URL) throws -> Int64 { try inner.directorySize(url) }
    func setExcludedFromBackup(_ url: URL) throws { try inner.setExcludedFromBackup(url) }
    func readFile(_ url: URL, offset: Int64, maxLength: Int?) throws -> Data {
        try inner.readFile(url, offset: offset, maxLength: maxLength)
    }
    func writeFile(_ data: Data, to url: URL, posixPermissions: Int16?) throws {
        note(url)
        try inner.writeFile(data, to: url, posixPermissions: posixPermissions)
    }
    func moveItem(at source: URL, to destination: URL) throws {
        note(source)
        note(destination)
        try inner.moveItem(at: source, to: destination)
    }
    func fileSize(_ url: URL) -> Int64? { inner.fileSize(url) }
    func resolvingSymlinks(_ url: URL) -> URL { inner.resolvingSymlinks(url) }
}

// MARK: - (1) One instance per user

/// Acquires `file`, retrying for up to 1 s. A child that another test is spawning at that moment shares the lock's
/// open file until its exec closes it (close-on-exec), so a release can take effect a few microseconds late. A child
/// that really inherited the lock keeps it for its whole life, far beyond 1 s.
func acquireAfterRelease(_ file: URL) async -> InstanceLock.Outcome {
    var outcome = InstanceLock.acquire(at: file)
    for _ in 0..<100 {
        guard case .heldByAnother = outcome else { break }
        try? await Task.sleep(for: .milliseconds(10))
        outcome = InstanceLock.acquire(at: file)
    }
    return outcome
}

@Suite("Review follow-up: instance lock")
struct InstanceLockTests {
    @Test func theSecondLockOfTheSameFileIsRefusedUntilTheFirstIsReleased() async throws {
        try await withScratchFolder("lock") { folder in
            let file = folder.appending(path: "instance.lock")
            guard case .acquired(let first) = InstanceLock.acquire(at: file) else {
                Issue.record("the first lock was not acquired")
                return
            }
            guard case .heldByAnother(let holder) = InstanceLock.acquire(at: file) else {
                Issue.record("a second lock of a held file was acquired")
                return
            }
            #expect(holder == getpid(), "the lock file names the process that holds it, so it can be brought forward")
            first.release()
            let outcome = await acquireAfterRelease(file)
            guard case .acquired(let again) = outcome else {
                Issue.record("the lock was not free after release: \(outcome)")
                return
            }
            again.release()
        }
    }

    /// Two launches at the same moment: exactly one of them gets the lock.
    @Test func ofManySimultaneousAttemptsExactlyOneWins() async throws {
        try await withScratchFolder("race") { folder in
            let file = folder.appending(path: "instance.lock")
            let outcomes = await withTaskGroup(of: InstanceLock.Outcome.self) { group in
                for _ in 0..<16 { group.addTask { InstanceLock.acquire(at: file) } }
                return await group.reduce(into: [InstanceLock.Outcome]()) { $0.append($1) }
            }
            let winners = outcomes.compactMap { if case .acquired(let lock) = $0 { lock } else { nil } }
            #expect(winners.count == 1)
            #expect(outcomes.filter { if case .heldByAnother = $0 { true } else { false } }.count == 15)
            winners.forEach { $0.release() }
        }
    }

    /// The lock is a real `flock`: another process sees it held, and sees it free once released.
    @Test func anotherProcessSeesTheLock() async throws {
        try await withScratchFolder("cross") { folder in
            let file = folder.appending(path: "instance.lock")
            guard case .acquired(let lock) = InstanceLock.acquire(at: file) else {
                Issue.record("not acquired")
                return
            }
            let probe = ProcessSpec(executable: URL(fileURLWithPath: "/usr/bin/lockf"),
                                    arguments: ["-s", "-t", "0", file.path, "/usr/bin/true"],
                                    environment: ["PATH": "/usr/bin:/bin"])
            let whileHeld = try await SystemProcessRunner().run(probe, stdin: nil, timeout: .seconds(10))
            #expect(whileHeld.exitCode != 0, "lockf got the lock while we held it")
            lock.release()
            // `-t 1`: lockf may wait up to 1 s, for the same late-release reason as `acquireAfterRelease`.
            let probeAfter = ProcessSpec(executable: probe.executable, arguments: ["-s", "-t", "1", file.path, "/usr/bin/true"],
                                         environment: probe.environment)
            let afterRelease = try await SystemProcessRunner().run(probeAfter, stdin: nil, timeout: .seconds(10))
            #expect(afterRelease.exitCode == 0)
        }
    }

    /// rclone and every other child must not inherit the lock: after a crash an orphan rclone would otherwise keep
    /// it, and the next launch could never start.
    @Test func aChildProcessDoesNotInheritTheLock() async throws {
        try await withScratchFolder("inherit") { folder in
            let file = folder.appending(path: "instance.lock")
            guard case .acquired(let lock) = InstanceLock.acquire(at: file) else {
                Issue.record("not acquired")
                return
            }
            // The shell prints only after its exec, when close-on-exec has already closed any inherited copy. (Between
            // fork and exec a child briefly shares every descriptor; releasing in that window would race.)
            let child = try SystemProcessRunner().launch(ProcessSpec(executable: URL(fileURLWithPath: "/bin/sh"),
                                                                     arguments: ["-c", "echo started; exec /bin/sleep 20"],
                                                                     environment: ["PATH": "/usr/bin:/bin"]))
            var lines = child.stdoutLines.makeAsyncIterator()
            #expect(await lines.next() == "started")
            lock.release()
            let outcome = await acquireAfterRelease(file)
            child.signal(.kill)
            _ = await child.waitForExit()
            guard case .acquired(let again) = outcome else {
                Issue.record("the child kept the lock: \(outcome)")
                return
            }
            again.release()
        }
    }

    @Test func aLockFileThatCannotBeCreatedIsReportedNotTreatedAsHeld() async throws {
        try await withScratchFolder("blocked") { folder in
            let notAFolder = folder.appending(path: "file")
            try Data().write(to: notAFolder)
            guard case .unavailable = InstanceLock.acquire(at: notAFolder.appending(path: "instance.lock")) else {
                Issue.record("expected unavailable")
                return
            }
        }
    }

    /// Per user, whatever the home: the same file for a normal launch and a DEBUG trial with another home.
    @Test func theLockIsPerUserAndOutsideEveryHome() throws {
        let file = InstanceLock.defaultFile(bundleID: "com.example.flashdrive")
        let folder = try #require(InstanceLock.userCacheFolder())
        #expect(file == folder.appending(path: "com.example.flashdrive.instance.lock"))
        #expect(folder.path.hasPrefix("/var/folders/") || folder.path.hasPrefix("/private/var/folders/"))
        #expect(!file.path.contains("Application Support"))
    }
}

// MARK: - (2) Cancelling a child really ends it

@Suite("Review follow-up: process cancellation")
struct ProcessCancellationTests {
    @Test func cancellingARunEndsTheChildProcess() async throws {
        try await withScratchFolder("cancel") { folder in
            let pidFile = folder.appending(path: "pid")
            let spec = ProcessSpec(executable: URL(fileURLWithPath: "/bin/sh"),
                                   arguments: ["-c", "echo $$ > '\(pidFile.path)'; exec /bin/sleep 30"],
                                   environment: ["PATH": "/usr/bin:/bin"])
            let running = Task { try await SystemProcessRunner().run(spec, stdin: nil, timeout: .seconds(60)) }
            var pid: Int32?
            for _ in 0..<250 where pid == nil {
                if let text = try? String(contentsOf: pidFile, encoding: .utf8),
                   let value = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    pid = value
                } else {
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
            let child = try #require(pid)
            #expect(kill(child, 0) == 0, "the child is running")
            let clock = ContinuousClock()
            let start = clock.now
            running.cancel()
            let result = await running.result
            #expect(clock.now - start < .seconds(5))
            #expect(throws: CancellationError.self) { try result.get() }
            #expect(kill(child, 0) == -1 && errno == ESRCH, "the child outlived the cancelled run")
        }
    }
}

// MARK: - Composition: (2) usage query before a mount, (3) no probe per publish, (5) events after quit, (6) log

@Suite("Review follow-up: composition")
struct CompositionFollowUpTests {
    @Test func aRunningUsageQueryIsCancelledAndAwaitedBeforeTheMountStarts() async {
        let trail = EventTrail()
        let fake = FakeMountManager()
        fake.setStatus(ReviewRig.status("home", .unmounted(lastKnownPending: 0)))
        let base = FakeRemoteStore(records: [CompositionHarness.work, CompositionHarness.home2])
        let rig = ReviewRig(mounts: fake, managing: TrailMounts(fake, trail: trail),
                            store: HangingSpaceStore(base, trail: trail))
        await rig.composition.start()
        for _ in 0..<2_000 where !trail.all.contains("about home start") { await Task.yield() }
        #expect(trail.all.contains("about home start"))
        _ = await rig.composition.perform(.mount("home"))
        let events = trail.all.filter { $0.contains("home") }
        #expect(events == ["about home start", "about home end", "mount home"],
                "the mount started while rclone about was still running: \(events)")
        await rig.composition.finalize()
    }

    @Test func publishingStateManyTimesNeverTouchesTheMountFolder() async {
        let fs = CountingFileSystem(watching: CompositionHarness.mountRoot)
        fs.inner.addDirectory(CompositionHarness.mountRoot)
        let rig = ReviewRig(fs: fs)
        await rig.composition.start()
        let afterLoad = fs.changesInWatched
        for round in 0..<50 {
            let phase: MountPhase = round.isMultiple(of: 2) ? .mounted(.healthy) : .starting(attempt: 0)
            rig.mounts.setStatus(ReviewRig.status("work", phase))
        }
        _ = await rig.state { $0.statuses["work"]?.phase == .starting(attempt: 0) }
        await ReviewRig.settle()
        #expect(fs.changesInWatched == afterLoad, "\(fs.changesInWatched - afterLoad) changes in the mount folder")
        #expect(await rig.composition.current()?.settingsIssues == [])
    }

    @Test func editedSettingsAreValidatedAgain() async throws {
        let fs = CountingFileSystem(watching: CompositionHarness.mountRoot)
        fs.inner.addDirectory(CompositionHarness.mountRoot)
        let rig = ReviewRig(fs: fs)
        await rig.composition.start()
        let elsewhere = CompositionHarness.home.appending(path: "Elsewhere", directoryHint: .isDirectory)
        fs.inner.addDirectory(elsewhere)
        fs.inner.setFailure(CocoaError(.fileWriteNoPermission),
                            for: elsewhere.appending(path: FlashDriveSettings.writeProbeName))
        try await rig.composition.saveSettings(FlashDriveSettings(mountRoot: elsewhere))
        let state = await rig.state { $0.settings.mountRoot == elsewhere }
        #expect(state?.settingsIssues == [.mountRootNotWritable])
    }

    @Test func aWakeOrNetworkEventAfterTheQuitStartedStartsNothing() async {
        let rig = ReviewRig()
        await rig.composition.start()
        await rig.composition.handle(.networkLost)
        await rig.composition.finalize()
        for event: SystemEvent in [.didWake, .networkRestored, .willSleep] { await rig.composition.handle(event) }
        let handled = rig.mounts.calls.compactMap { if case .handle(let event) = $0 { event } else { nil } }
        #expect(handled == [.networkLost])
    }

    @Test func aFailedQuarantineFixIsLogged() async {
        let rig = ReviewRig()
        rig.runner.on(argsPrefix: ["-d", "com.apple.quarantine"],
                      respond: .result(ProcessResult(exitCode: 1, stderr: Data("Operation not permitted".utf8))))
        await rig.composition.start()
        await rig.composition.runQuarantineFix(URL(fileURLWithPath: "/opt/rclone"))
        #expect(rig.log.errors.contains { $0.contains("quarantine") && $0.contains("exit 1") },
                "logged: \(rig.log.errors)")
    }
}

// MARK: - (3) The Settings window's draft is validated once per value

@Suite("Review follow-up: settings draft validation")
struct SettingsDraftValidatorTests {
    @Test func theSameDraftIsValidatedOnceAndAChangedOneAgain() async {
        let root = CompositionHarness.mountRoot
        let fs = CountingFileSystem(watching: root)
        fs.inner.addDirectory(root)
        let validator = SettingsDraftValidator(paths: AppPaths.standard(home: CompositionHarness.home), fs: fs)
        let draft = FlashDriveSettings(mountRoot: root)
        for _ in 0..<30 { #expect(await validator.issues(for: draft) == []) }
        let once = fs.changesInWatched
        #expect(once == 2, "one probe written and removed")
        var edited = draft
        edited.allowNFSFallback.toggle()
        _ = await validator.issues(for: edited)
        #expect(fs.changesInWatched == once * 2)
    }
}

// MARK: - (4) The first-run checklist opens however state and view are ordered

@Suite("Review follow-up: windows owed")
struct WindowOpenSchedulerTests {
    @Test func theStateBeforeTheOpenerOpensTheChecklistOnceTheOpenerExists() {
        var windows = WindowOpenScheduler()
        #expect(windows.stateArrived(showChecklist: true, rcloneFound: true, checklist: "checklist") == [])
        #expect(windows.stateArrived(showChecklist: true, rcloneFound: true, checklist: "checklist") == [])
        #expect(windows.openerArrived() == ["checklist"])
        #expect(windows.openerArrived() == [])
        #expect(windows.stateArrived(showChecklist: true, rcloneFound: true, checklist: "checklist") == [])
    }

    @Test func theOpenerBeforeTheStateOpensTheChecklistWithTheState() {
        var windows = WindowOpenScheduler()
        #expect(windows.openerArrived() == [])
        #expect(windows.stateArrived(showChecklist: false, rcloneFound: true, checklist: "checklist") == [])
        #expect(windows.stateArrived(showChecklist: true, rcloneFound: false, checklist: "checklist") == [])
        #expect(windows.stateArrived(showChecklist: true, rcloneFound: true, checklist: "checklist") == ["checklist"])
        #expect(windows.stateArrived(showChecklist: true, rcloneFound: true, checklist: "checklist") == [])
    }

    @Test func anyWindowAskedForBeforeTheOpenerIsOwedOnceInOrder() {
        var windows = WindowOpenScheduler()
        #expect(windows.request("quit") == [])
        #expect(windows.request("settings") == [])
        #expect(windows.request("quit") == [])
        #expect(windows.openerArrived() == ["quit", "settings"])
        #expect(windows.request("settings") == ["settings"])
    }
}

// MARK: - (6) A run record that cannot be written is a failed launch

@Suite("Review follow-up: run record")
struct RunRecordFailureTests {
    @Test func aRunRecordThatCannotBeWrittenStopsTheMountAndIsLogged() async throws {
        let log = RecordingDiagnosticLog()
        let h = MountHarness(log: log)
        let paths = AppPaths.standard(home: URL(fileURLWithPath: "/Users/tester", isDirectory: true))
        h.fs.setFailure(CocoaError(.fileWriteNoPermission), for: paths.runFile(for: "fd1"))
        await h.manager.mount("fd1")
        await h.until("backingOff after the record failed") { phase in
            guard case .backingOff(1, _, .exited(_, let summary)) = phase else { return false }
            return summary == MountSupervisor.runRecordNotWritten
        }
        let child = try #require(h.children.last)
        #expect(child.receivedSignals == [.kill])
        #expect(log.errors.contains { $0.contains("run record") && $0.contains("fd1") }, "logged: \(log.errors)")
    }
}
