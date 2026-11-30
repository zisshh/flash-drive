import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// S8 CacheJanitor (01-architecture.md §4.3, §7 F16). It deletes exactly the two folders the remote's own rc
/// reports (`diskCache.path`, `pathMeta`), never a path it builds, never while uploads are pending, and only when
/// both are strictly inside `paths.cacheDir`, compared by resolved path components. Every deletion here happens in
/// FakeFileSystem; the symlink cases declare links in it (`addSymlink`), and the real resolver (LocalFileSystem) is only
/// read, never deleted with.
@Suite("CacheJanitor")
struct CacheJanitorTests {
    static let paths = AppPaths.standard(home: URL(fileURLWithPath: "/Users/test", isDirectory: true))
    static var cache: URL { paths.cacheDir }
    static func cached(_ relative: String) -> URL { cache.appending(path: relative) }

    static let mnt = URL(fileURLWithPath: "/Users/test/FlashDrive", isDirectory: true)

    static func status(_ id: RemoteID, _ phase: MountPhase, route: MountRoute? = .nfsmount) -> MountStatus {
        MountStatus(remoteID: id, phase: phase, mountPoint: mnt.appending(path: id), route: route)
    }

    static func stats(path: String, pathMeta: String, bytesUsed: Int64 = 4_200, queued: Int = 0,
                      inProgress: Int = 0) -> VfsStats {
        VfsStats(fs: "/src", diskCache: .init(bytesUsed: bytesUsed, erroredFiles: 0, files: 3, outOfSpace: false,
                                              path: path, uploadsInProgress: inProgress, uploadsQueued: queued,
                                              pathMeta: pathMeta))
    }

    static func rc(path: URL, pathMeta: URL, bytesUsed: Int64 = 4_200, queued: Int = 0, inProgress: Int = 0)
        -> FakeRcClient
    {
        rc(path: path.path, pathMeta: pathMeta.path, bytesUsed: bytesUsed, queued: queued, inProgress: inProgress)
    }

    static func rc(path: String, pathMeta: String, bytesUsed: Int64 = 4_200, queued: Int = 0, inProgress: Int = 0)
        -> FakeRcClient
    {
        FakeRcClient { $0.vfsStats = [.success(stats(path: path, pathMeta: pathMeta, bytesUsed: bytesUsed,
                                                     queued: queued, inProgress: inProgress))] }
    }

    /// Two remotes' caches side by side, plus files that belong to nobody's clear.
    static func populatedFileSystem() -> FakeFileSystem {
        let fs = FakeFileSystem()
        for id in ["fd1", "fd2"] {
            fs.addFile(cached("vfs/\(id)/Photos/a.jpg"), data: Data(count: 10), allocatedSize: 4_096)
            fs.addFile(cached("vfsMeta/\(id)/Photos/a.jpg"), data: Data(count: 2), allocatedSize: 4_096)
        }
        fs.addFile(cached("vfs/fd10/x.bin"), data: Data(count: 1))         // shares the "fd1" prefix
        fs.addFile(paths.cacheDir.deletingLastPathComponent().appending(path: "vfs-cache-old/vfs/fd1/keep.bin"))
        fs.addFile(URL(fileURLWithPath: "/Users/test/Documents/thesis.pdf"))
        return fs
    }

    /// FakeMountManager that answers `eject` by moving the remote to `phaseAfterEject` (the real manager drains,
    /// SIGTERMs and reports `unmounted`; S4). nil leaves the phase alone.
    final class EjectingMountManager: MountManaging {
        let fake: FakeMountManager
        private let after: Mutex<MountPhase?>

        init(_ fake: FakeMountManager, phaseAfterEject: MountPhase? = .unmounted(lastKnownPending: 0)) {
            self.fake = fake
            after = Mutex(phaseAfterEject)
        }

        var updates: AsyncStream<[RemoteID: MountStatus]> { fake.updates }
        func statuses() async -> [RemoteID: MountStatus] { await fake.statuses() }
        func mount(_ id: RemoteID) async { await fake.mount(id) }
        func eject(_ id: RemoteID, waitForUploads: Bool, reason: UnmountReason) async {
            await fake.eject(id, waitForUploads: waitForUploads, reason: reason)
            if let phase = after.withLock({ $0 }), let current = await fake.statuses()[id] {
                fake.setStatus(MountStatus(remoteID: id, phase: phase, mountPoint: current.mountPoint,
                                           route: current.route))
            }
        }
        func forceEject(_ id: RemoteID) async { await fake.forceEject(id) }
        func unmountAll(reason: UnmountReason) async { await fake.unmountAll(reason: reason) }
        func restart(_ id: RemoteID, reason: UnmountReason) async { await fake.restart(id, reason: reason) }
        func recheckBlocked() async { await fake.recheckBlocked() }
        func rcClient(for id: RemoteID) async -> (any RcClienting)? { await fake.rcClient(for: id) }
        func report(_ id: RemoteID, health: MountHealth) async { await fake.report(id, health: health) }
        func handle(_ event: SystemEvent) async { await fake.handle(event) }
        func adoptOrCleanOrphans() async { await fake.adoptOrCleanOrphans() }
    }

    struct Rig {
        let fake = FakeMountManager()
        let mounts: EjectingMountManager
        let fs: FakeFileSystem
        let clock = FakeClock()
        let janitor: CacheJanitor

        init(fs: FakeFileSystem = CacheJanitorTests.populatedFileSystem(),
             phaseAfterEject: MountPhase? = .unmounted(lastKnownPending: 0)) {
            self.fs = fs
            mounts = EjectingMountManager(fake, phaseAfterEject: phaseAfterEject)
            janitor = CacheJanitor(mounts: mounts, paths: CacheJanitorTests.paths, fs: fs, clock: clock)
        }

        func mounted(_ id: RemoteID, _ rc: FakeRcClient?, route: MountRoute? = .nfsmount) {
            fake.setStatus(CacheJanitorTests.status(id, .mounted(.healthy), route: route))
            fake.setRcClient(rc, for: id)
        }
    }

    /// Every path except the persisted cache reports (`appSupport/cache-reports`), which `usage` and `clear`
    /// write whenever the mount reports its folders: "nothing deleted" means nothing else changed.
    static func allButReports(_ fs: FakeFileSystem) -> [String] {
        let reports = paths.cacheReportsDir.path
        return fs.allPaths.filter { $0 != reports && !$0.hasPrefix(reports + "/") }
    }

    static func error(_ body: () async throws -> Void) async -> (any Error)? {
        do {
            try await body()
            return nil
        } catch {
            return error
        }
    }

    // MARK: - Clearing

    @Test func clearDeletesExactlyTheTwoReportedFoldersThenMountsAgain() async throws {
        let rig = Rig()
        rig.mounted("fd1", Self.rc(path: Self.cached("vfs/fd1"), pathMeta: Self.cached("vfsMeta/fd1")))
        rig.mounted("fd2", Self.rc(path: Self.cached("vfs/fd2"), pathMeta: Self.cached("vfsMeta/fd2")))
        let before = Self.allButReports(rig.fs)

        try await rig.janitor.clear("fd1")

        let removed = Set(before).subtracting(Self.allButReports(rig.fs))
        let fd1 = Self.cached("vfs/fd1").path
        let fd1Meta = Self.cached("vfsMeta/fd1").path
        #expect(!removed.isEmpty)
        #expect(removed.allSatisfy { $0 == fd1 || $0.hasPrefix(fd1 + "/") || $0 == fd1Meta || $0.hasPrefix(fd1Meta + "/") })
        #expect(!rig.fs.exists(Self.cached("vfs/fd1")) && !rig.fs.exists(Self.cached("vfsMeta/fd1")))
        // Another remote's cache, a prefix-sharing sibling and everything else stay.
        #expect(rig.fs.exists(Self.cached("vfs/fd2/Photos/a.jpg")))
        #expect(rig.fs.exists(Self.cached("vfsMeta/fd2/Photos/a.jpg")))
        #expect(rig.fs.exists(Self.cached("vfs/fd10/x.bin")))
        #expect(rig.fs.exists(Self.cache))
        #expect(rig.fake.calls == [.eject("fd1", waitForUploads: true, reason: .clearCache), .mount("fd1")])
    }

    /// The vfs/ subfolder depends on the remote type (§4.3: an alias remote lands in vfs/local/<resolved path>),
    /// so the janitor deletes what rc reports, never vfs/<id>.
    @Test func clearUsesTheReportedPathsNotOnesBuiltFromTheID() async throws {
        let fs = Self.populatedFileSystem()
        fs.addFile(Self.cached("vfs/local/private/tmp/data/b.txt"))
        fs.addFile(Self.cached("vfsMeta/local/private/tmp/data/b.txt"))
        let rig = Rig(fs: fs)
        rig.mounted("fd1", Self.rc(path: Self.cached("vfs/local/private/tmp/data"),
                                   pathMeta: Self.cached("vfsMeta/local/private/tmp/data")))

        try await rig.janitor.clear("fd1")

        #expect(!fs.exists(Self.cached("vfs/local/private/tmp/data")))
        #expect(!fs.exists(Self.cached("vfsMeta/local/private/tmp/data")))
        #expect(fs.exists(Self.cached("vfs/local/private/tmp")))
        #expect(fs.exists(Self.cached("vfs/fd1/Photos/a.jpg")))
        #expect(fs.exists(Self.cached("vfsMeta/fd1/Photos/a.jpg")))
    }

    @Test func clearToleratesAReportedFolderThatDoesNotExistYet() async throws {
        let fs = FakeFileSystem()
        fs.addFile(Self.cached("vfs/fd1/a.jpg"))
        let rig = Rig(fs: fs)
        rig.mounted("fd1", Self.rc(path: Self.cached("vfs/fd1"), pathMeta: Self.cached("vfsMeta/fd1")))
        try await rig.janitor.clear("fd1")
        #expect(!fs.exists(Self.cached("vfs/fd1")))
        #expect(rig.fake.calls.last == .mount("fd1"))
    }

    @Test func aFailedDeleteStillMountsAgainAndReportsTheError() async {
        let rig = Rig()
        rig.mounted("fd1", Self.rc(path: Self.cached("vfs/fd1"), pathMeta: Self.cached("vfsMeta/fd1")))
        rig.fs.setFailure(CocoaError(.fileWriteNoPermission), for: Self.cached("vfs/fd1"))
        let error = await Self.error { try await rig.janitor.clear("fd1") }
        #expect(error as? CocoaError == CocoaError(.fileWriteNoPermission))
        #expect(rig.fake.calls.last == .mount("fd1"))
    }

    // MARK: - Refusals: pending uploads

    @Test(arguments: [(2, 1), (0, 1), (3, 0)])
    func refusesWhileUploadsArePending(queued: Int, inProgress: Int) async {
        let rig = Rig()
        rig.mounted("fd1", Self.rc(path: Self.cached("vfs/fd1"), pathMeta: Self.cached("vfsMeta/fd1"),
                                   queued: queued, inProgress: inProgress))
        let before = Self.allButReports(rig.fs)
        let error = await Self.error { try await rig.janitor.clear("fd1") }
        #expect(error as? CacheJanitorError == .pendingUploads(queued + inProgress))
        #expect(Self.allButReports(rig.fs) == before)
        #expect(rig.fake.calls.isEmpty)
    }

    @Test func refusesWhenTheQueueListsItemsTheCountersMissed() async {
        let rig = Rig()
        let rc = Self.rc(path: Self.cached("vfs/fd1"), pathMeta: Self.cached("vfsMeta/fd1"))
        rc.configure { $0.queue = [.success([QueueItem(name: "a", id: 1, size: 1, expiry: 5, tries: 0, delay: 5,
                                                      uploading: false)])] }
        rig.mounted("fd1", rc)
        let error = await Self.error { try await rig.janitor.clear("fd1") }
        #expect(error as? CacheJanitorError == .pendingUploads(1))
        #expect(rig.fake.calls.isEmpty)
    }

    /// "Eject now" during the drain leaves files in the cache: deleting them would lose them.
    @Test func refusesWhenTheEjectEndedWithUploadsStillPending() async {
        let rig = Rig(phaseAfterEject: .unmounted(lastKnownPending: 2))
        rig.mounted("fd1", Self.rc(path: Self.cached("vfs/fd1"), pathMeta: Self.cached("vfsMeta/fd1")))
        let before = Self.allButReports(rig.fs)
        let error = await Self.error { try await rig.janitor.clear("fd1") }
        #expect(error as? CacheJanitorError == .pendingUploads(2))
        #expect(Self.allButReports(rig.fs) == before)
        #expect(rig.fake.calls == [.eject("fd1", waitForUploads: true, reason: .clearCache), .mount("fd1")])
    }

    @Test func deletesNothingWhenTheRemoteNeverReachesUnmounted() async {
        let rig = Rig(phaseAfterEject: .unmountStuck(.clearCache))
        rig.mounted("fd1", Self.rc(path: Self.cached("vfs/fd1"), pathMeta: Self.cached("vfsMeta/fd1")))
        let before = Self.allButReports(rig.fs)
        let task = Task { await Self.error { try await rig.janitor.clear("fd1") } }
        var steps = 0
        while steps < 1_000, await rig.clock.waitForSleepers(1, maxYields: 2_000) {
            rig.clock.advance(by: .seconds(1))
            steps += 1
        }
        let error = await task.value
        #expect((error as? CacheJanitor.Stopped)?.phase == .unmountStuck(.clearCache))
        #expect(Self.allButReports(rig.fs) == before)
        #expect(rig.fake.calls == [.eject("fd1", waitForUploads: true, reason: .clearCache)])
    }

    // MARK: - Refusals: not mounted

    @Test func anUnmountedRemoteIsMountedFirstAndTheCallerAskedToRetry() async {
        let rig = Rig()
        rig.fake.setStatus(Self.status("fd1", .unmounted(lastKnownPending: 0)))
        let before = Self.allButReports(rig.fs)
        let error = await Self.error { try await rig.janitor.clear("fd1") }
        #expect(error as? CacheJanitorError == .notMountedYet)
        #expect(rig.fake.calls == [.mount("fd1")])
        #expect(Self.allButReports(rig.fs) == before)
    }

    @Test(arguments: [MountPhase.starting(attempt: 1), .preparing, .draining(remaining: 1, reason: .user),
                      .backingOff(attempt: 1, until: FakeClock.epoch, last: .rcUnreachable)])
    func aRemoteInTransitionIsNotTouched(phase: MountPhase) async {
        let rig = Rig()
        rig.fake.setStatus(Self.status("fd1", phase))
        rig.fake.setRcClient(Self.rc(path: Self.cached("vfs/fd1"), pathMeta: Self.cached("vfsMeta/fd1")), for: "fd1")
        let error = await Self.error { try await rig.janitor.clear("fd1") }
        #expect(error as? CacheJanitorError == .notMountedYet)
        #expect(rig.fake.calls.isEmpty)
    }

    @Test func noVFSActiveMeansNotMountedYet() async {
        let rig = Rig()
        rig.mounted("fd1", FakeRcClient { $0.vfsStats = [.failure(.http(status: 500, body: "no VFS active"))] })
        let error = await Self.error { try await rig.janitor.clear("fd1") }
        #expect(error as? CacheJanitorError == .notMountedYet)
        #expect(rig.fake.calls.isEmpty)
    }

    // MARK: - Refusals: unexpected cache paths

    static let outsideCases: [(String, String)] = [
        // outside entirely
        ("/Users/test/Documents", cached("vfsMeta/fd1").path),
        // pathMeta outside
        (cached("vfs/fd1").path, "/Users/test/Documents"),
        // shares only a string prefix with the cache folder
        (cache.path + "-old/vfs/fd1", cached("vfsMeta/fd1").path),
        (cached("vfs/fd1").path, cache.path + "-old/vfsMeta/fd1"),
        // the cache folder itself, and the folders every remote shares
        (cache.path, cached("vfsMeta/fd1").path),
        (cached("vfs").path, cached("vfsMeta/fd1").path),
        (cached("vfs/fd1").path, cached("vfsMeta").path),
        // dot-dot escapes
        (cached("vfs/fd1").path + "/../../../remotes", cached("vfsMeta/fd1").path),
        (cached("vfs/../vfs").path, cached("vfsMeta/fd1").path),
        // not absolute, or empty
        ("vfs/fd1", cached("vfsMeta/fd1").path),
        ("", cached("vfsMeta/fd1").path),
    ]

    @Test(arguments: outsideCases)
    func refusesAPathNotStrictlyInsideTheCacheFolder(path: String, pathMeta: String) async {
        let rig = Rig()
        rig.mounted("fd1", Self.rc(path: path, pathMeta: pathMeta))
        let before = Self.allButReports(rig.fs)
        let error = await Self.error { try await rig.janitor.clear("fd1") }
        guard case .unexpectedCachePath(let reported)? = error as? CacheJanitorError else {
            Issue.record("expected unexpectedCachePath, got \(String(describing: error))")
            return
        }
        #expect(reported == path || reported == pathMeta)
        #expect(Self.allButReports(rig.fs) == before)
        #expect(rig.fake.calls.isEmpty)
    }

    @Test func refusesWhenStatsHaveNoDiskCache() async {
        let rig = Rig()
        rig.mounted("fd1", FakeRcClient { $0.vfsStats = [.success(VfsStats(fs: "/src", diskCache: nil))] })
        let error = await Self.error { try await rig.janitor.clear("fd1") }
        guard case .unexpectedCachePath? = error as? CacheJanitorError else {
            Issue.record("expected unexpectedCachePath, got \(String(describing: error))")
            return
        }
        #expect(rig.fake.calls.isEmpty)
    }

    @Test func refusesAPathThatEscapesThroughASymlink() async {
        let link = Self.cached("vfs/fd1").path
        let rig = Rig()
        rig.fs.addSymlink(at: URL(fileURLWithPath: link), to: URL(fileURLWithPath: "/Users/test/Documents"))
        rig.mounted("fd1", Self.rc(path: Self.cached("vfs/fd1"), pathMeta: Self.cached("vfsMeta/fd1")))
        let before = Self.allButReports(rig.fs)
        let error = await Self.error { try await rig.janitor.clear("fd1") }
        #expect(error as? CacheJanitorError == .unexpectedCachePath(link))
        #expect(Self.allButReports(rig.fs) == before)
        #expect(rig.fake.calls.isEmpty)
    }

    /// A link inside the cache folder that points at another remote's cache: still inside, but never followed.
    @Test func refusesASymlinkIntoAnotherRemotesCache() async {
        let link = Self.cached("vfsMeta/fd1").path
        let rig = Rig()
        rig.fs.addSymlink(at: URL(fileURLWithPath: link), to: Self.cached("vfsMeta/fd2"))
        rig.mounted("fd1", Self.rc(path: Self.cached("vfs/fd1"), pathMeta: Self.cached("vfsMeta/fd1")))
        let error = await Self.error { try await rig.janitor.clear("fd1") }
        #expect(error as? CacheJanitorError == .unexpectedCachePath(link))
        #expect(rig.fs.exists(Self.cached("vfsMeta/fd2/Photos/a.jpg")))
        #expect(rig.fake.calls.isEmpty)
    }

    /// rclone may report the cache through a different spelling of the same folder (for example /private/var vs
    /// /var): a symlink ABOVE the cache folder is fine, because both sides resolve to the same components.
    @Test func acceptsACacheFolderReachedThroughASymlinkAboveIt() async throws {
        let rig = Rig()
        rig.fs.addSymlink(at: URL(fileURLWithPath: "/Users"), to: URL(fileURLWithPath: "/System/Volumes/Data/Users"))
        let spelled = "/System/Volumes/Data" + Self.cached("vfs/fd1").path
        let spelledMeta = "/System/Volumes/Data" + Self.cached("vfsMeta/fd1").path
        rig.fs.addFile(URL(fileURLWithPath: spelled + "/a.jpg"))
        rig.fs.addFile(URL(fileURLWithPath: spelledMeta + "/a.jpg"))
        rig.mounted("fd1", Self.rc(path: spelled, pathMeta: spelledMeta))
        try await rig.janitor.clear("fd1")
        #expect(!rig.fs.exists(URL(fileURLWithPath: spelled)))
        #expect(!rig.fs.exists(URL(fileURLWithPath: spelledMeta)))
        #expect(rig.fs.exists(Self.cached("vfs/fd2/Photos/a.jpg")))
    }

    // MARK: - The real resolver, LocalFileSystem (reads only; /tmp is a system symlink to /private/tmp on macOS)

    @Test func realResolverFollowsSymlinksInTheExistingPartOfAPath() {
        let missing = "fd-s8-\(UUID().uuidString)"
        let resolved = LocalFileSystem().resolvingSymlinks(URL(fileURLWithPath: "/tmp/\(missing)/vfs/fd1"))
        #expect(resolved.path == "/private/tmp/\(missing)/vfs/fd1")
    }

    @Test func realResolverComparisonAcceptsInsideAndRejectsSiblingAndSymlinkBelow() {
        let base = "fd-s8-\(UUID().uuidString)"
        let cacheDir = URL(fileURLWithPath: "/private/tmp/\(base)/cache", isDirectory: true)
        let disk = LocalFileSystem()
        #expect(CacheJanitor.validated("/tmp/\(base)/cache/vfs/fd1", cacheDir: cacheDir, fs: disk) != nil)
        #expect(CacheJanitor.validated("/private/tmp/\(base)/cache/vfs/fd1", cacheDir: cacheDir, fs: disk) != nil)
        #expect(CacheJanitor.validated("/tmp/\(base)/cache-old/vfs/fd1", cacheDir: cacheDir, fs: disk) == nil)
        // With "/" as the cache folder, /tmp sits BELOW it and is a symlink: refused, never followed.
        #expect(CacheJanitor.validated("/tmp/\(base)/vfs/fd1", cacheDir: URL(fileURLWithPath: "/"), fs: disk) == nil)
    }

    // MARK: - usage

    @Test func usageWhileMountedIsTheReportedBytesUsed() async {
        let rig = Rig()
        rig.mounted("fd1", Self.rc(path: Self.cached("vfs/fd1"), pathMeta: Self.cached("vfsMeta/fd1"),
                                   bytesUsed: 4_200_000))
        #expect(await rig.janitor.usage("fd1") == 4_200_000)
    }

    @Test func usageAfterUnmountIsTheAllocatedSizeOfTheLastReportedPaths() async {
        let rig = Rig()
        rig.mounted("fd1", Self.rc(path: Self.cached("vfs/fd1"), pathMeta: Self.cached("vfsMeta/fd1"),
                                   bytesUsed: 1))
        #expect(await rig.janitor.usage("fd1") == 1)
        rig.fake.setStatus(Self.status("fd1", .unmounted(lastKnownPending: 0)))
        rig.fake.setRcClient(nil, for: "fd1")
        // Allocated sizes (4096 each), not the 10- and 2-byte lengths: the cache is sparse (08 D6).
        #expect(await rig.janitor.usage("fd1") == 8_192)
    }

    @Test func usageFallsBackToDiskWhenTheMountedRcFails() async {
        let rig = Rig()
        let rc = Self.rc(path: Self.cached("vfs/fd1"), pathMeta: Self.cached("vfsMeta/fd1"))
        rig.mounted("fd1", rc)
        _ = await rig.janitor.usage("fd1")
        rc.configure { $0.vfsStats = [.failure(.unreachable)] }
        #expect(await rig.janitor.usage("fd1") == 8_192)
    }

    @Test func usageIsZeroWhenThePathsWereNeverReported() async {
        let rig = Rig()
        rig.fake.setStatus(Self.status("fd1", .unmounted(lastKnownPending: 0)))
        #expect(await rig.janitor.usage("fd1") == 0)
    }

    @Test func usageNeverSizesAPathOutsideTheCacheFolder() async {
        let rig = Rig()
        rig.fs.addFile(URL(fileURLWithPath: "/Users/test/Documents/big.bin"), allocatedSize: 1_000_000)
        rig.mounted("fd1", Self.rc(path: "/Users/test/Documents", pathMeta: Self.cached("vfsMeta/fd1").path))
        _ = await rig.janitor.usage("fd1")
        rig.fake.setStatus(Self.status("fd1", .unmounted(lastKnownPending: 0)))
        rig.fake.setRcClient(nil, for: "fd1")
        #expect(await rig.janitor.usage("fd1") == 4_096)
    }
}
