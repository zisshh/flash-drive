import Foundation
import Synchronization

/// `settings.json` behind `FileSystemProbing` (S3, 01-architecture.md §3.6).
///
/// - `load()`: a missing or unreadable file gives `.default`. A file that does not decode is moved to
///   `<file>.bak` (replacing an older `.bak`) and `.default` is returned, so the next launch starts clean
///   and the user's broken file is still there to inspect.
/// - `save(_:)`: pretty-printed JSON with sorted keys, written atomically. The parent folder is created
///   if missing. A successful save is published on every live `changes` stream; a failed one is not.
/// - `changes`: each access returns a NEW stream that receives every later successful save, so several
///   consumers (MountManager, the Settings window) can listen at once. It never replays the current value.
public actor SettingsStore: SettingsStoring {
    private let file: URL
    private let fs: any FileSystemProbing
    private let subscribers = Subscribers()

    public init(file: URL, fs: any FileSystemProbing) {
        self.file = file
        self.fs = fs
    }

    /// `<settings file>.bak`, where a corrupt file is kept.
    public nonisolated var backupFile: URL {
        file.deletingLastPathComponent().appending(path: file.lastPathComponent + ".bak", directoryHint: .notDirectory)
    }

    public func load() async -> FlashDriveSettings {
        guard fs.exists(file), let data = try? fs.readFile(file) else { return .default }
        do {
            return try JSONDecoder().decode(FlashDriveSettings.self, from: data)
        } catch {
            try? fs.moveItem(at: file, to: backupFile)
            return .default
        }
    }

    public func save(_ s: FlashDriveSettings) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(s)
        let folder = file.deletingLastPathComponent()
        if !fs.isDirectory(folder) { try fs.createDirectory(folder) }
        try fs.writeFile(data, to: file, posixPermissions: nil)
        subscribers.yield(s)
    }

    public nonisolated var changes: AsyncStream<FlashDriveSettings> {
        subscribers.subscribe()
    }
}

/// The live `changes` continuations. A class with a Mutex so the nonisolated `changes` getter can register
/// a subscriber synchronously.
private final class Subscribers: Sendable {
    private let continuations = Mutex<[UUID: AsyncStream<FlashDriveSettings>.Continuation]>([:])

    func subscribe() -> AsyncStream<FlashDriveSettings> {
        let (stream, continuation) = AsyncStream.makeStream(of: FlashDriveSettings.self)
        let id = UUID()
        continuations.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.continuations.withLock { _ = $0.removeValue(forKey: id) }
        }
        return stream
    }

    func yield(_ s: FlashDriveSettings) {
        let live = continuations.withLock { Array($0.values) }
        for continuation in live { continuation.yield(s) }
    }

    deinit {
        let live = continuations.withLock { Array($0.values) }
        for continuation in live { continuation.finish() }
    }
}

extension FlashDriveSettings {
    /// File name of the empty file written (then removed) to test that the mount root can be written to.
    static let writeProbeName = ".flashdrive-write-probe"

    /// Every `SettingsIssue`: the field checks of `validated()` first, then the two that need the disk.
    /// - `mountRootInsideCache`: `mountRoot` is `paths.cacheDir` or inside it (compared by path components, after
    ///   `fs.resolvingSymlinks` on both, so a link or a `/private` spelling cannot hide it).
    /// - `mountRootNotWritable`: `mountRoot` (or, if it does not exist yet, its nearest existing ancestor) is
    ///   not a folder, or an empty probe file cannot be written there. The probe is removed again; nothing
    ///   else is created, so validating never makes the mount root itself.
    public func validated(paths: AppPaths, fs: any FileSystemProbing) -> [SettingsIssue] {
        var issues = validated()
        if Self.isSameOrInside(fs.resolvingSymlinks(mountRoot), fs.resolvingSymlinks(paths.cacheDir)) {
            issues.append(.mountRootInsideCache)
        }
        if !Self.isWritableFolder(mountRoot, fs: fs) { issues.append(.mountRootNotWritable) }
        return issues
    }

    /// Lexical (never `standardizedFileURL`, which drops `/private` only from the side that exists).
    static func isSameOrInside(_ url: URL, _ folder: URL) -> Bool {
        let inner = LocalFileSystem.lexicalPath(url.path).split(separator: "/")
        let outer = LocalFileSystem.lexicalPath(folder.path).split(separator: "/")
        return inner.count >= outer.count && Array(inner.prefix(outer.count)) == outer
    }

    static func isWritableFolder(_ url: URL, fs: any FileSystemProbing) -> Bool {
        var candidate = url.standardizedFileURL
        while !fs.exists(candidate) {
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { return false }
            candidate = parent
        }
        guard fs.isDirectory(candidate) else { return false }
        let probe = candidate.appending(path: writeProbeName, directoryHint: .notDirectory)
        do {
            try fs.writeFile(Data(), to: probe, posixPermissions: nil)
        } catch {
            return false
        }
        try? fs.removeItem(probe)
        return true
    }
}
