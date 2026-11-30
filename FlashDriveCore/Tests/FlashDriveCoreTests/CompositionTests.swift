import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// `ActivityMonitorRunning` for the composition: records start/stop, and what the mount manager and the rclone
/// locator had seen at the moment `start()` ran, so the startup order can be checked across fakes.
final class RecordingActivity: ActivityMonitorRunning {
    let inner = FakeActivityMonitor()
    let mounts: FakeMountManager
    let locator: FakeRcloneLocator
    private let state = Mutex<(starts: Int, stops: Int, mountCallsAtStart: [FakeMountManager.Call]?, locatesAtStart: Int?)>(
        (0, 0, nil, nil))

    init(mounts: FakeMountManager, locator: FakeRcloneLocator) {
        self.mounts = mounts
        self.locator = locator
    }

    var starts: Int { state.withLock { $0.starts } }
    var stops: Int { state.withLock { $0.stops } }
    var mountCallsAtStart: [FakeMountManager.Call]? { state.withLock { $0.mountCallsAtStart } }
    var locatesAtStart: Int? { state.withLock { $0.locatesAtStart } }

    func start() async {
        let calls = mounts.calls, locates = locator.overrides.count
        state.withLock { s in
            s.starts += 1
            if s.mountCallsAtStart == nil { s.mountCallsAtStart = calls; s.locatesAtStart = locates }
        }
    }

    func stop() async { state.withLock { $0.stops += 1 } }
    func updates() -> AsyncStream<[RemoteID: RemoteActivity]> { inner.updates() }
    func uploadNow(_ id: RemoteID, item: Int) async throws { try await inner.uploadNow(id, item: item) }
    func postpone(_ id: RemoteID, item: Int) async throws { try await inner.postpone(id, item: item) }
    func refresh(_ id: RemoteID, recursive: Bool) async throws { try await inner.refresh(id, recursive: recursive) }
}

final class FakeQuit: QuitCoordinating {
    private let state = Mutex<(decision: QuitDecision, finalized: Int)>((.quitNow, 0))
    var finalized: Int { state.withLock { $0.finalized } }
    func set(_ decision: QuitDecision) { state.withLock { $0.decision = decision } }
    func evaluate() async -> QuitDecision { state.withLock { $0.decision } }
    func uploadThenQuit(timeout: Duration) -> AsyncStream<Int> {
        AsyncStream { $0.yield(2); $0.yield(0); $0.finish() }
    }
    func finalize() async { state.withLock { $0.finalized += 1 } }
}

final class FakeJanitor: CacheJanitoring {
    private let state = Mutex<(cleared: [RemoteID], error: (any Error)?)>(([], nil))
    var cleared: [RemoteID] { state.withLock { $0.cleared } }
    func fail(with error: (any Error)?) { state.withLock { $0.error = error } }
    func usage(_ id: RemoteID) async -> Int64 { 0 }
    func clear(_ id: RemoteID) async throws {
        try state.withLock { s in
            s.cleared.append(id)
            if let error = s.error { throw error }
        }
    }
}

/// A settings store whose `changes` really publish, like SettingsStore's.
final class PublishingSettingsStore: SettingsStoring {
    private let current: Mutex<FlashDriveSettings>
    private let sinks = Mutex<[AsyncStream<FlashDriveSettings>.Continuation]>([])
    init(_ settings: FlashDriveSettings) { current = Mutex(settings) }
    var value: FlashDriveSettings { current.withLock { $0 } }
    func load() async -> FlashDriveSettings { current.withLock { $0 } }
    func save(_ s: FlashDriveSettings) async throws {
        current.withLock { $0 = s }
        sinks.withLock { $0 }.forEach { $0.yield(s) }
    }
    var changes: AsyncStream<FlashDriveSettings> {
        let (stream, sink) = AsyncStream.makeStream(of: FlashDriveSettings.self)
        sinks.withLock { $0.append(sink) }
        return stream
    }
}

struct CompositionHarness {
    static let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
    static let mountRoot = home.appending(path: "FlashDrive", directoryHint: .isDirectory)
    static let work = RemoteRecord(id: "work", displayName: "Work", provider: .googleDrive, autoMount: true,
                                   createdAt: Date(timeIntervalSince1970: 0))
    static let home2 = RemoteRecord(id: "home", displayName: "Home", provider: .dropbox, autoMount: false,
                                    createdAt: Date(timeIntervalSince1970: 0))

    let mounts = FakeMountManager()
    let remotes: FakeRemoteStore
    let locator = FakeRcloneLocator()
    let detector: FakeFuseRuntimeDetector
    let probe = FakeMountProbe()
    let settings: PublishingSettingsStore
    let quit = FakeQuit()
    let janitor = FakeJanitor()
    let secrets = FakeSecretStore()
    let runner = FakeProcessRunner()
    let clock = FakeClock()
    let activity: RecordingActivity
    let fs: FakeFileSystem
    /// The real `CacheJanitor` on `fs`, `mounts` and `clock`, when asked for (R4 reclaim); else `janitor` is used.
    let reclaimer: CacheJanitor?
    let log: RecordingLog
    let keepAwake = RecordingKeepAwake()
    let composition: FlashDriveComposition

    init(records: [RemoteRecord] = [Self.work, Self.home2], fuse: FuseRuntimeReport = FakeFuseRuntimeDetector.fuseTOnly,
         settings initial: FlashDriveSettings = FlashDriveSettings(mountRoot: Self.mountRoot),
         fs: FakeFileSystem = FakeFileSystem(), realJanitor: Bool = false) {
        remotes = FakeRemoteStore(records: records)
        detector = FakeFuseRuntimeDetector(fuse)
        settings = PublishingSettingsStore(initial)
        activity = RecordingActivity(mounts: mounts, locator: locator)
        self.fs = fs
        let paths = AppPaths.standard(home: Self.home)
        reclaimer = realJanitor ? CacheJanitor(mounts: mounts, paths: paths, fs: fs, clock: clock) : nil
        let services = CompositionServices(
            home: Self.home, paths: paths, settings: settings, mounts: mounts,
            remotes: remotes, activity: activity, quit: quit, janitor: reclaimer ?? janitor, locator: locator,
            detector: detector,
            probe: probe, builder: MountCommandBuilder(home: Self.home, temporaryDirectory: URL(fileURLWithPath: "/tmp")),
            runner: runner, fs: fs, secrets: secrets, clock: clock, keepAwake: keepAwake)
        let recording = RecordingLog()
        recording.attach(mounts: mounts, quit: quit)
        log = recording
        composition = FlashDriveComposition(services: services, log: { recording.record($0) })
    }

    func status(_ id: RemoteID, _ phase: MountPhase, route: MountRoute? = .fuseTFSKit) {
        mounts.setStatus(MountStatus(remoteID: id, phase: phase,
                                     mountPoint: Self.mountRoot.appending(path: id, directoryHint: .isDirectory),
                                     route: route))
    }

    /// The first published state that passes `test`; nil (and an issue) if none comes within the yield budget.
    func state(sourceLocation: SourceLocation = #_sourceLocation, _ test: @escaping @Sendable (AppState) -> Bool) async -> AppState? {
        for _ in 0..<2_000 {
            if let now = await composition.current(), test(now) { return now }
            await Task.yield()
        }
        Issue.record("no matching state", sourceLocation: sourceLocation)
        return await composition.current()
    }

    func eventually(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ test: () -> Bool) async {
        for _ in 0..<2_000 {
            if test() { return }
            await Task.yield()
        }
        Issue.record("never: \(what)", sourceLocation: sourceLocation)
    }
}

@Suite("Composition")
struct CompositionTests {
    // MARK: - Startup

    @Test func startupCleansOrphansThenDetectsThenStartsActivityThenAutoMounts() async {
        let h = CompositionHarness()
        await h.composition.start()
        #expect(h.activity.starts == 1)
        // At the moment the activity monitor started: orphans were handled, the environment detected, nothing mounted.
        #expect(h.activity.mountCallsAtStart == [.adoptOrCleanOrphans])
        #expect(h.activity.locatesAtStart == 1)
        #expect(h.detector.callCount == 1)
        // Only the remote marked for auto-mount is mounted.
        #expect(h.mounts.calls.filter { if case .mount = $0 { true } else { false } } == [.mount("work")])
        #expect(h.mounts.calls.first == .adoptOrCleanOrphans)
    }

    @Test func startupBuildsTheChecklistFromTheDetectedEnvironment() async {
        let h = CompositionHarness(records: [])
        h.locator.setResult(.failure(.notFound(searched: [])))
        await h.composition.start()
        let state = await h.state { !$0.checklist.steps.isEmpty }
        #expect(state?.checklist.isComplete == false)
        #expect(state?.checklist.steps.first?.state == .todo)
        #expect(state?.menu.showChecklist == true)
        #expect(state?.environment.rclone == .failure(.notFound(searched: [])))
    }

    @Test func theRcloneOverrideFromSettingsIsUsedToLocate() async {
        var initial = FlashDriveSettings(mountRoot: CompositionHarness.mountRoot)
        initial.rclonePathOverride = URL(fileURLWithPath: "/opt/rclone")
        let h = CompositionHarness(settings: initial)
        await h.composition.start()
        #expect(h.locator.overrides == [URL(fileURLWithPath: "/opt/rclone")])
    }

    @Test func anFSKitRouteIsProbedOnceAtStartup() async {
        let h = CompositionHarness()
        await h.composition.start()
        #expect(h.probe.calls.count == 1)
        let state = await h.state { $0.environment.probe != nil }
        #expect(state?.environment.probe == .ok(fsTypeName: "fskit"))
        #expect(state?.environment.route == .fuseTFSKit)
    }

    @Test func noProbeWithoutAFuseRuntime() async {
        var initial = FlashDriveSettings(mountRoot: CompositionHarness.mountRoot)
        initial.allowNFSFallback = true
        let h = CompositionHarness(fuse: FakeFuseRuntimeDetector.none, settings: initial)
        await h.composition.start()
        #expect(h.probe.calls.isEmpty)
        let state = await h.state { $0.environment.route != nil }
        #expect(state?.environment.route == .nfsmount)
    }

    // MARK: - The merged stream

    @Test func mountUpdatesBecomeMenuRows() async {
        let h = CompositionHarness()
        let stream = h.composition.states()
        await h.composition.start()
        h.status("work", .mounted(.healthy))
        var seen: AppState?
        for await state in stream where state.menu.rows.first(where: { $0.id == "work" })?.chip == "Mounted" {
            seen = state
            break
        }
        #expect(seen?.menu.rows.map(\.id) == ["work", "home"])
        #expect(seen?.statuses["work"]?.phase == .mounted(.healthy))
    }

    @Test func activityUpdatesReachTheMenuWithTheCacheLimit() async {
        let h = CompositionHarness()
        await h.composition.start()
        h.status("work", .mounted(.healthy))
        h.activity.inner.publish(["work": RemoteActivity(cacheBytesUsed: 512 * 1024 * 1024)])
        let state = await h.state { $0.menu.cacheLine != nil }
        #expect(state?.menu.cacheLine == StatusText.cacheLine(used: 512 * 1024 * 1024, limit: .gib(2)))
    }

    @Test func settingsChangesArePublished() async {
        let h = CompositionHarness()
        await h.composition.start()
        var changed = await h.settings.load()
        changed.cacheMaxSize = .gib(4)
        try? await h.settings.save(changed)
        let state = await h.state { $0.settings.cacheMaxSize == .gib(4) }
        #expect(state?.settings.cacheMaxSize == .gib(4))
    }

    @Test func aBackoffCountdownIsRepublishedEverySecond() async {
        let h = CompositionHarness()
        await h.composition.start()
        let until = h.clock.now().addingTimeInterval(8)
        h.status("work", .backingOff(attempt: 1, until: until, last: .mountTimeout))
        let first = await h.state { $0.menu.rows.first?.chip == "Retrying in 8 s" }
        #expect(first != nil)
        #expect(await h.clock.waitForSleepers(1))
        h.clock.advance(by: .seconds(1))
        let later = await h.state { $0.menu.rows.first?.chip == "Retrying in 7 s" }
        #expect(later != nil)
    }

    // MARK: - Storage usage

    @Test func spaceUsageIsAskedOnlyForUnmountedRemotes() async {
        let h = CompositionHarness()
        let space = SpaceUsage(total: 100 * 1_073_741_824, used: 10 * 1_073_741_824)
        h.remotes.setSpace(space, for: "home")
        h.status("work", .mounted(.healthy))
        h.status("home", .unmounted(lastKnownPending: 0))
        await h.composition.start()
        await h.eventually("asked for home's space") { h.remotes.calls.contains(.spaceUsage("home")) }
        #expect(!h.remotes.calls.contains(.spaceUsage("work")))
        let state = await h.state { $0.unmountedSpace["home"] != nil }
        #expect(state?.menu.rows.first { $0.id == "home" }?.subtitle.hasSuffix(" · " + StatusText.usage(space, provider: .dropbox)!) == true)
    }

    @Test func spaceIsAskedAgainOnceARemoteIsUnmounted() async {
        let h = CompositionHarness()
        h.status("work", .mounted(.healthy))
        h.status("home", .mounted(.healthy))
        await h.composition.start()
        _ = await h.state { $0.statuses["home"] != nil }
        #expect(!h.remotes.calls.contains(.spaceUsage("home")))
        h.status("home", .unmounted(lastKnownPending: 0))
        await h.eventually("asked after the unmount") { h.remotes.calls.contains(.spaceUsage("home")) }
        #expect(!h.remotes.calls.contains(.spaceUsage("work")))
    }

    @Test func aMountedRemoteTakesItsSpaceFromActivityNotFromTheStore() async {
        let h = CompositionHarness()
        h.status("work", .mounted(.healthy))
        h.status("home", .mounted(.healthy))
        await h.composition.start()
        let space = SpaceUsage(total: 4 * 1_073_741_824, used: 1_073_741_824)
        let usage = StatusText.usage(space, provider: .googleDrive)!
        h.activity.inner.publish(["work": RemoteActivity(space: space)])
        let state = await h.state { $0.menu.rows.first?.subtitle.contains(usage) == true }
        #expect(state != nil)
        #expect(!h.remotes.calls.contains { if case .spaceUsage = $0 { true } else { false } })
    }

    // MARK: - Actions

    @Test(arguments: [
        (UIAction.mount("work"), FakeMountManager.Call.mount("work")),
        (.retry("work"), .mount("work")),
        (.eject("work"), .eject("work", waitForUploads: true, reason: .user)),
        (.ejectNow("work"), .eject("work", waitForUploads: false, reason: .user)),
        (.forceEject("work"), .forceEject("work")),
        (.remount("work"), .restart("work", .reconnect)),
    ])
    func mountActions(action: UIAction, expected: FakeMountManager.Call) async {
        let h = CompositionHarness()
        let effect = await h.composition.perform(action)
        #expect(effect == nil)
        #expect(h.mounts.calls.last == expected)
    }

    @Test func refreshUploadNowAndPostponeGoToTheActivityMonitor() async {
        let h = CompositionHarness()
        _ = await h.composition.perform(.refresh("work"))
        _ = await h.composition.perform(.uploadNow("work", 3))
        _ = await h.composition.perform(.postpone("work", 4))
        #expect(h.activity.inner.calls == [.refresh("work", recursive: false), .uploadNow("work", item: 3),
                                           .postpone("work", item: 4)])
    }

    @Test func confirmedClearCacheUsesTheJanitorAndExplainsARefusal() async {
        let h = CompositionHarness()
        #expect(await h.composition.confirmClearCache("work") == nil)
        h.janitor.fail(with: CacheJanitorError.pendingUploads(2))
        let effect = await h.composition.confirmClearCache("work")
        #expect(h.janitor.cleared == ["work", "work"])
        guard case .notice(let text) = effect else {
            Issue.record("expected a notice, got \(String(describing: effect))")
            return
        }
        #expect(text.contains("2 files"))
    }

    @Test func useBuiltInNFSAsksForConsentFirstAndSavesOnlyOnConfirm() async {
        let h = CompositionHarness(fuse: FakeFuseRuntimeDetector.none)
        await h.composition.start()
        let effect = await h.composition.perform(.useBuiltInNFS)
        #expect(effect == .askNFSConsent)
        #expect(h.settings.value.allowNFSFallback == false)
        #expect(!h.mounts.calls.contains(.recheckBlocked))

        await h.composition.confirmBuiltInNFS()
        #expect(h.settings.value.allowNFSFallback == true)
        #expect(h.mounts.calls.last == .recheckBlocked)
        #expect(h.detector.callCount == 2)
        let state = await h.state { $0.environment.route == .nfsmount }
        #expect(state != nil)
    }

    @Test func useFuseTNFSSavesThenRechecks() async {
        let h = CompositionHarness()
        await h.composition.start()
        #expect(await h.composition.perform(.useFuseTNFS) == nil)
        #expect(h.settings.value.useFuseTNFSBackend == true)
        #expect(h.mounts.calls.last == .recheckBlocked)
        #expect(h.detector.callCount == 2)
    }

    @Test func preferRuntimeSavesThenRechecks() async {
        let h = CompositionHarness()
        await h.composition.start()
        #expect(await h.composition.perform(.preferRuntime(.macFUSE)) == nil)
        #expect(h.settings.value.preferredRuntime == .macFUSE)
        #expect(h.mounts.calls.last == .recheckBlocked)
    }

    @Test func probeAgainProbesAgain() async {
        let h = CompositionHarness()
        await h.composition.start()
        #expect(h.probe.calls.count == 1)
        _ = await h.composition.perform(.probeAgain)
        #expect(h.probe.calls.count == 2)
    }

    @Test func aChangedEnvironmentRechecksBlockedRemotes() async {
        let h = CompositionHarness()
        await h.composition.start()
        #expect(!h.mounts.calls.contains(.recheckBlocked))
        h.detector.setReport(FakeFuseRuntimeDetector.none)
        await h.composition.recheckEnvironment()
        #expect(h.mounts.calls.last == .recheckBlocked)
    }

    @Test func signInAgainReconnectsThenRestartsTheMount() async throws {
        let h = CompositionHarness()
        h.status("work", .mounted(.authExpired))
        #expect(await h.composition.perform(.signInAgain("work")) == .showSignInAgain("work"))
        h.remotes.setReconnectScript([.starting, .waitingForBrowser, .finished(CompositionHarness.work)])
        var seen: [AuthProgress] = []
        for try await step in h.composition.signInAgain("work") { seen.append(step) }
        #expect(seen.last == .finished(CompositionHarness.work))
        #expect(h.remotes.calls.contains(.reconnect("work")))
        #expect(h.mounts.calls.last == .restart("work", .reconnect))
    }

    @Test func signInAgainMountsARemoteThatHadFailed() async throws {
        let h = CompositionHarness()
        h.status("work", .failed(.authExpired))
        h.remotes.setReconnectScript([.starting, .finished(CompositionHarness.work)])
        for try await _ in h.composition.signInAgain("work") {}
        #expect(h.mounts.calls.last == .mount("work"))
    }

    @Test func aFailedSignInAgainDoesNotRestart() async {
        let h = CompositionHarness()
        h.remotes.setAuthError(RemoteStoreError.browserTimedOut)
        do {
            for try await _ in h.composition.signInAgain("work") {}
            Issue.record("expected a throw")
        } catch {
            #expect(error as? RemoteStoreError == .browserTimedOut)
        }
        #expect(!h.mounts.calls.contains(.restart("work", .reconnect)))
    }

    @Test func addingARemoteCreatesTheConfigPasswordAndListsAgain() async throws {
        let h = CompositionHarness(records: [])
        await h.composition.start()
        let added = RemoteRecord(id: "new", displayName: "New", provider: .local, autoMount: false,
                                 createdAt: Date(timeIntervalSince1970: 0), rootPath: "/tmp/new")
        h.remotes.setAddScript([.starting, .saving, .finished(added)])
        var last: AuthProgress?
        for try await step in h.composition.addRemote(.local(displayName: "New", path: URL(fileURLWithPath: "/tmp/new"))) {
            last = step
        }
        #expect(last == .finished(added))
        #expect(try ConfigPasswordProvider(store: h.secrets).password() != nil)
        let state = await h.state { $0.remotes.map(\.id) == ["new"] }
        #expect(state?.remotes.first == added)
    }

    @Test func uiOnlyActionsComeBackAsEffects() async {
        let h = CompositionHarness()
        let url = URL(fileURLWithPath: "/Users/tester/FlashDrive/Work")
        #expect(await h.composition.perform(.openInFinder(url)) == .open(url))
        #expect(await h.composition.perform(.openURL(URL(string: "https://rclone.org/downloads/")!))
            == .open(URL(string: "https://rclone.org/downloads/")!))
        #expect(await h.composition.perform(.copyText("x")) == .copy("x"))
        #expect(await h.composition.perform(.openChecklist) == .showChecklist)
        #expect(await h.composition.perform(.addRemote(.dropbox)) == .showAddStorage(.dropbox))
        #expect(await h.composition.perform(.openSystemSettingsExtensions) == .openSystemSettingsExtensions)
        #expect(await h.composition.perform(.chooseRclone) == .chooseRclone)
        let rclone = URL(fileURLWithPath: "/Users/tester/Downloads/rclone")
        #expect(await h.composition.perform(.runQuarantineFix(rclone)) == .askQuarantineFix(rclone))
    }

    @Test func showLogOpensTheLogUnderTheInjectedHome() async {
        let h = CompositionHarness()
        let standard = AppPaths.standard(home: URL.homeDirectory).logFile(for: "work")
        let effect = await h.composition.perform(.showLog(standard))
        #expect(effect == .open(AppPaths.standard(home: CompositionHarness.home).logFile(for: "work")))
    }

    @Test func theQuarantineFixRunsXattrOnlyWhenConfirmed() async {
        let h = CompositionHarness()
        let rclone = URL(fileURLWithPath: "/Users/tester/Downloads/rclone")
        h.runner.on(argsPrefix: ["-d", "com.apple.quarantine"], respond: .result(ProcessResult(exitCode: 0)))
        _ = await h.composition.perform(.runQuarantineFix(rclone))
        #expect(h.runner.recorded.isEmpty)
        await h.composition.runQuarantineFix(rclone)
        #expect(h.runner.recorded.map(\.executable) == [URL(fileURLWithPath: "/usr/bin/xattr")])
        #expect(h.runner.recorded.first?.arguments == ["-d", "com.apple.quarantine", rclone.path])
    }

    @Test func choosingRcloneSavesTheOverrideAndRechecks() async {
        let h = CompositionHarness()
        await h.composition.start()
        let rclone = URL(fileURLWithPath: "/Users/tester/bin/rclone")
        await h.composition.setRcloneOverride(rclone)
        #expect(h.settings.value.rclonePathOverride == rclone)
        #expect(h.locator.overrides.last == rclone)
        #expect(h.mounts.calls.last == .recheckBlocked)
    }

    @Test func savingChangedSettingsRestartsMountedRemotes() async throws {
        let h = CompositionHarness()
        h.status("work", .mounted(.healthy))
        h.status("home", .unmounted(lastKnownPending: 0))
        await h.composition.start()
        var changed = h.settings.value
        changed.cacheMaxSize = .gib(8)
        try await h.composition.saveSettings(changed)
        #expect(h.settings.value.cacheMaxSize == .gib(8))
        #expect(h.mounts.calls.contains(.restart("work", .settingsChanged)))
        #expect(!h.mounts.calls.contains(.restart("home", .settingsChanged)))
    }

    @Test func savingTheSameSettingsRestartsNothing() async throws {
        let h = CompositionHarness()
        h.status("work", .mounted(.healthy))
        await h.composition.start()
        try await h.composition.saveSettings(h.settings.value)
        #expect(!h.mounts.calls.contains { if case .restart = $0 { true } else { false } })
    }

    @Test func systemEventsGoToTheMountManager() async {
        let h = CompositionHarness()
        await h.composition.handle(.didWake)
        #expect(h.mounts.calls == [.handle(.didWake)])
    }

    // MARK: - Quit

    @Test func quitDelegatesAndFinalizeStopsTheActivityMonitorFirst() async {
        let h = CompositionHarness()
        await h.composition.start()
        h.quit.set(.confirm(pendingFiles: 2, pendingBytes: 10))
        #expect(await h.composition.evaluate() == .confirm(pendingFiles: 2, pendingBytes: 10))
        var counts: [Int] = []
        for await n in h.composition.uploadThenQuit(timeout: .seconds(1)) { counts.append(n) }
        #expect(counts == [2, 0])
        await h.composition.finalize()
        #expect(h.activity.stops == 1)
        #expect(h.quit.finalized == 1)
    }

    // MARK: - Home

    @Test func theDefaultMountRootFollowsAnInjectedHome() async {
        let other = URL(fileURLWithPath: "/private/tmp/scratch/home", isDirectory: true)
        let store = HomeScopedSettingsStore(inner: FakeSettingsStore(.default), home: other)
        let loaded = await store.load()
        #expect(loaded.mountRoot == other.appending(path: "FlashDrive", directoryHint: .isDirectory))
    }

    @Test func anExplicitMountRootIsKept() async {
        let other = URL(fileURLWithPath: "/private/tmp/scratch/home", isDirectory: true)
        let chosen = URL(fileURLWithPath: "/Volumes/Data/Drives", isDirectory: true)
        let store = HomeScopedSettingsStore(inner: FakeSettingsStore(FlashDriveSettings(mountRoot: chosen)), home: other)
        #expect(await store.load().mountRoot == chosen)
    }

    @Test func theRemoteStoreSideFindsRcloneThroughTheSettingsOverride() async {
        let inner = FakeRcloneLocator()
        var chosen = FlashDriveSettings.default
        chosen.rclonePathOverride = URL(fileURLWithPath: "/opt/rclone")
        let locator = SettingsAwareLocator(inner: inner, settings: FakeSettingsStore(chosen))
        _ = await locator.locate(override: nil)
        _ = await locator.locate(override: URL(fileURLWithPath: "/explicit/rclone"))
        #expect(inner.overrides == [URL(fileURLWithPath: "/opt/rclone"), URL(fileURLWithPath: "/explicit/rclone")])
    }

    @Test func theLiveServicesKeepEveryPathUnderTheInjectedHome() {
        let home = URL(fileURLWithPath: "/private/tmp/scratch/home", isDirectory: true)
        let services = CompositionServices.live(CompositionBasics(
            home: home, runner: FakeProcessRunner(), fs: FakeFileSystem(), clock: FakeClock(), secrets: FakeSecretStore(),
            helperExecutable: URL(fileURLWithPath: "/Applications/FlashDrive.app/Contents/MacOS/FlashDrive")))
        #expect(services.paths == AppPaths.standard(home: home))
        #expect(services.home == home)
    }
}

@Suite("FileSecretStore")
struct FileSecretStoreTests {
    @Test func writesReadsAndDeletesWithOwnerOnlyPermissions() throws {
        let fs = FakeFileSystem()
        let store = FileSecretStore(directory: URL(fileURLWithPath: "/h/secrets", isDirectory: true), fs: fs)
        #expect(try store.read(service: "s", account: "a") == nil)
        try store.write(Data("pw".utf8), service: "s", account: "a")
        #expect(try store.read(service: "s", account: "a") == Data("pw".utf8))
        let file = try #require(fs.allPaths.first {
            $0.hasPrefix("/h/secrets/") && fs.node(URL(fileURLWithPath: $0))?.isDirectory == false
        })
        #expect(fs.node(URL(fileURLWithPath: file))?.posixPermissions == 0o600)
        try store.delete(service: "s", account: "a")
        #expect(try store.read(service: "s", account: "a") == nil)
    }

    @Test func itsDescriptionNeverShowsASecret() throws {
        let store = FileSecretStore(directory: URL(fileURLWithPath: "/h/secrets", isDirectory: true), fs: FakeFileSystem())
        #expect(!String(describing: store).contains("pw"))
    }
}
