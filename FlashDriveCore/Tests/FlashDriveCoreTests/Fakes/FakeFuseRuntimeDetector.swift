import Foundation
import Synchronization
@testable import FlashDriveCore

/// `FuseRuntimeDetecting` returning a scripted report. Defaults to FUSE-T installed with its extension enabled.
public final class FakeFuseRuntimeDetector: FuseRuntimeDetecting {
    public static let fuseT = FuseRuntime(kind: .fuseT, libraryPath: URL(fileURLWithPath: "/usr/local/lib/libfuse-t.dylib"))
    public static let macFUSE = FuseRuntime(kind: .macFUSE,
                                            libraryPath: URL(fileURLWithPath: "/usr/local/lib/libfuse.2.dylib"))
    public static let fuseTOnly = FuseRuntimeReport(installed: [fuseT], extensionState: [.fuseT: .enabled])
    public static let none = FuseRuntimeReport(installed: [], extensionState: [:])

    private struct State {
        var report: FuseRuntimeReport
        var calls = 0
    }

    private let state: Mutex<State>

    public init(_ report: FuseRuntimeReport = FakeFuseRuntimeDetector.fuseTOnly) {
        state = Mutex(State(report: report))
    }

    public func setReport(_ report: FuseRuntimeReport) {
        state.withLock { $0.report = report }
    }

    public var callCount: Int { state.withLock { $0.calls } }

    public func detect() async -> FuseRuntimeReport {
        state.withLock { s in
            s.calls += 1
            return s.report
        }
    }
}
