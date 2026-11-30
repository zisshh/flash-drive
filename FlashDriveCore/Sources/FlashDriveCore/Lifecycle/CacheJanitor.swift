import Foundation

/// "Clear cache" and the cache-size figure (01-architecture.md §4.3, §7 F16).
///
/// The janitor NEVER builds a cache path. The folder under `vfs/` depends on the remote type (named remote,
/// alias, `:local:`; verified in review round 1), so it deletes exactly the two folders the remote's own rc
/// reports in `vfs/stats`: `diskCache.path` and `diskCache.pathMeta`. `clear`:
/// 1. needs the remote `mounted` (an `unmounted` one is mounted and the caller gets `.notMountedYet`);
/// 2. refuses with `.pendingUploads(n)` while `uploadsQueued + uploadsInProgress` or the queue length is > 0 (Finder
///    helper files left out where they are held back, `FinderHelperFiles.pendingFiles`: they never upload);
/// 3. refuses with `.unexpectedCachePath(p)` unless BOTH paths are strictly inside `paths.cacheDir`, at least two
///    levels down (never the cache folder itself, nor the `vfs`/`vfsMeta` folders every remote shares);
/// 4. ejects with `waitForUploads: true, reason: .clearCache` and waits for `unmounted`. If the eject ended with
///    uploads still pending ("Eject now"), it mounts again and refuses: deleting would lose them;
/// 5. checks the paths again, deletes exactly those two, then mounts again (also after a failed delete).
///
/// Paths are compared by components after resolving symlinks with `fs.resolvingSymlinks`, so `…/vfs-cache-old` (a shared string prefix),
/// `..`, and a symlink anywhere at or below the cache folder are all refused. A symlink ABOVE the cache folder is
/// fine (for example `/var` vs `/private/var`): both sides resolve to the same components.
///
/// `reclaim`/`reclaimAll` (R4) give the space back after an eject or at quit, from the persisted report of what the
/// mount last said (`CacheReportStore`), with the same path checks; see `reclaim`.
public actor CacheJanitor: CacheJanitoring {
    /// The eject did not end in `unmounted` in time (or the remote went away). Nothing was deleted.
    public struct Stopped: Error, Equatable, Sendable {
        public var phase: MountPhase?
    }

    /// `reclaim` found the remote not `unmounted`, or a run record says an rclone process may still be running.
    /// Nothing was deleted.
    public struct NotUnmounted: Error, Equatable, Sendable {
        public var phase: MountPhase?
        public var runRecordPresent: Bool
    }

    /// One remote's result in `reclaimAll`.
    public enum ReclaimOutcome: Equatable, Sendable {
        case reclaimed(bytes: Int64)        // allocated bytes deleted; 0 when there was nothing
        case pendingUploads(Int)            // kept: the cache holds the only copy of these
        case notUnmounted                   // kept: it is mounted, in transition, failed, or may still run
        case unexpectedCachePath(String)    // kept: a reported folder failed the path checks
        case failed(String)                 // a delete failed (description)

        /// One line for the app's log: the remote and what happened `moment` ("after eject", "at quit"), never a
        /// path or a file name (the strings of `unexpectedCachePath` and `failed` are left out). nil when nothing
        /// was there to give back.
        public func logLine(remote id: RemoteID, _ moment: String) -> String? {
            switch self {
            case .reclaimed(let bytes):
                bytes > 0 ? "Cache of \(id) given back \(moment): \(bytes) bytes." : nil
            case .pendingUploads(let count):
                "Cache of \(id) kept \(moment): \(count) upload\(count == 1 ? "" : "s") pending."
            case .notUnmounted:
                "Cache of \(id) kept \(moment): not unmounted."
            case .unexpectedCachePath:
                "Cache of \(id) kept \(moment): a reported cache folder failed the path checks."
            case .failed:
                "Cache of \(id) not fully given back \(moment): a delete failed."
            }
        }
    }

    /// How long `reclaim` follows an eject that is still draining or unmounting.
    static let reclaimWait: Duration = .seconds(600)
    static let unmountPoll: Duration = .milliseconds(250)
    /// The drain should be instant (nothing was pending), then the 10 s unmount watch; Force needs the user.
    static let unmountTimeout: Duration = .seconds(60)

    private let mounts: any MountManaging
    private let paths: AppPaths
    private let fs: any FileSystemProbing
    private let clock: any Clock
    /// The last `diskCache.path`/`pathMeta`/pending count each remote's mount reported, persisted so `usage` and
    /// `reclaim` still know them after the mount, and the app, are gone.
    private let store: CacheReportStore

    public init(mounts: any MountManaging, paths: AppPaths, fs: any FileSystemProbing) {
        self.init(mounts: mounts, paths: paths, fs: fs, clock: SystemClock())
    }

    /// Tests inject the clock.
    init(mounts: any MountManaging, paths: AppPaths, fs: any FileSystemProbing, clock: any Clock) {
        self.mounts = mounts
        self.paths = paths
        self.fs = fs
        self.clock = clock
        store = CacheReportStore(paths: paths, fs: fs)
    }

    // MARK: - CacheJanitoring

    /// `diskCache.bytesUsed` while mounted; otherwise the allocated size of the last reported folders (08 D6),
    /// or 0 if this remote has never reported them (the report is persisted, so it survives a restart).
    public func usage(_ id: RemoteID) async -> Int64 {
        let status = await mounts.statuses()[id]
        if isMounted(status?.phase),
           let rc = await mounts.rcClient(for: id),
           let disk = try? await rc.vfsStats().diskCache {
            // The queue only to leave held-back helper files out; unread, they count (the safe direction).
            let queue = FinderHelperFiles.heldBack(on: status?.route) ? (try? await rc.vfsQueue()) ?? [] : []
            remember(id, disk, pending: FinderHelperFiles.pendingFiles(queue: queue, disk: disk, route: status?.route),
                     route: status?.route)
            return disk.bytesUsed
        }
        guard let known = store.read(id) else { return 0 }
        return [known.path, known.pathMeta]
            .compactMap { Self.validated($0, cacheDir: paths.cacheDir, fs: fs) }
            .reduce(Int64(0)) { $0 + ((try? fs.directorySize($1)) ?? 0) }
    }

    public func clear(_ id: RemoteID) async throws {
        let status = await mounts.statuses()[id]
        let phase = status?.phase
        guard isMounted(phase) else {
            if case .unmounted? = phase { await mounts.mount(id) }
            throw CacheJanitorError.notMountedYet
        }
        guard let rc = await mounts.rcClient(for: id),
              let stats = try? await rc.vfsStats(),
              let queue = try? await rc.vfsQueue()
        else { throw CacheJanitorError.notMountedYet }
        guard let disk = stats.diskCache else {
            throw CacheJanitorError.unexpectedCachePath("vfs/stats reported no diskCache")
        }
        let pending = FinderHelperFiles.pendingFiles(queue: queue, disk: disk, route: status?.route)
        remember(id, disk, pending: pending, route: status?.route)
        guard pending == 0 else { throw CacheJanitorError.pendingUploads(pending) }
        _ = try targets(disk)

        await mounts.eject(id, waitForUploads: true, reason: .clearCache)
        let leftBehind = try await waitUntilUnmounted(id)
        guard leftBehind == 0 else {
            await mounts.mount(id)
            throw CacheJanitorError.pendingUploads(leftBehind)
        }

        let doomed: [URL]
        do {
            doomed = try targets(disk)          // again: the folders may have changed while it unmounted
        } catch {
            await mounts.mount(id)
            throw error
        }
        var firstFailure: (any Error)?
        for url in doomed where fs.exists(url) {
            do {
                try fs.removeItem(url)
            } catch {
                firstFailure = firstFailure ?? error
            }
        }
        await mounts.mount(id)
        if let firstFailure { throw firstFailure }
    }

    // MARK: - Reclaim (R4)

    /// Gives a remote's cache space back after it has been unmounted (09-cache-footprint.md item 7: rclone leaves
    /// its cache on disk when it quits). Returns the allocated bytes deleted (0 if nothing was known or left).
    ///
    /// Deletes the two folders the remote's own mount last reported (`CacheReportStore`), and only when ALL hold:
    /// 1. the remote is `unmounted` (followed for up to `reclaimWait` while it is still draining or unmounting;
    ///    any other phase is `NotUnmounted`) and no run record is left (`NotUnmounted(runRecordPresent: true)`);
    /// 2. nothing is pending: the phase's `lastKnownPending` and rclone's own metadata (no item marked
    ///    `"Dirty": true`, and every item readable) are 0, else `.pendingUploads(n)`. The phase alone is not enough:
    ///    the launch state and an eject from `backingOff` both say 0 without knowing. The last report's count (one
    ///    monitor poll old) gives way to metadata whose items are all clean, and stands when there is no item.
    ///    When the report says Finder helper files were held back (`helperFilesHeldBack`), metadata items named like
    ///    one (`FinderHelperFiles.matches`) are skipped: held back, they are dirty by design and never upload, so a
    ///    cache holding only them is given back, and them with it;
    /// 3. both folders pass `clear`'s checks (`validated`) and neither is, contains, or sits inside a folder another
    ///    remote reported, else `.unexpectedCachePath(p)`.
    /// It never mounts, ejects or restarts anything. A failed delete still tries the other folder, then throws.
    @discardableResult
    public func reclaim(_ id: RemoteID) async throws -> Int64 {
        try await reclaim(id, waitingUpTo: Self.reclaimWait)
    }

    /// `reclaim` (following the drain and unmount), as a `ReclaimOutcome` instead of a throw: for the composition's
    /// eject, where a refusal is only logged.
    public func reclaimOutcome(_ id: RemoteID) async -> ReclaimOutcome {
        await outcome { try await reclaim(id, waitingUpTo: Self.reclaimWait) }
    }

    /// `reclaim` for every remote with a report, for quit (after `QuitCoordinator.finalize()`); nothing waits, and
    /// one remote's refusal never stops the others.
    public func reclaimAll() async -> [RemoteID: ReclaimOutcome] {
        var outcomes: [RemoteID: ReclaimOutcome] = [:]
        for report in store.all() {
            outcomes[report.remoteID] = await outcome { try await reclaim(report.remoteID, waitingUpTo: .zero) }
        }
        return outcomes
    }

    private func outcome(_ body: () async throws -> Int64) async -> ReclaimOutcome {
        do {
            return .reclaimed(bytes: try await body())
        } catch CacheJanitorError.pendingUploads(let count) {
            return .pendingUploads(count)
        } catch CacheJanitorError.unexpectedCachePath(let path) {
            return .unexpectedCachePath(path)
        } catch is NotUnmounted {
            return .notUnmounted
        } catch {
            return .failed(String(describing: error))
        }
    }

    private func reclaim(_ id: RemoteID, waitingUpTo wait: Duration) async throws -> Int64 {
        let pendingAtExit = try await settledUnmounted(id, waitingUpTo: wait)
        if fs.exists(paths.runFile(for: id)) {
            throw NotUnmounted(phase: .unmounted(lastKnownPending: pendingAtExit), runRecordPresent: true)
        }
        guard pendingAtExit == 0 else { throw CacheJanitorError.pendingUploads(pendingAtExit) }
        guard let report = store.read(id) else { return 0 }

        let doomed = try targets([report.path, report.pathMeta])
        try refuseShared(Array(zip([report.path, report.pathMeta], doomed)), with: id)
        guard doomed.contains(where: fs.exists) else { return 0 }   // already given back: nothing to keep
        let scan = metadataScan(in: doomed[1], depth: 0, skippingHelpers: report.helperFilesHeldBack == true)
        guard scan.unsettled == 0 else { throw CacheJanitorError.pendingUploads(scan.unsettled) }
        // The report is one monitor poll old, so its count can lag (the drain finished and rclone exited within a
        // poll). rclone saves "Dirty" when a file is first written and clears it once uploaded, so items that are all
        // clean are newer and win; with no item to check, the report's count stands.
        guard report.pendingUploads == 0 || scan.items > 0 else {
            throw CacheJanitorError.pendingUploads(report.pendingUploads)
        }

        var freed: Int64 = 0
        var firstFailure: (any Error)?
        for url in doomed where fs.exists(url) {
            let size = (try? fs.directorySize(url)) ?? 0
            do {
                try fs.removeItem(url)
                freed += size
            } catch {
                firstFailure = firstFailure ?? error
            }
        }
        if let firstFailure { throw firstFailure }
        return freed
    }

    /// `lastKnownPending` once the remote is `unmounted`, following a drain or unmount for up to `wait`.
    private func settledUnmounted(_ id: RemoteID, waitingUpTo wait: Duration) async throws -> Int {
        let start = clock.now()
        while true {
            let phase = await mounts.statuses()[id]?.phase
            switch phase {
            case .unmounted(let pending)?:
                return pending
            case .draining?, .unmounting?, .unmountStuck?, .stopping?:
                let left = wait.timeInterval - clock.now().timeIntervalSince(start)
                guard left > 0 else { throw NotUnmounted(phase: phase, runRecordPresent: false) }
                do {
                    try await clock.sleep(for: min(Self.unmountPoll, .seconds(left)))
                } catch {
                    throw NotUnmounted(phase: phase, runRecordPresent: false)
                }
            default:
                throw NotUnmounted(phase: phase, runRecordPresent: false)
            }
        }
    }

    /// Refuses a folder that is, contains, or sits inside any folder another remote reported (two alias remotes
    /// onto the same local folder share one cache folder). Compared by resolved components.
    private func refuseShared(_ mine: [(reported: String, url: URL)], with id: RemoteID) throws {
        let others = store.all().filter { $0.remoteID != id }
            .flatMap { [$0.path, $0.pathMeta] }
            .filter { $0.hasPrefix("/") }
            .map { Self.components(fs.resolvingSymlinks(URL(fileURLWithPath: $0)).path) }
        for (reportedPath, url) in mine {
            let parts = Self.components(fs.resolvingSymlinks(url).path)
            if others.contains(where: { $0.starts(with: parts) || parts.starts(with: $0) }) {
                throw CacheJanitorError.unexpectedCachePath(reportedPath)
            }
        }
    }

    /// Items in rclone's metadata folder that may hold data not uploaded yet: marked `"Dirty": true`, or not
    /// readable as rclone's JSON (unknown counts as pending). A folder that does not exist holds none.
    /// Every item file under rclone's metadata folder, and how many of them are not known to be uploaded. An item
    /// file has the name of the file it describes; with `skippingHelpers`, Finder helper files' items are left out.
    private func metadataScan(in folder: URL, depth: Int, skippingHelpers: Bool) -> (items: Int, unsettled: Int) {
        guard fs.exists(folder) else { return (0, 0) }
        guard depth < Self.maxMetaDepth, let children = try? fs.contentsOfDirectory(folder) else { return (1, 1) }
        return children.reduce((items: 0, unsettled: 0)) { total, child in
            let found: (items: Int, unsettled: Int)
            if fs.isDirectory(child) {
                found = metadataScan(in: child, depth: depth + 1, skippingHelpers: skippingHelpers)
            } else if skippingHelpers, FinderHelperFiles.matches(child.lastPathComponent) {
                found = (0, 0)
            } else {
                found = (1, isClean(child) ? 0 : 1)
            }
            return (total.items + found.items, total.unsettled + found.unsettled)
        }
    }

    private func isClean(_ item: URL) -> Bool {
        guard let data = try? fs.readFile(item, offset: 0, maxLength: Self.maxMetaBytes),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return (info["Dirty"] as? Bool) == false
    }

    static let maxMetaDepth = 64
    static let maxMetaBytes = 1 << 20

    private func remember(_ id: RemoteID, _ disk: VfsStats.DiskCache, pending: Int, route: MountRoute?) {
        let report = CacheReport(remoteID: id, path: disk.path, pathMeta: disk.pathMeta, pendingUploads: pending,
                                 route: route)
        if store.read(id) != report { try? store.write(report) }
    }

    // MARK: - Steps

    private func isMounted(_ phase: MountPhase?) -> Bool {
        if case .mounted? = phase { true } else { false }
    }

    /// Both reported folders, validated; the first bad one is the error.
    private func targets(_ disk: VfsStats.DiskCache) throws -> [URL] {
        try targets([disk.path, disk.pathMeta])
    }

    private func targets(_ reported: [String]) throws -> [URL] {
        try reported.map { path in
            guard let url = Self.validated(path, cacheDir: paths.cacheDir, fs: fs) else {
                throw CacheJanitorError.unexpectedCachePath(path)
            }
            return url
        }
    }

    /// Polls until the remote is `unmounted`; returns its `lastKnownPending`.
    private func waitUntilUnmounted(_ id: RemoteID) async throws -> Int {
        let start = clock.now()
        var last: MountPhase?
        while true {
            guard let phase = await mounts.statuses()[id]?.phase else { throw Stopped(phase: nil) }
            if case .unmounted(let pendingLeft) = phase { return pendingLeft }
            last = phase
            let left = Self.unmountTimeout.timeInterval - clock.now().timeIntervalSince(start)
            guard left > 0 else { throw Stopped(phase: last) }
            do {
                try await clock.sleep(for: min(Self.unmountPoll, .seconds(left)))
            } catch {
                throw Stopped(phase: last)
            }
        }
    }

    // MARK: - Path checks

    /// The URL to delete, or nil unless `reported` is an absolute path strictly inside `cacheDir`, at least two
    /// components below it, with no `..` and no symlink at or below `cacheDir`. Both sides are resolved with
    /// `fs.resolvingSymlinks` and compared component by component, never as strings.
    static func validated(_ reported: String, cacheDir: URL, fs: any FileSystemProbing) -> URL? {
        guard reported.hasPrefix("/") else { return nil }
        let written = reported.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !written.contains("..") else { return nil }
        let lexical = written.filter { $0 != "." }

        let base = components(fs.resolvingSymlinks(cacheDir).path)
        let real = components(fs.resolvingSymlinks(URL(fileURLWithPath: reported)).path)
        guard real.count >= base.count + 2, Array(real.prefix(base.count)) == base else { return nil }
        let below = Array(real.dropFirst(base.count))

        // Everything below the cache folder must be spelled exactly as it resolves (no symlink there), and the
        // part above it must resolve to the cache folder itself.
        let split = lexical.count - below.count
        guard split >= 0, Array(lexical.suffix(below.count)) == below else { return nil }
        let above = "/" + lexical.prefix(split).joined(separator: "/")
        guard components(fs.resolvingSymlinks(URL(fileURLWithPath: above, isDirectory: true)).path) == base else { return nil }
        return URL(fileURLWithPath: "/" + lexical.joined(separator: "/"), isDirectory: true)
    }

    /// Lexical components; `.` dropped, `..` pops.
    static func components(_ path: String) -> [String] {
        var out: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": _ = out.popLast()
            default: out.append(String(part))
            }
        }
        return out
    }
}
