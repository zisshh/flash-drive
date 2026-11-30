import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// Finder's helper files (01-architecture.md §4.6, F20): the name rule, the one decision (every route), which queue
/// items a reading holds back, the hold's rc calls, and the pending counts that leave them out.
@Suite("Finder helper files")
struct FinderHelperFilesTests {
    static func item(_ name: String, id: Int = 1, expiry: Double = 25, tries: Int = 0, uploading: Bool = false,
                     size: Int64 = 6_148) -> QueueItem {
        QueueItem(name: name, id: id, size: size, expiry: expiry, tries: tries, delay: 30, uploading: uploading)
    }

    // MARK: - The rule

    @Test(arguments: [".DS_Store", "._x", "._", "a/.DS_Store", "a/b/._photo.jpg", "._dir/._x"])
    func helperNamesMatch(_ name: String) {
        #expect(FinderHelperFiles.matches(name))
    }

    @Test(arguments: ["a.bin", ".DS_Store.txt", "x.DS_Store", "_x", ".x", "a._b", "._dir/file", ".ds_store", ""])
    func otherNamesDoNotMatch(_ name: String) {
        #expect(!FinderHelperFiles.matches(name))
    }

    /// A kept cache is reloaded by the next mount whatever its route (the owner installed FUSE-T meanwhile), so the
    /// rule does not depend on the route (review N1).
    @Test(arguments: [MountRoute.nfsmount, .fuseTFSKit, .fuseTNFS, .macFUSEFSKit, nil])
    func everyRouteHoldsThemBack(_ route: MountRoute?) {
        #expect(FinderHelperFiles.heldBack(on: route))
    }

    // MARK: - What a reading holds

    /// A write gives an item a normal delay (30 s, counting down); rclone gives a held one a new normal delay when it
    /// is written again, renamed (or its folder is), or reloaded after a restart. Each is held (again); an item
    /// already held, uploading, or not a helper file is not.
    @Test func aReadingHoldsEveryHelperFileOnANormalDelayAndNothingElse() {
        let queue = [Self.item("a.bin", id: 1), Self.item("d/.DS_Store", id: 2), Self.item("._near", id: 3, expiry: 0.5),
                     Self.item("._late", id: 4, expiry: -3), Self.item("._up", id: 5, uploading: true),
                     Self.item("._held", id: 6, expiry: 999_999_990), Self.item("._rewritten", id: 7, expiry: 29.7),
                     Self.item("._tried", id: 8, tries: 2)]
        for route: MountRoute? in [.nfsmount, .fuseTFSKit, .fuseTNFS, .macFUSEFSKit, nil] {
            #expect(FinderHelperFiles.toHold(queue, route: route) == [2, 3, 4, 7, 8])
        }
    }

    @Test func theHoldSetsAFarFutureExpiryOnEachAndNothingElse() async {
        let rc = FakeRcClient()
        let queue = [Self.item("a.bin", id: 1), Self.item(".DS_Store", id: 2), Self.item("x/._y", id: 3)]
        #expect(await FinderHelperFiles.hold(queue, route: .nfsmount, rc: rc) == 2)
        #expect(rc.calls == [.setQueueExpiry(id: 2, expiry: 1e9), .setQueueExpiry(id: 3, expiry: 1e9)])
        #expect(FinderHelperFiles.holdExpiry > FinderHelperFiles.heldAbove)
    }

    @Test func aRefusedHoldChangesNothingAndIsTriedAgainNextReading() async {
        let rc = FakeRcClient { $0.setQueueExpiryError = .http(status: 500, body: "boom") }
        let queue = [Self.item(".DS_Store", id: 2)]
        #expect(await FinderHelperFiles.hold(queue, route: .nfsmount, rc: rc) == 0)
        rc.configure { $0.setQueueExpiryError = nil }
        #expect(await FinderHelperFiles.hold(queue, route: .nfsmount, rc: rc) == 1)
        #expect(rc.calls == [.setQueueExpiry(id: 2, expiry: 1e9), .setQueueExpiry(id: 2, expiry: 1e9)])
    }

    @Test func aFUSERouteHoldsAReloadedHelperFileToo() async {
        let rc = FakeRcClient()
        #expect(await FinderHelperFiles.hold([Self.item(".DS_Store", expiry: 30)], route: .macFUSEFSKit, rc: rc) == 1)
        #expect(rc.calls == [.setQueueExpiry(id: 1, expiry: 1e9)])
    }

    // MARK: - Pending counts

    @Test func helpersAreLeftOutOfTheQueueTransfersAndCountersOnEveryRoute() {
        let queue = [Self.item("a.bin", id: 1), Self.item(".DS_Store", id: 2), Self.item("._b", id: 3, uploading: true)]
        let transfers = [CoreStats.Transfer(name: "._b", size: 1, bytes: 0, percentage: 0, speed: 0),
                         CoreStats.Transfer(name: "a.bin", size: 1, bytes: 0, percentage: 0, speed: 0)]
        for route: MountRoute? in [.nfsmount, .fuseTFSKit, .fuseTNFS, .macFUSEFSKit, nil] {
            #expect(FinderHelperFiles.visible(queue, route: route).map(\.id) == [1])
            #expect(FinderHelperFiles.visible(transfers, route: route).map(\.name) == ["a.bin"])
            let counted = FinderHelperFiles.counters(queued: 2, inProgress: 1, queue: queue, route: route)
            #expect(counted.queued == 1 && counted.inProgress == 0)
        }
        // Never below zero, even when the queue holds more helpers than the counters saw.
        let low = FinderHelperFiles.counters(queued: 0, inProgress: 0, queue: queue, route: .nfsmount)
        #expect(low.queued == 0 && low.inProgress == 0)
    }

    @Test func pendingFilesIsTheLargerOfTheVisibleQueueAndTheAdjustedCounters() {
        func disk(_ queued: Int, _ inProgress: Int) -> VfsStats.DiskCache {
            .init(bytesUsed: 0, erroredFiles: 0, files: 0, outOfSpace: false, path: "/c", uploadsInProgress: inProgress,
                  uploadsQueued: queued, pathMeta: "/m")
        }
        let helpersOnly = [Self.item(".DS_Store", id: 1), Self.item("._x", id: 2)]
        #expect(FinderHelperFiles.pendingFiles(queue: helpersOnly, disk: disk(2, 0), route: .nfsmount) == 0)
        #expect(FinderHelperFiles.pendingFiles(queue: helpersOnly, disk: disk(2, 0), route: .fuseTNFS) == 0)
        let mixed = [Self.item(".DS_Store", id: 1), Self.item("a.bin", id: 2)]
        #expect(FinderHelperFiles.pendingFiles(queue: mixed, disk: disk(2, 1), route: .nfsmount) == 2)
        #expect(FinderHelperFiles.pendingFiles(queue: [], disk: disk(0, 1), route: .nfsmount) == 1)
        #expect(FinderHelperFiles.pendingFiles(queue: mixed, disk: nil, route: .nfsmount) == 1)
    }
}

/// The helper files are held at every reading that could let one upload (the menu's poll, the eject flush and
/// drain, the quit drain), never told to upload, and never reach what the owner sees or waits on: the menu's
/// activity, the cache report, the quit gate and its drain, the eject drain, and the cache clean-up.
@Suite("Finder helper files in the counts")
struct HelperFileCountTests {
    static let helper = FinderHelperFilesTests.item("Photos/.DS_Store", id: 7)
    static let owed = FinderHelperFilesTests.item("Photos/a.jpg", id: 8, size: 1_000)
    static let hold = FakeRcClient.Call.setQueueExpiry(id: 7, expiry: 1e9)
    /// The same helper file reloaded from a kept cache after a restart: a normal delay again.
    static let reloaded = FinderHelperFilesTests.item("Photos/.DS_Store", id: 7, expiry: 30)

    static func stats(queued: Int, inProgress: Int = 0) -> VfsStats {
        VfsStats(fs: "/x", diskCache: .init(bytesUsed: 1, erroredFiles: 0, files: 2, outOfSpace: false,
                                            path: "/c/vfs/gd", uploadsInProgress: inProgress, uploadsQueued: queued,
                                            pathMeta: "/c/vfsMeta/gd"))
    }

    static func expiries(_ rc: FakeRcClient) -> [FakeRcClient.Call] {
        rc.calls.filter { if case .setQueueExpiry = $0 { true } else { false } }
    }

    @Test func theMenuHoldsAHelperFileAndNeverListsOrCountsIt() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd", route: .nfsmount))
        rc.configure {
            $0.vfsStats = [.success(Self.stats(queued: 2))]
            $0.queue = [.success([Self.helper, Self.owed])]
        }
        await h.start()

        let activity = try #require(await h.activity("gd"))
        #expect(activity.queue == [Self.owed])
        #expect(activity.uploadsQueued == 1)
        #expect(!Self.expiries(rc).isEmpty && Self.expiries(rc).allSatisfy { $0 == Self.hold })   // real file alone
        // The early reading and hold come before anything slower; then the counters, then the queue they adjust.
        let reads = rc.calls.filter { $0 == .vfsStats || $0 == .vfsQueue || $0 == .coreStats }
        #expect(reads.prefix(4) == [.vfsQueue, .coreStats, .vfsStats, .vfsQueue])
        #expect(rc.calls.prefix(2) == [.vfsQueue, Self.hold])
        let report = try #require(CacheReportStore(paths: ActivityMonitorTests.paths, fs: h.fs).read("gd"))
        #expect(report.pendingUploads == 1)
        #expect(report.helperFilesHeldBack == true)
        await h.monitor.stop()
    }

    /// Finder rewrites a held helper file (or it is renamed, or reloaded after a restart): rclone puts it back on a
    /// normal delay, and the next poll holds it again. One already held is not called for again.
    @Test func aHelperFileBackOnANormalDelayIsHeldAgainAtTheNextPoll() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd", route: .nfsmount))
        let held = FinderHelperFilesTests.item("Photos/.DS_Store", id: 7, expiry: 999_999_000)
        let rewritten = FinderHelperFilesTests.item("Photos/.DS_Store", id: 7, expiry: 29.7)
        rc.configure {
            $0.vfsStats = [.success(Self.stats(queued: 1))]
            // Two readings per poll: t = 0 helper (held), held; t = 5 held, held; t = 10 rewritten (held again
            // at the early reading), held.
            $0.queue = [.success([Self.helper]), .success([held]), .success([held]), .success([held]),
                        .success([rewritten]), .success([held])]
        }
        await h.start()
        #expect(Self.expiries(rc) == [Self.hold])
        await h.advance(seconds: 20)                                           // idle polls every 5 s
        #expect(Self.expiries(rc) == [Self.hold, Self.hold])
        #expect(await h.activity("gd")?.queue.isEmpty == true)
        await h.monitor.stop()
    }

    /// Review N1: a cache kept on the built-in mode is reloaded by a FUSE route (FUSE-T installed meanwhile), each
    /// helper file on a normal delay again. The poll there holds it, never lists or counts it, and marks the report.
    @Test(arguments: [MountRoute.fuseTFSKit, .fuseTNFS, .macFUSEFSKit])
    func aFUSERoutesPollHoldsAReloadedHelperFile(_ route: MountRoute) async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd", route: route))
        rc.configure {
            $0.vfsStats = [.success(Self.stats(queued: 2))]
            $0.queue = [.success([Self.reloaded, Self.owed])]
        }
        await h.start()
        let activity = try #require(await h.activity("gd"))
        #expect(activity.queue == [Self.owed])
        #expect(activity.uploadsQueued == 1)
        #expect(!Self.expiries(rc).isEmpty && Self.expiries(rc).allSatisfy { $0 == Self.hold })
        #expect(CacheReportStore(paths: ActivityMonitorTests.paths, fs: h.fs).read("gd")?.helperFilesHeldBack == true)
        await h.monitor.stop()
    }

    /// Review N3: the storage-usage call runs in its own task. While it hangs, the polls (and their holds) go on
    /// every 5 s; its answer arrives later.
    @Test func aSlowStorageUsageCallDoesNotDelayTheNextHold() async throws {
        let h = MonitorHarness()
        let gate = AboutGate()
        h.mount("gd", rc: gate, route: .nfsmount)
        gate.inner.configure { $0.queue = [.success([Self.reloaded])] }
        await h.start()
        #expect(Self.expiries(gate.inner).count == 2)                    // both readings of the first poll
        await h.advance(seconds: 10)
        #expect(gate.inner.calls.filter { $0 == .coreStats }.count == 3)  // t = 0, 5, 10, with `about` still open
        #expect(Self.expiries(gate.inner).count == 6)
        #expect(await h.activity("gd")?.space == nil)
        gate.release()
        #expect(await eventually { await h.activity("gd")?.space == SpaceUsage(total: 100, used: 10, free: 90) })
        await h.monitor.stop()
    }

    /// The quit gate only reads (F4): no hold, no expiry call, from asking whether it may quit.
    @Test func theQuitGateOnlyReadsAndCountsOnlyRealFiles() async {
        let rc = FakeRcClient { $0.queue = [.success([Self.helper, Self.owed])]
                                $0.vfsStats = [.success(Self.stats(queued: 2))] }
        let coordinator = QuitCoordinator(mounts: QuitCoordinatorTests.mounts([("a", rc)]), clock: FakeClock())
        #expect(await coordinator.evaluate() == .confirm(pendingFiles: 1, pendingBytes: 1_000))
        #expect(Self.expiries(rc).isEmpty)
    }

    @Test func onlyHelperFilesLeftMeansQuitAtOnce() async {
        let rc = FakeRcClient { $0.queue = [.success([Self.helper])]
                                $0.vfsStats = [.success(Self.stats(queued: 1))] }
        let coordinator = QuitCoordinator(mounts: QuitCoordinatorTests.mounts([("a", rc)]), clock: FakeClock())
        #expect(await coordinator.evaluate() == .quitNow)
        #expect(Self.expiries(rc).isEmpty)
    }

    @Test func theQuitDrainHoldsAHelperFileAndNeverTellsItToUpload() async {
        let rc = FakeRcClient { $0.queue = [.success([Self.helper, Self.owed]), .success([Self.helper])]
                                $0.vfsStats = [.success(Self.stats(queued: 2)), .success(Self.stats(queued: 1))] }
        let clock = FakeClock()
        let coordinator = QuitCoordinator(mounts: QuitCoordinatorTests.mounts([("a", rc)]), clock: clock)
        let values = await QuitCoordinatorTests.collect(coordinator.uploadThenQuit(timeout: .minutes(10)), clock: clock)
        #expect(values.last == 0)
        #expect(rc.calls.contains(.setQueueExpiry(id: 8, expiry: -1e9)))
        #expect(rc.calls.contains(Self.hold))
        #expect(!rc.calls.contains(.setQueueExpiry(id: 7, expiry: -1e9)))
    }

    @Test func theEjectDrainHoldsNeverExpeditesAHelperFileAndFinishesWithoutIt() async throws {
        let h = MountHarness()
        _ = try #require(await h.mountUp())
        h.rc.configure {
            $0.queue = [.success([Self.helper, Self.owed]), .success([Self.helper, Self.owed]), .success([Self.helper])]
            $0.vfsStats = [.success(Self.stats(queued: 2)), .success(Self.stats(queued: 2)), .success(Self.stats(queued: 1))]
        }
        await h.manager.eject("fd1", waitForUploads: true, reason: .user)
        await h.until(kind: "draining")
        await h.pass(4, step: 0.5)
        await h.until("unmounted with nothing pending") { $0 == .unmounted(lastKnownPending: 0) }
        #expect(h.rc.calls.contains(.setQueueExpiry(id: 8, expiry: -1e9)))
        #expect(h.rc.calls.contains(Self.hold))
        #expect(!h.rc.calls.contains(.setQueueExpiry(id: 7, expiry: -1e9)))
    }

    @Test(arguments: [MountRoute.fuseTFSKit, .fuseTNFS, .macFUSEFSKit])
    func aFUSERoutesQuitDrainHoldsAReloadedHelperFileAndNeverTellsItToUpload(_ route: MountRoute) async {
        // The gate's reading, then the drain's.
        let rc = FakeRcClient { $0.queue = [.success([Self.reloaded, Self.owed]), .success([Self.reloaded, Self.owed]),
                                            .success([Self.reloaded])]
                                $0.vfsStats = [.success(Self.stats(queued: 2)), .success(Self.stats(queued: 2)),
                                               .success(Self.stats(queued: 1))] }
        let clock = FakeClock()
        let mounts = QuitCoordinatorTests.mounts([("a", rc)], route: route)
        let coordinator = QuitCoordinator(mounts: mounts, clock: clock)
        #expect(await coordinator.evaluate() == .confirm(pendingFiles: 1, pendingBytes: 1_000))
        let values = await QuitCoordinatorTests.collect(coordinator.uploadThenQuit(timeout: .minutes(10)), clock: clock)
        #expect(values.last == 0)
        #expect(rc.calls.contains(.setQueueExpiry(id: 8, expiry: -1e9)))
        #expect(rc.calls.contains(Self.hold))
        #expect(!rc.calls.contains(.setQueueExpiry(id: 7, expiry: -1e9)))
    }

    @Test func aFUSERoutesEjectDrainHoldsAReloadedHelperFileAndNeverExpeditesIt() async throws {
        let h = MountHarness()
        h.builder.routeChoice.withLock { $0 = .fuseTNFS }
        _ = try #require(await h.mountUp())
        #expect(await h.manager.statuses()["fd1"]?.route == .fuseTNFS)
        h.rc.configure {
            $0.queue = [.success([Self.reloaded, Self.owed]), .success([Self.reloaded, Self.owed]),
                        .success([Self.reloaded])]
            $0.vfsStats = [.success(Self.stats(queued: 2)), .success(Self.stats(queued: 2)), .success(Self.stats(queued: 1))]
        }
        await h.manager.eject("fd1", waitForUploads: true, reason: .user)
        await h.until(kind: "draining")
        await h.pass(4, step: 0.5)
        await h.until("unmounted with nothing pending") { $0 == .unmounted(lastKnownPending: 0) }
        #expect(h.rc.calls.contains(.setQueueExpiry(id: 8, expiry: -1e9)))
        #expect(h.rc.calls.contains(Self.hold))
        #expect(!h.rc.calls.contains(.setQueueExpiry(id: 7, expiry: -1e9)))
    }

    /// The health poll's count (the phase's `lastKnownPending`, which the cache clean-up checks) leaves held helper
    /// files out too, so a quit with only them left gives the cache back.
    @Test func theHealthPollDoesNotCountHeldHelperFiles() async throws {
        let h = MountHarness()
        _ = try #require(await h.mountUp())
        h.rc.configure {
            $0.queue = [.success([Self.helper])]
            $0.vfsStats = [.success(Self.stats(queued: 1))]
        }
        await h.pass(12, step: 0.5)
        await h.manager.unmountAll(reason: .quit)
        await h.until("unmounted with nothing pending") { $0 == .unmounted(lastKnownPending: 0) }
    }

    @Test func theHealthPollStillCountsARealFile() async throws {
        let h = MountHarness()
        _ = try #require(await h.mountUp())
        h.rc.configure {
            $0.queue = [.success([Self.helper, Self.owed])]
            $0.vfsStats = [.success(Self.stats(queued: 2))]
        }
        await h.pass(12, step: 0.5)
        await h.manager.unmountAll(reason: .quit)
        await h.until("unmounted owing one") { $0 == .unmounted(lastKnownPending: 1) }
    }
}

/// The cache clean-up (`CacheJanitor`, R4) treats held-back helper files as nothing pending: they never upload, so
/// leftovers that are only helper files are given back, and the helper files with them.
@Suite("Finder helper files and the cache clean-up")
struct HelperFileCacheTests {
    typealias Base = CacheJanitorTests
    typealias Reclaim = CacheJanitorReclaimTests

    /// fd1's cache: one clean real file, plus Dirty helper files at the top and in a folder.
    static func fileSystemWithHeldHelpers() -> FakeFileSystem {
        let fs = Reclaim.populatedFileSystem()
        for rel in [".DS_Store", "Photos/.DS_Store", "Photos/._a.jpg"] {
            fs.addFile(Base.cached("vfs/fd1/\(rel)"), data: Data(count: 10), allocatedSize: 4_096)
            fs.addFile(Base.cached("vfsMeta/fd1/\(rel)"), data: Reclaim.meta(dirty: true), allocatedSize: 4_096)
        }
        return fs
    }

    /// The report says helper files were held back, `usage` having seen only them pending.
    static func heldBackReport(_ rig: Base.Rig, route: MountRoute = .nfsmount) async {
        let rc = Reclaim.rc("fd1", queued: 3)
        rc.configure { $0.queue = [.success([FinderHelperFilesTests.item(".DS_Store", id: 1),
                                             FinderHelperFilesTests.item("Photos/.DS_Store", id: 2),
                                             FinderHelperFilesTests.item("Photos/._a.jpg", id: 3)])] }
        rig.mounted("fd1", rc, route: route)
        _ = await rig.janitor.usage("fd1")
        Reclaim.unmount(rig, "fd1")
    }

    @Test(arguments: [MountRoute.nfsmount, .fuseTFSKit, .fuseTNFS, .macFUSEFSKit])
    func leftoversThatAreOnlyHeldHelperFilesAreGivenBack(_ route: MountRoute) async throws {
        let rig = Base.Rig(fs: Self.fileSystemWithHeldHelpers())
        await Self.heldBackReport(rig, route: route)
        let report = try #require(CacheReportStore(paths: Base.paths, fs: rig.fs).read("fd1"))
        #expect(report.pendingUploads == 0 && report.helperFilesHeldBack == true)
        #expect(try await rig.janitor.reclaim("fd1") > 0)
        #expect(!rig.fs.exists(Base.cached("vfs/fd1")) && !rig.fs.exists(Base.cached("vfsMeta/fd1")))
        #expect(rig.fs.exists(Base.cached("vfsMeta/fd2/Photos/a.jpg")))
    }

    @Test(arguments: [MountRoute.nfsmount, .fuseTNFS])
    func aDirtyRealFileBesideThemStillKeepsTheCache(_ route: MountRoute) async {
        let fs = Self.fileSystemWithHeldHelpers()
        fs.addFile(Base.cached("vfsMeta/fd1/Docs/real.bin"), data: Reclaim.meta(dirty: true))
        let rig = Base.Rig(fs: fs)
        await Self.heldBackReport(rig, route: route)
        let before = fs.allPaths
        let error = await Reclaim.error { try await rig.janitor.reclaim("fd1") }
        #expect(error as? CacheJanitorError == .pendingUploads(1))
        #expect(fs.allPaths == before)
    }

    /// A report without the mark (written before it existed) counts every Dirty item.
    @Test func withoutTheMarkDirtyHelperFilesCount() async throws {
        let rig = Base.Rig(fs: Self.fileSystemWithHeldHelpers())
        await Reclaim.reportedThenUnmounted(rig, "fd1")
        let store = CacheReportStore(paths: Base.paths, fs: rig.fs)
        var report = try #require(store.read("fd1"))
        #expect(report.helperFilesHeldBack == true)
        report.helperFilesHeldBack = nil
        try store.write(report)
        let error = await Reclaim.error { try await rig.janitor.reclaim("fd1") }
        #expect(error as? CacheJanitorError == .pendingUploads(3))
    }

    @Test func clearCacheIsNotRefusedForHeldHelperFiles() async throws {
        let rig = Base.Rig()
        let rc = Base.rc(path: Base.cached("vfs/fd1"), pathMeta: Base.cached("vfsMeta/fd1"), queued: 1)
        rc.configure { $0.queue = [.success([FinderHelperFilesTests.item(".DS_Store", id: 1)])] }
        rig.mounted("fd1", rc)
        try await rig.janitor.clear("fd1")
        #expect(!rig.fs.exists(Base.cached("vfs/fd1")))
        #expect(rig.fake.calls.last == .mount("fd1"))
        #expect(rc.calls.contains(.vfsQueue))
    }
}

/// An rc client whose `about` hangs until `release()`: a slow storage-usage answer (review N3).
final class AboutGate: RcClienting {
    let inner = FakeRcClient()
    private let waiters = Mutex<(released: Bool, list: [CheckedContinuation<Void, Never>])>((false, []))

    func release() {
        let list = waiters.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.released = true
            defer { state.list = [] }
            return state.list
        }
        for waiter in list { waiter.resume() }
    }

    func about(fs: String) async throws -> SpaceUsage {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = waiters.withLock { state -> Bool in
                if state.released { return true }
                state.list.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
        return try await inner.about(fs: fs)
    }

    func pid() async throws -> Int32 { try await inner.pid() }
    func version() async throws -> String { try await inner.version() }
    func coreStats() async throws -> CoreStats { try await inner.coreStats() }
    func vfsStats() async throws -> VfsStats { try await inner.vfsStats() }
    func vfsQueue() async throws -> [QueueItem] { try await inner.vfsQueue() }
    func setQueueExpiry(id: Int, expiry: Double) async throws { try await inner.setQueueExpiry(id: id, expiry: expiry) }
    func refresh(dirs: [String], recursive: Bool) async throws { try await inner.refresh(dirs: dirs, recursive: recursive) }
    func quit() async throws { try await inner.quit() }
}
