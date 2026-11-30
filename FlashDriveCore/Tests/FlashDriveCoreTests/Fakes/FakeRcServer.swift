import Foundation
import Network
import Synchronization
@testable import FlashDriveCore

/// A real HTTP/1.1 server on 127.0.0.1:0 that stands in for rclone's rc API (01-architecture.md §8.1).
/// Built on Network.framework, so the **real** `RcClient` (URLSession included) is exercised.
///
///     let server = try await FakeRcServer.start()
///     defer { server.stop() }
///     server.on("vfs/queue", [.fixture("vfs-queue"), .fixture("vfs-queue-empty")])   // last one repeats
///     let rc = RcClient(endpoint: server.endpoint)
///
/// - Checks Basic auth against `endpoint`; a mismatch gets rclone's text/plain 401 (06 §3.2).
/// - Unrouted paths get rclone's 404 JSON envelope.
/// - Responses can be delayed (`.delayed(by:)`) or dropped (`.dropConnection`).
/// - Every request is recorded in `requests`, auth failures included.
/// - Each response carries `Connection: close`; one request per connection.
public final class FakeRcServer: Sendable {
    public struct Response: Sendable {
        public var status: Int
        public var headers: [String: String]
        public var body: Data
        public var latency: Duration = .zero
        public var drop = false

        public init(status: Int, headers: [String: String], body: Data) {
            self.status = status
            self.headers = headers
            self.body = body
        }

        public static func json(_ text: String, status: Int = 200) -> Response {
            Response(status: status, headers: ["Content-Type": "application/json"], body: Data(text.utf8))
        }

        public static func text(_ text: String, status: Int) -> Response {
            Response(status: status, headers: ["Content-Type": "text/plain"], body: Data(text.utf8))
        }

        /// `Fixtures/rc/<name>.json`, served as the JSON body with `status`.
        public static func fixture(_ name: String, status: Int = 200) -> Response {
            Response(status: status, headers: ["Content-Type": "application/json"], body: FakeRcServer.fixtureData(name))
        }

        /// rclone's 401, rebuilt from `Fixtures/rc/error-401.json` (a capture of the whole HTTP response).
        public static var unauthorized: Response {
            struct Captured: Decodable {
                var status: Int
                var headers: [String: String]
                var body: String
            }
            // swiftlint:disable:next force_try
            let captured = try! JSONDecoder().decode(Captured.self, from: FakeRcServer.fixtureData("error-401"))
            return Response(status: captured.status, headers: captured.headers, body: Data(captured.body.utf8))
        }

        /// Close the connection without answering.
        public static var dropConnection: Response {
            var response = Response.text("", status: 0)
            response.drop = true
            return response
        }

        public func delayed(by latency: Duration) -> Response {
            var copy = self
            copy.latency = latency
            return copy
        }
    }

    public struct Request: Sendable {
        public var method: String
        /// Without the leading slash, e.g. `vfs/queue`.
        public var path: String
        /// Header names lowercased.
        public var headers: [String: String]
        public var body: Data
        /// Raw bytes as received, for leak checks.
        public var raw: Data

        /// The body as a JSON object (`[:]` if it is not one).
        public var json: [String: Any] {
            (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        }
    }

    public static func fixtureURL(_ name: String) -> URL {
        // swiftlint:disable:next force_unwrapping
        Bundle.module.resourceURL!.appending(path: "Fixtures/rc/\(name).json")
    }

    public static func fixtureData(_ name: String) -> Data {
        // A missing fixture is a test bug; fail loudly.
        // swiftlint:disable:next force_try
        try! Data(contentsOf: fixtureURL(name))
    }

    private struct State {
        var routes: [String: [Response]] = [:]
        var requests: [Request] = []
        var connections: [ObjectIdentifier: NWConnection] = [:]
        var port: UInt16 = 0
        var stopped = false
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "FakeRcServer")
    private let listener: NWListener
    public let user: String
    public let password: String

    private init(listener: NWListener, user: String, password: String) {
        self.listener = listener
        self.user = user
        self.password = password
    }

    /// Starts listening on 127.0.0.1 with a kernel-chosen port.
    public static func start(user: String = "fakeuser-0123456",
                             password: String = "FIXTURE-SECRET-1-abcdefghijklmnop") async throws -> FakeRcServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let server = FakeRcServer(listener: listener, user: user, password: password)
        try await server.listen()
        return server
    }

    public var port: UInt16 { state.withLock { $0.port } }
    public var endpoint: RcEndpoint { RcEndpoint(port: port, user: user, password: password) }
    public var requests: [Request] { state.withLock { $0.requests } }

    /// Script the answers for `path` (no leading slash). They are used in order; the last one repeats.
    public func on(_ path: String, _ responses: [Response]) {
        state.withLock { $0.routes[path] = responses }
    }

    public func on(_ path: String, _ response: Response) {
        on(path, [response])
    }

    public func stop() {
        let connections = state.withLock { s in
            s.stopped = true
            defer { s.connections = [:] }
            return Array(s.connections.values)
        }
        listener.cancel()
        connections.forEach { $0.cancel() }
    }

    // MARK: - Listening

    private final class Once: Sendable {
        let continuation: Mutex<CheckedContinuation<Void, any Error>?>
        init(_ continuation: CheckedContinuation<Void, any Error>) { self.continuation = Mutex(continuation) }
        func resume(with result: Result<Void, any Error>) {
            continuation.withLock { c in
                c?.resume(with: result)
                c = nil
            }
        }
    }

    private func listen() async throws {
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let once = Once(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(with: .success(()))
                case .failed(let error): once.resume(with: .failure(error))
                case .cancelled: once.resume(with: .failure(CancellationError()))
                default: break
                }
            }
            listener.start(queue: queue)
        }
        let port = listener.port?.rawValue ?? 0
        state.withLock { $0.port = port }
    }

    private func accept(_ connection: NWConnection) {
        let accepted = state.withLock { s in
            guard !s.stopped else { return false }
            s.connections[ObjectIdentifier(connection)] = connection
            return true
        }
        guard accepted else {
            connection.cancel()
            return
        }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                self.answer(request, on: connection)
            } else if isComplete || error != nil {
                self.close(connection)
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private func answer(_ request: Request, on connection: NWConnection) {
        let response: Response = state.withLock { s in
            s.requests.append(request)
            guard request.headers["authorization"] == Self.basic(user: user, password: password) else {
                return .unauthorized
            }
            guard request.method == "POST", let script = s.routes[request.path], let first = script.first else {
                return .json(#"{"error":"couldn't find method \"\#(request.path)\"","input":{},"path":"\#(request.path)","status":404}"#,
                             status: 404)
            }
            if script.count > 1 { s.routes[request.path]?.removeFirst() }
            return first
        }
        let send: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            if response.drop {
                self.close(connection)
                return
            }
            connection.send(content: Self.serialize(response), completion: .contentProcessed { [weak self] _ in
                self?.close(connection)
            })
        }
        if response.latency > .zero {
            let (seconds, attoseconds) = response.latency.components
            let nanos = Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000)
            queue.asyncAfter(deadline: .now() + .nanoseconds(nanos), execute: send)
        } else {
            send()
        }
    }

    private func close(_ connection: NWConnection) {
        state.withLock { _ = $0.connections.removeValue(forKey: ObjectIdentifier(connection)) }
        connection.cancel()
    }

    // MARK: - HTTP/1.1 wire

    static func basic(user: String, password: String) -> String {
        "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
    }

    /// A complete request (headers plus Content-Length bytes of body), or nil if more bytes are needed.
    static func parse(_ data: Data) -> Request? {
        guard let headerEnd = data.firstRange(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[data.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerEnd.upperBound
        guard data.endIndex - bodyStart >= length else { return nil }
        let body = data[bodyStart..<(bodyStart + length)]
        let path = String(requestLine[1].drop(while: { $0 == "/" }))
        return Request(method: String(requestLine[0]), path: path, headers: headers, body: Data(body), raw: data)
    }

    static func serialize(_ response: Response) -> Data {
        let reason = HTTPURLResponse.localizedString(forStatusCode: response.status).capitalized
        var head = "HTTP/1.1 \(response.status) \(reason)\r\n"
        for (name, value) in response.headers.sorted(by: { $0.key < $1.key }) {
            head += "\(name): \(value)\r\n"
        }
        head += "Server: rclone/v1.76.0\r\nContent-Length: \(response.body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + response.body
    }
}
