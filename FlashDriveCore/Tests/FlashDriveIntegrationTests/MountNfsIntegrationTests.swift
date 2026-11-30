import Darwin
import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// I3a (01-architecture.md §8.2): the real MountManager on route (a), nfsmount, with a named `local` remote. No
/// FUSE runtime is needed (the rig reports none, so the route rule falls back to nfsmount). Each test has its own
/// scratch folder, rclone and port, so the suites run in parallel.
///
/// Not here: release-gate item (3), CacheJanitor clearing `diskCache.path` + `pathMeta`, which is S8's. The
/// lifecycle test only proves that both paths sit under `paths.cacheDir`.
@Suite("I3a MountManager on nfsmount")
struct MountNfsIntegrationTests {
    /// Mount → entry → write → queue → eject(wait) drains → the file is in the backing folder → unmounted.
    @Test(.requiresRclone) func mountWriteDrainEject() async throws {
        try await MountRig.with("i3a-life") { rig in
            try await rig.mountAndWait()
            let entry = try #require(rig.fs.mountEntry(at: rig.point))
            #expect(entry.fsTypeName == "nfs")
            let payload = MountRig.randomData(256 * 1024)
            try payload.write(to: rig.point.appending(path: "hello.bin"))
            #expect(await rig.eventually(within: 5) { (await rig.queueCount() ?? 0) > 0 }, "the write is queued")
            let stats = try #require(try await rig.rc().vfsStats().diskCache)
            let cacheRoot = rig.paths.cacheDir.path + "/"   // already a real path (MountRig.scratchDirectory)
            #expect(stats.path.hasPrefix(cacheRoot) && stats.pathMeta.hasPrefix(cacheRoot),
                    "\(stats.path) and \(stats.pathMeta) must sit under \(cacheRoot)")
            print("I3a: diskCache.path=\(stats.path) pathMeta=\(stats.pathMeta)")
            // Let a health poll (every 5 s) see the upload pending; the 30 s NFS write-back keeps it queued meanwhile.
            try await Task.sleep(for: .seconds(6))
            let owed = try #require(try await rig.rc().vfsStats().diskCache)
            #expect(owed.uploadsQueued + owed.uploadsInProgress > 0, "the upload is still pending when the eject starts")
            // The cache report a poll leaves now still owes the upload; the drain will make it stale.
            let janitor = CacheJanitor(mounts: rig.manager, paths: rig.paths, fs: rig.fs)
            _ = await janitor.usage(MountRig.id)
            let stale = CacheReportStore(paths: rig.paths, fs: rig.fs).read(MountRig.id)?.pendingUploads ?? 0
            #expect(stale > 0, "the report was taken while the upload was pending")
            await rig.ejectAndWait()
            #expect(MountRig.sha256(rig.backing.appending(path: "hello.bin")) == MountRig.sha256(payload))
            #expect(rig.fs.mountEntry(at: rig.point) == nil)
            #expect(rig.runRecord == nil)
            // The drain proved nothing is pending: the state carries 0, and the stale report does not keep the cache
            // (rclone's own metadata, all clean after the upload, outranks it).
            #expect(await rig.phase() == .unmounted(lastKnownPending: 0), "phases seen: \(rig.seen)")
            let freed = try await janitor.reclaim(MountRig.id)
            #expect(freed > 0, "reclaim gave nothing back")
            #expect(!rig.fs.exists(URL(fileURLWithPath: stats.path)))
            #expect(!rig.fs.exists(URL(fileURLWithPath: stats.pathMeta)))
        }
    }

    /// Finder (docs/research/10-finder-presentation.md): route a is mounted `nobrowse`, so the volume is kept out of the
    /// sidebar and off the Desktop, where it would read "localhost". Folders and files still work through the folder,
    /// and the eject leaves no mount entry.
    @Test(.requiresRclone) func routeAIsMountedNobrowseAndStillWorks() async throws {
        try await MountRig.with("i3a-finder") { rig in
            try await rig.mountAndWait()
            let line = try #require(try await rig.mountLine(), "no mount-table line for \(rig.point.path)")
            print("I3a nobrowse: \(line)")
            #expect(MountRig.mountFlags(line).contains("nobrowse"), "mount-table line: \(line)")
            let values = try rig.point.resourceValues(forKeys: [.volumeIsBrowsableKey, .volumeNameKey])
            print("I3a nobrowse: volumeIsBrowsable=\(String(describing: values.volumeIsBrowsable)) "
                  + "volumeName=\(values.volumeName ?? "nil")")
            #expect(values.volumeIsBrowsable == false)

            let folder = rig.point.appending(path: "Dropped Folder", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            #expect(rig.fs.isDirectory(rig.backing.appending(path: "Dropped Folder")), "the folder reaches the backend")
            let payload = MountRig.randomData(64 * 1024 + 5)
            let file = folder.appending(path: "dropped file.bin")
            try payload.write(to: file)
            #expect(MountRig.sha256(file) == MountRig.sha256(payload), "the file reads back through the mount")

            await rig.ejectAndWait()
            #expect(rig.fs.mountEntry(at: rig.point) == nil)
            #expect(try await rig.mountLine() == nil)
            #expect(MountRig.sha256(rig.backing.appending(path: "Dropped Folder/dropped file.bin"))
                    == MountRig.sha256(payload), "the drained eject uploaded the file")
        }
    }

    /// Release gate (2) + resume: SIGKILL mid-queue leaves a dead NFS entry; `clearStaleMount` clears it without
    /// sudo, the backoff remounts on the same cache dir, and the pending upload completes. The stale entry is a
    /// `nobrowse` mount (route a always is), so this also shows the clean-up still finds and clears one.
    @Test(.requiresRclone) func sigkillMidQueueClearsTheStaleMountAndTheUploadResumes() async throws {
        try await MountRig.with("i3a-kill") { rig in
            try await rig.mountAndWait()
            let before = try #require(try await rig.mountLine())
            #expect(MountRig.mountFlags(before).contains("nobrowse"), "the mount about to go stale: \(before)")
            let payload = MountRig.randomData(512 * 1024)
            try payload.write(to: rig.point.appending(path: "pending.bin"))
            #expect(await rig.eventually(within: 5) { (await rig.queueCount() ?? 0) > 0 })
            let first = try #require(rig.runRecord?.pid)
            #expect(Darwin.kill(first, SIGKILL) == 0)
            await rig.until("backingOff after SIGKILL", within: 15) { if case .backingOff = $0 { true } else { false } }
            await rig.until("remounted", within: 60) { $0 == .mounted(.healthy) }
            #expect(rig.runRecord?.pid != first)
            #expect(rig.seen.contains { if case .backingOff = $0 { true } else { false } })
            #expect(await rig.eventually(within: 10) { (await rig.queueCount() ?? 0) > 0 },
                    "the upload was restored from the cache: \(rig.logTail(10))")
            await rig.ejectAndWait()
            #expect(MountRig.sha256(rig.backing.appending(path: "pending.bin")) == MountRig.sha256(payload))
        }
    }

    /// Release gate (1): a second `mount_nfs` of our export, then its unmount, makes nfsmount log
    /// `unmount detected` and exit 0 while our volume is still mounted → backingOff(.spuriousUnmount), the stale
    /// entry is cleared, and the remote is remounted.
    @Test(.requiresRclone) func aSecondClientsUnmountIsSpuriousAndWeRemount() async throws {
        try await MountRig.with("i3a-second") { rig in
            try await rig.mountAndWait()
            let entry = try #require(rig.fs.mountEntry(at: rig.point))
            let port = try #require(rig.nfsPort(), "no NFS port in the log:\n\(rig.logTail())")
            let second = rig.scratch.appending(path: "second", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
            let mounted = try await rig.run("/sbin/mount_nfs", ["-o", "port=\(port),mountport=\(port),tcp,vers=3,locallocks",
                                                                 entry.from, second.path])
            try #require(mounted.exitCode == 0, "mount_nfs failed: \(String(decoding: mounted.stderr, as: UTF8.self))")
            _ = try await rig.run("/sbin/umount", [second.path])
            #expect(rig.fs.mountEntry(at: second) == nil)
            await rig.until("backingOff(.spuriousUnmount)", within: 20) {
                if case .backingOff(_, _, .spuriousUnmount) = $0 { true } else { false }
            }
            await rig.until("remounted", within: 60) { $0 == .mounted(.healthy) }
            #expect(rig.fs.mountEntry(at: rig.point) != nil)
        }
    }

    /// Release gate (4): the rc port is taken → `.portInUse` → relaunch with a fresh endpoint, not counted.
    @Test(.requiresRclone) func aTakenRcPortRelaunchesWithAFreshPort() async throws {
        let taken = try TakenPort()
        try await MountRig.with("i3a-port", ports: FirstTaken(port: taken.port)) { rig in
            try await rig.mountAndWait()
            let record = try #require(rig.runRecord)
            #expect(record.rcPort != taken.port)
            #expect(!rig.seen.contains { if case .backingOff = $0 { true } else { false } }, "\(rig.seen)")
            let launches = rig.seen.filter { if case .starting = $0 { true } else { false } }
            #expect(launches.count >= 2, "two launches: \(rig.seen)")
        }
        taken.close()
    }

    /// Sidecars (07 D3, F20): `._probe` and `.DS_Store` written through the mount must never reach the backend. The
    /// excludes only hide them on this route, so the app's poll (`ActivityMonitor`) holds them back in rclone's
    /// upload queue (`FinderHelperFiles`). rclone gives a held one a normal delay again when Finder rewrites it or
    /// when it or its folder is renamed; the next poll holds it again. A helper file that reached the storage before
    /// the poll ran (an older version, say) and is then rewritten keeps its stored copy.
    @Test(.requiresRclone) func heldHelperFilesNeverUploadWhenRewrittenOrRenamed() async throws {
        try await MountRig.with("i3a-sidecar") { rig in
            try await rig.mountAndWait()
            // No poll yet: this one uploads after the 30 s write-back, like any file.
            try FileManager.default.createDirectory(at: rig.point.appending(path: "up"), withIntermediateDirectories: true)
            try await Self.finderWrite(Data("uploaded before the poll".utf8), to: rig.point.appending(path: "up/.DS_Store"))
            #expect(await rig.eventually(within: 70) { (try? await rig.backendListing())?.contains("up/.DS_Store") == true },
                    "the unheld helper file uploaded: \(rig.logTail(10))")

            let monitor = await Self.startMonitor(rig)
            try FileManager.default.createDirectory(at: rig.point.appending(path: "d"), withIntermediateDirectories: true)
            for name in ["._probe", ".DS_Store", "d/.DS_Store", "up/.DS_Store"] {
                try await Self.finderWrite(Data("sidecar".utf8), to: rig.point.appending(path: name))
            }
            try Data("keep".utf8).write(to: rig.point.appending(path: "keep.txt"))
            let held = await Self.allHeld(rig, count: 4)
            let first = await Self.queuedHelpers(rig)
            #expect(held, "held: \(String(describing: first))")

            // Finder rewrites one, a helper file and a folder holding one are renamed: each is held again.
            try await Self.finderWrite(Data("rewritten".utf8), to: rig.point.appending(path: ".DS_Store"))
            try FileManager.default.moveItem(at: rig.point.appending(path: "._probe"),
                                             to: rig.point.appending(path: "._probe2"))
            try FileManager.default.moveItem(at: rig.point.appending(path: "d"), to: rig.point.appending(path: "d2"))
            let heldAgain = await Self.allHeld(rig, count: 4)
            let again = await Self.queuedHelpers(rig)
            #expect(heldAgain, "held again: \(String(describing: again))")

            try await Task.sleep(for: .seconds(35))   // past the 30 s route-a write-back (§4.6)
            #expect(await rig.eventually(within: 30) { await Self.queuedOthers(rig) == 0 })
            let listed = try await rig.backendListing()
            print("I3a sidecar: rclone lsf -R of the backend: \(listed)")
            #expect(listed.contains("keep.txt") && listed.contains("d2/"), "write-back really ran: \(listed)")
            #expect(listed.filter(FinderHelperFiles.matches) == ["up/.DS_Store"], "helper files uploaded: \(listed)")
            #expect((try? Data(contentsOf: rig.backing.appending(path: "up/.DS_Store"))) ==
                    Data("uploaded before the poll".utf8), "the stored copy was not replaced")
            let snapshot = await monitor.snapshot[MountRig.id]
            #expect(snapshot?.queue.contains { FinderHelperFiles.matches($0.name) } == false, "the menu lists none")
            await monitor.stop()
            await rig.ejectAndWait()
            #expect(await rig.phase() == .unmounted(lastKnownPending: 0), "the eject did not wait for them")
            #expect(try await rig.backendListing().filter(FinderHelperFiles.matches) == ["up/.DS_Store"])
        }
    }

    /// Quit anyway with a real file still owed: everything stays in the cache (nothing pending is given back), the
    /// helper files with it. On the next start rclone reloads both with a fresh 30 s delay; the poll holds the helper
    /// files again, and only the real file uploads. Then an eject that waits ends with nothing pending, the cache
    /// clean-up gives the cache back although the held helper files never uploaded, and they are gone.
    @Test(.requiresRclone) func aQuitKeepsTheCacheARestartHoldsThemAgainAndAnEjectDiscardsThem() async throws {
        try await MountRig.with("i3a-sidecar-restart") { rig in
            try await rig.mountAndWait()
            var monitor = await Self.startMonitor(rig)
            // In a subfolder: a root `.DS_Store` reloaded after the remount was removed through the mount by a
            // process outside FlashDrive (the NFS client renamed it to `.nfs.…`; review N5 reproduced it with rclone
            // alone, likely macOS inspecting a new volume's root). A subfolder's helper files are left alone.
            let folder = rig.point.appending(path: "kept", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in ["._probe", ".DS_Store"] {
                try await Self.finderWrite(Data("sidecar".utf8), to: folder.appending(path: name))
            }
            let owed = MountRig.randomData(512 * 1024)
            try owed.write(to: rig.point.appending(path: "owed.bin"))
            #expect(await Self.allHeld(rig, count: 2))
            try await Task.sleep(for: .seconds(6))    // a health poll sees owed.bin pending
            await monitor.stop()
            await rig.manager.unmountAll(reason: .quit)   // quit anyway: no drain
            await rig.until("unmounted owing the real file", within: 30) { $0 == .unmounted(lastKnownPending: 1) }
            let janitor = CacheJanitor(mounts: rig.manager, paths: rig.paths, fs: rig.fs)
            let kept = await #expect(throws: CacheJanitorError.self) { try await janitor.reclaim(MountRig.id) }
            print("I3a sidecar restart: the clean-up kept the cache: \(String(describing: kept))")
            #expect(try await rig.backendListing().filter { $0 == "owed.bin" || FinderHelperFiles.matches($0) } == [])

            try await rig.mountAndWait()
            monitor = await Self.startMonitor(rig)
            // Both helper files are reloaded and held again.
            let reheld = await Self.allHeld(rig, count: 2)
            let reloaded = await Self.queuedHelpers(rig)
            print("I3a sidecar restart: helper files reloaded: \(String(describing: reloaded?.map(\.name)))")
            #expect(reheld, "reloaded and held again: \(String(describing: reloaded))")
            #expect(await rig.eventually(within: 70) {
                MountRig.sha256(rig.backing.appending(path: "owed.bin")) == MountRig.sha256(owed)
            }, "the real file uploaded after the restart: \(rig.logTail(10))")
            #expect(try await rig.backendListing().filter(FinderHelperFiles.matches) == [])

            await monitor.stop()
            await rig.ejectAndWait()
            #expect(await rig.phase() == .unmounted(lastKnownPending: 0))
            let freed = try await janitor.reclaim(MountRig.id)
            #expect(freed > 0, "the cache was given back")
            try await rig.mountAndWait()
            #expect(await Self.queuedHelpers(rig) == [], "the helper files went with the cache")
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "._probe").path))
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: ".DS_Store").path))
            #expect(try await rig.backendListing().filter(FinderHelperFiles.matches) == [])
            await rig.ejectAndWait()
        }
    }

    /// Requirement: never delete anything on the storage. Helper files already in the backend are hidden from the
    /// mount by the excludes; Finder-style writes of the same names through the mount make new local files, which
    /// are held back. The backend's own copies must still be there, unchanged, after write-back and an eject that
    /// waited. Also probe (f): plain `cp` of a file carrying extended attributes lands intact and no `._` file
    /// reaches the storage. The mount refuses extended attributes (EPERM, with or without the excludes and the
    /// hold), so `cp` may report that it could not copy them; its exit status is printed, not asserted.
    @Test(.requiresRclone) func preexistingHelperFilesSurviveAndACopyWithAttributesUploadsNoHelperFile() async throws {
        try await MountRig.with("i3a-sidecar-old") { rig in
            let folder = rig.backing.appending(path: "old", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let originals = ["old/.DS_Store": Data("remote view settings".utf8),
                             "old/._z": Data("remote appledouble".utf8),
                             ".DS_Store": Data("remote root view settings".utf8)]
            for (name, data) in originals { try data.write(to: rig.backing.appending(path: name)) }
            try Data("z".utf8).write(to: folder.appending(path: "z"))

            try await rig.mountAndWait()
            let monitor = await Self.startMonitor(rig)
            let listing = try FileManager.default.contentsOfDirectory(atPath: rig.point.appending(path: "old").path)
            #expect(listing == ["z"], "the excludes hide the backend's helper files: \(listing)")
            var written = 0
            for name in originals.keys.sorted() {
                do {
                    try await Self.finderWrite(Data("finder write".utf8), to: rig.point.appending(path: name))
                    written += 1
                } catch {
                    print("I3a sidecar old: the mount refused to create \(name): \(error)")
                    let log = (try? String(contentsOf: rig.paths.logFile(for: MountRig.id), encoding: .utf8)) ?? ""
                    for line in log.split(separator: "\n") where line.contains("._z") { print("DIAG \(line.suffix(300))") }
                }
            }
            #expect(written >= 2, "Finder-style writes of the hidden names")
            #expect(await Self.allHeld(rig, count: written))

            let source = rig.scratch.appending(path: "tagged.txt")
            let payload = Data("a file with a tag\n".utf8)
            try payload.write(to: source)
            let tagged = try await rig.run("/usr/bin/xattr", ["-w", "user.flashdrive.probe", "hello", source.path])
            #expect(tagged.exitCode == 0)
            try FileManager.default.createDirectory(at: rig.point.appending(path: "f"), withIntermediateDirectories: true)
            let copied = try await rig.run("/bin/cp", [source.path, rig.point.appending(path: "f").path + "/"])
            print("I3a sidecar cp: exit \(copied.exitCode), stderr: \(String(decoding: copied.stderr, as: UTF8.self))")

            try await Task.sleep(for: .seconds(35))   // past the 30 s write-back
            #expect(await rig.eventually(within: 30) { await Self.queuedOthers(rig) == 0 })
            let listed = try await rig.backendListing()
            print("I3a sidecar old: rclone lsf -R of the backend: \(listed)")
            #expect(MountRig.sha256(rig.backing.appending(path: "f/tagged.txt")) == MountRig.sha256(payload),
                    "the copy landed intact: \(listed)")
            #expect(Set(listed.filter(FinderHelperFiles.matches)) == Set(originals.keys), "only the originals: \(listed)")
            for (name, data) in originals {
                #expect((try? Data(contentsOf: rig.backing.appending(path: name))) == data, "\(name) after write-back")
            }
            await monitor.stop()
            await rig.ejectAndWait()
            for (name, data) in originals {
                #expect((try? Data(contentsOf: rig.backing.appending(path: name))) == data, "\(name) after the eject")
            }
        }
    }

    /// Writes a helper file through the mount as Finder would. Over NFS, writing a name hidden on the backend now and
    /// then fails with ENOENT for a few seconds; Finder shrugs that off, so this tries for up to about 10 s.
    static func finderWrite(_ data: Data, to url: URL) async throws {
        for attempt in 1...20 {
            do {
                try data.write(to: url)
                if attempt > 1 { print("I3a sidecar: writing \(url.lastPathComponent) took \(attempt) attempts") }
                return
            } catch where attempt < 20 {
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// The app's poll, as `CompositionServices.live` wires it.
    static func startMonitor(_ rig: MountRig) async -> ActivityMonitor {
        let monitor = ActivityMonitor(mounts: rig.manager, paths: rig.paths, fs: rig.fs, clock: SystemClock())
        await monitor.start()
        return monitor
    }

    /// The helper files rclone has queued (nil when the queue cannot be read).
    static func queuedHelpers(_ rig: MountRig) async -> [QueueItem]? {
        guard let queue = try? await rig.manager.rcClient(for: MountRig.id)?.vfsQueue() else { return nil }
        return queue.filter { FinderHelperFiles.matches($0.name) }
    }

    /// How many other files rclone has queued (nil when the queue cannot be read).
    static func queuedOthers(_ rig: MountRig) async -> Int? {
        guard let queue = try? await rig.manager.rcClient(for: MountRig.id)?.vfsQueue() else { return nil }
        return queue.filter { !FinderHelperFiles.matches($0.name) }.count
    }

    /// Within 15 s, exactly `count` helper files are queued and every one is held (far-future expiry).
    static func allHeld(_ rig: MountRig, count: Int) async -> Bool {
        await rig.eventually(within: 15) {
            guard let helpers = await queuedHelpers(rig) else { return false }
            return helpers.count == count && helpers.allSatisfy { $0.expiry > FinderHelperFiles.heldAbove }
        }
    }
}

/// I6 (R2, R3): folders appear in the backing folder at once; copied files are byte-identical there after the
/// write-back delay. Also guards the `<id>:` trap: the mount must show the remote's folder, not rclone's working
/// directory.
@Suite("I6 folders and files reach the backing folder")
struct MountFoldersAndFilesIntegrationTests {
    @Test(.requiresRclone) func foldersAtOnceAndFilesByteIdentical() async throws {
        try await MountRig.with("i6") { rig in
            try Data("marker".utf8).write(to: rig.backing.appending(path: "backing-marker.txt"))
            try await rig.mountAndWait()
            let files = FileManager.default
            let shown = Set(try files.contentsOfDirectory(atPath: rig.point.path))
            #expect(shown == ["backing-marker.txt"], "the mount shows the backing folder: \(shown)")
            let cwd = Set((try? files.contentsOfDirectory(atPath: files.currentDirectoryPath)) ?? [])
            #expect(shown.isDisjoint(with: cwd.subtracting(["backing-marker.txt"])), "not the working directory")

            try files.createDirectory(at: rig.point.appending(path: "Fresh"), withIntermediateDirectories: false)
            #expect(rig.fs.isDirectory(rig.backing.appending(path: "Fresh")), "R2: a new folder at once")
            try files.createDirectory(at: rig.point.appending(path: "a/b/c"), withIntermediateDirectories: true)
            #expect(rig.fs.isDirectory(rig.backing.appending(path: "a/b/c")), "R2: a nested folder at once")

            let top = MountRig.randomData(1024 * 1024)
            let inner = MountRig.randomData(300 * 1024 + 7)
            try top.write(to: rig.point.appending(path: "copied.bin"))
            try inner.write(to: rig.point.appending(path: "Fresh/inner.bin"))
            try await Task.sleep(for: .seconds(33))   // the 30 s route-a write-back (§4.6) plus a margin
            let landed = await rig.eventually(within: 30) {
                await rig.queueCount() == 0
                    && MountRig.sha256(rig.backing.appending(path: "copied.bin")) == MountRig.sha256(top)
                    && MountRig.sha256(rig.backing.appending(path: "Fresh/inner.bin")) == MountRig.sha256(inner)
            }
            #expect(landed, "R3: both files byte-identical in the backing folder: \(rig.logTail(10))")
        }
    }
}

/// A loopback TCP listener holding a port, so rclone's `--rc-addr` bind fails.
final class TakenPort: Sendable {
    let port: UInt16
    private let socket: Int32

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard fd >= 0, bound == 0, Darwin.listen(fd, 1) == 0 else { throw POSIXError(.EADDRINUSE) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        socket = fd
        port = UInt16(bigEndian: addr.sin_port)
    }

    func close() { _ = Darwin.close(socket) }
}

/// Hands out `port` once, then real free ports.
final class FirstTaken: PortAllocating {
    private let first: Mutex<UInt16?>
    private let real = LoopbackPortAllocator()
    init(port: UInt16) { first = Mutex(port) }
    func freeLoopbackPort() throws -> UInt16 {
        if let port = first.withLock({ value -> UInt16? in defer { value = nil }; return value }) { return port }
        return try real.freeLoopbackPort()
    }
}
