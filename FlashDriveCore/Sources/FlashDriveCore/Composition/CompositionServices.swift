import Foundation

/// The few things the composition cannot build for itself (§9 S9). Everything else is derived from them, and every
/// path it derives lives under `home`, so a test or a `FLASHDRIVE_HOME` launch never reaches the owner's real
/// application-support folder, logs or mount folder.
public struct CompositionBasics: Sendable {
    public var home: URL
    public var runner: any ProcessRunning
    public var fs: any FileSystemProbing
    public var clock: any Clock
    public var secrets: any SecretStoring
    /// The app's own executable: rclone runs it as `--password-command "<it> --rclone-config-password"` (§5.2).
    public var helperExecutable: URL
    /// nil = `RcloneLocator` with `runner`, `fs` and `home`.
    public var locator: (any RcloneLocating)?
    /// nil = `FuseRuntimeDetector` with `runner`, `fs` and `home`.
    public var detector: (any FuseRuntimeDetecting)?
    public var temporaryDirectory: URL
    public var processes: any ProcessInspecting

    public init(home: URL, runner: any ProcessRunning, fs: any FileSystemProbing, clock: any Clock,
                secrets: any SecretStoring, helperExecutable: URL, locator: (any RcloneLocating)? = nil,
                detector: (any FuseRuntimeDetecting)? = nil, temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                processes: any ProcessInspecting = SystemProcessInspector()) {
        self.home = home
        self.runner = runner
        self.fs = fs
        self.clock = clock
        self.secrets = secrets
        self.helperExecutable = helperExecutable
        self.locator = locator
        self.detector = detector
        self.temporaryDirectory = temporaryDirectory
        self.processes = processes
    }
}

/// `ActivityMonitoring` plus the start and stop the composition drives (`ActivityMonitor` has both).
public protocol ActivityMonitorRunning: ActivityMonitoring {
    func start() async
    func stop() async
}

extension ActivityMonitor: ActivityMonitorRunning {}

/// Every collaborator the composition talks to, behind its protocol, so tests can hand in fakes.
public struct CompositionServices: Sendable {
    public var home: URL
    public var paths: AppPaths
    public var settings: any SettingsStoring
    public var mounts: any MountManaging
    public var remotes: any RemoteStoring
    public var activity: any ActivityMonitorRunning
    public var quit: any QuitCoordinating
    public var janitor: any CacheJanitoring
    public var locator: any RcloneLocating
    public var detector: any FuseRuntimeDetecting
    public var probe: any MountProbing
    public var builder: any MountCommandBuilding
    public var runner: any ProcessRunning
    public var fs: any FileSystemProbing
    public var secrets: any SecretStoring
    public var clock: any Clock
    public var log: any DiagnosticLogging
    /// Keeps the app out of App Nap while a drive is mounted (`PollKeepAwake`).
    public var keepAwake: any ProcessActivityHolding

    public init(home: URL, paths: AppPaths, settings: any SettingsStoring, mounts: any MountManaging,
                remotes: any RemoteStoring, activity: any ActivityMonitorRunning, quit: any QuitCoordinating,
                janitor: any CacheJanitoring, locator: any RcloneLocating, detector: any FuseRuntimeDetecting,
                probe: any MountProbing, builder: any MountCommandBuilding, runner: any ProcessRunning,
                fs: any FileSystemProbing, secrets: any SecretStoring, clock: any Clock,
                log: any DiagnosticLogging = SystemDiagnosticLog(),
                keepAwake: any ProcessActivityHolding = SystemProcessActivity()) {
        self.home = home
        self.paths = paths
        self.settings = settings
        self.mounts = mounts
        self.remotes = remotes
        self.activity = activity
        self.quit = quit
        self.janitor = janitor
        self.locator = locator
        self.detector = detector
        self.probe = probe
        self.builder = builder
        self.runner = runner
        self.fs = fs
        self.secrets = secrets
        self.clock = clock
        self.log = log
        self.keepAwake = keepAwake
    }

    /// The real objects of S1–S8, wired as §9 describes.
    public static func live(_ basics: CompositionBasics) -> CompositionServices {
        let home = basics.home, runner = basics.runner, fs = basics.fs, clock = basics.clock
        let paths = AppPaths.standard(home: home)
        let settings = HomeScopedSettingsStore(inner: SettingsStore(file: paths.settingsFile, fs: fs), home: home)
        // RemoteStore always asks with `override: nil`; this one fills in the user's choice from Settings.
        let locator = SettingsAwareLocator(inner: basics.locator ?? RcloneLocator(runner: runner, fs: fs, home: home),
                                           settings: settings)
        let detector = basics.detector ?? FuseRuntimeDetector(runner: runner, fs: fs, home: home)
        let builder = MountCommandBuilder(home: home, temporaryDirectory: basics.temporaryDirectory)
        let remotes = ListCachingRemoteStore(
            inner: RemoteStore(runner: runner, locator: locator, paths: paths, fs: fs,
                               helperExecutable: basics.helperExecutable, clock: clock),
            paths: paths, fs: fs)
        let mounts = MountManager(remotes: remotes, locator: locator, detector: detector, builder: builder, runner: runner,
                                  rc: RcClientFactory(), ports: LoopbackPortAllocator(), settings: settings, fs: fs,
                                  clock: clock, paths: paths, helperExecutable: basics.helperExecutable,
                                  processes: basics.processes)
        return CompositionServices(
            home: home, paths: paths, settings: settings, mounts: mounts, remotes: remotes,
            activity: ActivityMonitor(mounts: mounts, paths: paths, fs: fs, clock: clock),
            quit: QuitCoordinator(mounts: mounts, clock: clock),
            janitor: CacheJanitor(mounts: mounts, paths: paths, fs: fs),
            locator: locator, detector: detector,
            probe: MountProbe(runner: runner, fs: fs, clock: clock, home: home),
            builder: builder, runner: runner, fs: fs, secrets: basics.secrets, clock: clock)
    }
}

/// `FlashDriveSettings.defaultMountRoot` is `~/FlashDrive` of the real user. When the composition runs with another
/// home (tests, `FLASHDRIVE_HOME`), a settings file that still holds that default (or no file at all) mounts under
/// `<home>/FlashDrive` instead, so nothing ever lands in the owner's real mount folder. An explicit choice is kept.
public struct HomeScopedSettingsStore: SettingsStoring {
    let inner: any SettingsStoring
    let home: URL

    public init(inner: any SettingsStoring, home: URL) {
        self.inner = inner
        self.home = home
    }

    var scopedDefault: URL { home.appending(path: "FlashDrive", directoryHint: .isDirectory) }

    public func load() async -> FlashDriveSettings { scoped(await inner.load()) }

    public func save(_ s: FlashDriveSettings) async throws { try await inner.save(s) }

    public var changes: AsyncStream<FlashDriveSettings> {
        let source = inner.changes
        let (stream, sink) = AsyncStream.makeStream(of: FlashDriveSettings.self)
        let task = Task { [self] in
            for await value in source { sink.yield(scoped(value)) }
            sink.finish()
        }
        sink.onTermination = { _ in task.cancel() }
        return stream
    }

    func scoped(_ s: FlashDriveSettings) -> FlashDriveSettings {
        var copy = s
        if copy.mountRoot.standardizedFileURL == FlashDriveSettings.defaultMountRoot.standardizedFileURL {
            copy.mountRoot = scopedDefault
        }
        return copy
    }
}

/// `RcloneLocating` that uses `settings.rclonePathOverride` when the caller passes no override. RemoteStore's frozen
/// init has no settings and always locates with `override: nil`, so without this a chosen rclone would be ignored
/// for adding, listing and `about`.
public struct SettingsAwareLocator: RcloneLocating {
    public static var minimumVersion: SemanticVersion { RcloneLocator.minimumVersion }
    let inner: any RcloneLocating
    let settings: any SettingsStoring

    public init(inner: any RcloneLocating, settings: any SettingsStoring) {
        self.inner = inner
        self.settings = settings
    }

    public func locate(override: URL?) async -> Result<RcloneInstall, RcloneProblem> {
        let chosen: URL? = if let override { override } else { await settings.load().rclonePathOverride }
        return await inner.locate(override: chosen)
    }
}

/// `RemoteStoring` that answers `list()` from the last successful listing while `remotes.json` and the set of
/// `remotes/*.conf` files are unchanged. `RemoteStore.list()` runs `rclone listremotes` once per remote, and each run
/// calls the password helper (a Keychain read); `MountManager.statuses()` lists on every call, and the activity
/// monitor calls it on every tick (1–5 s) and the quit coordinator on every poll. An add, remove or rename rewrites
/// `remotes.json`, so the next `list()` asks rclone again. A failed listing is never kept.
public actor ListCachingRemoteStore: RemoteStoring {
    struct Key: Equatable {
        var index: Data?
        var configs: [String]
    }

    let inner: any RemoteStoring
    let paths: AppPaths
    let fs: any FileSystemProbing
    private var cached: (key: Key, records: [RemoteRecord])?

    public init(inner: any RemoteStoring, paths: AppPaths, fs: any FileSystemProbing) {
        self.inner = inner
        self.paths = paths
        self.fs = fs
    }

    public func list() async throws -> [RemoteRecord] {
        let key = currentKey()
        if let cached, cached.key == key { return cached.records }
        let listed = try await inner.list()
        cached = (key, listed)
        return listed
    }

    public nonisolated func add(_ new: NewRemote) -> AsyncThrowingStream<AuthProgress, any Error> { inner.add(new) }

    public nonisolated func reconnect(_ id: RemoteID) -> AsyncThrowingStream<AuthProgress, any Error> {
        inner.reconnect(id)
    }

    public func remove(_ id: RemoteID) async throws {
        cached = nil
        try await inner.remove(id)
    }

    public func rename(_ id: RemoteID, displayName: String) async throws {
        cached = nil
        try await inner.rename(id, displayName: displayName)
    }

    public func spaceUsage(_ id: RemoteID) async throws -> SpaceUsage? { try await inner.spaceUsage(id) }

    private func currentKey() -> Key {
        let index = try? fs.readFile(paths.remotesIndex, offset: 0, maxLength: nil)
        let files = (try? fs.contentsOfDirectory(paths.remotesDir)) ?? []
        return Key(index: index, configs: files.filter { $0.pathExtension == "conf" }.map(\.lastPathComponent).sorted())
    }
}
