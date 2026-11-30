// FROZEN CONTRACT (S0, revised by S0.1 = 01-architecture.md §13(b) Δ18–Δ19). Quit, clear-cache and system events, the S8 "Exposes" block (01-architecture.md §9, §7).
// Concrete types (owned by S8, Lifecycle/*):
//   public actor QuitCoordinator: QuitCoordinating { public init(mounts: any MountManaging, clock: any Clock) }
//   public actor CacheJanitor: CacheJanitoring {
//       public init(mounts: any MountManaging, paths: AppPaths, fs: any FileSystemProbing)
//   }
import Foundation

public enum SystemEvent: Equatable, Sendable {
    case willSleep, didWake, networkLost, networkRestored
}

public enum QuitDecision: Equatable, Sendable {
    case quitNow, confirm(pendingFiles: Int, pendingBytes: Int64)
}

public protocol QuitCoordinating: Sendable {
    func evaluate() async -> QuitDecision
    func uploadThenQuit(timeout: Duration) -> AsyncStream<Int>     // remaining count; finishes at 0 or timeout
    func finalize() async                                           // unmountAll(.quit)
}

public enum CacheJanitorError: Error, Equatable {
    case pendingUploads(Int), notMountedYet,
         unexpectedCachePath(String)        // diskCache.path/pathMeta not under paths.cacheDir: refuse to delete
}

public protocol CacheJanitoring: Sendable {
    func usage(_ id: RemoteID) async -> Int64
    /// Read diskCache.path/pathMeta (while mounted) → eject(wait, .clearCache) → delete exactly those → mount.
    func clear(_ id: RemoteID) async throws
}
