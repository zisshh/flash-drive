import Foundation
import os
import Synchronization

/// The composition root of FlashDrive (01-architecture.md §9 S9), kept in Core so it can be tested without the app.
/// It builds nothing itself beyond `CompositionServices.live`, runs the startup sequence, merges the mount, activity
/// and settings streams into `AppState`, and executes every `UIAction`. The app's `AppEnvironment` only observes
/// `states()` and performs the returned `UIEffect`s.
public actor FlashDriveComposition: QuitCoordinating {
    public nonisolated let services: CompositionServices
    private let broadcaster = StateBroadcaster()
    /// The app's log. Only ever given the remote and what happened, never a path or a file name.
    private let log: @Sendable (String) -> Void

    /// Validating writes a probe file into the mount folder, so it happens once per settings value (loaded, saved
    /// or edited elsewhere), never per published state.
    private var settings = FlashDriveSettings() {
        didSet { if settings != oldValue { settingsIssues = nil } }
    }
    private var settingsIssues: [SettingsIssue]?
    private var environment = EnvironmentSnapshot()
    private var remotes: [RemoteRecord] = []
    private var statuses: [RemoteID: MountStatus] = [:]
    private var activity: [RemoteID: RemoteActivity] = [:]
    private var unmountedSpace: [RemoteID: SpaceUsage] = [:]
    private var spaceAsked: Set<RemoteID> = []
    private var started = false
    /// The startup sequence, kept so a quit can wait for it (a probe mount or an orphan cleanup must not be cut off
    /// by the process exiting) and so actions that launch rclone wait until orphans are cleaned (F15).
    private var startup: Task<Void, Never>?
    private var startupFinished = false
    /// Whether `RemoteStore.list()` has ever succeeded. It needs rclone, so a launch without a usable rclone lists
    /// nothing; the list (and the auto-mount) is retried once the environment is re-checked.
    private var remotesListed = false
    /// Set by `finalize()`: from then on nothing launches rclone (no mount, retry, remount, auto-mount, re-check or
    /// `rclone about`), so no process can start after the final unmount and outlive the app.
    private var finalizing = false
    private var spaceTasks: [RemoteID: Task<Void, Never>] = [:]
    private var listeners: [Task<Void, Never>] = []
    private var ticker: Task<Void, Never>?

    public init(services: CompositionServices, log: @escaping @Sendable (String) -> Void = FlashDriveComposition.appLog) {
        self.services = services
        self.log = log
    }

    public init(basics: CompositionBasics) {
        self.init(services: .live(basics))
    }

    // MARK: - State

    /// A new stream per call; it starts with the latest state, if there is one.
    public nonisolated func states() -> AsyncStream<AppState> { broadcaster.subscribe() }

    public func current() -> AppState? { broadcaster.latest }

    // MARK: - Startup

    /// Cleans up orphan rclone processes, detects the environment (which builds the checklist), starts the activity
    /// monitor, then mounts the remotes marked for it. Safe to call more than once; later calls wait for the first.
    public func start() async {
        if startup == nil, !finalizing {
            startup = Task { await self.runStartup() }
        }
        await startup?.value
    }

    private func runStartup() async {
        started = true
        defer { startupFinished = true }
        await services.mounts.adoptOrCleanOrphans()
        await reclaimAll("at startup")   // clean leftovers of an earlier session or a crash, before any mount
        settings = await services.settings.load()
        let listed = try? await services.remotes.list()
        remotes = listed ?? []
        remotesListed = listed != nil
        statuses = await services.mounts.statuses()
        _ = await detect(forceProbe: false)
        listen()
        await services.activity.start()
        await autoMount()
    }

    /// Mounts the remotes marked for it (none once the quit has started), then asks the others for their usage.
    private func autoMount() async {
        for remote in remotes where remote.autoMount && !finalizing { await services.mounts.mount(remote.id) }
        statuses = await services.mounts.statuses()
        // A remote just asked to mount may still read `unmounted` here; it must not get an `rclone about`.
        askSpaceForUnmounted(skipping: Set(remotes.filter(\.autoMount).map(\.id)))
        publish()
    }

    /// Lists the remotes that startup could not list (no usable rclone then), and runs their deferred auto-mount.
    private func listRemotesIfNeverListed() async {
        guard startupFinished, !remotesListed, !finalizing,
              let listed = try? await services.remotes.list(), !remotesListed else { return }
        remotesListed = true
        remotes = listed
        statuses = await services.mounts.statuses()
        await autoMount()
    }

    /// `recheckBlocked()` relaunches blocked remotes, so it never runs once the quit has started.
    private func recheckBlocked() async {
        guard !finalizing else { return }
        await services.mounts.recheckBlocked()
    }

    private func listen() {
        let updates = keepingThePollAwake(services.mounts.updates), activityUpdates = services.activity.updates()
        let changes = services.settings.changes
        listeners = [
            Task { [weak self] in
                for await snapshot in updates { await self?.statusesChanged(snapshot) }
            },
            Task { [weak self] in
                for await snapshot in activityUpdates { await self?.activityChanged(snapshot) }
            },
            Task { [weak self] in
                for await value in changes { await self?.settingsChanged(value) }
            },
        ]
    }

    private func statusesChanged(_ snapshot: [RemoteID: MountStatus]) {
        statuses = snapshot
        askSpaceForUnmounted()
        publish()
    }

    private func activityChanged(_ snapshot: [RemoteID: RemoteActivity]) {
        activity = snapshot
        publish()
    }

    private func settingsChanged(_ value: FlashDriveSettings) {
        settings = value
        publish()
    }

    // MARK: - Environment

    /// Detects again; when the snapshot changed, blocked remotes re-check their prerequisites.
    public func recheckEnvironment() async {
        let changed = await detect(forceProbe: false)
        await listRemotesIfNeverListed()
        if changed { await recheckBlocked() }
    }

    /// Locates rclone, detects the FUSE runtime, resolves the route and, for an FSKit route, runs the probe (once,
    /// or again when `forceProbe`). Returns whether the snapshot changed.
    private func detect(forceProbe: Bool) async -> Bool {
        let current = settings
        let rclone = await services.locator.locate(override: current.rclonePathOverride)
        let fuse = await services.detector.detect()
        let route = services.builder.route(for: fuse, settings: current)
        var probe: ProbeResult?
        if route == .fuseTFSKit || route == .macFUSEFSKit, case .success(let install) = rclone,
           let runtime = fuse.preferred(current.preferredRuntime) {
            let reuse = !forceProbe && environment.route == route && environment.probe != nil
            probe = reuse ? environment.probe : await runProbe(runtime: runtime, rclone: install)
        }
        let snapshot = EnvironmentSnapshot(rclone: rclone, fuse: fuse, probe: probe, route: route)
        let changed = snapshot != environment
        environment = snapshot
        publish()
        return changed
    }

    private func runProbe(runtime: FuseRuntime, rclone: RcloneInstall) async -> ProbeResult {
        let scratch = services.paths.appSupport.appending(path: "probe-\(UUID().uuidString.prefix(8))",
                                                          directoryHint: .isDirectory)
        try? services.fs.createDirectory(scratch)
        let result = await services.probe.probe(runtime: runtime, rclone: rclone, scratch: scratch)
        try? services.fs.removeItem(scratch)
        return result
    }

    // MARK: - Actions

    /// Runs `action`. Returns what the app still has to do, or nil when nothing is left.
    public func perform(_ action: UIAction) async -> UIEffect? {
        if let effect = Self.routed(action) { return effect }
        if await runMountAction(action) { return nil }
        return await runOtherAction(action)
    }

    /// Mount, eject and remount. Returns false for any other action.
    /// An action that launches rclone waits for the startup sequence (orphans first, F15) and does nothing once the
    /// quit has started.
    private func runMountAction(_ action: UIAction) async -> Bool {
        let mounts = services.mounts
        switch action {
        case .mount(let id), .retry(let id):
            if await mayLaunch() {
                await stopSpaceQuery(id)
                await mounts.mount(id)
            }
        case .eject(let id): await ejectThenReclaim(id)
        case .ejectNow(let id): await mounts.eject(id, waitForUploads: false, reason: .user)
        case .forceEject(let id): await mounts.forceEject(id)
        case .remount(let id):
            if await mayLaunch() { await mounts.restart(id, reason: .reconnect) }
        default: return false
        }
        return true
    }

    /// §3.3: one rclone per remote. An `rclone about` still running for `id` is cancelled (which kills it) and
    /// awaited before the mount starts. `spaceAsked` keeps it from being asked again while `id` stays unmounted.
    private func stopSpaceQuery(_ id: RemoteID) async {
        guard let running = spaceTasks.removeValue(forKey: id) else { return }
        running.cancel()
        await running.value
    }

    private func mayLaunch() async -> Bool {
        if let startup { await startup.value }
        return !finalizing
    }

    private func runOtherAction(_ action: UIAction) async -> UIEffect? {
        switch action {
        case .refresh(let id):
            do { try await services.activity.refresh(id, recursive: false) } catch {
                return .notice("FlashDrive couldn't refresh \(name(of: id)). Try again in a moment.")
            }
        case .uploadNow(let id, let item):
            do { try await services.activity.uploadNow(id, item: item) } catch {
                return .notice("FlashDrive couldn't start that upload. Try again in a moment.")
            }
        case .postpone(let id, let item):
            do { try await services.activity.postpone(id, item: item) } catch {
                return .notice("FlashDrive couldn't postpone that upload. Try again in a moment.")
            }
        case .clearCache(let id): return askToClearCache(id)
        case .showLog(let url): return .open(underHome(url))
        case .probeAgain:
            let changed = await detect(forceProbe: true)
            await listRemotesIfNeverListed()
            if changed { await recheckBlocked() }
        case .useFuseTNFS: return await changeSetting { $0.useFuseTNFSBackend = true }
        case .preferRuntime(let kind): return await changeSetting { $0.preferredRuntime = kind }
        default: break
        }
        return nil
    }

    /// *Clear cache…* only asks (F16): clearing ejects the drive and mounts it again, which interrupts a file open
    /// from it. The question carries the remote's name and the space it frees, the menu's on-disk figure. While
    /// uploads are pending the janitor would refuse, so the refusal comes at once instead of a question. Once the
    /// quit has started, nothing.
    private func askToClearCache(_ id: RemoteID) -> UIEffect? {
        guard !finalizing else { return nil }
        let now = activity[id]
        let pending = max((now?.uploadsQueued ?? 0) + (now?.uploadsInProgress ?? 0), now?.queue.count ?? 0)
        guard pending == 0 else { return .notice(clearCacheMessage(CacheJanitorError.pendingUploads(pending), id: id)) }
        return .askClearCache(ClearCachePresenter.question(id: id, name: name(of: id), bytes: now?.cacheBytesUsed))
    }

    /// The clear-cache window's *Clear cache*: the janitor clears (eject, delete, mount again; §4.3). A refusal comes
    /// back as a notice. Once the quit has started, nothing: a clear would mount again.
    public func confirmClearCache(_ id: RemoteID) async -> UIEffect? {
        guard !finalizing else { return nil }
        do { try await services.janitor.clear(id) } catch { return .notice(clearCacheMessage(error, id: id)) }
        return nil
    }

    /// The consent sheet's *Use without installing*: route (a) becomes allowed, then blocked remotes re-check.
    /// Returns a notice when the setting could not be saved.
    @discardableResult
    public func confirmBuiltInNFS() async -> UIEffect? {
        await changeSetting { $0.allowNFSFallback = true }
    }

    /// *Choose rclone…* (nil = find it automatically again), then a re-check. Returns a notice when the choice could
    /// not be saved.
    @discardableResult
    public func setRcloneOverride(_ url: URL?) async -> UIEffect? {
        await changeSetting { $0.rclonePathOverride = url }
    }

    /// The Settings window's *Save*. A real change restarts every mounted remote (draining first) so it takes effect,
    /// and re-checks the environment.
    public func saveSettings(_ new: FlashDriveSettings) async throws {
        let old = await services.settings.load()
        try await services.settings.save(new)
        settings = new
        publish()
        guard old != new, !finalizing else { return }
        for (id, status) in await services.mounts.statuses() {
            if case .mounted = status.phase { await services.mounts.restart(id, reason: .settingsChanged) }
        }
        _ = await detect(forceProbe: false)
        await listRemotesIfNeverListed()
        await recheckBlocked()
    }

    /// Saves one change, detects again, then lets blocked remotes re-check (§9 S9: the fallback switches). A save
    /// that fails changes nothing, here or on screen, and comes back as a notice.
    private func changeSetting(_ change: (inout FlashDriveSettings) -> Void) async -> UIEffect? {
        var new = await services.settings.load()
        change(&new)
        do {
            try await services.settings.save(new)
        } catch {
            return .notice(Self.settingsNotSaved)
        }
        settings = new
        _ = await detect(forceProbe: false)
        await listRemotesIfNeverListed()
        await recheckBlocked()
        return nil
    }

    /// Sleep, wake and network changes. Once the quit has started they are dropped: a wake must not remount.
    public func handle(_ event: SystemEvent) async {
        guard !finalizing else { return }
        await services.mounts.handle(event)
    }

    // MARK: - Add storage and sign in again

    /// `RemoteStore.reconnect`, then the mount picks up the new token: a mounted remote restarts, any other mounts.
    public nonisolated func signInAgain(_ id: RemoteID) -> AsyncThrowingStream<AuthProgress, any Error> {
        let services = services
        let (stream, sink) = AsyncThrowingStream.makeStream(of: AuthProgress.self)
        let task = Task { [weak self] in
            do {
                for try await step in services.remotes.reconnect(id) {
                    if case .finished = step { await self?.relaunchAfterSignIn(id) }
                    sink.yield(step)
                }
                sink.finish()
            } catch {
                sink.finish(throwing: error)
            }
        }
        sink.onTermination = { _ in task.cancel() }
        return stream
    }

    /// The mount picks up the new token: a mounted remote restarts, any other mounts (not once the quit has started).
    private func relaunchAfterSignIn(_ id: RemoteID) async {
        guard await mayLaunch() else { return }
        if case .mounted = await services.mounts.statuses()[id]?.phase {
            await services.mounts.restart(id, reason: .reconnect)
        } else {
            await stopSpaceQuery(id)
            await services.mounts.mount(id)
        }
    }

    public func reloadRemotes() async {
        if let listed = try? await services.remotes.list() { remotes = listed }
        statuses = await services.mounts.statuses()   // the manager learns new remotes here
        askSpaceForUnmounted()
        publish()
    }

    // MARK: - Activity window

    /// The activity window of one remote, with the recent error lines of its own log.
    public func activityModel(for id: RemoteID) -> ActivityModel? {
        guard let remote = remotes.first(where: { $0.id == id }) else { return nil }
        let mounted = statuses[id].map { Self.isMountedLike($0.phase) } ?? false
        var model = ActivityPresenter.model(remote: remote, activity: mounted ? activity[id] : nil,
                                            log: recentLog(id), now: services.clock.now())
        model.logAction = .showLog(services.paths.logFile(for: id))
        return model
    }

    private func recentLog(_ id: RemoteID, maxBytes: Int64 = 64 * 1024) -> [RcloneLogLine] {
        let file = services.paths.logFile(for: id)
        guard let size = services.fs.fileSize(file), size > 0 else { return [] }
        let offset = max(0, size - maxBytes)
        guard let data = try? services.fs.readFile(file, offset: offset, maxLength: nil) else { return [] }
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        if offset > 0, !lines.isEmpty { lines.removeFirst() }   // the first one is cut
        return lines.compactMap { JSONLogTailer.parse(String($0)) }
    }

    // MARK: - Quit

    public func evaluate() async -> QuitDecision { await services.quit.evaluate() }

    public nonisolated func uploadThenQuit(timeout: Duration) -> AsyncStream<Int> {
        services.quit.uploadThenQuit(timeout: timeout)
    }

    /// Stops the activity monitor, then unmounts everything (`QuitCoordinator.finalize`), then stops listening.
    /// From the first line on nothing launches rclone; an unfinished startup (orphan cleanup, probe) is waited for
    /// rather than cut off, and an `rclone about` still running is stopped.
    public func finalize() async {
        finalizing = true
        if let startup { await startup.value }
        let asking = Array(spaceTasks.values)
        spaceTasks = [:]
        asking.forEach { $0.cancel() }
        for each in asking { await each.value }
        await services.activity.stop()
        await services.quit.finalize()
        await reclaimAll("at quit")
        listeners.forEach { $0.cancel() }
        listeners = []
        ticker?.cancel()
        ticker = nil
    }

    // MARK: - Storage usage

    /// Asks `RemoteStore.spaceUsage` once per stay in `unmounted`, never while a remote is mounted or starting.
    private func askSpaceForUnmounted(skipping: Set<RemoteID> = []) {
        guard !finalizing else { return }
        for remote in remotes where !skipping.contains(remote.id) {
            let id = remote.id
            guard isUnmounted(remote) else {
                spaceAsked.remove(id)
                unmountedSpace[id] = nil
                continue
            }
            guard !spaceAsked.contains(id) else { continue }
            spaceAsked.insert(id)
            let store = services.remotes
            spaceTasks[id]?.cancel()
            spaceTasks[id] = Task { [weak self] in
                let usage = try? await store.spaceUsage(id)
                await self?.spaceArrived(id, usage)
            }
        }
    }

    private func spaceArrived(_ id: RemoteID, _ usage: SpaceUsage?) {
        spaceTasks[id] = nil
        guard let usage, let remote = remotes.first(where: { $0.id == id }), isUnmounted(remote),
              spaceAsked.contains(id) else { return }
        unmountedSpace[id] = usage
        publish()
    }

    /// Unmounted for sure: the manager says so. No status yet means not known, so no.
    private func isUnmounted(_ remote: RemoteRecord) -> Bool {
        if case .unmounted = statuses[remote.id]?.phase { return true }
        return false
    }

    // MARK: - Publishing

    private func currentSettingsIssues() -> [SettingsIssue] {
        let issues = settingsIssues ?? settings.validated(paths: services.paths, fs: services.fs)
        settingsIssues = issues
        return issues
    }

    private func publish() {
        let now = services.clock.now()
        var menu = MenuPresenter.model(statuses: statuses, remotes: remotes, activity: activity,
                                       environment: environment, now: now)
        let cached = remotes.compactMap { activity[$0.id]?.cacheBytesUsed }
        if !cached.isEmpty {
            menu.cacheLine = StatusText.cacheLine(used: cached.reduce(0, +), limit: settings.cacheMaxSize)
        }
        for index in menu.rows.indices {
            let id = menu.rows[index].id
            guard let remote = remotes.first(where: { $0.id == id }), isUnmounted(remote),
                  let usage = StatusText.usage(unmountedSpace[id], provider: remote.provider) else { continue }
            menu.rows[index].subtitle += " · " + usage
        }
        let state = AppState(
            menu: menu,
            checklist: FirstRunChecklistBuilder.build(env: environment, remotes: remotes, statuses: statuses),
            environment: environment, settings: settings,
            settingsIssues: currentSettingsIssues(),
            remotes: remotes, statuses: statuses, activity: activity, unmountedSpace: unmountedSpace,
            paths: services.paths)
        broadcaster.publish(state)
        scheduleTickIfCountingDown()
    }

    /// While any row shows "Retrying in N s", publish again every second so the number counts down.
    private func scheduleTickIfCountingDown() {
        guard ticker == nil, started else { return }
        let countingDown = statuses.values.contains { if case .backingOff = $0.phase { true } else { false } }
        guard countingDown else { return }
        let clock = services.clock
        ticker = Task { [weak self] in
            do { try await clock.sleep(for: .seconds(1)) } catch { return }
            await self?.tick()
        }
    }

    private func tick() {
        ticker = nil
        publish()
    }

    // MARK: - Text

    private func name(of id: RemoteID) -> String {
        remotes.first { $0.id == id }?.displayName ?? "this storage"
    }

    private func clearCacheMessage(_ error: any Error, id: RemoteID) -> String {
        let name = name(of: id)
        switch error as? CacheJanitorError {
        case .pendingUploads(let count):
            return "\(name) still has \(StatusText.files(count)) to upload. Clear the cache once they're uploaded."
        case .notMountedYet:
            return "Mount \(name) first, then clear its cache."
        case .unexpectedCachePath:
            return "FlashDrive didn't clear the cache: rclone reported a folder outside FlashDrive's cache."
        case nil:
            return "FlashDrive couldn't clear the cache of \(name). Try again in a moment."
        }
    }

    /// The presenters build log paths from the real home (their frozen signatures carry no AppPaths); a log under
    /// the real home's logs folder is opened from the injected home's instead.
    private func underHome(_ url: URL) -> URL {
        let standard = AppPaths.standard(home: URL.homeDirectory).logsDir.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(standard + "/") else { return url }
        return services.paths.logsDir.appending(path: String(path.dropFirst(standard.count + 1)),
                                                directoryHint: .notDirectory)
    }
}

// MARK: - Cache reclaim (R4)

/// R4, give the space back without being asked: after a drained user eject, once at startup (after the orphan
/// cleanup, before any automatic mount) and at the end of quit (after everything is unmounted).
extension FlashDriveComposition {
    /// The unified log, subsystem `com.example.flashdrive` (as the app's own lines), category `cache`.
    public static let appLog: @Sendable (String) -> Void = { line in
        Logger(subsystem: "com.example.flashdrive", category: "cache").notice("\(line, privacy: .public)")
    }

    /// The concrete janitor, when the services carry one (`live` does): `reclaim`/`reclaimAll` are not on the frozen
    /// `CacheJanitoring`. Any other janitor means no reclaim.
    private var reclaimer: CacheJanitor? { services.janitor as? CacheJanitor }

    /// The user's eject that waits for the uploads; then the janitor follows the drain and the unmount and gives the
    /// space back. That runs on its own, so the eject returns at once; a refusal is only logged.
    private func ejectThenReclaim(_ id: RemoteID) async {
        await services.mounts.eject(id, waitForUploads: true, reason: .user)
        guard let reclaimer else { return }
        Task { [log] in
            if let line = await reclaimer.reclaimOutcome(id).logLine(remote: id, "after eject") { log(line) }
        }
    }

    /// Every remote's clean cache, at startup and at the end of quit. It never waits on a remote (`reclaimAll`
    /// skips one still draining or unmounting), and one refusal never stops the others.
    private func reclaimAll(_ moment: String) async {
        guard let reclaimer else { return }
        for (id, outcome) in await reclaimer.reclaimAll().sorted(by: { $0.key < $1.key }) {
            if let line = outcome.logLine(remote: id, moment) { log(line) }
        }
    }
}

// MARK: - App Nap (01-architecture.md §4.6)

extension FlashDriveComposition {
    /// `updates`, forwarded unchanged, each snapshot first beginning or ending the App Nap opt-out (`PollKeepAwake`):
    /// held while any drive has an rclone process, ended with the last one or when the stream ends. Each begin and
    /// end is logged once.
    nonisolated func keepingThePollAwake(_ updates: AsyncStream<[RemoteID: MountStatus]>)
        -> AsyncStream<[RemoteID: MountStatus]>
    {
        let holder = services.keepAwake, log = log
        let (stream, sink) = AsyncStream.makeStream(of: [RemoteID: MountStatus].self, bufferingPolicy: .bufferingNewest(16))
        let task = Task {
            var decision = PollKeepAwake()
            for await snapshot in updates {
                switch decision.update(snapshot) {
                case .begin?:
                    holder.begin(reason: PollKeepAwake.reason)
                    log("App Nap: off while a drive is mounted, so the poll keeps holding Finder helper files back")
                case .end?:
                    holder.end()
                    log("App Nap: allowed again, no drive is mounted")
                case nil:
                    break
                }
                sink.yield(snapshot)
            }
            if decision.holding { holder.end() }
            sink.finish()
        }
        sink.onTermination = { _ in task.cancel() }
        return stream
    }
}
