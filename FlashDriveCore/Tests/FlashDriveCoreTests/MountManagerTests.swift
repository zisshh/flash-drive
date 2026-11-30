import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

// MountManager + MountSupervisor (01-architecture.md §3.5): effects run through the S0 fakes and FakeClock.

private let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
private let paths = AppPaths.standard(home: home)
private let mountRoot = home.appending(path: "FlashDrive", directoryHint: .isDirectory)
private let rclone = FakeRcloneLocator.official.url
private let umount = URL(fileURLWithPath: "/sbin/umount")
private let diskutil = URL(fileURLWithPath: "/usr/sbin/diskutil")
private func remote(_ id: RemoteID, _ name: String) -> RemoteRecord {
    RemoteRecord(id: id, displayName: name, provider: .local, autoMount: true, createdAt: FakeClock.epoch)
}

final class FakeSettingsStore: SettingsStoring {
    let current: Mutex<FlashDriveSettings>
    let changes: AsyncStream<FlashDriveSettings>
    init(_ settings: FlashDriveSettings) {
        current = Mutex(settings)
        changes = AsyncStream { _ in }
    }
    func load() async -> FlashDriveSettings { current.withLock { $0 } }
    func save(_ s: FlashDriveSettings) async throws { current.withLock { $0 = s } }
}

final class FakeMountBuilder: MountCommandBuilding {
    let routeChoice = Mutex<MountRoute?>(.nfsmount)
    let planError = Mutex<(any Error)?>(nil)
    func route(for report: FuseRuntimeReport, settings: FlashDriveSettings) -> MountRoute? { routeChoice.withLock { $0 } }
    func plan(remote: RemoteRecord, route: MountRoute, runtime: FuseRuntime?, rclone: RcloneInstall,
              settings: FlashDriveSettings, paths: AppPaths, rc: RcEndpoint, helperExecutable: URL) throws -> MountPlan {
        if let error = planError.withLock({ $0 }) { throw error }
        let point = settings.mountRoot.appending(path: remote.displayName, directoryHint: .isDirectory)
        let spec = ProcessSpec(executable: rclone.url, arguments: ["nfsmount", "\(remote.id):", point.path],
                               environment: ["RCLONE_RC_USER": rc.user, "RCLONE_RC_PASS": rc.password])
        return MountPlan(remoteID: remote.id, mountPoint: point, route: route, rc: rc, spec: spec)
    }
}

final class FakePorts: PortAllocating {
    let next = Mutex<UInt16>(50_001)
    func freeLoopbackPort() throws -> UInt16 { next.withLock { $0 += 1; return $0 - 1 } }
}

/// An rc client whose `core/pid` can be held open, to test that a poll in flight skips the next tick.
final class MountGatedRcClient: RcClienting, RcClientMaking {
    let inner = FakeRcClient()
    private let state = Mutex<(closed: Bool, calls: Int, waiters: [CheckedContinuation<Void, Never>])>((false, 0, []))
    var pidCalls: Int { state.withLock { $0.calls } }
    func close() { state.withLock { $0.closed = true } }
    func open() {
        let waiting = state.withLock { s in
            s.closed = false
            defer { s.waiters = [] }
            return s.waiters
        }
        waiting.forEach { $0.resume() }
    }
    func client(for endpoint: RcEndpoint) -> any RcClienting { self }
    func pid() async throws -> Int32 {
        await withCheckedContinuation { continuation in
            let held = state.withLock { s in
                s.calls += 1
                if s.closed { s.waiters.append(continuation) }
                return s.closed
            }
            if !held { continuation.resume() }
        }
        return try await inner.pid()
    }
    func version() async throws -> String { try await inner.version() }
    func coreStats() async throws -> CoreStats { try await inner.coreStats() }
    func vfsStats() async throws -> VfsStats { try await inner.vfsStats() }
    func vfsQueue() async throws -> [QueueItem] { try await inner.vfsQueue() }
    func setQueueExpiry(id: Int, expiry: Double) async throws { try await inner.setQueueExpiry(id: id, expiry: expiry) }
    func refresh(dirs: [String], recursive: Bool) async throws { try await inner.refresh(dirs: dirs, recursive: recursive) }
    func about(fs: String) async throws -> SpaceUsage { try await inner.about(fs: fs) }
    func quit() async throws { try await inner.quit() }
}

final class PidCounter: Sendable {
    private let value = Mutex<Int32>(7001)
    func next() -> Int32 { value.withLock { $0 += 1; return $0 - 1 } }
}

func phaseKind(_ p: MountPhase?) -> String { p.map { String(String(describing: $0).prefix { $0 != "(" }) } ?? "nil" }

/// Everything a MountManager needs, as fakes, plus helpers that drive time and the child processes.
final class MountHarness: Sendable {
    let fs = FakeFileSystem()
    let runner = FakeProcessRunner()
    let clock = FakeClock()
    let rc = FakeRcClient()
    let rcFactory: any RcClientMaking
    let builder = FakeMountBuilder()
    let locator = FakeRcloneLocator()
    let detector = FakeFuseRuntimeDetector()
    let ports = FakePorts()
    let inspector = FakeProcessInspector()
    let settings: FakeSettingsStore
    let manager: MountManager
    let pids = PidCounter()

    init(remotes: [RemoteRecord] = [remote("fd1", "Local")], rcFactory: (any RcClientMaking)? = nil,
         policy: RestartPolicy = RestartPolicy(), log: any DiagnosticLogging = RecordingDiagnosticLog()) {
        var s = FlashDriveSettings.default
        s.mountRoot = mountRoot
        settings = FakeSettingsStore(s)
        let factory = rcFactory ?? FakeRcClientFactory(fallback: rc)
        self.rcFactory = factory
        manager = MountManager(remotes: FakeRemoteStore(records: remotes), locator: locator, detector: detector,
                               builder: builder, runner: runner, rc: factory, ports: ports, settings: settings, fs: fs,
                               clock: clock, paths: paths, helperExecutable: URL(fileURLWithPath: "/Applications/FD.app/fd"),
                               policy: policy, processes: inspector, log: log)
        let filesystem = fs
        runner.on(rclone, respond: .process { [pids] in FakeRunningProcess(pid: pids.next()) })
        for tool in [umount, diskutil] {
            runner.on(tool, respond: .process { [filesystem] in
                for entry in [mountRoot.appending(path: "Local"), mountRoot.appending(path: "Two")] {
                    filesystem.removeMount(at: entry)
                }
                return FakeRunningProcess(exitCode: 0)
            })
        }
    }

    func point(_ name: String = "Local") -> URL { mountRoot.appending(path: name, directoryHint: .isDirectory) }

    func phase(_ id: RemoteID = "fd1") async -> MountPhase? { await manager.phase(of: id) }

    /// Lets every runnable task reach its next suspension point.
    func settle() async {
        for _ in 0..<300 { await Task.yield() }
    }

    @discardableResult
    func until(_ what: String, id: RemoteID = "fd1", sourceLocation: SourceLocation = #_sourceLocation,
               _ test: (MountPhase) -> Bool) async -> MountPhase? {
        for _ in 0..<5_000 {
            if let found = await phase(id), test(found) { return found }
            await Task.yield()
        }
        let last = await phase(id)
        Issue.record("\(id) never reached \(what); phase is \(String(describing: last))", sourceLocation: sourceLocation)
        return last
    }

    func until(kind: String, id: RemoteID = "fd1", sourceLocation: SourceLocation = #_sourceLocation) async {
        await until(kind, id: id, sourceLocation: sourceLocation) { phaseKind($0) == kind }
    }

    /// Like `until`, but for an effect rather than a phase: yields (no clock, no sleep) until `condition` holds.
    /// For work a spawned task does AFTER the phase changed, such as the force-unmount commands.
    @discardableResult
    func untilEffect(_ what: String, sourceLocation: SourceLocation = #_sourceLocation,
                     _ condition: () -> Bool) async -> Bool {
        for _ in 0..<5_000 {
            if condition() { return true }
            await Task.yield()
        }
        Issue.record("never saw \(what)", sourceLocation: sourceLocation)
        return false
    }

    /// Advances the clock in small steps so poll loops and timers see time pass as they would for real.
    func pass(_ seconds: Double, step: Double = 0.25) async {
        var left = seconds
        while left > 1e-9 {
            await settle()
            let move = min(step, left)
            clock.advance(by: .milliseconds(Int64((move * 1000).rounded())))
            left -= move
        }
        await settle()
    }

    /// Advances the clock until the phase kind is reached; false if `limit` seconds pass first.
    func passUntil(_ id: RemoteID = "fd1", kind: String, limit: Double, step: Double = 0.5) async -> Bool {
        var waited = 0.0
        while waited <= limit {
            if phaseKind(await phase(id)) == kind { return true }
            await pass(step, step: step)
            waited += step
        }
        return false
    }

    var children: [FakeRunningProcess] { runner.launched.filter { $0.pid >= 7001 } }

    /// mount → launch → the volume appears → mounted(.healthy). Returns the child.
    @discardableResult
    func mountUp(_ id: RemoteID = "fd1", name: String = "Local") async -> FakeRunningProcess? {
        let before = children.count
        await manager.mount(id)
        await until(kind: "starting", id: id)
        fs.addMount(MountEntry(mountedOn: point(name), from: "localhost:/\(id)", fsTypeName: "nfs"))
        await pass(0.5)
        await until(kind: "mounted", id: id)
        return children.count > before ? children.last : nil
    }

    /// Appends text to the remote's log file, as rclone would after launch.
    func log(_ text: String, id: RemoteID = "fd1") {
        let url = paths.logFile(for: id)
        fs.addFile(url, data: (fs.node(url)?.data ?? Data()) + Data(text.utf8))
    }

    func fixture(_ name: String) -> String {
        let url = Bundle.module.resourceURL!.appending(path: "Fixtures/exit-logs/\(name).jsonl")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    func ran(_ tool: URL) -> Int { runner.recorded.filter { $0.executable == tool }.count }
}

private func critical(_ msg: String) -> String { "{\"level\":\"critical\",\"msg\":\"\(msg)\"}\n" }

@Suite("MountManager")
struct MountManagerTests {
    @Test func mountsWritesTheRunRecordAndPublishesStatus() async throws {
        let h = MountHarness()
        var updates = h.manager.updates.makeAsyncIterator()
        let child = try #require(await h.mountUp())
        let spec = try #require(h.runner.recorded.last { $0.executable == rclone })
        #expect(spec.arguments.contains("fd1:"))
        let record = try #require(RunRecordStore(directory: paths.runDir, fs: h.fs).read("fd1"))
        #expect(record.pid == child.pid && record.rcPort == 50_001 && record.rcloneExecutable == rclone.path)
        #expect(h.fs.node(paths.runFile(for: "fd1"))?.posixPermissions == 0o600)
        #expect(await h.manager.rcClient(for: "fd1") != nil)
        #expect(await h.manager.statuses()["fd1"]?.route == .nfsmount)
        #expect(await h.manager.statuses()["fd1"]?.mountPoint == h.point())
        var sawMounted = false
        for _ in 0..<20 {
            guard let snapshot = await updates.next() else { break }
            if snapshot["fd1"]?.phase == .mounted(.healthy) { sawMounted = true; break }
        }
        #expect(sawMounted)
    }

    @Test func startupNeedsBothTheVolumeAndRc() async {
        let h = MountHarness()
        h.rc.configure { $0.pid = [.failure(.unreachable)] }
        await h.manager.mount("fd1")
        await h.until(kind: "starting")
        h.fs.addMount(MountEntry(mountedOn: h.point(), from: "x", fsTypeName: "nfs"))
        await h.pass(2)
        #expect(phaseKind(await h.phase()) == "starting")
        h.rc.configure { $0.pid = [.success(1)] }
        h.fs.removeMount(at: h.point())
        await h.pass(2)
        #expect(phaseKind(await h.phase()) == "starting")
        h.fs.addMount(MountEntry(mountedOn: h.point(), from: "x", fsTypeName: "nfs"))
        await h.pass(0.5)
        await h.until(kind: "mounted")
    }

    @Test(arguments: [(MountRoute.nfsmount, 20.0), (.fuseTFSKit, 60.0), (.fuseTNFS, 60.0), (.macFUSEFSKit, 60.0)])
    func startupWatchTimesOut(route: MountRoute, seconds: Double) async {
        let h = MountHarness()
        h.builder.routeChoice.withLock { $0 = route }
        h.detector.setReport(FuseRuntimeReport(installed: [FakeFuseRuntimeDetector.fuseT, FakeFuseRuntimeDetector.macFUSE],
                                               extensionState: [.fuseT: .enabled, .macFUSE: .enabled]))
        await h.manager.mount("fd1")
        await h.until(kind: "starting")
        await h.pass(seconds - 0.5, step: 0.5)
        #expect(phaseKind(await h.phase()) == "starting")
        await h.pass(1, step: 0.5)
        // SIGTERM → the fake exits 143 → backoff(.mountTimeout).
        await h.until("backingOff(mountTimeout)") { if case .backingOff(1, _, .mountTimeout) = $0 { true } else { false } }
        #expect(h.children.last?.receivedSignals == [.terminate])
    }

    @Test func stoppingEscalatesToKillAndForceUnmountAndEndsInTheExit() async throws {
        let h = MountHarness()
        let child = try #require(await h.mountUp())
        child.setExitOnSignal(.terminate, code: nil)
        h.rc.configure { $0.pid = [.failure(.unreachable)] }
        #expect(await h.passUntil(kind: "stopping", limit: 16, step: 0.25))
        await h.until("stopping(rcUnreachable)") { $0 == .stopping(next: .backoff(last: .rcUnreachable)) }
        #expect(child.receivedSignals == [.terminate])
        await h.pass(4.5)
        #expect(child.receivedSignals == [.terminate])
        await h.pass(1)
        #expect(child.receivedSignals == [.terminate, .kill])
        #expect(h.ran(diskutil) + h.ran(umount) >= 1)
        await h.until("backingOff(rcUnreachable)") { if case .backingOff(_, _, .rcUnreachable) = $0 { true } else { false } }
        #expect(RunRecordStore(directory: paths.runDir, fs: h.fs).read("fd1") == nil)
    }

    @Test func backoffTimingAndSettleCountFromTheExit() async throws {
        let h = MountHarness()
        let child = try #require(await h.mountUp())
        h.fs.removeMount(at: h.point())
        child.exit(1)
        let exitAt = h.clock.now()
        await h.until("backingOff(1, +2 s)") { $0 == .backingOff(attempt: 1, until: exitAt.addingTimeInterval(2),
                                                                   last: .exited(code: 1, summary: "")) }
        await h.pass(1.75)
        #expect(phaseKind(await h.phase()) == "backingOff")
        await h.pass(0.5)
        #expect(phaseKind(await h.phase()) == "preparing", "retry fired at +2 s, waiting for the settle")
        await h.pass(2.5)
        #expect(phaseKind(await h.phase()) == "preparing", "no launch before exit + 5 s")
        await h.pass(0.5)
        await h.until(kind: "starting")
        #expect(h.clock.now().timeIntervalSince(exitAt) >= 5)
    }

    @Test func maxAttemptsInTheWindowEndsInFailed() async {
        let h = MountHarness()
        await h.manager.mount("fd1")
        for attempt in 1...5 {
            await h.until(kind: "starting")
            h.children.last?.exit(1)
            await h.until("backingOff(\(attempt))") { if case .backingOff(attempt, _, _) = $0 { true } else { false } }
            #expect(await h.passUntil(kind: "starting", limit: 40))
        }
        h.children.last?.exit(1)
        await h.until("failed") { $0 == .failed(.exited(code: 1, summary: "")) }
    }

    @Test func portCollisionRelaunchesWithAFreshPortAndIsNotCounted() async {
        let h = MountHarness()
        await h.manager.mount("fd1")
        await h.until(kind: "starting")
        h.log(h.fixture("port-in-use"))
        h.children.last?.exit(1)
        await h.until(kind: "preparing")
        await h.pass(5.5)
        await h.until(kind: "starting")
        let ports = h.runner.recorded.filter { $0.executable == rclone }.compactMap { $0.environment["RCLONE_RC_USER"] }
        #expect(ports.count == 2 && Set(ports).count == 2, "a fresh RcEndpoint per launch")
        #expect(await h.phase() == .starting(attempt: 1), "portInUse does not count")
        h.children.last?.exit(1)
        await h.until("backingOff(1)") { if case .backingOff(1, _, _) = $0 { true } else { false } }
    }

    @Test(arguments: [UnmountReason.reconnect, .settingsChanged])
    func restartWaitsForTheSettleAfterTheRealExit(reason: UnmountReason) async throws {
        let h = MountHarness()
        let child = try #require(await h.mountUp())
        child.setExitOnSignal(.terminate, code: nil)
        await h.manager.restart("fd1", reason: reason)
        if reason == .settingsChanged {
            await h.until(kind: "draining")
            await h.pass(1)
        }
        await h.until(kind: "unmounting")
        await h.pass(3)
        h.fs.removeMount(at: h.point())
        child.exit(143)
        let exitAt = h.clock.now()
        await h.until(kind: "preparing")
        await h.pass(4.75)
        #expect(phaseKind(await h.phase()) == "preparing")
        await h.pass(0.5)
        await h.until(kind: "starting")
        #expect(h.clock.now().timeIntervalSince(exitAt) >= 5)
    }

    @Test func retryNowAlsoWaitsForTheSettle() async throws {
        let h = MountHarness()
        let child = try #require(await h.mountUp())
        h.fs.removeMount(at: h.point())
        child.exit(1)
        await h.until(kind: "backingOff")
        await h.manager.mount("fd1")
        await h.until(kind: "preparing")
        await h.pass(4.75)
        #expect(phaseKind(await h.phase()) == "preparing")
        await h.pass(0.5)
        await h.until(kind: "starting")
    }

    @Test func fuseInitRaceBacksOffFiveSecondsAndOnlyTheFourthOnwardCounts() async {
        let h = MountHarness(policy: RestartPolicy(maxAttemptsInWindow: 2))
        h.builder.routeChoice.withLock { $0 = .fuseTFSKit }
        await h.manager.mount("fd1")
        var attempts: [Int] = []
        for _ in 1...6 {
            await h.until(kind: "starting")
            h.log(h.fixture("fuse-init-race"))
            h.children.last?.exit(1)
            let exitAt = h.clock.now()
            let landed = await h.until("backingOff or failed") { ["backingOff", "failed"].contains(phaseKind($0)) }
            guard case .backingOff(let attempt, let until, .fuseInitRace) = landed else {
                #expect(landed == .failed(.fuseInitRace))
                break
            }
            #expect(until == exitAt.addingTimeInterval(5))
            attempts.append(attempt)
            #expect(await h.passUntil(kind: "starting", limit: 10))
        }
        // Races 1–3 are not in history (k stays 1); 4 and 5 count (k = 1, 2); the 6th exceeds max 2.
        #expect(attempts == [1, 1, 1, 1, 2])
        #expect(await h.phase() == .failed(.fuseInitRace))
    }

    @Test func fuseMissingBlocks() async {
        let h = MountHarness()
        await h.manager.mount("fd1")
        await h.until(kind: "starting")
        h.log(h.fixture("fuse-missing"))
        h.children.last?.exit(1)
        await h.until("blocked") { $0 == .blocked(.noFuseRuntime) }
    }

    @Test func aNameTheBuilderRefusesBlocksOnTheMountFolder() async {
        let h = MountHarness()
        h.builder.planError.withLock { $0 = MountCommandBuilderError.invalidDisplayName("..") }
        await h.manager.mount("fd1")
        let phase = await h.until("blocked") {
            if case .blocked(.mountPointUnavailable) = $0 { return true }
            return false
        }
        guard case .blocked(.mountPointUnavailable(let url, _)) = phase else { return }
        #expect(url == h.point())
        #expect(h.children.isEmpty)
    }

    @Test func unmountStuckRefusesMountUntilForced() async throws {
        let h = MountHarness()
        let child = try #require(await h.mountUp())
        child.setExitOnSignal(.terminate, code: nil)
        await h.manager.eject("fd1", waitForUploads: false, reason: .user)
        await h.until(kind: "unmounting")
        await h.pass(10.25)
        await h.until(kind: "unmountStuck")
        await h.manager.mount("fd1")
        await h.settle()
        #expect(await h.phase() == .unmountStuck(.user))
        #expect(h.children.count == 1)
        await h.manager.forceEject("fd1")
        await h.until(kind: "stopping")
        // The commands run in a task spawned when `stopping` is published: wait for that task, not for luck.
        await h.untilEffect("diskutil or umount run") { h.ran(diskutil) + h.ran(umount) >= 1 }
        #expect(h.ran(diskutil) + h.ran(umount) >= 1)
        await h.pass(5.25)
        #expect(child.receivedSignals == [.terminate, .kill])
        await h.until("unmounted") { $0 == .unmounted(lastKnownPending: 0) }
    }

    @Test func drainReappliesExpiryAndWaitsForQueueAndCounters() async throws {
        let h = MountHarness()
        _ = try #require(await h.mountUp())
        func item(_ id: Int, _ expiry: Double) -> QueueItem {
            QueueItem(name: "f\(id)", id: id, size: 1, expiry: expiry, tries: 0, delay: 5, uploading: false)
        }
        func stats(_ queued: Int, _ inProgress: Int) -> VfsStats {
            VfsStats(fs: "x", diskCache: .init(bytesUsed: 0, erroredFiles: 0, files: 0, outOfSpace: false, path: "/c",
                                               uploadsInProgress: inProgress, uploadsQueued: queued, pathMeta: "/m"))
        }
        h.rc.configure {
            $0.queue = [.success([item(1, 4)]), .success([item(1, -1e9), item(2, 5)]), .success([]), .success([])]
            $0.vfsStats = [.success(stats(2, 0)), .success(stats(1, 1)), .success(stats(0, 0))]
        }
        await h.manager.eject("fd1", waitForUploads: true, reason: .user)
        await h.until(kind: "draining")
        await h.pass(4, step: 0.5)
        let expiries = h.rc.calls.filter { if case .setQueueExpiry = $0 { true } else { false } }
        #expect(expiries.count == 2)
        #expect(Set(expiries.map { "\($0)" }) == ["setQueueExpiry(id: 1, expiry: -1000000000.0)",
                                                   "setQueueExpiry(id: 2, expiry: -1000000000.0)"])
        await h.until("unmounted") { phaseKind($0) == "unmounted" }
        #expect(h.children.last?.receivedSignals == [.terminate])
    }

    @Test func volumeVanishedNeedsTwoMissesTenSecondsApart() async throws {
        let h = MountHarness()
        _ = try #require(await h.mountUp())
        h.fs.removeMount(at: h.point())
        await h.pass(5)
        #expect(await h.phase() == .mounted(.healthy), "one miss does nothing")
        h.fs.addMount(MountEntry(mountedOn: h.point(), from: "x", fsTypeName: "nfs"))
        await h.pass(5)
        h.fs.removeMount(at: h.point())
        await h.pass(10)
        #expect(await h.phase() == .mounted(.healthy), "misses at +15 and +20 are only 5 s apart")
        await h.pass(5)
        await h.until("stopping(volumeVanished)") { phaseKind($0) == "stopping" || phaseKind($0) == "backingOff" }
        #expect(h.children.last?.receivedSignals == [.terminate])
    }

    @Test func threeFailedPidPollsMeanRcUnhealthy() async throws {
        let h = MountHarness()
        _ = try #require(await h.mountUp())
        h.rc.configure { $0.pid = [.failure(.unreachable), .failure(.unreachable), .success(1)] }
        await h.pass(20)
        #expect(await h.phase() == .mounted(.healthy), "two failures then success")
        h.rc.configure { $0.pid = [.failure(.unreachable)] }
        await h.pass(15)
        await h.until("rcUnreachable") { if case .backingOff(_, _, .rcUnreachable) = $0 { true } else { false } }
    }

    @Test func aHealthPollInFlightSkipsTheNextTick() async throws {
        let gated = MountGatedRcClient()
        let h = MountHarness(rcFactory: gated)
        _ = try #require(await h.mountUp())
        let base = gated.pidCalls
        gated.close()
        await h.pass(5)
        #expect(gated.pidCalls == base + 1)
        await h.pass(10)
        #expect(gated.pidCalls == base + 1, "ticks at +10 and +15 are skipped, not queued")
        gated.open()
        await h.pass(5)
        #expect(gated.pidCalls == base + 2)
        #expect(await h.phase() == .mounted(.healthy))
    }

    @Test func prerequisiteFailuresBlockAndRecheckRetries() async {
        let h = MountHarness()
        h.locator.setResult(.failure(.notFound(searched: [])))
        await h.manager.mount("fd1")
        await h.until("blocked(rclone)") { $0 == .blocked(.rclone(.notFound(searched: []))) }
        h.locator.setResult(.success(FakeRcloneLocator.official))
        h.builder.routeChoice.withLock { $0 = nil }
        await h.manager.recheckBlocked()
        await h.until("blocked(noFuse)") { $0 == .blocked(.noFuseRuntime) }
        h.builder.routeChoice.withLock { $0 = .fuseTFSKit }
        h.detector.setReport(FuseRuntimeReport(installed: [FakeFuseRuntimeDetector.fuseT], extensionState: [.fuseT: .disabled]))
        await h.manager.recheckBlocked()
        await h.until("blocked(extension)") { $0 == .blocked(.extensionDisabled(.fuseT)) }
        h.builder.routeChoice.withLock { $0 = .nfsmount }
        h.fs.addFile(h.point().appending(path: "mine.txt"))
        await h.manager.recheckBlocked()
        await h.until("blocked(notEmpty)") { $0 == .blocked(.mountPointNotEmpty(h.point())) }
        #expect(h.children.isEmpty)
    }

    @Test func aLaunchThatThrowsBlocks() async {
        let h = MountHarness()
        var elsewhere = FakeRcloneLocator.official
        elsewhere.url = URL(fileURLWithPath: "/opt/elsewhere/rclone")   // no fake rule: launch throws
        h.locator.setResult(.success(elsewhere))
        await h.manager.mount("fd1")
        await h.until("blocked") { if case .blocked(.rclone) = $0 { true } else { false } }
    }

    @Test func externalUnmountAndSpuriousUnmount() async throws {
        let h = MountHarness()
        let first = try #require(await h.mountUp())
        h.fs.removeMount(at: h.point())
        h.log(h.fixture("unmount-detected"))
        first.exit(0)
        await h.until("unmounted (F10)") { $0 == .unmounted(lastKnownPending: 0) }
        await h.pass(5)
        let second = try #require(await h.mountUp())
        h.log(h.fixture("unmount-detected"))
        second.exit(0)
        await h.until("backingOff(spurious) (F17)") { if case .backingOff(_, _, .spuriousUnmount) = $0 { true } else { false } }
        await h.settle()
        #expect(h.ran(umount) == 1, "the stale entry is cleared")
        #expect(h.fs.mountEntry(at: h.point()) == nil)
    }

    @Test func unmountAllStopsEveryRemoteEvenAStuckOne() async throws {
        let h = MountHarness(remotes: [remote("fd1", "Local"), remote("fd2", "Two")])
        let one = try #require(await h.mountUp("fd1"))
        let two = try #require(await h.mountUp("fd2", name: "Two"))
        two.setExitOnSignal(.terminate, code: nil)
        let manager = h.manager
        let done = Task { await manager.unmountAll(reason: .quit) }
        await h.until("unmounted", id: "fd1") { phaseKind($0) == "unmounted" }
        await h.pass(16, step: 0.5)
        await done.value
        #expect(one.receivedSignals == [.terminate])
        #expect(two.receivedSignals == [.terminate, .kill])
        #expect(phaseKind(await h.phase("fd2")) == "unmounted")
    }

    @Test func networkAndWake() async throws {
        let h = MountHarness()
        _ = try #require(await h.mountUp())
        await h.manager.handle(.networkLost)
        await h.until("offline") { $0 == .mounted(.offline) }
        await h.manager.handle(.networkRestored)
        await h.until("healthy") { $0 == .mounted(.healthy) }
        await h.manager.handle(.willSleep)
        await h.manager.handle(.didWake)
        await h.settle()
        #expect(h.rc.calls.filter { $0 == .refresh(dirs: [], recursive: false) }.count == 2)
        await h.manager.report("fd1", health: .rateLimited)
        await h.until("rateLimited") { $0 == .mounted(.rateLimited) }
    }
}
