import Foundation
import Testing
@testable import FlashDriveCore

// MountPointGuard (01-architecture.md §3.5, F5): create a missing folder, refuse a file or a non-empty folder,
// clear a stale mount with /sbin/umount then diskutil unmount force.

private let root = URL(fileURLWithPath: "/Users/tester/FlashDrive", isDirectory: true)
private let point = root.appending(path: "My Drive", directoryHint: .isDirectory)
private let umount = URL(fileURLWithPath: "/sbin/umount")
private let diskutil = URL(fileURLWithPath: "/usr/sbin/diskutil")
private let staleEntry = MountEntry(mountedOn: point, from: "localhost:/fd1", fsTypeName: "nfs")

private func exit(_ code: Int32) -> FakeProcessRunner.Response {
    .result(ProcessResult(exitCode: code, stdout: Data(), stderr: Data("busy\n".utf8)))
}

@Suite("MountPointGuard")
struct MountPointGuardTests {
    let fs = FakeFileSystem()
    let runner = FakeProcessRunner()
    var guardian: MountPointGuard { MountPointGuard(fs: fs, runner: runner) }

    /// A command that really clears the fake mount, like the real one.
    private func clears(_ code: Int32 = 0) -> FakeProcessRunner.Response {
        let filesystem = fs
        return .process { [filesystem] in
            filesystem.removeMount(at: point)
            return FakeRunningProcess(exitCode: code)
        }
    }

    private func problem(_ result: Result<Void, Prerequisite>) -> Prerequisite? {
        if case .failure(let found) = result { return found }
        return nil
    }

    private func ok(_ result: Result<Void, Prerequisite>) -> Bool {
        if case .success = result { return true }
        return false
    }

    @Test func missingFolderAndParentAreCreated() async {
        #expect(ok(await guardian.check(point)))
        #expect(fs.isDirectory(point))
        #expect(runner.recorded.isEmpty)
    }

    @Test func emptyFolderPasses() async {
        fs.addDirectory(point)
        #expect(ok(await guardian.check(point)))
    }

    @Test func finderMetadataAloneDoesNotCount() async {
        fs.addFile(point.appending(path: ".DS_Store"))
        #expect(ok(await guardian.check(point)))
    }

    @Test func nonEmptyFolderIsRefused() async {
        fs.addFile(point.appending(path: "notes.txt"))
        #expect(problem(await guardian.check(point)) == .mountPointNotEmpty(point))
    }

    @Test func hiddenFilesStillCount() async {
        fs.addFile(point.appending(path: ".secret"))
        #expect(problem(await guardian.check(point)) == .mountPointNotEmpty(point))
    }

    @Test func aFileIsRefused() async {
        fs.addFile(point)
        #expect(problem(await guardian.check(point)) == .mountPointIsFile(point))
    }

    @Test func aFolderThatCannotBeCreatedIsRefused() async {
        // e.g. a file where the parent folder should be, or no permission.
        fs.setFailure(CocoaError(.fileWriteNoPermission), for: point)
        guard case .mountPointUnavailable(let url, let detail) = problem(await guardian.check(point)) else {
            Issue.record("expected mountPointUnavailable")
            return
        }
        #expect(url == point)
        #expect(!detail.isEmpty)
    }

    @Test func staleMountIsClearedWithUmountFirst() async {
        fs.addDirectory(point)
        fs.addMount(staleEntry)
        runner.on(umount, respond: clears())
        #expect(ok(await guardian.check(point)))
        #expect(runner.recorded.map(\.executable) == [umount])
        #expect(runner.recorded.first?.arguments == [point.path])
        #expect(fs.mountEntry(at: point) == nil)
    }

    @Test func diskutilForceIsTheFallback() async {
        fs.addDirectory(point)
        fs.addMount(staleEntry)
        runner.on(umount, respond: exit(1))
        runner.on(diskutil, respond: clears())
        #expect(ok(await guardian.check(point)))
        #expect(runner.recorded.map(\.executable) == [umount, diskutil])
        #expect(runner.recorded.last?.arguments == ["unmount", "force", point.path])
    }

    @Test func aThrowingUmountFallsThroughToDiskutil() async {
        fs.addDirectory(point)
        fs.addMount(staleEntry)
        runner.on(umount, respond: .failure(.timedOut))
        runner.on(diskutil, respond: clears())
        #expect(ok(await guardian.check(point)))
    }

    @Test func bothFailingBlocksWithStaleMountNotCleared() async {
        fs.addDirectory(point)
        fs.addMount(staleEntry)
        runner.on(umount, respond: exit(1))
        runner.on(diskutil, respond: exit(1))
        #expect(problem(await guardian.check(point)) == .staleMountNotCleared(point))
    }

    @Test func exitZeroIsNotTrustedWhileTheEntryRemains() async {
        fs.addDirectory(point)
        fs.addMount(staleEntry)
        runner.on(umount, respond: exit(0))
        runner.on(diskutil, respond: exit(0))
        #expect(await guardian.clearStale(point) == false)
    }

    @Test func clearStaleWithNothingMountedRunsNothing() async {
        #expect(await guardian.clearStale(point))
        #expect(runner.recorded.isEmpty)
    }

    @Test func folderLeftNonEmptyAfterClearingIsStillRefused() async {
        fs.addFile(point.appending(path: "left.txt"))
        fs.addMount(staleEntry)
        runner.on(umount, respond: clears())
        #expect(problem(await guardian.check(point)) == .mountPointNotEmpty(point))
    }
}
