// FROZEN CONTRACT (S0, revised by S0.1 = 01-architecture.md §13(b) Δ13). rclone remote-control API,
// 01-architecture.md §3.4. Implemented by S2 (`struct RcClient`).
// Wire facts (06 §3): POST JSON + Basic auth; errors are {"error","input","path","status"} with 400/404/500;
// 401 is text/plain (check the status before decoding); vfs/refresh wants "recursive":"true" as a STRING;
// with no VFS active, vfs/* returns 500 "no VFS active", which means "not mounted yet".
// rc auth covers EVERY call, vfs/* and core/stats included (401 without credentials, verified in review round 1).
import Foundation

public struct RcEndpoint: Equatable, Sendable {
    /// Host is always 127.0.0.1.
    public var port: UInt16
    /// 16 random URL-safe chars.
    public var user: String
    /// 32 random URL-safe chars.
    public var password: String

    public init(port: UInt16, user: String, password: String) {
        self.port = port
        self.user = user
        self.password = password
    }

    /// URL-safe alphabet (RFC 4648 §5): A–Z a–z 0–9 - _
    public static let urlSafeAlphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

    public static func random(portAllocator: any PortAllocating) throws -> RcEndpoint {
        var rng = SystemRandomNumberGenerator()
        func token(_ length: Int) -> String {
            String((0..<length).map { _ in urlSafeAlphabet.randomElement(using: &rng)! })
        }
        return RcEndpoint(port: try portAllocator.freeLoopbackPort(), user: token(16), password: token(32))
    }
}

/// Bind 127.0.0.1:0, read the port, close.
public protocol PortAllocating: Sendable {
    func freeLoopbackPort() throws -> UInt16
}

/// One `vfs/queue` item [R3] (06 §3.3).
public struct QueueItem: Codable, Equatable, Sendable {
    public var name: String
    public var id: Int
    public var size: Int64
    public var expiry: Double
    public var tries: Int
    public var delay: Double
    public var uploading: Bool

    public init(name: String, id: Int, size: Int64, expiry: Double, tries: Int, delay: Double, uploading: Bool) {
        self.name = name
        self.id = id
        self.size = size
        self.expiry = expiry
        self.tries = tries
        self.delay = delay
        self.uploading = uploading
    }
}

/// `vfs/stats` [R3]. `opt` (durations as int nanoseconds) is deliberately not decoded.
public struct VfsStats: Codable, Equatable, Sendable {
    public var fs: String
    public var diskCache: DiskCache?

    public init(fs: String, diskCache: DiskCache? = nil) {
        self.fs = fs
        self.diskCache = diskCache
    }

    public struct DiskCache: Codable, Equatable, Sendable {
        public var bytesUsed: Int64
        public var erroredFiles: Int
        public var files: Int
        public var outOfSpace: Bool
        public var path: String
        public var uploadsInProgress: Int
        public var uploadsQueued: Int
        /// The vfsMeta dir. With `path`, the ONLY dirs CacheJanitor may delete (§4.3); both depend on the remote type.
        public var pathMeta: String

        public init(bytesUsed: Int64, erroredFiles: Int, files: Int, outOfSpace: Bool, path: String,
                    uploadsInProgress: Int, uploadsQueued: Int, pathMeta: String) {
            self.bytesUsed = bytesUsed
            self.erroredFiles = erroredFiles
            self.files = files
            self.outOfSpace = outOfSpace
            self.path = path
            self.uploadsInProgress = uploadsInProgress
            self.uploadsQueued = uploadsQueued
            self.pathMeta = pathMeta
        }
    }
}

/// `core/stats` [R3]. `transferring` appears only while transfers are active (06 §3.3).
public struct CoreStats: Codable, Equatable, Sendable {
    public var bytes: Int64
    public var errors: Int
    public var fatalError: Bool
    public var retryError: Bool
    /// Only present once an error happened; STICKY for the process lifetime: classify only when `errors` grows.
    public var lastError: String?
    /// Arrives as the JSON integer `0` when idle; decodes into Double.
    public var speed: Double
    public var transfers: Int
    public var transferring: [Transfer]?

    public init(bytes: Int64, errors: Int, fatalError: Bool, retryError: Bool, lastError: String? = nil,
                speed: Double, transfers: Int, transferring: [Transfer]? = nil) {
        self.bytes = bytes
        self.errors = errors
        self.fatalError = fatalError
        self.retryError = retryError
        self.lastError = lastError
        self.speed = speed
        self.transfers = transfers
        self.transferring = transferring
    }

    public struct Transfer: Codable, Equatable, Sendable {
        public var name: String
        public var size: Int64
        public var bytes: Int64
        public var percentage: Int?
        public var speed: Double?

        public init(name: String, size: Int64, bytes: Int64, percentage: Int? = nil, speed: Double? = nil) {
            self.name = name
            self.size = size
            self.bytes = bytes
            self.percentage = percentage
            self.speed = speed
        }
    }
}

public enum RcError: Error, Equatable, Sendable {
    case unreachable, unauthorized, http(status: Int, body: String), decoding(String)
}

public protocol RcClienting: Sendable {
    func pid() async throws -> Int32                                    // core/pid → {"pid": Int} — health check
    func version() async throws -> String                               // core/version
    func coreStats() async throws -> CoreStats                          // core/stats {short:false}
    func vfsStats() async throws -> VfsStats                            // vfs/stats
    func vfsQueue() async throws -> [QueueItem]                         // vfs/queue → {"queue": [...]}; empty = {"queue": []}
    func setQueueExpiry(id: Int, expiry: Double) async throws           // vfs/queue-set-expiry
    func refresh(dirs: [String], recursive: Bool) async throws          // vfs/refresh (empty dirs = root)
    /// operations/about {"fs":"<id>:"} → {free,total,used} (verified); Drive adds `other`, UNVERIFIED here (08 D6).
    func about(fs: String) async throws -> SpaceUsage                   // used while mounted
    func quit() async throws                                            // core/quit
}

public protocol RcClientMaking: Sendable {
    func client(for endpoint: RcEndpoint) -> any RcClienting
}
