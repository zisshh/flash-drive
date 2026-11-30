// FROZEN CONTRACT (S0). Child processes, 01-architecture.md §3.0. Real implementation: Support/SystemProcessRunner.swift.
import Foundation

public struct ProcessSpec: Equatable, Sendable {
    public var executable: URL
    public var arguments: [String]
    /// The FULL child environment. Nothing is inherited from the app (§4.1).
    public var environment: [String: String]
    public var currentDirectory: URL?
    /// Copied to `Process.qualityOfService`. Mount children use `.userInitiated` (§4.2, 07 D17); others `.default`.
    public var qualityOfService: QualityOfService

    public init(executable: URL, arguments: [String], environment: [String: String], currentDirectory: URL? = nil,
                qualityOfService: QualityOfService = .default) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.currentDirectory = currentDirectory
        self.qualityOfService = qualityOfService
    }

    /// argv (redacted by `Redactor`) plus environment KEYS only, never values. Safe to log.
    public var redactedDescription: String {
        let argv = ([executable.path] + Redactor.redact(arguments: arguments)).map { arg in
            arg.contains(" ") || arg.isEmpty ? "\"\(arg)\"" : arg
        }
        let keys = environment.keys.sorted().joined(separator: ", ")
        return argv.joined(separator: " ") + " [env keys: \(keys)]"
    }
}

public struct ProcessResult: Equatable, Sendable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: Data

    public init(exitCode: Int32, stdout: Data = Data(), stderr: Data = Data()) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum ProcessError: Error, Equatable {
    case launchFailed(String), timedOut, executableMissing(URL)
}

public protocol RunningProcess: AnyObject, Sendable {
    var pid: Int32 { get }
    /// Line-buffered, without the trailing newline. Single consumer; finishes when the pipe closes.
    var stderrLines: AsyncStream<String> { get }
    var stdoutLines: AsyncStream<String> { get }
    /// Termination status, or 128+signal if the child was killed by a signal.
    func waitForExit() async -> Int32
    func signal(_ sig: ProcessSignal)
}

public enum ProcessSignal: Int32, Sendable {
    case interrupt = 2, terminate = 15, kill = 9
}

public protocol ProcessRunning: Sendable {
    /// Short-lived command; collects output; kills it after `timeout`.
    /// `stdin == nil` → the child's stdin is /dev/null, so a prompt reads end-of-input and fails fast (08 D1).
    func run(_ spec: ProcessSpec, stdin: Data?, timeout: Duration) async throws -> ProcessResult
    /// Long-lived child (rclone mount, rclone config create). stdin is always /dev/null (08 D1).
    func launch(_ spec: ProcessSpec) throws -> any RunningProcess
}
