import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// R4, give the space back without being asked: the composition calls the real `CacheJanitor` (here on
/// FakeFileSystem, FakeMountManager and FakeClock) after a drained user eject, at the end of quit after everything is
/// unmounted, and once at startup after the orphan cleanup and before any automatic mount. A refusal leaves the data
/// alone, never blocks or fails what it follows, and is logged without a file name. Every deletion is in the fake.
@Suite("Composition reclaim")
struct CompositionReclaimTests {
    static let paths = AppPaths.standard(home: CompositionHarness.home)
    static func cached(_ relative: String) -> URL { paths.cacheDir.appending(path: relative) }

    /// A remote's cache as its mount left it: one file, its rclone metadata, and the persisted report.
    static func leave(_ id: RemoteID, in fs: FakeFileSystem, file: String = "Photos/a.jpg", dirty: Bool = false,
                      reportedPending: Int = 0) throws {
        fs.addFile(cached("vfs/\(id)/\(file)"), data: Data(count: 10), allocatedSize: 4_096)
        fs.addFile(cached("vfsMeta/\(id)/\(file)"), data: CacheJanitorReclaimTests.meta(dirty: dirty), allocatedSize: 4_096)
        try CacheReportStore(paths: paths, fs: fs).write(CacheReport(
            remoteID: id, path: cached("vfs/\(id)").path, pathMeta: cached("vfsMeta/\(id)").path,
            pendingUploads: reportedPending))
    }

    static func hasCache(_ id: RemoteID, _ fs: FakeFileSystem, file: String = "Photos/a.jpg") -> Bool {
        fs.exists(cached("vfs/\(id)/\(file)")) && fs.exists(cached("vfsMeta/\(id)/\(file)"))
    }

    static func hasNoCache(_ id: RemoteID, _ fs: FakeFileSystem) -> Bool {
        !fs.exists(cached("vfs/\(id)")) && !fs.exists(cached("vfsMeta/\(id)"))
    }

    /// No path, no cached file's name: a log line may name the remote and say why, nothing more.
    static func namesNoFile(_ line: String, _ names: [String] = ["a.jpg", "Photos"]) -> Bool {
        !line.contains("/") && names.allSatisfy { !line.contains($0) }
    }

    // MARK: - Eject

    @Test func aDrainedUserEjectGivesTheCacheBackOnceItIsUnmounted() async throws {
        let fs = FakeFileSystem()
        try Self.leave("work", in: fs)
        try Self.leave("home", in: fs)
        fs.addFile(URL(fileURLWithPath: "/Users/tester/Documents/thesis.pdf"))
        let h = CompositionHarness(fs: fs, realJanitor: true)
        h.status("home", .unmounted(lastKnownPending: 0))
        h.status("work", .draining(remaining: 1, reason: .user))   // the live manager is draining by the time eject returns

        #expect(await h.composition.perform(.eject("work")) == nil)
        #expect(h.mounts.calls.last == .eject("work", waitForUploads: true, reason: .user))
        #expect(await h.clock.waitForSleepers(1))      // the janitor follows the drain; it deletes nothing yet
        #expect(Self.hasCache("work", fs))

        h.status("work", .unmounted(lastKnownPending: 0))
        h.clock.advance(by: CacheJanitor.unmountPoll)
        await h.eventually("work's cache given back") { Self.hasNoCache("work", fs) }
        await h.eventually("logged") { !h.log.lines.isEmpty }
        #expect(Self.hasCache("home", fs))             // only the ejected remote
        #expect(fs.exists(URL(fileURLWithPath: "/Users/tester/Documents/thesis.pdf")))
        let line = try #require(h.log.lines.first?.text)
        #expect(line.contains("work") && line.contains("given back"))
        #expect(Self.namesNoFile(line))
    }

    @Test func anEjectWhoseCacheStillHoldsUnuploadedDataKeepsItAndSaysWhyWithoutNamingIt() async throws {
        let fs = FakeFileSystem()
        try Self.leave("work", in: fs, file: "Plans/secret-merger.key", dirty: true)
        let h = CompositionHarness(fs: fs, realJanitor: true)
        h.status("work", .draining(remaining: 1, reason: .user))

        #expect(await h.composition.perform(.eject("work")) == nil)
        #expect(await h.clock.waitForSleepers(1))
        h.status("work", .unmounted(lastKnownPending: 0))
        h.clock.advance(by: CacheJanitor.unmountPoll)
        await h.eventually("the refusal is logged") { !h.log.lines.isEmpty }

        #expect(Self.hasCache("work", fs, file: "Plans/secret-merger.key"))
        let line = try #require(h.log.lines.first?.text)
        #expect(line.contains("work") && line.contains("kept"))
        #expect(Self.namesNoFile(line, ["secret-merger", "Plans", ".key"]))
    }

    @Test func anEjectThatEndsMountedAgainKeepsTheCacheAndDoesNotFail() async throws {
        let fs = FakeFileSystem()
        try Self.leave("work", in: fs)
        let h = CompositionHarness(fs: fs, realJanitor: true)
        h.status("work", .draining(remaining: 1, reason: .user))

        #expect(await h.composition.perform(.eject("work")) == nil)
        #expect(await h.clock.waitForSleepers(1))
        h.status("work", .mounted(.healthy))   // the user mounted it again meanwhile
        h.clock.advance(by: CacheJanitor.unmountPoll)
        await h.eventually("the refusal is logged") { !h.log.lines.isEmpty }

        #expect(Self.hasCache("work", fs))
        #expect(h.log.lines.first?.text.contains("kept") == true)
        #expect(h.mounts.calls.filter { if case .eject = $0 { true } else { false } }.count == 1)   // nothing re-sent
    }

    // MARK: - Quit

    @Test func quitGivesEveryCleanCacheBackAfterEverythingIsUnmounted() async throws {
        let fs = FakeFileSystem()
        try Self.leave("work", in: fs)
        try Self.leave("home", in: fs)
        let h = CompositionHarness(fs: fs, realJanitor: true)
        h.status("work", .unmounted(lastKnownPending: 0))
        h.status("home", .unmounted(lastKnownPending: 0))

        await h.composition.finalize()

        #expect(Self.hasNoCache("work", fs) && Self.hasNoCache("home", fs))
        #expect(h.log.lines.count == 2)
        #expect(h.log.lines.allSatisfy { $0.finalizedBefore == 1 })   // after QuitCoordinator unmounted all
        #expect(h.log.lines.allSatisfy { Self.namesNoFile($0.text) })
        #expect(h.activity.stops == 1)
    }

    /// *Quit anyway*: the cache holds the only copy of what is not uploaded yet, so it stays, and the next launch
    /// neither deletes it at startup nor keeps the remote from mounting (rclone uploads it from there).
    @Test func quitAnywayWithUploadsPendingKeepsTheCacheForTheNextMount() async throws {
        let fs = FakeFileSystem()
        try Self.leave("work", in: fs, dirty: true, reportedPending: 2)
        let first = CompositionHarness(fs: fs, realJanitor: true)
        first.quit.set(.confirm(pendingFiles: 2, pendingBytes: 10))
        first.status("work", .unmounted(lastKnownPending: 2))   // SIGTERM with 2 still queued

        await first.composition.finalize()

        #expect(Self.hasCache("work", fs))
        let quitLine = try #require(first.log.lines.first?.text)
        #expect(quitLine.contains("kept") && quitLine.contains("2"))
        #expect(Self.namesNoFile(quitLine))

        // The next launch: every remote starts at unmounted(0), which knows nothing; the cache must still stay.
        let next = CompositionHarness(fs: fs, realJanitor: true)
        next.status("work", .unmounted(lastKnownPending: 0))
        await next.composition.start()

        #expect(Self.hasCache("work", fs))
        #expect(next.mounts.calls.contains(.mount("work")))
        let startLine = try #require(next.log.lines.first)
        #expect(startLine.text.contains("kept") && Self.namesNoFile(startLine.text))
    }

    /// `reclaimAll` never waits: a remote still draining at quit is skipped, and quit adds no sleep of its own.
    @Test func theQuitPathAddsNoWait() async throws {
        let fs = FakeFileSystem()
        try Self.leave("work", in: fs)
        try Self.leave("home", in: fs)
        let h = CompositionHarness(fs: fs, realJanitor: true)
        h.status("work", .draining(remaining: 3, reason: .user))
        h.status("home", .unmounted(lastKnownPending: 0))
        let done = Mutex(false)
        let composition = h.composition

        let quitting = Task {
            await composition.finalize()
            done.withLock { $0 = true }
        }
        await h.eventually("finalize returned without the clock moving") { done.withLock { $0 } }
        await quitting.value

        #expect(h.clock.sleepCalls.isEmpty)
        #expect(h.clock.sleeperCount == 0)
        #expect(Self.hasCache("work", fs))             // not unmounted: kept
        #expect(Self.hasNoCache("home", fs))
    }

    // MARK: - Startup

    @Test func startupGivesCleanLeftoversBackAfterTheOrphansAndBeforeAnyAutoMount() async throws {
        let fs = FakeFileSystem()
        try Self.leave("home", in: fs)                 // a clean leftover of an earlier session (or a crash)
        try Self.leave("work", in: fs, dirty: true)    // a crash left an upload owed
        let h = CompositionHarness(fs: fs, realJanitor: true)
        h.status("home", .unmounted(lastKnownPending: 0))
        h.status("work", .unmounted(lastKnownPending: 0))

        await h.composition.start()

        #expect(Self.hasNoCache("home", fs))
        #expect(Self.hasCache("work", fs))
        #expect(h.log.lines.count == 2)
        #expect(h.log.lines.allSatisfy { $0.mountCallsBefore == [.adoptOrCleanOrphans] })
        #expect(h.log.lines.allSatisfy { Self.namesNoFile($0.text) })
        #expect(h.mounts.calls.contains(.mount("work")))   // the refusal did not stop the auto-mount
        #expect(h.activity.starts == 1)
    }

    @Test func nothingIsLoggedWhenNothingWasCached() async {
        let h = CompositionHarness(realJanitor: true)
        h.status("work", .unmounted(lastKnownPending: 0))
        await h.composition.start()
        await h.composition.finalize()
        #expect(h.log.lines.isEmpty)
    }
}

/// The composition's log sink, with what the fakes had seen when each line was written (to check the order).
final class RecordingLog: Sendable {
    struct Line: Sendable {
        var text: String
        var mountCallsBefore: [FakeMountManager.Call]
        var finalizedBefore: Int
    }

    private let state = Mutex<(lines: [Line], mounts: FakeMountManager?, quit: FakeQuit?)>(([], nil, nil))

    var lines: [Line] { state.withLock { $0.lines } }

    func attach(mounts: FakeMountManager, quit: FakeQuit) {
        state.withLock { $0.mounts = mounts; $0.quit = quit }
    }

    func record(_ text: String) {
        state.withLock { s in
            s.lines.append(Line(text: text, mountCallsBefore: s.mounts?.calls ?? [], finalizedBefore: s.quit?.finalized ?? 0))
        }
    }
}
