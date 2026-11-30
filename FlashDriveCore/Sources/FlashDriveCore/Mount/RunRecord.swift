import Darwin
import Foundation

/// `run/<id>.json`, written once the mount process has launched and removed when it exits (01-architecture.md
/// §3.5 `writeRunRecord`/`deleteRunRecord`). At the next app launch `adoptOrCleanOrphans()` reads it to find an
/// rclone left behind by a crash (F15). Mode 0600: it holds the per-launch rc password (§5.5 table).
public struct RunRecord: Codable, Equatable, Sendable {
    public var remoteID: RemoteID
    public var pid: Int32
    public var rcPort: UInt16
    public var rcUser: String
    public var rcPassword: String
    /// The rclone binary that was launched; an orphan is only ours if its pid still runs this path.
    public var rcloneExecutable: String
    public var mountPoint: String
    public var route: MountRoute
    public var startedAt: Date

    public init(remoteID: RemoteID, pid: Int32, rcPort: UInt16, rcUser: String, rcPassword: String,
                rcloneExecutable: String, mountPoint: String, route: MountRoute, startedAt: Date) {
        self.remoteID = remoteID
        self.pid = pid
        self.rcPort = rcPort
        self.rcUser = rcUser
        self.rcPassword = rcPassword
        self.rcloneExecutable = rcloneExecutable
        self.mountPoint = mountPoint
        self.route = route
        self.startedAt = startedAt
    }

    /// The stored rc endpoint, for `core/quit` on an orphan.
    public var endpoint: RcEndpoint { RcEndpoint(port: rcPort, user: rcUser, password: rcPassword) }
}

/// Reads and writes `RunRecord`s in `AppPaths.runDir`, through `FileSystemProbing`.
public struct RunRecordStore: Sendable {
    public let directory: URL
    let fs: any FileSystemProbing

    public init(directory: URL, fs: any FileSystemProbing) {
        self.directory = directory
        self.fs = fs
    }

    func file(_ id: RemoteID) -> URL {
        directory.appending(path: "\(id).json", directoryHint: .notDirectory)
    }

    public func write(_ record: RunRecord) throws {
        if !fs.isDirectory(directory) { try fs.createDirectory(directory) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try fs.writeFile(try encoder.encode(record), to: file(record.remoteID), posixPermissions: 0o600)
    }

    public func read(_ id: RemoteID) -> RunRecord? {
        decode(file(id))
    }

    /// Every readable record, sorted by remote ID. Files that are not `*.json` are ignored.
    public func all() -> [RunRecord] {
        jsonFiles().compactMap(decode).sorted { $0.remoteID < $1.remoteID }
    }

    /// `*.json` files that do not decode (a crash mid-write cannot cause this: writes are atomic; but a
    /// downgrade could). The manager removes them.
    public func unreadable() -> [URL] {
        jsonFiles().filter { decode($0) == nil }
    }

    /// Removes the record; a missing one is fine.
    public func delete(_ id: RemoteID) {
        try? fs.removeItem(file(id))
    }

    func jsonFiles() -> [URL] {
        ((try? fs.contentsOfDirectory(directory)) ?? []).filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func decode(_ url: URL) -> RunRecord? {
        guard let data = try? fs.readFile(url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(RunRecord.self, from: data)
    }
}

/// Asks about processes by pid, for orphans that FlashDrive did not launch in this session (F15). A
/// `RunningProcess` only exists for children of this process, so orphan cleanup needs this instead.
public protocol ProcessInspecting: Sendable {
    /// True if a process with this pid exists, even one we may not signal.
    func isAlive(_ pid: Int32) -> Bool
    /// The absolute path of the pid's executable, or nil if the pid is gone or not readable.
    func executablePath(of pid: Int32) -> String?
    /// Sends a signal; false if the pid is gone or not ours.
    func signal(_ pid: Int32, _ signal: ProcessSignal) -> Bool
}

/// `kill(2)` and `proc_pidpath(3)`.
public struct SystemProcessInspector: ProcessInspecting {
    public init() {}

    public func isAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return Darwin.kill(pid, 0) == 0 || errno == EPERM
    }

    public func executablePath(of pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public func signal(_ pid: Int32, _ signal: ProcessSignal) -> Bool {
        guard pid > 0 else { return false }
        return Darwin.kill(pid, signal.rawValue) == 0
    }
}
