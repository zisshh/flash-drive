import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

// MountManager.unmountAll returns only when nothing it started is still running. Uses MountHarness.

private let umount = URL(fileURLWithPath: "/sbin/umount")

@Suite("MountManager teardown")
struct MountTeardownTests {
    /// rclone exits on SIGTERM but its own unmount failed (seen under load: "failed to umount"), so the supervisor
    /// lands in `unmounted` and only then clears the stale entry. `unmountAll` must not return while that `umount`
    /// still runs: a quit, and the integration rig, would otherwise see the mount still there.
    @Test func unmountAllWaitsForTheStaleMountClearItStarted() async throws {
        let h = MountHarness()
        let child = try #require(await h.mountUp())
        let slow = FakeRunningProcess(pid: 4343)
        h.runner.on(umount, once: true, first: true, respond: .process { slow })
        let manager = h.manager
        let returned = Mutex(false)
        let done = Task {
            await manager.unmountAll(reason: .quit)
            returned.withLock { $0 = true }
        }
        await h.until(kind: "unmounted")
        await h.untilEffect("the stale-mount umount started") { h.runner.launched.contains { $0 === slow } }
        await h.pass(2)
        #expect(child.receivedSignals == [.terminate])
        #expect(h.fs.mountEntry(at: h.point()) != nil, "the entry is still there while umount runs")
        #expect(!returned.withLock { $0 }, "unmountAll returned while the stale-mount umount was still running")
        h.fs.removeMount(at: h.point())
        slow.exit(0)
        await done.value
        #expect(h.fs.mountEntry(at: h.point()) == nil)
    }
}
