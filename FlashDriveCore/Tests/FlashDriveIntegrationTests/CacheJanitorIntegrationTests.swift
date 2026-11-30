import Foundation
import Testing
@testable import FlashDriveCore

/// S8's extension of I3a/I3 (01-architecture.md §8.2, §9 S8): against a REAL mount of a NAMED `local` remote
/// (never `alias` or `:local:`, whose cache lands elsewhere under `vfs/`, §4.3), the folders `vfs/stats` reports
/// (`diskCache.path`, `pathMeta`) exist under `paths.cacheDir`, and `CacheJanitor.clear` removes what was cached in
/// them, then mounts again.
///
/// It runs on S4's `MountRig`: the real `MountManager` on route (a) (nfsmount needs no FUSE runtime, I3a) for the
/// rig's named `local` remote, with HOME, config, cache and mount root all inside a scratch folder.
/// Run with `scripts/integration.sh --filter CacheJanitorIntegration` (it also needs FLASHDRIVE_RCLONE).
@Suite("S8 CacheJanitor with a real mount", .serialized)
struct CacheJanitorIntegrationTests {
    @Test(.requiresRclone)
    func clearRemovesExactlyTheReportedFoldersOfANamedLocalRemote() async throws {
        try await MountRig.with("s8-janitor") { rig in
            let source = rig.backing
            try Data(repeating: 7, count: 256 * 1024).write(to: source.appending(path: "hello.bin"))
            try await rig.mountAndWait()

            let read = try Data(contentsOf: rig.point.appending(path: "hello.bin"))
            #expect(read.count == 256 * 1024)
            // Write through the mount so a file lands in the VFS cache (route (a) is `--vfs-cache-mode full` since
            // research 12, so the read above is cached for up to about a minute too; the written file is the check).
            let written = Data(repeating: 9, count: 128 * 1024)
            try written.write(to: rig.point.appending(path: "written.bin"))
            // `clear` refuses while uploads are pending; the uploaded copy stays cached (09 G3) until cleared.
            // Same rule as `clear`: the queue and both `vfs/stats` upload counters are 0.
            let started = Date()
            let settled = await rig.eventually(within: 90) {
                guard let disk = try? await rig.rc().vfsStats().diskCache else { return false }
                let queued = await rig.queueCount()
                return disk.uploadsQueued + disk.uploadsInProgress == 0 && queued == 0
                    && MountRig.sha256(source.appending(path: "written.bin")) == MountRig.sha256(written)
            }
            #expect(settled, "uploaded after the 30 s write-back: \(rig.logTail(10))")
            print("S8: the write was uploaded and settled after \(Int(Date().timeIntervalSince(started))) s")
            // A drained eject ends in `unmounted(lastKnownPending:)` with the count of the supervisor's last 5 s health
            // poll, which may predate the upload's end; `clear` then refuses. Let one poll see the settled queue.
            try await Task.sleep(for: .seconds(6))

            let rc = try await rig.rc()
            let disk = try #require(try await rc.vfsStats().diskCache)
            let local = LocalFileSystem()
            #expect(CacheJanitor.validated(disk.path, cacheDir: rig.paths.cacheDir, fs: local) != nil)
            #expect(CacheJanitor.validated(disk.pathMeta, cacheDir: rig.paths.cacheDir, fs: local) != nil)
            #expect(FileManager.default.fileExists(atPath: disk.path))
            #expect(FileManager.default.fileExists(atPath: disk.pathMeta))
            let cachedCopy = URL(fileURLWithPath: disk.path).appending(path: "written.bin").path
            #expect(FileManager.default.fileExists(atPath: cachedCopy))

            let janitor = CacheJanitor(mounts: rig.manager, paths: rig.paths, fs: rig.fs)
            try await janitor.clear(MountRig.id)

            // The remount may recreate the folders empty; what was cached in them is gone, the source is untouched.
            #expect(!FileManager.default.fileExists(atPath: cachedCopy))
            #expect(FileManager.default.fileExists(atPath: source.appending(path: "hello.bin").path))
            #expect(MountRig.sha256(source.appending(path: "written.bin")) == MountRig.sha256(written))
            await rig.until("mounted again after clearing", within: 30) { $0 == .mounted(.healthy) }
        }
    }
}
