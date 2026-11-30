import Foundation
import Testing
@testable import FlashDriveCore

@Suite("SystemProcessRunner")
struct SystemProcessRunnerTests {
    let runner = SystemProcessRunner()
    static let env = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]

    func spec(_ path: String, _ args: [String], env: [String: String] = Self.env) -> ProcessSpec {
        ProcessSpec(executable: URL(fileURLWithPath: path), arguments: args, environment: env)
    }

    @Test func echoCollectsStdout() async throws {
        let result = try await runner.run(spec("/bin/echo", ["hello", "world"]), stdin: nil, timeout: .seconds(5))
        #expect(result.exitCode == 0)
        #expect(String(decoding: result.stdout, as: UTF8.self) == "hello world\n")
        #expect(result.stderr.isEmpty)
    }

    @Test func nonZeroExitCode() async throws {
        let result = try await runner.run(spec("/bin/sh", ["-c", "exit 3"]), stdin: nil, timeout: .seconds(5))
        #expect(result.exitCode == 3)
    }

    @Test func stderrIsSeparate() async throws {
        let result = try await runner.run(spec("/bin/sh", ["-c", "echo out; echo err 1>&2"]), stdin: nil, timeout: .seconds(5))
        #expect(String(decoding: result.stdout, as: UTF8.self) == "out\n")
        #expect(String(decoding: result.stderr, as: UTF8.self) == "err\n")
    }

    @Test func sleepIsKilledAfterTimeout() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: ProcessError.timedOut) {
            _ = try await runner.run(spec("/bin/sleep", ["30"]), stdin: nil, timeout: .milliseconds(300))
        }
        #expect(clock.now - start < .seconds(5))
    }

    @Test func environmentIsExactlyTheSpec() async throws {
        let result = try await runner.run(spec("/usr/bin/env", [], env: ["ONLY_ME": "1"]), stdin: nil, timeout: .seconds(5))
        #expect(String(decoding: result.stdout, as: UTF8.self) == "ONLY_ME=1\n")
    }

    @Test func stdinIsDelivered() async throws {
        let result = try await runner.run(spec("/bin/cat", []), stdin: Data("piped\n".utf8), timeout: .seconds(5))
        #expect(String(decoding: result.stdout, as: UTF8.self) == "piped\n")
    }

    // MARK: stdin is /dev/null unless `run` is given data (§3.0, Δ21)

    @Test func runWithoutStdinReadsEndOfInputAtOnce() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        // `cat` with an inherited terminal or an open pipe would block until the timeout.
        let result = try await runner.run(spec("/bin/cat", []), stdin: nil, timeout: .seconds(10))
        #expect(result.exitCode == 0)
        #expect(result.stdout.isEmpty)
        #expect(clock.now - start < .seconds(3))
    }

    @Test func runWithoutStdinCannotHangOnAPrompt() async throws {
        let prompt = "printf 'Continue? '; if read answer; then echo got; else echo eof; fi"
        let result = try await runner.run(spec("/bin/sh", ["-c", prompt]), stdin: nil, timeout: .seconds(10))
        #expect(String(decoding: result.stdout, as: UTF8.self) == "Continue? eof\n")
    }

    @Test func runWithoutStdinIsTheNullDevice() async throws {
        let result = try await runner.run(spec("/usr/bin/stat", ["-L", "-f", "%Sr", "/dev/stdin"]),
                                          stdin: nil, timeout: .seconds(5))
        #expect(String(decoding: result.stdout, as: UTF8.self) == "null\n")
    }

    @Test func launchStdinIsAlwaysTheNullDevice() async throws {
        let child = try runner.launch(spec("/bin/sh", ["-c",
            "stat -L -f %Sr /dev/stdin; if read answer; then echo got; else echo eof; fi"]))
        var out: [String] = []
        for await line in child.stdoutLines { out.append(line) }
        #expect(out == ["null", "eof"])
        #expect(await child.waitForExit() == 0)
    }

    // MARK: qualityOfService reaches the child's Process (§3.0, Δ20)

    @Test func specQualityOfServiceDefaultsToDefault() {
        let plain = spec("/bin/echo", [])
        #expect(plain.qualityOfService == .default)
        var mount = plain
        mount.qualityOfService = .userInitiated
        #expect(mount != plain)
    }

    @Test(arguments: [QualityOfService.userInitiated, .default, .utility, .background, .userInteractive])
    func qualityOfServiceReachesTheProcess(_ qos: QualityOfService) {
        let s = ProcessSpec(executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["x"],
                            environment: Self.env, qualityOfService: qos)
        let process = SystemRunningProcess.makeProcess(s)
        #expect(process.qualityOfService == qos)
        #expect(process.executableURL == s.executable)
        #expect(process.arguments == ["x"])
        #expect(process.environment == Self.env)
    }

    @Test func launchedChildWithQualityOfServiceRuns() async throws {
        var s = spec("/bin/echo", ["ok"])
        s.qualityOfService = .userInitiated
        let result = try await runner.run(s, stdin: nil, timeout: .seconds(5))
        #expect(String(decoding: result.stdout, as: UTF8.self) == "ok\n")
        let child = try runner.launch(s)
        #expect(await child.waitForExit() == 0)
    }

    @Test func currentDirectoryIsApplied() async throws {
        var s = spec("/bin/pwd", [])
        s.currentDirectory = URL(fileURLWithPath: "/usr", isDirectory: true)
        let result = try await runner.run(s, stdin: nil, timeout: .seconds(5))
        #expect(String(decoding: result.stdout, as: UTF8.self) == "/usr\n")
    }

    @Test func missingExecutable() async {
        let url = URL(fileURLWithPath: "/nonexistent/flashdrive-test-binary")
        await #expect(throws: ProcessError.executableMissing(url)) {
            _ = try await runner.run(ProcessSpec(executable: url, arguments: [], environment: [:]), stdin: nil, timeout: .seconds(1))
        }
        #expect(throws: ProcessError.executableMissing(url)) {
            _ = try runner.launch(ProcessSpec(executable: url, arguments: [], environment: [:]))
        }
    }

    @Test func launchStreamsLinesAndExits() async throws {
        let child = try runner.launch(spec("/bin/sh", ["-c", "echo one; echo two; printf partial; echo e1 1>&2; exit 4"]))
        #expect(child.pid > 0)
        var out: [String] = []
        for await line in child.stdoutLines { out.append(line) }
        var err: [String] = []
        for await line in child.stderrLines { err.append(line) }
        #expect(out == ["one", "two", "partial"])
        #expect(err == ["e1"])
        #expect(await child.waitForExit() == 4)
    }

    @Test func signalTerminateGives143() async throws {
        let child = try runner.launch(spec("/bin/sleep", ["30"]))
        try await Task.sleep(for: .milliseconds(100))
        child.signal(.terminate)
        #expect(await child.waitForExit() == 143)
        // A second wait returns the same status immediately.
        #expect(await child.waitForExit() == 143)
    }

    @Test func signalAfterExitIsHarmless() async throws {
        let child = try runner.launch(spec("/usr/bin/true", []))
        #expect(await child.waitForExit() == 0)
        child.signal(.kill)
    }
}
