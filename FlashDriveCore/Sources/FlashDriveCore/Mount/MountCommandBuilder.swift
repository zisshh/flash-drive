import Foundation

/// Why `MountCommandBuilder.plan` refused to build a command.
public enum MountCommandBuilderError: Error, Equatable, Sendable {
    /// c1 and c1n need a FUSE-T runtime and c2 a macFUSE one (the route rule picks them together; §3.5).
    case runtimeMismatch(route: MountRoute, runtime: FuseRuntimeKind?)
    /// The display name names the mount folder: it must be one non-empty path component.
    case invalidDisplayName(String)
}

/// The rclone mount command line per route (S3, 01-architecture.md §3.5, §4.1, §4.2, §4.5, §4.6).
///
/// Pure: no file, process or environment access. Everything machine-specific comes in through `init`
/// (home, temp folder) or the `plan` arguments.
public struct MountCommandBuilder: MountCommandBuilding {
    /// HOME for the child (§4.1).
    public var home: URL
    /// TMPDIR for the child (§4.1): the user's temp folder.
    public var temporaryDirectory: URL

    /// S9 wires it as `MountCommandBuilder(home: URL.homeDirectory, temporaryDirectory: URL.temporaryDirectory)`.
    public init(home: URL, temporaryDirectory: URL) {
        self.home = home
        self.temporaryDirectory = temporaryDirectory
    }

    // MARK: - Builder constants (§4.2; not settings)

    /// Size and free-space limits are enforced only on each cache poll (07 D5).
    static let cachePollInterval: Duration = .seconds(30)
    /// NFS-backed routes (c1n, a): a shorter write-back uploaded a 0-byte version mid-write (06 §6 item 7).
    static let nfsMinimumWriteBack: Duration = .seconds(30)
    /// Drive has change notification, so polling (not expiry) keeps listings fresh (07 D6).
    static let driveDirCacheTime: Duration = .hours(1000)
    static let drivePollInterval: Duration = .seconds(30)
    /// Faster write-back of big files than the 8Mi default (07 D7).
    static let driveChunkSize: ByteCount = .mib(64)
    /// Finder sidecars never reach the cloud, on every route (07 D3). argv elements, so no quotes.
    static let excludes = ["._*", ".DS_Store"]
    static let childPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    // MARK: - Route a reads (docs/research/12-read-performance-built-in-mode.md, "Measured outcome")

    /// The built-in mode's read values, all in one place and fixed (not settings). macOS's NFS client reads
    /// in 32 KiB calls and rclone opens a new read handle for each one. In `writes` mode every such handle started
    /// a fresh download (two first-byte delays per 32 KiB: 15.8 s for a 200 KiB file on the delayed stand-in). In
    /// `full` mode the handles share the cache item's downloader, so a jump costs one delay (1.25–1.31 s). Buffer 0
    /// fetches and keeps least per jump, and a 30 s age gives the space back 35–51 s after the last read. The
    /// "Free cached data after" and buffer settings do not apply here (the route already ignored them for reads);
    /// the size limit and keep-free settings still do.
    static let nfsmountCacheMode = "full"
    static let nfsmountCacheMaxAge: Duration = .seconds(30)
    static let nfsmountBufferSize = ByteCount(bytes: 0)
    /// Fixed 2 MiB read-ahead, not the "Read ahead" setting (research 12, "Several files at once"). rclone's NFS
    /// server answers one request at a time, so with several files read at once a file waits more than 5 s for its
    /// turn, its downloader stops (rclone's fixed idle time) and the next 544 KiB pays a new first-byte delay. Reading
    /// 2 MiB past the last request keeps one download per place read: 8 files at once 98 s -> 32 s on the stand-in,
    /// single reads unchanged, about 2 MiB more kept per place read.
    static let nfsmountReadAhead = ByteCount.mib(2)
    /// Local remotes only, on nfsmount: `full` mode fingerprints a file with its MD5 on first open, and the `local`
    /// backend has to read the whole file for it (3.5 s for 2 GiB before the first byte; 0.002 s with this flag;
    /// research 12, Measured outcome). Cloud remotes list their hashes, so they never get it.
    static let localFastFingerprint = "--vfs-fast-fingerprint"

    // MARK: - MountCommandBuilding

    public func route(for report: FuseRuntimeReport, settings: FlashDriveSettings) -> MountRoute? {
        switch report.preferred(settings.preferredRuntime)?.kind {
        case .fuseT: settings.useFuseTNFSBackend ? .fuseTNFS : .fuseTFSKit
        case .macFUSE: .macFUSEFSKit
        case nil: settings.allowNFSFallback ? .nfsmount : nil
        }
    }

    public func plan(remote: RemoteRecord, route: MountRoute, runtime: FuseRuntime?, rclone: RcloneInstall,
                     settings: FlashDriveSettings, paths: AppPaths, rc: RcEndpoint,
                     helperExecutable: URL) throws -> MountPlan {
        let name = remote.displayName
        guard Self.isUsableFolderName(name) else { throw MountCommandBuilderError.invalidDisplayName(name) }
        let library = try Self.fuseLibrary(for: route, runtime: runtime)
        let mountPoint = settings.mountRoot.appending(path: name, directoryHint: .isDirectory)

        let source = Self.source(for: remote)
        var argv: [String]
        switch route {
        case .nfsmount: argv = ["nfsmount", source, mountPoint.path, "--addr", "127.0.0.1:0"]
        case .fuseTFSKit, .fuseTNFS, .macFUSEFSKit: argv = ["mount", source, mountPoint.path]
        }
        argv += [
            "--config", paths.configFile(for: remote.id).path,
            "--password-command", PasswordCommandQuoting.quote(helperExecutable, [PasswordHelperFlag.argument]),
            "--ask-password=false",
            "--cache-dir", paths.cacheDir.path,
        ]
        argv += Self.fuseOptions(route: route, name: name, noMtime: settings.useNoMtime)
        argv += ["--volname", name]
        argv += Self.vfsFlags(route: route, provider: remote.provider, settings: settings)
        argv += Self.excludes.flatMap { ["--exclude", $0] }
        argv += [
            "--rc", "--rc-addr", "127.0.0.1:\(rc.port)",
            "--log-file", paths.logFile(for: remote.id).path, "--log-level", "INFO", "--use-json-log",
            "--log-file-max-size", "10M", "--log-file-max-backups", "3",
        ]

        var env = [
            "HOME": home.path,
            "TMPDIR": temporaryDirectory.path,
            "LANG": "en_US.UTF-8",
            "PATH": Self.childPath,
            "RCLONE_RC_USER": rc.user,   // in the environment, never argv: `ps` shows argv (06 §6 item 10)
            "RCLONE_RC_PASS": rc.password,
        ]
        if let library { env["CGOFUSE_LIBFUSE_PATH"] = library.path }

        // Never at background priority (07 D17, design §14 Δ20): not a flag, a ProcessSpec field.
        let spec = ProcessSpec(executable: rclone.url, arguments: argv, environment: env,
                               qualityOfService: .userInitiated)
        return MountPlan(remoteID: remote.id, mountPoint: mountPoint, route: route, rc: rc, spec: spec)
    }

    // MARK: - Pieces

    /// `<id>:` then `rootPath` when set. A local remote must carry its folder: a named local remote has no root
    /// option, so `<id>:` alone is rclone's working directory (verified on v1.76.0; I2). One argv element, unquoted.
    static func source(for remote: RemoteRecord) -> String {
        "\(remote.id):" + (remote.rootPath ?? "")
    }

    /// CGOFUSE_LIBFUSE_PATH for the route: the detected runtime's library, which must be of the route's kind.
    /// nfsmount uses no FUSE, so any runtime passed is ignored and the variable stays unset.
    static func fuseLibrary(for route: MountRoute, runtime: FuseRuntime?) throws -> URL? {
        let needed: FuseRuntimeKind
        switch route {
        case .nfsmount: return nil
        case .fuseTFSKit, .fuseTNFS: needed = .fuseT
        case .macFUSEFSKit: needed = .macFUSE
        }
        guard let runtime, runtime.kind == needed else {
            throw MountCommandBuilderError.runtimeMismatch(route: route, runtime: runtime?.kind)
        }
        return runtime.libraryPath
    }

    /// `-o` options. On the FUSE routes they go to libfuse; `location=` and `nomtime` are FUSE-T options, so c2 and a
    /// never get them. On route a rclone hands them to `mount` itself, and `nobrowse` keeps the volume out of Finder's
    /// sidebar and off the Desktop: rclone mounts `localhost:/`, so that entry would read "localhost" and refuse drops.
    /// The drive is reached through its folder instead (docs/research/10-finder-presentation.md §4.2, candidate a1).
    static func fuseOptions(route: MountRoute, name: String, noMtime: Bool) -> [String] {
        var options: [String]
        switch route {
        case .fuseTFSKit: options = ["backend=fskit", "location=\(name)"]
        case .fuseTNFS: options = ["backend=nfs", "location=\(name)"]
        case .macFUSEFSKit: options = ["backend=fskit"]
        case .nfsmount: options = ["nobrowse"]
        }
        if noMtime, route == .fuseTFSKit || route == .fuseTNFS { options.append("nomtime") }
        return options.flatMap { ["-o", $0] }
    }

    /// `--vfs-cache-mode` per route (R4, 01-architecture.md §3.6). nfsmount: `full`, for read speed
    /// (`nfsmountCacheMode`; research 12). Every FUSE route: `full` as well; research 09's `writes` on nfsmount was
    /// withdrawn because each 32 KiB NFS read then paid a new cloud download.
    static func cacheMode(for route: MountRoute) -> String {
        switch route {
        case .nfsmount: nfsmountCacheMode
        case .fuseTFSKit, .fuseTNFS, .macFUSEFSKit: "full"
        }
    }

    /// Cache and directory flags. The cache mode follows the route (`cacheMode(for:)`). On nfsmount the age, the
    /// read-ahead and the buffer are the route's fixed read values; the FUSE routes take all three from the
    /// settings. The size limit, keep-free, poll and write-back follow the settings on every route. Drive
    /// remotes get the change-polling constants and the chunk size (07 D6, D7); every other provider gets the
    /// settings values and no `--drive-*` flag. A local remote on nfsmount also gets `--vfs-fast-fingerprint`.
    static func vfsFlags(route: MountRoute, provider: ProviderKind, settings: FlashDriveSettings) -> [String] {
        let nfsBacked = route == .fuseTNFS || route == .nfsmount
        let builtIn = route == .nfsmount
        let writeBack = nfsBacked ? max(settings.writeBack, nfsMinimumWriteBack) : settings.writeBack
        let isDrive = provider == .googleDrive
        var flags = [
            "--vfs-cache-mode", cacheMode(for: route),
            "--vfs-cache-max-size", settings.cacheMaxSize.rcloneSuffix,
            "--vfs-cache-min-free-space", settings.cacheMinFreeSpace.rcloneSuffix,
            "--vfs-cache-max-age", rcloneDuration(builtIn ? nfsmountCacheMaxAge : settings.cacheMaxAge),
            "--vfs-cache-poll-interval", rcloneDuration(cachePollInterval),
        ]
        flags += [
            "--vfs-read-ahead", (builtIn ? nfsmountReadAhead : settings.readAhead).rcloneSuffix,
            "--buffer-size", (builtIn ? nfsmountBufferSize : settings.bufferSize).rcloneSuffix,
            "--vfs-write-back", rcloneDuration(writeBack),
            "--dir-cache-time", rcloneDuration(isDrive ? driveDirCacheTime : settings.dirCacheTime),
            "--poll-interval", rcloneDuration(isDrive ? drivePollInterval : settings.pollInterval),
        ]
        if builtIn, provider == .local { flags.append(localFastFingerprint) }
        if isDrive { flags += ["--drive-chunk-size", driveChunkSize.rcloneSuffix] }
        return flags
    }

    /// rclone Duration text in the largest unit that divides exactly: "1000h", "15m", "30s", "1500ms".
    /// Sub-millisecond parts are dropped (no setting needs them).
    static func rcloneDuration(_ d: Duration) -> String {
        let (seconds, attoseconds) = d.components
        if attoseconds == 0 {
            if seconds == 0 { return "0s" }
            if seconds % 3600 == 0 { return "\(seconds / 3600)h" }
            if seconds % 60 == 0 { return "\(seconds / 60)m" }
            return "\(seconds)s"
        }
        return "\(seconds * 1000 + attoseconds / 1_000_000_000_000_000)ms"
    }

    static func isUsableFolderName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\u{0}")
    }
}
