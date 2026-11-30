import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// I2 (01-architecture.md §8.2): the real `RemoteStore` and real rclone, `local` backend only, in a scratch folder.
/// The helper is a tiny script in the scratch folder that prints a fixed password, so the Keychain is never used.
///
/// Proves: `config encryption set` runs on the new path before `config create` writes into it; no file under
/// `remotes/` ever holds the plaintext folder path (sampled continuously while the add runs); the result is an
/// encrypted 0600 file; `listremotes` and `about` read it back through the password command; a failing helper gives
/// `.configPasswordUnavailable` for both add and list; the mount source `<id>:<rootPath>` lists the folder while the
/// bare `<id>:` does not; `remove` deletes the file.
@Suite("I2 RemoteStore with the local backend", .serialized)
struct RemoteStoreLocalIntegrationTests {
    struct FixedLocator: RcloneLocating {
        static let minimumVersion = SemanticVersion(major: 1, minor: 76, patch: 0)
        let url: URL
        func locate(override: URL?) async -> Result<RcloneInstall, RcloneProblem> {
            .success(RcloneInstall(url: url, version: Self.minimumVersion, goTags: ["cmount"], supportsMount: true))
        }
    }

    /// Reads every file under `remotes/` over and over until stopped; remembers any file that held `marker`.
    final class PlaintextSampler: Sendable {
        private let state = Mutex<(samples: Int, leaks: [String], stop: Bool)>((0, [], false))

        func run(_ dir: URL, marker: Data) async {
            while !state.withLock({ $0.stop }) {
                let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
                for file in files {
                    if let data = try? Data(contentsOf: file), data.range(of: marker) != nil {
                        state.withLock { $0.leaks.append(file.lastPathComponent) }
                    }
                }
                state.withLock { $0.samples += 1 }
                await Task.yield()
            }
        }

        func stop() { state.withLock { $0.stop = true } }
        var samples: Int { state.withLock { $0.samples } }
        var leaks: [String] { state.withLock { $0.leaks } }
    }

    static func script(_ url: URL, _ body: String) throws {
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    static func events(_ stream: AsyncThrowingStream<AuthProgress, any Error>) async -> ([AuthProgress], (any Error)?) {
        var events: [AuthProgress] = []
        do {
            for try await event in stream { events.append(event) }
            return (events, nil)
        } catch {
            return (events, error)
        }
    }

    /// `rclone lsf <source>` on the remote's own encrypted config, through the password command.
    static func lsf(_ source: String, rclone: URL, conf: URL, helper: URL, cwd: URL) async throws -> [String] {
        let spec = ProcessSpec(
            executable: rclone,
            arguments: ["lsf", source, "--config", conf.path,
                        "--password-command", PasswordCommandQuoting.quote(helper, [PasswordHelperFlag.argument]),
                        "--ask-password=false"],
            environment: IntegrationGate.childEnvironment(home: cwd), currentDirectory: cwd)
        let result = try await SystemProcessRunner().run(spec, stdin: nil, timeout: .seconds(30))
        #expect(result.exitCode == 0, "lsf \(source): \(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init).sorted()
    }

    @Test(.requiresRclone) func localRemoteIsEncryptedFromTheStartAndReadableThroughTheHelper() async throws {
        let rclone = try IntegrationGate.rclone()
        let scratch = try IntegrationGate.scratchDirectory("i2")
        defer { try? FileManager.default.removeItem(at: scratch) }

        let marker = "PLAINTEXT-MARKER-\(UUID().uuidString.prefix(8))"
        let folder = scratch.appending(path: "src-\(marker)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: folder.appending(path: "hello.txt"))

        let goodHelper = scratch.appending(path: "good-helper.sh")
        try Self.script(goodHelper, "printf '%s' 'i2-fixed-config-password'")
        let badHelper = scratch.appending(path: "bad-helper.sh")
        try Self.script(badHelper, "echo '\(PasswordHelper.unavailableMessage)' >&2\nexit 1")

        let paths = AppPaths.standard(home: scratch)
        func store(_ helper: URL) -> RemoteStore {
            RemoteStore(runner: SystemProcessRunner(), locator: FixedLocator(url: rclone), paths: paths,
                        fs: LocalFileSystem(), helperExecutable: helper, clock: SystemClock())
        }

        // Add, while sampling remotes/ for the plaintext path.
        let good = store(goodHelper)
        try FileManager.default.createDirectory(at: paths.remotesDir, withIntermediateDirectories: true)
        let sampler = PlaintextSampler()
        let sampling = Task.detached { await sampler.run(paths.remotesDir, marker: Data(marker.utf8)) }
        let (events, error) = await Self.events(good.add(.local(displayName: "Local Test", path: folder)))
        sampler.stop()
        await sampling.value
        #expect(error == nil, "add failed: \(String(describing: error))")
        guard case .finished(let record)? = events.last else {
            Issue.record("no .finished event: \(events)")
            return
        }
        #expect(events == [.starting, .saving, .finished(record)])
        #expect(record.id == "local_test")
        #expect(sampler.samples > 0)
        #expect(sampler.leaks.isEmpty, "plaintext path seen in: \(sampler.leaks)")

        // The file: encrypted (after rclone's comment header), 0600, no plaintext path.
        let conf = paths.configFile(for: record.id)
        let bytes = try Data(contentsOf: conf)
        let text = String(decoding: bytes, as: UTF8.self)
        let firstContent = text.split(whereSeparator: \.isNewline).first { !$0.hasPrefix("#") }
        #expect(firstContent?.hasPrefix("RCLONE_ENCRYPT_V0:") == true, "not encrypted:\n\(text)")
        #expect(bytes.range(of: Data(marker.utf8)) == nil)
        #expect(!text.contains("type = local"))
        let mode = try FileManager.default.attributesOfItem(atPath: conf.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        // Read back through the password command; the folder travels as rootPath.
        #expect(try await good.list() == [record])
        #expect(record.rootPath == folder.standardizedFileURL.path)
        let usage = try await good.spaceUsage(record.id)
        #expect((usage?.total ?? 0) > 0)

        // The mount source MountCommandBuilder builds (`<id>:<rootPath>`) lists the folder; the bare `<id>:` is
        // rclone's working directory instead (here: the scratch folder), the trap a named local remote sets.
        let plan = try MountCommandBuilder(home: scratch, temporaryDirectory: FileManager.default.temporaryDirectory)
            .plan(remote: try #require(try await good.list().first), route: .nfsmount, runtime: nil,
                  rclone: try await FixedLocator(url: rclone).locate(override: nil).get(),
                  settings: FlashDriveSettings(mountRoot: scratch.appending(path: "mnt", directoryHint: .isDirectory)),
                  paths: paths, rc: RcEndpoint(port: 1, user: "i2-user", password: "i2-unused"),
                  helperExecutable: goodHelper)
        let source = plan.spec.arguments[1]
        #expect(source == "local_test:\(folder.standardizedFileURL.path)")
        #expect(try await Self.lsf(source, rclone: rclone, conf: conf, helper: goodHelper, cwd: scratch) == ["hello.txt"])
        let bare = try await Self.lsf("local_test:", rclone: rclone, conf: conf, helper: goodHelper, cwd: scratch)
        #expect(!bare.contains("hello.txt"))
        #expect(bare.contains("src-\(marker)/"), "bare <id>: should be the working directory: \(bare)")

        // A failing helper: list and a new add both report the password, and the add leaves nothing behind.
        let bad = store(badHelper)
        await #expect(throws: RemoteStoreError.configPasswordUnavailable) { try await bad.list() }
        let (badEvents, badError) = await Self.events(bad.add(.local(displayName: "Second", path: folder)))
        #expect(badError as? RemoteStoreError == .configPasswordUnavailable)
        #expect(badEvents == [.starting])
        #expect(!FileManager.default.fileExists(atPath: paths.configFile(for: "second").path))
        #expect(try await good.list() == [record])

        // Remove.
        try await good.remove(record.id)
        #expect(!FileManager.default.fileExists(atPath: conf.path))
        #expect(try await good.list().isEmpty)
    }
}
