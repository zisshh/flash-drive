import Foundation
import Testing
@testable import FlashDriveCore

// Table-driven tests for `reduceMount` (01-architecture.md §3.5): one row per transition-table row and per
// exit-table row, then generated checks over every phase × every event.

private let now = FakeClock.epoch
private let policy = RestartPolicy()
private func at(_ seconds: Double) -> Date { now.addingTimeInterval(seconds) }
/// `n` history dates, all inside the 600 s window.
private func recent(_ n: Int) -> [Date] { (0..<n).map { at(-Double($0 + 1) * 30) } }

private let endpoint = RcEndpoint(port: 50_123, user: "u", password: "p")
private func plan(_ route: MountRoute) -> MountPlan {
    MountPlan(remoteID: "fd1", mountPoint: URL(fileURLWithPath: "/Users/tester/FlashDrive/Local"), route: route,
              rc: endpoint, spec: ProcessSpec(executable: URL(fileURLWithPath: "/usr/local/bin/rclone"),
                                              arguments: ["nfsmount"], environment: [:]))
}

private func exited(_ code: Int32, _ cause: ExitCause, present: Bool = false, pending: Int = 0) -> MountEvent {
    .processExited(ExitReport(code: code, cause: cause, logSummary: "s", mountStillPresent: present,
                              lastKnownPending: pending))
}

private let check: [MountEffect] = [.checkPrerequisites]
private let stop: [MountEffect] = [.stopHealthPolling, .stopDrainPolling, .signal(.terminate),
                                   .startStopWatch(timeout: .seconds(5))]
private let exitFx: [MountEffect] = [.deleteRunRecord, .stopHealthPolling, .stopDrainPolling]
private let staleFx: [MountEffect] = exitFx + [.clearStaleMount]
private let term: [MountEffect] = [.stopHealthPolling, .signal(.terminate), .startUnmountWatch(timeout: .seconds(10))]
private let drainTerm: [MountEffect] = [.stopDrainPolling] + term
private let drainStart: [MountEffect] = [.flushQueueNow, .startDrainPolling(every: .seconds(1))]
private let force: [MountEffect] = [.forceUnmount, .startStopWatch(timeout: .seconds(5))]
private let backing = MountPhase.backingOff(attempt: 1, until: at(2), last: .rcUnreachable)
private let mounted = MountPhase.mounted(.healthy)

struct ReducerRow: Sendable, CustomTestStringConvertible {
    var name: String
    var from: MountPhase
    var event: MountEvent
    var history: [Date] = []
    var to: MountPhase
    var effects: [MountEffect]
    var policy = RestartPolicy()
    var testDescription: String { name }
}

private func row(_ name: String, _ from: MountPhase, _ event: MountEvent, history: [Date] = [], _ to: MountPhase,
                 _ effects: [MountEffect], policy: RestartPolicy = RestartPolicy()) -> ReducerRow {
    ReducerRow(name: name, from: from, event: event, history: history, to: to, effects: effects, policy: policy)
}

/// §3.5 transition table, top to bottom.
private let transitionRows: [ReducerRow] = [
    row("unmounted + mountRequested", .unmounted(lastKnownPending: 3), .mountRequested, .preparing, check),
    row("failed + mountRequested", .failed(.authExpired), .mountRequested, .preparing, check),
    row("blocked + mountRequested", .blocked(.noFuseRuntime), .mountRequested, .preparing, check),
    row("blocked + environmentChanged", .blocked(.noFuseRuntime), .environmentChanged, .preparing, check),
    row("blocked + eject", .blocked(.configPasswordUnavailable), .ejectRequested(wait: true, reason: .user),
        .unmounted(lastKnownPending: 0), []),
    row("failed + eject", .failed(.mountTimeout), .ejectRequested(wait: false, reason: .quit),
        .unmounted(lastKnownPending: 0), []),
    row("preparing + eject", .preparing, .ejectRequested(wait: true, reason: .remoteRemoved),
        .unmounted(lastKnownPending: 0), []),
    row("blocked + restart", .blocked(.noFuseRuntime), .restartRequested(reason: .reconnect, wait: false), .preparing, check),
    row("failed + restart (sign in again)", .failed(.authExpired), .restartRequested(reason: .reconnect, wait: false),
        .preparing, check),
    row("backingOff + restart", backing, .restartRequested(reason: .settingsChanged, wait: true), .preparing,
        [.cancelRetry, .checkPrerequisites]),
    row("preparing + prerequisiteFailed", .preparing, .prerequisiteFailed(.mountPointNotEmpty(URL(fileURLWithPath: "/m"))),
        .blocked(.mountPointNotEmpty(URL(fileURLWithPath: "/m"))), []),
    row("preparing + OK (route a: 20 s watch)", .preparing, .prerequisitesOK(plan(.nfsmount)), .starting(attempt: 1),
        [.launch(plan(.nfsmount)), .startStartupWatch(timeout: .seconds(20))]),
    row("preparing + OK (c1: 60 s watch)", .preparing, .prerequisitesOK(plan(.fuseTFSKit)), .starting(attempt: 1),
        [.launch(plan(.fuseTFSKit)), .startStartupWatch(timeout: .seconds(60))]),
    row("preparing + OK (c1n: 60 s watch)", .preparing, .prerequisitesOK(plan(.fuseTNFS)), .starting(attempt: 1),
        [.launch(plan(.fuseTNFS)), .startStartupWatch(timeout: .seconds(60))]),
    row("preparing + OK (c2: 60 s watch)", .preparing, .prerequisitesOK(plan(.macFUSEFSKit)), .starting(attempt: 1),
        [.launch(plan(.macFUSEFSKit)), .startStartupWatch(timeout: .seconds(60))]),
    row("preparing + OK, 2 attempts in window", .preparing, .prerequisitesOK(plan(.nfsmount)), history: recent(2),
        .starting(attempt: 3), [.launch(plan(.nfsmount)), .startStartupWatch(timeout: .seconds(20))]),
    row("starting + launched", .starting(attempt: 2), .launched(pid: 77), .starting(attempt: 2), [.writeRunRecord]),
    row("starting + launch threw", .starting(attempt: 1),
        .prerequisiteFailed(.rclone(.notFound(searched: []))), .blocked(.rclone(.notFound(searched: []))), []),
    row("starting + startupConfirmed", .starting(attempt: 1), .startupConfirmed, mounted,
        [.startHealthPolling(every: .seconds(5))]),
    row("starting + startTimedOut", .starting(attempt: 1), .startTimedOut, .stopping(next: .backoff(last: .mountTimeout)),
        stop),
    row("starting + eject", .starting(attempt: 1), .ejectRequested(wait: true, reason: .user),
        .stopping(next: .unmounted(.user)), stop),
    row("mounted + healthReported", mounted, .healthReported(.rateLimited), .mounted(.rateLimited), []),
    row("mounted + rcUnhealthy", mounted, .rcUnhealthy, .stopping(next: .backoff(last: .rcUnreachable)), stop),
    row("mounted + volumeVanished", .mounted(.offline), .volumeVanished, .stopping(next: .backoff(last: .volumeVanished)),
        stop),
    row("mounted + networkLost", .mounted(.rateLimited), .networkLost, .mounted(.offline), []),
    row("mounted(offline) + networkRestored", .mounted(.offline), .networkRestored, mounted, [.refreshRoot]),
    row("mounted + wake", .mounted(.cacheFull), .wake, .mounted(.cacheFull), [.refreshRoot]),
    row("mounted + eject(wait)", mounted, .ejectRequested(wait: true, reason: .user),
        .draining(remaining: -1, reason: .user), drainStart),
    row("mounted + restart(wait)", mounted, .restartRequested(reason: .settingsChanged, wait: true),
        .draining(remaining: -1, reason: .settingsChanged), drainStart),
    row("mounted + eject(now)", mounted, .ejectRequested(wait: false, reason: .quit), .unmounting(.quit), term),
    row("mounted + restart(now)", mounted, .restartRequested(reason: .reconnect, wait: false), .unmounting(.reconnect), term),
    row("draining + drainProgress", .draining(remaining: -1, reason: .user), .drainProgress(remaining: 3),
        .draining(remaining: 3, reason: .user), []),
    row("draining + queueDrained", .draining(remaining: 0, reason: .clearCache), .queueDrained, .unmounting(.clearCache),
        drainTerm),
    row("draining + Eject now", .draining(remaining: 3, reason: .user), .ejectRequested(wait: false, reason: .quit),
        .unmounting(.user), drainTerm),
    row("draining + force", .draining(remaining: 3, reason: .user), .forceRequested, .stopping(next: .unmounted(.user)),
        stop + [.forceUnmount]),
    row("draining(settingsChanged) + force", .draining(remaining: 3, reason: .settingsChanged), .forceRequested,
        .stopping(next: .remount(.settingsChanged)), stop + [.forceUnmount]),
    row("draining + exit", .draining(remaining: 2, reason: .user), exited(143, .signalled(15), pending: 2),
        .unmounted(lastKnownPending: 2), exitFx),
    row("unmounting + exit 143", .unmounting(.user), exited(143, .signalled(15), pending: 1),
        .unmounted(lastKnownPending: 1), exitFx),
    row("unmounting + exit 0", .unmounting(.user), exited(0, .other, pending: 1), .unmounted(lastKnownPending: 1), exitFx),
    row("unmounting + exit with critical text", .unmounting(.quit), exited(0, .fuseMissing),
        .unmounted(lastKnownPending: 0), exitFx),
    row("unmounting(reconnect) + exit", .unmounting(.reconnect), exited(143, .signalled(15)), .preparing, exitFx + check),
    row("unmountStuck + exit, mount left", .unmountStuck(.quit), exited(137, .signalled(9), present: true),
        .unmounted(lastKnownPending: 0), staleFx),
    row("unmounting + unmountTimedOut", .unmounting(.user), .unmountTimedOut, .unmountStuck(.user), []),
    row("unmounting + force", .unmounting(.user), .forceRequested, .stopping(next: .unmounted(.user)), force),
    row("unmountStuck + force", .unmountStuck(.settingsChanged), .forceRequested,
        .stopping(next: .remount(.settingsChanged)), force),
    row("unmountStuck refuses mount", .unmountStuck(.user), .mountRequested, .unmountStuck(.user), []),
    row("stopping + stopWatchFired", .stopping(next: .unmounted(.user)), .stopWatchFired, .stopping(next: .unmounted(.user)),
        [.signal(.kill), .forceUnmount]),
    row("stopping + force", .stopping(next: .backoff(last: .mountTimeout)), .forceRequested,
        .stopping(next: .backoff(last: .mountTimeout)), [.forceUnmount, .signal(.kill)]),
    row("stopping + eject retargets", .stopping(next: .backoff(last: .rcUnreachable)),
        .ejectRequested(wait: true, reason: .user), .stopping(next: .unmounted(.user)), []),
    row("backingOff + retryTimerFired", backing, .retryTimerFired, .preparing, check),
    row("backingOff + Retry now", backing, .mountRequested, .preparing, [.cancelRetry, .checkPrerequisites]),
    row("backingOff + networkLost", backing, .networkLost, backing, [.cancelRetry]),
    row("backingOff + networkRestored", backing, .networkRestored, .preparing, check),
    row("backingOff + eject", backing, .ejectRequested(wait: true, reason: .user), .unmounted(lastKnownPending: 0),
        [.cancelRetry]),
]

/// resolve(n, x) for `stopping(next: n)` + `processExited(x)`.
private let resolveRows: [ReducerRow] = [
    row("stopping(backoff) + exit", .stopping(next: .backoff(last: .mountTimeout)), exited(137, .signalled(9)),
        .backingOff(attempt: 1, until: at(2), last: .mountTimeout), exitFx + [.scheduleRetry(at: at(2))]),
    row("stopping(backoff) + exit, window full", .stopping(next: .backoff(last: .rcUnreachable)), exited(143, .other),
        history: recent(5), .failed(.rcUnreachable), exitFx),
    row("stopping(unmounted) + exit", .stopping(next: .unmounted(.user)), exited(0, .other, pending: 4),
        .unmounted(lastKnownPending: 4), exitFx),
    row("stopping(remount) + exit", .stopping(next: .remount(.reconnect)), exited(143, .signalled(15)), .preparing,
        exitFx + check),
    row("stopping(failed) + exit", .stopping(next: .failed(.authExpired)), exited(1, .other), .failed(.authExpired), exitFx),
    row("stopping(blocked) + exit, stale", .stopping(next: .blocked(.noFuseRuntime)), exited(137, .signalled(9), present: true),
        .blocked(.noFuseRuntime), staleFx),
]

/// §3.5 exit table, from `starting` and from `mounted`.
private func exitRows(_ from: MountPhase, _ label: String) -> [ReducerRow] {
    let summary = "s"
    return [
        row("\(label): portInUse", from, exited(1, .portInUse), history: recent(5), .preparing, exitFx + check),
        row("\(label): configPassword", from, exited(1, .configPasswordUnavailable), .blocked(.configPasswordUnavailable),
            exitFx),
        row("\(label): fuseInitRace", from, exited(1, .fuseInitRace), .backingOff(attempt: 1, until: at(5), last: .fuseInitRace),
            exitFx + [.scheduleRetry(at: at(5))]),
        row("\(label): fuseInitRace, 3rd counted", from, exited(1, .fuseInitRace), history: recent(2),
            .backingOff(attempt: 3, until: at(5), last: .fuseInitRace), exitFx + [.scheduleRetry(at: at(5))]),
        row("\(label): fuseInitRace, window full", from, exited(1, .fuseInitRace), history: recent(5), .failed(.fuseInitRace),
            exitFx),
        row("\(label): fuseMissing", from, exited(1, .fuseMissing), .blocked(.noFuseRuntime), exitFx),
        row("\(label): authExpired", from, exited(1, .authExpired), .failed(.authExpired), exitFx),
        row("\(label): unknownRemote", from, exited(1, .unknownRemote), .failed(.unknownRemote(summary: summary)), exitFx),
        row("\(label): usageError", from, exited(2, .usageError), .failed(.usageError(summary: summary)), exitFx),
        row("\(label): exit 0, mount gone (F10)", from, exited(0, .other, pending: 3), .unmounted(lastKnownPending: 3), exitFx),
        row("\(label): unmount detected, gone", from, exited(0, .unmountDetected), .unmounted(lastKnownPending: 0), exitFx),
        row("\(label): exit 0, mount left (F17)", from, exited(0, .other, present: true),
            .backingOff(attempt: 1, until: at(2), last: .spuriousUnmount), staleFx + [.scheduleRetry(at: at(2))]),
        row("\(label): unmount detected, mount left", from, exited(0, .unmountDetected, present: true), history: recent(1),
            .backingOff(attempt: 2, until: at(4), last: .spuriousUnmount), staleFx + [.scheduleRetry(at: at(4))]),
        row("\(label): mountPointMissing", from, exited(1, .mountPointMissing), .preparing, exitFx + check),
        row("\(label): mountPointMissing, window full", from, exited(1, .mountPointMissing), history: recent(5),
            .failed(.exited(code: 1, summary: summary)), exitFx),
        row("\(label): crash (SIGKILL)", from, exited(137, .signalled(9), present: true),
            .backingOff(attempt: 1, until: at(2), last: .exited(code: 137, summary: summary)), staleFx + [.scheduleRetry(at: at(2))]),
        row("\(label): other exit 1", from, exited(1, .other), history: recent(4),
            .backingOff(attempt: 5, until: at(32), last: .exited(code: 1, summary: summary)), exitFx + [.scheduleRetry(at: at(32))]),
        row("\(label): other exit 1, window full", from, exited(1, .other), history: recent(5),
            .failed(.exited(code: 1, summary: summary)), exitFx),
    ]
}

/// Rows the table does not list: ignored, no effects.
private let ignoredRows: [ReducerRow] = [
    row("unmounted ignores exit", .unmounted(lastKnownPending: 0), exited(1, .other), .unmounted(lastKnownPending: 0), []),
    row("mounted(healthy) ignores networkRestored", mounted, .networkRestored, mounted, []),
    row("draining ignores rcUnhealthy", .draining(remaining: 2, reason: .user), .rcUnhealthy,
        .draining(remaining: 2, reason: .user), []),
    row("stopping ignores mountRequested", .stopping(next: .unmounted(.user)), .mountRequested,
        .stopping(next: .unmounted(.user)), []),
    row("preparing ignores retryTimerFired", .preparing, .retryTimerFired, .preparing, []),
    row("failed ignores environmentChanged", .failed(.authExpired), .environmentChanged, .failed(.authExpired), []),
]

@Suite("MountReducer")
struct MountReducerTests {
    @Test(arguments: transitionRows + resolveRows + ignoredRows
            + exitRows(.starting(attempt: 1), "starting") + exitRows(mounted, "mounted"))
    func transition(_ r: ReducerRow) {
        let (phase, effects) = reduceMount(r.from, r.event, now: now, history: r.history, policy: r.policy)
        #expect(phase == r.to)
        #expect(effects == r.effects)
    }

    @Test func backoffDoublesAndCaps() {
        let wide = RestartPolicy(maxAttemptsInWindow: 10)
        let delays: [Double] = [2, 4, 8, 16, 32, 60, 60]
        for (index, delay) in delays.enumerated() {
            let (phase, effects) = reduceMount(.stopping(next: .backoff(last: .mountTimeout)), exited(143, .other), now: now,
                                               history: recent(index), policy: wide)
            #expect(phase == .backingOff(attempt: index + 1, until: at(delay), last: .mountTimeout))
            #expect(effects.last == .scheduleRetry(at: at(delay)))
        }
    }

    @Test func historyOutsideTheWindowIsNotCounted() {
        let old = [at(-601), at(-900), at(-1200), at(-5000), at(-9000)]
        let (phase, _) = reduceMount(mounted, .rcUnhealthy, now: now, history: old, policy: policy)
        #expect(phase == .stopping(next: .backoff(last: .rcUnreachable)))
        let (after, _) = reduceMount(phase, exited(137, .signalled(9)), now: now, history: old + recent(1), policy: policy)
        #expect(after == .backingOff(attempt: 2, until: at(4), last: .rcUnreachable))
    }

    @Test func cleanStopNeverBranchesOnZeroOr143() {
        for from in [MountPhase.unmounting(.user), .unmountStuck(.quit), .draining(remaining: 1, reason: .clearCache),
                     .stopping(next: .unmounted(.user)), .stopping(next: .remount(.reconnect))] {
            let zero = reduceMount(from, exited(0, .other, pending: 1), now: now, history: [], policy: policy)
            let term = reduceMount(from, exited(143, .signalled(15), pending: 1), now: now, history: [], policy: policy)
            #expect(zero.0 == term.0, "\(from)")
            #expect(zero.1 == term.1, "\(from)")
        }
    }
}

// MARK: - Generated checks over every phase × every event

private let samplePhases: [MountPhase] = [
    .unmounted(lastKnownPending: 0), .blocked(.noFuseRuntime), .preparing, .starting(attempt: 1), mounted, .mounted(.offline),
    .draining(remaining: -1, reason: .user), .draining(remaining: 2, reason: .settingsChanged), .unmounting(.user),
    .unmounting(.reconnect), .unmountStuck(.user), .stopping(next: .backoff(last: .mountTimeout)),
    .stopping(next: .unmounted(.user)), .stopping(next: .remount(.reconnect)), .stopping(next: .failed(.authExpired)),
    .stopping(next: .blocked(.noFuseRuntime)), backing, .failed(.authExpired),
]

private let sampleEvents: [MountEvent] = [
    .mountRequested, .environmentChanged, .prerequisitesOK(plan(.nfsmount)), .prerequisiteFailed(.noFuseRuntime),
    .launched(pid: 9), .startupConfirmed, .startTimedOut, .rcUnhealthy, .volumeVanished, .healthReported(.quotaExceeded),
    .ejectRequested(wait: true, reason: .user), .ejectRequested(wait: false, reason: .quit),
    .restartRequested(reason: .settingsChanged, wait: true), .restartRequested(reason: .reconnect, wait: false),
    .drainProgress(remaining: 1), .queueDrained, .forceRequested, .unmountTimedOut, .stopWatchFired, .retryTimerFired,
    .wake, .networkLost, .networkRestored,
] + [ExitCause.portInUse, .configPasswordUnavailable, .fuseMissing, .fuseInitRace, .mountPointMissing, .unknownRemote,
     .authExpired, .usageError, .unmountDetected, .signalled(9), .other].flatMap { cause in
    [exited(1, cause), exited(0, cause, present: true), exited(143, cause, pending: 2)]
}

/// The phase's case name, ignoring associated values.
private func kind(_ p: MountPhase) -> String { String(String(describing: p).prefix { $0 != "(" }) }

private func isExit(_ e: MountEvent) -> Bool {
    if case .processExited = e { return true }
    return false
}

/// Phases in which an rclone process of ours may be running.
private let processPhases: Set<String> = ["starting", "mounted", "draining", "unmounting", "unmountStuck", "stopping"]
/// Finding 2: reachable from a running process only through `processExited`.
private let restingPhases: Set<String> = ["preparing", "starting", "backingOff", "blocked", "failed", "unmounted"]

/// What must be started on entering each phase so that it never waits on nothing.
private func driver(_ kindName: String) -> ((MountEffect) -> Bool)? {
    switch kindName {
    case "preparing": { $0 == .checkPrerequisites }
    case "starting": { if case .startStartupWatch = $0 { true } else { false } }
    case "mounted": { if case .startHealthPolling = $0 { true } else { false } }
    case "draining": { if case .startDrainPolling = $0 { true } else { false } }
    case "unmounting": { if case .startUnmountWatch = $0 { true } else { false } }
    case "stopping": { if case .startStopWatch = $0 { true } else { false } }
    case "backingOff": { if case .scheduleRetry = $0 { true } else { false } }
    default: nil   // unmounted, blocked, failed wait for the user; unmountStuck for Force or the exit (§3.5)
    }
}

@Suite("MountReducer (generated)")
struct MountReducerGeneratedTests {
    private func reduce(_ p: MountPhase, _ e: MountEvent) -> (MountPhase, [MountEffect]) {
        reduceMount(p, e, now: now, history: [], policy: policy)
    }

    @Test func everyPhaseHasAnExit() {
        for phase in samplePhases {
            #expect(sampleEvents.contains { kind(reduce(phase, $0).0) != kind(phase) }, "\(phase) has no way out")
        }
    }

    @Test func everyEnteredPhaseHasSomethingDrivingIt() {
        for phase in samplePhases {
            for event in sampleEvents {
                let (next, effects) = reduce(phase, event)
                guard kind(next) != kind(phase), let isDriver = driver(kind(next)) else { continue }
                #expect(effects.contains(where: isDriver), "\(phase) + \(event) → \(next) waits on nothing: \(effects)")
            }
        }
    }

    @Test func aRunningProcessLeavesOnlyThroughItsExit() {
        for phase in samplePhases where processPhases.contains(kind(phase)) {
            for event in sampleEvents where !isExit(event) {
                // The launch itself threw: no process was ever started (§3.5 starting + prerequisiteFailed).
                if case .starting = phase, case .prerequisiteFailed = event { continue }
                let next = reduce(phase, event).0
                let leftByMistake = restingPhases.contains(kind(next)) && kind(next) != kind(phase)
                #expect(!leftByMistake, "\(phase) + \(event) → \(next) without an exit")
            }
        }
    }

    @Test func stoppingEndsOnlyWithTheExit() {
        for phase in samplePhases where kind(phase) == "stopping" {
            for event in sampleEvents {
                let next = reduce(phase, event).0
                #expect(isExit(event) || kind(next) == "stopping", "\(phase) + \(event) → \(next)")
            }
        }
    }

    @Test func everyHandledExitRunsTheExitEffects() {
        for phase in samplePhases where processPhases.contains(kind(phase)) {
            for event in sampleEvents where isExit(event) {
                let effects = reduce(phase, event).1
                #expect(Array(effects.prefix(3)) == exitFx, "\(phase) + \(event): \(effects)")
                guard case .processExited(let report) = event else { continue }
                #expect(effects.contains(.clearStaleMount) == report.mountStillPresent, "\(phase) + \(event)")
            }
        }
    }

    @Test func restingPhasesIgnoreExits() {
        for phase in samplePhases where !processPhases.contains(kind(phase)) {
            for event in sampleEvents where isExit(event) {
                let (next, effects) = reduce(phase, event)
                #expect(next == phase && effects.isEmpty, "\(phase) + \(event)")
            }
        }
    }
}
