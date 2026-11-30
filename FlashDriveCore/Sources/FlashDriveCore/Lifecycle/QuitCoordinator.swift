import Foundation

/// Decides whether quitting would strand uploads, drains them on request, then unmounts everything
/// (01-architecture.md §7 F8).
///
/// Why it exists: neither SIGTERM, SIGINT nor `core/quit` flushes rclone's write-back queue, and rclone logs no
/// warning (06 §4.4, verified). The files survive in the cache and upload on the next mount, but the user would
/// not know. So:
/// - `evaluate()` sums `vfs/queue` sizes and the pending-file counts of EVERY mount that has a process.
///   A live mount whose numbers cannot be read is treated as "might have uploads": the answer is `.confirm`.
/// - `uploadThenQuit` is the verified drain recipe: `vfs/queue-set-expiry -1e9` on every item ("as soon as
///   possible"), then poll every second until, for every mount, the queue is empty AND
///   `uploadsQueued == 0 && uploadsInProgress == 0`. It yields the remaining count after each poll and finishes
///   at 0 or when `timeout` has passed (the last value is then > 0). A mount that stops answering, or goes away,
///   while it still owed uploads keeps its last count, so the stream never reports a false zero.
/// - `finalize()` is `unmountAll(.quit)`, then a bounded wait for the processes to exit.
/// - Finder helper files (every route, `FinderHelperFiles`): they are never counted, never told to upload and never
///   waited for. `evaluate()` only reads; each `uploadThenQuit` reading holds back any helper file a write gave a
///   normal delay again, so none uploads while the drain runs.
///
/// Nothing here mutates anything except the expiry calls in `uploadThenQuit` and the unmount in `finalize`.
public actor QuitCoordinator: QuitCoordinating {
    /// "As soon as possible" for `vfs/queue-set-expiry` [R3].
    static let expedite: Double = -1e9
    static let pollInterval: Duration = .seconds(1)
    /// How long `finalize` waits for every process to exit after `unmountAll` (10 s unmount watch + margin, §3.5).
    static let finalizeCap: Duration = .seconds(15)
    static let finalizePoll: Duration = .milliseconds(250)

    private let mounts: any MountManaging
    private let clock: any Clock

    public init(mounts: any MountManaging, clock: any Clock) {
        self.mounts = mounts
        self.clock = clock
    }

    // MARK: - QuitCoordinating

    public func evaluate() async -> QuitDecision {
        var files = 0
        var bytes: Int64 = 0
        var unreadable = false
        for (id, status) in await liveRemotes() {
            guard let rc = await mounts.rcClient(for: id) else { continue }
            guard let pending = await Self.read(rc, route: status.route) else {
                unreadable = true
                continue
            }
            files += pending.files
            bytes += pending.bytes
        }
        return files == 0 && !unreadable ? .quitNow : .confirm(pendingFiles: files, pendingBytes: bytes)
    }

    public nonisolated func uploadThenQuit(timeout: Duration) -> AsyncStream<Int> {
        let (stream, continuation) = AsyncStream.makeStream(of: Int.self, bufferingPolicy: .unbounded)
        let task = Task { await self.drain(timeout: timeout, into: continuation) }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    public func finalize() async {
        await mounts.unmountAll(reason: .quit)
        let start = clock.now()
        while !(await liveRemotes().isEmpty) {
            let left = Self.finalizeCap.timeInterval - clock.now().timeIntervalSince(start)
            guard left > 0 else { return }
            do {
                try await clock.sleep(for: min(Self.finalizePoll, .seconds(left)))
            } catch {
                return
            }
        }
    }

    // MARK: - Draining

    private func drain(timeout: Duration, into continuation: AsyncStream<Int>.Continuation) async {
        defer { continuation.finish() }
        let deadline = clock.now().addingTimeInterval(timeout.timeInterval)
        var expedited: [RemoteID: Set<Int>] = [:]
        var lastKnown: [RemoteID: Int] = [:]
        while !Task.isCancelled {
            let live = await liveRemotes()
            var remaining = 0
            for id in Set(live.keys).union(lastKnown.keys).sorted() {
                let client: (any RcClienting)? = live[id] == nil ? nil : await mounts.rcClient(for: id)
                guard let rc = client, let status = live[id], let pending = await Self.read(rc, route: status.route) else {
                    // Gone or not answering: whatever it owed is still owed (unknown on first sight counts as 1).
                    let owed = lastKnown[id] ?? (live[id] == nil ? 0 : 1)
                    remaining += owed
                    continue
                }
                await FinderHelperFiles.hold(pending.queue, route: status.route, rc: rc)
                for item in pending.items where !(expedited[id]?.contains(item.id) ?? false) {
                    if (try? await rc.setQueueExpiry(id: item.id, expiry: Self.expedite)) != nil {
                        expedited[id, default: []].insert(item.id)
                    }
                }
                lastKnown[id] = pending.files
                remaining += pending.files
            }
            if Task.isCancelled { return }
            continuation.yield(remaining)
            let left = deadline.timeIntervalSince(clock.now())
            guard remaining > 0, left > 0 else { return }
            do {
                try await clock.sleep(for: min(Self.pollInterval, .seconds(left)))
            } catch {
                return
            }
        }
    }

    // MARK: - Reading

    struct Pending: Equatable, Sendable {
        var files: Int
        var bytes: Int64
        /// The items still owed: Finder helper files left out where they are held back.
        var items: [QueueItem]
        /// The queue as read, helper files included (for the drain's hold).
        var queue: [QueueItem]
    }

    /// Read only. Both `vfs/stats` and `vfs/queue` must answer; otherwise the mount's state is unknown (nil). The
    /// counters are read first, so every helper file they include is in the queue read after them, and is left out.
    /// files = max(queue length, uploadsQueued + uploadsInProgress): the drain is done only when both are zero.
    static func read(_ rc: any RcClienting, route: MountRoute?) async -> Pending? {
        guard let stats = try? await rc.vfsStats(), let queue = try? await rc.vfsQueue() else { return nil }
        let owed = FinderHelperFiles.visible(queue, route: route)
        let files = FinderHelperFiles.pendingFiles(queue: queue, disk: stats.diskCache, route: route)
        return Pending(files: files, bytes: owed.reduce(Int64(0)) { $0 + $1.size }, items: owed, queue: queue)
    }

    /// Remotes whose rclone process may be running, so quitting could strand their uploads.
    private func liveRemotes() async -> [RemoteID: MountStatus] {
        await mounts.statuses().filter { Self.hasProcess($0.value.phase) }
    }

    static func hasProcess(_ phase: MountPhase) -> Bool {
        switch phase {
        case .starting, .mounted, .draining, .unmounting, .unmountStuck, .stopping: true
        case .unmounted, .blocked, .preparing, .backingOff, .failed: false
        }
    }
}
