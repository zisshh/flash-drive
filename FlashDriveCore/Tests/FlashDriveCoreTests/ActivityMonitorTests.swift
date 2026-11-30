import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// `ActivityMonitor` with FakeMountManager, FakeRcClient, FakeFileSystem and FakeClock (01-architecture.md §9 S7).
/// The monitor ticks every `interval` (1 s); each mounted remote is polled when due: 1 s after its last poll while
/// anything is queued, 5 s otherwise. A remote whose poll has not returned is skipped (08 D5).
@Suite("ActivityMonitor")
struct ActivityMonitorTests {
    static let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
    static let paths = AppPaths.standard(home: home)
    static let mountPoint = URL(fileURLWithPath: "/Users/tester/FlashDrive/Google Drive", isDirectory: true)

    static func stats(errors: Int, lastError: String? = nil) -> CoreStats {
        CoreStats(bytes: 0, errors: errors, fatalError: false, retryError: true, lastError: lastError, speed: 0, transfers: 0)
    }

    static let queued = QueueItem(name: "a.bin", id: 1, size: 10, expiry: 4, tries: 0, delay: 5, uploading: false)

    static func coreStatsCalls(_ rc: FakeRcClient) -> Int { rc.calls.filter { $0 == .coreStats }.count }

    // MARK: - Snapshot contents

    @Test func publishesQueueTransfersCacheAndSpace() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd"))
        let transfer = CoreStats.Transfer(name: "a.bin", size: 10, bytes: 4, percentage: 40, speed: 2)
        rc.configure {
            $0.queue = [.success([Self.queued])]
            $0.coreStats = [.success(CoreStats(bytes: 4, errors: 0, fatalError: false, retryError: false, speed: 2,
                                               transfers: 0, transferring: [transfer]))]
            $0.vfsStats = [.success(VfsStats(fs: "/x", diskCache: .init(
                bytesUsed: 4_200, erroredFiles: 2, files: 3, outOfSpace: false, path: "/c/vfs/gd",
                uploadsInProgress: 1, uploadsQueued: 1, pathMeta: "/c/vfsMeta/gd")))]
            $0.about = [.success(SpaceUsage(total: 100, used: 40, free: 60, other: 5))]
        }
        var updates = h.monitor.updates().makeAsyncIterator()
        await h.start()

        let activity = try #require(await h.activity("gd"))
        #expect(activity.queue == [Self.queued])
        #expect(activity.transferring == [transfer])
        #expect(activity.uploadsInProgress == 1)
        #expect(activity.uploadsQueued == 1)
        #expect(activity.cacheBytesUsed == 4_200)
        #expect(activity.erroredFiles == 2)
        #expect(activity.cacheOutOfSpace == false)
        #expect(activity.space == SpaceUsage(total: 100, used: 40, free: 60, other: 5))
        #expect(activity.lastError == nil)

        var latest: [RemoteID: RemoteActivity]?
        for _ in 0..<10 where latest?["gd"] != activity { latest = await updates.next() }
        #expect(latest?["gd"] == activity)
        await h.monitor.stop()
    }

    @Test func updatesReplaysTheLatestSnapshotToANewSubscriber() async throws {
        let h = MonitorHarness()
        h.mount("gd")
        await h.start()
        var late = h.monitor.updates().makeAsyncIterator()
        let first = await late.next()
        #expect(first?["gd"] != nil)
        await h.monitor.stop()
    }

    @Test func pollsOnlyMountedRemotes() async throws {
        let h = MonitorHarness()
        let gd = try #require(h.mount("gd"))
        let db = FakeRcClient()
        h.mounts.setStatus(MountStatus(remoteID: "db", phase: .starting(attempt: 1), mountPoint: Self.mountPoint))
        h.mounts.setRcClient(db, for: "db")
        await h.start()
        await h.advance(seconds: 10)

        #expect(Self.coreStatsCalls(gd) == 3)
        #expect(db.calls.isEmpty)
        #expect(await h.activity("db") == nil)
        await h.monitor.stop()
    }

    @Test func aRemoteThatLeavesMountedDropsOut() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd"))
        await h.start()
        #expect(await h.activity("gd") != nil)

        h.setPhase("gd", .unmounted(lastKnownPending: 0))
        await h.advance(seconds: 5)
        #expect(await h.activity("gd") == nil)
        #expect(Self.coreStatsCalls(rc) == 1)
        await h.monitor.stop()
    }

    // MARK: - Cadence (FakeClock)

    @Test func pollsEveryFiveSecondsWhenIdleAndEverySecondWhileQueued() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd"))
        // Each poll reads the queue twice (the early hold, then with the counters).
        rc.configure { $0.queue = [.success([]), .success([]), .success([]), .success([]), .success([Self.queued])] }
        await h.start()
        #expect(Self.coreStatsCalls(rc) == 1)                 // t = 0

        await h.advance(seconds: 4)
        #expect(Self.coreStatsCalls(rc) == 1)                 // idle: nothing before t = 5
        await h.advance(seconds: 1)
        #expect(Self.coreStatsCalls(rc) == 2)                 // t = 5
        await h.advance(seconds: 5)
        #expect(Self.coreStatsCalls(rc) == 3)                 // t = 10: the queue now has an item
        await h.advance(seconds: 3)
        #expect(Self.coreStatsCalls(rc) == 6)                 // t = 11, 12, 13: every second while queued
        #expect(h.clock.sleepCalls.allSatisfy { $0 == .seconds(1) })
        await h.monitor.stop()
    }

    @Test func busyMeansQueueOrCacheCountersOrTransfers() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd"))
        rc.configure {
            $0.vfsStats = [.success(VfsStats(fs: "/x", diskCache: .init(
                bytesUsed: 0, erroredFiles: 0, files: 0, outOfSpace: false, path: "/c", uploadsInProgress: 1,
                uploadsQueued: 0, pathMeta: "/m")))]
        }
        await h.start()
        await h.advance(seconds: 2)
        #expect(Self.coreStatsCalls(rc) == 3)                 // uploadsInProgress > 0 keeps the 1 s cadence
        await h.monitor.stop()
    }

    @Test func aPollStillInFlightSkipsTheNextTick() async throws {
        let h = MonitorHarness()
        let gated = GatedRcClient()
        h.mount("gd", rc: gated)
        let other = try #require(h.mount("db"))
        await h.monitor.start()
        #expect(await eventually { gated.coreStatsCalls == 1 })
        #expect(await eventually { await h.monitor.inFlightCount == 1 })   // db done, gd stuck

        for _ in 0..<10 {                                     // gd's poll hangs for 10 s
            h.clock.advance(by: .seconds(1))
            _ = await h.clock.waitForSleepers(1)
            #expect(await eventually { await h.monitor.inFlightCount == 1 })
        }
        #expect(gated.coreStatsCalls == 1)                    // skipped, not queued
        #expect(Self.coreStatsCalls(other) == 3)              // the other remote kept its 5 s cadence (0, 5, 10)

        gated.release()
        #expect(await eventually { await h.monitor.inFlightCount == 0 })
        await h.advance(seconds: 4)
        #expect(gated.coreStatsCalls == 1)                    // next poll is 5 s after the slow one returned
        await h.advance(seconds: 1)
        #expect(gated.coreStatsCalls == 2)
        await h.monitor.stop()
    }

    // MARK: - Space from the mount's own rc

    @Test func spaceComesFromAboutOnTheMountsRcEveryFiveMinutes() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gdrive_1"))
        rc.configure { $0.about = [.success(SpaceUsage(total: 1, used: 1)), .success(SpaceUsage(total: 2, used: 1))] }
        await h.start()
        #expect(rc.calls.filter { $0 == .about(fs: "gdrive_1:") }.count == 1)
        #expect(await h.activity("gdrive_1")?.space == SpaceUsage(total: 1, used: 1))

        await h.advance(seconds: 295)
        #expect(rc.calls.filter { $0 == .about(fs: "gdrive_1:") }.count == 1)
        await h.advance(seconds: 5)
        #expect(rc.calls.filter { $0 == .about(fs: "gdrive_1:") }.count == 2)
        #expect(await h.activity("gdrive_1")?.space == SpaceUsage(total: 2, used: 1))
        #expect(rc.calls.allSatisfy { if case .about(let fs) = $0 { fs == "gdrive_1:" } else { true } })
        await h.monitor.stop()
    }

    @Test func aFailedAboutKeepsTheLastKnownSpace() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd"))
        rc.configure { $0.about = [.success(SpaceUsage(total: 9, used: 3)), .failure(.unreachable)] }
        await h.start()
        await h.advance(seconds: 300)
        #expect(rc.calls.filter { $0 == .about(fs: "gd:") }.count == 2)
        #expect(await h.activity("gd")?.space == SpaceUsage(total: 9, used: 3))
        await h.monitor.stop()
    }

    // MARK: - Classification and health

    @Test func stickyLastErrorWithUnchangedErrorsReportsNothingNew() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd"))
        let rate = "googleapi: Error 403: Rate Limit Exceeded, rateLimitExceeded"
        rc.configure { $0.coreStats = [.success(Self.stats(errors: 1, lastError: rate))] }
        await h.start()
        #expect(h.reports("gd") == [.rateLimited])
        #expect(await h.activity("gd")?.lastError == .rateLimited)

        h.appendLog("gd", #"{"level":"info","msg":"vfs cache: upload succeeded try #2"}"# + "\n")
        await h.advance(seconds: 5)
        #expect(h.reports("gd") == [.rateLimited, .healthy])
        #expect(await h.activity("gd")?.lastError == nil)

        await h.advance(seconds: 20)                          // errors stays 1, lastError still present
        #expect(h.reports("gd") == [.rateLimited, .healthy])
        #expect(await h.activity("gd")?.lastError == nil)
        await h.monitor.stop()
    }

    @Test func aGrowingErrorCountIsClassifiedAgain() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd"))
        rc.configure {
            $0.coreStats = [.success(Self.stats(errors: 0)),
                            .success(Self.stats(errors: 2, lastError: "dial tcp: lookup x: no such host"))]
        }
        await h.start()
        #expect(h.reports("gd").isEmpty)
        await h.advance(seconds: 5)
        #expect(h.reports("gd") == [.offline])
        #expect(await h.activity("gd")?.lastError == .network)
        await h.monitor.stop()
    }

    @Test func healthReportingIsDeduplicated() async throws {
        let h = MonitorHarness()
        h.mount("gd")
        await h.start()
        #expect(h.reports("gd").isEmpty)                      // healthy, as the mount already says

        for _ in 0..<3 {
            try h.appendFixture("gd", "quota")
            await h.advance(seconds: 5)
        }
        #expect(h.reports("gd") == [.quotaExceeded])
        #expect(await h.activity("gd")?.lastError == .quotaExceeded)
        await h.monitor.stop()
    }

    @Test func dailyUploadLimitIsReportedAsRateLimitedButKeepsItsClass() async throws {
        let h = MonitorHarness()
        h.mount("gd")
        await h.start()
        try h.appendFixture("gd", "daily-upload-limit")
        await h.advance(seconds: 5)
        #expect(h.reports("gd") == [.rateLimited])
        #expect(await h.activity("gd")?.lastError == .dailyUploadLimit)
        await h.monitor.stop()
    }

    @Test("each class fixture drives its health", arguments: [
        ("auth-expired", MountHealth.authExpired, ClassifiedError.authExpired),
        ("rate-limited", .rateLimited, .rateLimited),
        ("quota", .quotaExceeded, .quotaExceeded),
        ("network", .offline, .network),
    ])
    func fixtureHealth(_ fixture: String, _ health: MountHealth, _ error: ClassifiedError) async throws {
        let h = MonitorHarness()
        h.mount("gd")
        await h.start()
        try h.appendFixture("gd", fixture)
        await h.advance(seconds: 5)
        #expect(h.reports("gd") == [health])
        #expect(await h.activity("gd")?.lastError == error)
        await h.monitor.stop()
    }

    @Test func benignLogLinesReportNothing() async throws {
        let h = MonitorHarness()
        h.mount("gd")
        await h.start()
        try h.appendFixture("gd", "benign")
        await h.advance(seconds: 5)
        #expect(h.reports("gd").isEmpty)
        #expect(await h.activity("gd")?.lastError == nil)
        await h.monitor.stop()
    }

    @Test func linesWrittenBeforeTheMountWasSeenAreIgnored() async throws {
        let h = MonitorHarness()
        try h.appendFixture("gd", "auth-expired")             // an earlier run of the same remote
        h.mount("gd")
        await h.start()
        await h.advance(seconds: 5)
        #expect(h.reports("gd").isEmpty)
        #expect(await h.activity("gd")?.lastError == nil)
        await h.monitor.stop()
    }

    @Test func unmountDetectedIsShownButChangesNoHealth() async throws {
        let h = MonitorHarness()
        h.mount("gd")
        await h.start()
        try h.appendFixture("gd", "unmount-detected")
        await h.advance(seconds: 5)
        #expect(h.reports("gd").isEmpty)
        #expect(await h.activity("gd")?.lastError == .unmountDetected)
        await h.monitor.stop()
    }

    @Test func anOtherErrorDoesNotHideAHeldClass() async throws {
        let h = MonitorHarness()
        h.mount("gd")
        await h.start()
        try h.appendFixture("gd", "auth-expired")
        await h.advance(seconds: 5)
        h.appendLog("gd", #"{"level":"error","msg":"Statfs failed: directory not found"}"# + "\n")
        await h.advance(seconds: 5)
        #expect(h.reports("gd") == [.authExpired])
        #expect(await h.activity("gd")?.lastError == .authExpired)
        await h.monitor.stop()
    }

    @Test func aTransientClassFadesAfterFiveMinutesButAuthDoesNot() async throws {
        let h = MonitorHarness()
        h.mount("gd")
        h.mount("db")
        await h.start()
        try h.appendFixture("gd", "network")
        try h.appendFixture("db", "auth-expired")
        await h.advance(seconds: 5)
        #expect(h.reports("gd") == [.offline])
        #expect(h.reports("db") == [.authExpired])

        await h.advance(seconds: 300)
        #expect(h.reports("gd") == [.offline, .healthy])
        #expect(await h.activity("gd")?.lastError == nil)
        #expect(h.reports("db") == [.authExpired])
        #expect(await h.activity("db")?.lastError == .authExpired)
        await h.monitor.stop()
    }

    @Test func cacheOutOfSpaceIsCacheFull() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd"))
        rc.configure {
            $0.vfsStats = [.success(VfsStats(fs: "/x", diskCache: .init(
                bytesUsed: 1, erroredFiles: 0, files: 1, outOfSpace: true, path: "/c", uploadsInProgress: 0,
                uploadsQueued: 0, pathMeta: "/m")))]
        }
        await h.start()
        #expect(h.reports("gd") == [.cacheFull])
        #expect(await h.activity("gd")?.cacheOutOfSpace == true)
        await h.monitor.stop()
    }

    @Test func onlyItsOwnClassificationChangesAreReported() async throws {
        let h = MonitorHarness()
        h.mount("gd", health: .offline)                       // set by S4 (network monitor), not by us
        await h.start()
        await h.advance(seconds: 10)
        #expect(h.reports("gd").isEmpty)                      // no error seen: nothing to say, S4's offline stands
        try h.appendFixture("gd", "rate-limited")
        await h.advance(seconds: 5)
        #expect(h.reports("gd") == [.rateLimited])
        await h.monitor.stop()
    }

    @Test func publishedErrorTextIsRedacted() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd"))
        rc.configure {
            $0.coreStats = [.success(Self.stats(errors: 1, lastError: "odd failure, refresh_token=FIXTURE-SECRET-9"))]
        }
        await h.start()
        let error = try #require(await h.activity("gd")?.lastError)
        guard case .other(let text) = error else {
            Issue.record("expected .other, got \(error)")
            return
        }
        #expect(!text.contains("FIXTURE-SECRET"))
        await h.monitor.stop()
    }

    @Test func rcFailuresKeepTheLastValues() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd"))
        rc.configure { $0.queue = [.success([Self.queued]), .success([Self.queued]), .failure(.unreachable)] }
        await h.start()
        await h.advance(seconds: 3)
        #expect(await h.activity("gd")?.queue == [Self.queued])
        #expect(h.reports("gd").isEmpty)
        await h.monitor.stop()
    }

    // MARK: - Actions

    @Test func uploadNowAndPostponeSetTheQueueExpiry() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd"))
        try await h.monitor.uploadNow("gd", item: 7)
        try await h.monitor.postpone("gd", item: 8)
        try await h.monitor.refresh("gd", recursive: true)
        #expect(rc.calls == [.setQueueExpiry(id: 7, expiry: -1e9), .setQueueExpiry(id: 8, expiry: 1e9),
                             .refresh(dirs: [], recursive: true)])
    }

    @Test func actionsOnAnUnmountedRemoteThrow() async {
        let h = MonitorHarness()
        await #expect(throws: ActivityMonitorError.notMounted("gd")) { try await h.monitor.uploadNow("gd", item: 1) }
        await #expect(throws: ActivityMonitorError.notMounted("gd")) { try await h.monitor.postpone("gd", item: 1) }
        await #expect(throws: ActivityMonitorError.notMounted("gd")) { try await h.monitor.refresh("gd", recursive: false) }
    }

    @Test func rcErrorsFromActionsPropagate() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd"))
        rc.configure { $0.setQueueExpiryError = .http(status: 500, body: "no VFS active") }
        await #expect(throws: RcError.http(status: 500, body: "no VFS active")) {
            try await h.monitor.uploadNow("gd", item: 1)
        }
    }

    // MARK: - Lifecycle

    @Test func stopEndsTickingAndStartIsIdempotent() async throws {
        let h = MonitorHarness()
        let rc = try #require(h.mount("gd"))
        await h.monitor.start()
        await h.start()
        #expect(h.clock.sleeperCount == 1)
        await h.monitor.stop()
        #expect(await eventually { h.clock.sleeperCount == 0 })
        h.clock.advance(by: .seconds(60))
        for _ in 0..<200 { await Task.yield() }
        #expect(Self.coreStatsCalls(rc) == 1)
    }
}

/// Everything one test needs. `start()` launches the monitor and waits for its first tick.
final class MonitorHarness: Sendable {
    let mounts = FakeMountManager()
    let fs = FakeFileSystem()
    let clock = FakeClock()
    let monitor: ActivityMonitor

    /// `wrap` lets a test put a recording or gated file system between the monitor and `fs`.
    init(wrap: (FakeFileSystem) -> any FileSystemProbing = { $0 }) {
        monitor = ActivityMonitor(mounts: mounts, paths: ActivityMonitorTests.paths, fs: wrap(fs), clock: clock)
    }

    @discardableResult
    func mount(_ id: RemoteID, health: MountHealth = .healthy, rc: (any RcClienting)? = FakeRcClient(),
               route: MountRoute? = nil) -> FakeRcClient? {
        mounts.setStatus(MountStatus(remoteID: id, phase: .mounted(health), mountPoint: ActivityMonitorTests.mountPoint,
                                     route: route))
        mounts.setRcClient(rc, for: id)
        return rc as? FakeRcClient
    }

    func setPhase(_ id: RemoteID, _ phase: MountPhase) {
        mounts.setStatus(MountStatus(remoteID: id, phase: phase, mountPoint: ActivityMonitorTests.mountPoint))
    }

    func logFile(_ id: RemoteID) -> URL { ActivityMonitorTests.paths.logFile(for: id) }

    func appendLog(_ id: RemoteID, _ text: String) {
        let old = (try? fs.readFile(logFile(id))) ?? Data()
        fs.addFile(logFile(id), data: old + Data(text.utf8))
    }

    func appendFixture(_ id: RemoteID, _ name: String) throws {
        let url = try #require(Bundle.module.resourceURL).appending(path: "Fixtures/logs/\(name).jsonl")
        appendLog(id, String(decoding: try Data(contentsOf: url), as: UTF8.self))
    }

    func start() async {
        await monitor.start()
        await settle()
    }

    /// The ticker is asleep again and no poll or cache-folder walk is running.
    func settle() async {
        _ = await clock.waitForSleepers(1)
        for _ in 0..<10_000 {
            if await monitor.inFlightCount == 0, await monitor.walksInFlight == 0 { return }
            await Task.yield()
        }
    }

    /// Advances one second at a time, settling after each tick.
    func advance(seconds: Int) async {
        for _ in 0..<seconds {
            clock.advance(by: .seconds(1))
            await settle()
        }
    }

    func reports(_ id: RemoteID) -> [MountHealth] {
        mounts.calls.compactMap { call in
            if case .report(let rid, let health) = call, rid == id { return health }
            return nil
        }
    }

    func activity(_ id: RemoteID) async -> RemoteActivity? {
        await monitor.snapshot[id]
    }
}

/// Yields until `condition` holds (or gives up).
func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<20_000 {
        if await condition() { return true }
        await Task.yield()
    }
    return await condition()
}

/// An rc client whose first `coreStats()` hangs until `release()`: a stuck mount (08 D5).
final class GatedRcClient: RcClienting {
    private struct State {
        var calls = 0
        var released = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())
    private let inner = FakeRcClient()

    var coreStatsCalls: Int { state.withLock { $0.calls } }

    func release() {
        let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
            s.released = true
            defer { s.waiter = nil }
            return s.waiter
        }
        waiter?.resume()
    }

    func coreStats() async throws -> CoreStats {
        let first = state.withLock { s -> Bool in
            s.calls += 1
            return s.calls == 1 && !s.released
        }
        if first {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLock { s -> Bool in
                    if s.released { return true }
                    s.waiter = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        return try await inner.coreStats()
    }

    func pid() async throws -> Int32 { try await inner.pid() }
    func version() async throws -> String { try await inner.version() }
    func vfsStats() async throws -> VfsStats { try await inner.vfsStats() }
    func vfsQueue() async throws -> [QueueItem] { try await inner.vfsQueue() }
    func setQueueExpiry(id: Int, expiry: Double) async throws { try await inner.setQueueExpiry(id: id, expiry: expiry) }
    func refresh(dirs: [String], recursive: Bool) async throws { try await inner.refresh(dirs: dirs, recursive: recursive) }
    func about(fs: String) async throws -> SpaceUsage { try await inner.about(fs: fs) }
    func quit() async throws { try await inner.quit() }
}
