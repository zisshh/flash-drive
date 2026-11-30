import Foundation
import Synchronization
@testable import FlashDriveCore

/// In-memory `SecretStoring`. Set `readError` / `writeError` / `deleteError` to simulate a denied Keychain prompt.
public final class FakeSecretStore: SecretStoring {
    public struct Key: Hashable, Sendable {
        public var service: String
        public var account: String
    }

    public enum Call: Equatable, Sendable {
        case read(service: String, account: String)
        case write(service: String, account: String)
        case delete(service: String, account: String)
    }

    private struct State {
        var items: [Key: Data] = [:]
        var calls: [Call] = []
        var readError: (any Error)?
        var writeError: (any Error)?
        var deleteError: (any Error)?
    }

    private let state = Mutex(State())

    public init(items: [Key: Data] = [:]) {
        state.withLock { $0.items = items }
    }

    public var items: [Key: Data] { state.withLock { $0.items } }
    public var calls: [Call] { state.withLock { $0.calls } }

    public func setErrors(read: (any Error)? = nil, write: (any Error)? = nil, delete: (any Error)? = nil) {
        state.withLock { s in
            s.readError = read
            s.writeError = write
            s.deleteError = delete
        }
    }

    public func read(service: String, account: String) throws -> Data? {
        try state.withLock { s in
            s.calls.append(.read(service: service, account: account))
            if let error = s.readError { throw error }
            return s.items[Key(service: service, account: account)]
        }
    }

    public func write(_ data: Data, service: String, account: String) throws {
        try state.withLock { s in
            s.calls.append(.write(service: service, account: account))
            if let error = s.writeError { throw error }
            s.items[Key(service: service, account: account)] = data
        }
    }

    /// Deleting a missing item succeeds, like an idempotent Keychain wrapper should.
    public func delete(service: String, account: String) throws {
        try state.withLock { s in
            s.calls.append(.delete(service: service, account: account))
            if let error = s.deleteError { throw error }
            s.items[Key(service: service, account: account)] = nil
        }
    }
}
