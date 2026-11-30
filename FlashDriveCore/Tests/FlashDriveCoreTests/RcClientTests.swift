import Foundation
import Testing
@testable import FlashDriveCore

/// `RcClient` against `FakeRcServer`: a real HTTP server on 127.0.0.1, so URLSession is exercised too.
/// Fixtures in `Fixtures/rc/` are trimmed copies of the rclone v1.76.0 captures in `.re/rclone-probe/03-rc/`
/// (06 §3); `core-pid` and `vfs-queue-empty` are the review-round-1 pins in 01 §3.4, and
/// `core-stats-transferring` follows the shape rc help documents (never observed live).
@Suite("RcClient")
struct RcClientTests {
    // MARK: - Requests: path, body, auth

    struct CommandCase: Sendable, CustomTestStringConvertible {
        var path: String
        var expectedBody: String
        var response: FakeRcServer.Response
        var call: @Sendable (RcClient) async throws -> Void
        var testDescription: String { path }
    }

    static let commands: [CommandCase] = [
        CommandCase(path: "core/pid", expectedBody: "{}", response: .fixture("core-pid")) { _ = try await $0.pid() },
        CommandCase(path: "core/version", expectedBody: "{}", response: .fixture("core-version")) { _ = try await $0.version() },
        CommandCase(path: "core/stats", expectedBody: #"{"short":false}"#, response: .fixture("core-stats")) {
            _ = try await $0.coreStats()
        },
        CommandCase(path: "vfs/stats", expectedBody: "{}", response: .fixture("vfs-stats")) { _ = try await $0.vfsStats() },
        CommandCase(path: "vfs/queue", expectedBody: "{}", response: .fixture("vfs-queue")) { _ = try await $0.vfsQueue() },
        CommandCase(path: "vfs/queue-set-expiry", expectedBody: #"{"expiry":-1000000000,"id":7}"#, response: .json("{}")) {
            try await $0.setQueueExpiry(id: 7, expiry: -1e9)
        },
        CommandCase(path: "vfs/refresh", expectedBody: #"{"dir":"sub"}"#, response: .fixture("vfs-refresh")) {
            try await $0.refresh(dirs: ["sub"], recursive: false)
        },
        CommandCase(path: "operations/about", expectedBody: #"{"fs":"gdrive-1:"}"#, response: .fixture("operations-about")) {
            _ = try await $0.about(fs: "gdrive-1:")
        },
        CommandCase(path: "core/quit", expectedBody: "{}", response: .json("{}")) { try await $0.quit() },
    ]

    @Test("each command POSTs JSON to its path with Basic auth", arguments: commands)
    func commandWire(_ command: CommandCase) async throws {
        let server = try await FakeRcServer.start()
        defer { server.stop() }
        server.on(command.path, command.response)

        try await command.call(RcClient(endpoint: server.endpoint))

        let request = try #require(server.requests.first)
        #expect(server.requests.count == 1)
        #expect(request.method == "POST")
        #expect(request.path == command.path)
        #expect(request.headers["content-type"] == "application/json")
        #expect(request.headers["authorization"] == FakeRcServer.basic(user: server.user, password: server.password))
        #expect(String(decoding: request.body, as: UTF8.self) == command.expectedBody)
    }

    // MARK: - Decoding the fixtures

    @Test func pidDecodesPinnedShape() async throws {
        let (rc, server) = try await client("core/pid", .fixture("core-pid"))
        defer { server.stop() }
        #expect(try await rc.pid() == 83_889)
    }

    @Test func versionDecodes() async throws {
        let (rc, server) = try await client("core/version", .fixture("core-version"))
        defer { server.stop() }
        #expect(try await rc.version() == "v1.76.0")
    }

    @Test func idleCoreStatsHasNoLastErrorOrTransferringAndIntegerSpeed() async throws {
        let raw = try #require(try JSONSerialization.jsonObject(with: FakeRcServer.fixtureData("core-stats-idle")) as? [String: Any])
        #expect(raw["lastError"] == nil)
        #expect(raw["transferring"] == nil)
        #expect(String(decoding: FakeRcServer.fixtureData("core-stats-idle"), as: UTF8.self).contains(#""speed": 0,"#))

        let (rc, server) = try await client("core/stats", .fixture("core-stats-idle"))
        defer { server.stop() }
        let stats = try await rc.coreStats()
        #expect(stats == CoreStats(bytes: 0, errors: 0, fatalError: false, retryError: false, speed: 0, transfers: 0))
    }

    @Test func coreStatsAfterWriteDecodes() async throws {
        let (rc, server) = try await client("core/stats", .fixture("core-stats"))
        defer { server.stop() }
        let stats = try await rc.coreStats()
        #expect(stats.bytes == 18_870_272)
        #expect(stats.transfers == 3)
        #expect(stats.speed == 418_587.287_782_598_17)
        #expect(stats.lastError == nil)
        #expect(stats.transferring == nil)
    }

    @Test func coreStatsWithTransfersDecodes() async throws {
        let (rc, server) = try await client("core/stats", .fixture("core-stats-transferring"))
        defer { server.stop() }
        let stats = try await rc.coreStats()
        #expect(stats.errors == 1)
        #expect(stats.retryError)
        #expect(stats.lastError == "upload failed: couldn't connect")
        #expect(stats.transferring == [
            .init(name: "first20.bin", size: 20_971_520, bytes: 10_485_760, percentage: 50, speed: 418_587.287_782_598_17),
            .init(name: "queued.bin", size: 1_048_576, bytes: 0),
        ])
    }

    /// CacheJanitor (S8) deletes exactly `diskCache.path` and `diskCache.pathMeta` (01 §4.3, review round 1 finding 9).
    @Test func vfsStatsDecodesDiskCache() async throws {
        let (rc, server) = try await client("vfs/stats", .fixture("vfs-stats"))
        defer { server.stop() }
        let stats = try await rc.vfsStats()
        let cache = try #require(stats.diskCache)
        #expect(cache.path == "/private/tmp/fdprobe/cache-cli/vfs/local/private/tmp/fdprobe/data")
        #expect(cache.pathMeta == "/private/tmp/fdprobe/cache-cli/vfsMeta/local/private/tmp/fdprobe/data")
        #expect(stats == VfsStats(fs: "/private/tmp/fdprobe/data", diskCache: .init(
            bytesUsed: 144_703_488, erroredFiles: 0, files: 9, outOfSpace: false,
            path: "/private/tmp/fdprobe/cache-cli/vfs/local/private/tmp/fdprobe/data",
            uploadsInProgress: 0, uploadsQueued: 0,
            pathMeta: "/private/tmp/fdprobe/cache-cli/vfsMeta/local/private/tmp/fdprobe/data")))
    }

    @Test func vfsQueueDecodes() async throws {
        let (rc, server) = try await client("vfs/queue", .fixture("vfs-queue"))
        defer { server.stop() }
        #expect(try await rc.vfsQueue() == [
            QueueItem(name: "first20.bin", id: 1, size: 20_971_520, expiry: 59.986_160_333, tries: 0, delay: 60, uploading: false)
        ])
    }

    @Test func emptyQueueIsAnEmptyArray() async throws {
        #expect(String(decoding: FakeRcServer.fixtureData("vfs-queue-empty"), as: UTF8.self)
            .filter { !$0.isWhitespace } == #"{"queue":[]}"#)
        let (rc, server) = try await client("vfs/queue", .fixture("vfs-queue-empty"))
        defer { server.stop() }
        #expect(try await rc.vfsQueue().isEmpty)
    }

    @Test func scriptedQueueDrains() async throws {
        let three = #"{"queue":[{"name":"a","id":1,"size":1,"expiry":1,"tries":0,"delay":5,"uploading":false},"#
            + #"{"name":"b","id":2,"size":2,"expiry":2,"tries":0,"delay":5,"uploading":false},"#
            + #"{"name":"c","id":3,"size":3,"expiry":3,"tries":0,"delay":5,"uploading":true}]}"#
        let (rc, server) = try await client("vfs/queue", [.json(three), .fixture("vfs-queue"), .fixture("vfs-queue-empty")])
        defer { server.stop() }
        var counts: [Int] = []
        for _ in 0..<4 { counts.append(try await rc.vfsQueue().count) }
        #expect(counts == [3, 1, 0, 0])
    }

    @Test func aboutDecodesWithoutTrashed() async throws {
        let (rc, server) = try await client("operations/about", .fixture("operations-about"))
        defer { server.stop() }
        let usage = try await rc.about(fs: "x:")
        #expect(usage == SpaceUsage(total: 994_662_584_320, used: 821_677_092_864, free: 172_985_491_456))
        #expect(usage.other == nil)
    }

    @Test func aboutDecodesDriveOther() async throws {
        let (rc, server) = try await client("operations/about", .fixture("operations-about-drive"))
        defer { server.stop() }
        #expect(try await rc.about(fs: "gdrive-1:") == SpaceUsage(total: 16_106_127_360, used: 5_368_709_120,
                                                                  free: 8_589_934_592, trashed: 104_857_600,
                                                                  other: 2_147_483_648))
    }

    // MARK: - vfs/refresh

    @Test func refreshEncodesDirKeysAndRecursiveAsString() throws {
        let request = RcRequest.refresh(dirs: ["a", "b/c", "d e"], recursive: true)
        let body = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: String])
        #expect(body == ["dir": "a", "dir2": "b/c", "dir3": "d e", "recursive": "true"])
        #expect(String(decoding: request.body, as: UTF8.self).contains(#""recursive":"true""#))
        #expect(request.path == "vfs/refresh")
    }

    @Test func refreshOfRootSendsNoDirKey() throws {
        #expect(String(decoding: RcRequest.refresh(dirs: [], recursive: false).body, as: UTF8.self) == "{}")
        #expect(String(decoding: RcRequest.refresh(dirs: [], recursive: true).body, as: UTF8.self) == #"{"recursive":"true"}"#)
    }

    @Test func refreshAcceptsRootResult() async throws {
        let (rc, server) = try await client("vfs/refresh", .fixture("vfs-refresh-root"))
        defer { server.stop() }
        try await rc.refresh(dirs: [], recursive: true)
        #expect(String(decoding: try #require(server.requests.first).body, as: UTF8.self) == #"{"recursive":"true"}"#)
    }

    @Test func refreshFailingForADirThrows() async throws {
        let (rc, server) = try await client("vfs/refresh", .json(#"{"result":{"sub":"OK","gone":"directory not found"}}"#))
        defer { server.stop() }
        await #expect(throws: RcError.http(status: 200, body: "vfs/refresh gone: directory not found")) {
            try await rc.refresh(dirs: ["sub", "gone"], recursive: false)
        }
    }

    @Test func timeoutsPerCommand() {
        #expect(RcTimeouts.standard == RcTimeouts(health: .seconds(2), standard: .seconds(10), recursiveRefresh: .seconds(120)))
        let t = RcTimeouts.standard
        #expect(RcRequest.pid.timeout(t) == .seconds(2))
        #expect(RcRequest.refresh(dirs: ["a"], recursive: true).timeout(t) == .seconds(120))
        #expect(RcRequest.refresh(dirs: ["a"], recursive: false).timeout(t) == .seconds(10))
        for request in [RcRequest.version, .coreStats, .vfsStats, .vfsQueue, .setQueueExpiry(id: 1, expiry: 1),
                        .about(fs: "x:"), .quit] {
            #expect(request.timeout(t) == .seconds(10), "\(request.path)")
        }
    }

    @Test func urlRequestCarriesTimeoutAndNoCredentialsInURL() throws {
        let endpoint = RcEndpoint(port: 5572, user: "u", password: "FIXTURE-SECRET-2")
        let urlRequest = RcRequest.refresh(dirs: [], recursive: true).urlRequest(endpoint: endpoint, timeouts: .standard)
        #expect(urlRequest.url?.absoluteString == "http://127.0.0.1:5572/vfs/refresh")
        #expect(urlRequest.timeoutInterval == 120)
        #expect(urlRequest.httpMethod == "POST")
        #expect(urlRequest.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("u:FIXTURE-SECRET-2".utf8).base64EncodedString())
    }

    // MARK: - Errors

    @Test func capturedPlainText401IsUnauthorized() async throws {
        let (rc, server) = try await client("core/pid", .unauthorized)
        defer { server.stop() }
        await #expect(throws: RcError.unauthorized) { try await rc.pid() }
    }

    @Test func wrongPasswordIsUnauthorized() async throws {
        let server = try await FakeRcServer.start()
        defer { server.stop() }
        server.on("vfs/stats", .fixture("vfs-stats"))
        var endpoint = server.endpoint
        endpoint.password = "FIXTURE-SECRET-3-wrong"
        await #expect(throws: RcError.unauthorized) { try await RcClient(endpoint: endpoint).vfsStats() }
        #expect(server.requests.count == 1)
    }

    @Test func connectionRefusedIsUnreachable() async throws {
        let port = try LoopbackPortAllocator().freeLoopbackPort()
        let rc = RcClient(endpoint: RcEndpoint(port: port, user: "u", password: "FIXTURE-SECRET-4"))
        await #expect(throws: RcError.unreachable) { try await rc.pid() }
    }

    @Test func droppedConnectionIsUnreachable() async throws {
        let (rc, server) = try await client("core/pid", .dropConnection)
        defer { server.stop() }
        await #expect(throws: RcError.unreachable) { try await rc.pid() }
    }

    @Test func slowAnswerTimesOutAsUnreachable() async throws {
        let server = try await FakeRcServer.start()
        defer { server.stop() }
        server.on("core/pid", FakeRcServer.Response.fixture("core-pid").delayed(by: .seconds(3)))
        let fast = RcTimeouts(health: .milliseconds(300), standard: .milliseconds(300), recursiveRefresh: .milliseconds(300))
        let rc = RcClient(endpoint: server.endpoint, timeouts: fast)
        let started = ContinuousClock.now
        await #expect(throws: RcError.unreachable) { try await rc.pid() }
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test func cancellationIsNotAnRcError() async throws {
        let server = try await FakeRcServer.start()
        defer { server.stop() }
        server.on("vfs/queue", FakeRcServer.Response.fixture("vfs-queue").delayed(by: .seconds(3)))
        let rc = RcClient(endpoint: server.endpoint)
        let task = Task { try await rc.vfsQueue() }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func jsonErrorEnvelopeIsTypedWithItsStatus() async throws {
        let (rc, server) = try await client("vfs/stats", .fixture("error-no-vfs", status: 500))
        defer { server.stop() }
        await #expect(throws: RcError.http(status: 500, body: #"no VFS active and "fs" parameter not supplied"#)) {
            try await rc.vfsStats()
        }
    }

    @Test func boolRecursiveEnvelopeIsTyped() async throws {
        let (rc, server) = try await client("vfs/refresh", .fixture("error-refresh-bool", status: 500))
        defer { server.stop() }
        await #expect(throws: RcError.http(status: 500, body: #"value must be string "recursive"=true"#)) {
            try await rc.refresh(dirs: [], recursive: true)
        }
    }

    @Test func unknownMethodIs404() async throws {
        let (rc, server) = try await client("core/version", .fixture("error-unknown-method", status: 404))
        defer { server.stop() }
        await #expect(throws: RcError.http(status: 404, body: #"couldn't find method "core/nosuch""#)) { try await rc.version() }
    }

    @Test func nonJSONErrorKeepsTextBody() async throws {
        let (rc, server) = try await client("core/stats", .text("Not Found\n", status: 404))
        defer { server.stop() }
        await #expect(throws: RcError.http(status: 404, body: "Not Found")) { try await rc.coreStats() }
    }

    @Test func malformedSuccessIsDecodingError() async throws {
        let (rc, server) = try await client("core/pid", .json(#"{"pid":"not a number"}"#))
        defer { server.stop() }
        await #expect {
            try await rc.pid()
        } throws: { error in
            guard case RcError.decoding(let message) = error else { return false }
            return message.contains("pid")
        }
    }

    // MARK: - The rc password never leaks

    @Test func passwordOnlyTravelsInTheAuthorizationHeader() async throws {
        let server = try await FakeRcServer.start()
        defer { server.stop() }
        for command in Self.commands { server.on(command.path, command.response) }
        let rc = RcClient(endpoint: server.endpoint)
        for command in Self.commands { try await command.call(rc) }

        #expect(server.requests.count == Self.commands.count)
        for request in server.requests {
            let secret = server.password
            #expect(!request.path.contains(secret))
            #expect(!String(decoding: request.body, as: UTF8.self).contains(secret))
            for (name, value) in request.headers where name != "authorization" {
                #expect(!value.contains(secret), "header \(name)")
            }
            // Basic auth is base64; the plain password is nowhere in the raw bytes.
            #expect(!String(decoding: request.raw, as: UTF8.self).contains(secret))
        }
    }

    @Test func passwordNeverInDescriptionsOrErrors() async throws {
        let secret = "FIXTURE-SECRET-5-zzzzzzzzzzzzzzzz"
        let endpoint = RcEndpoint(port: 1, user: "user-abc", password: secret)
        let rc = RcClient(endpoint: endpoint)
        var texts = [String(describing: rc), String(reflecting: rc), String(describing: endpoint), String(reflecting: endpoint)]
        var dumped = ""
        dump(rc, to: &dumped)
        dump(endpoint, to: &dumped)
        texts.append(dumped)
        texts.append(String(describing: RcClientFactory().client(for: endpoint)))

        // Errors from every path: refused, 401, envelope, text, decoding.
        let server = try await FakeRcServer.start(user: "user-abc", password: secret)
        defer { server.stop() }
        server.on("vfs/stats", .fixture("error-no-vfs", status: 500))
        server.on("core/stats", .text("boom \(secret)", status: 500))
        server.on("core/pid", .json(#"{"pid":"\#(secret)"}"#))
        let wrong = RcEndpoint(port: server.port, user: "user-abc", password: "FIXTURE-SECRET-6")
        let calls: [@Sendable () async throws -> Void] = [
            { _ = try await rc.pid() },
            { _ = try await RcClient(endpoint: server.endpoint).vfsStats() },
            { _ = try await RcClient(endpoint: wrong).vfsStats() },
            { _ = try await RcClient(endpoint: server.endpoint).coreStats() },
            { _ = try await RcClient(endpoint: server.endpoint).pid() },
        ]
        for call in calls {
            do {
                try await call()
                Issue.record("expected an error")
            } catch {
                texts += [String(describing: error), String(reflecting: error), error.localizedDescription]
            }
        }
        #expect(texts.count == 21)
        for text in texts {
            #expect(!text.contains(secret), "\(text)")
        }
        #expect(String(describing: endpoint).contains("user-abc"))
    }

    // MARK: - Factory

    @Test func factoryClientTalksToTheEndpoint() async throws {
        let server = try await FakeRcServer.start()
        defer { server.stop() }
        server.on("core/pid", .fixture("core-pid"))
        let rc = RcClientFactory().client(for: server.endpoint)
        #expect(try await rc.pid() == 83_889)
        #expect((rc as? RcClient)?.endpoint == server.endpoint)
    }

    // MARK: - Helpers

    private func client(_ path: String, _ responses: [FakeRcServer.Response]) async throws -> (RcClient, FakeRcServer) {
        let server = try await FakeRcServer.start()
        server.on(path, responses)
        return (RcClient(endpoint: server.endpoint), server)
    }

    private func client(_ path: String, _ response: FakeRcServer.Response) async throws -> (RcClient, FakeRcServer) {
        try await client(path, [response])
    }
}
