import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// R4 (docs/research/09-cache-footprint.md, item 6): `diskCache.bytesUsed` changes only on each rclone cache poll
/// (scenario A: 4.81 GiB reported while 5.00 GiB was on disk), so the published cache figure is the allocated size
/// on disk of the folders the mount reported, measured with `fs.directorySize` on the monitor's own poll. rc's
/// figure is the fallback only when a folder cannot be read (or fails the janitor's path checks). The walk runs
/// off the actor, at most once per poll, and a poll that finds the last walk still running skips it.
@Suite("ActivityMonitor cache figure")
struct ActivityMonitorCacheTests {
    static var paths: AppPaths { ActivityMonitorTests.paths }
    static func cached(_ relative: String) -> URL { paths.cacheDir.appending(path: relative) }

    static func vfs(_ id: RemoteID, bytesUsed: Int64, queued: Int = 0, path: String? = nil) -> VfsStats {
        VfsStats(fs: "/src", diskCache: .init(bytesUsed: bytesUsed, erroredFiles: 0, files: 1, outOfSpace: false,
                                              path: path ?? cached("vfs/\(id)").path, uploadsInProgress: 0,
                                              uploadsQueued: queued, pathMeta: cached("vfsMeta/\(id)").path))
    }

    static let fiveGiB: Int64 = 5_368_709_120

    /// A harness whose monitor sees `fs` through a RecordingFileSystem.
    static func recordingHarness(gate: Bool) -> (MonitorHarness, RecordingFileSystem) {
        let made = Mutex<RecordingFileSystem?>(nil)
        let harness = MonitorHarness { inner in
            let wrapper = RecordingFileSystem(inner, gate: gate)
            made.withLock { $0 = wrapper }
            return wrapper
        }
        guard let wrapper = made.withLock({ $0 }) else { fatalError("MonitorHarness did not call wrap") }
        return (harness, wrapper)
    }

    @Test func theFigureFollowsTheDiskNotBytesUsed() async throws {
        let h = MonitorHarness()
        h.fs.addFile(Self.cached("vfs/gd/big5g.bin"), data: Data(count: 10), allocatedSize: Self.fiveGiB)
        h.fs.addFile(Self.cached("vfsMeta/gd/big5g.bin"), data: Data(count: 10), allocatedSize: 4_096)
        let rc = try #require(h.mount("gd"))
        rc.configure { $0.vfsStats = [.success(Self.vfs("gd", bytesUsed: 5_166_329_856))] }   // A at t = 210 s
        await h.start()
        #expect(await h.activity("gd")?.cacheBytesUsed == Self.fiveGiB + 4_096)

        // The disk grows between rclone's polls: bytesUsed stands still, the figure does not.
        h.fs.addFile(Self.cached("vfs/gd/more.bin"), allocatedSize: 1_000_000)
        await h.advance(seconds: 5)
        #expect(await h.activity("gd")?.cacheBytesUsed == Self.fiveGiB + 1_004_096)

        // rclone's cleaner frees the file; bytesUsed still says 4.81 GiB until its next poll, the figure falls now.
        try h.fs.removeItem(Self.cached("vfs/gd/big5g.bin"))
        try h.fs.removeItem(Self.cached("vfs/gd/more.bin"))
        await h.advance(seconds: 5)
        #expect(await h.activity("gd")?.cacheBytesUsed == 4_096)
        await h.monitor.stop()
    }

    @Test func fallsBackToBytesUsedOnlyWhileTheFolderCannotBeRead() async throws {
        let h = MonitorHarness()
        h.fs.addFile(Self.cached("vfs/gd/a.bin"), allocatedSize: 8_192)
        h.fs.setFailure(CocoaError(.fileReadNoPermission), for: Self.cached("vfs/gd"))
        let rc = try #require(h.mount("gd"))
        rc.configure { $0.vfsStats = [.success(Self.vfs("gd", bytesUsed: 777))] }
        await h.start()
        #expect(await h.activity("gd")?.cacheBytesUsed == 777)

        h.fs.setFailure(nil, for: Self.cached("vfs/gd"))
        await h.advance(seconds: 5)
        #expect(await h.activity("gd")?.cacheBytesUsed == 8_192)   // no vfsMeta folder yet: it holds 0
        await h.monitor.stop()
    }

    /// Never walk a folder the janitor would refuse: a bad report could otherwise make the monitor size the disk.
    @Test func neverWalksAReportedFolderOutsideTheCache() async throws {
        let (h, recording) = Self.recordingHarness(gate: false)
        h.fs.addFile(URL(fileURLWithPath: "/Users/tester/Documents/huge.bin"), allocatedSize: 1 << 40)
        let rc = try #require(h.mount("gd"))
        rc.configure { $0.vfsStats = [.success(Self.vfs("gd", bytesUsed: 555, path: "/Users/tester/Documents"))] }
        await h.start()
        #expect(await h.activity("gd")?.cacheBytesUsed == 555)
        #expect(recording.sized.isEmpty)
        await h.monitor.stop()
    }

    @Test func walksAtMostOncePerPoll() async throws {
        let (h, recording) = Self.recordingHarness(gate: false)
        h.fs.addFile(Self.cached("vfs/gd/a.bin"), allocatedSize: 4_096)
        let rc = try #require(h.mount("gd"))
        rc.configure { $0.vfsStats = [.success(Self.vfs("gd", bytesUsed: 1))] }
        await h.start()
        await h.advance(seconds: 10)                          // 11 ticks, idle cadence: polls at 0, 5, 10
        #expect(ActivityMonitorTests.coreStatsCalls(rc) == 3)
        #expect(recording.sized.filter { $0 == Self.cached("vfs/gd").path }.count == 3)
        await h.monitor.stop()
    }

    @Test func aPollSkipsTheWalkWhileTheLastOneIsStillRunning() async throws {
        let (h, recording) = Self.recordingHarness(gate: true)
        defer { recording.release() }
        h.fs.addFile(Self.cached("vfs/gd/a.bin"), allocatedSize: 1_048_576)
        let rc = try #require(h.mount("gd"))
        let item = QueueItem(name: "a.bin", id: 1, size: 1, expiry: 5, tries: 0, delay: 5, uploading: false)
        rc.configure {                                        // busy: polled every second
            $0.queue = [.success([item])]
            $0.vfsStats = [.success(Self.vfs("gd", bytesUsed: 42))]
        }
        let data = Self.cached("vfs/gd").path
        await h.monitor.start()
        #expect(await eventually { recording.sized.filter { $0 == data }.count == 1 })   // the walk is stuck
        #expect(await eventually { await h.monitor.inFlightCount == 0 })                 // the poll is not

        for _ in 0..<5 {
            h.clock.advance(by: .seconds(1))
            _ = await h.clock.waitForSleepers(1)
            #expect(await eventually { await h.monitor.inFlightCount == 0 })
        }
        #expect(ActivityMonitorTests.coreStatsCalls(rc) == 6)  // rc polling went on: health is not held up
        #expect(recording.sized.filter { $0 == data }.count == 1)   // skipped, not queued
        #expect(await h.monitor.walksInFlight == 1)
        #expect(await h.activity("gd")?.cacheBytesUsed == 42)  // nothing measured yet: rc's figure

        recording.release()
        #expect(await eventually { await h.activity("gd")?.cacheBytesUsed == 1_048_576 })
        h.clock.advance(by: .seconds(1))
        _ = await h.clock.waitForSleepers(1)
        #expect(await eventually { recording.sized.filter { $0 == data }.count == 2 })   // the next poll walks again
        await h.monitor.stop()
    }

    // MARK: - The report the janitor reclaims with (Part A)

    @Test func eachPollPersistsWhatTheMountReportedSoReclaimCanUseIt() async throws {
        let (h, recording) = Self.recordingHarness(gate: false)
        h.fs.addFile(Self.cached("vfs/gd/a.bin"), allocatedSize: 4_096)
        h.fs.addFile(Self.cached("vfsMeta/gd/a.bin"), data: CacheJanitorReclaimTests.meta(dirty: false))
        let rc = try #require(h.mount("gd"))
        rc.configure { $0.vfsStats = [.success(Self.vfs("gd", bytesUsed: 1, queued: 2)), .success(Self.vfs("gd", bytesUsed: 1))] }
        await h.start()
        let store = CacheReportStore(paths: Self.paths, fs: h.fs)
        #expect(store.read("gd") == CacheReport(remoteID: "gd", path: Self.cached("vfs/gd").path,
                                                pathMeta: Self.cached("vfsMeta/gd").path, pendingUploads: 2,
                                                helperFilesHeldBack: true))
        await h.advance(seconds: 1)                           // busy cadence: the next poll sees nothing pending
        #expect(store.read("gd")?.pendingUploads == 0)
        await h.advance(seconds: 10)
        let reportFile = Self.paths.cacheReportsDir.appending(path: "gd.json").path
        #expect(recording.written.filter { $0 == reportFile }.count == 2)   // written only when it changed

        // Eject: the janitor gives the space back from that report, with no rc left to ask.
        h.setPhase("gd", .unmounted(lastKnownPending: 0))
        h.mounts.setRcClient(nil, for: "gd")
        await h.advance(seconds: 1)
        let janitor = CacheJanitor(mounts: h.mounts, paths: Self.paths, fs: h.fs, clock: h.clock)
        #expect(try await janitor.reclaim("gd") > 0)
        #expect(!h.fs.exists(Self.cached("vfs/gd")) && !h.fs.exists(Self.cached("vfsMeta/gd")))
        await h.monitor.stop()
    }
}

/// Forwards to FakeFileSystem and records which folders were sized and which files written. With `gate`, the first
/// `directorySize` blocks its (non-actor) thread until `release()`: a walk that takes a long time.
final class RecordingFileSystem: FileSystemProbing {
    private struct State {
        var sized: [String] = []
        var written: [String] = []
    }

    private let inner: FakeFileSystem
    private let state = Mutex(State())
    private let gate: DispatchSemaphore?

    init(_ inner: FakeFileSystem, gate: Bool = false) {
        self.inner = inner
        self.gate = gate ? DispatchSemaphore(value: 0) : nil
    }

    var sized: [String] { state.withLock { $0.sized } }
    var written: [String] { state.withLock { $0.written } }

    /// Opens the gate for good (idempotent enough: extra signals are harmless here).
    func release() {
        for _ in 0..<8 { gate?.signal() }
    }

    func directorySize(_ url: URL) throws -> Int64 {
        let first = state.withLock { s -> Bool in
            s.sized.append(url.path)
            return s.sized.count == 1
        }
        if first, let gate { _ = gate.wait(timeout: .now() + 10) }
        return try inner.directorySize(url)
    }

    func writeFile(_ data: Data, to url: URL, posixPermissions: Int16?) throws {
        state.withLock { $0.written.append(url.path) }
        try inner.writeFile(data, to: url, posixPermissions: posixPermissions)
    }

    func exists(_ url: URL) -> Bool { inner.exists(url) }
    func isDirectory(_ url: URL) -> Bool { inner.isDirectory(url) }
    func isExecutable(_ url: URL) -> Bool { inner.isExecutable(url) }
    func contentsOfDirectory(_ url: URL) throws -> [URL] { try inner.contentsOfDirectory(url) }
    func mountEntry(at url: URL) -> MountEntry? { inner.mountEntry(at: url) }
    func extendedAttribute(_ name: String, of url: URL) -> Data? { inner.extendedAttribute(name, of: url) }
    func createDirectory(_ url: URL) throws { try inner.createDirectory(url) }
    func removeItem(_ url: URL) throws { try inner.removeItem(url) }
    func setExcludedFromBackup(_ url: URL) throws { try inner.setExcludedFromBackup(url) }
    func readFile(_ url: URL, offset: Int64, maxLength: Int?) throws -> Data {
        try inner.readFile(url, offset: offset, maxLength: maxLength)
    }
    func moveItem(at source: URL, to destination: URL) throws { try inner.moveItem(at: source, to: destination) }
    func fileSize(_ url: URL) -> Int64? { inner.fileSize(url) }
    func resolvingSymlinks(_ url: URL) -> URL { inner.resolvingSymlinks(url) }
}
