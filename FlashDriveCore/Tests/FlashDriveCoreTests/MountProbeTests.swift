import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// The authoritative FSKit check (01 §3.2): the exact argv, and every outcome classified from a scripted probe.log
/// with stderr empty (stderr stays empty once --log-file is open). Time is a FakeClock, so nothing waits for real.
@Suite("MountProbe")
struct MountProbeTests {
    let fs = FakeFileSystem()
    let runner = FakeProcessRunner()
    let clock = FakeClock()
    let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
    let scratch = URL(fileURLWithPath: "/scratch/probe one", isDirectory: true)
    let rclone = FakeRcloneLocator.official

    var probe: MountProbe { MountProbe(runner: runner, fs: fs, clock: clock, home: home) }
    var mnt: URL { scratch.appending(path: "mnt") }
    var log: URL { scratch.appending(path: "probe.log") }

    static func jsonLine(_ level: String, _ msg: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [
            "time": "2026-11-27T10:00:00.000000+00:00", "level": level, "msg": msg, "source": "mountlib/mount.go:339",
        ])
        return String(decoding: data ?? Data(), as: UTF8.self)
    }

    static let startupInfo = jsonLine("info", "Starting rclone mount")
    static let noFuse = jsonLine("critical", "Fatal error: failed to mount FUSE fs: mount stopped before calling Init: "
                                 + "mount failed: cgofuse: cannot find FUSE")
    /// The FUSE-T start race (07 D1, 01 §3.5 fuseInitRace): the prefix WITHOUT "cannot find FUSE". Rest UNVERIFIED.
    static let initRace = jsonLine("critical", "Fatal error: failed to mount FUSE fs: mount stopped before calling Init: "
                                   + "mount failed: exit status 1")
    /// Placeholder wording: the real message is UNVERIFIED until I4 captures it (F3 fixture).
    static let disabled = jsonLine("critical", "Fatal error: failed to mount FUSE fs: the file system extension is disabled")

    /// Scripts the `rclone mount` child. `onLaunch` runs when the probe launches it (rclone writing its log, the
    /// volume appearing, ...).
    func scriptMount(once: Bool = false, _ onLaunch: @escaping @Sendable () -> FakeRunningProcess) {
        runner.on(rclone.url, argsPrefix: ["mount"], once: once, respond: .process(onLaunch))
    }

    var mountLaunches: Int { runner.recorded.filter { $0.arguments.first == "mount" }.count }

    func writeLog(_ lines: [String]) {
        fs.addFile(log, data: Data(lines.map { $0 + "\n" }.joined().utf8))
    }

    /// Runs the probe, advancing the fake clock whenever the probe sleeps. `onTick` runs before each advance.
    func run(runtime: FuseRuntime = FakeFuseRuntimeDetector.fuseT, install: RcloneInstall? = nil,
             onTick: @Sendable () -> Void = {}) async -> ProbeResult {
        let probe = self.probe
        let scratch = self.scratch
        let rclone = install ?? self.rclone
        let done = Holder<ProbeResult>()
        let task = Task {
            let result = await probe.probe(runtime: runtime, rclone: rclone, scratch: scratch)
            done.set(result)
            return result
        }
        for _ in 0..<200_000 {
            if done.value != nil { break }
            guard clock.sleeperCount > 0 else {
                await Task.yield()
                continue
            }
            // Let the probe's helper tasks (exit watcher, listing) catch up before fake time moves on.
            for _ in 0..<200 { await Task.yield() }
            guard clock.sleeperCount > 0, done.value == nil else { continue }
            onTick()
            clock.advance(by: .milliseconds(100))
        }
        if done.value == nil { task.cancel() }
        return await task.value
    }

    var elapsed: TimeInterval { clock.now().timeIntervalSince(FakeClock.epoch) }

    // MARK: - The exact §3.2 argv

    @Test func argvAndEnvironmentAreExactlyThePlannedOnes() async throws {
        let fs = self.fs
        let mnt = self.mnt
        scriptMount {
            fs.addMount(MountEntry(mountedOn: mnt, from: ":local:", fsTypeName: "fskit"))
            return FakeRunningProcess(pid: 77)
        }
        _ = await run { fs.removeMount(at: mnt) }

        let spec = try #require(runner.recorded.first)
        let s = scratch.path
        #expect(spec.executable == rclone.url)
        #expect(spec.arguments == [
            "mount", ":local:\(s)/src", "\(s)/mnt",
            "--config", "\(s)/probe.conf", "--cache-dir", "\(s)/cache",
            "-o", "backend=fskit", "--vfs-cache-mode", "off",
            "--log-file", "\(s)/probe.log", "--log-level", "INFO", "--use-json-log",
            "--log-file-max-size", "10M", "--log-file-max-backups", "3",
        ])
        #expect(!spec.arguments.contains { $0.hasPrefix("--rc") })
        #expect(!spec.arguments.contains { $0.contains(".config/rclone") || $0.contains("Library/Caches") })
        #expect(Set(spec.environment.keys) == ["HOME", "TMPDIR", "LANG", "PATH", "CGOFUSE_LIBFUSE_PATH"])
        #expect(spec.environment["CGOFUSE_LIBFUSE_PATH"] == "/usr/local/lib/libfuse-t.dylib")
        #expect(spec.environment["HOME"] == home.path)
        #expect(MountProbe.arguments(scratch: scratch) == spec.arguments)
        // The folders it mounts from, onto and caches in exist before rclone starts.
        for dir in ["src", "mnt", "cache"] { #expect(fs.isDirectory(scratch.appending(path: dir))) }
    }

    @Test func macFUSERuntimeIsSelectedThroughItsLibraryPath() async throws {
        scriptMount { FakeRunningProcess(exitCode: 1) }
        _ = await run(runtime: FakeFuseRuntimeDetector.macFUSE)
        #expect(runner.recorded.first?.environment["CGOFUSE_LIBFUSE_PATH"] == "/usr/local/lib/libfuse.2.dylib")
    }

    // MARK: - Outcomes

    @Test func okWhenTheVolumeMountsListsAndUnmountsCleanly() async {
        let fs = self.fs
        let mnt = self.mnt
        let log = self.log
        let child = Holder<FakeRunningProcess>()
        scriptMount {
            fs.addFile(log, data: Data((Self.startupInfo + "\n").utf8))
            fs.addMount(MountEntry(mountedOn: mnt, from: ":local:", fsTypeName: "fskit"))
            let process = FakeRunningProcess(pid: 77)
            child.set(process)
            return process
        }
        // rclone unmounts on SIGTERM (06 §4.4: exit 143, mount gone).
        let result = await run {
            if child.value?.receivedSignals.contains(.terminate) == true { fs.removeMount(at: mnt) }
        }
        #expect(result == .ok(fsTypeName: "fskit"))
        #expect(child.value?.receivedSignals == [.terminate])
        #expect(runner.recorded.count == 1)          // no umount fallback needed
    }

    @Test func timedOutWhenNoVolumeAppearsWithin60Seconds() async {
        let child = Holder<FakeRunningProcess>()
        scriptMount {
            let process = FakeRunningProcess(pid: 78)
            child.set(process)
            return process
        }
        let result = await run()
        #expect(result == .timedOut)
        #expect(MountProbe.timeout == .seconds(60))
        #expect(elapsed >= 60 && elapsed < 61)
        #expect(child.value?.receivedSignals == [.terminate])
    }

    @Test func aChildThatIgnoresSigtermIsKilledAfterTheGrace() async {
        let child = Holder<FakeRunningProcess>()
        scriptMount {
            let process = FakeRunningProcess(pid: 79, exitOnSignal: [.kill: 137])
            child.set(process)
            return process
        }
        #expect(await run() == .timedOut)
        #expect(child.value?.receivedSignals == [.terminate, .kill])
        #expect(elapsed >= 65 && elapsed < 66)
    }

    @Test func extensionDisabledIsClassifiedFromTheProbeLog() async {
        let fs = self.fs
        let log = self.log
        scriptMount {
            fs.addFile(log, data: Data([Self.startupInfo, Self.disabled].map { $0 + "\n" }.joined().utf8))
            return FakeRunningProcess(exitCode: 1)          // stderr empty: everything went to --log-file
        }
        guard case .extensionDisabled(let detail) = await run() else {
            Issue.record("expected .extensionDisabled")
            return
        }
        #expect(detail.contains("extension is disabled"))
        #expect(!detail.contains("Starting rclone mount"))
    }

    @Test func extensionDisabledWinsOverATimeout() async {
        let fs = self.fs
        let log = self.log
        scriptMount {
            fs.addFile(log, data: Data((Self.disabled + "\n").utf8))
            return FakeRunningProcess(pid: 80)              // hangs until SIGTERM
        }
        guard case .extensionDisabled = await run() else {
            Issue.record("expected .extensionDisabled")
            return
        }
    }

    @Test func missingRuntimeIsAFailureCarryingTheCriticalLine() async {
        let fs = self.fs
        let log = self.log
        scriptMount {
            fs.addFile(log, data: Data([Self.startupInfo, Self.noFuse].map { $0 + "\n" }.joined().utf8))
            return FakeRunningProcess(exitCode: 1)
        }
        guard case .failed(let detail) = await run() else {
            Issue.record("expected .failed")
            return
        }
        #expect(detail.contains("cgofuse: cannot find FUSE"))
        #expect(!detail.contains("Starting rclone mount"))  // only error/critical lines are summarised
        #expect(mountLaunches == 1)                        // the full "cannot find FUSE" line never re-runs
    }

    // MARK: - The FUSE-T start race: one re-run after 5 s (01 §3.2, 07 L1)

    @Test func theStartRaceIsRetriedOnceAfterFiveSeconds() async {
        let fs = self.fs
        let mnt = self.mnt
        let log = self.log
        scriptMount(once: true) {
            fs.addFile(log, data: Data((Self.initRace + "\n").utf8))
            return FakeRunningProcess(pid: 90, exitCode: 1)
        }
        scriptMount {
            fs.addMount(MountEntry(mountedOn: mnt, from: ":local:", fsTypeName: "fskit"))
            return FakeRunningProcess(pid: 91)
        }
        #expect(await run { fs.removeMount(at: mnt) } == .ok(fsTypeName: "fskit"))
        #expect(mountLaunches == 2)
        #expect(clock.sleepCalls.contains(.seconds(5)))
        #expect(elapsed >= 5)
    }

    @Test func aStartRaceThatRepeatsIsReportedAfterTheSecondRun() async {
        let fs = self.fs
        let log = self.log
        scriptMount {
            fs.addFile(log, data: Data((Self.initRace + "\n").utf8))
            return FakeRunningProcess(exitCode: 1)
        }
        guard case .failed(let detail) = await run() else {
            Issue.record("expected .failed")
            return
        }
        #expect(detail.contains("mount stopped before calling Init"))
        #expect(mountLaunches == 2)
    }

    @Test func plainTextStderrIsUsedWhenThereIsNoLog() async {
        scriptMount { FakeRunningProcess(stderr: ["Error: unknown flag: --bogus"], exitCode: 2) }
        guard case .failed(let detail) = await run() else {
            Issue.record("expected .failed")
            return
        }
        #expect(detail.contains("unknown flag: --bogus"))
    }

    @Test func exitWithNothingLoggedStillExplainsItself() async {
        scriptMount { FakeRunningProcess(exitCode: 1) }
        guard case .failed(let detail) = await run() else {
            Issue.record("expected .failed")
            return
        }
        #expect(detail.contains("exit 1") || detail.contains("code 1"), "detail: \(detail)")
    }

    @Test func failureDetailIsRedacted() async {
        let fs = self.fs
        let log = self.log
        let leak = Self.jsonLine("error", "Setting --rc-pass \"FIXTURE-SECRET-1\" from environment variable RCLONE_RC_PASS")
        scriptMount {
            fs.addFile(log, data: Data((leak + "\n").utf8))
            return FakeRunningProcess(exitCode: 1)
        }
        guard case .failed(let detail) = await run() else {
            Issue.record("expected .failed")
            return
        }
        #expect(!detail.contains("FIXTURE-SECRET-1"))
    }

    @Test func aStaleProbeLogFromAnEarlierRunIsIgnored() async {
        writeLog([Self.disabled])                           // left over in the scratch folder
        let fs = self.fs
        let mnt = self.mnt
        scriptMount {
            fs.addMount(MountEntry(mountedOn: mnt, from: ":local:", fsTypeName: "fskit"))
            return FakeRunningProcess(pid: 81)
        }
        #expect(await run { fs.removeMount(at: mnt) } == .ok(fsTypeName: "fskit"))
    }

    @Test func listingFailureIsAFailure() async {
        let fs = self.fs
        let mnt = self.mnt
        scriptMount {
            fs.addMount(MountEntry(mountedOn: mnt, from: ":local:", fsTypeName: "fskit"))
            fs.setFailure(CocoaError(.fileReadNoPermission), for: mnt)
            return FakeRunningProcess(pid: 82)
        }
        let result = await run(onTick: { fs.removeMount(at: mnt) })
        guard case .failed(let detail) = result else {
            Issue.record("expected .failed, got \(result)")
            return
        }
        #expect(detail.contains("list"))
    }

    @Test func aVolumeLeftMountedIsUnmountedAndReported() async throws {
        let fs = self.fs
        let mnt = self.mnt
        scriptMount {
            fs.addMount(MountEntry(mountedOn: mnt, from: ":local:", fsTypeName: "fskit"))
            return FakeRunningProcess(pid: 83)
        }
        runner.on(URL(fileURLWithPath: "/sbin/umount"), respond: .result(ProcessResult(exitCode: 0)))
        guard case .failed(let detail) = await run() else {
            Issue.record("expected .failed")
            return
        }
        #expect(detail.contains("stayed mounted"))
        let umount = try #require(runner.recorded.last)
        #expect(umount.executable == URL(fileURLWithPath: "/sbin/umount"))
        #expect(umount.arguments == [mnt.path])
    }

    @Test func launchFailureIsAFailure() async {
        runner.on(rclone.url, argsPrefix: ["mount"], respond: .failure(.launchFailed("Operation not permitted")))
        guard case .failed(let detail) = await run() else {
            Issue.record("expected .failed")
            return
        }
        #expect(detail.contains("Operation not permitted"))
    }

    @Test func aBuildWithoutMountSupportIsNotLaunched() async {
        var install = rclone
        install.goTags = []
        install.supportsMount = false
        guard case .failed = await run(install: install) else {
            Issue.record("expected .failed")
            return
        }
        #expect(runner.recorded.isEmpty)
    }
}

/// A thread-safe slot that escaping @Sendable closures can share (a Mutex itself cannot be captured).
private final class Holder<Value: Sendable>: Sendable {
    private let slot = Mutex<Value?>(nil)
    var value: Value? { slot.withLock { $0 } }
    func set(_ value: Value) { slot.withLock { $0 = value } }
}
