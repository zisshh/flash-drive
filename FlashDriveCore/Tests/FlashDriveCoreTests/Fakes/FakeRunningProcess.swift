import Foundation
import Synchronization
@testable import FlashDriveCore

/// A scripted child process. The test controls its output lines, its exit code and when it exits.
///
///     let child = FakeRunningProcess(pid: 42, stderr: ["starting"])   // runs until exit(_:) or a signal
///     child.emitStderr("bind: address already in use")
///     child.exit(1)
///
/// Signals are recorded. By default `.terminate` exits 143, `.interrupt` 130 and `.kill` 137 (as rclone does,
/// 06 §4.4); set `exitOnSignal` to change that, or remove an entry to make the child ignore that signal.
public final class FakeRunningProcess: RunningProcess {
    public let pid: Int32
    public let stdoutLines: AsyncStream<String>
    public let stderrLines: AsyncStream<String>

    private let stdoutSink: AsyncStream<String>.Continuation
    private let stderrSink: AsyncStream<String>.Continuation
    private let state: Mutex<State>

    private struct State {
        var exitCode: Int32?
        var waiters: [CheckedContinuation<Int32, Never>] = []
        var signals: [ProcessSignal] = []
        var exitOnSignal: [ProcessSignal: Int32]
    }

    /// - Parameter exitCode: if set, the child exits with it right after emitting the initial lines.
    public init(pid: Int32 = 4242, stdout: [String] = [], stderr: [String] = [], exitCode: Int32? = nil,
                exitOnSignal: [ProcessSignal: Int32] = [.terminate: 143, .interrupt: 130, .kill: 137]) {
        self.pid = pid
        (stdoutLines, stdoutSink) = AsyncStream.makeStream(of: String.self)
        (stderrLines, stderrSink) = AsyncStream.makeStream(of: String.self)
        state = Mutex(State(exitOnSignal: exitOnSignal))
        stdout.forEach { stdoutSink.yield($0) }
        stderr.forEach { stderrSink.yield($0) }
        if let exitCode { exit(exitCode) }
    }

    public func emitStdout(_ line: String) { stdoutSink.yield(line) }
    public func emitStderr(_ line: String) { stderrSink.yield(line) }

    /// Ends both streams and wakes every `waitForExit()`. Later calls are ignored.
    public func exit(_ code: Int32) {
        let waiters = state.withLock { s -> [CheckedContinuation<Int32, Never>]? in
            guard s.exitCode == nil else { return nil }
            s.exitCode = code
            defer { s.waiters = [] }
            return s.waiters
        }
        guard let waiters else { return }
        stdoutSink.finish()
        stderrSink.finish()
        waiters.forEach { $0.resume(returning: code) }
    }

    public var hasExited: Bool { state.withLock { $0.exitCode != nil } }
    public var exitCode: Int32? { state.withLock { $0.exitCode } }
    public var receivedSignals: [ProcessSignal] { state.withLock { $0.signals } }

    public func setExitOnSignal(_ sig: ProcessSignal, code: Int32?) {
        state.withLock { $0.exitOnSignal[sig] = code }
    }

    public func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            state.withLock { s in
                if let code = s.exitCode {
                    continuation.resume(returning: code)
                } else {
                    s.waiters.append(continuation)
                }
            }
        }
    }

    public func signal(_ sig: ProcessSignal) {
        let code = state.withLock { s -> Int32? in
            s.signals.append(sig)
            return s.exitCode == nil ? s.exitOnSignal[sig] : nil
        }
        if let code { exit(code) }
    }
}
