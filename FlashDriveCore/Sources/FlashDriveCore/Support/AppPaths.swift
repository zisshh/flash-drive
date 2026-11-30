import Foundation

extension AppPaths {
    /// The standard layout (01-architecture.md §3.0, §4.3). The VFS cache lives in Application Support,
    /// not ~/Library/Caches, because it holds not-yet-uploaded writes.
    public static func standard(home: URL, bundleID: String = "com.example.flashdrive") -> AppPaths {
        let library = home.appending(path: "Library", directoryHint: .isDirectory)
        let support = library
            .appending(path: "Application Support", directoryHint: .isDirectory)
            .appending(path: bundleID, directoryHint: .isDirectory)
        return AppPaths(
            appSupport: support,
            remotesDir: support.appending(path: "remotes", directoryHint: .isDirectory),
            remotesIndex: support.appending(path: "remotes.json", directoryHint: .notDirectory),
            settingsFile: support.appending(path: "settings.json", directoryHint: .notDirectory),
            cacheDir: support.appending(path: "vfs-cache", directoryHint: .isDirectory),
            runDir: support.appending(path: "run", directoryHint: .isDirectory),
            logsDir: library
                .appending(path: "Logs", directoryHint: .isDirectory)
                .appending(path: bundleID, directoryHint: .isDirectory)
        )
    }

    /// `remotes/<id>.conf`: the remote's own (encrypted) rclone config file.
    public func configFile(for id: RemoteID) -> URL {
        remotesDir.appending(path: "\(id).conf", directoryHint: .notDirectory)
    }

    /// `<logsDir>/<id>.log`: rclone's JSON log for that remote's mount.
    public func logFile(for id: RemoteID) -> URL {
        logsDir.appending(path: "\(id).log", directoryHint: .notDirectory)
    }

    /// `cache-reports/`: what each remote's mount last reported about its cache (`CacheReportStore`). Outside
    /// `cacheDir` on purpose, so no cache clear can take it with it.
    var cacheReportsDir: URL {
        appSupport.appending(path: "cache-reports", directoryHint: .isDirectory)
    }

    /// `run/<id>.json`: pid and rc endpoint of a live mount, for orphan cleanup.
    public func runFile(for id: RemoteID) -> URL {
        runDir.appending(path: "\(id).json", directoryHint: .notDirectory)
    }
}
