import Foundation
import Synchronization
@testable import FlashDriveCore

/// In-memory `RemoteStoring`. `add` and `reconnect` replay a scripted `AuthProgress` sequence, then either
/// finish or throw `authError`. A `.finished(record)` step adds the record to `records`.
///
///     let store = FakeRemoteStore(records: [gdrive])
///     store.setAddScript([.starting, .openBrowser(url), .waitingForBrowser, .saving, .finished(newRecord)])
///     store.setAuthError(RemoteStoreError.oauthPortBusy)   // or: the stream throws after the script
public final class FakeRemoteStore: RemoteStoring {
    public enum Call: Equatable, Sendable {
        case list, add(NewRemote), reconnect(RemoteID), remove(RemoteID), rename(RemoteID, String), spaceUsage(RemoteID)
    }

    private struct State {
        var records: [RemoteRecord]
        var space: [RemoteID: SpaceUsage] = [:]
        var addScript: [AuthProgress] = [.starting, .waitingForBrowser, .saving]
        var reconnectScript: [AuthProgress] = [.starting, .waitingForBrowser, .saving]
        var authError: (any Error)?
        var operationError: (any Error)?
        var calls: [Call] = []
        var listHeld = false
        var listWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state: Mutex<State>

    public init(records: [RemoteRecord] = []) {
        state = Mutex(State(records: records))
    }

    public var records: [RemoteRecord] { state.withLock { $0.records } }
    public var calls: [Call] { state.withLock { $0.calls } }

    public func setAddScript(_ script: [AuthProgress]) { state.withLock { $0.addScript = script } }
    public func setReconnectScript(_ script: [AuthProgress]) { state.withLock { $0.reconnectScript = script } }
    /// Thrown by the add/reconnect stream after its script (nil = finish normally).
    public func setAuthError(_ error: (any Error)?) { state.withLock { $0.authError = error } }
    /// Thrown by list/remove/rename/spaceUsage (nil = succeed).
    public func setOperationError(_ error: (any Error)?) { state.withLock { $0.operationError = error } }
    public func setSpace(_ usage: SpaceUsage?, for id: RemoteID) { state.withLock { $0.space[id] = usage } }

    /// While held, `list` waits until `releaseList()`, as a real reload that runs one `listremotes` per remote.
    public func holdList() { state.withLock { $0.listHeld = true } }
    public func releaseList() {
        let waiting = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.listHeld = false
            defer { s.listWaiters = [] }
            return s.listWaiters
        }
        waiting.forEach { $0.resume() }
    }
    /// How many `list` calls are waiting in `holdList`.
    public var heldLists: Int { state.withLock { $0.listWaiters.count } }

    public func list() async throws -> [RemoteRecord] {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let wait = state.withLock { s -> Bool in
                if s.listHeld { s.listWaiters.append(continuation) }
                return s.listHeld
            }
            if !wait { continuation.resume() }
        }
        return try state.withLock { s in
            s.calls.append(.list)
            if let error = s.operationError { throw error }
            return s.records
        }
    }

    public func add(_ new: NewRemote) -> AsyncThrowingStream<AuthProgress, any Error> {
        let (script, error) = state.withLock { s in
            s.calls.append(.add(new))
            return (s.addScript, s.authError)
        }
        return replay(script, error)
    }

    public func reconnect(_ id: RemoteID) -> AsyncThrowingStream<AuthProgress, any Error> {
        let (script, error) = state.withLock { s in
            s.calls.append(.reconnect(id))
            return (s.reconnectScript, s.authError)
        }
        return replay(script, error)
    }

    public func remove(_ id: RemoteID) async throws {
        try state.withLock { s in
            s.calls.append(.remove(id))
            if let error = s.operationError { throw error }
            guard s.records.contains(where: { $0.id == id }) else { throw RemoteStoreError.notFound(id) }
            s.records.removeAll { $0.id == id }
        }
    }

    public func rename(_ id: RemoteID, displayName: String) async throws {
        try state.withLock { s in
            s.calls.append(.rename(id, displayName))
            if let error = s.operationError { throw error }
            guard let index = s.records.firstIndex(where: { $0.id == id }) else { throw RemoteStoreError.notFound(id) }
            s.records[index].displayName = displayName
        }
    }

    public func spaceUsage(_ id: RemoteID) async throws -> SpaceUsage? {
        try state.withLock { s in
            s.calls.append(.spaceUsage(id))
            if let error = s.operationError { throw error }
            return s.space[id]
        }
    }

    private func replay(_ script: [AuthProgress], _ error: (any Error)?) -> AsyncThrowingStream<AuthProgress, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: AuthProgress.self, throwing: (any Error).self)
        for step in script {
            if case .finished(let record) = step {
                state.withLock { s in
                    s.records.removeAll { $0.id == record.id }
                    s.records.append(record)
                }
            }
            continuation.yield(step)
        }
        continuation.finish(throwing: error)
        return stream
    }
}
