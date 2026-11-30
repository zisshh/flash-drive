import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// I1 (01-architecture.md §8.2): the real `RcClient` against real rclone, local backend only, all on 127.0.0.1.
///
///     rclone serve webdav :local:<scratch>/src --addr 127.0.0.1:<dav> --vfs-cache-mode full --vfs-write-back 30s
///       --rc --rc-addr 127.0.0.1:<rc> --config <scratch>/rclone.conf --cache-dir <scratch>/cache
///
/// rc credentials go in via RCLONE_RC_USER / RCLONE_RC_PASS (06 §6 item 10), never argv.
/// On SIGTERM `serve webdav` exits 0 OR 143, by an internal race (measured below), so both count as a clean stop.
@Suite("I1 RcClient against rclone serve webdav", .serialized)
struct RcServeIntegrationTests {
    @Test(.requiresRclone) func rcClientAgainstServeWebdav() async throws {
        let rclone = try IntegrationGate.rclone()
        let scratch = try IntegrationGate.scratchDirectory("i1")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let src = scratch.appending(path: "src", directoryHint: .isDirectory)
        for dir in ["sub", "other"] {
            try FileManager.default.createDirectory(at: src.appending(path: dir), withIntermediateDirectories: true)
        }

        let allocator = LoopbackPortAllocator()
        let endpoint = try RcEndpoint.random(portAllocator: allocator)
        var davPort = try allocator.freeLoopbackPort()
        while davPort == endpoint.port { davPort = try allocator.freeLoopbackPort() }

        let spec = ProcessSpec(
            executable: rclone,
            arguments: ["serve", "webdav", ":local:\(src.path)", "--addr", "127.0.0.1:\(davPort)",
                        "--vfs-cache-mode", "full", "--vfs-write-back", "30s",
                        "--rc", "--rc-addr", "127.0.0.1:\(endpoint.port)",
                        "--config", scratch.appending(path: "rclone.conf").path,
                        "--cache-dir", scratch.appending(path: "cache").path,
                        "--use-json-log", "--log-level", "INFO"],
            environment: IntegrationGate.childEnvironment(home: scratch, extra: [
                "RCLONE_RC_USER": endpoint.user, "RCLONE_RC_PASS": endpoint.password
            ]))
        #expect(!spec.arguments.joined(separator: " ").contains(endpoint.password))

        let process = try SystemProcessRunner().launch(spec)
        let log = LogCollector(process)
        do {
            try await exercise(RcClient(endpoint: endpoint), endpoint: endpoint, davPort: davPort, src: src,
                               expectedPID: process.pid)
        } catch {
            process.signal(.kill)
            _ = await process.waitForExit()
            Issue.record("rclone log:\n\(log.text)")
            throw error
        }

        process.signal(.terminate)
        let exitCode = await process.waitForExit()
        await log.finished()
        print("I1-EXIT \(exitCode) (serve webdav after SIGTERM)")
        // Measured 2026-11-27, rclone v1.76.0 arm64: SIGTERM after rc readiness exits 0 in about 85 % of runs and 143
        // (128 + SIGTERM) in the rest, whether it arrives 0 s, 0.5 s or 2 s after readiness or right after this
        // test's traffic. Both log "Signal received: terminated"; only 143 runs also log "Exiting...". So rclone's
        // atexit signal handler (os.Exit(143)) races the serve command's own return (exit 0). Not a readiness
        // problem. Both are clean stops; anything else (137, 1, a panic) is a failure.
        #expect([0, 143].contains(exitCode), "serve webdav must stop cleanly on SIGTERM (0 or 143); log:\n\(log.text)")
        #expect(log.text.contains("Signal received: terminated"), "rclone must stop because of our SIGTERM")
        #expect(!log.text.contains("panic:"), "rclone panicked while stopping")
        #expect(!log.text.contains(endpoint.password), "the rc password must not reach rclone's INFO log")
    }

    private func exercise(_ rc: RcClient, endpoint: RcEndpoint, davPort: UInt16, src: URL, expectedPID: Int32) async throws {
        // Ready: core/pid answers and decodes {"pid": Int}.
        let pid = try await poll("core/pid", every: .milliseconds(100), for: .seconds(15)) { try? await rc.pid() }
        #expect(pid == expectedPID)
        #expect(try await rc.version().hasPrefix("v1.76"))

        // Before any write: nothing queued, idle stats decode.
        #expect(try await rc.vfsQueue().isEmpty)
        let idle = try await rc.coreStats()
        #expect(idle.errors == 0)

        // PUT a file over WebDAV; it waits in the write-back queue.
        let payload = Data("hello from I1 \(UUID())\n".utf8)
        var put = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(davPort)/hello.txt")))
        put.httpMethod = "PUT"
        let (_, putResponse) = try await URLSession.shared.upload(for: put, from: payload)
        #expect([200, 201, 204].contains((putResponse as? HTTPURLResponse)?.statusCode ?? 0))

        let queued = try await poll("vfs/queue shows hello.txt", every: .milliseconds(100), for: .seconds(10)) {
            try? await rc.vfsQueue().first { $0.name == "hello.txt" }
        }
        #expect(queued.size == Int64(payload.count))
        #expect(!queued.uploading)
        let before = try #require(try await rc.vfsStats().diskCache)
        #expect(before.uploadsQueued + before.uploadsInProgress >= 1)
        #expect(!FileManager.default.fileExists(atPath: src.appending(path: "hello.txt").path))

        // Expire it now: it uploads, the queue drains and the stats count changes.
        try await rc.setQueueExpiry(id: queued.id, expiry: -1e9)
        _ = try await poll("queue drained", every: .milliseconds(100), for: .seconds(15)) {
            (try? await rc.vfsQueue().isEmpty) == true ? true : nil
        }
        _ = try await poll("upload landed", every: .milliseconds(100), for: .seconds(10)) {
            (try? Data(contentsOf: src.appending(path: "hello.txt"))) == payload ? true : nil
        }
        let after = try #require(try await rc.vfsStats().diskCache)
        #expect(after.uploadsQueued == 0)
        #expect(after.uploadsInProgress == 0)
        #expect(after.path.contains("/cache/vfs/"))
        #expect(after.pathMeta.contains("/cache/vfsMeta/"))

        // Refresh: one dir non-recursive (verified shape {"result":{"sub":"OK"}}), then the root recursively.
        try await rc.refresh(dirs: ["sub"], recursive: false)
        try await rc.refresh(dirs: [], recursive: true)
        try await rc.refresh(dirs: ["sub", "other"], recursive: false)
        // A missing dir is still HTTP 200, with the error text in place of "OK" (observed here).
        await #expect(throws: RcError.http(status: 200, body: "vfs/refresh gone: file does not exist")) {
            try await rc.refresh(dirs: ["sub", "gone"], recursive: false)
        }

        // Space usage of the local backend (the host disk).
        let usage = try await rc.about(fs: ":local:\(src.path)")
        #expect((usage.total ?? 0) > 0)

        // Wrong password → .unauthorized.
        var wrong = endpoint
        wrong.password = "FIXTURE-SECRET-1-not-the-real-one"
        await #expect(throws: RcError.unauthorized) { try await RcClient(endpoint: wrong).vfsStats() }

        // No credentials at all → 401 on the "NoAuth" stats calls too (review finding 11).
        for path in ["vfs/stats", "vfs/queue", "core/stats"] {
            var bare = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(endpoint.port)/\(path)")))
            bare.httpMethod = "POST"
            bare.httpBody = Data("{}".utf8)
            bare.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let (body, response) = try await URLSession.shared.data(for: bare)
            #expect((response as? HTTPURLResponse)?.statusCode == 401, "\(path)")
            #expect(String(decoding: body, as: UTF8.self).hasPrefix("401 Unauthorized"), "\(path)")
        }

        // A typed envelope error with its status.
        await #expect {
            try await rc.about(fs: "nosuchremote:")
        } throws: { error in
            guard case RcError.http(let status, let body) = error else { return false }
            return status == 500 && !body.contains(endpoint.password)
        }
    }

    private struct TimedOut: Error, CustomStringConvertible {
        var description: String
    }

    private func poll<T>(_ what: String, every interval: Duration, for limit: Duration,
                         _ attempt: () async -> T?) async throws -> T {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if let value = await attempt() { return value }
            try await Task.sleep(for: interval)
        }
        throw TimedOut(description: "timed out waiting for \(what)")
    }
}

/// Drains rclone's stdout and stderr (so the pipes never fill) and keeps the text for diagnostics.
private final class LogCollector: Sendable {
    private final class Lines: Sendable {
        let value = Mutex<[String]>([])
    }

    private let lines = Lines()
    private let readers: [Task<Void, Never>]

    init(_ process: any RunningProcess) {
        let lines = self.lines
        readers = [process.stderrLines, process.stdoutLines].map { stream in
            Task {
                for await line in stream { lines.value.withLock { $0.append(line) } }
            }
        }
    }

    var text: String { lines.value.withLock { $0.joined(separator: "\n") } }

    func finished() async {
        for reader in readers { await reader.value }
    }
}
