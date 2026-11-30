// FROZEN CONTRACT (S0, revised by S0.1 = 01-architecture.md §13(b) Δ1–Δ12). Mounting, 01-architecture.md §3.5.
// Implemented by S3 (`struct MountCommandBuilder`) and S4 (`actor MountManager`, `struct MountPointGuard`, and the
// pure reducer, which S4 defines in Mount/MountReducer.swift with exactly this signature):
//   public func reduceMount(_ s: MountPhase, _ e: MountEvent, now: Date, history: [Date],
//                           policy: RestartPolicy) -> (MountPhase, [MountEffect])
// S4 also owns the concrete `struct ExitClassifier` (JSON log → ExitCause) and `MountPointGuard.clearStale(_:)`.
import Foundation

/// c1, c1n, c2, a. Raw values are the case names (persisted); add cases only at the end of a release's list.
public enum MountRoute: String, Codable, Sendable {
    case fuseTFSKit, fuseTNFS, macFUSEFSKit, nfsmount
}

public struct MountPlan: Equatable, Sendable {
    public var remoteID: RemoteID
    public var mountPoint: URL
    public var route: MountRoute
    public var rc: RcEndpoint
    public var spec: ProcessSpec

    public init(remoteID: RemoteID, mountPoint: URL, route: MountRoute, rc: RcEndpoint, spec: ProcessSpec) {
        self.remoteID = remoteID
        self.mountPoint = mountPoint
        self.route = route
        self.rc = rc
        self.spec = spec
    }
}

public protocol MountCommandBuilding: Sendable {
    func plan(remote: RemoteRecord, route: MountRoute, runtime: FuseRuntime?, rclone: RcloneInstall,
              settings: FlashDriveSettings, paths: AppPaths, rc: RcEndpoint, helperExecutable: URL) throws -> MountPlan
    /// The §3.5 route rule. nil = no usable route (→ blocked(.noFuseRuntime)). Pure; also used by AppEnvironment
    /// for the checklist.
    func route(for report: FuseRuntimeReport, settings: FlashDriveSettings) -> MountRoute?
}

public enum Prerequisite: Error, Equatable, Sendable {
    case rclone(RcloneProblem), noFuseRuntime, extensionDisabled(FuseRuntimeKind),
         mountPointNotEmpty(URL), mountPointIsFile(URL), configPasswordUnavailable,
         staleMountNotCleared(URL),         // moved here from MountError: only checkPrerequisites can find it
         /// The mount folder (or a folder above it) could not be created: no permission, a file in the way, or a
         /// name the builder refused. `detail` is for the log only and is never shown in a view.
         mountPointUnavailable(URL, detail: String)
}

public enum MountHealth: Equatable, Sendable {
    case healthy, offline, authExpired, rateLimited, quotaExceeded, cacheFull
}

public enum MountError: Error, Equatable, Sendable {
    case mountTimeout, rcUnreachable, volumeVanished, authExpired, spuriousUnmount,
         unknownRemote(summary: String), usageError(summary: String),
         exited(code: Int32, summary: String),
         fuseInitRace       // FUSE-T start race (07 D1); its own case so the supervisor can leave it out of `history`
}

public enum UnmountReason: Equatable, Sendable {
    case user, quit, clearCache, remoteRemoved, settingsChanged, reconnect
}

/// Why an rclone child exited. Produced by ExitClassifier from the JSON log (NOT stderr: with --log-file, stderr
/// stays empty; review round 1).
public enum ExitCause: Equatable, Sendable {
    case portInUse, configPasswordUnavailable, fuseMissing, mountPointMissing, unknownRemote,
         authExpired, usageError, unmountDetected, signalled(Int32), other,
         fuseInitRace       // "mount stopped before calling Init" WITHOUT "cannot find FUSE" (07 D1)
}

public struct ExitReport: Equatable, Sendable {
    public var code: Int32                 // exit status, or 128+signal (§3.0)
    public var cause: ExitCause
    public var logSummary: String          // redacted msg of every error/critical log line since launch, + plain-text stderr; ≤ 2 KB
    public var mountStillPresent: Bool     // mountEntry(at: mountPoint) != nil, checked right after exit
    public var lastKnownPending: Int       // vfs/queue count from the last successful poll (0 if none)

    public init(code: Int32, cause: ExitCause, logSummary: String, mountStillPresent: Bool, lastKnownPending: Int) {
        self.code = code
        self.cause = cause
        self.logSummary = logSummary
        self.mountStillPresent = mountStillPresent
        self.lastKnownPending = lastKnownPending
    }
}

/// Where a stop that FlashDrive started will end once the process has really exited.
public enum StopNext: Equatable, Sendable {
    case backoff(last: MountError)         // → backingOff, or failed(last) if the restart window is exhausted
    case unmounted(UnmountReason)
    case remount(UnmountReason)            // settingsChanged / reconnect → preparing
    case failed(MountError)
    case blocked(Prerequisite)
}

public enum MountPhase: Equatable, Sendable {            // "MountState" in review notes
    case unmounted(lastKnownPending: Int)                // pending = queue size seen just before exit
    case blocked(Prerequisite)
    case preparing                                       // locate rclone, detect runtime, choose route, guard mount point
    case starting(attempt: Int)                          // process launched; waiting for volume + rc
    case mounted(MountHealth)
    case draining(remaining: Int, reason: UnmountReason) // eject/restart with wait; remaining = -1 until the first poll
    case unmounting(UnmountReason)                       // SIGTERM sent after drain or "Eject now"; 10 s watch
    case unmountStuck(UnmountReason)                     // still running/mounted 10 s after SIGTERM; only Force or exit leave
    case stopping(next: StopNext)                        // SIGTERM sent on a failure path; SIGKILL + force-unmount after 5 s
    case backingOff(attempt: Int, until: Date, last: MountError)
    case failed(MountError)                              // process is gone; needs the user; no auto-retry
}

public struct MountStatus: Equatable, Sendable {
    public var remoteID: RemoteID
    public var phase: MountPhase
    public var mountPoint: URL
    public var route: MountRoute?

    public init(remoteID: RemoteID, phase: MountPhase, mountPoint: URL, route: MountRoute? = nil) {
        self.remoteID = remoteID
        self.phase = phase
        self.mountPoint = mountPoint
        self.route = route
    }
}

public protocol MountManaging: Sendable {
    var updates: AsyncStream<[RemoteID: MountStatus]> { get }
    func statuses() async -> [RemoteID: MountStatus]
    func mount(_ id: RemoteID) async                                   // also "Retry" / "Retry now"
    func eject(_ id: RemoteID, waitForUploads: Bool, reason: UnmountReason) async   // wait: draining → unmounting
    func forceEject(_ id: RemoteID) async                              // force-unmount now; SIGKILL after 5 s
    func unmountAll(reason: UnmountReason) async                       // no drain: callers drain first (QuitCoordinator)
    func restart(_ id: RemoteID, reason: UnmountReason) async          // .settingsChanged waits for the drain; .reconnect does not
    func recheckBlocked() async                                        // environment changed: every blocked remote → preparing
    func rcClient(for id: RemoteID) async -> (any RcClienting)?
    func report(_ id: RemoteID, health: MountHealth) async            // from ActivityMonitor
    func handle(_ event: SystemEvent) async                           // sleep / wake / network
    func adoptOrCleanOrphans() async                                  // at launch, from runDir records
}

// MARK: - Reducer vocabulary (the reducer itself is S4's `reduceMount`)

public enum MountEvent: Equatable, Sendable {
    case mountRequested, environmentChanged,
         prerequisitesOK(MountPlan), prerequisiteFailed(Prerequisite),
         launched(pid: Int32), startupConfirmed, startTimedOut,
         processExited(ExitReport),
         rcUnhealthy, volumeVanished, healthReported(MountHealth),
         ejectRequested(wait: Bool, reason: UnmountReason), restartRequested(reason: UnmountReason, wait: Bool),
         drainProgress(remaining: Int), queueDrained, forceRequested,
         unmountTimedOut, stopWatchFired, retryTimerFired,
         wake, networkLost, networkRestored
}

public enum MountEffect: Equatable, Sendable {
    case checkPrerequisites, launch(MountPlan), writeRunRecord, deleteRunRecord,
         startStartupWatch(timeout: Duration), startHealthPolling(every: Duration), stopHealthPolling,
         flushQueueNow, startDrainPolling(every: Duration), stopDrainPolling,
         signal(ProcessSignal), startStopWatch(timeout: Duration), startUnmountWatch(timeout: Duration),
         forceUnmount, clearStaleMount,                 // the supervisor knows its own mount point
         scheduleRetry(at: Date), cancelRetry, refreshRoot
}

public struct RestartPolicy: Equatable, Sendable {
    public var baseDelay: Duration = .seconds(2)
    public var maxDelay: Duration = .seconds(60)
    public var maxAttemptsInWindow: Int = 5
    public var window: Duration = .seconds(600)
    /// No launch on a mount point sooner than this after its last real exit (07 D1; §3.5 "Settle after unmount").
    public var settleAfterUnmount: Duration = .seconds(5)
    /// Startup watch on c1, c1n, c2 (07 D1; FUSE timings UNVERIFIED).
    public var fuseStartupTimeout: Duration = .seconds(60)
    /// Startup watch on route a (06 §4.3: mounted in 79–102 ms).
    public var nfsStartupTimeout: Duration = .seconds(20)
    /// `fuseInitRace` backoffs per window left out of `history`.
    public var uncountedInitRaces: Int = 3

    public init(baseDelay: Duration = .seconds(2), maxDelay: Duration = .seconds(60),
                maxAttemptsInWindow: Int = 5, window: Duration = .seconds(600),
                settleAfterUnmount: Duration = .seconds(5), fuseStartupTimeout: Duration = .seconds(60),
                nfsStartupTimeout: Duration = .seconds(20), uncountedInitRaces: Int = 3) {
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.maxAttemptsInWindow = maxAttemptsInWindow
        self.window = window
        self.settleAfterUnmount = settleAfterUnmount
        self.fuseStartupTimeout = fuseStartupTimeout
        self.nfsStartupTimeout = nfsStartupTimeout
        self.uncountedInitRaces = uncountedInitRaces
    }
}
