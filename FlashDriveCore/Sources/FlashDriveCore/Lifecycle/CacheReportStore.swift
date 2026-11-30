import Foundation

/// What a remote's own mount last reported about its cache in `vfs/stats` (R4, 09-cache-footprint.md item 7).
/// Persisted so the janitor can give the space back after the mount, and the app, are gone.
struct CacheReport: Codable, Equatable, Sendable {
    var remoteID: RemoteID
    /// `diskCache.path` and `diskCache.pathMeta`, exactly as rclone reported them (validated only when used).
    var path: String
    var pathMeta: String
    /// max(`vfs/queue` length, `uploadsQueued + uploadsInProgress`) at that report, Finder helper files left out
    /// where they are held back.
    var pendingUploads: Int
    /// true when the mount's route holds Finder helper files back (`FinderHelperFiles.heldBack(on:)`, every route):
    /// they never upload, so `CacheJanitor.reclaim` does not count them as pending. Absent (nil) in reports written
    /// before this field existed, which count them (the cache is kept, the safe direction).
    var helperFilesHeldBack: Bool?

    init(remoteID: RemoteID, path: String, pathMeta: String, pendingUploads: Int, helperFilesHeldBack: Bool? = nil) {
        self.remoteID = remoteID
        self.path = path
        self.pathMeta = pathMeta
        self.pendingUploads = pendingUploads
        self.helperFilesHeldBack = helperFilesHeldBack
    }

    /// A report from a mount on `route`.
    init(remoteID: RemoteID, path: String, pathMeta: String, pendingUploads: Int, route: MountRoute?) {
        self.init(remoteID: remoteID, path: path, pathMeta: pathMeta, pendingUploads: pendingUploads,
                  helperFilesHeldBack: FinderHelperFiles.heldBack(on: route) ? true : nil)
    }
}

/// `appSupport/cache-reports/<id>.json`, one small file per remote, mode 0600. It is NOT the run record
/// (`run/<id>.json`): that one is deleted when the process exits, and this one must outlive it.
/// Writers: `ActivityMonitor` (each poll, when the report changed) and `CacheJanitor` (`usage`, `clear`).
/// Reader: `CacheJanitor` (`usage` while unmounted, `reclaim`, `reclaimAll`).
struct CacheReportStore: Sendable {
    let directory: URL
    let fs: any FileSystemProbing

    init(paths: AppPaths, fs: any FileSystemProbing) {
        directory = paths.cacheReportsDir
        self.fs = fs
    }

    func write(_ report: CacheReport) throws {
        if !fs.isDirectory(directory) { try fs.createDirectory(directory) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try fs.writeFile(try encoder.encode(report), to: file(report.remoteID), posixPermissions: 0o600)
    }

    func read(_ id: RemoteID) -> CacheReport? {
        decode(file(id)).flatMap { $0.remoteID == id ? $0 : nil }
    }

    /// Every readable report, sorted by remote.
    func all() -> [CacheReport] {
        guard let entries = try? fs.contentsOfDirectory(directory) else { return [] }
        return entries.compactMap { url in
            decode(url).flatMap { $0.remoteID + ".json" == url.lastPathComponent ? $0 : nil }
        }
        .sorted { $0.remoteID < $1.remoteID }
    }

    private func file(_ id: RemoteID) -> URL {
        directory.appending(path: "\(id).json", directoryHint: .notDirectory)
    }

    private func decode(_ url: URL) -> CacheReport? {
        guard let data = try? fs.readFile(url) else { return nil }
        return try? JSONDecoder().decode(CacheReport.self, from: data)
    }
}
