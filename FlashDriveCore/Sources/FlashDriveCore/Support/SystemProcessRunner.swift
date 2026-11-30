import Darwin
import Foundation
import Synchronization

/// Runs children with Foundation `Process` and pipes. No shell is ever involved: the executable gets exactly
/// `spec.arguments` and exactly `spec.environment` (nothing inherited; §4.1).
/// Every child's stdin is /dev/null unless `run` is given data, so a prompt reads end-of-input at once (08 D1).
/// `spec.qualityOfService` is copied to `Process.qualityOfService` (07 D17).
public struct SystemProcessRunner: ProcessRunning {
    /// After SIGTERM on timeout, wait this long before SIGKILL.
    public var killGrace: Duration

    public init(killGrace: Duration = .seconds(2)) {
        self.killGrace = killGrace
    }

    public func run(_ spec: ProcessSpec, stdin: Data?, timeout: Duration) async throws -> ProcessResult {
        let child = try SystemRunningProcess.start(spec, stdin: stdin, collectOutput: true)
        let timedOut = Flag()
        let grace = killGrace
        let watchdog = Task {
            try await Task.sleep(for: timeout)
            timedOut.set()
            child.signal(.terminate)
            try await Task.sleep(for: grace)
            child.signal(.kill)
        }
        let status = await withTaskCancellationHandler {
            await child.waitForCompletion()
        } onCancel: {
            child.signal(.kill)
        }
        watchdog.cancel()
        if timedOut.isSet { throw ProcessError.timedOut }
        try Task.checkCancellation()
        let output = child.collectedOutput()
        return ProcessResult(exitCode: status, stdout: output.stdout, stderr: output.stderr)
    }

    public func launch(_ spec: ProcessSpec) throws -> any RunningProcess {
        try SystemRunningProcess.start(spec, stdin: nil, collectOutput: false)
    }
}

/// A one-way boolean, safe to share across tasks.
private final class Flag: Sendable {
    private let value = Mutex(false)
    func set() { value.withLock { $0 = true } }
    var isSet: Bool { value.withLock { $0 } }
}

/// A child started by `SystemProcessRunner`.
/// `@unchecked Sendable`: `Process` is only touched at start and for its pid; all mutable state is behind `state`.
final class SystemRunningProcess: RunningProcess, @unchecked Sendable {
    /// Lines kept for a slow (or absent) consumer; the oldest are dropped first.
    static let lineBufferLimit = 1000

    let stdoutLines: AsyncStream<String>
    let stderrLines: AsyncStream<String>

    private let process: Process
    private let collectOutput: Bool
    private let stdoutSink: AsyncStream<String>.Continuation
    private let stderrSink: AsyncStream<String>.Continuation
    private let state = Mutex(State())

    private enum Channel { case stdout, stderr }

    private struct State {
        var exitStatus: Int32?
        var waiters: [CheckedContinuation<Int32, Never>] = []
        var stdoutEOF = false
        var stderrEOF = false
        var stdoutPartial = Data()
        var stderrPartial = Data()
        var stdoutAll = Data()
        var stderrAll = Data()
    }

    var pid: Int32 { process.processIdentifier }

    private init(process: Process, collectOutput: Bool) {
        self.process = process
        self.collectOutput = collectOutput
        (stdoutLines, stdoutSink) = AsyncStream.makeStream(of: String.self,
                                                           bufferingPolicy: .bufferingNewest(Self.lineBufferLimit))
        (stderrLines, stderrSink) = AsyncStream.makeStream(of: String.self,
                                                           bufferingPolicy: .bufferingNewest(Self.lineBufferLimit))
    }

    static func start(_ spec: ProcessSpec, stdin: Data?, collectOutput: Bool) throws -> SystemRunningProcess {
        guard FileManager.default.isExecutableFile(atPath: spec.executable.path) else {
            throw ProcessError.executableMissing(spec.executable)
        }
        let process = makeProcess(spec)

        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe: Pipe? = stdin == nil ? nil : Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        // Never inherit the app's stdin: no data → /dev/null (§3.0).
        process.standardInput = inPipe ?? FileHandle.nullDevice

        let child = SystemRunningProcess(process: process, collectOutput: collectOutput)
        process.terminationHandler = { finished in
            let status = finished.terminationReason == .uncaughtSignal
                ? 128 + finished.terminationStatus
                : finished.terminationStatus
            child.didExit(status)
        }
        outPipe.fileHandleForReading.readabilityHandler = { child.read($0, .stdout) }
        errPipe.fileHandleForReading.readabilityHandler = { child.read($0, .stderr) }

        do {
            try process.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            throw ProcessError.launchFailed(Redactor.redact(String(describing: error)))
        }

        if let data = stdin, let inPipe {
            let writer = inPipe.fileHandleForWriting
            // A child that exits without reading must not kill us with SIGPIPE.
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            DispatchQueue.global(qos: .utility).async {
                try? writer.write(contentsOf: data)
                try? writer.close()
            }
        }
        return child
    }

    /// The `Process` for `spec`, before pipes and handlers are attached. Separate so tests can check what reaches it.
    static func makeProcess(_ spec: ProcessSpec) -> Process {
        let process = Process()
        process.executableURL = spec.executable
        process.arguments = spec.arguments
        process.environment = spec.environment
        if let directory = spec.currentDirectory { process.currentDirectoryURL = directory }
        process.qualityOfService = spec.qualityOfService
        return process
    }

    func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            state.withLock { s in
                if let status = s.exitStatus {
                    continuation.resume(returning: status)
                } else {
                    s.waiters.append(continuation)
                }
            }
        }
    }

    /// Exit, then both pipes at EOF. A grandchild that keeps a pipe open gets 1 s before we stop waiting.
    func waitForCompletion() async -> Int32 {
        let status = await waitForExit()
        for _ in 0..<100 {
            if state.withLock({ $0.stdoutEOF && $0.stderrEOF }) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return status
    }

    func collectedOutput() -> (stdout: Data, stderr: Data) {
        state.withLock { s in
            var out = s.stdoutAll
            var err = s.stderrAll
            if !s.stdoutEOF { out.append(s.stdoutPartial) }
            if !s.stderrEOF { err.append(s.stderrPartial) }
            return (out, err)
        }
    }

    func signal(_ sig: ProcessSignal) {
        // Never signal a pid after exit: it may already belong to another process.
        state.withLock { s in
            let pid = process.processIdentifier
            guard s.exitStatus == nil, pid > 0 else { return }
            _ = Darwin.kill(pid, sig.rawValue)
        }
    }

    // MARK: - Callbacks

    private func didExit(_ status: Int32) {
        let waiters = state.withLock { s -> [CheckedContinuation<Int32, Never>] in
            s.exitStatus = status
            defer { s.waiters = [] }
            return s.waiters
        }
        for waiter in waiters { waiter.resume(returning: status) }
    }

    private func read(_ handle: FileHandle, _ channel: Channel) {
        let chunk = handle.availableData
        if chunk.isEmpty {
            handle.readabilityHandler = nil
            let rest = state.withLock { s -> Data in
                switch channel {
                case .stdout:
                    s.stdoutEOF = true
                    defer { s.stdoutPartial = Data() }
                    return s.stdoutPartial
                case .stderr:
                    s.stderrEOF = true
                    defer { s.stderrPartial = Data() }
                    return s.stderrPartial
                }
            }
            let sink = channel == .stdout ? stdoutSink : stderrSink
            if !rest.isEmpty { sink.yield(Self.line(rest)) }
            sink.finish()
            return
        }
        let lines = state.withLock { s -> [String] in
            switch channel {
            case .stdout:
                if collectOutput { s.stdoutAll.append(chunk) }
                return Self.splitLines(&s.stdoutPartial, adding: chunk)
            case .stderr:
                if collectOutput { s.stderrAll.append(chunk) }
                return Self.splitLines(&s.stderrPartial, adding: chunk)
            }
        }
        let sink = channel == .stdout ? stdoutSink : stderrSink
        for line in lines { sink.yield(line) }
    }

    private static func splitLines(_ partial: inout Data, adding chunk: Data) -> [String] {
        partial.append(chunk)
        var lines: [String] = []
        while let newline = partial.firstIndex(of: 0x0A) {
            lines.append(line(partial[partial.startIndex..<newline]))
            partial = Data(partial[partial.index(after: newline)...])
        }
        return lines
    }

    private static func line(_ bytes: Data) -> String {
        var text = String(decoding: bytes, as: UTF8.self)
        if text.hasSuffix("\r") { text.removeLast() }
        return text
    }
}
