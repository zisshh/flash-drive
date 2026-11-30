// FROZEN CONTRACT (S0). File-system access, 01-architecture.md §3.0, so tests never touch the real disk
// unless they mean to. Real implementation: Support/LocalFileSystem.swift. Fake: FakeFileSystem.
import Foundation

public protocol FileSystemProbing: Sendable {
    func exists(_ url: URL) -> Bool
    func isDirectory(_ url: URL) -> Bool
    func isExecutable(_ url: URL) -> Bool
    func contentsOfDirectory(_ url: URL) throws -> [URL]
    /// Mount-table lookup via getfsstat(MNT_NOWAIT): never touches the mounted FS, so it cannot hang.
    /// This is THE "is it mounted" signal: rc answering is not enough (06 §6 item 2).
    func mountEntry(at url: URL) -> MountEntry?
    func extendedAttribute(_ name: String, of url: URL) -> Data?     // e.g. com.apple.quarantine
    func createDirectory(_ url: URL) throws
    func removeItem(_ url: URL) throws
    /// Sum of ALLOCATED sizes, not lengths: the VFS cache is sparse (§6.2, 08 D6).
    func directorySize(_ url: URL) throws -> Int64
    func setExcludedFromBackup(_ url: URL) throws

    // S0 additions (not in §3.0): settings.json, remotes.json, run/<id>.json and the JSON log tailer
    // all need file IO behind this protocol. See worker-2 notes, "Deviations".

    /// Reads up to `maxLength` bytes (nil = to the end) starting at `offset`.
    func readFile(_ url: URL, offset: Int64, maxLength: Int?) throws -> Data
    /// Atomic replace. If `posixPermissions` is set (for example 0o600), the file ends up with that mode.
    func writeFile(_ data: Data, to url: URL, posixPermissions: Int16?) throws
    /// Moves, replacing any existing item at `destination` (used for the settings `.bak`).
    func moveItem(at source: URL, to destination: URL) throws
    /// Size of a regular file in bytes, or nil if it does not exist.
    func fileSize(_ url: URL) -> Int64?

    // tidy-fs addition (manager-approved), so path checks need not call realpath(3) themselves.

    /// The real path (realpath(3)) of the longest existing prefix of `url`, with the rest appended unchanged.
    /// Keeps the `/private` that the kernel mount table uses (`/tmp/x` → `/private/tmp/x`), unlike Foundation's
    /// `resolvingSymlinksInPath()` and `standardizedFileURL`, which drop it. Read-only: it creates, changes and
    /// deletes nothing. It does look up every existing component, so pass a mount point's PARENT, not the mount
    /// point itself, when the volume might hang.
    func resolvingSymlinks(_ url: URL) -> URL
}

extension FileSystemProbing {
    /// The whole file.
    public func readFile(_ url: URL) throws -> Data {
        try readFile(url, offset: 0, maxLength: nil)
    }
}

public struct MountEntry: Equatable, Sendable {
    public var mountedOn: URL
    public var from: String
    public var fsTypeName: String

    public init(mountedOn: URL, from: String, fsTypeName: String) {
        self.mountedOn = mountedOn
        self.from = from
        self.fsTypeName = fsTypeName
    }
}
