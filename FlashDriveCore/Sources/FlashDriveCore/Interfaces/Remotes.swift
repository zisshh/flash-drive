// FROZEN CONTRACT (S0). Remotes, 01-architecture.md §3.3. Implemented by S5 (`actor RemoteStore`).
import Foundation

public enum NewRemote: Sendable, Equatable {
    case googleDrive(displayName: String, clientID: String, clientSecret: String)
    case dropbox(displayName: String, appKey: String, appSecret: String)
    case local(displayName: String, path: URL)          // dev and tests only; hidden in release UI
}

public enum AuthProgress: Equatable, Sendable {
    case starting
    case openBrowser(URL)          // http://127.0.0.1:53682/auth?state=… parsed from rclone output
    case waitingForBrowser
    case saving
    case finished(RemoteRecord)
}

public enum RemoteStoreError: Error, Equatable, Sendable {
    case invalidInput(String), oauthPortBusy, browserTimedOut, providerRejected(String),
         configPasswordUnavailable, rcloneFailed(exitCode: Int32, summary: String), notFound(RemoteID)
}

public protocol RemoteStoring: Sendable {
    func list() async throws -> [RemoteRecord]                         // index ∩ `rclone listremotes --long` per file
    /// Single flight app-wide, shared with `reconnect`: a second flight finishes at once with `.oauthPortBusy` and
    /// launches nothing. Cancelling the consuming task sends SIGTERM to the child (08 D2); a flight started while a
    /// cancelled one is still stopping its child waits for it, then runs; after `RemoteStore.cancelledFlightWait`
    /// it finishes with `.oauthPortBusy` instead (Δ48).
    func add(_ new: NewRemote) -> AsyncThrowingStream<AuthProgress, any Error>
    /// Re-run OAuth with `--auto-confirm` (07 D15, 08 D1; §4.4); same single flight and cancel as `add`.
    func reconnect(_ id: RemoteID) -> AsyncThrowingStream<AuthProgress, any Error>
    func remove(_ id: RemoteID) async throws                           // caller guarantees: unmounted, queue empty
    func rename(_ id: RemoteID, displayName: String) async throws      // display only; id never changes
    /// `rclone about <id>: --json`. Call ONLY while <id> is unmounted; a mounted remote uses RcClienting.about (§3.3).
    func spaceUsage(_ id: RemoteID) async throws -> SpaceUsage?
}

public struct SpaceUsage: Codable, Equatable, Sendable {
    /// `other`: Drive quota used outside Drive (Gmail, Photos; 08 D6). Every field is optional, so JSON without a key
    /// (e.g. `operations/about` on a local remote) decodes it as nil.
    public var total, used, free, trashed, other: Int64?

    public init(total: Int64? = nil, used: Int64? = nil, free: Int64? = nil, trashed: Int64? = nil,
                other: Int64? = nil) {
        self.total = total
        self.used = used
        self.free = free
        self.trashed = trashed
        self.other = other
    }
}
