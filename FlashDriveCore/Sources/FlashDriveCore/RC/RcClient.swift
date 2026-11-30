import Foundation
import Synchronization

/// HTTP client for one rclone process's remote-control API (01-architecture.md §3.4, 06 §3).
///
/// Error mapping, checked in this order:
/// - no connection, refused, dropped or timed out → `.unreachable` (task cancellation → `CancellationError`);
/// - HTTP 401 (rclone answers text/plain, not JSON), or its Basic challenge → `.unauthorized`, with no resend;
/// - any other non-200 → `.http(status:body:)`: the JSON envelope's `status` and `error`, else the HTTP status
///   and the trimmed text body;
/// - a 200 whose body does not decode → `.decoding(message)`.
///
/// The rc password travels only in the `Authorization` header. It is never put in a URL or body, and it is
/// scrubbed from every error text; `description` and `dump` of the client and of `RcEndpoint` mask it.
public struct RcClient: RcClienting, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let endpoint: RcEndpoint
    public let timeouts: RcTimeouts
    private let session: URLSession

    public init(endpoint: RcEndpoint, session: URLSession = .shared, timeouts: RcTimeouts = .standard) {
        self.endpoint = endpoint
        self.session = session
        self.timeouts = timeouts
    }

    // MARK: - RcClienting

    public func pid() async throws -> Int32 {
        struct Reply: Decodable { var pid: Int32 }
        return try await call(.pid, as: Reply.self).pid
    }

    public func version() async throws -> String {
        struct Reply: Decodable { var version: String }
        return try await call(.version, as: Reply.self).version
    }

    public func coreStats() async throws -> CoreStats {
        try await call(.coreStats, as: CoreStats.self)
    }

    public func vfsStats() async throws -> VfsStats {
        try await call(.vfsStats, as: VfsStats.self)
    }

    public func vfsQueue() async throws -> [QueueItem] {
        struct Reply: Decodable { var queue: [QueueItem] }
        return try await call(.vfsQueue, as: Reply.self).queue
    }

    public func setQueueExpiry(id: Int, expiry: Double) async throws {
        _ = try await send(.setQueueExpiry(id: id, expiry: expiry))
    }

    /// rclone answers 200 with `{"result": {dir: "OK" | error text}}`; the root is the key `""`.
    /// Any dir that is not "OK" throws `.http(status: 200, body: "vfs/refresh <dir>: <error>")`.
    public func refresh(dirs: [String], recursive: Bool) async throws {
        struct Reply: Decodable { var result: [String: String]? }
        let reply = try await call(.refresh(dirs: dirs, recursive: recursive), as: Reply.self)
        let failures = (reply.result ?? [:]).filter { $0.value != "OK" }.sorted { $0.key < $1.key }
        if let failure = failures.first {
            throw RcError.http(status: 200, body: scrub("vfs/refresh \(failure.key): \(failure.value)"))
        }
    }

    public func about(fs: String) async throws -> SpaceUsage {
        try await call(.about(fs: fs), as: SpaceUsage.self)
    }

    public func quit() async throws {
        _ = try await send(.quit)
    }

    // MARK: - Descriptions (no password)

    public var description: String {
        "RcClient(127.0.0.1:\(endpoint.port), user: \(endpoint.user), password: \(Redactor.mask))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["endpoint": endpoint, "timeouts": timeouts], displayStyle: .struct)
    }

    // MARK: - Transport

    private func call<Reply: Decodable>(_ request: RcRequest, as type: Reply.Type) async throws -> Reply {
        let data = try await send(request)
        do {
            return try JSONDecoder().decode(Reply.self, from: data)
        } catch {
            throw RcError.decoding(scrub("\(request.path): \(Self.describe(error))"))
        }
    }

    /// The body of a 200 reply, or a mapped `RcError`.
    private func send(_ request: RcRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        let challenges = AuthChallengeDecliner()
        do {
            (data, response) = try await session.data(for: request.urlRequest(endpoint: endpoint, timeouts: timeouts),
                                                      delegate: challenges)
        } catch {
            if challenges.declined { throw RcError.unauthorized }
            if Task.isCancelled || (error as? URLError)?.code == .cancelled || error is CancellationError {
                throw CancellationError()
            }
            throw RcError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw RcError.unreachable }
        switch http.statusCode {
        case 200:
            return data
        case 401:
            throw RcError.unauthorized
        default:
            throw httpError(status: http.statusCode, data: data)
        }
    }

    /// rclone's envelope is `{"error","input","path","status"}` (06 §3.2); anything else keeps its text.
    private func httpError(status: Int, data: Data) -> RcError {
        struct Envelope: Decodable {
            var error: String
            var status: Int?
        }
        if let envelope = try? JSONDecoder().decode(Envelope.self, from: data) {
            return .http(status: envelope.status ?? status, body: scrub(envelope.error))
        }
        let text = String(decoding: data.prefix(Self.maxErrorBody), as: UTF8.self)
        return .http(status: status, body: scrub(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private static let maxErrorBody = 1_024

    /// Masks our own rc password (rclone could echo it in an error) and anything `Redactor` knows.
    private func scrub(_ text: String) -> String {
        var text = text
        if !endpoint.password.isEmpty {
            text = text.replacingOccurrences(of: endpoint.password, with: Redactor.mask)
        }
        return Redactor.redact(text)
    }

    /// A `DecodingError` summary: what was expected and where, never the payload.
    private static func describe(_ error: any Error) -> String {
        guard let error = error as? DecodingError else { return "invalid JSON" }
        func path(_ context: DecodingError.Context) -> String {
            context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
        }
        switch error {
        case .typeMismatch(let type, let context): return "type mismatch for \(path(context)), expected \(type)"
        case .valueNotFound(let type, let context): return "missing value for \(path(context)), expected \(type)"
        case .keyNotFound(let key, let context): return "missing key \(key.stringValue) at \(path(context))"
        case .dataCorrupted(let context): return "corrupt data at \(path(context))"
        @unknown default: return "undecodable reply"
        }
    }
}

/// rclone's 401 carries `Www-Authenticate: Basic`. CFNetwork's default handling then re-sends the same request
/// once more (observed against FakeRcServer; `.rejectProtectionSpace` re-sends too). We already sent the only
/// credentials we have, so the challenge is cancelled and `send` reports `.unauthorized`. One per request.
private final class AuthChallengeDecliner: NSObject, URLSessionTaskDelegate, Sendable {
    private let sawChallenge = Mutex(false)

    var declined: Bool { sawChallenge.withLock { $0 } }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let method = challenge.protectionSpace.authenticationMethod
        guard method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest else {
            return (.performDefaultHandling, nil)
        }
        sawChallenge.withLock { $0 = true }
        return (.cancelAuthenticationChallenge, nil)
    }
}

/// An endpoint prints and dumps with its password masked, so logs and test failures cannot leak it.
extension RcEndpoint: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "RcEndpoint(127.0.0.1:\(port), user: \(user), password: \(Redactor.mask))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["port": port, "user": user, "password": Redactor.mask], displayStyle: .struct)
    }
}
