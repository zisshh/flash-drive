// FROZEN CONTRACT (S0, revised by S0.1 = 01-architecture.md §13(b) Δ14). Settings, 01-architecture.md §3.6. Store implemented by S3 (`actor SettingsStore`).
import Foundation

public struct FlashDriveSettings: Codable, Equatable, Sendable {
    public var mountRoot: URL
    public var cacheMaxSize: ByteCount
    public var cacheMinFreeSpace: ByteCount
    /// R4: cached pieces go about 15 min after their last use, so the space comes back soon after a file is closed; rclone default 1h [R1].
    public var cacheMaxAge: Duration
    /// rclone default 0 [R1].
    public var readAhead: ByteCount
    /// rclone default [R1].
    public var bufferSize: ByteCount
    /// rclone default [R1].
    public var writeBack: Duration
    /// rclone default [R1]. Providers WITHOUT change polling only: Drive uses the builder constant 1000h (§4.2, 07 D6).
    public var dirCacheTime: Duration
    /// rclone default; must be < dirCacheTime [R1]. Same scope: Drive uses the builder constant 30s (§4.2, 07 D6).
    public var pollInterval: Duration
    /// nil = FUSE-T if present, else macFUSE.
    public var preferredRuntime: FuseRuntimeKind?
    /// Escape hatch (a), opt-in: set only by the consented checklist action or by Settings (§6.4), never automatically.
    public var allowNFSFallback: Bool
    /// Route c1n: FUSE-T with `-o backend=nfs` instead of FSKit (§3.5 route rule).
    public var useFuseTNFSBackend: Bool
    /// FUSE-T -o nomtime; off until §8.3 check M-7.
    public var useNoMtime: Bool
    public var rclonePathOverride: URL?

    /// `~/FlashDrive` for the current user.
    public static var defaultMountRoot: URL {
        URL.homeDirectory.appending(path: "FlashDrive", directoryHint: .isDirectory)
    }

    public init(mountRoot: URL = FlashDriveSettings.defaultMountRoot,
                cacheMaxSize: ByteCount = .gib(2),
                cacheMinFreeSpace: ByteCount = .gib(5),
                cacheMaxAge: Duration = .minutes(15),
                readAhead: ByteCount = .mib(64),
                bufferSize: ByteCount = .mib(16),
                writeBack: Duration = .seconds(5),
                dirCacheTime: Duration = .minutes(5),
                pollInterval: Duration = .minutes(1),
                preferredRuntime: FuseRuntimeKind? = nil,
                allowNFSFallback: Bool = false,
                useFuseTNFSBackend: Bool = false,
                useNoMtime: Bool = false,
                rclonePathOverride: URL? = nil) {
        self.mountRoot = mountRoot
        self.cacheMaxSize = cacheMaxSize
        self.cacheMinFreeSpace = cacheMinFreeSpace
        self.cacheMaxAge = cacheMaxAge
        self.readAhead = readAhead
        self.bufferSize = bufferSize
        self.writeBack = writeBack
        self.dirCacheTime = dirCacheTime
        self.pollInterval = pollInterval
        self.preferredRuntime = preferredRuntime
        self.allowNFSFallback = allowNFSFallback
        self.useFuseTNFSBackend = useFuseTNFSBackend
        self.useNoMtime = useNoMtime
        self.rclonePathOverride = rclonePathOverride
    }

    public static let `default` = FlashDriveSettings()

    /// Field-only checks. `pollNotBelowDirCache` and `cacheTooSmall` (< 1 GiB) are decided here.
    /// `mountRootInsideCache` and `mountRootNotWritable` need AppPaths and a file system, which this
    /// signature does not have; S3 reports them from SettingsStore (or requests a signature change).
    public func validated() -> [SettingsIssue] {
        var issues: [SettingsIssue] = []
        if pollInterval >= dirCacheTime { issues.append(.pollNotBelowDirCache) }
        if cacheMaxSize < .gib(1) { issues.append(.cacheTooSmall) }
        return issues
    }

    // Tolerant decoding: a key missing from settings.json takes its default, so adding a field
    // in a later version never turns an old file into a "corrupt" one.
    private enum CodingKeys: String, CodingKey {
        case mountRoot, cacheMaxSize, cacheMinFreeSpace, cacheMaxAge, readAhead, bufferSize, writeBack,
             dirCacheTime, pollInterval, preferredRuntime, allowNFSFallback, useFuseTNFSBackend, useNoMtime,
             rclonePathOverride
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = FlashDriveSettings()
        mountRoot = try c.decodeIfPresent(URL.self, forKey: .mountRoot) ?? d.mountRoot
        cacheMaxSize = try c.decodeIfPresent(ByteCount.self, forKey: .cacheMaxSize) ?? d.cacheMaxSize
        cacheMinFreeSpace = try c.decodeIfPresent(ByteCount.self, forKey: .cacheMinFreeSpace) ?? d.cacheMinFreeSpace
        cacheMaxAge = try c.decodeIfPresent(Duration.self, forKey: .cacheMaxAge) ?? d.cacheMaxAge
        readAhead = try c.decodeIfPresent(ByteCount.self, forKey: .readAhead) ?? d.readAhead
        bufferSize = try c.decodeIfPresent(ByteCount.self, forKey: .bufferSize) ?? d.bufferSize
        writeBack = try c.decodeIfPresent(Duration.self, forKey: .writeBack) ?? d.writeBack
        dirCacheTime = try c.decodeIfPresent(Duration.self, forKey: .dirCacheTime) ?? d.dirCacheTime
        pollInterval = try c.decodeIfPresent(Duration.self, forKey: .pollInterval) ?? d.pollInterval
        preferredRuntime = try c.decodeIfPresent(FuseRuntimeKind.self, forKey: .preferredRuntime)
        allowNFSFallback = try c.decodeIfPresent(Bool.self, forKey: .allowNFSFallback) ?? d.allowNFSFallback
        useFuseTNFSBackend = try c.decodeIfPresent(Bool.self, forKey: .useFuseTNFSBackend) ?? d.useFuseTNFSBackend
        useNoMtime = try c.decodeIfPresent(Bool.self, forKey: .useNoMtime) ?? d.useNoMtime
        rclonePathOverride = try c.decodeIfPresent(URL.self, forKey: .rclonePathOverride)
    }
}

public enum SettingsIssue: Equatable, Sendable {
    case pollNotBelowDirCache, cacheTooSmall, mountRootInsideCache, mountRootNotWritable
}

public protocol SettingsStoring: Sendable {
    func load() async -> FlashDriveSettings           // missing or corrupt file → .default (corrupt file kept as .bak)
    func save(_ s: FlashDriveSettings) async throws
    var changes: AsyncStream<FlashDriveSettings> { get }
}
