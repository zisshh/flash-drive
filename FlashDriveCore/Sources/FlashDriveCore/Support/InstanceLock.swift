import Darwin
import Foundation
import Synchronization

/// One FlashDrive per user (F15): an exclusive `flock(2)` on `defaultFile(bundleID:)`, taken before anything can
/// start rclone (orphan cleanup, automatic mounts). Per user, not per home, so a second launch with another home
/// (a DEBUG trial with `FLASHDRIVE_HOME`) still only brings the first forward, as the bundle-ID check did. Two launches at the same moment cannot both get it; the
/// kernel drops it when the holder exits or crashes, so a stale file never blocks a launch. The descriptor is
/// opened close-on-exec, so no child (rclone above all) inherits it. The holder writes its pid into the file, so a
/// second launch can bring it to the front.
public final class InstanceLock: Sendable {
    public enum Outcome: Sendable {
        case acquired(InstanceLock)
        /// Another process holds the lock; `pid` is the one it wrote, if it could be read.
        case heldByAnother(pid: Int32?)
        /// The lock file could not be opened (no folder, no permission). Says nothing about another instance.
        case unavailable(String)
    }

    private let descriptor: Mutex<Int32>

    private init(descriptor: Int32) {
        self.descriptor = Mutex(descriptor)
    }

    deinit {
        release()
    }

    /// `<per-user cache folder>/<bundleID>.instance.lock`: the system's per-user folder (`confstr`
    /// `_CS_DARWIN_USER_CACHE_DIR`, under /var/folders), so it is the same for every home and every launch method,
    /// and never inside an application-support folder.
    public static func defaultFile(bundleID: String = "com.example.flashdrive") -> URL {
        let folder = userCacheFolder() ?? FileManager.default.temporaryDirectory
        return folder.appending(path: "\(bundleID).instance.lock", directoryHint: .notDirectory)
    }

    static func userCacheFolder() -> URL? {
        let size = confstr(_CS_DARWIN_USER_CACHE_DIR, nil, 0)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, size) > 0 else { return nil }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    public static func acquire(at url: URL) -> Outcome {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return .unavailable("cannot create \(url.deletingLastPathComponent().path): \(error.localizedDescription)")
        }
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .unavailable("cannot open \(url.path): \(String(cString: strerror(errno)))") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let failure = errno
            let holder = failure == EWOULDBLOCK ? readPID(fd) : nil
            close(fd)
            return failure == EWOULDBLOCK
                ? .heldByAnother(pid: holder)
                : .unavailable("cannot lock \(url.path): \(String(cString: strerror(failure)))")
        }
        let text = Array("\(getpid())\n".utf8)
        if ftruncate(fd, 0) == 0 { _ = text.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) } }
        return .acquired(InstanceLock(descriptor: fd))
    }

    /// Gives the lock up (idempotent). Normally it is held until the process exits.
    public func release() {
        descriptor.withLock { fd in
            guard fd >= 0 else { return }
            close(fd)
            fd = -1
        }
    }

    private static func readPID(_ fd: Int32) -> Int32? {
        var buffer = [UInt8](repeating: 0, count: 32)
        let count = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        guard count > 0 else { return nil }
        return Int32(String(decoding: buffer.prefix(count), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
