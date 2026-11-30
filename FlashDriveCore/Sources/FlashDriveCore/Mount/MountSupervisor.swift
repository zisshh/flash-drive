import Foundation
import Synchronization

/// Runs and watches the one rclone mount process of one remote (01-architecture.md §3.5).
///
/// Every event goes through `send`, which runs `reduceMount` and then the effects, with no suspension in between,
/// so events are handled one at a time in order. Effects that wait (prerequisites, watches, polls, timers,
/// unmount commands) run in tasks held in named slots. Each task carries a token, and its result is dropped
/// unless the slot still holds that token. Starting a slot cancels its previous task, and the timer slots are
/// cancelled whenever the phase kind changes, so a late timer never reaches the reducer.
actor MountSupervisor {
    enum Slot: Hashable, CaseIterable {
        case prerequisites, startupWatch, stopWatch, unmountWatch, retry
        case health, healthPoll, drain, flush, refresh, forceUnmount, clearStale, output, exitWatch
    }

    /// Cancelled on every change of phase kind.
    static let phaseTimers: [Slot] = [.prerequisites, .startupWatch, .stopWatch, .unmountWatch, .retry]
    static let startupPollEvery: Duration = .milliseconds(250)
    static let forceTimeout: Duration = .seconds(15)
    /// `volumeVanished` needs two misses at least this far apart while rc answers (07 D2).
    static let vanishedAfter: TimeInterval = 10
    static let pidFailuresForUnhealthy = 3

    let remote: RemoteRecord
    let env: MountEnvironment
    let publish: @Sendable (MountStatus) -> Void

    private(set) var phase: MountPhase = .unmounted(lastKnownPending: 0)
    private(set) var mountPoint: URL
    private var route: MountRoute?
    private var published: MountStatus?

    // Restart accounting (§3.5 definitions).
    private var history: [Date] = []
    private var uncountedRaces: [Date] = []
    private var lastExitAt: Date?
    private var lastKnownPending = 0

    // The running process, if any.
    private var plan: MountPlan?
    private var child: (any RunningProcess)?
    private var rc: (any RcClienting)?
    private var runID = 0
    /// The run whose record could not be written; its exit is reported as `runRecordNotWritten`.
    private var recordFailedRun: Int?
    private var logOffset: Int64 = 0

    // Health poller state.
    private var pidFailures = 0
    private var firstMissAt: Date?
    private var healthPollBusy = false

    private var slots: [Slot: (token: Int, task: Task<Void, Never>)] = [:]
    private var nextToken = 0
    private var inbox: [MountEvent] = []
    private var handling = false
    private var waiters: [(test: @Sendable (MountPhase, Bool) -> Bool, resume: CheckedContinuation<Void, Never>)] = []

    init(remote: RemoteRecord, mountPoint: URL, env: MountEnvironment,
         publish: @escaping @Sendable (MountStatus) -> Void) {
        self.remote = remote
        self.mountPoint = mountPoint
        self.env = env
        self.publish = publish
    }

    var isRunning: Bool { child != nil }

    /// The rc client, while the volume is up.
    var activeRcClient: (any RcClienting)? {
        switch phase {
        case .mounted, .draining: rc
        default: nil
        }
    }

    // MARK: - Events

    func send(_ event: MountEvent) {
        inbox.append(event)
        guard !handling else { return }
        handling = true
        while !inbox.isEmpty { handle(inbox.removeFirst()) }
        handling = false
        let status = MountStatus(remoteID: remote.id, phase: phase, mountPoint: mountPoint, route: route)
        if status != published {
            published = status
            publish(status)
        }
        let running = child != nil
        let ready = waiters.filter { $0.test(phase, running) }
        waiters.removeAll { $0.test(phase, running) }
        ready.forEach { $0.resume.resume() }
    }

    /// Suspends until `test(phase, processRunning)` holds.
    func waitUntil(_ test: @escaping @Sendable (MountPhase, Bool) -> Bool) async {
        if test(phase, child != nil) { return }
        await withCheckedContinuation { waiters.append((test, $0)) }
    }

    /// Suspends until no force-unmount or stale-mount command is in flight. Both run after the phase has moved on
    /// (a `processExited` with the mount still present lands in `unmounted` and only then clears the entry), so a
    /// caller that waits for the phase alone can see the mount and the `umount`/`diskutil` still running.
    func waitForUnmountCommands() async {
        var awaited: Set<Task<Void, Never>> = []
        while let task = [Slot.forceUnmount, .clearStale].compactMap({ slots[$0]?.task }).first(where: { !awaited.contains($0) }) {
            awaited.insert(task)
            await task.value
        }
    }

    /// `handle(.didWake)`: the reducer's refresh, plus an immediate health poll with the usual debounce (07 D2).
    func wake() {
        send(.wake)
        if case .mounted = phase, slots[.health] != nil { healthTick(token: nil) }
    }

    private func handle(_ event: MountEvent) {
        let now = env.clock.now()
        let before = phase
        let (after, effects) = reduceMount(before, event, now: now, history: history, policy: env.policy)
        countAttempt(from: before, to: after, event: event, now: now)
        if !after.sameKind(as: before) { cancel(Self.phaseTimers) }
        phase = after
        for effect in effects { run(effect, now: now) }
    }

    /// §3.5: `now` joins `history` on entering `backingOff`, except the first `uncountedInitRaces` FUSE-T init
    /// races in the window; a `mountPointMissing` exit counts too.
    private func countAttempt(from before: MountPhase, to after: MountPhase, event: MountEvent, now: Date) {
        let start = now.addingTimeInterval(-seconds(env.policy.window))
        history.removeAll { $0 <= start }
        uncountedRaces.removeAll { $0 <= start }
        if case .backingOff(_, _, let last) = after, !before.sameKind(as: after) {
            if last == .fuseInitRace, uncountedRaces.count < env.policy.uncountedInitRaces {
                uncountedRaces.append(now)
            } else {
                history.append(now)
            }
        }
        if case .processExited(let report) = event, report.cause == .mountPointMissing,
           before.sameKind(as: .starting(attempt: 0)) || before.sameKind(as: .mounted(.healthy)) {
            history.append(now)
        }
    }

    // MARK: - Effects

    private func run(_ effect: MountEffect, now: Date) {
        switch effect {
        case .checkPrerequisites: startPrerequisites()
        case .launch(let next): launch(next)
        case .writeRunRecord: writeRunRecord(now: now)
        case .deleteRunRecord: env.records.delete(remote.id)
        case .startStartupWatch(let timeout): startStartupWatch(timeout)
        case .startHealthPolling(let every): startHealth(every)
        case .stopHealthPolling: cancel([.health, .healthPoll])
        case .flushQueueNow: startFlush()
        case .startDrainPolling(let every): startDrain(every)
        case .stopDrainPolling: cancel([.drain, .flush])
        case .signal(let sig): child?.signal(sig)
        default: runStopping(effect, now: now)
        }
    }

    /// The stop, unmount and retry effects.
    private func runStopping(_ effect: MountEffect, now: Date) {
        switch effect {
        case .startStopWatch(let timeout): startTimer(.stopWatch, after: timeout, fire: .stopWatchFired)
        case .startUnmountWatch(let timeout): startTimer(.unmountWatch, after: timeout, fire: .unmountTimedOut)
        case .forceUnmount: startForceUnmount()
        case .clearStaleMount: startClearStale()
        case .scheduleRetry(let date):
            startTimer(.retry, after: .milliseconds(Int64((date.timeIntervalSince(now) * 1000).rounded(.up))),
                       fire: .retryTimerFired)
        case .cancelRetry: cancel([.retry])
        case .refreshRoot: startRefresh()
        default: assertionFailure("\(effect) belongs to run(_:now:)")
        }
    }

    private func launch(_ next: MountPlan) {
        plan = next
        mountPoint = next.mountPoint
        route = next.route
        logOffset = env.fs.fileSize(env.paths.logFile(for: remote.id)) ?? 0
        let process: any RunningProcess
        do {
            process = try env.runner.launch(next.spec)
        } catch {
            let problem: RcloneProblem = if case ProcessError.executableMissing(let url) = error {
                .notFound(searched: [url])
            } else {
                .unrunnable(next.spec.executable, detail: "\(error)")
            }
            send(.prerequisiteFailed(.rclone(problem)))
            return
        }
        runID += 1
        child = process
        rc = env.rc.client(for: next.rc)
        pidFailures = 0
        firstMissAt = nil
        let run = runID
        let stderr = LineBuffer()
        spawn(.output) { _ in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for await line in process.stderrLines { stderr.append(line) } }
                group.addTask { for await _ in process.stdoutLines {} }
            }
        }
        spawn(.exitWatch) { _ in
            let code = await process.waitForExit()
            await self.processDidExit(run: run, code: code, stderr: stderr)
        }
        send(.launched(pid: process.pid))
    }

    private func processDidExit(run: Int, code: Int32, stderr: LineBuffer) {
        guard run == runID, child != nil else { return }
        child = nil
        rc = nil
        lastExitAt = env.clock.now()
        var report = env.classifier.report(code: code, logFile: env.paths.logFile(for: remote.id), fromOffset: logOffset,
                                           stderr: stderr.lines, mountStillPresent: env.fs.mountEntry(at: mountPoint) != nil,
                                           lastKnownPending: lastKnownPending)
        if recordFailedRun == run {
            recordFailedRun = nil
            report = ExitReport(code: code == 0 ? 1 : code, cause: .other, logSummary: Self.runRecordNotWritten,
                                mountStillPresent: report.mountStillPresent, lastKnownPending: report.lastKnownPending)
        }
        send(.processExited(report))
    }

    /// The failure summary of a launch whose run record could not be written.
    static let runRecordNotWritten = "FlashDrive couldn't record the running mount, so it stopped it."

    private func writeRunRecord(now: Date) {
        guard let current = plan, let process = child else { return }
        // The resolved path, so a later launch can tell this rclone from any other process reusing the pid.
        let executable = env.processes.executablePath(of: process.pid) ?? current.spec.executable.path
        do {
            try env.records.write(RunRecord(remoteID: remote.id, pid: process.pid, rcPort: current.rc.port,
                                            rcUser: current.rc.user, rcPassword: current.rc.password,
                                            rcloneExecutable: executable, mountPoint: current.mountPoint.path,
                                            route: current.route, startedAt: now))
        } catch {
            // Without the record, an rclone left behind by a crash could never be recognised and cleaned up (F15),
            // so this launch fails: the child is stopped at once (it has only just started) and its exit is
            // reported as a failed launch, retried with backoff like any other.
            env.log.error("run record for \(remote.id) could not be written (\(error.localizedDescription)); "
                          + "stopping its rclone, pid \(process.pid)")
            recordFailedRun = runID
            process.signal(.kill)
        }
    }

    // MARK: - Slots

    private func spawn(_ slot: Slot, _ body: @escaping @Sendable (Int) async -> Void) {
        slots[slot]?.task.cancel()
        nextToken += 1
        let token = nextToken
        slots[slot] = (token, Task { await body(token) })
    }

    private func cancel(_ which: [Slot]) {
        for slot in which {
            slots[slot]?.task.cancel()
            slots[slot] = nil
        }
        if which.contains(.healthPoll) { healthPollBusy = false }
    }

    private func isCurrent(_ slot: Slot, _ token: Int) -> Bool { slots[slot]?.token == token }

    /// Sends `event` if `token` still owns `slot`, and frees the slot.
    private func deliver(_ event: MountEvent, slot: Slot, token: Int) {
        guard isCurrent(slot, token) else { return }
        slots[slot] = nil
        send(event)
    }

    private func startTimer(_ slot: Slot, after delay: Duration, fire: MountEvent) {
        let clock = env.clock
        spawn(slot) { token in
            if delay > .zero {
                do { try await clock.sleep(for: delay) } catch { return }
            }
            await self.deliver(fire, slot: slot, token: token)
        }
    }
}

// MARK: - Prerequisites, startup, cleanup

extension MountSupervisor {
    /// Waits for any unmount command in flight, checks, then holds the result until `lastExitAt + settle`
    /// (07 D1), counted from the real exit or the end of a stale-mount clear, never from SIGTERM.
    private func startPrerequisites() {
        let check = PrerequisiteCheck(env: env, remote: remote)
        let pending = [slots[.forceUnmount]?.task, slots[.clearStale]?.task].compactMap { $0 }
        let clock = env.clock
        spawn(.prerequisites) { token in
            for task in pending { await task.value }
            let (result, foundStale) = await check.run()
            if let deadline = await self.settleDeadline(foundStale: foundStale) {
                let wait = deadline.timeIntervalSince(clock.now())
                if wait > 0 {
                    do { try await clock.sleep(for: .milliseconds(Int64((wait * 1000).rounded(.up)))) } catch { return }
                }
            }
            switch result {
            case .success(let next): await self.deliver(.prerequisitesOK(next), slot: .prerequisites, token: token)
            case .failure(let problem): await self.deliver(.prerequisiteFailed(problem), slot: .prerequisites, token: token)
            }
        }
    }

    private func settleDeadline(foundStale: Bool) -> Date? {
        if foundStale { lastExitAt = env.clock.now() }
        return lastExitAt?.addingTimeInterval(seconds(env.policy.settleAfterUnmount))
    }

    /// `startupConfirmed` needs the volume in the mount table AND rc answering `core/pid` (06 §6 item 2).
    private func startStartupWatch(_ timeout: Duration) {
        guard let client = rc else { return }
        let fs = env.fs
        let clock = env.clock
        let point = mountPoint
        let deadline = clock.now().addingTimeInterval(seconds(timeout))
        spawn(.startupWatch) { token in
            while true {
                if fs.mountEntry(at: point) != nil, (try? await client.pid()) != nil {
                    await self.deliver(.startupConfirmed, slot: .startupWatch, token: token)
                    return
                }
                if clock.now() >= deadline {
                    await self.deliver(.startTimedOut, slot: .startupWatch, token: token)
                    return
                }
                do { try await clock.sleep(for: Self.startupPollEvery) } catch { return }
            }
        }
    }

    /// `diskutil unmount force`, then `/sbin/umount` if the entry is still there.
    private func startForceUnmount() {
        let runner = env.runner
        let fs = env.fs
        let point = mountPoint
        spawn(.forceUnmount) { token in
            let commands = [(MountPointGuard.diskutil, ["unmount", "force", point.path]), (MountPointGuard.umount, [point.path])]
            for (executable, arguments) in commands where fs.mountEntry(at: point) != nil {
                let spec = ProcessSpec(executable: executable, arguments: arguments,
                                       environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"])
                _ = try? await runner.run(spec, stdin: nil, timeout: Self.forceTimeout)
            }
            await self.unmountCommandFinished(slot: .forceUnmount, token: token)
        }
    }

    private func startClearStale() {
        let guardian = env.mountGuard
        let point = mountPoint
        spawn(.clearStale) { token in
            _ = await guardian.clearStale(point)
            await self.unmountCommandFinished(slot: .clearStale, token: token)
        }
    }

    private func unmountCommandFinished(slot: Slot, token: Int) {
        guard isCurrent(slot, token) else { return }
        slots[slot] = nil
        lastExitAt = env.clock.now()
    }

    private func startRefresh() {
        guard let client = rc else { return }
        spawn(.refresh) { _ in try? await client.refresh(dirs: [], recursive: false) }
    }
}

// MARK: - Health and drain polling

extension MountSupervisor {
    private func startHealth(_ every: Duration) {
        pidFailures = 0
        firstMissAt = nil
        let clock = env.clock
        let start = clock.now()
        spawn(.health) { token in
            // A fixed schedule (start + n × every), so a slow tick never shifts the ones after it.
            var tick = 1.0
            while true {
                let wait = start.addingTimeInterval(tick * seconds(every)).timeIntervalSince(clock.now())
                if wait > 0 {
                    do { try await clock.sleep(for: .milliseconds(Int64((wait * 1000).rounded(.up)))) } catch { return }
                }
                tick += 1
                await self.healthTick(token: token)
            }
        }
    }

    /// One poll: `core/pid`, `mountEntry(at:)` (never a stat into the volume) and the upload counters. A poll
    /// still in flight makes this tick skip, not queue (08 D5). `token` nil = the wake check.
    private func healthTick(token: Int?) {
        if let token, !isCurrent(.health, token) { return }
        guard !healthPollBusy, let client = rc else { return }
        healthPollBusy = true
        let fs = env.fs
        let point = mountPoint
        let route = route
        spawn(.healthPoll) { pollToken in
            let answered = (try? await client.pid()) != nil
            let present = fs.mountEntry(at: point) != nil
            let counters = (try? await client.vfsStats())?.diskCache
            var pending = counters.map { $0.uploadsQueued + $0.uploadsInProgress }
            // Held-back Finder helper files never upload, so they are not pending: a quit with only them left gives
            // the cache back (`CacheJanitor.reclaim`). The queue is read only then; unread, they count (safe).
            if let disk = counters, (pending ?? 0) > 0, FinderHelperFiles.heldBack(on: route),
               let queue = try? await client.vfsQueue() {
                pending = FinderHelperFiles.pendingFiles(queue: queue, disk: disk, route: route)
            }
            await self.healthResult(answered: answered, present: present, pending: pending, token: pollToken)
        }
    }

    private func healthResult(answered: Bool, present: Bool, pending: Int?, token: Int) {
        guard isCurrent(.healthPoll, token) else { return }
        slots[.healthPoll] = nil
        healthPollBusy = false
        if let pending { lastKnownPending = pending }
        if answered {
            pidFailures = 0
        } else {
            pidFailures += 1
            if pidFailures >= Self.pidFailuresForUnhealthy { send(.rcUnhealthy) }
            return
        }
        guard !present else {
            firstMissAt = nil
            return
        }
        let now = env.clock.now()
        guard let first = firstMissAt else {
            firstMissAt = now
            return
        }
        if now.timeIntervalSince(first) >= Self.vanishedAfter { send(.volumeVanished) }
    }

    private func startFlush() {
        guard let client = rc else { return }
        let route = route
        spawn(.flush) { _ in
            guard let read = try? await client.vfsQueue() else { return }
            _ = await Self.expireQueued(read, client, route: route)
        }
    }

    /// The 06 §4.4 drain recipe: every waiting item is told to upload now. Items already expired (negative
    /// expiry) or uploading are left alone; anything that arrived since gets the same treatment. Finder helper
    /// files are held back instead and never told to upload (`FinderHelperFiles`, every route): the eject does not wait
    /// for them, and a helper written during a long drain is held like any other. Returns the items still owed.
    static func expireQueued(_ read: [QueueItem], _ client: any RcClienting, route: MountRoute?) async -> [QueueItem] {
        await FinderHelperFiles.hold(read, route: route, rc: client)
        let items = FinderHelperFiles.visible(read, route: route)
        for item in items where item.expiry > 0 && !item.uploading {
            try? await client.setQueueExpiry(id: item.id, expiry: -1e9)
        }
        return items
    }

    /// `queueDrained` only when the queue is empty AND `uploadsQueued == 0 && uploadsInProgress == 0`, Finder helper
    /// files left out (held back on every route, they never upload).
    private func startDrain(_ every: Duration) {
        guard let client = rc else { return }
        let clock = env.clock
        let route = route
        spawn(.drain) { token in
            var reported: Int?
            while true {
                do { try await clock.sleep(for: every) } catch { return }
                // The counters first, then the queue, so every helper file the counters include is in the queue.
                guard let stats = try? await client.vfsStats(), let read = try? await client.vfsQueue() else { continue }
                let items = await Self.expireQueued(read, client, route: route)
                let busy = FinderHelperFiles.pendingFiles(queue: read, disk: stats.diskCache, route: route)
                if items.isEmpty, busy == 0 {
                    await self.drained(token: token)
                    return
                }
                let remaining = max(items.count, busy)
                if remaining != reported {
                    reported = remaining
                    await self.drainProgress(remaining, token: token)
                }
            }
        }
    }

    /// The queue is empty: nothing is pending any more, whatever the last progress said (R4: the janitor reads it).
    private func drained(token: Int) {
        guard isCurrent(.drain, token) else { return }
        lastKnownPending = 0
        deliver(.queueDrained, slot: .drain, token: token)
    }

    private func drainProgress(_ remaining: Int, token: Int) {
        guard isCurrent(.drain, token) else { return }
        lastKnownPending = remaining
        send(.drainProgress(remaining: remaining))
    }
}

/// stderr lines of one run, kept for the exit report (the last 200).
final class LineBuffer: Sendable {
    private let store = Mutex<[String]>([])
    func append(_ line: String) {
        store.withLock { lines in
            lines.append(line)
            if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        }
    }
    var lines: [String] { store.withLock { $0 } }
}
