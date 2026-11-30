import Foundation

/// Per-call timeouts (01-architecture.md §3.4).
public struct RcTimeouts: Equatable, Sendable {
    /// `core/pid`, the health check.
    public var health: Duration
    /// Every other call.
    public var standard: Duration
    /// `vfs/refresh` with `recursive: true`: a whole-tree refresh of a large drive can take long (review finding 14).
    public var recursiveRefresh: Duration

    public init(health: Duration, standard: Duration, recursiveRefresh: Duration) {
        self.health = health
        self.standard = standard
        self.recursiveRefresh = recursiveRefresh
    }

    /// 2 s / 10 s / 120 s.
    public static let standard = RcTimeouts(health: .seconds(2), standard: .seconds(10), recursiveRefresh: .seconds(120))
}

/// One rc call: `POST http://127.0.0.1:<port>/<path>` with a JSON body (06 §3.1). Pure, so the wire format is unit-tested.
struct RcRequest: Equatable, Sendable {
    enum TimeoutClass: Equatable, Sendable {
        case health, standard, recursiveRefresh
    }

    /// A JSON scalar, the only kind of value our rc inputs carry.
    enum Value: Encodable, Equatable, Sendable {
        case string(String), int(Int), double(Double), bool(Bool)

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .string(let value): try container.encode(value)
            case .int(let value): try container.encode(value)
            case .double(let value): try container.encode(value)
            case .bool(let value): try container.encode(value)
            }
        }
    }

    /// Without the leading slash, e.g. `vfs/queue`.
    var path: String
    var parameters: [String: Value]
    var timeoutClass: TimeoutClass

    init(_ path: String, _ parameters: [String: Value] = [:], timeout: TimeoutClass = .standard) {
        self.path = path
        self.parameters = parameters
        self.timeoutClass = timeout
    }

    static let pid = RcRequest("core/pid", timeout: .health)
    static let version = RcRequest("core/version")
    static let coreStats = RcRequest("core/stats", ["short": .bool(false)])
    /// No `fs`: each process has exactly one VFS, and rc then picks it (§3.4).
    static let vfsStats = RcRequest("vfs/stats")
    static let vfsQueue = RcRequest("vfs/queue")
    static let quit = RcRequest("core/quit")

    /// `expiry` is seconds from now; a large negative number uploads at once.
    static func setQueueExpiry(id: Int, expiry: Double) -> RcRequest {
        RcRequest("vfs/queue-set-expiry", ["id": .int(id), "expiry": .double(expiry)])
    }

    /// Directories go in as `dir`, `dir2`, `dir3`, … (rc help); none means the root.
    /// `recursive` must be the STRING `"true"`: a JSON bool gets 500 "value must be string" (06 §6 item 13).
    static func refresh(dirs: [String], recursive: Bool) -> RcRequest {
        var parameters: [String: Value] = [:]
        for (index, dir) in dirs.enumerated() {
            parameters[index == 0 ? "dir" : "dir\(index + 1)"] = .string(dir)
        }
        if recursive { parameters["recursive"] = .string("true") }
        return RcRequest("vfs/refresh", parameters, timeout: recursive ? .recursiveRefresh : .standard)
    }

    static func about(fs: String) -> RcRequest {
        RcRequest("operations/about", ["fs": .string(fs)])
    }

    /// Compact JSON with sorted keys, so the bytes are deterministic.
    var body: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Encoding a [String: scalar] dictionary cannot fail.
        return (try? encoder.encode(parameters)) ?? Data("{}".utf8)
    }

    func timeout(_ timeouts: RcTimeouts) -> Duration {
        switch timeoutClass {
        case .health: timeouts.health
        case .standard: timeouts.standard
        case .recursiveRefresh: timeouts.recursiveRefresh
        }
    }

    /// The password goes only into the `Authorization` header, never into the URL or the body.
    func urlRequest(endpoint: RcEndpoint, timeouts: RcTimeouts) -> URLRequest {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(endpoint.port)
        components.path = "/" + path
        // The components are fixed ASCII plus an rc method name; they always form a URL.
        // swiftlint:disable:next force_unwrapping
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = timeout(timeouts).timeInterval
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let credentials = Data("\(endpoint.user):\(endpoint.password)".utf8).base64EncodedString()
        request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
        return request
    }
}

extension Duration {
    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
