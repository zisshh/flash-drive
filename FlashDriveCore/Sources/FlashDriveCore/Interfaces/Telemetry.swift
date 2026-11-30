// FROZEN CONTRACT (S0, revised by S0.1 = 01-architecture.md §13(b) Δ15). Activity and error classification, the S7 "Exposes" block (01-architecture.md §9, §7).
// Concrete types (owned by S7, Telemetry/*):
//   public enum ErrorClassifier {
//       public static func classify(logMessage: String) -> ClassifiedError?
//       public static func classify(lastError: String) -> ClassifiedError?
//   }
//   public struct JSONLogTailer: Sendable {
//       public init(file: URL, fs: any FileSystemProbing); public func lines() -> AsyncStream<RcloneLogLine>
//   }
//   public actor ActivityMonitor: ActivityMonitoring {
//       public init(mounts: any MountManaging, paths: AppPaths, fs: any FileSystemProbing, clock: any Clock,
//                   interval: Duration = .seconds(1), idleInterval: Duration = .seconds(5))
//   }
import Foundation

public struct RemoteActivity: Equatable, Sendable {
    public var queue: [QueueItem]
    public var transferring: [CoreStats.Transfer]
    public var uploadsInProgress: Int
    public var uploadsQueued: Int
    public var cacheBytesUsed: Int64?
    public var cacheOutOfSpace: Bool
    public var erroredFiles: Int
    public var lastError: ClassifiedError?
    public var space: SpaceUsage?

    public init(queue: [QueueItem] = [], transferring: [CoreStats.Transfer] = [], uploadsInProgress: Int = 0,
                uploadsQueued: Int = 0, cacheBytesUsed: Int64? = nil, cacheOutOfSpace: Bool = false,
                erroredFiles: Int = 0, lastError: ClassifiedError? = nil, space: SpaceUsage? = nil) {
        self.queue = queue
        self.transferring = transferring
        self.uploadsInProgress = uploadsInProgress
        self.uploadsQueued = uploadsQueued
        self.cacheBytesUsed = cacheBytesUsed
        self.cacheOutOfSpace = cacheOutOfSpace
        self.erroredFiles = erroredFiles
        self.lastError = lastError
        self.space = space
    }
}

public enum ClassifiedError: Equatable, Sendable {
    case authExpired, rateLimited, quotaExceeded, network,
         fuseMissing, portInUse, mountPointMissing, unknownRemote,
         configPasswordUnavailable, unmountDetected,
         dailyUploadLimit,  // uploadLimitExceeded / dailyLimitExceeded (07 D11); checked before rateLimited, quotaExceeded
         other(String)
}

/// One rclone log line. `level` is rclone's: debug|info|notice|warning|error|critical (06 §5).
/// Plain-text (non-JSON) lines must be tolerated (06 §6 item 11).
public struct RcloneLogLine: Equatable, Sendable {
    public var level: String
    public var message: String
    public var time: Date?

    public init(level: String, message: String, time: Date? = nil) {
        self.level = level
        self.message = message
        self.time = time
    }
}

public protocol ActivityMonitoring: Sendable {
    func updates() -> AsyncStream<[RemoteID: RemoteActivity]>
    func uploadNow(_ id: RemoteID, item: Int) async throws          // expiry −1e9 [R3]
    func postpone(_ id: RemoteID, item: Int) async throws           // expiry +1e9 [R3]
    func refresh(_ id: RemoteID, recursive: Bool) async throws
}
