import Foundation
import Synchronization
@testable import FlashDriveCore

/// In-memory `RcClienting` for MountManager, ActivityMonitor and QuitCoordinator tests.
/// Each answer is a script of results: calls take them in order and the LAST one repeats,
/// so `config.queue = [.success([a, b]), .success([b]), .success([])]` models a draining queue.
///
///     let rc = FakeRcClient()
///     rc.configure { $0.pid = [.failure(.unreachable)] }
///     ...
///     #expect(rc.calls.contains(.setQueueExpiry(id: 1, expiry: -1e9)))
public final class FakeRcClient: RcClienting {
    public enum Call: Equatable, Sendable {
        case pid, version, coreStats, vfsStats, vfsQueue
        case setQueueExpiry(id: Int, expiry: Double)
        case refresh(dirs: [String], recursive: Bool)
        case about(fs: String)
        case quit
    }

    public struct Config: Sendable {
        public var pid: [Result<Int32, RcError>] = [.success(4242)]
        public var version: [Result<String, RcError>] = [.success("v1.76.0")]
        public var coreStats: [Result<CoreStats, RcError>] = [.success(FakeRcClient.idleCoreStats)]
        public var vfsStats: [Result<VfsStats, RcError>] = [.success(FakeRcClient.idleVfsStats)]
        public var queue: [Result<[QueueItem], RcError>] = [.success([])]
        public var about: [Result<SpaceUsage, RcError>] = [.success(SpaceUsage(total: 100, used: 10, free: 90))]
        /// Errors for the commands that return nothing (nil = succeed).
        public var setQueueExpiryError: RcError?
        public var refreshError: RcError?
        public var quitError: RcError?
    }

    public static let idleCoreStats = CoreStats(bytes: 0, errors: 0, fatalError: false, retryError: false,
                                                speed: 0, transfers: 0)
    public static let idleVfsStats = VfsStats(fs: "/fake/root", diskCache: .init(
        bytesUsed: 0, erroredFiles: 0, files: 0, outOfSpace: false, path: "/fake/cache/vfs/fake",
        uploadsInProgress: 0, uploadsQueued: 0, pathMeta: "/fake/cache/vfsMeta/fake"))

    private struct State {
        var config = Config()
        var calls: [Call] = []
    }

    private let state = Mutex(State())

    public init(_ configure: (inout Config) -> Void = { _ in }) {
        state.withLock { configure(&$0.config) }
    }

    public func configure(_ body: (inout Config) -> Void) {
        state.withLock { body(&$0.config) }
    }

    public var calls: [Call] { state.withLock { $0.calls } }

    public func pid() async throws -> Int32 { try next(.pid, \.pid) }
    public func version() async throws -> String { try next(.version, \.version) }
    public func coreStats() async throws -> CoreStats { try next(.coreStats, \.coreStats) }
    public func vfsStats() async throws -> VfsStats { try next(.vfsStats, \.vfsStats) }
    public func vfsQueue() async throws -> [QueueItem] { try next(.vfsQueue, \.queue) }
    public func about(fs: String) async throws -> SpaceUsage { try next(.about(fs: fs), \.about) }

    public func setQueueExpiry(id: Int, expiry: Double) async throws {
        try record(.setQueueExpiry(id: id, expiry: expiry), \.setQueueExpiryError)
    }

    public func refresh(dirs: [String], recursive: Bool) async throws {
        try record(.refresh(dirs: dirs, recursive: recursive), \.refreshError)
    }

    public func quit() async throws {
        try record(.quit, \.quitError)
    }

    private func next<T: Sendable>(_ call: Call, _ script: WritableKeyPath<Config, [Result<T, RcError>]>) throws -> T {
        try state.withLock { s in
            s.calls.append(call)
            let results = s.config[keyPath: script]
            guard let first = results.first else { throw RcError.unreachable }
            if results.count > 1 { s.config[keyPath: script].removeFirst() }
            return try first.get()
        }
    }

    private func record(_ call: Call, _ error: KeyPath<Config, RcError?>) throws {
        try state.withLock { s in
            s.calls.append(call)
            if let error = s.config[keyPath: error] { throw error }
        }
    }
}

/// `RcClientMaking` that hands out FakeRcClients: a registered one per port, else `fallback`.
public final class FakeRcClientFactory: RcClientMaking {
    private struct State {
        var byPort: [UInt16: FakeRcClient] = [:]
        var endpoints: [RcEndpoint] = []
    }

    private let state = Mutex(State())
    public let fallback: FakeRcClient

    public init(fallback: FakeRcClient = FakeRcClient()) {
        self.fallback = fallback
    }

    public func register(_ client: FakeRcClient, port: UInt16) {
        state.withLock { $0.byPort[port] = client }
    }

    /// Every endpoint a client was requested for.
    public var endpoints: [RcEndpoint] { state.withLock { $0.endpoints } }

    public func client(for endpoint: RcEndpoint) -> any RcClienting {
        state.withLock { s in
            s.endpoints.append(endpoint)
            return s.byPort[endpoint.port] ?? fallback
        }
    }
}
