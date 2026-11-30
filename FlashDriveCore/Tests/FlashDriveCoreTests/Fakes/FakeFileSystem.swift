import Foundation
import Synchronization
@testable import FlashDriveCore

/// In-memory `FileSystemProbing`. Paths are compared after `standardizedFileURL`.
///
///     let fs = FakeFileSystem()
///     fs.addFile(URL(fileURLWithPath: "/usr/local/bin/rclone"), executable: true)
///     fs.setXattr("com.apple.quarantine", Data("0081;…".utf8), on: rcloneURL)
///     fs.addMount(MountEntry(mountedOn: mnt, from: "gd:", fsTypeName: "fskit"))
///     fs.failures[path] = CocoaError(.fileWriteNoPermission)      // any mutating call on that path throws
///     fs.addSymlink(at: URL(fileURLWithPath: "/tmp"), to: URL(fileURLWithPath: "/private/tmp"))
///
/// Declared symlinks are followed ONLY by `resolvingSymlinks` and the mount-table matching built on it; every
/// other call treats paths literally. A link is followed whether or not anything exists at either end.
/// Writing a file creates its parent folders implicitly (unlike the real disk) to keep setups short.
public final class FakeFileSystem: FileSystemProbing {
    public struct Node: Equatable, Sendable {
        public var isDirectory: Bool
        public var data: Data
        public var executable: Bool
        public var posixPermissions: Int16?
        public var xattrs: [String: Data]
        public var excludedFromBackup: Bool
        /// Overrides the computed size in `directorySize` (sparse files: allocated < logical).
        public var allocatedSize: Int64?
    }

    private struct State {
        var nodes: [String: Node] = ["/": Node(isDirectory: true, data: Data(), executable: false,
                                                posixPermissions: nil, xattrs: [:], excludedFromBackup: false)]
        var mounts: [String: MountEntry] = [:]
        var failures: [String: any Error] = [:]
        var links: [String: String] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    // MARK: - Setup and inspection

    public func addDirectory(_ url: URL) {
        state.withLock { s in Self.makeDirectories(Self.key(url), in: &s) }
    }

    public func addFile(_ url: URL, data: Data = Data(), executable: Bool = false, allocatedSize: Int64? = nil) {
        state.withLock { s in
            let key = Self.key(url)
            Self.makeDirectories(Self.parent(key), in: &s)
            s.nodes[key] = Node(isDirectory: false, data: data, executable: executable, posixPermissions: nil,
                                xattrs: [:], excludedFromBackup: false, allocatedSize: allocatedSize)
        }
    }

    public func setXattr(_ name: String, _ value: Data?, on url: URL) {
        state.withLock { $0.nodes[Self.key(url)]?.xattrs[name] = value }
    }

    public func addMount(_ entry: MountEntry) {
        state.withLock { $0.mounts[Self.key(entry.mountedOn)] = entry }
    }

    public func removeMount(at url: URL) {
        state.withLock { $0.mounts[Self.key(url)] = nil }
    }

    /// Declares `link` a symlink to the absolute path `target` (or removes it with nil).
    public func addSymlink(at link: URL, to target: URL?) {
        state.withLock { $0.links[Self.key(link)] = target.map(Self.key) }
    }

    /// Makes mutating calls (create, write, move, remove, setExcludedFromBackup) and reads on `url` throw.
    public func setFailure(_ error: (any Error)?, for url: URL) {
        state.withLock { $0.failures[Self.key(url)] = error }
    }

    public func node(_ url: URL) -> Node? {
        state.withLock { $0.nodes[Self.key(url)] }
    }

    /// Every path currently present, sorted.
    public var allPaths: [String] {
        state.withLock { $0.nodes.keys.sorted() }
    }

    // MARK: - FileSystemProbing

    public func exists(_ url: URL) -> Bool {
        state.withLock { $0.nodes[Self.key(url)] != nil }
    }

    public func isDirectory(_ url: URL) -> Bool {
        state.withLock { $0.nodes[Self.key(url)]?.isDirectory == true }
    }

    public func isExecutable(_ url: URL) -> Bool {
        state.withLock { s in
            guard let node = s.nodes[Self.key(url)] else { return false }
            return !node.isDirectory && node.executable
        }
    }

    public func contentsOfDirectory(_ url: URL) throws -> [URL] {
        try state.withLock { s in
            let key = Self.key(url)
            try Self.check(key, s)
            guard s.nodes[key]?.isDirectory == true else { throw CocoaError(.fileReadNoSuchFile) }
            return s.nodes.keys.filter { $0 != key && Self.parent($0) == key }.sorted()
                .map { URL(fileURLWithPath: $0, isDirectory: s.nodes[$0]?.isDirectory == true) }
        }
    }

    /// The exact entry, else the one `LocalFileSystem` would match through a declared link in the parent. With no
    /// links declared it is the plain exact lookup, as cheap as before (timing-sensitive suites poll it).
    public func mountEntry(at url: URL) -> MountEntry? {
        let fallback: (table: [MountEntry], links: [String: String])?
        let exact: MountEntry?
        (exact, fallback) = state.withLock { s in
            if let hit = s.mounts[Self.key(url)] { return (hit, nil) }
            return (nil, s.links.isEmpty ? nil : (Array(s.mounts.values), s.links))
        }
        guard exact == nil, let fallback else { return exact }
        return LocalFileSystem.entry(mountedOn: url, in: fallback.table,
                                     resolve: { Self.resolve($0, links: fallback.links) })
    }

    public func extendedAttribute(_ name: String, of url: URL) -> Data? {
        state.withLock { $0.nodes[Self.key(url)]?.xattrs[name] }
    }

    public func createDirectory(_ url: URL) throws {
        try state.withLock { s in
            let key = Self.key(url)
            try Self.check(key, s)
            if let node = s.nodes[key], !node.isDirectory { throw CocoaError(.fileWriteFileExists) }
            Self.makeDirectories(key, in: &s)
        }
    }

    public func removeItem(_ url: URL) throws {
        try state.withLock { s in
            let key = Self.key(url)
            try Self.check(key, s)
            guard s.nodes[key] != nil else { throw CocoaError(.fileNoSuchFile) }
            for path in s.nodes.keys where path == key || path.hasPrefix(key == "/" ? "/" : key + "/") {
                s.nodes[path] = nil
            }
        }
    }

    public func directorySize(_ url: URL) throws -> Int64 {
        try state.withLock { s in
            let key = Self.key(url)
            try Self.check(key, s)
            guard s.nodes[key]?.isDirectory == true else { throw CocoaError(.fileReadNoSuchFile) }
            let prefix = key == "/" ? "/" : key + "/"
            return s.nodes.filter { $0.key.hasPrefix(prefix) && !$0.value.isDirectory }
                .reduce(Int64(0)) { $0 + ($1.value.allocatedSize ?? Int64($1.value.data.count)) }
        }
    }

    public func setExcludedFromBackup(_ url: URL) throws {
        try state.withLock { s in
            let key = Self.key(url)
            try Self.check(key, s)
            guard s.nodes[key] != nil else { throw CocoaError(.fileNoSuchFile) }
            s.nodes[key]?.excludedFromBackup = true
        }
    }

    public func readFile(_ url: URL, offset: Int64, maxLength: Int?) throws -> Data {
        try state.withLock { s in
            let key = Self.key(url)
            try Self.check(key, s)
            guard let node = s.nodes[key], !node.isDirectory else { throw CocoaError(.fileReadNoSuchFile) }
            let start = min(Int(offset), node.data.count)
            let end = maxLength.map { min(start + $0, node.data.count) } ?? node.data.count
            return Data(node.data[start..<end])
        }
    }

    public func writeFile(_ data: Data, to url: URL, posixPermissions: Int16?) throws {
        try state.withLock { s in
            let key = Self.key(url)
            try Self.check(key, s)
            if s.nodes[key]?.isDirectory == true { throw CocoaError(.fileWriteFileExists) }
            Self.makeDirectories(Self.parent(key), in: &s)
            s.nodes[key] = Node(isDirectory: false, data: data, executable: false, posixPermissions: posixPermissions,
                                xattrs: [:], excludedFromBackup: false)
        }
    }

    public func moveItem(at source: URL, to destination: URL) throws {
        try state.withLock { s in
            let from = Self.key(source)
            let to = Self.key(destination)
            try Self.check(from, s)
            try Self.check(to, s)
            guard s.nodes[from] != nil else { throw CocoaError(.fileNoSuchFile) }
            let prefix = from + "/"
            let moving = s.nodes.filter { $0.key == from || $0.key.hasPrefix(prefix) }
            for path in s.nodes.keys where path == to || path.hasPrefix(to + "/") { s.nodes[path] = nil }
            for (path, node) in moving {
                s.nodes[path] = nil
                s.nodes[to + path.dropFirst(from.count)] = node
            }
        }
    }

    public func resolvingSymlinks(_ url: URL) -> URL {
        let links = state.withLock { $0.links }
        return Self.resolve(url, links: links)
    }

    public func fileSize(_ url: URL) -> Int64? {
        state.withLock { s in
            guard let node = s.nodes[Self.key(url)], !node.isDirectory else { return nil }
            return Int64(node.data.count)
        }
    }

    // MARK: - Helpers

    private static func key(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// Replaces the shortest linked prefix by its target until none is left (at most 32 times, like MAXSYMLINKS).
    private static func resolve(_ url: URL, links: [String: String]) -> URL {
        var path = key(url)
        for _ in 0..<32 {
            let hit = links.filter { link, _ in path == link || path.hasPrefix(link == "/" ? "/" : link + "/") }
                .min { $0.key.count < $1.key.count }
            guard let (link, target) = hit else { break }
            path = key(URL(fileURLWithPath: target + "/" + path.dropFirst(link.count)))
        }
        return URL(fileURLWithPath: path, isDirectory: url.hasDirectoryPath)
    }

    private static func parent(_ key: String) -> String {
        guard key != "/" else { return "/" }
        let parent = (key as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    private static func makeDirectories(_ key: String, in s: inout State) {
        var path = key
        while s.nodes[path] == nil {
            s.nodes[path] = Node(isDirectory: true, data: Data(), executable: false, posixPermissions: nil,
                                 xattrs: [:], excludedFromBackup: false)
            path = parent(path)
        }
    }

    private static func check(_ key: String, _ s: State) throws {
        if let error = s.failures[key] { throw error }
    }
}

extension FakeFileSystem.Node {
    init(isDirectory: Bool, data: Data, executable: Bool, posixPermissions: Int16?, xattrs: [String: Data],
         excludedFromBackup: Bool) {
        self.init(isDirectory: isDirectory, data: data, executable: executable, posixPermissions: posixPermissions,
                  xattrs: xattrs, excludedFromBackup: excludedFromBackup, allocatedSize: nil)
    }
}
