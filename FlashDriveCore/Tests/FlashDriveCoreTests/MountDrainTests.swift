import Foundation
import Testing
@testable import FlashDriveCore

/// What a drained eject leaves in the phase, which the cache janitor (R4) relies on.
@Suite("Mount drain")
struct MountDrainTests {
    /// R4: a drain that reported progress and then emptied lands on unmounted(0), not on its last progress count
    /// (the cache janitor would otherwise keep the cache of a fully uploaded remote).
    @Test func aFinishedDrainLandsOnUnmountedWithNothingPending() async throws {
        let h = MountHarness()
        _ = try #require(await h.mountUp())
        let owed = QueueItem(name: "f1", id: 1, size: 1, expiry: 4, tries: 0, delay: 5, uploading: false)
        func stats(_ queued: Int) -> VfsStats {
            VfsStats(fs: "x", diskCache: .init(bytesUsed: 0, erroredFiles: 0, files: 0, outOfSpace: false, path: "/c",
                                               uploadsInProgress: 0, uploadsQueued: queued, pathMeta: "/m"))
        }
        h.rc.configure {
            $0.queue = [.success([owed]), .success([owed]), .success([])]
            $0.vfsStats = [.success(stats(1)), .success(stats(1)), .success(stats(0))]
        }
        await h.manager.eject("fd1", waitForUploads: true, reason: .user)
        await h.until(kind: "draining")
        await h.pass(3, step: 0.5)                   // progress 1 is reported, then the queue empties
        await h.until("unmounted with nothing pending") { $0 == .unmounted(lastKnownPending: 0) }
    }
}
