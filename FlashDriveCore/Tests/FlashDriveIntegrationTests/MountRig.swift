import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// The real `MountManager` with real rclone, on a named `local` remote whose folder lives in a scratch dir
/// (01-architecture.md §8.2: I3a, I3, I6). Everything rclone touches stays in the scratch folder: `--config`,
/// `--cache-dir`, `--log-file`, the mount root and the child's HOME. The rc server binds to 127.0.0.1 (§4.1).
///
/// `MountRig.with` always tears down: `unmountAll`, then `/sbin/umount` if an entry is still there (recorded as an
/// issue), then proves that no process still references the scratch folder.
final class MountRig: Sendable {
    static let id: RemoteID = "fd1"
    static let name = "Local"

    let scratch: URL
    let paths: AppPaths
    let backing: URL
    let mountRoot: URL
    let manager: MountManager
    let fs = LocalFileSystem()   // its mountEntry(at:) matches /private/... mount points (tidy-fs)
    let runner = SystemProcessRunner()
    let rclone: URL
    private let log = PhaseLog()

    var point: URL { mountRoot.appending(path: Self.name, directoryHint: .isDirectory) }
    var seen: [MountPhase] { log.phases }

    /// Every distinct phase published on `updates`, in order.
    final class PhaseLog: Sendable {
        private let state = Mutex<(phases: [MountPhase], task: Task<Void, Never>?)>(([], nil))
        var phases: [MountPhase] { state.withLock { $0.phases } }

        func follow(_ stream: AsyncStream<[RemoteID: MountStatus]>) {
            let task = Task { [weak self] in
                for await snapshot in stream {
                    guard let phase = snapshot[MountRig.id]?.phase else { continue }
                    self?.state.withLock { if $0.phases.last != phase { $0.phases.append(phase) } }
                }
            }
            state.withLock { $0.task = task }
        }

        func stop() { state.withLock { $0.task?.cancel() } }
    }

    struct NoFuseRuntime: FuseRuntimeDetecting {
        func detect() async -> FuseRuntimeReport { FuseRuntimeReport(installed: [], extensionState: [:]) }
    }

    /// The one remote, as RemoteStore reports a local remote: `rootPath` is its folder (S5).
    struct OneRemote: RemoteStoring {
        let record: RemoteRecord
        func list() async throws -> [RemoteRecord] { [record] }
        func add(_ new: NewRemote) -> AsyncThrowingStream<AuthProgress, any Error> { AsyncThrowingStream { $0.finish() } }
        func reconnect(_ id: RemoteID) -> AsyncThrowingStream<AuthProgress, any Error> {
            AsyncThrowingStream { $0.finish() }
        }
        func remove(_ id: RemoteID) async throws {}
        func rename(_ id: RemoteID, displayName: String) async throws {}
        func spaceUsage(_ id: RemoteID) async throws -> SpaceUsage? { nil }
    }

    /// `configure` edits the saved settings before the manager starts (for example a smaller cache limit).
    init(_ label: String, ports: any PortAllocating = LoopbackPortAllocator(),
         detector: (any FuseRuntimeDetecting)? = nil, nfsFallback: Bool = true,
         configure: (inout FlashDriveSettings) -> Void = { _ in }) async throws {
        rclone = try IntegrationGate.rclone()
        scratch = try Self.scratchDirectory(label)
        let home = scratch.appending(path: "home", directoryHint: .isDirectory)
        paths = AppPaths.standard(home: home)
        backing = scratch.appending(path: "backing", directoryHint: .isDirectory)
        mountRoot = scratch.appending(path: "mnt", directoryHint: .isDirectory)
        let files = FileManager.default
        for dir in [backing, mountRoot, paths.configFile(for: Self.id).deletingLastPathComponent()] {
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data("[\(Self.id)]\ntype = local\n".utf8).write(to: paths.configFile(for: Self.id))

        let settings = SettingsStore(file: paths.settingsFile, fs: fs)
        var chosen = FlashDriveSettings(mountRoot: mountRoot)
        chosen.allowNFSFallback = nfsFallback
        chosen.rclonePathOverride = rclone
        configure(&chosen)
        try await settings.save(chosen)

        let record = RemoteRecord(id: Self.id, displayName: Self.name, provider: .local, autoMount: true,
                                  createdAt: Date(), rootPath: backing.path)
        manager = MountManager(
            remotes: OneRemote(record: record), locator: RcloneLocator(runner: runner, fs: fs, home: home),
            detector: detector ?? NoFuseRuntime(), builder: MountCommandBuilder(home: home, temporaryDirectory: files.temporaryDirectory),
            runner: runner, rc: RcClientFactory(), ports: ports, settings: settings, fs: fs, clock: SystemClock(),
            paths: paths, helperExecutable: URL(fileURLWithPath: "/usr/bin/false"))
        log.follow(manager.updates)
    }

    /// Runs `body` on a fresh rig and always tears it down.
    static func with(_ label: String, ports: any PortAllocating = LoopbackPortAllocator(),
                     detector: (any FuseRuntimeDetecting)? = nil, nfsFallback: Bool = true,
                     configure: (inout FlashDriveSettings) -> Void = { _ in },
                     _ body: (MountRig) async throws -> Void) async throws {
        let rig = try await MountRig(label, ports: ports, detector: detector, nfsFallback: nfsFallback,
                                     configure: configure)
        do {
            try await body(rig)
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
    }

    /// A fresh folder under `FLASHDRIVE_SCRATCH` (else the temp dir; `swift test` does not pass TMPDIR through),
    /// as a real path: the kernel reports mount points by real path (`/private/tmp/...`), and
    /// `resolvingSymlinksInPath` would strip the `/private`.
    static func scratchDirectory(_ label: String) throws -> URL {
        let root = ProcessInfo.processInfo.environment["FLASHDRIVE_SCRATCH"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        let url = root.appending(path: "flashdrive-it-\(label)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard let real = realpath(url.path, nil) else { throw POSIXError(.ENOENT) }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real), isDirectory: true)
    }

    // MARK: - Steps

    func phase() async -> MountPhase? { await manager.statuses()[Self.id]?.phase }

    /// Polls every 100 ms; records an issue on timeout.
    @discardableResult
    func until(_ what: String, within seconds: Double, sourceLocation: SourceLocation = #_sourceLocation,
               _ test: (MountPhase) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let now = await phase(), test(now) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("never reached \(what) in \(seconds) s; phases seen: \(seen)", sourceLocation: sourceLocation)
        return false
    }

    func mountAndWait(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        await manager.mount(Self.id)
        let up = await until("mounted", within: 30, sourceLocation: sourceLocation) { $0 == .mounted(.healthy) }
        try #require(up, "rclone log:\n\(logTail())", sourceLocation: sourceLocation)
    }

    func ejectAndWait(sourceLocation: SourceLocation = #_sourceLocation) async {
        await manager.eject(Self.id, waitForUploads: true, reason: .user)
        await until("unmounted after a drained eject", within: 90, sourceLocation: sourceLocation) {
            if case .unmounted = $0 { true } else { false }
        }
    }

    func rc() async throws -> any RcClienting { try #require(await manager.rcClient(for: Self.id)) }

    var runRecord: RunRecord? { RunRecordStore(directory: paths.runDir, fs: fs).read(Self.id) }

    /// Polls `test` every 200 ms until it holds or `seconds` pass.
    func eventually(within seconds: Double, _ test: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if await test() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        } while Date() < deadline
        return false
    }

    func queueCount() async -> Int? { try? await manager.rcClient(for: Self.id)?.vfsQueue().count }

    func logTail(_ lines: Int = 30) -> String {
        let text = (try? String(contentsOf: paths.logFile(for: Self.id), encoding: .utf8)) ?? "<no log>"
        return text.split(separator: "\n").suffix(lines).joined(separator: "\n")
    }

    /// The mount table's line for our mount point, as `/sbin/mount` prints it (`… on <point> (nfs, …, nobrowse, …)`).
    func mountLine() async throws -> String? {
        let listed = String(decoding: try await run("/sbin/mount", []).stdout, as: UTF8.self)
        return listed.split(separator: "\n").map(String.init).first { $0.contains(" on \(point.path) (") }
    }

    /// The flags in the parentheses that end `line` (`nfs`, `nodev`, …, `mounted by <user>`), not the path before them.
    static func mountFlags(_ line: String) -> [String] {
        guard let open = line.range(of: " (", options: .backwards), line.hasSuffix(")") else { return [] }
        return line[open.upperBound..<line.index(before: line.endIndex)].components(separatedBy: ", ")
    }

    /// The port of rclone's NFS server, from `NFS Server running at 127.0.0.1:<port>` in the JSON log.
    func nfsPort() -> UInt16? {
        let text = (try? String(contentsOf: paths.logFile(for: Self.id), encoding: .utf8)) ?? ""
        let found = text.matches(of: #/NFS Server running at 127\.0\.0\.1:(\d+)/#).last
        return found.flatMap { UInt16($0.output.1) }
    }

    func run(_ tool: String, _ arguments: [String]) async throws -> ProcessResult {
        try await runner.run(ProcessSpec(executable: URL(fileURLWithPath: tool), arguments: arguments,
                                         environment: IntegrationGate.childEnvironment(home: scratch)),
                             stdin: nil, timeout: .seconds(20))
    }

    /// `rclone lsf -R` of the backend itself, through our config.
    func backendListing() async throws -> [String] {
        let result = try await run(rclone.path, ["lsf", "-R", "\(Self.id):\(backing.path)", "--config",
                                                 paths.configFile(for: Self.id).path, "--cache-dir", paths.cacheDir.path])
        return String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    static func randomData(_ count: Int) -> Data {
        var rng = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
    }

    static func sha256(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    // MARK: - Teardown

    func finish() async {
        await manager.unmountAll(reason: .quit)
        log.stop()
        if fs.mountEntry(at: point) != nil {
            Issue.record("a mount was left at \(point.path); clearing it with /sbin/umount")
            _ = try? await run("/sbin/umount", [point.path])
        }
        // 45 s, not 10: under load macOS can take 15 s or more to unmount a fresh NFS volume, and when rclone's own
        // unmount gives up it starts `diskutil umount force <point>`, which outlives the killed rclone (parent pid 1,
        // about 20 s seen) and which no part of FlashDriveCore can wait for. A leaked rclone still fails here.
        let gone = await eventually(within: 45) { (try? await run("/usr/bin/pgrep", ["-f", scratch.path]))?.exitCode == 1 }
        #expect(gone, "a process still references \(scratch.path)")
        if fs.mountEntry(at: point) == nil {
            try? FileManager.default.removeItem(at: scratch)
        }
    }
}
