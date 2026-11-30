import Foundation
import Synchronization
@testable import FlashDriveCore

/// Recording `MountManaging` for ActivityMonitor, QuitCoordinator, CacheJanitor and app-shell tests.
/// It never changes state by itself: the test sets statuses with `setStatus` (which also publishes on `updates`)
/// and supplies rc clients with `setRcClient`.
public final class FakeMountManager: MountManaging {
    public enum Call: Equatable, Sendable {
        case mount(RemoteID), eject(RemoteID, waitForUploads: Bool, reason: UnmountReason), forceEject(RemoteID)
        case unmountAll(UnmountReason), restart(RemoteID, UnmountReason), recheckBlocked
        case report(RemoteID, MountHealth), handle(SystemEvent), adoptOrCleanOrphans
    }

    public let updates: AsyncStream<[RemoteID: MountStatus]>
    private let updatesSink: AsyncStream<[RemoteID: MountStatus]>.Continuation

    private struct State {
        var statuses: [RemoteID: MountStatus] = [:]
        var clients: [RemoteID: any RcClienting] = [:]
        var calls: [Call] = []
    }

    private let state = Mutex(State())

    public init(statuses: [RemoteID: MountStatus] = [:]) {
        (updates, updatesSink) = AsyncStream.makeStream(of: [RemoteID: MountStatus].self,
                                                        bufferingPolicy: .bufferingNewest(16))
        state.withLock { $0.statuses = statuses }
    }

    public var calls: [Call] { state.withLock { $0.calls } }

    public func setStatus(_ status: MountStatus) {
        let all = state.withLock { s in
            s.statuses[status.remoteID] = status
            return s.statuses
        }
        updatesSink.yield(all)
    }

    public func setRcClient(_ client: (any RcClienting)?, for id: RemoteID) {
        state.withLock { $0.clients[id] = client }
    }

    public func finishUpdates() { updatesSink.finish() }

    public func statuses() async -> [RemoteID: MountStatus] { state.withLock { $0.statuses } }
    public func mount(_ id: RemoteID) async { record(.mount(id)) }
    public func eject(_ id: RemoteID, waitForUploads: Bool, reason: UnmountReason) async {
        record(.eject(id, waitForUploads: waitForUploads, reason: reason))
    }
    public func forceEject(_ id: RemoteID) async { record(.forceEject(id)) }
    public func unmountAll(reason: UnmountReason) async { record(.unmountAll(reason)) }
    public func restart(_ id: RemoteID, reason: UnmountReason) async { record(.restart(id, reason)) }
    public func recheckBlocked() async { record(.recheckBlocked) }
    public func rcClient(for id: RemoteID) async -> (any RcClienting)? { state.withLock { $0.clients[id] } }
    public func report(_ id: RemoteID, health: MountHealth) async { record(.report(id, health)) }
    public func handle(_ event: SystemEvent) async { record(.handle(event)) }
    public func adoptOrCleanOrphans() async { record(.adoptOrCleanOrphans) }

    private func record(_ call: Call) {
        state.withLock { $0.calls.append(call) }
    }
}
