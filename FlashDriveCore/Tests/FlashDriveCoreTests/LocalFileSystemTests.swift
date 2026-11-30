import Foundation
import Testing
@testable import FlashDriveCore

/// LocalFileSystem's path handling, read-only: nothing here creates, changes or deletes anything on disk.
/// On macOS `/tmp` and `/var` are system symlinks to `/private/tmp` and `/private/var`, and the kernel mount table
/// names mount points by their real path (`/private/...`).
@Suite("LocalFileSystem")
struct LocalFileSystemTests {
    static func entry(_ path: String) -> MountEntry {
        MountEntry(mountedOn: URL(fileURLWithPath: path, isDirectory: true), from: "fd:", fsTypeName: "nfs")
    }

    /// A name under /tmp that does not exist, so only the system link is involved.
    static func missing() -> String { "fd-tidy-\(UUID().uuidString)" }

    // MARK: - Mount-table matching (the comparison behind mountEntry(at:))

    @Test(arguments: ["/tmp", "/private/tmp"], [false, true])
    func aMountUnderPrivateTmpMatchesBothSpellings(prefix: String, trailingSlash: Bool) {
        let name = Self.missing()
        let table = [Self.entry("/private/tmp/\(name)y"), Self.entry("/private/tmp/\(name)")]
        let query = URL(fileURLWithPath: "\(prefix)/\(name)" + (trailingSlash ? "/" : ""))
        let found = LocalFileSystem().entry(mountedOn: query, in: table)
        #expect(found?.mountedOn.path == "/private/tmp/\(name)")
    }

    @Test(arguments: ["/tmp", "/private/tmp"])
    func aSiblingSharingAStringPrefixDoesNotMatch(prefix: String) {
        let name = Self.missing()
        let table = [Self.entry("/private/tmp/\(name)y"), Self.entry("/private/tmp/\(name)/inner")]
        #expect(LocalFileSystem().entry(mountedOn: URL(fileURLWithPath: "\(prefix)/\(name)"), in: table) == nil)
    }

    /// The per-user temporary folder (where the mount probe's scratch lives) is under /var/folders.
    @Test func aMountUnderPrivateVarFoldersMatchesBothSpellings() throws {
        let temp = FileManager.default.temporaryDirectory.path   // /var/folders/…/T/
        let short = temp.hasPrefix("/private/") ? String(temp.dropFirst("/private".count)) : temp
        try #require(short.hasPrefix("/var/folders/"))
        let name = Self.missing()
        let real = "/private" + (short.hasSuffix("/") ? short : short + "/") + name
        let table = [Self.entry(real + "y"), Self.entry(real)]
        for query in [real, String(real.dropFirst("/private".count))] {
            let found = LocalFileSystem().entry(mountedOn: URL(fileURLWithPath: query, isDirectory: true), in: table)
            #expect(found?.mountedOn.path == real, "query \(query)")
        }
    }

    /// A real mount point folder exists before (and while) it is mounted, and Foundation drops `/private` from an
    /// EXISTING path; the per-user temporary folder stands in for it here (read, never written).
    @Test func anExistingMountPointFolderUnderPrivateMatchesBothSpellings() throws {
        let temp = FileManager.default.temporaryDirectory.path
        let short = temp.hasPrefix("/private/") ? String(temp.dropFirst("/private".count)) : temp
        let trimmed = short.hasSuffix("/") ? String(short.dropLast()) : short
        try #require(FileManager.default.fileExists(atPath: trimmed) && trimmed.hasPrefix("/var/folders/"))
        let real = "/private" + trimmed
        let table = [Self.entry(real + "y"), Self.entry(real)]
        for query in [real, trimmed, real + "/"] {
            let found = LocalFileSystem().entry(mountedOn: URL(fileURLWithPath: query), in: table)
            #expect(found?.mountedOn.path == real, "query \(query)")
        }
    }

    @Test func aMountOutsideAnySymlinkStillMatchesExactly() {
        let table = [Self.entry("/"), Self.entry("/System/Volumes/Data"), Self.entry("/Volumes/FD-\(UUID())")]
        #expect(LocalFileSystem().entry(mountedOn: URL(fileURLWithPath: "/"), in: table)?.mountedOn.path == "/")
        #expect(LocalFileSystem().entry(mountedOn: URL(fileURLWithPath: "/System/Volumes/Data"), in: table)?
            .mountedOn.path == "/System/Volumes/Data")
        #expect(LocalFileSystem().entry(mountedOn: URL(fileURLWithPath: "/System/Volumes"), in: table) == nil)
    }

    // MARK: - resolvingSymlinks (realpath of the longest existing prefix, the rest unchanged)

    @Test func resolvingFollowsTheSystemLinkAndKeepsTheMissingRest() {
        let name = Self.missing()
        let resolved = LocalFileSystem().resolvingSymlinks(URL(fileURLWithPath: "/tmp/\(name)/vfs/fd1"))
        #expect(resolved.path == "/private/tmp/\(name)/vfs/fd1")
    }

    /// Unlike Foundation's resolvingSymlinksInPath and standardizedFileURL, the real path keeps `/private`.
    @Test(arguments: [("/tmp", "/private/tmp"), ("/private/tmp", "/private/tmp"), ("/", "/"),
                      ("/private/var", "/private/var"), ("/var", "/private/var")])
    func resolvingAnExistingPathGivesItsRealPath(path: String, real: String) {
        #expect(LocalFileSystem().resolvingSymlinks(URL(fileURLWithPath: path)).path == real)
    }

    @Test func resolvingThePerUserTemporaryFolderKeepsPrivate() {
        let temp = FileManager.default.temporaryDirectory
        #expect(LocalFileSystem().resolvingSymlinks(temp).path.hasPrefix("/private/var/folders/"))
    }

    @Test func theMissingRestIsAppendedUnchanged() {
        let name = Self.missing()
        let resolved = LocalFileSystem().resolvingSymlinks(URL(fileURLWithPath: "/tmp/\(name)/a/../b"))
        #expect(resolved.path == "/private/tmp/\(name)/a/../b")
    }
}

/// FakeFileSystem's declared symlinks: only `resolvingSymlinks` (and the mount-table matching built on it) follows
/// them; every other call treats paths literally, as before.
@Suite("FakeFileSystem symlinks")
struct FakeFileSystemSymlinkTests {
    static func url(_ path: String) -> URL { URL(fileURLWithPath: path) }

    @Test func withoutLinksAPathResolvesToItself() {
        let fs = FakeFileSystem()
        #expect(fs.resolvingSymlinks(Self.url("/Users/test/./a/")).path == "/Users/test/a")
    }

    @Test func aLinkReplacesItsPrefixOnly() {
        let fs = FakeFileSystem()
        fs.addSymlink(at: Self.url("/Users"), to: Self.url("/System/Volumes/Data/Users"))
        #expect(fs.resolvingSymlinks(Self.url("/Users")).path == "/System/Volumes/Data/Users")
        #expect(fs.resolvingSymlinks(Self.url("/Users/test/x")).path == "/System/Volumes/Data/Users/test/x")
        #expect(fs.resolvingSymlinks(Self.url("/Usersx/test")).path == "/Usersx/test")
    }

    @Test func linksAreFollowedThroughChains() {
        let fs = FakeFileSystem()
        fs.addSymlink(at: Self.url("/a"), to: Self.url("/b"))
        fs.addSymlink(at: Self.url("/b/c"), to: Self.url("/d"))
        #expect(fs.resolvingSymlinks(Self.url("/a/c/e")).path == "/d/e")
    }

    @Test func aLinkLoopEndsInsteadOfHanging() {
        let fs = FakeFileSystem()
        fs.addSymlink(at: Self.url("/a"), to: Self.url("/b"))
        fs.addSymlink(at: Self.url("/b"), to: Self.url("/a"))
        let resolved = fs.resolvingSymlinks(Self.url("/a/x")).path
        #expect(resolved == "/a/x" || resolved == "/b/x")
    }

    @Test func mountEntryMatchesThroughALinkedParentButNotASibling() {
        let fs = FakeFileSystem()
        fs.addSymlink(at: Self.url("/Volumes/link"), to: Self.url("/Volumes/real"))
        let mounted = MountEntry(mountedOn: URL(fileURLWithPath: "/Volumes/real/fd1", isDirectory: true),
                                 from: "fd1:", fsTypeName: "nfs")
        fs.addMount(mounted)
        #expect(fs.mountEntry(at: Self.url("/Volumes/link/fd1")) == mounted)
        #expect(fs.mountEntry(at: Self.url("/Volumes/real/fd1")) == mounted)
        #expect(fs.mountEntry(at: Self.url("/Volumes/link/fd10")) == nil)
        #expect(fs.mountEntry(at: Self.url("/Volumes/real")) == nil)
    }
}
