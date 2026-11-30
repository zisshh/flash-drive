import Foundation
import Testing
@testable import FlashDriveCore

/// I4 (01-architecture.md §8.2): the real `MountProbe` (exact §3.2 argv) with real rclone and FUSE-T. No cloud account.
///
/// Runs only with `scripts/integration.sh --fuse` (FLASHDRIVE_FUSE=1) on a Mac where FUSE-T is really installed
/// (`/usr/local/lib/libfuse-t.dylib`); anywhere else it is skipped and nothing is spawned or mounted.
/// - Extension on (the default expectation): `.ok`.
/// - Extension off (toggle it by hand in System Settings → General → Login Items & Extensions → File System
///   Extensions, then run with `FLASHDRIVE_FUSE_EXTENSION=off`): `.extensionDisabled`. The probe.log lines are
///   printed so they can be saved as the F3 fixture and replace `MountProbe.extensionDisabledMarkers`.
///
/// Everything rclone writes stays in the scratch folder: `--config`, `--cache-dir` and `--log-file` point there
/// (review finding 13), and the child's HOME is the scratch folder too, so ~/.config/rclone is never touched.
@Suite("I4 MountProbe against FUSE-T", .serialized)
struct MountProbeIntegrationTests {
    static let fuseTInstalled = FileManager.default.fileExists(atPath: FuseRuntimeDetector.fuseTLibrary.path)

    @Test(.enabled(if: fuseTInstalled, "no FUSE-T runtime installed (/usr/local/lib/libfuse-t.dylib is missing)"),
          .requiresFuse)
    func probeAgainstTheRealRuntime() async throws {
        let scratch = try IntegrationGate.scratchDirectory("i4").resolvingSymlinksInPath()
        let runner = SystemProcessRunner()
        let fs = LocalFileSystem()
        let mnt = scratch.appending(path: "mnt", directoryHint: .isDirectory)
        defer {
            // Never delete through a live mount.
            if fs.mountEntry(at: mnt) == nil { try? FileManager.default.removeItem(at: scratch) }
        }

        let install = try await RcloneLocator(runner: runner, fs: fs, home: scratch)
            .locate(override: try IntegrationGate.rclone()).get()
        #expect(install.supportsMount)
        let report = await FuseRuntimeDetector(runner: runner, fs: fs, home: scratch).detect()
        let runtime = try #require(report.preferred(.fuseT), "detector did not report FUSE-T: \(report)")
        #expect(runtime.kind == .fuseT)
        print("I4: pluginkit says FUSE-T extension is \(report.extensionState[.fuseT] ?? .unknown)")

        let probe = MountProbe(runner: runner, fs: fs, clock: SystemClock(), home: scratch)
        let started = ContinuousClock.now
        let result = await probe.probe(runtime: runtime, rclone: install, scratch: scratch)
        print("I4: probe result \(result) after \(ContinuousClock.now - started)")
        let log = (try? String(contentsOf: scratch.appending(path: "probe.log"), encoding: .utf8)) ?? "<no probe.log>"
        print("I4: probe.log ----\n\(log)\nI4: ---- end of probe.log")

        // Nothing is left behind: no mount, no rclone child working in this scratch folder.
        #expect(fs.mountEntry(at: mnt) == nil)
        let pgrep = try await runner.run(
            ProcessSpec(executable: URL(fileURLWithPath: "/usr/bin/pgrep"), arguments: ["-f", scratch.path],
                        environment: IntegrationGate.childEnvironment(home: scratch)),
            stdin: nil, timeout: .seconds(5))
        #expect(pgrep.exitCode == 1, "a process still references the scratch folder")

        if ProcessInfo.processInfo.environment["FLASHDRIVE_FUSE_EXTENSION"] == "off" {
            guard case .extensionDisabled = result else {
                Issue.record("expected .extensionDisabled with the extension off, got \(result)")
                return
            }
        } else {
            guard case .ok = result else {
                Issue.record("expected .ok, got \(result)")
                return
            }
        }
    }
}
