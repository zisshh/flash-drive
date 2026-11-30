import Foundation
import Testing
@testable import FlashDriveCore

// MountManager.adoptOrCleanOrphans (F15): a crashed run's record is cleaned, never adopted. Uses MountHarness.

private let paths = AppPaths.standard(home: URL(fileURLWithPath: "/Users/tester", isDirectory: true))
private let rclone = FakeRcloneLocator.official.url

@Suite("MountManager orphans (F15)")
struct MountManagerOrphanTests {
    private func orphan(_ h: MountHarness, pid: Int32, exe: String = rclone.path) throws {
        try RunRecordStore(directory: paths.runDir, fs: h.fs).write(RunRecord(
            remoteID: "fd1", pid: pid, rcPort: 59_999, rcUser: "u", rcPassword: "p", rcloneExecutable: exe,
            mountPoint: h.point().path, route: .nfsmount, startedAt: FakeClock.epoch))
    }

    @Test func aLiveOrphanIsQuitThenItsStaleMountCleared() async throws {
        let h = MountHarness()
        try orphan(h, pid: 900)
        h.inspector.add(pid: 900, executable: rclone.path)
        h.fs.addMount(MountEntry(mountedOn: h.point(), from: "x", fsTypeName: "nfs"))
        let manager = h.manager
        let done = Task { await manager.adoptOrCleanOrphans() }
        await h.settle()
        #expect(h.rc.calls.contains(.quit))
        h.inspector.kill(900)
        await h.pass(1)
        await done.value
        #expect(h.inspector.signals.isEmpty, "core/quit worked, no signal needed")
        #expect(h.fs.mountEntry(at: h.point()) == nil)
        #expect(RunRecordStore(directory: paths.runDir, fs: h.fs).all().isEmpty)
    }

    @Test func anOrphanThatIgnoresQuitGetsTermThenKill() async throws {
        let h = MountHarness()
        try orphan(h, pid: 901)
        h.inspector.add(pid: 901, executable: rclone.path, diesOn: [9])
        h.rc.configure { $0.quitError = .unreachable }
        let manager = h.manager
        let done = Task { await manager.adoptOrCleanOrphans() }
        await h.pass(16, step: 0.5)
        await done.value
        #expect(h.inspector.signals.map(\.signal) == [.terminate, .kill])
        #expect(!h.inspector.isAlive(901))
    }

    @Test func aDeadOrForeignPidIsNeverSignalled() async throws {
        let h = MountHarness()
        try orphan(h, pid: 902)
        h.inspector.add(pid: 902, executable: "/usr/bin/some-other-tool")
        await h.manager.adoptOrCleanOrphans()
        try orphan(h, pid: 903)
        await h.manager.adoptOrCleanOrphans()
        #expect(h.inspector.signals.isEmpty)
        #expect(!h.rc.calls.contains(.quit))
        #expect(h.inspector.isAlive(902))
        #expect(RunRecordStore(directory: paths.runDir, fs: h.fs).all().isEmpty)
    }
}
