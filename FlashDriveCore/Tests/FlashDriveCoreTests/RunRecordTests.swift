import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// A scripted `ProcessInspecting` for S4 tests: pids are alive until `kill(_:)` or a delivered signal ends them.
final class FakeProcessInspector: ProcessInspecting {
    struct Proc {
        var executable: String
        /// Signals that end the process when delivered.
        var diesOn: Set<Int32>
    }

    private struct State {
        var procs: [Int32: Proc] = [:]
        var signals: [(pid: Int32, signal: ProcessSignal)] = []
    }

    private let state = Mutex(State())

    init() {}

    func add(pid: Int32, executable: String, diesOn: Set<Int32> = [15, 9]) {
        state.withLock { $0.procs[pid] = Proc(executable: executable, diesOn: diesOn) }
    }

    func kill(_ pid: Int32) {
        state.withLock { _ = $0.procs.removeValue(forKey: pid) }
    }

    var signals: [(pid: Int32, signal: ProcessSignal)] { state.withLock { $0.signals } }

    func isAlive(_ pid: Int32) -> Bool { state.withLock { $0.procs[pid] != nil } }

    func executablePath(of pid: Int32) -> String? { state.withLock { $0.procs[pid]?.executable } }

    func signal(_ pid: Int32, _ signal: ProcessSignal) -> Bool {
        state.withLock { s in
            guard let proc = s.procs[pid] else { return false }
            s.signals.append((pid, signal))
            if proc.diesOn.contains(signal.rawValue) { s.procs[pid] = nil }
            return true
        }
    }
}

private let runDir = URL(fileURLWithPath: "/Users/tester/Library/Application Support/FlashDrive/run", isDirectory: true)

private func record(_ id: RemoteID, pid: Int32 = 4242) -> RunRecord {
    RunRecord(remoteID: id, pid: pid, rcPort: 50_111, rcUser: "user0123456789ab", rcPassword: "pw" + String(repeating: "x", count: 30),
              rcloneExecutable: "/Applications/FlashDrive.app/Contents/Helpers/rclone",
              mountPoint: "/Users/tester/FlashDrive/My Drive", route: .nfsmount,
              startedAt: Date(timeIntervalSince1970: 1_800_000_000))
}

@Suite("RunRecord")
struct RunRecordTests {
    let fs = FakeFileSystem()
    var store: RunRecordStore { RunRecordStore(directory: runDir, fs: fs) }

    @Test func writeThenReadRoundTripsWithOwnerOnlyMode() throws {
        try store.write(record("fd1"))
        let file = runDir.appending(path: "fd1.json")
        #expect(fs.node(file)?.posixPermissions == 0o600)
        #expect(store.read("fd1") == record("fd1"))
        #expect(store.all() == [record("fd1")])
    }

    @Test func allSkipsUnreadableAndForeignFiles() throws {
        try store.write(record("a", pid: 1))
        try store.write(record("b", pid: 2))
        fs.addFile(runDir.appending(path: "broken.json"), data: Data("{nope".utf8))
        fs.addFile(runDir.appending(path: "notes.txt"), data: Data("x".utf8))
        #expect(store.all().map(\.remoteID) == ["a", "b"])
        #expect(store.unreadable() == [runDir.appending(path: "broken.json")])
    }

    @Test func allIsEmptyWhenTheDirectoryIsMissing() {
        #expect(store.all().isEmpty)
    }

    @Test func deleteRemovesTheRecordAndIgnoresAMissingOne() throws {
        try store.write(record("fd1"))
        store.delete("fd1")
        store.delete("fd1")
        #expect(store.read("fd1") == nil)
        #expect(fs.node(runDir.appending(path: "fd1.json")) == nil)
    }

    @Test func recordKeepsEndpoint() {
        let endpoint = record("fd1").endpoint
        #expect(endpoint == RcEndpoint(port: 50_111, user: "user0123456789ab", password: "pw" + String(repeating: "x", count: 30)))
    }
}

@Suite("SystemProcessInspector")
struct SystemProcessInspectorTests {
    let inspector = SystemProcessInspector()

    @Test func ourOwnProcessIsAliveWithAnExecutablePath() throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        #expect(inspector.isAlive(pid))
        let path = try #require(inspector.executablePath(of: pid))
        #expect(path.hasPrefix("/"))
        #expect(FileManager.default.isExecutableFile(atPath: path))
    }

    @Test func aPidThatCannotExistIsNotAlive() {
        #expect(!inspector.isAlive(Int32.max))
        #expect(inspector.executablePath(of: Int32.max) == nil)
        #expect(!inspector.signal(Int32.max, .terminate))
        #expect(!inspector.isAlive(0))
        #expect(!inspector.isAlive(-1))
    }

    @Test func launchdIsAliveButNotOurs() {
        // pid 1 belongs to root: kill(1, 0) fails with EPERM, which still means alive.
        #expect(inspector.isAlive(1))
    }
}
