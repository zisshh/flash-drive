import Foundation
import Testing
@testable import FlashDriveCore

/// A drained eject (01-architecture.md §3.5: `queueDrained` means the queue is empty AND both upload counters are 0)
/// must end in `unmounted(lastKnownPending: 0)`, not with the count of a health poll taken before the upload finished.
/// Every eject that is NOT proven drained (Eject now, without waiting, forced, or the process dying mid-drain) must
/// keep the true non-zero count, so nothing treats unsent data as sent. Then the readers of that count: the
/// janitor's `clear` and `reclaim`, and the menu row. Everything runs on `MountHarness` (fakes and FakeClock).
@Suite("Drained eject")
struct DrainedEjectTests {
    static let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
    static let paths = AppPaths.standard(home: home)
    static let record = RemoteRecord(id: "fd1", displayName: "Local", provider: .local, autoMount: true,
                                     createdAt: FakeClock.epoch)
    static var cachePath: URL { paths.cacheDir.appending(path: "vfs/fd1", directoryHint: .isDirectory) }
    static var metaPath: URL { paths.cacheDir.appending(path: "vfsMeta/fd1", directoryHint: .isDirectory) }

    static func stats(queued: Int, inProgress: Int = 0) -> VfsStats {
        VfsStats(fs: "/src", diskCache: .init(bytesUsed: 10, erroredFiles: 0, files: 1, outOfSpace: false,
                                              path: cachePath.path, uploadsInProgress: inProgress,
                                              uploadsQueued: queued, pathMeta: metaPath.path))
    }

    static func item(_ id: Int) -> QueueItem {
        QueueItem(name: "f\(id)", id: id, size: 1, expiry: 4, tries: 0, delay: 5, uploading: false)
    }

    /// Mounted, then one health poll (5 s in) that sees `queued` uploads pending.
    static func mountedWithPending(_ queued: Int) async throws -> (MountHarness, FakeRunningProcess) {
        let h = MountHarness()
        let child = try #require(await h.mountUp())
        h.rc.configure { $0.vfsStats = [.success(stats(queued: queued))] }
        await h.pass(5.25)
        return (h, child)
    }

    /// The upload finishes: from now on every poll sees an empty queue and both counters at 0.
    static func uploadFinishes(_ h: MountHarness) {
        h.rc.configure {
            $0.vfsStats = [.success(stats(queued: 0))]
            $0.queue = [.success([])]
        }
    }

    /// The upload is still owed: every poll sees `count` queued items.
    static func uploadStillOwed(_ h: MountHarness, _ count: Int) {
        h.rc.configure {
            $0.vfsStats = [.success(stats(queued: count))]
            $0.queue = [.success((1...count).map(item))]
        }
    }

    /// The remote's cache folders on disk, with rclone's metadata marked clean.
    static func addCacheFolders(_ fs: FakeFileSystem) {
        fs.addFile(cachePath.appending(path: "a.bin"), data: Data(count: 10), allocatedSize: 4_096)
        fs.addFile(metaPath.appending(path: "a.bin"), data: CacheJanitorReclaimTests.meta(dirty: false),
                   allocatedSize: 4_096)
    }

    // MARK: - The supervisor

    @Test func aDrainedEjectEndsWithZeroPending() async throws {
        let (h, child) = try await Self.mountedWithPending(2)
        Self.uploadFinishes(h)
        await h.manager.eject("fd1", waitForUploads: true, reason: .user)
        await h.until(kind: "draining")
        await h.pass(1.5)
        let end = await h.until("unmounted") { phaseKind($0) == "unmounted" }
        #expect(end == .unmounted(lastKnownPending: 0), "a drained eject kept a stale pending count")
        #expect(child.receivedSignals == [.terminate])
    }

    @Test func aDrainAfterProgressAlsoEndsWithZeroPending() async throws {
        let (h, _) = try await Self.mountedWithPending(2)
        Self.uploadStillOwed(h, 1)
        await h.manager.eject("fd1", waitForUploads: true, reason: .user)
        await h.pass(1.5)
        #expect(await h.phase() == .draining(remaining: 1, reason: .user))
        Self.uploadFinishes(h)
        await h.pass(1.5)
        let end = await h.until("unmounted") { phaseKind($0) == "unmounted" }
        #expect(end == .unmounted(lastKnownPending: 0))
    }

    @Test func anEjectThatDoesNotWaitKeepsTheCount() async throws {
        let (h, _) = try await Self.mountedWithPending(2)
        await h.manager.eject("fd1", waitForUploads: false, reason: .user)
        let end = await h.until("unmounted") { phaseKind($0) == "unmounted" }
        #expect(end == .unmounted(lastKnownPending: 2))
    }

    @Test func ejectNowDuringTheDrainKeepsTheCount() async throws {
        let (h, _) = try await Self.mountedWithPending(2)
        Self.uploadStillOwed(h, 3)
        await h.manager.eject("fd1", waitForUploads: true, reason: .user)
        await h.pass(1.5)
        #expect(await h.phase() == .draining(remaining: 3, reason: .user))
        await h.manager.eject("fd1", waitForUploads: false, reason: .user)
        let end = await h.until("unmounted") { phaseKind($0) == "unmounted" }
        #expect(end == .unmounted(lastKnownPending: 3))
    }

    @Test func aForcedEjectDuringTheDrainKeepsTheCount() async throws {
        let (h, _) = try await Self.mountedWithPending(2)
        Self.uploadStillOwed(h, 3)
        await h.manager.eject("fd1", waitForUploads: true, reason: .user)
        await h.pass(1.5)
        #expect(await h.phase() == .draining(remaining: 3, reason: .user))
        await h.manager.forceEject("fd1")
        await h.pass(1)
        let end = await h.until("unmounted") { phaseKind($0) == "unmounted" }
        #expect(end == .unmounted(lastKnownPending: 3))
    }

    @Test func aProcessThatDiesMidDrainKeepsTheCount() async throws {
        let (h, child) = try await Self.mountedWithPending(2)
        Self.uploadStillOwed(h, 1)
        await h.manager.eject("fd1", waitForUploads: true, reason: .user)
        await h.pass(1.5)
        #expect(await h.phase() == .draining(remaining: 1, reason: .user))
        child.exit(1)
        let end = await h.until("unmounted") { phaseKind($0) == "unmounted" }
        #expect(end == .unmounted(lastKnownPending: 1))
    }

    @Test func aProcessThatDiesBeforeTheFirstDrainPollKeepsTheHealthCount() async throws {
        let (h, child) = try await Self.mountedWithPending(2)
        await h.manager.eject("fd1", waitForUploads: true, reason: .user)
        await h.until(kind: "draining")
        child.exit(1)
        let end = await h.until("unmounted") { phaseKind($0) == "unmounted" }
        #expect(end == .unmounted(lastKnownPending: 2))
    }

    // MARK: - Readers of the count

    /// Menu row: "N files will upload next time you mount" must not follow a drained eject.
    @Test func theMenuRowSaysNothingIsOwedAfterADrainedEject() async throws {
        let (h, _) = try await Self.mountedWithPending(2)
        Self.uploadFinishes(h)
        await h.manager.eject("fd1", waitForUploads: true, reason: .user)
        await h.pass(1.5)
        await h.until("unmounted") { phaseKind($0) == "unmounted" }
        let row = MenuPresenter.row(for: Self.record, status: await h.manager.statuses()["fd1"], activity: nil,
                                    now: h.clock.now())
        #expect(!row.subtitle.contains("will upload"), "\(row.subtitle)")
    }

    /// CacheJanitor.clear: its own rc check sees 0, it ejects with waiting, and must then delete, not refuse with
    /// the health poll's count from before the upload finished.
    @Test func clearAfterAnUploadFinishedDeletesTheCache() async throws {
        let (h, _) = try await Self.mountedWithPending(1)
        Self.addCacheFolders(h.fs)
        Self.uploadFinishes(h)
        let janitor = CacheJanitor(mounts: h.manager, paths: Self.paths, fs: h.fs, clock: h.clock)
        let clearing = Task { try await janitor.clear("fd1") }
        await h.pass(4)
        let failure: (any Error)? = await { do { try await clearing.value; return nil } catch { return error } }()
        #expect(failure == nil, "clear refused: \(String(describing: failure))")
        #expect(!h.fs.exists(Self.cachePath))
        #expect(!h.fs.exists(Self.metaPath))
    }

    /// CacheJanitor.reclaim after a drained eject: the activity monitor's last report (persisted while the upload was
    /// still queued) must not keep the space either.
    @Test func reclaimAfterADrainedEjectGivesTheSpaceBack() async throws {
        let (h, _) = try await Self.mountedWithPending(1)
        Self.addCacheFolders(h.fs)
        try CacheReportStore(paths: Self.paths, fs: h.fs).write(
            CacheReport(remoteID: "fd1", path: Self.cachePath.path, pathMeta: Self.metaPath.path, pendingUploads: 1))
        Self.uploadFinishes(h)
        let janitor = CacheJanitor(mounts: h.manager, paths: Self.paths, fs: h.fs, clock: h.clock)
        await h.manager.eject("fd1", waitForUploads: true, reason: .user)
        let reclaiming = Task { try await janitor.reclaim("fd1") }
        await h.pass(4)
        let result: Result<Int64, any Error> = await { do { return .success(try await reclaiming.value) } catch {
            return .failure(error)
        } }()
        #expect((try? result.get()) == 8_192, "reclaim: \(result)")
        #expect(!h.fs.exists(Self.cachePath))
    }

    /// The opposite: an eject that did not wait proves nothing, so the report's count still keeps the space.
    @Test func reclaimAfterAnEjectThatDidNotWaitStillRefuses() async throws {
        let (h, _) = try await Self.mountedWithPending(1)
        Self.addCacheFolders(h.fs)
        try CacheReportStore(paths: Self.paths, fs: h.fs).write(
            CacheReport(remoteID: "fd1", path: Self.cachePath.path, pathMeta: Self.metaPath.path, pendingUploads: 1))
        let janitor = CacheJanitor(mounts: h.manager, paths: Self.paths, fs: h.fs, clock: h.clock)
        await h.manager.eject("fd1", waitForUploads: false, reason: .user)
        let reclaiming = Task { try await janitor.reclaim("fd1") }
        await h.pass(2)
        let failure: (any Error)? = await { do { _ = try await reclaiming.value; return nil } catch { return error } }()
        #expect(failure as? CacheJanitorError == .pendingUploads(1))
        #expect(h.fs.exists(Self.cachePath))
    }
}
