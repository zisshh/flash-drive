import Foundation
import Synchronization
@testable import FlashDriveCore

/// Recording `ActivityMonitoring`. `publish` sends a snapshot to every stream handed out by `updates()`.
public final class FakeActivityMonitor: ActivityMonitoring {
    public enum Call: Equatable, Sendable {
        case uploadNow(RemoteID, item: Int), postpone(RemoteID, item: Int), refresh(RemoteID, recursive: Bool)
    }

    private struct State {
        var sinks: [AsyncStream<[RemoteID: RemoteActivity]>.Continuation] = []
        var latest: [RemoteID: RemoteActivity]?
        var calls: [Call] = []
        var error: (any Error)?
    }

    private let state = Mutex(State())

    public init() {}

    public var calls: [Call] { state.withLock { $0.calls } }

    /// Thrown by uploadNow/postpone/refresh (nil = succeed).
    public func setError(_ error: (any Error)?) { state.withLock { $0.error = error } }

    public func publish(_ activity: [RemoteID: RemoteActivity]) {
        let sinks = state.withLock { s in
            s.latest = activity
            return s.sinks
        }
        sinks.forEach { $0.yield(activity) }
    }

    /// A new stream; it starts with the latest published snapshot, if any.
    public func updates() -> AsyncStream<[RemoteID: RemoteActivity]> {
        let (stream, sink) = AsyncStream.makeStream(of: [RemoteID: RemoteActivity].self,
                                                    bufferingPolicy: .bufferingNewest(16))
        let latest = state.withLock { s in
            s.sinks.append(sink)
            return s.latest
        }
        if let latest { sink.yield(latest) }
        return stream
    }

    public func uploadNow(_ id: RemoteID, item: Int) async throws { try record(.uploadNow(id, item: item)) }
    public func postpone(_ id: RemoteID, item: Int) async throws { try record(.postpone(id, item: item)) }
    public func refresh(_ id: RemoteID, recursive: Bool) async throws { try record(.refresh(id, recursive: recursive)) }

    private func record(_ call: Call) throws {
        try state.withLock { s in
            s.calls.append(call)
            if let error = s.error { throw error }
        }
    }
}
