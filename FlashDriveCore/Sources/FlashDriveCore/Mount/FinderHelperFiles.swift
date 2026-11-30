import Foundation

/// Finder's hidden helper files: `.DS_Store` and AppleDouble `._*` files (01-architecture.md §4.6, F20).
///
/// On route a (rclone nfsmount) the `--exclude` flags only hide the ones already on the storage. New ones written
/// through the mount are queued and would upload like any file. So FlashDrive holds them back in rclone's upload
/// queue (`vfs/queue-set-expiry` far in the future) and never tells one to upload: they stay on this Mac, Finder
/// keeps reading them, and they are discarded with the cache once nothing else is waiting to upload
/// (`CacheJanitor.reclaim`). Nothing is ever removed, through the mount or on the storage.
///
/// The rule does not depend on the route: a kept cache (a Settings save that restarts the drive, *Quit anyway* or
/// *Eject anyway* with a real file owed, a crash) is reloaded by the next mount whatever its route, and rclone gives
/// each reloaded helper file a normal delay again. A FUSE route (which writes none itself) must hold them too.
///
/// Everything here is pure except `hold`, which only makes rc calls (bounded by the rc timeouts, never a file call).
/// There is no state: each reading holds whatever is back on a normal write-back delay.
public enum FinderHelperFiles {
    /// The one decision: the routes whose helper files are held back, and so are left out of every pending count the
    /// owner sees or waits on and out of the cache clean-up's pending check. Every route, and an unknown one: the
    /// cache outlives a route change (above). A new route must be decided here, and only here.
    public static func heldBack(on route: MountRoute?) -> Bool {
        switch route {
        case .nfsmount, .fuseTFSKit, .fuseTNFS, .macFUSEFSKit, nil: true
        }
    }

    /// The name rule: the last path component is `.DS_Store` or starts with `._`.
    public static func matches(_ name: String) -> Bool {
        let base = name.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? name
        return base == ".DS_Store" || base.hasPrefix("._")
    }

    /// The expiry a hold sets, in seconds from now: the same "far future" as `ActivityMonitor.postpone` [R3].
    static let holdExpiry: Double = 1e9

    /// A held item counts down from `holdExpiry` by one a second, so it stays above this for about 28 years. Below
    /// it, the item is waiting on a normal write-back delay again and is held again: rclone gives a held file a new
    /// delay when it is written again (Finder rewrote it), when it or its folder is renamed, and when it is reloaded
    /// from the cache after a restart.
    static let heldAbove: Double = 1e8

    /// The ids of `queue`'s helper files to hold now: not uploading and not already held. None on other routes.
    static func toHold(_ queue: [QueueItem], route: MountRoute?) -> [Int] {
        guard heldBack(on: route) else { return [] }
        return queue.filter { matches($0.name) && !$0.uploading && $0.expiry < heldAbove }.map(\.id)
    }

    /// Holds `queue`'s helper files back through `rc`; returns how many holds rclone accepted. A failed call changes
    /// nothing and is tried again at the next reading.
    @discardableResult
    static func hold(_ queue: [QueueItem], route: MountRoute?, rc: any RcClienting) async -> Int {
        var held = 0
        for id in toHold(queue, route: route) where (try? await rc.setQueueExpiry(id: id, expiry: holdExpiry)) != nil {
            held += 1
        }
        return held
    }

    /// The queue as the owner sees and waits on it: without helper files on the routes that hold them back.
    public static func visible(_ queue: [QueueItem], route: MountRoute?) -> [QueueItem] {
        heldBack(on: route) ? queue.filter { !matches($0.name) } : queue
    }

    /// Transfers without helper files, on the routes that hold them back.
    static func visible(_ transfers: [CoreStats.Transfer], route: MountRoute?) -> [CoreStats.Transfer] {
        heldBack(on: route) ? transfers.filter { !matches($0.name) } : transfers
    }

    /// `vfs/stats`' `uploadsQueued` and `uploadsInProgress` without the helper files `queue` holds (read after the
    /// stats, so every helper counted there is in it). Never below 0.
    static func counters(queued: Int, inProgress: Int, queue: [QueueItem],
                         route: MountRoute?) -> (queued: Int, inProgress: Int) {
        guard heldBack(on: route) else { return (queued, inProgress) }
        let helpers = queue.filter { matches($0.name) }
        let uploading = helpers.filter(\.uploading).count
        return (max(0, queued - (helpers.count - uploading)), max(0, inProgress - uploading))
    }

    /// Files still to upload: max(visible queue length, the adjusted counters), as the drains count them.
    static func pendingFiles(queue: [QueueItem], disk: VfsStats.DiskCache?, route: MountRoute?) -> Int {
        let counted = counters(queued: disk?.uploadsQueued ?? 0, inProgress: disk?.uploadsInProgress ?? 0,
                               queue: queue, route: route)
        return max(visible(queue, route: route).count, counted.queued + counted.inProgress)
    }
}
