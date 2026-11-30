import Foundation

/// Gets `<mountRoot>/<displayName>` ready before every launch (01-architecture.md §3.5, F5). It runs inside
/// `checkPrerequisites`, when no rclone of ours is running for the remote, so any mount-table entry found there
/// is stale.
///
/// The mount table is checked FIRST, through `mountEntry(at:)` only: a stat into a dead NFS volume can hang.
/// We never pass `--allow-non-empty` [R1], so a non-empty folder is refused, and the folder must exist because
/// a missing one makes nfsmount exit 1 with `exit status 66` (06 §6 item 3).
public struct MountPointGuard: Sendable {
    static let umount = URL(fileURLWithPath: "/sbin/umount")
    static let diskutil = URL(fileURLWithPath: "/usr/sbin/diskutil")
    static let commandTimeout: Duration = .seconds(15)
    /// Finder writes this into any folder it shows; mounting over it hides nothing of the user's.
    static let ignoredNames: Set<String> = [".DS_Store"]

    let fs: any FileSystemProbing
    let runner: any ProcessRunning

    public init(fs: any FileSystemProbing, runner: any ProcessRunning) {
        self.fs = fs
        self.runner = runner
    }

    public func check(_ url: URL) async -> Result<Void, Prerequisite> {
        if fs.mountEntry(at: url) != nil, await !clearStale(url) {
            return .failure(.staleMountNotCleared(url))
        }
        if fs.exists(url) {
            guard fs.isDirectory(url) else { return .failure(.mountPointIsFile(url)) }
            let contents = (try? fs.contentsOfDirectory(url)) ?? []
            if contents.contains(where: { !Self.ignoredNames.contains($0.lastPathComponent) }) {
                return .failure(.mountPointNotEmpty(url))
            }
            return .success(())
        }
        do {
            try fs.createDirectory(url)
        } catch {
            // Something in the way (a file where a parent folder should be, or no permission).
            return .failure(.mountPointUnavailable(url, detail: Redactor.redact(String(describing: error))))
        }
        return .success(())
    }

    /// `/sbin/umount <url>`, then `/usr/sbin/diskutil unmount force <url>`. True once the mount table no longer
    /// lists `url`; an exit status alone is not trusted.
    public func clearStale(_ url: URL) async -> Bool {
        guard fs.mountEntry(at: url) != nil else { return true }
        let commands: [(URL, [String])] = [(Self.umount, [url.path]), (Self.diskutil, ["unmount", "force", url.path])]
        for (executable, arguments) in commands {
            let spec = ProcessSpec(executable: executable, arguments: arguments,
                                   environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"])
            _ = try? await runner.run(spec, stdin: nil, timeout: Self.commandTimeout)
            if fs.mountEntry(at: url) == nil { return true }
        }
        return false
    }
}
