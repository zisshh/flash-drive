import Foundation
import Synchronization
@testable import FlashDriveCore

/// `MountProbing` with scripted results (in order; the last repeats). Defaults to `.ok(fsTypeName: "fskit")`.
public final class FakeMountProbe: MountProbing {
    public struct Call: Equatable, Sendable {
        public var runtime: FuseRuntime
        public var rclone: RcloneInstall
        public var scratch: URL
    }

    private struct State {
        var results: [ProbeResult]
        var calls: [Call] = []
    }

    private let state: Mutex<State>

    public init(_ results: [ProbeResult] = [.ok(fsTypeName: "fskit")]) {
        state = Mutex(State(results: results))
    }

    public func setResults(_ results: [ProbeResult]) {
        state.withLock { $0.results = results }
    }

    public var calls: [Call] { state.withLock { $0.calls } }

    public func probe(runtime: FuseRuntime, rclone: RcloneInstall, scratch: URL) async -> ProbeResult {
        state.withLock { s in
            s.calls.append(Call(runtime: runtime, rclone: rclone, scratch: scratch))
            guard let first = s.results.first else { return .failed(detail: "FakeMountProbe: no scripted result") }
            if s.results.count > 1 { s.results.removeFirst() }
            return first
        }
    }
}
