import Foundation
import Synchronization

public enum ActivityMonitorError: Error, Equatable, Sendable {
    /// The remote has no rc client: it is not mounted (or not yet).
    case notMounted(RemoteID)
}

/// Polls each **mounted** remote's own rc and log, publishes `[RemoteID: RemoteActivity]`, and reports health
/// changes to the mount manager (01-architecture.md §9 S7, §7, §6.2).
///
/// - **Cadence:** a ticker wakes every `interval`. A remote is polled when due: `interval` after its last poll
///   returned while anything is queued or transferring, `idleInterval` otherwise.
/// - **One poll per remote at a time** (08 D5): a remote whose poll has not returned is skipped, not queued.
///   Each poll runs in its own task, so a hung mount stalls only itself.
/// - **Per poll:** a first `vfs/queue` (only to hold Finder helper files, before anything slower), then
///   `core/stats`, `vfs/stats`, `vfs/queue` (the counters before the queue they are adjusted with);
///   `operations/about {"fs":"<id>:"}` every 5 min in its own task, so a slow answer never delays the next poll
///   (never a CLI `rclone about` while mounted, §3.3); and the new lines of `paths.logFile(for: id)`, from the
///   file's end when the remote was first seen mounted.
/// - **Cache figure (R4, 09-cache-footprint.md item 6):** `cacheBytesUsed` is the allocated size on disk of the two
///   folders the poll's `vfs/stats` reported (`diskCache.path` + `pathMeta`), walked with `fs.directorySize` off the
///   actor, at most once per poll; a poll that finds the last walk still running skips it and keeps the last
///   figure. rc's `bytesUsed`, which changes only on each rclone cache poll, is used only while a folder cannot be
///   read or fails `CacheJanitor.validated` (never walked then).
/// - **Cache report:** each poll whose `vfs/stats` answered persists the reported folders and pending count
///   (`CacheReportStore`, written only when it changed) so `CacheJanitor.reclaim` can free them after unmount.
/// - **Finder helper files (every route, `FinderHelperFiles`):** right after each of a poll's two `vfs/queue`
///   readings, every helper file back on a normal write-back delay is held back (rc calls only), and helper files are
///   left out of the published
///   queue, transfers and counters and of the cache report's pending count, so the menu never lists or counts them.
/// - **Sticky `lastError`:** `core/stats.lastError` is classified only when `errors` grew since the last poll.
/// - **Health:** a class with a health (`ErrorClassifier.health(for:)`) is held until a success line
///   (`upload succeeded`, `Copied (…)`) or `errorHold` without a new one; `authExpired` is held until the mount
///   restarts. `vfs/stats.diskCache.outOfSpace` is `.cacheFull`. Priority: authExpired, quotaExceeded, cacheFull,
///   rateLimited, offline, healthy. `mounts.report` is called only when this classification changes; the
///   baseline for a newly seen mount is `.healthy`, so a health S4 set itself (e.g. offline) is not overwritten.
/// - Every published text has passed through `Redactor` (`ErrorClassifier`, `JSONLogTailer.parse`).
///
/// Call `start()` once (S9 wiring) and `stop()` at quit.
public actor ActivityMonitor: ActivityMonitoring {
    /// How often `operations/about` is called per mounted remote.
    public static let spaceInterval: Duration = .seconds(300)
    /// How long a transient class (everything except `authExpired`) is held without a new matching error.
    public static let errorHold: Duration = .seconds(300)

    private let mounts: any MountManaging
    private let paths: AppPaths
    private let fs: any FileSystemProbing
    private let clock: any Clock
    private let interval: Duration
    private let idleInterval: Duration
    private let broadcast = Broadcast()
    private let reports: CacheReportStore

    private var ticker: Task<Void, Never>?
    private var tracked: [RemoteID: Tracked] = [:]
    private var nextGeneration = 0
    private var published: [RemoteID: RemoteActivity]?

    public init(mounts: any MountManaging, paths: AppPaths, fs: any FileSystemProbing, clock: any Clock,
                interval: Duration = .seconds(1), idleInterval: Duration = .seconds(5)) {
        self.mounts = mounts
        self.paths = paths
        self.fs = fs
        self.clock = clock
        self.interval = interval
        self.idleInterval = idleInterval
        reports = CacheReportStore(paths: paths, fs: fs)
    }

    // MARK: - Lifecycle

    /// Starts the ticker (idempotent). The first tick runs at once.
    public func start() {
        guard ticker == nil else { return }
        let sleeper = clock
        let period = interval
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let monitor = self else { return }
                await monitor.tick()
                do { try await sleeper.sleep(for: period) } catch { return }
            }
        }
    }

    /// Stops ticking, cancels running polls and publishes an empty snapshot. `start()` may be called again.
    public func stop() {
        ticker?.cancel()
        ticker = nil
        for entry in tracked.values {
            entry.poll?.cancel()
            entry.walk?.cancel()
            entry.space?.cancel()
        }
        tracked = [:]
        publishIfChanged()
    }

    // MARK: - ActivityMonitoring

    /// A new stream; it starts with the latest snapshot, if any.
    public nonisolated func updates() -> AsyncStream<[RemoteID: RemoteActivity]> {
        broadcast.subscribe()
    }

    public func uploadNow(_ id: RemoteID, item: Int) async throws {
        try await client(id).setQueueExpiry(id: item, expiry: -1e9)          // "as soon as possible" [R3]
    }

    public func postpone(_ id: RemoteID, item: Int) async throws {
        try await client(id).setQueueExpiry(id: item, expiry: 1e9)           // far future [R3]
    }

    public func refresh(_ id: RemoteID, recursive: Bool) async throws {
        try await client(id).refresh(dirs: [], recursive: recursive)
    }

    // MARK: - Test hooks

    /// Polls currently running.
    var inFlightCount: Int { tracked.values.filter { $0.poll != nil }.count }

    /// Cache-folder walks currently running.
    var walksInFlight: Int { tracked.values.filter { $0.walk != nil }.count }

    /// The latest published snapshot.
    var snapshot: [RemoteID: RemoteActivity] { published ?? [:] }

    // MARK: - Ticking

    private struct Tracked {
        var generation: Int
        var cursor: LogCursor
        var activity = RemoteActivity()
        var nextDue: Date
        var poll: Task<Void, Never>?
        var lastErrorCount = 0                  // core/stats.errors; a new process starts at 0
        var lastSpaceAt: Date?                  // when `operations/about` was last asked
        var space: Task<Void, Never>?           // `operations/about` in flight; at most one per remote
        var held: ClassifiedError?              // has a MountHealth
        var heldAt: Date?
        var note: ClassifiedError?              // .other or an exit-path class: shown, no health
        var noteAt: Date?
        var reported: MountHealth = .healthy
        var walk: Task<Void, Never>?            // cache-folder walk; at most one per remote
        var measured: Int64?                    // last walk's allocated bytes; nil = unknown or unreadable
        var rcCacheBytes: Int64?                // vfs/stats.diskCache.bytesUsed, the fallback
        var lastReport: CacheReport?            // last one persisted
        var route: MountRoute?                  // from the mount status: decides the helper-file hold
    }

    private struct PollResult {
        var stats: CoreStats?
        var vfs: VfsStats?
        var queue: [QueueItem]?                 // as read, helper files included
    }

    private func tick() async {
        let statuses = await mounts.statuses()
        let mountedStatuses = statuses.values.filter { if case .mounted = $0.phase { true } else { false } }
        let mounted = Set(mountedStatuses.map(\.remoteID))
        let now = clock.now()
        for (gone, stale) in tracked where !mounted.contains(gone) {
            stale.poll?.cancel()
            stale.walk?.cancel()
            stale.space?.cancel()
            tracked[gone] = nil
        }
        for status in mountedStatuses {
            let id = status.remoteID
            if tracked[id] == nil {
                nextGeneration += 1
                tracked[id] = Tracked(generation: nextGeneration, cursor: LogCursor(file: paths.logFile(for: id), fs: fs),
                                      nextDue: now)
            }
            tracked[id]?.route = status.route
        }
        publishIfChanged()
        for id in mounted.sorted() {
            guard let candidate = tracked[id], candidate.poll == nil, now >= candidate.nextDue else { continue }
            let generation = candidate.generation
            tracked[id]?.poll = Task { await self.poll(id, generation: generation) }
        }
    }

    private func poll(_ id: RemoteID, generation: Int) async {
        let startedAt = clock.now()
        var result = PollResult()
        let route = tracked[id]?.route
        if let rc = await mounts.rcClient(for: id) {
            // The hold first, before the slower calls: a helper file must be held within its 30 s delay.
            if let early = try? await rc.vfsQueue() { await FinderHelperFiles.hold(early, route: route, rc: rc) }
            askSpaceIfDue(id, generation: generation, rc: rc, at: startedAt)
            result.stats = try? await rc.coreStats()
            result.vfs = try? await rc.vfsStats()
            result.queue = try? await rc.vfsQueue()
            if let queue = result.queue { await FinderHelperFiles.hold(queue, route: route, rc: rc) }
        }
        guard !Task.isCancelled, var entry = tracked[id], entry.generation == generation else { return }

        let now = clock.now()
        apply(result, to: &entry, now: now)
        if let disk = result.vfs?.diskCache {
            persist(id, disk, queue: result.queue, in: &entry)
            measureCache(id, generation: generation, disk, in: &entry)
        }
        let health = Self.health(of: entry)
        let changed = health != entry.reported
        entry.reported = health
        tracked[id] = entry
        publishIfChanged()
        if changed { await mounts.report(id, health: health) }

        guard tracked[id]?.generation == generation else { return }
        tracked[id]?.nextDue = now.addingTimeInterval(Self.seconds(Self.isBusy(entry.activity) ? interval : idleInterval))
        tracked[id]?.poll = nil
    }

    private func apply(_ result: PollResult, to entry: inout Tracked, now: Date) {
        let route = entry.route
        if let queue = result.queue { entry.activity.queue = FinderHelperFiles.visible(queue, route: route) }
        if let stats = result.stats {
            entry.activity.transferring = FinderHelperFiles.visible(stats.transferring ?? [], route: route)
        }
        if let cache = result.vfs?.diskCache {
            let counted = FinderHelperFiles.counters(queued: cache.uploadsQueued, inProgress: cache.uploadsInProgress,
                                                     queue: result.queue ?? [], route: route)
            entry.activity.uploadsInProgress = counted.inProgress
            entry.activity.uploadsQueued = counted.queued
            entry.rcCacheBytes = cache.bytesUsed
            entry.activity.cacheBytesUsed = entry.measured ?? cache.bytesUsed
            entry.activity.cacheOutOfSpace = cache.outOfSpace
            entry.activity.erroredFiles = cache.erroredFiles
        }
        for line in entry.cursor.readNewLines() {
            if ErrorClassifier.isSuccess(line) {
                Self.clear(&entry)
            } else if let error = ErrorClassifier.classify(line: line) {
                Self.record(error, in: &entry, at: now)
            }
        }
        if let stats = result.stats {
            if stats.errors > entry.lastErrorCount, let text = stats.lastError,
               let error = ErrorClassifier.classify(lastError: text) {
                Self.record(error, in: &entry, at: now)
            }
            entry.lastErrorCount = stats.errors
        }
        Self.expire(&entry, now: now)
        entry.activity.lastError = entry.held ?? entry.note
    }

    // MARK: - Space

    /// Asks `operations/about` in its own task every `spaceInterval` (unless one is still in flight), so a slow
    /// answer never holds up the poll and the next hold. A failed answer keeps the last known space.
    private func askSpaceIfDue(_ id: RemoteID, generation: Int, rc: any RcClienting, at now: Date) {
        guard let entry = tracked[id], entry.generation == generation, entry.space == nil else { return }
        if let last = entry.lastSpaceAt, now.timeIntervalSince(last) < Self.seconds(Self.spaceInterval) { return }
        tracked[id]?.lastSpaceAt = now
        tracked[id]?.space = Task {
            let space = try? await rc.about(fs: "\(id):")
            self.spaceAnswered(id, generation: generation, space: space)   // the task runs on this actor
        }
    }

    private func spaceAnswered(_ id: RemoteID, generation: Int, space: SpaceUsage?) {
        guard var entry = tracked[id], entry.generation == generation else { return }
        entry.space = nil
        if let space { entry.activity.space = space }
        tracked[id] = entry
        publishIfChanged()
    }

    // MARK: - Cache figure and report (R4)

    /// Starts a walk of the reported folders unless one is still running (then this poll skips it). A report that
    /// fails the janitor's path checks is never walked: the figure is rc's.
    private func measureCache(_ id: RemoteID, generation: Int, _ disk: VfsStats.DiskCache, in entry: inout Tracked) {
        let folders = [disk.path, disk.pathMeta].compactMap {
            CacheJanitor.validated($0, cacheDir: paths.cacheDir, fs: fs)
        }
        guard folders.count == 2 else {
            entry.measured = nil
            entry.activity.cacheBytesUsed = disk.bytesUsed
            return
        }
        guard entry.walk == nil else { return }
        let files = fs
        entry.walk = Task {
            let size = await Self.allocatedSize(of: folders, fs: files)
            self.walked(id, generation: generation, size: size)   // the task runs on this actor
        }
    }

    /// Sum of allocated sizes, off the actor (a big cache takes a while); a folder not there yet holds 0, one that
    /// cannot be read makes the whole answer unknown (nil).
    @concurrent
    private static func allocatedSize(of folders: [URL], fs: any FileSystemProbing) async -> Int64? {
        var total: Int64 = 0
        for folder in folders where fs.exists(folder) {
            guard let size = try? fs.directorySize(folder) else { return nil }
            total += size
        }
        return total
    }

    private func walked(_ id: RemoteID, generation: Int, size: Int64?) {
        guard var entry = tracked[id], entry.generation == generation else { return }
        entry.walk = nil
        entry.measured = size
        if let figure = size ?? entry.rcCacheBytes { entry.activity.cacheBytesUsed = figure }
        tracked[id] = entry
        publishIfChanged()
    }

    private func persist(_ id: RemoteID, _ disk: VfsStats.DiskCache, queue: [QueueItem]?, in entry: inout Tracked) {
        let pending = FinderHelperFiles.pendingFiles(queue: queue ?? [], disk: disk, route: entry.route)
        let report = CacheReport(remoteID: id, path: disk.path, pathMeta: disk.pathMeta, pendingUploads: pending,
                                 route: entry.route)
        guard report != entry.lastReport else { return }
        if (try? reports.write(report)) != nil { entry.lastReport = report }
    }

    // MARK: - Classification state

    private static func record(_ error: ClassifiedError, in entry: inout Tracked, at now: Date) {
        if ErrorClassifier.health(for: error) != nil {
            entry.held = error
            entry.heldAt = now
        } else {
            entry.note = error
            entry.noteAt = now
        }
    }

    private static func clear(_ entry: inout Tracked) {
        entry.held = nil
        entry.heldAt = nil
        entry.note = nil
        entry.noteAt = nil
    }

    private static func expire(_ entry: inout Tracked, now: Date) {
        let hold = seconds(errorHold)
        if entry.held != .authExpired, let at = entry.heldAt, now.timeIntervalSince(at) >= hold {
            entry.held = nil
            entry.heldAt = nil
        }
        if let at = entry.noteAt, now.timeIntervalSince(at) >= hold {
            entry.note = nil
            entry.noteAt = nil
        }
    }

    private static func health(of entry: Tracked) -> MountHealth {
        let fromError = entry.held.flatMap(ErrorClassifier.health(for:))
        if let severe = fromError, severe == .authExpired || severe == .quotaExceeded { return severe }
        if entry.activity.cacheOutOfSpace { return .cacheFull }
        return fromError ?? .healthy
    }

    private static func isBusy(_ activity: RemoteActivity) -> Bool {
        !activity.queue.isEmpty || !activity.transferring.isEmpty
            || activity.uploadsQueued > 0 || activity.uploadsInProgress > 0
    }

    // MARK: - Helpers

    private func client(_ id: RemoteID) async throws -> any RcClienting {
        guard let rc = await mounts.rcClient(for: id) else { throw ActivityMonitorError.notMounted(id) }
        return rc
    }

    private func publishIfChanged() {
        let current = tracked.mapValues(\.activity)
        guard current != published else { return }
        published = current
        broadcast.send(current)
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}

/// Fan-out of snapshots to every `updates()` stream; a new stream starts with the latest snapshot.
private final class Broadcast: Sendable {
    private struct State {
        var sinks: [UUID: AsyncStream<[RemoteID: RemoteActivity]>.Continuation] = [:]
        var latest: [RemoteID: RemoteActivity]?
    }

    private let state = Mutex(State())

    func subscribe() -> AsyncStream<[RemoteID: RemoteActivity]> {
        let (stream, sink) = AsyncStream.makeStream(of: [RemoteID: RemoteActivity].self,
                                                    bufferingPolicy: .bufferingNewest(16))
        let key = UUID()
        let latest = state.withLock { s in
            s.sinks[key] = sink
            return s.latest
        }
        sink.onTermination = { [weak self] _ in
            self?.state.withLock { s in s.sinks[key] = nil }
        }
        if let latest { sink.yield(latest) }
        return stream
    }

    func send(_ snapshot: [RemoteID: RemoteActivity]) {
        let sinks = state.withLock { s in
            s.latest = snapshot
            return Array(s.sinks.values)
        }
        for sink in sinks { sink.yield(snapshot) }
    }

    deinit {
        for sink in state.withLock({ Array($0.sinks.values) }) { sink.finish() }
    }
}
