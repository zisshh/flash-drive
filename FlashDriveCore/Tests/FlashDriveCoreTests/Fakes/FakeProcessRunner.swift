import Foundation
import Synchronization
@testable import FlashDriveCore

/// Scripted `ProcessRunning`. Rules match on executable (optional) plus an argv prefix; the first matching
/// rule wins; a `once` rule is consumed when used, so sequences can be scripted. Every spec is recorded.
///
///     let runner = FakeProcessRunner()
///     runner.on(argsPrefix: ["version"], respond: .result(ProcessResult(exitCode: 0, stdout: Data("rclone v1.76.0\n".utf8))))
///     runner.on(argsPrefix: ["mount"], respond: .process { FakeRunningProcess(pid: 7) })
///     ... exercise the code ...
///     #expect(runner.recorded.last?.environment["RCLONE_RC_PASS"] != nil)
///
/// With no matching rule, `run` and `launch` throw `ProcessError.launchFailed("no fake rule for …")`.
/// `run` with a `.process` rule waits for that fake to exit and returns its scripted lines as output.
public final class FakeProcessRunner: ProcessRunning {
    public enum Response: Sendable {
        case result(ProcessResult)
        case failure(ProcessError)
        /// A fresh child per call (a factory, so a reused rule never hands out an exited process).
        case process(@Sendable () -> FakeRunningProcess)
    }

    public struct Rule: Sendable {
        public var executable: URL?
        public var argsPrefix: [String]
        public var once: Bool
        public var response: Response

        func matches(_ spec: ProcessSpec) -> Bool {
            if let executable, executable.standardizedFileURL != spec.executable.standardizedFileURL { return false }
            return spec.arguments.starts(with: argsPrefix)
        }
    }

    private struct State {
        var rules: [Rule] = []
        var recorded: [ProcessSpec] = []
        var stdins: [Data?] = []
        var launched: [FakeRunningProcess] = []
    }

    private let state = Mutex(State())

    public init() {}

    /// `first` puts the rule ahead of every earlier one, so a test can override a harness's default rule.
    public func on(_ executable: URL? = nil, argsPrefix: [String] = [], once: Bool = false, first: Bool = false,
                   respond: Response) {
        let rule = Rule(executable: executable, argsPrefix: argsPrefix, once: once, response: respond)
        state.withLock { first ? $0.rules.insert(rule, at: 0) : $0.rules.append(rule) }
    }

    /// Every spec passed to `run` or `launch`, in order.
    public var recorded: [ProcessSpec] { state.withLock { $0.recorded } }
    /// The stdin passed to each `run` (nil for `launch`), aligned with `recorded`.
    public var recordedStdin: [Data?] { state.withLock { $0.stdins } }
    /// Every fake child handed out, in order.
    public var launched: [FakeRunningProcess] { state.withLock { $0.launched } }

    public func run(_ spec: ProcessSpec, stdin: Data?, timeout: Duration) async throws -> ProcessResult {
        switch try take(spec, stdin: stdin) {
        case .result(let result):
            return result
        case .failure(let error):
            throw error
        case .process(let make):
            let child = make()
            state.withLock { $0.launched.append(child) }
            var out: [String] = []
            var err: [String] = []
            for await line in child.stdoutLines { out.append(line) }
            for await line in child.stderrLines { err.append(line) }
            let code = await child.waitForExit()
            return ProcessResult(exitCode: code,
                                 stdout: Data(out.map { $0 + "\n" }.joined().utf8),
                                 stderr: Data(err.map { $0 + "\n" }.joined().utf8))
        }
    }

    public func launch(_ spec: ProcessSpec) throws -> any RunningProcess {
        switch try take(spec, stdin: nil) {
        case .process(let make):
            let child = make()
            state.withLock { $0.launched.append(child) }
            return child
        case .failure(let error):
            throw error
        case .result(let result):
            // A finished child that prints the scripted output.
            let child = FakeRunningProcess(
                stdout: String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init),
                stderr: String(decoding: result.stderr, as: UTF8.self).split(separator: "\n").map(String.init),
                exitCode: result.exitCode)
            state.withLock { $0.launched.append(child) }
            return child
        }
    }

    private func take(_ spec: ProcessSpec, stdin: Data?) throws -> Response {
        let response = state.withLock { s -> Response? in
            s.recorded.append(spec)
            s.stdins.append(stdin)
            guard let index = s.rules.firstIndex(where: { $0.matches(spec) }) else { return nil }
            let rule = s.rules[index]
            if rule.once { s.rules.remove(at: index) }
            return rule.response
        }
        guard let response else {
            throw ProcessError.launchFailed("no fake rule for \(spec.redactedDescription)")
        }
        return response
    }
}
