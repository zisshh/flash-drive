import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// S8 QuitCoordinator (01-architecture.md §7 F8, 06 §4.4): neither SIGTERM nor `core/quit` flushes rclone's
/// write-back queue, so the quit decision counts pending files and bytes across EVERY mount, and
/// "Upload, then quit" ends only when every queue is empty and `uploadsQueued == 0 && uploadsInProgress == 0`,
/// or at its timeout.
@Suite("QuitCoordinator")
struct QuitCoordinatorTests {
    static let mnt = URL(fileURLWithPath: "/Users/test/FlashDrive", isDirectory: true)

    static func status(_ id: RemoteID, _ phase: MountPhase, route: MountRoute? = .nfsmount) -> MountStatus {
        MountStatus(remoteID: id, phase: phase, mountPoint: mnt.appending(path: id), route: route)
    }

    static func item(_ id: Int, size: Int64, uploading: Bool = false) -> QueueItem {
        QueueItem(name: "file\(id).bin", id: id, size: size, expiry: 5, tries: 0, delay: 5, uploading: uploading)
    }

    static func stats(queued: Int = 0, inProgress: Int = 0) -> VfsStats {
        VfsStats(fs: "/src", diskCache: .init(bytesUsed: 0, erroredFiles: 0, files: 0, outOfSpace: false,
                                              path: "/cache/vfs/x", uploadsInProgress: inProgress,
                                              uploadsQueued: queued, pathMeta: "/cache/vfsMeta/x"))
    }

    /// A FakeMountManager with one mounted remote per (id, client).
    static func mounts(_ remotes: [(RemoteID, FakeRcClient?)], phase: MountPhase = .mounted(.healthy),
                       route: MountRoute? = .nfsmount) -> FakeMountManager
    {
        let mounts = FakeMountManager()
        for (id, client) in remotes {
            mounts.setStatus(status(id, phase, route: route))
            mounts.setRcClient(client, for: id)
        }
        return mounts
    }

    final class Flag: Sendable {
        private let value = Mutex(false)
        func set() { value.withLock { $0 = true } }
        var isSet: Bool { value.withLock { $0 } }
    }

    /// Collects the stream while advancing `clock` one second per poll, until the stream finishes.
    static func collect(_ stream: AsyncStream<Int>, clock: FakeClock, maxSteps: Int = 50) async -> [Int] {
        let finished = Flag()
        let collector = Task {
            var values: [Int] = []
            for await value in stream { values.append(value) }
            finished.set()
            return values
        }
        for _ in 0..<maxSteps where !finished.isSet {
            if await clock.waitForSleepers(1, maxYields: 2_000) {
                clock.advance(by: .seconds(1))
            }
        }
        return await collector.value
    }

    // MARK: - evaluate

    @Test func quitNowWhenNothingIsMounted() async {
        let coordinator = QuitCoordinator(mounts: FakeMountManager(), clock: FakeClock())
        #expect(await coordinator.evaluate() == .quitNow)
    }

    @Test func quitNowWhenEveryMountIsIdle() async {
        let mounts = Self.mounts([("a", FakeRcClient()), ("b", FakeRcClient())])
        let coordinator = QuitCoordinator(mounts: mounts, clock: FakeClock())
        #expect(await coordinator.evaluate() == .quitNow)
    }

    @Test func confirmSumsFilesAndBytesAcrossEveryMount() async {
        let a = FakeRcClient { $0.queue = [.success([Self.item(1, size: 10), Self.item(2, size: 20),
                                                       Self.item(3, size: 30, uploading: true)])]
                               $0.vfsStats = [.success(Self.stats(queued: 2, inProgress: 1))] }
        let b = FakeRcClient { $0.queue = [.success([Self.item(7, size: 48_000_000)])]
                               $0.vfsStats = [.success(Self.stats(queued: 1))] }
        let idle = FakeRcClient()
        let mounts = Self.mounts([("a", a), ("b", b), ("c", idle)])
        mounts.setStatus(Self.status("gone", .unmounted(lastKnownPending: 0)))
        let coordinator = QuitCoordinator(mounts: mounts, clock: FakeClock())

        #expect(await coordinator.evaluate() == .confirm(pendingFiles: 4, pendingBytes: 48_000_060))
        #expect(a.calls.contains(.vfsQueue) && b.calls.contains(.vfsQueue) && idle.calls.contains(.vfsQueue))
        // Deciding never changes anything: no expiry set, nothing unmounted.
        #expect(!a.calls.contains { if case .setQueueExpiry = $0 { true } else { false } })
        #expect(mounts.calls.isEmpty)
    }

    @Test func confirmCountsUploadsTheStatsReportEvenWhenTheQueueLooksEmpty() async {
        let rc = FakeRcClient { $0.queue = [.success([])]
                                $0.vfsStats = [.success(Self.stats(inProgress: 1))] }
        let coordinator = QuitCoordinator(mounts: Self.mounts([("a", rc)]), clock: FakeClock())
        #expect(await coordinator.evaluate() == .confirm(pendingFiles: 1, pendingBytes: 0))
    }

    @Test func aDrainingMountStillCounts() async {
        let rc = FakeRcClient { $0.queue = [.success([Self.item(1, size: 5)])]
                                $0.vfsStats = [.success(Self.stats(queued: 1))] }
        let mounts = Self.mounts([("a", rc)], phase: .draining(remaining: 1, reason: .user))
        let coordinator = QuitCoordinator(mounts: mounts, clock: FakeClock())
        #expect(await coordinator.evaluate() == .confirm(pendingFiles: 1, pendingBytes: 5))
    }

    /// A live mount whose queue cannot be read might hold uploads: never quit silently.
    @Test func anUnreadableLiveMountAsksInsteadOfQuitting() async {
        let broken = FakeRcClient { $0.queue = [.failure(.unreachable)]
                                    $0.vfsStats = [.failure(.unreachable)] }
        let fine = FakeRcClient { $0.queue = [.success([Self.item(1, size: 9)])]
                                  $0.vfsStats = [.success(Self.stats(queued: 1))] }
        let coordinator = QuitCoordinator(mounts: Self.mounts([("a", broken), ("b", fine)]), clock: FakeClock())
        #expect(await coordinator.evaluate() == .confirm(pendingFiles: 1, pendingBytes: 9))

        let alone = QuitCoordinator(mounts: Self.mounts([("a", broken)]), clock: FakeClock())
        #expect(await alone.evaluate() == .confirm(pendingFiles: 0, pendingBytes: 0))
    }

    @Test func aRemoteWithoutAProcessIsNotAsked() async {
        let rc = FakeRcClient { $0.queue = [.failure(.unreachable)] }
        let mounts = Self.mounts([("a", rc)], phase: .unmounted(lastKnownPending: 3))
        let coordinator = QuitCoordinator(mounts: mounts, clock: FakeClock())
        #expect(await coordinator.evaluate() == .quitNow)
        #expect(rc.calls.isEmpty)
    }

    // MARK: - uploadThenQuit

    @Test func uploadThenQuitExpeditesEveryItemOnEveryMountAndFinishesAtZero() async {
        let a = FakeRcClient { $0.queue = [.success([Self.item(1, size: 10), Self.item(2, size: 20)]),
                                           .success([Self.item(2, size: 20, uploading: true)]),
                                           .success([])]
                               $0.vfsStats = [.success(Self.stats(queued: 2)), .success(Self.stats(inProgress: 1)),
                                              .success(Self.stats())] }
        let b = FakeRcClient { $0.queue = [.success([Self.item(1, size: 5)]),
                                           .success([Self.item(9, size: 7)]),       // written during the drain
                                           .success([])]
                               $0.vfsStats = [.success(Self.stats(queued: 1)), .success(Self.stats(queued: 1)),
                                              .success(Self.stats())] }
        let mounts = Self.mounts([("a", a), ("b", b)])
        let clock = FakeClock()
        let coordinator = QuitCoordinator(mounts: mounts, clock: clock)

        let values = await Self.collect(coordinator.uploadThenQuit(timeout: .minutes(10)), clock: clock)

        #expect(values == [3, 2, 0])
        #expect(a.calls.filter { $0 == .setQueueExpiry(id: 1, expiry: -1e9) }.count == 1)
        #expect(a.calls.filter { $0 == .setQueueExpiry(id: 2, expiry: -1e9) }.count == 1)
        #expect(b.calls.contains(.setQueueExpiry(id: 1, expiry: -1e9)))
        #expect(b.calls.contains(.setQueueExpiry(id: 9, expiry: -1e9)))
        #expect(clock.sleepCalls == [.seconds(1), .seconds(1)])
        #expect(mounts.calls.isEmpty)          // draining never unmounts; finalize() does
    }

    /// 06 §4.4: an empty queue is not enough; the upload counters must reach zero too.
    @Test func uploadThenQuitWaitsForTheCountersAfterTheQueueEmpties() async {
        let rc = FakeRcClient { $0.queue = [.success([])]
                                $0.vfsStats = [.success(Self.stats(inProgress: 1)), .success(Self.stats(inProgress: 1)),
                                               .success(Self.stats())] }
        let clock = FakeClock()
        let coordinator = QuitCoordinator(mounts: Self.mounts([("a", rc)]), clock: clock)
        let values = await Self.collect(coordinator.uploadThenQuit(timeout: .minutes(10)), clock: clock)
        #expect(values == [1, 1, 0])
    }

    @Test func uploadThenQuitFinishesAtZeroImmediatelyWhenNothingIsPending() async {
        let clock = FakeClock()
        let coordinator = QuitCoordinator(mounts: Self.mounts([("a", FakeRcClient())]), clock: clock)
        let values = await Self.collect(coordinator.uploadThenQuit(timeout: .minutes(10)), clock: clock)
        #expect(values == [0])
        #expect(clock.sleepCalls.isEmpty)
    }

    @Test func uploadThenQuitStopsAtItsTimeoutWithTheRemainingCount() async {
        let rc = FakeRcClient { $0.queue = [.success([Self.item(1, size: 10)])]
                                $0.vfsStats = [.success(Self.stats(queued: 1))] }
        let mounts = Self.mounts([("a", rc)])
        let clock = FakeClock()
        let coordinator = QuitCoordinator(mounts: mounts, clock: clock)

        let values = await Self.collect(coordinator.uploadThenQuit(timeout: .seconds(3)), clock: clock)

        #expect(values == [1, 1, 1, 1])
        #expect(values.last != 0)
        #expect(clock.now() == FakeClock.epoch.addingTimeInterval(3))
        #expect(mounts.calls.isEmpty)
    }

    /// A mount that had pending uploads and then stops answering is still owed them: no false zero.
    @Test func uploadThenQuitKeepsCountingAMountThatStopsAnswering() async {
        let rc = FakeRcClient { $0.queue = [.success([Self.item(1, size: 10), Self.item(2, size: 10)]),
                                            .failure(.unreachable)]
                                $0.vfsStats = [.success(Self.stats(queued: 2)), .failure(.unreachable)] }
        let mounts = Self.mounts([("a", rc)])
        let clock = FakeClock()
        let coordinator = QuitCoordinator(mounts: mounts, clock: clock)

        let stream = coordinator.uploadThenQuit(timeout: .seconds(2))
        let values = await Self.collect(stream, clock: clock)
        #expect(values == [2, 2, 2])
    }

    @Test func uploadThenQuitKeepsCountingAMountThatDisappearsWithUploadsOwed() async {
        let rc = FakeRcClient { $0.queue = [.success([Self.item(1, size: 10)])]
                                $0.vfsStats = [.success(Self.stats(queued: 1))] }
        let mounts = Self.mounts([("a", rc)])
        let clock = FakeClock()
        let coordinator = QuitCoordinator(mounts: mounts, clock: clock)

        let stream = coordinator.uploadThenQuit(timeout: .seconds(2))
        let finished = Flag()
        let collector = Task {
            var values: [Int] = []
            for await value in stream { values.append(value) }
            finished.set()
            return values
        }
        #expect(await clock.waitForSleepers(1))
        mounts.setStatus(Self.status("a", .unmounted(lastKnownPending: 1)))
        mounts.setRcClient(nil, for: "a")
        for _ in 0..<10 where !finished.isSet {
            if await clock.waitForSleepers(1, maxYields: 2_000) { clock.advance(by: .seconds(1)) }
        }
        #expect(await collector.value == [1, 1, 1])
    }

    @Test func cancellingTheStreamStopsPolling() async {
        let rc = FakeRcClient { $0.queue = [.success([Self.item(1, size: 10)])]
                                $0.vfsStats = [.success(Self.stats(queued: 1))] }
        let clock = FakeClock()
        let coordinator = QuitCoordinator(mounts: Self.mounts([("a", rc)]), clock: clock)
        let consumer = Task {
            var values: [Int] = []
            for await value in coordinator.uploadThenQuit(timeout: .minutes(10)) { values.append(value) }
            return values
        }
        #expect(await clock.waitForSleepers(1))
        consumer.cancel()
        _ = await consumer.value
        for _ in 0..<200 { await Task.yield() }
        let pollsAfterCancel = rc.calls.filter { $0 == .vfsQueue }.count
        clock.advance(by: .seconds(5))
        for _ in 0..<200 { await Task.yield() }
        #expect(rc.calls.filter { $0 == .vfsQueue }.count == pollsAfterCancel)
        #expect(clock.sleeperCount == 0)
    }

    // MARK: - finalize

    @Test func finalizeUnmountsEverythingForQuit() async {
        let mounts = Self.mounts([("a", FakeRcClient())], phase: .unmounted(lastKnownPending: 0))
        let coordinator = QuitCoordinator(mounts: mounts, clock: FakeClock())
        await coordinator.finalize()
        #expect(mounts.calls == [.unmountAll(.quit)])
    }

    @Test func finalizeWaitsForTheProcessesToExit() async {
        let mounts = Self.mounts([("a", FakeRcClient()), ("b", FakeRcClient())])
        let clock = FakeClock()
        let coordinator = QuitCoordinator(mounts: mounts, clock: clock)
        let finished = Flag()
        let task = Task {
            await coordinator.finalize()
            finished.set()
        }
        #expect(await clock.waitForSleepers(1))
        #expect(mounts.calls == [.unmountAll(.quit)])
        mounts.setStatus(Self.status("a", .unmounted(lastKnownPending: 0)))
        mounts.setStatus(Self.status("b", .unmounting(.quit)))
        clock.advance(by: .seconds(1))
        #expect(await clock.waitForSleepers(1))
        #expect(!finished.isSet)
        mounts.setStatus(Self.status("b", .unmounted(lastKnownPending: 0)))
        clock.advance(by: .seconds(1))
        await task.value
        #expect(finished.isSet)
    }

    @Test func finalizeGivesUpWaitingAfterItsCap() async {
        let mounts = Self.mounts([("a", FakeRcClient())], phase: .unmountStuck(.quit))
        let clock = FakeClock()
        let coordinator = QuitCoordinator(mounts: mounts, clock: clock)
        let finished = Flag()
        let task = Task {
            await coordinator.finalize()
            finished.set()
        }
        for _ in 0..<200 where !finished.isSet {
            if await clock.waitForSleepers(1, maxYields: 2_000) { clock.advance(by: .seconds(1)) }
        }
        await task.value
        #expect(clock.now() >= FakeClock.epoch.addingTimeInterval(QuitCoordinator.finalizeCap.timeInterval))
        #expect(clock.now() < FakeClock.epoch.addingTimeInterval(QuitCoordinator.finalizeCap.timeInterval + 2))
    }
}
