import Darwin
import Foundation

/// The real disk, through FileManager plus a few BSD calls (getfsstat, getxattr).
public struct LocalFileSystem: FileSystemProbing {
    public init() {}

    private var files: FileManager { FileManager.default }

    public func exists(_ url: URL) -> Bool {
        files.fileExists(atPath: url.path)
    }

    public func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return files.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    public func isExecutable(_ url: URL) -> Bool {
        !isDirectory(url) && files.isExecutableFile(atPath: url.path)
    }

    /// Direct children, hidden files included (a `.DS_Store` makes a mount point non-empty).
    public func contentsOfDirectory(_ url: URL) throws -> [URL] {
        try files.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Reads the kernel mount table with getfsstat(MNT_NOWAIT); never stats inside the target, so a hung
    /// volume cannot block us. See `entry(mountedOn:in:resolve:)` for how `url` is matched.
    public func mountEntry(at url: URL) -> MountEntry? {
        entry(mountedOn: url, in: Self.mountTable())
    }

    /// The entry of `table` mounted on `url`: the matching used by `mountEntry(at:)`, without reading the table.
    func entry(mountedOn url: URL, in table: [MountEntry]) -> MountEntry? {
        Self.entry(mountedOn: url, in: table, resolve: resolvingSymlinks)
    }

    /// The entry of `table` mounted on `url`, compared by whole path, never by string prefix. `url` matches an entry
    /// named either `url` as spelled (lexically normalised) or `resolve(parent of url)` + its last component, so
    /// `/tmp/x` and `/private/tmp/x` both find the table's `/private/tmp/x`. Only the PARENT is resolved:
    /// resolving the mount point itself would look up the mounted volume, which can hang. Pure apart from
    /// `resolve`; FakeFileSystem uses it too.
    static func entry(mountedOn url: URL, in table: [MountEntry], resolve: (URL) -> URL) -> MountEntry? {
        let spelled = lexicalPath(url.path)
        var candidates: Set<String> = [spelled]
        if spelled != "/" {
            let last = (spelled as NSString).lastPathComponent
            let parent = URL(fileURLWithPath: (spelled as NSString).deletingLastPathComponent, isDirectory: true)
            let resolvedParent = lexicalPath(resolve(parent).path)
            candidates.insert(resolvedParent == "/" ? "/" + last : resolvedParent + "/" + last)
        }
        return table.first { candidates.contains(lexicalPath($0.mountedOn.path)) }
    }

    /// `path` with empty and `.` components dropped and `..` popped, without a trailing slash. Never touches the
    /// disk (Foundation's `standardizedFileURL` does, and drops `/private` from paths that exist).
    static func lexicalPath(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": _ = parts.popLast()
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// realpath(3) of the longest existing prefix, with the rest appended unchanged. Read-only.
    public func resolvingSymlinks(_ url: URL) -> URL {
        var existing = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var rest: [String] = []
        while true {
            if let resolved = realpath("/" + existing.joined(separator: "/"), nil) {
                let head = String(cString: resolved)
                free(resolved)
                let joined = ([head == "/" ? "" : head] + rest).joined(separator: "/")
                return URL(fileURLWithPath: joined.isEmpty ? "/" : joined, isDirectory: url.hasDirectoryPath)
            }
            guard let last = existing.popLast() else {
                return URL(fileURLWithPath: "/" + rest.joined(separator: "/"), isDirectory: url.hasDirectoryPath)
            }
            rest.insert(last, at: 0)
        }
    }

    /// Every entry of the kernel mount table, from getfsstat(MNT_NOWAIT).
    private static func mountTable() -> [MountEntry] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        let capacity = Int(count) + 8   // room for mounts that appear between the two calls
        let table = UnsafeMutablePointer<statfs>.allocate(capacity: capacity)
        defer { table.deallocate() }
        let filled = getfsstat(table, Int32(capacity * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        guard filled > 0 else { return [] }
        return (0..<Int(filled)).map { index in
            var row = table[index]
            return MountEntry(mountedOn: URL(fileURLWithPath: string(&row.f_mntonname), isDirectory: true),
                              from: string(&row.f_mntfromname),
                              fsTypeName: string(&row.f_fstypename))
        }
    }

    public func extendedAttribute(_ name: String, of url: URL) -> Data? {
        let size = getxattr(url.path, name, nil, 0, 0, 0)
        guard size >= 0 else { return nil }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(url.path, name, $0.baseAddress, size, 0, 0) }
        guard read >= 0 else { return nil }
        return data.prefix(read)
    }

    /// Creates intermediate folders; succeeds if the folder already exists.
    public func createDirectory(_ url: URL) throws {
        try files.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public func removeItem(_ url: URL) throws {
        try files.removeItem(at: url)
    }

    /// Bytes allocated on disk (not logical size): the VFS cache uses sparse files.
    public func directorySize(_ url: URL) throws -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey]
        guard let walker = files.enumerator(at: url, includingPropertiesForKeys: keys, options: []) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        var total: Int64 = 0
        for case let item as URL in walker {
            let values = try item.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        return total
    }

    public func setExcludedFromBackup(_ url: URL) throws {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
    }

    public func readFile(_ url: URL, offset: Int64, maxLength: Int?) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if offset > 0 { try handle.seek(toOffset: UInt64(offset)) }
        if let maxLength {
            return try handle.read(upToCount: maxLength) ?? Data()
        }
        return try handle.readToEnd() ?? Data()
    }

    public func writeFile(_ data: Data, to url: URL, posixPermissions: Int16?) throws {
        try data.write(to: url, options: .atomic)
        if let posixPermissions {
            try files.setAttributes([.posixPermissions: NSNumber(value: posixPermissions)], ofItemAtPath: url.path)
        }
    }

    public func moveItem(at source: URL, to destination: URL) throws {
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: source)
        } else {
            try files.moveItem(at: source, to: destination)
        }
    }

    public func fileSize(_ url: URL) -> Int64? {
        guard let attributes = try? files.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber
        else { return nil }
        return size.int64Value
    }

    private static func string<T>(_ tuple: inout T) -> String {
        withUnsafeBytes(of: &tuple) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
