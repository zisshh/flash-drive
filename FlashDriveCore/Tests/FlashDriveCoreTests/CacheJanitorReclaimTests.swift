import Foundation
import Testing
@testable import FlashDriveCore

/// R4 (docs/research/09-cache-footprint.md, item 7): quitting rclone does not empty its cache, so the janitor gives
/// the space back after a remote has been unmounted. `reclaim` deletes the two folders the remote's own mount last
/// reported (persisted in `appSupport/cache-reports/<id>.json`, so it survives a restart), only when the remote is
/// `unmounted` with no run record left, nothing is pending (the phase, and no `"Dirty": true` item in rclone's
/// metadata; the last report's count only where there is no item to check), and both folders pass the same checks
/// as `clear`. Every deletion happens in FakeFileSystem.
@Suite("CacheJanitor reclaim")
struct CacheJanitorReclaimTests {
    typealias Base = CacheJanitorTests
    static var paths: AppPaths { Base.paths }
    static func cached(_ relative: String) -> URL { Base.cached(relative) }

    /// rclone's per-item metadata, as written by v1.76.0 (`.re/cache-footprint/C2.vfsMeta.json`).
    static func meta(dirty: Bool) -> Data {
        Data("""
        {
        \t"ModTime": "2026-11-27T15:45:55.035378+05:30",
        \t"Size": 10,
        \t"Rs": [{"Pos": 0, "Size": 10}],
        \t"Fingerprint": "10,2026-11-27 09:57:21 +0000 UTC,aa0e",
        \t"Dirty": \(dirty)
        }
        """.utf8)
    }

    /// fd1 and fd2 side by side with clean metadata, plus files that belong to nobody's reclaim.
    static func populatedFileSystem() -> FakeFileSystem {
        let fs = FakeFileSystem()
        for id in ["fd1", "fd2"] {
            fs.addFile(cached("vfs/\(id)/Photos/a.jpg"), data: Data(count: 10), allocatedSize: 4_096)
            fs.addFile(cached("vfsMeta/\(id)/Photos/a.jpg"), data: meta(dirty: false), allocatedSize: 4_096)
        }
        fs.addFile(cached("vfs/fd10/x.bin"), data: Data(count: 1))
        fs.addFile(URL(fileURLWithPath: "/Users/test/Documents/thesis.pdf"))
        return fs
    }

    static func rc(_ id: RemoteID, queued: Int = 0) -> FakeRcClient {
        Base.rc(path: cached("vfs/\(id)"), pathMeta: cached("vfsMeta/\(id)"), queued: queued)
    }

    /// The mount reports its folders (through `usage`, as the UI or the activity monitor would), then unmounts.
    static func reportedThenUnmounted(_ rig: Base.Rig, _ id: RemoteID, rc: FakeRcClient? = nil,
                                      pending: Int = 0) async {
        rig.mounted(id, rc ?? Self.rc(id))
        _ = await rig.janitor.usage(id)
        unmount(rig, id, pending: pending)
    }

    static func unmount(_ rig: Base.Rig, _ id: RemoteID, pending: Int = 0) {
        rig.fake.setStatus(Base.status(id, .unmounted(lastKnownPending: pending)))
        rig.fake.setRcClient(nil, for: id)
    }

    static func error(_ body: () async throws -> Void) async -> (any Error)? {
        await Base.error(body)
    }

    // MARK: - Reclaiming

    @Test func reclaimDeletesExactlyTheTwoReportedFoldersOfAnUnmountedRemote() async throws {
        let rig = Base.Rig(fs: Self.populatedFileSystem())
        await Self.reportedThenUnmounted(rig, "fd1")
        rig.mounted("fd2", Self.rc("fd2"))
        _ = await rig.janitor.usage("fd2")
        let before = rig.fs.allPaths

        let freed = try await rig.janitor.reclaim("fd1")

        #expect(freed == 8_192)                               // allocated sizes, measured before deleting
        let removed = Set(before).subtracting(rig.fs.allPaths)
        let fd1 = Self.cached("vfs/fd1").path
        let fd1Meta = Self.cached("vfsMeta/fd1").path
        #expect(!removed.isEmpty)
        #expect(removed.allSatisfy { $0 == fd1 || $0.hasPrefix(fd1 + "/") || $0 == fd1Meta || $0.hasPrefix(fd1Meta + "/") })
        #expect(rig.fs.exists(Self.cached("vfs/fd2/Photos/a.jpg")))
        #expect(rig.fs.exists(Self.cached("vfsMeta/fd2/Photos/a.jpg")))
        #expect(rig.fs.exists(Self.cached("vfs/fd10/x.bin")))
        #expect(rig.fs.exists(URL(fileURLWithPath: "/Users/test/Documents/thesis.pdf")))
        // Reclaiming never mounts, ejects or restarts anything.
        #expect(rig.fake.calls.isEmpty)
    }

    @Test func thePathsSurviveARestart() async throws {
        let fs = Self.populatedFileSystem()
        let first = Base.Rig(fs: fs)
        await Self.reportedThenUnmounted(first, "fd1")

        // A new launch: a fresh janitor and mount manager, the same disk. The manager starts every remote at
        // unmounted(0), and no rc is running, so only the persisted report knows the folders.
        let record = Self.paths.appSupport.appending(path: "cache-reports/fd1.json")
        #expect(fs.exists(record))
        #expect(fs.node(record)?.posixPermissions == 0o600)
        let second = Base.Rig(fs: fs)
        Self.unmount(second, "fd1")
        #expect(await second.janitor.usage("fd1") == 8_192)
        #expect(try await second.janitor.reclaim("fd1") == 8_192)
        #expect(!fs.exists(Self.cached("vfs/fd1")) && !fs.exists(Self.cached("vfsMeta/fd1")))
    }

    @Test func nothingReportedMeansNothingToReclaim() async throws {
        let rig = Base.Rig(fs: Self.populatedFileSystem())
        Self.unmount(rig, "fd1")
        let before = rig.fs.allPaths
        #expect(try await rig.janitor.reclaim("fd1") == 0)
        #expect(rig.fs.allPaths == before)
    }

    @Test func folderAlreadyGoneIsFine() async throws {
        let rig = Base.Rig(fs: Self.populatedFileSystem())
        await Self.reportedThenUnmounted(rig, "fd1")
        try rig.fs.removeItem(Self.cached("vfsMeta/fd1"))
        #expect(try await rig.janitor.reclaim("fd1") == 4_096)
        #expect(!rig.fs.exists(Self.cached("vfs/fd1")))
        #expect(try await rig.janitor.reclaim("fd1") == 0)    // twice is harmless
    }

    @Test func aFailedDeleteIsReportedAfterTryingBoth() async {
        let rig = Base.Rig(fs: Self.populatedFileSystem())
        await Self.reportedThenUnmounted(rig, "fd1")
        rig.fs.setFailure(CocoaError(.fileWriteNoPermission), for: Self.cached("vfs/fd1"))
        let error = await Self.error { try await rig.janitor.reclaim("fd1") }
        #expect(error as? CocoaError == CocoaError(.fileWriteNoPermission))
        #expect(!rig.fs.exists(Self.cached("vfsMeta/fd1")))
    }

    // MARK: - Refusals: an rclone process may still be running

    @Test(arguments: [MountPhase.mounted(.healthy), .starting(attempt: 1), .preparing,
                      .backingOff(attempt: 1, until: FakeClock.epoch, last: .rcUnreachable),
                      .failed(.authExpired), .blocked(.noFuseRuntime)])
    func refusesUnlessUnmounted(phase: MountPhase) async {
        let rig = Base.Rig(fs: Self.populatedFileSystem())
        await Self.reportedThenUnmounted(rig, "fd1")
        rig.fake.setStatus(Base.status("fd1", phase))
        let before = rig.fs.allPaths
        let error = await Self.error { try await rig.janitor.reclaim("fd1") }
        #expect(error as? CacheJanitor.NotUnmounted == CacheJanitor.NotUnmounted(phase: phase, runRecordPresent: false))
        #expect(rig.fs.allPaths == before)
    }

    @Test func refusesAnUnknownRemote() async {
        let fs = Self.populatedFileSystem()
        await Self.reportedThenUnmounted(Base.Rig(fs: fs), "fd1")
        let rig = Base.Rig(fs: fs)                            // a later launch whose manager does not list fd1
        let before = rig.fs.allPaths
        let error = await Self.error { try await rig.janitor.reclaim("fd1") }
        #expect(error as? CacheJanitor.NotUnmounted == CacheJanitor.NotUnmounted(phase: nil, runRecordPresent: false))
        #expect(rig.fs.allPaths == before)
    }

    /// A run record outlives its process only when the app died with rclone running (an orphan): it may still be up.
    @Test func refusesWhileARunRecordExists() async {
        let rig = Base.Rig(fs: Self.populatedFileSystem())
        await Self.reportedThenUnmounted(rig, "fd1")
        rig.fs.addFile(Self.paths.runFile(for: "fd1"), data: Data("{}".utf8))
        let before = rig.fs.allPaths
        let error = await Self.error { try await rig.janitor.reclaim("fd1") }
        #expect(error as? CacheJanitor.NotUnmounted
            == CacheJanitor.NotUnmounted(phase: .unmounted(lastKnownPending: 0), runRecordPresent: true))
        #expect(rig.fs.allPaths == before)
    }

    @Test func waitsWhileTheEjectIsStillUnmountingThenReclaims() async throws {
        let rig = Base.Rig(fs: Self.populatedFileSystem())
        await Self.reportedThenUnmounted(rig, "fd1")
        rig.fake.setStatus(Base.status("fd1", .draining(remaining: 0, reason: .user)))
        let task = Task { try await rig.janitor.reclaim("fd1") }
        #expect(await rig.clock.waitForSleepers(1, maxYields: 5_000))
        #expect(rig.fs.exists(Self.cached("vfs/fd1")))
        rig.fake.setStatus(Base.status("fd1", .unmounting(.user)))
        rig.clock.advance(by: .seconds(1))
        #expect(await rig.clock.waitForSleepers(1, maxYields: 5_000))
        rig.fake.setStatus(Base.status("fd1", .unmounted(lastKnownPending: 0)))
        rig.clock.advance(by: .seconds(1))
        #expect(try await task.value == 8_192)
        #expect(!rig.fs.exists(Self.cached("vfs/fd1")))
    }

    @Test func givesUpWhenTheUnmountNeverFinishes() async {
        let rig = Base.Rig(fs: Self.populatedFileSystem())
        await Self.reportedThenUnmounted(rig, "fd1")
        rig.fake.setStatus(Base.status("fd1", .unmountStuck(.user)))
        let before = rig.fs.allPaths
        let task = Task { await Self.error { try await rig.janitor.reclaim("fd1") } }
        var steps = 0
        while steps < 2_000, await rig.clock.waitForSleepers(1, maxYields: 2_000) {
            rig.clock.advance(by: .seconds(1))
            steps += 1
        }
        let error = await task.value
        #expect(error as? CacheJanitor.NotUnmounted
            == CacheJanitor.NotUnmounted(phase: .unmountStuck(.user), runRecordPresent: false))
        #expect(steps <= Int(CacheJanitor.reclaimWait.components.seconds) * 4 + 1)
        #expect(rig.fs.allPaths == before)
    }

    // MARK: - Refusals: uploads pending (the cache holds the only copy)

    @Test func refusesWhenTheUnmountLeftUploadsPending() async {
        let rig = Base.Rig(fs: Self.populatedFileSystem())
        await Self.reportedThenUnmounted(rig, "fd1", pending: 2)
        let before = rig.fs.allPaths
        let error = await Self.error { try await rig.janitor.reclaim("fd1") }
        #expect(error as? CacheJanitorError == .pendingUploads(2))
        #expect(rig.fs.allPaths == before)
    }

    /// After a restart every remote starts at unmounted(0); the three owed uploads are still Dirty in rclone's
    /// metadata (rclone saves the flag when a file is first written, and clears it once the file is uploaded).
    @Test func afterARestartOwedUploadsAreStillDirtyInRclonesMetadata() async {
        let fs = Self.populatedFileSystem()
        for name in ["b", "c", "d"] { fs.addFile(Self.cached("vfsMeta/fd1/Docs/\(name).txt"), data: Self.meta(dirty: true)) }
        let first = Base.Rig(fs: fs)
        await Self.reportedThenUnmounted(first, "fd1", rc: Self.rc("fd1", queued: 3), pending: 3)
        let second = Base.Rig(fs: fs)
        Self.unmount(second, "fd1", pending: 0)
        let before = fs.allPaths
        let error = await Self.error { try await second.janitor.reclaim("fd1") }
        #expect(error as? CacheJanitorError == .pendingUploads(3))
        #expect(fs.allPaths == before)
    }

    /// The report is written on the monitor's poll, so it can be one poll behind: the drain finished and rclone
    /// exited within a second of the last poll that still saw the upload queued. rclone's own metadata, where every
    /// item is clean, is newer, and wins.
    @Test func aReportOnePollBehindGivesWayToRclonesOwnMetadata() async throws {
        let rig = Base.Rig(fs: Self.populatedFileSystem())
        await Self.reportedThenUnmounted(rig, "fd1", rc: Self.rc("fd1", queued: 1), pending: 0)
        #expect(try await rig.janitor.reclaim("fd1") == 8_192)
        #expect(!rig.fs.exists(Self.cached("vfs/fd1")) && !rig.fs.exists(Self.cached("vfsMeta/fd1")))
    }

    /// An eject already gave the space back; quit then finds the report (still one poll behind) but no folder:
    /// there is nothing to keep, so nothing is said to be kept.
    @Test func foldersAlreadyGoneLeaveNothingToKeep() async throws {
        let fs = FakeFileSystem()
        let rig = Base.Rig(fs: fs)
        await Self.reportedThenUnmounted(rig, "fd1", rc: Self.rc("fd1", queued: 1), pending: 0)
        #expect(try await rig.janitor.reclaim("fd1") == 0)
        #expect(await rig.janitor.reclaimAll() == ["fd1": .reclaimed(bytes: 0)])
    }

    /// With no metadata to check (no item at all), the report's count stands.
    @Test func theReportCountStandsWhenThereIsNoMetadataToCheck() async {
        let fs = FakeFileSystem()
        fs.addFile(Self.cached("vfs/fd1/Photos/a.jpg"), data: Data(count: 10), allocatedSize: 4_096)
        let rig = Base.Rig(fs: fs)
        await Self.reportedThenUnmounted(rig, "fd1", rc: Self.rc("fd1", queued: 2), pending: 0)
        let before = fs.allPaths
        let error = await Self.error { try await rig.janitor.reclaim("fd1") }
        #expect(error as? CacheJanitorError == .pendingUploads(2))
        #expect(fs.allPaths == before)
    }

    /// The phase's count can be a fake 0 (eject from backingOff, or the launch state), so rclone's own metadata
    /// is checked too: an item marked Dirty has not been uploaded yet.
    @Test func refusesWhenRclonesMetadataMarksAnItemDirty() async {
        let rig = Base.Rig(fs: Self.populatedFileSystem())
        await Self.reportedThenUnmounted(rig, "fd1")
        rig.fs.addFile(Self.cached("vfsMeta/fd1/Docs/new.txt"), data: Self.meta(dirty: true))
        let before = rig.fs.allPaths
        let error = await Self.error { try await rig.janitor.reclaim("fd1") }
        #expect(error as? CacheJanitorError == .pendingUploads(1))
        #expect(rig.fs.allPaths == before)
    }

    @Test func metadataThatCannotBeReadCountsAsPending() async {
        let rig = Base.Rig(fs: Self.populatedFileSystem())
        await Self.reportedThenUnmounted(rig, "fd1")
        rig.fs.addFile(Self.cached("vfsMeta/fd1/Docs/odd.txt"), data: Data("not json".utf8))
        let before = rig.fs.allPaths
        let error = await Self.error { try await rig.janitor.reclaim("fd1") }
        #expect(error as? CacheJanitorError == .pendingUploads(1))
        #expect(rig.fs.allPaths == before)
    }

    // MARK: - Refusals: the same path checks as clear, and never another remote's folders

    @Test(arguments: CacheJanitorTests.outsideCases)
    func refusesAPathNotStrictlyInsideTheCacheFolder(path: String, pathMeta: String) async {
        let rig = Base.Rig(fs: Self.populatedFileSystem())
        await Self.reportedThenUnmounted(rig, "fd1", rc: Base.rc(path: path, pathMeta: pathMeta))
        let before = rig.fs.allPaths
        let error = await Self.error { try await rig.janitor.reclaim("fd1") }
        guard case .unexpectedCachePath(let reported)? = error as? CacheJanitorError else {
            Issue.record("expected unexpectedCachePath, got \(String(describing: error))")
            return
        }
        #expect(reported == path || reported == pathMeta)
        #expect(rig.fs.allPaths == before)
    }

    @Test func refusesASymlinkBelowTheCacheFolder() async {
        let link = Self.cached("vfsMeta/fd1").path
        let rig = Base.Rig(fs: Self.populatedFileSystem())
        await Self.reportedThenUnmounted(rig, "fd1")
        rig.fs.addSymlink(at: URL(fileURLWithPath: link), to: Self.cached("vfsMeta/fd2"))
        let error = await Self.error { try await rig.janitor.reclaim("fd1") }
        #expect(error as? CacheJanitorError == .unexpectedCachePath(link))
        #expect(rig.fs.exists(Self.cached("vfsMeta/fd2/Photos/a.jpg")))
        #expect(rig.fs.exists(Self.cached("vfs/fd1/Photos/a.jpg")))
    }

    /// Two alias remotes onto the same local folder share one cache folder: deleting it would take the other's too.
    @Test func refusesAFolderAnotherRemoteAlsoReported() async {
        let fs = Self.populatedFileSystem()
        fs.addFile(Self.cached("vfs/local/private/tmp/data/b.txt"))
        fs.addFile(Self.cached("vfsMeta/local/private/tmp/data/b.txt"), data: Self.meta(dirty: false))
        let rig = Base.Rig(fs: fs)
        let shared = Base.rc(path: Self.cached("vfs/local/private/tmp/data"),
                             pathMeta: Self.cached("vfsMeta/local/private/tmp/data"))
        rig.mounted("fd2", shared)
        _ = await rig.janitor.usage("fd2")
        await Self.reportedThenUnmounted(rig, "fd1", rc: Base.rc(path: Self.cached("vfs/local/private/tmp"),
                                                                 pathMeta: Self.cached("vfsMeta/local/private/tmp")))
        let before = fs.allPaths
        let error = await Self.error { try await rig.janitor.reclaim("fd1") }
        #expect(error as? CacheJanitorError == .unexpectedCachePath(Self.cached("vfs/local/private/tmp").path))
        #expect(fs.allPaths == before)
    }

    // MARK: - reclaimAll (quit)

    @Test func reclaimAllReclaimsWhatIsSafeAndSaysWhyItKeptTheRest() async {
        let fs = Self.populatedFileSystem()
        for id in ["fd3", "fd4"] {
            fs.addFile(Self.cached("vfs/\(id)/a.jpg"), allocatedSize: 4_096)
            fs.addFile(Self.cached("vfsMeta/\(id)/a.jpg"), data: Self.meta(dirty: false))
        }
        let rig = Base.Rig(fs: fs)
        await Self.reportedThenUnmounted(rig, "fd1")
        await Self.reportedThenUnmounted(rig, "fd2", pending: 3)
        rig.mounted("fd3", Self.rc("fd3"))
        _ = await rig.janitor.usage("fd3")
        await Self.reportedThenUnmounted(rig, "fd4", rc: Base.rc(path: "/Users/test/Documents",
                                                                 pathMeta: Self.cached("vfsMeta/fd4").path))

        let outcomes = await rig.janitor.reclaimAll()

        #expect(outcomes == [
            "fd1": .reclaimed(bytes: 8_192),
            "fd2": .pendingUploads(3),
            "fd3": .notUnmounted,
            "fd4": .unexpectedCachePath("/Users/test/Documents"),
        ])
        #expect(!fs.exists(Self.cached("vfs/fd1")))
        #expect(fs.exists(Self.cached("vfs/fd2/Photos/a.jpg")))
        #expect(fs.exists(Self.cached("vfs/fd3/a.jpg")))
        #expect(fs.exists(Self.cached("vfs/fd4/a.jpg")))
        #expect(fs.exists(URL(fileURLWithPath: "/Users/test/Documents/thesis.pdf")))
        #expect(rig.clock.sleepCalls.isEmpty)                 // at quit nothing waits: finalize already did
    }
}
