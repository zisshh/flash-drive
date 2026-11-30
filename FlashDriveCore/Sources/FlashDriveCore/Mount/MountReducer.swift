import Foundation

/// The pure mount state machine (01-architecture.md §3.5). No side effects: the supervisor runs the effects and
/// turns their outcomes back into events. Anything the table does not list returns `(s, [])` (ignored).
///
/// `history` holds the dates the supervisor counted as restart attempts (see `MountSupervisor`); `k` below is the
/// number of them inside `policy.window`, plus 1.
public func reduceMount(_ s: MountPhase, _ e: MountEvent, now: Date, history: [Date],
                        policy: RestartPolicy) -> (MountPhase, [MountEffect]) {
    let ctx = ReduceContext(now: now, history: history, policy: policy)
    let result: (MountPhase, [MountEffect])?
    switch s {
    case .unmounted, .failed, .blocked: result = ctx.resting(s, e)
    case .preparing: result = ctx.preparing(e)
    case .starting(let attempt): result = ctx.starting(attempt, e)
    case .mounted(let health): result = ctx.mounted(health, e)
    case .draining(_, let reason): result = ctx.draining(reason, e)
    case .unmounting(let reason): result = ctx.unmounting(reason, e)
    case .unmountStuck(let reason): result = ctx.unmountStuck(reason, e)
    case .stopping(let next): result = ctx.stopping(next, e)
    case .backingOff: result = ctx.backingOff(s, e)
    }
    return result ?? (s, [])
}

/// The table's definitions (k, backoff, next, resolve, stop, exit effects) bound to one call's inputs.
struct ReduceContext {
    let now: Date
    let history: [Date]
    let policy: RestartPolicy

    static let stopWatch: Duration = .seconds(5)
    static let unmountWatch: Duration = .seconds(10)
    static let healthEvery: Duration = .seconds(5)
    static let drainEvery: Duration = .seconds(1)

    typealias Step = (MountPhase, [MountEffect])

    // MARK: Definitions

    /// History dates inside the window, plus 1.
    var k: Int {
        let start = now.addingTimeInterval(-seconds(policy.window))
        return history.filter { $0 > start && $0 <= now }.count + 1
    }

    func backoff(_ error: MountError, delay: Duration? = nil) -> Step {
        let attempt = k
        guard attempt <= policy.maxAttemptsInWindow else { return (.failed(error), []) }
        let wait = delay ?? min(policy.baseDelay * (1 << min(attempt - 1, 30)), policy.maxDelay)
        let until = now.addingTimeInterval(seconds(wait))
        return (.backingOff(attempt: attempt, until: until, last: error), [.scheduleRetry(at: until)])
    }

    func next(_ reason: UnmountReason) -> StopNext {
        switch reason {
        case .settingsChanged, .reconnect: .remount(reason)
        case .user, .quit, .clearCache, .remoteRemoved: .unmounted(reason)
        }
    }

    func stop(_ next: StopNext, extra: [MountEffect] = []) -> Step {
        (.stopping(next: next), [.stopHealthPolling, .stopDrainPolling, .signal(.terminate),
                                 .startStopWatch(timeout: Self.stopWatch)] + extra)
    }

    func exitEffects(_ x: ExitReport) -> [MountEffect] {
        [.deleteRunRecord, .stopHealthPolling, .stopDrainPolling] + (x.mountStillPresent ? [.clearStaleMount] : [])
    }

    /// Where `stopping(next: n)` lands once the process has really exited.
    func resolve(_ n: StopNext, _ x: ExitReport) -> Step {
        let landing: Step
        switch n {
        case .backoff(let last): landing = backoff(last)
        case .unmounted: landing = (.unmounted(lastKnownPending: x.lastKnownPending), [])
        case .remount: landing = (.preparing, [.checkPrerequisites])
        case .failed(let error): landing = (.failed(error), [])
        case .blocked(let prerequisite): landing = (.blocked(prerequisite), [])
        }
        return (landing.0, exitEffects(x) + landing.1)
    }

    /// The exit table, for `processExited` from `starting` or `mounted`. Rows checked top to bottom.
    func exitTable(_ x: ExitReport) -> Step {
        let landing: Step
        let cleanCode = x.code == 0 || x.cause == .unmountDetected
        switch x.cause {
        case .portInUse: landing = (.preparing, [.checkPrerequisites])
        case .configPasswordUnavailable: landing = (.blocked(.configPasswordUnavailable), [])
        case .fuseInitRace: landing = backoff(.fuseInitRace, delay: policy.settleAfterUnmount)
        case .fuseMissing: landing = (.blocked(.noFuseRuntime), [])
        case .authExpired: landing = (.failed(.authExpired), [])
        case .unknownRemote: landing = (.failed(.unknownRemote(summary: x.logSummary)), [])
        case .usageError: landing = (.failed(.usageError(summary: x.logSummary)), [])
        case _ where cleanCode && !x.mountStillPresent: landing = (.unmounted(lastKnownPending: x.lastKnownPending), [])
        case _ where cleanCode: landing = backoff(.spuriousUnmount)
        case .mountPointMissing:
            landing = k > policy.maxAttemptsInWindow
                ? (.failed(.exited(code: x.code, summary: x.logSummary)), [])
                : (.preparing, [.checkPrerequisites])
        case .signalled, .other, .unmountDetected:
            landing = backoff(.exited(code: x.code, summary: x.logSummary))
        }
        return (landing.0, exitEffects(x) + landing.1)
    }

    func startupTimeout(_ route: MountRoute) -> Duration {
        route == .nfsmount ? policy.nfsStartupTimeout : policy.fuseStartupTimeout
    }

    var terminate: [MountEffect] {
        [.stopHealthPolling, .signal(.terminate), .startUnmountWatch(timeout: Self.unmountWatch)]
    }

    // MARK: Rows, one function per source phase

    func resting(_ s: MountPhase, _ e: MountEvent) -> Step? {
        switch e {
        case .mountRequested: return (.preparing, [.checkPrerequisites])
        case .environmentChanged:
            if case .blocked = s { return (.preparing, [.checkPrerequisites]) }
            return nil
        case .ejectRequested: return (.unmounted(lastKnownPending: 0), [])
        case .restartRequested:
            if case .unmounted = s { return nil }
            return (.preparing, [.checkPrerequisites])
        default: return nil
        }
    }

    func preparing(_ e: MountEvent) -> Step? {
        switch e {
        case .ejectRequested: (.unmounted(lastKnownPending: 0), [])
        case .prerequisiteFailed(let p): (.blocked(p), [])
        case .prerequisitesOK(let plan):
            (.starting(attempt: k), [.launch(plan), .startStartupWatch(timeout: startupTimeout(plan.route))])
        default: nil
        }
    }

    func starting(_ attempt: Int, _ e: MountEvent) -> Step? {
        switch e {
        case .launched: (.starting(attempt: attempt), [.writeRunRecord])
        case .prerequisiteFailed(let p): (.blocked(p), [])
        case .startupConfirmed: (.mounted(.healthy), [.startHealthPolling(every: Self.healthEvery)])
        case .startTimedOut: stop(.backoff(last: .mountTimeout))
        case .ejectRequested(_, let reason): stop(.unmounted(reason))
        case .processExited(let x): exitTable(x)
        default: nil
        }
    }

    func mounted(_ health: MountHealth, _ e: MountEvent) -> Step? {
        switch e {
        case .processExited(let x): return exitTable(x)
        case .healthReported(let h): return (.mounted(h), [])
        case .rcUnhealthy: return stop(.backoff(last: .rcUnreachable))
        case .volumeVanished: return stop(.backoff(last: .volumeVanished))
        case .networkLost: return (.mounted(.offline), [])
        case .networkRestored: return health == .offline ? (.mounted(.healthy), [.refreshRoot]) : nil
        case .wake: return (.mounted(health), [.refreshRoot])
        case .ejectRequested(true, let reason), .restartRequested(let reason, true):
            return (.draining(remaining: -1, reason: reason),
                    [.flushQueueNow, .startDrainPolling(every: Self.drainEvery)])
        case .ejectRequested(false, let reason), .restartRequested(let reason, false):
            return (.unmounting(reason), terminate)
        default: return nil
        }
    }

    func draining(_ reason: UnmountReason, _ e: MountEvent) -> Step? {
        switch e {
        case .drainProgress(let remaining): (.draining(remaining: remaining, reason: reason), [])
        case .queueDrained, .ejectRequested(false, _): (.unmounting(reason), [.stopDrainPolling] + terminate)
        case .forceRequested: stop(next(reason), extra: [.forceUnmount])
        case .processExited(let x): resolve(next(reason), x)
        default: nil
        }
    }

    func unmounting(_ reason: UnmountReason, _ e: MountEvent) -> Step? {
        switch e {
        case .unmountTimedOut: (.unmountStuck(reason), [])
        case .forceRequested: (.stopping(next: next(reason)), [.forceUnmount, .startStopWatch(timeout: Self.stopWatch)])
        case .processExited(let x): resolve(next(reason), x)
        default: nil
        }
    }

    func unmountStuck(_ reason: UnmountReason, _ e: MountEvent) -> Step? {
        switch e {
        case .forceRequested: (.stopping(next: next(reason)), [.forceUnmount, .startStopWatch(timeout: Self.stopWatch)])
        case .processExited(let x): resolve(next(reason), x)
        // `mountRequested` is refused: the old process may still own the VFS cache (SETUP §6.5).
        default: nil
        }
    }

    func stopping(_ n: StopNext, _ e: MountEvent) -> Step? {
        switch e {
        case .processExited(let x): (resolve(n, x))
        case .stopWatchFired: (.stopping(next: n), [.signal(.kill), .forceUnmount])
        case .forceRequested: (.stopping(next: n), [.forceUnmount, .signal(.kill)])
        case .ejectRequested(_, let reason): (.stopping(next: .unmounted(reason)), [])
        default: nil
        }
    }

    func backingOff(_ s: MountPhase, _ e: MountEvent) -> Step? {
        switch e {
        case .retryTimerFired, .networkRestored: (.preparing, [.checkPrerequisites])
        case .mountRequested, .restartRequested: (.preparing, [.cancelRetry, .checkPrerequisites])
        case .networkLost: (s, [.cancelRetry])
        case .ejectRequested: (.unmounted(lastKnownPending: 0), [.cancelRetry])
        default: nil
        }
    }
}

/// Seconds in a Duration, as a TimeInterval.
func seconds(_ duration: Duration) -> TimeInterval {
    let parts = duration.components
    return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
}
