import Foundation
import Testing
@testable import FlashDriveCore

@Suite("Settings validation")
struct SettingsValidationTests {
    let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
    var paths: AppPaths { AppPaths.standard(home: home) }

    /// A disk where the home folder exists, so the default mount root (~/FlashDrive) can be created.
    func disk() -> FakeFileSystem {
        let fs = FakeFileSystem()
        fs.addDirectory(home)
        return fs
    }

    func settings(_ change: (inout FlashDriveSettings) -> Void) -> FlashDriveSettings {
        var s = FlashDriveSettings(mountRoot: home.appending(path: "FlashDrive", directoryHint: .isDirectory))
        change(&s)
        return s
    }

    @Test func defaultsHaveNoIssues() {
        let s = settings { _ in }
        #expect(s.validated().isEmpty)
        #expect(s.validated(paths: paths, fs: disk()).isEmpty)
    }

    // MARK: - Field checks (FlashDriveSettings.validated(), frozen in Interfaces)

    @Test(arguments: [Duration.minutes(5), .minutes(6)])
    func pollNotBelowDirCache(poll: Duration) {
        let s = settings { $0.pollInterval = poll }
        #expect(s.validated() == [.pollNotBelowDirCache])
        #expect(s.validated(paths: paths, fs: disk()) == [.pollNotBelowDirCache])
    }

    @Test func pollJustBelowDirCacheIsFine() {
        #expect(settings { $0.pollInterval = .seconds(299) }.validated().isEmpty)
    }

    @Test func cacheTooSmall() {
        let s = settings { $0.cacheMaxSize = ByteCount(bytes: ByteCount.gib(1).bytes - 1) }
        #expect(s.validated(paths: paths, fs: disk()) == [.cacheTooSmall])
        #expect(settings { $0.cacheMaxSize = .gib(1) }.validated().isEmpty)
    }

    // MARK: - R4 cache defaults (a small, short-lived cache)

    @Test func r4CacheDefaults() {
        let s = FlashDriveSettings.default
        #expect(s.cacheMaxSize == .gib(2))
        #expect(s.cacheMaxAge == .minutes(15))
        #expect(s.cacheMinFreeSpace == .gib(5))
        // The memberwise init and the decoder of an empty settings.json agree with `.default`.
        #expect(FlashDriveSettings() == s)
    }

    @Test func r4DefaultCacheLimitRaisesNoIssue() {
        let s = settings { _ in }
        #expect(s.cacheMaxSize == .gib(2))
        #expect(!s.validated().contains(.cacheTooSmall))
        #expect(!s.validated(paths: paths, fs: disk()).contains(.cacheTooSmall))
    }

    /// The 1 GiB floor stays below the 2 GiB default, so a user can shrink the cache to half the default
    /// and no further: below the floor is still reported, at and above it is not.
    @Test(arguments: [(ByteCount.mib(512), true), (ByteCount.mib(1023), true), (ByteCount.gib(1), false),
                      (ByteCount.mib(1536), false), (ByteCount.gib(2), false), (ByteCount.gib(25), false)])
    func cacheFloorAroundTheR4Default(_ size: ByteCount, _ reported: Bool) {
        let s = settings { $0.cacheMaxSize = size }
        #expect(s.validated().contains(.cacheTooSmall) == reported, "\(size.rcloneSuffix)")
        #expect(s.validated(paths: paths, fs: disk()).contains(.cacheTooSmall) == reported, "\(size.rcloneSuffix)")
    }

    // MARK: - Path checks (validated(paths:fs:), S3)

    @Test func mountRootInsideCache() {
        let inside = settings { $0.mountRoot = paths.cacheDir.appending(path: "mnt", directoryHint: .isDirectory) }
        #expect(inside.validated(paths: paths, fs: disk()).contains(.mountRootInsideCache))
    }

    @Test func mountRootEqualToCache() {
        let same = settings { $0.mountRoot = paths.cacheDir }
        #expect(same.validated(paths: paths, fs: disk()).contains(.mountRootInsideCache))
    }

    /// Compared after `fs.resolvingSymlinks`, so a link cannot hide that the mount root is the cache folder.
    @Test func mountRootReachingTheCacheThroughASymlinkIsInside() {
        let fs = disk()
        let link = home.appending(path: "Drives", directoryHint: .isDirectory)
        fs.addSymlink(at: link, to: paths.cacheDir.appending(path: "mnt", directoryHint: .isDirectory))
        #expect(settings { $0.mountRoot = link }.validated(paths: paths, fs: fs).contains(.mountRootInsideCache))
    }

    /// Another spelling of the same folder (a symlink ABOVE both, like /var and /private/var) is still inside.
    @Test func mountRootSpelledThroughALinkAboveTheCacheIsInside() {
        let fs = disk()
        fs.addSymlink(at: URL(fileURLWithPath: "/Users"), to: URL(fileURLWithPath: "/System/Volumes/Data/Users"))
        let spelled = URL(fileURLWithPath: "/System/Volumes/Data" + paths.cacheDir.path + "/mnt", isDirectory: true)
        #expect(settings { $0.mountRoot = spelled }.validated(paths: paths, fs: fs).contains(.mountRootInsideCache))
    }

    @Test func siblingWithCachePrefixIsNotInside() {
        // "vfs-cache-mounts" starts with the same characters as "vfs-cache" but is not inside it.
        let sibling = settings {
            $0.mountRoot = paths.appSupport.appending(path: "vfs-cache-mounts", directoryHint: .isDirectory)
        }
        #expect(!sibling.validated(paths: paths, fs: disk()).contains(.mountRootInsideCache))
    }

    @Test func mountRootIsAFile() {
        let fs = disk()
        fs.addFile(home.appending(path: "FlashDrive"))
        #expect(settings { _ in }.validated(paths: paths, fs: fs) == [.mountRootNotWritable])
    }

    @Test func mountRootUnderAFile() {
        let fs = disk()
        fs.addFile(home.appending(path: "notes.txt"))
        let s = settings { $0.mountRoot = home.appending(path: "notes.txt/mnt", directoryHint: .isDirectory) }
        #expect(s.validated(paths: paths, fs: fs) == [.mountRootNotWritable])
    }

    @Test func existingMountRootThatRefusesWrites() {
        let fs = disk()
        let root = home.appending(path: "FlashDrive", directoryHint: .isDirectory)
        fs.addDirectory(root)
        fs.setFailure(CocoaError(.fileWriteNoPermission), for: root.appending(path: FlashDriveSettings.writeProbeName))
        #expect(settings { _ in }.validated(paths: paths, fs: fs) == [.mountRootNotWritable])
    }

    @Test func missingMountRootChecksNearestExistingFolder() {
        let fs = disk()
        // ~/FlashDrive does not exist yet: the probe goes into ~ instead, and ~ refuses it.
        fs.setFailure(CocoaError(.fileWriteNoPermission), for: home.appending(path: FlashDriveSettings.writeProbeName))
        #expect(settings { _ in }.validated(paths: paths, fs: fs) == [.mountRootNotWritable])
    }

    @Test func writableCheckLeavesNoProbeBehind() {
        let fs = disk()
        let before = fs.allPaths
        _ = settings { _ in }.validated(paths: paths, fs: fs)
        #expect(fs.allPaths == before)
    }

    @Test func allIssuesTogetherInOrder() {
        let fs = disk()
        let s = settings {
            $0.pollInterval = .hours(1)
            $0.cacheMaxSize = .mib(512)
            $0.mountRoot = paths.cacheDir.appending(path: "x", directoryHint: .isDirectory)
        }
        fs.addFile(paths.cacheDir.appending(path: "x"))
        #expect(s.validated(paths: paths, fs: fs)
            == [.pollNotBelowDirCache, .cacheTooSmall, .mountRootInsideCache, .mountRootNotWritable])
    }
}
