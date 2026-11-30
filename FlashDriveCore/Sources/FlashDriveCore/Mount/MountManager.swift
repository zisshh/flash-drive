import Foundation
import Synchronization

/// Owns one `MountSupervisor` per remote and turns `MountManaging` calls into reducer events (01-architecture.md
/// §3.5 "Who produces each event"). Each supervisor runs at most one rclone, and only a real process exit
/// leaves the phases in which one may be running.
public actor MountManager: MountManaging {
    let env: MountEnvironment
    nonisolated let hub = MountStatusHub()
    private var supervisors: [RemoteID: MountSupervisor] = [:]

    /// The §9 S4 initialiser, plus `processes` (orphan liveness, F15), which defaults to the real inspector.
    public init(remotes: any RemoteStoring, locator: any RcloneLocating, detector: any FuseRuntimeDetecting,
                builder: any MountCommandBuilding, runner: any ProcessRunning, rc: any RcClientMaking,
                ports: any PortAllocating, settings: any SettingsStoring, fs: any FileSystemProbing, clock: any Clock,
                paths: AppPaths, helperExecutable: URL, policy: RestartPolicy = .init(),
                processes: any ProcessInspecting = SystemProcessInspector(),
                log: any DiagnosticLogging = SystemDiagnosticLog(category: "mount")) {
        env = MountEnvironment(remotes: remotes, locator: locator, detector: detector, builder: builder, runner: runner,
                               rc: rc, ports: ports, settings: settings, fs: fs, clock: clock, paths: paths,
                               helperExecutable: helperExecutable, policy: policy, processes: processes, log: log)
    }

    /// A new stream per access. It starts with the current snapshot, then one snapshot per change
    /// (`bufferingNewest(16)`).
    public nonisolated var updates: AsyncStream<[RemoteID: MountStatus]> { hub.stream() }

    public func statuses() async -> [RemoteID: MountStatus] {
        await refreshRemotes()
        return hub.snapshot
    }

    public func mount(_ id: RemoteID) async { await supervisor(id)?.send(.mountRequested) }

    public func eject(_ id: RemoteID, waitForUploads: Bool, reason: UnmountReason) async {
        await supervisor(id)?.send(.ejectRequested(wait: waitForUploads, reason: reason))
    }

    public func forceEject(_ id: RemoteID) async { await supervisor(id)?.send(.forceRequested) }

    /// No drain (callers drain first). Returns once no remote has a process left and no force-unmount or stale-mount
    /// command is still running: a stuck unmount is forced, and the reducer's own timers bound every wait (10 s
    /// unmount watch, then 5 s to SIGKILL; each command 15 s).
    public func unmountAll(reason: UnmountReason) async {
        let all = Array(supervisors.values)
        for each in all { await each.send(.ejectRequested(wait: false, reason: reason)) }
        await withTaskGroup(of: Void.self) { group in
            for each in all {
                group.addTask {
                    await each.waitUntil { phase, running in !running || phase.isUnmountStuck }
                    if await each.phase.isUnmountStuck { await each.send(.forceRequested) }
                    await each.waitUntil { phase, running in !running && !phase.mayRunProcess }
                    await each.waitForUnmountCommands()
                }
            }
        }
    }

    public func restart(_ id: RemoteID, reason: UnmountReason) async {
        await supervisor(id)?.send(.restartRequested(reason: reason, wait: reason == .settingsChanged))
    }

    public func recheckBlocked() async {
        for each in supervisors.values { await each.send(.environmentChanged) }
    }

    public func rcClient(for id: RemoteID) async -> (any RcClienting)? { await supervisors[id]?.activeRcClient }

    public func report(_ id: RemoteID, health: MountHealth) async {
        await supervisors[id]?.send(.healthReported(health))
    }

    public func handle(_ event: SystemEvent) async {
        for each in supervisors.values {
            switch event {
            case .willSleep: break
            case .didWake: await each.wake()
            case .networkLost: await each.send(.networkLost)
            case .networkRestored: await each.send(.networkRestored)
            }
        }
    }

    /// F15: for each `run/<id>.json` left by a crash, stop the rclone if its pid is alive AND still runs the
    /// recorded executable (`core/quit` with the stored credentials, else SIGTERM; SIGKILL after 10 s), clear a
    /// stale mount, and remove the record. Nothing is adopted: the caller (S9) auto-mounts afterwards.
    public func adoptOrCleanOrphans() async {
        let store = env.records
        for url in store.unreadable() { try? env.fs.removeItem(url) }
        var orphans: [RunRecord] = []
        for record in store.all() where await supervisors[record.remoteID]?.isRunning != true {
            orphans.append(record)
        }
        let cleaner = OrphanCleaner(env: env)
        await withTaskGroup(of: Void.self) { group in
            for record in orphans { group.addTask { await cleaner.clean(record) } }
        }
    }

    // MARK: - Internals

    /// The current phase, without listing remotes (tests).
    func phase(of id: RemoteID) async -> MountPhase? { await supervisors[id]?.phase }

    private func supervisor(_ id: RemoteID) async -> MountSupervisor? {
        if let existing = supervisors[id] { return existing }
        await refreshRemotes()
        return supervisors[id]
    }

    /// Adds a supervisor for every listed remote that has none.
    private func refreshRemotes() async {
        guard let listed = try? await env.remotes.list() else { return }
        let settings = await env.settings.load()
        for record in listed where supervisors[record.id] == nil {
            let point = settings.mountRoot.appending(path: record.displayName, directoryHint: .isDirectory)
            let made = MountSupervisor(remote: record, mountPoint: point, env: env) { [hub] in hub.update($0) }
            supervisors[record.id] = made
            hub.update(MountStatus(remoteID: record.id, phase: .unmounted(lastKnownPending: 0), mountPoint: point))
        }
    }
}

/// Everything a supervisor needs, shared by all of them.
struct MountEnvironment: Sendable {
    let remotes: any RemoteStoring
    let locator: any RcloneLocating
    let detector: any FuseRuntimeDetecting
    let builder: any MountCommandBuilding
    let runner: any ProcessRunning
    let rc: any RcClientMaking
    let ports: any PortAllocating
    let settings: any SettingsStoring
    let fs: any FileSystemProbing
    let clock: any Clock
    let paths: AppPaths
    let helperExecutable: URL
    let policy: RestartPolicy
    let processes: any ProcessInspecting
    let log: any DiagnosticLogging

    var mountGuard: MountPointGuard { MountPointGuard(fs: fs, runner: runner) }
    var records: RunRecordStore { RunRecordStore(directory: paths.runDir, fs: fs) }
    var classifier: ExitClassifier { ExitClassifier(fs: fs) }
}

/// The `checkPrerequisites` effect, minus the settle wait (which the supervisor owns).
struct PrerequisiteCheck: Sendable {
    let env: MountEnvironment
    let remote: RemoteRecord

    /// The plan or the blocking prerequisite, and whether a stale mount was found (and cleared or not).
    func run() async -> (result: Result<MountPlan, Prerequisite>, foundStale: Bool) {
        let settings = await env.settings.load()
        let install: RcloneInstall
        switch await env.locator.locate(override: settings.rclonePathOverride) {
        case .success(let found): install = found
        case .failure(let problem): return (.failure(.rclone(problem)), false)
        }
        let report = await env.detector.detect()
        guard let route = env.builder.route(for: report, settings: settings) else { return (.failure(.noFuseRuntime), false) }
        let runtime = Self.runtime(for: route, in: report)
        if route != .nfsmount {
            guard let runtime else { return (.failure(.noFuseRuntime), false) }
            let fskit = route == .fuseTFSKit || route == .macFUSEFSKit
            if fskit, report.extensionState[runtime.kind] == .disabled {
                return (.failure(.extensionDisabled(runtime.kind)), false)
            }
            if !install.supportsMount { return (.failure(.rclone(.homebrewBuild(install.url))), false) }
        }
        let plan: MountPlan
        do {
            let endpoint = try RcEndpoint.random(portAllocator: env.ports)
            plan = try env.builder.plan(remote: remote, route: route, runtime: runtime, rclone: install, settings: settings,
                                        paths: env.paths, rc: endpoint, helperExecutable: env.helperExecutable)
        } catch MountCommandBuilderError.invalidDisplayName {
            let point = settings.mountRoot.appending(path: remote.displayName, directoryHint: .isDirectory)
            return (.failure(.mountPointUnavailable(point, detail: "the name can't be used as a folder name")), false)
        } catch {
            return (.failure(.rclone(.unrunnable(install.url, detail: "could not prepare the mount: \(error)"))), false)
        }
        let foundStale = env.fs.mountEntry(at: plan.mountPoint) != nil
        switch await env.mountGuard.check(plan.mountPoint) {
        case .success: return (.success(plan), foundStale)
        case .failure(let problem): return (.failure(problem), foundStale)
        }
    }

    /// c1/c1n run on FUSE-T and c2 on macFUSE; route a needs no runtime.
    static func runtime(for route: MountRoute, in report: FuseRuntimeReport) -> FuseRuntime? {
        switch route {
        case .nfsmount: nil
        case .fuseTFSKit, .fuseTNFS: report.installed.first { $0.kind == .fuseT }
        case .macFUSEFSKit: report.installed.first { $0.kind == .macFUSE }
        }
    }
}

/// F15 cleanup of one run record.
struct OrphanCleaner: Sendable {
    let env: MountEnvironment
    static let quitWait: Duration = .seconds(10)
    static let killWait: Duration = .seconds(5)
    static let pollEvery: Duration = .milliseconds(250)

    func clean(_ record: RunRecord) async {
        let procs = env.processes
        let pid = record.pid
        if procs.isAlive(pid), let running = procs.executablePath(of: pid), Self.samePath(running, record.rcloneExecutable) {
            let quit: Void? = try? await env.rc.client(for: record.endpoint).quit()
            if quit == nil { _ = procs.signal(pid, .terminate) }
            if await !waitForExit(pid, within: Self.quitWait) {
                _ = procs.signal(pid, .kill)
                _ = await waitForExit(pid, within: Self.killWait)
            }
        }
        let point = URL(fileURLWithPath: record.mountPoint, isDirectory: true)
        if env.fs.mountEntry(at: point) != nil { _ = await env.mountGuard.clearStale(point) }
        env.records.delete(record.remoteID)
    }

    func waitForExit(_ pid: Int32, within limit: Duration) async -> Bool {
        let deadline = env.clock.now().addingTimeInterval(seconds(limit))
        while env.processes.isAlive(pid) {
            if env.clock.now() >= deadline { return false }
            do { try await env.clock.sleep(for: Self.pollEvery) } catch { return false }
        }
        return true
    }

    static func samePath(_ lhs: String, _ rhs: String) -> Bool {
        URL(fileURLWithPath: lhs).standardizedFileURL.path == URL(fileURLWithPath: rhs).standardizedFileURL.path
    }
}

/// The latest status per remote, fanned out to every `updates` stream.
final class MountStatusHub: Sendable {
    private struct State {
        var statuses: [RemoteID: MountStatus] = [:]
        var sinks: [UUID: AsyncStream<[RemoteID: MountStatus]>.Continuation] = [:]
    }

    private let state = Mutex(State())

    var snapshot: [RemoteID: MountStatus] { state.withLock { $0.statuses } }

    func stream() -> AsyncStream<[RemoteID: MountStatus]> {
        let (stream, sink) = AsyncStream.makeStream(of: [RemoteID: MountStatus].self, bufferingPolicy: .bufferingNewest(16))
        let key = UUID()
        state.withLock { s in
            s.sinks[key] = sink
            sink.yield(s.statuses)
        }
        sink.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.sinks.removeValue(forKey: key) }
        }
        return stream
    }

    func update(_ status: MountStatus) {
        state.withLock { s in
            guard s.statuses[status.remoteID] != status else { return }
            s.statuses[status.remoteID] = status
            for sink in s.sinks.values { sink.yield(s.statuses) }
        }
    }
}

extension MountPhase {
    /// Phases in which an rclone process of ours may be running.
    var mayRunProcess: Bool {
        switch self {
        case .starting, .mounted, .draining, .unmounting, .unmountStuck, .stopping: true
        case .unmounted, .blocked, .preparing, .backingOff, .failed: false
        }
    }

    var isUnmountStuck: Bool {
        if case .unmountStuck = self { return true }
        return false
    }

    /// Two phases have the same kind when only their associated values differ.
    func sameKind(as other: MountPhase) -> Bool {
        switch (self, other) {
        case (.unmounted, .unmounted), (.blocked, .blocked), (.preparing, .preparing), (.starting, .starting),
             (.mounted, .mounted), (.draining, .draining), (.unmounting, .unmounting), (.unmountStuck, .unmountStuck),
             (.stopping, .stopping), (.backingOff, .backingOff), (.failed, .failed):
            true
        default:
            false
        }
    }
}
