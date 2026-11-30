import Darwin
import Foundation
import Testing
@testable import FlashDriveCore

/// I3 (01-architecture.md §8.2): MountManager end to end on a FUSE route with a named `local` remote. Needs FUSE-T
/// with its extension on (`scripts/integration.sh --fuse`); skipped everywhere else, so nothing is mounted.
/// The real FuseRuntimeDetector and route rule pick the route; nfsmount fallback is off so a FUSE route is proved.
@Suite("I3 MountManager on a FUSE route", .serialized)
struct MountLocalIntegrationTests {
    static let fuseTInstalled = FileManager.default.fileExists(atPath: FuseRuntimeDetector.fuseTLibrary.path)

    @Test(.enabled(if: fuseTInstalled, "no FUSE-T runtime installed"), .requiresFuse)
    func mountWriteQueueEjectThenKillAndResume() async throws {
        let scratchHome = try MountRig.scratchDirectory("i3-detect")
        defer { try? FileManager.default.removeItem(at: scratchHome) }   // only the detector's home; nothing mounts here
        let detector = FuseRuntimeDetector(runner: SystemProcessRunner(), fs: LocalFileSystem(), home: scratchHome)
        try await MountRig.with("i3", detector: detector, nfsFallback: false) { rig in
            try await rig.mountAndWait()
            let status = await rig.manager.statuses()[MountRig.id]
            let entry = try #require(rig.fs.mountEntry(at: rig.point))
            print("I3: route \(String(describing: status?.route)) f_fstypename \(entry.fsTypeName)")
            #expect(status?.route != .nfsmount)

            let payload = MountRig.randomData(256 * 1024)
            try payload.write(to: rig.point.appending(path: "hello.bin"))
            #expect(await rig.eventually(within: 5) { (await rig.queueCount() ?? 0) > 0 }, "vfs/queue is non-empty")
            let stats = try #require(try await rig.rc().vfsStats().diskCache)
            let cacheRoot = rig.paths.cacheDir.path + "/"   // already a real path (MountRig.scratchDirectory)
            #expect(stats.path.hasPrefix(cacheRoot) && stats.pathMeta.hasPrefix(cacheRoot))
            await rig.ejectAndWait()
            #expect(MountRig.sha256(rig.backing.appending(path: "hello.bin")) == MountRig.sha256(payload))

            try await rig.mountAndWait()
            let pending = MountRig.randomData(256 * 1024)
            try pending.write(to: rig.point.appending(path: "pending.bin"))
            #expect(await rig.eventually(within: 5) { (await rig.queueCount() ?? 0) > 0 })
            let first = try #require(rig.runRecord?.pid)
            #expect(Darwin.kill(first, SIGKILL) == 0)
            await rig.until("remounted after SIGKILL", within: 90) { $0 == .mounted(.healthy) }
            await rig.ejectAndWait()
            #expect(MountRig.sha256(rig.backing.appending(path: "pending.bin")) == MountRig.sha256(pending),
                    "the upload resumed after the remount")
        }
    }
}
