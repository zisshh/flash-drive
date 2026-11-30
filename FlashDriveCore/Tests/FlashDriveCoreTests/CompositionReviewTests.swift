import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

// Review of the app wiring (slice/review1): each test here first failed against the S9b composition and shows one
// defect that could leave a mount behind, run rclone needlessly, or show the owner something untrue.

/// A one-shot gate: `wait()` suspends until `open()`; `entered` counts the callers that reached it.
final class ReviewGate: Sendable {
    private let state = Mutex<(open: Bool, entered: Int, waiters: [CheckedContinuation<Void, Never>])>((false, 0, []))

    var entered: Int { state.withLock { $0.entered } }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { s -> Bool in
                s.entered += 1
                if s.open { return true }
                s.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.open = true
            let all = s.waiters
            s.waiters = []
            return all
        }
        waiters.forEach { $0.resume() }
    }
}

/// `MountProbing` that holds every probe at a gate, like a real FSKit probe that takes its time.
final class GatedProbe: MountProbing {
    let inner = FakeMountProbe()
    let gate = ReviewGate()

    func probe(runtime: FuseRuntime, rclone: RcloneInstall, scratch: URL) async -> ProbeResult {
        await gate.wait()
        return await inner.probe(runtime: runtime, rclone: rclone, scratch: scratch)
    }
}

/// `QuitCoordinating` whose `finalize` runs a scripted body (e.g. the mounts going `unmounted`).
final class ScriptedQuit: QuitCoordinating {
    private let body: @Sendable () async -> Void
    private let count = Mutex(0)

    init(_ body: @escaping @Sendable () async -> Void = {}) { self.body = body }

    var finalized: Int { count.withLock { $0 } }
    func evaluate() async -> QuitDecision { .quitNow }
    func uploadThenQuit(timeout: Duration) -> AsyncStream<Int> { AsyncStream { $0.finish() } }
    func finalize() async {
        await body()
        count.withLock { $0 += 1 }
    }
}

/// A settings store whose `save` always fails (a full disk, a read-only folder).
final class UnsavableSettingsStore: SettingsStoring {
    let value: FlashDriveSettings
    init(_ value: FlashDriveSettings) { self.value = value }
    func load() async -> FlashDriveSettings { value }
    func save(_ s: FlashDriveSettings) async throws { throw CocoaError(.fileWriteOutOfSpace) }
    var changes: AsyncStream<FlashDriveSettings> { AsyncStream { _ in } }
}

/// `MountManaging` over `FakeMountManager` whose orphan cleanup waits at a gate, like a real one stopping an old
/// rclone (up to 15 s). It records whether each `mount` came while the cleanup was still running.
final class OrphanGatedMounts: MountManaging {
    let inner: FakeMountManager
    let gate = ReviewGate()
    private let state = Mutex<(cleaning: Bool, mountsDuringCleanup: [RemoteID])>((false, []))

    init(_ inner: FakeMountManager) { self.inner = inner }

    var mountsDuringCleanup: [RemoteID] { state.withLock { $0.mountsDuringCleanup } }
    var updates: AsyncStream<[RemoteID: MountStatus]> { inner.updates }
    func statuses() async -> [RemoteID: MountStatus] { await inner.statuses() }
    func mount(_ id: RemoteID) async {
        state.withLock { s in if s.cleaning { s.mountsDuringCleanup.append(id) } }
        await inner.mount(id)
    }
    func eject(_ id: RemoteID, waitForUploads: Bool, reason: UnmountReason) async {
        await inner.eject(id, waitForUploads: waitForUploads, reason: reason)
    }
    func forceEject(_ id: RemoteID) async { await inner.forceEject(id) }
    func unmountAll(reason: UnmountReason) async { await inner.unmountAll(reason: reason) }
    func restart(_ id: RemoteID, reason: UnmountReason) async { await inner.restart(id, reason: reason) }
    func recheckBlocked() async { await inner.recheckBlocked() }
    func rcClient(for id: RemoteID) async -> (any RcClienting)? { await inner.rcClient(for: id) }
    func report(_ id: RemoteID, health: MountHealth) async { await inner.report(id, health: health) }
    func handle(_ event: SystemEvent) async { await inner.handle(event) }
    func adoptOrCleanOrphans() async {
        state.withLock { $0.cleaning = true }
        await gate.wait()
        await inner.adoptOrCleanOrphans()
        state.withLock { $0.cleaning = false }
    }
}

/// The composition over fakes, like `CompositionHarness`, but with the probe, quit and settings injectable.
struct ReviewRig {
    let mounts: FakeMountManager
    let managing: any MountManaging
    let remotes = FakeRemoteStore(records: [CompositionHarness.work, CompositionHarness.home2])
    let locator = FakeRcloneLocator()
    let detector = FakeFuseRuntimeDetector(FakeFuseRuntimeDetector.fuseTOnly)
    let runner = FakeProcessRunner()
    let log = RecordingDiagnosticLog()
    let composition: FlashDriveComposition

    init(mounts: FakeMountManager = FakeMountManager(), managing: (any MountManaging)? = nil,
         probe: any MountProbing = FakeMountProbe(), quit: any QuitCoordinating = FakeQuit(),
         settings: (any SettingsStoring)? = nil, store: (any RemoteStoring)? = nil,
         fs: any FileSystemProbing = FakeFileSystem()) {
        self.mounts = mounts
        self.managing = managing ?? mounts
        let home = CompositionHarness.home
        let services = CompositionServices(
            home: home, paths: AppPaths.standard(home: home),
            settings: settings ?? PublishingSettingsStore(FlashDriveSettings(mountRoot: CompositionHarness.mountRoot)),
            mounts: self.managing, remotes: store ?? remotes,
            activity: RecordingActivity(mounts: mounts, locator: locator),
            quit: quit, janitor: FakeJanitor(), locator: locator, detector: detector, probe: probe,
            builder: MountCommandBuilder(home: home, temporaryDirectory: URL(fileURLWithPath: "/tmp")),
            runner: runner, fs: fs, secrets: FakeSecretStore(), clock: FakeClock(), log: log)
        composition = FlashDriveComposition(services: services)
    }

    static func status(_ id: RemoteID, _ phase: MountPhase, route: MountRoute? = .fuseTFSKit) -> MountStatus {
        MountStatus(remoteID: id, phase: phase,
                    mountPoint: CompositionHarness.mountRoot.appending(path: id, directoryHint: .isDirectory),
                    route: route)
    }

    func state(sourceLocation: SourceLocation = #_sourceLocation,
               _ test: @escaping @Sendable (AppState) -> Bool) async -> AppState? {
        for _ in 0..<2_000 {
            if let now = await composition.current(), test(now) { return now }
            await Task.yield()
        }
        Issue.record("no matching state", sourceLocation: sourceLocation)
        return await composition.current()
    }

    static func settle(_ rounds: Int = 500) async {
        for _ in 0..<rounds { await Task.yield() }
    }

    var mountCalls: [FakeMountManager.Call] {
        mounts.calls.filter { if case .mount = $0 { true } else { false } }
    }
}

@Suite("Composition review")
struct CompositionReviewTests {
    // MARK: - Quitting while the startup sequence still runs

    /// A quit right after launch (login item, logout) used to finalize while `start()` was still probing; `start()`
    /// then went on to auto-mount, so an rclone was launched after the final unmount and outlived the app.
    @Test func aQuitDuringStartupWaitsForItAndNeverMountsAfterwards() async {
        let probe = GatedProbe()
        let quit = ScriptedQuit()
        let rig = ReviewRig(probe: probe, quit: quit)
        let starting = Task { await rig.composition.start() }
        for _ in 0..<2_000 where probe.gate.entered == 0 { await Task.yield() }
        #expect(probe.gate.entered == 1)
        let quitting = Task { await rig.composition.finalize() }
        await ReviewRig.settle()
        #expect(quit.finalized == 0, "the final unmount ran while the startup probe was still mounting")
        probe.gate.open()
        await starting.value
        await quitting.value
        #expect(quit.finalized == 1)
        #expect(rig.mountCalls.isEmpty, "auto-mount ran after the quit: \(rig.mountCalls)")
    }

    @Test func noMountActionRunsOnceTheQuitHasStarted() async {
        let rig = ReviewRig()
        await rig.composition.start()
        let before = rig.mountCalls.count
        await rig.composition.finalize()
        _ = await rig.composition.perform(.mount("home"))
        _ = await rig.composition.perform(.retry("home"))
        #expect(rig.mountCalls.count == before)
    }

    /// F15: an orphan rclone from a crash is still being stopped when the startup's cleanup runs. A mount requested
    /// meanwhile (any caller of `perform`) used to launch a second rclone on the same mount point and VFS cache.
    @Test func aMountRequestedDuringTheOrphanCleanupWaitsForIt() async {
        let fake = FakeMountManager()
        let gated = OrphanGatedMounts(fake)
        let rig = ReviewRig(mounts: fake, managing: gated)
        let starting = Task { await rig.composition.start() }
        for _ in 0..<2_000 where gated.gate.entered == 0 { await Task.yield() }
        let clicking = Task { await rig.composition.perform(.mount("home")) }
        await ReviewRig.settle()
        gated.gate.open()
        await starting.value
        _ = await clicking.value
        #expect(gated.mountsDuringCleanup.isEmpty, "mounted while orphans were still being stopped")
        #expect(rig.mountCalls.contains(.mount("home")))
    }

    /// The final unmount turns every remote `unmounted`, and each of those used to start an `rclone about`, i.e. a
    /// fresh rclone per remote launched while the app was exiting.
    @Test func remotesUnmountedByTheQuitAskForNoStorageUsage() async {
        let mounts = FakeMountManager()
        mounts.setStatus(ReviewRig.status("work", .mounted(.healthy)))
        mounts.setStatus(ReviewRig.status("home", .mounted(.healthy)))
        let quit = ScriptedQuit { [mounts] in
            mounts.setStatus(ReviewRig.status("work", .unmounted(lastKnownPending: 0)))
            mounts.setStatus(ReviewRig.status("home", .unmounted(lastKnownPending: 0)))
            await ReviewRig.settle()
        }
        let rig = ReviewRig(mounts: mounts, quit: quit)
        await rig.composition.start()
        _ = await rig.state { $0.statuses["home"]?.phase == .mounted(.healthy) }
        await rig.composition.finalize()
        await ReviewRig.settle()
        let asked = rig.remotes.calls.filter { if case .spaceUsage = $0 { true } else { false } }
        #expect(asked.isEmpty, "rclone about started during the quit: \(asked)")
    }

    // MARK: - rclone missing at launch

    /// RemoteStore.list() needs rclone. When rclone was missing (or quarantined) at launch, the remotes were never
    /// listed again: the menu stayed empty and the checklist asked to add storage that already exists, even after the
    /// checklist's own fix made rclone usable.
    @Test func remotesThatCouldNotBeListedAtLaunchAppearOnceRcloneWorks() async {
        let rig = ReviewRig()
        rig.locator.setResult(.failure(.notFound(searched: [])))
        rig.remotes.setOperationError(RemoteStoreError.rcloneFailed(exitCode: -1, summary: "rclone not found"))
        await rig.composition.start()
        #expect(await rig.composition.current()?.remotes.isEmpty == true)
        #expect(rig.mountCalls.isEmpty)

        rig.locator.setResult(.success(FakeRcloneLocator.official))
        rig.remotes.setOperationError(nil)
        await rig.composition.recheckEnvironment()
        let state = await rig.state { $0.remotes.count == 2 }
        #expect(state?.menu.rows.map(\.id) == ["work", "home"])
        #expect(rig.mountCalls == [.mount("work")], "the deferred auto-mount of `work` never ran")
    }

    // MARK: - Labels

    /// Route (a) is chosen per launch; a row with no rclone running is on no route, so it must not say experimental
    /// (e.g. after the owner turned the fallback off, or installed FUSE-T).
    @Test func aRowWithNoRcloneRunningIsNotLabelledExperimental() async {
        let rig = ReviewRig()
        await rig.composition.start()
        rig.mounts.setStatus(ReviewRig.status("work", .unmounted(lastKnownPending: 0), route: .nfsmount))
        rig.mounts.setStatus(ReviewRig.status("home", .mounted(.healthy), route: .nfsmount))
        let state = await rig.state { $0.statuses["home"]?.route == .nfsmount && $0.statuses["work"]?.route == .nfsmount }
        #expect(state?.menu.rows.first { $0.id == "work" }?.chip == "Not mounted")
        #expect(state?.menu.rows.first { $0.id == "home" }?.chip == "Mounted · experimental")
    }

    // MARK: - Settings that could not be saved

    /// `changeSetting` swallowed the save error and published the new value anyway, so the checklist and Settings
    /// showed a switch as on while the mount manager (which reads the store) kept the old value.
    @Test func aSettingThatCouldNotBeSavedIsNotShownAsSavedAndIsReported() async {
        let saved = FlashDriveSettings(mountRoot: CompositionHarness.mountRoot)
        let rig = ReviewRig(settings: UnsavableSettingsStore(saved))
        await rig.composition.start()
        let effect = await rig.composition.perform(.useFuseTNFS)
        guard case .notice = effect else {
            Issue.record("a failed save must be reported, got \(String(describing: effect))")
            return
        }
        #expect(await rig.composition.current()?.settings.useFuseTNFSBackend == false)
        #expect(await rig.composition.confirmBuiltInNFS() == .notice(FlashDriveComposition.settingsNotSaved))
        #expect(await rig.composition.setRcloneOverride(URL(fileURLWithPath: "/opt/rclone")) != nil)
        #expect(await rig.composition.current()?.settings.allowNFSFallback == false)
        #expect(await rig.composition.current()?.settings.rclonePathOverride == nil)
    }

    // MARK: - rclone runs per status read

    /// The live wiring: MountManager.statuses() lists the remotes, and RemoteStore.list() runs `rclone listremotes`
    /// (plus the password helper, i.e. a Keychain read) once per remote. The activity monitor reads the statuses on
    /// every tick (1–5 s) and the quit coordinator on every poll, so rclone ran every few seconds forever.
    @Test func readingTheStatusesDoesNotRunRcloneEveryTime() async throws {
        let home = CompositionHarness.home
        let paths = AppPaths.standard(home: home)
        let fs = FakeFileSystem()
        fs.addDirectory(paths.remotesDir)
        let index = RemoteIndex(file: paths.remotesIndex, fs: fs)
        try index.save([CompositionHarness.work])
        fs.addFile(paths.configFile(for: "work"))
        let runner = FakeProcessRunner()
        let listing = ProcessResult(exitCode: 0, stdout: Data("work: drive\nhome: dropbox\n".utf8))
        runner.on(argsPrefix: ["listremotes"], respond: .result(listing))
        let services = CompositionServices.live(CompositionBasics(
            home: home, runner: runner, fs: fs, clock: FakeClock(), secrets: FakeSecretStore(),
            helperExecutable: URL(fileURLWithPath: "/Applications/FlashDrive.app/Contents/MacOS/FlashDrive"),
            locator: FakeRcloneLocator(), detector: FakeFuseRuntimeDetector(FakeFuseRuntimeDetector.none)))
        let listings = { runner.recorded.filter { $0.arguments.first == "listremotes" }.count }

        for _ in 0..<5 { _ = await services.mounts.statuses() }   // what each activity tick does
        _ = await services.quit.evaluate()                        // what each quit poll does
        #expect(listings() == 1, "rclone listremotes ran \(listings()) times for unchanged remotes")

        // A remote added later (a new index entry and config file) is still picked up.
        try index.save([CompositionHarness.work, CompositionHarness.home2])
        fs.addFile(paths.configFile(for: "home"))
        #expect(await services.mounts.statuses()["home"] != nil)
        #expect(listings() == 3)   // one fresh listing: once per remote
        _ = await services.mounts.statuses()
        #expect(listings() == 3)
    }
}
