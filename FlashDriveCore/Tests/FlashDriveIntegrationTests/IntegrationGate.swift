import Foundation
import Testing
@testable import FlashDriveCore

/// Integration tests use real rclone (and optionally FUSE or the Keychain), so they only run when asked to
/// (01-architecture.md §8.2). `scripts/integration.sh` sets the flags. Usage:
///
///     @Test(.requiresRclone) func serveWebdav() async throws {
///         let rclone = try IntegrationGate.rclone()
///         let dir = try IntegrationGate.scratchDirectory("i1")
///         ...
///     }
///
/// Flags:
/// - `FLASHDRIVE_INTEGRATION=1`: master switch.
/// - `FLASHDRIVE_RCLONE=<path>`: the rclone binary (scripts/integration.sh defaults it to the verified copy in .tools/).
/// - `FLASHDRIVE_FUSE=1`: FUSE-T is installed and its extension is on (I3, I4).
/// - `FLASHDRIVE_KEYCHAIN=1`: may write to the login keychain (I5).
public enum IntegrationGate {
    static var environment: [String: String] { ProcessInfo.processInfo.environment }

    public static var isEnabled: Bool { environment["FLASHDRIVE_INTEGRATION"] == "1" }
    public static var fuseEnabled: Bool { isEnabled && environment["FLASHDRIVE_FUSE"] == "1" }
    public static var keychainEnabled: Bool { isEnabled && environment["FLASHDRIVE_KEYCHAIN"] == "1" }

    /// `FLASHDRIVE_RCLONE`, if it names an executable file.
    public static var rcloneURL: URL? {
        guard let path = environment["FLASHDRIVE_RCLONE"], !path.isEmpty,
              FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    public static var rcloneAvailable: Bool { isEnabled && rcloneURL != nil }

    public struct NotConfigured: Error, CustomStringConvertible {
        public var description: String
    }

    public static func rclone() throws -> URL {
        guard let url = rcloneURL else {
            throw NotConfigured(description: "set FLASHDRIVE_RCLONE to an executable rclone binary")
        }
        return url
    }

    /// A fresh, unique folder under the system temp dir. The test owns it; nothing else is touched.
    public static func scratchDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "flashdrive-it-\(label)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The child environment integration tests should use: built from scratch, like §4.1.
    public static func childEnvironment(home: URL, extra: [String: String] = [:]) -> [String: String] {
        var env = [
            "HOME": home.path,
            "TMPDIR": FileManager.default.temporaryDirectory.path,
            "LANG": "en_US.UTF-8",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"
        ]
        env.merge(extra) { _, new in new }
        return env
    }
}

extension Trait where Self == ConditionTrait {
    /// FLASHDRIVE_INTEGRATION=1.
    public static var integration: Self {
        .enabled(if: IntegrationGate.isEnabled, "set FLASHDRIVE_INTEGRATION=1 (scripts/integration.sh)")
    }

    /// FLASHDRIVE_INTEGRATION=1 and FLASHDRIVE_RCLONE=<executable>.
    public static var requiresRclone: Self {
        .enabled(if: IntegrationGate.rcloneAvailable, "set FLASHDRIVE_INTEGRATION=1 and FLASHDRIVE_RCLONE=<path>")
    }

    /// Additionally FLASHDRIVE_FUSE=1.
    public static var requiresFuse: Self {
        .enabled(if: IntegrationGate.rcloneAvailable && IntegrationGate.fuseEnabled, "set FLASHDRIVE_FUSE=1")
    }

    /// Additionally FLASHDRIVE_KEYCHAIN=1.
    public static var requiresKeychain: Self {
        .enabled(if: IntegrationGate.keychainEnabled, "set FLASHDRIVE_KEYCHAIN=1")
    }
}

/// Proves the gate itself: skipped by default, and when enabled, the configured rclone really runs.
/// `--config` and `--cache-dir` point into a scratch folder so the user's ~/.config/rclone is never touched (06 §6 item 1).
@Suite("IntegrationGate")
struct IntegrationGateTests {
    @Test(.requiresRclone) func configuredRcloneRuns() async throws {
        let rclone = try IntegrationGate.rclone()
        let scratch = try IntegrationGate.scratchDirectory("gate")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let spec = ProcessSpec(
            executable: rclone,
            arguments: ["version", "--config", scratch.appending(path: "probe.conf").path,
                        "--cache-dir", scratch.appending(path: "cache").path],
            environment: IntegrationGate.childEnvironment(home: scratch))
        let result = try await SystemProcessRunner().run(spec, stdin: nil, timeout: .seconds(10))
        #expect(result.exitCode == 0)
        let firstLine = String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").first ?? ""
        let version = SemanticVersion(parsing: String(firstLine.dropFirst("rclone ".count)))
        #expect(try #require(version) >= SemanticVersion(major: 1, minor: 76, patch: 0))
    }
}
