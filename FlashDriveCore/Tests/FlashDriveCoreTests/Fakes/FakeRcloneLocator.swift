import Foundation
import Synchronization
@testable import FlashDriveCore

/// `RcloneLocating` returning a scripted result. Defaults to a healthy official v1.76.0 at /usr/local/bin/rclone.
public final class FakeRcloneLocator: RcloneLocating {
    public static let minimumVersion = SemanticVersion(major: 1, minor: 76, patch: 0)

    public static let official = RcloneInstall(url: URL(fileURLWithPath: "/usr/local/bin/rclone"),
                                               version: SemanticVersion(major: 1, minor: 76, patch: 0),
                                               goTags: ["cmount"], supportsMount: true)

    private struct State {
        var result: Result<RcloneInstall, RcloneProblem>
        var overrides: [URL?] = []
    }

    private let state: Mutex<State>

    public init(_ result: Result<RcloneInstall, RcloneProblem> = .success(FakeRcloneLocator.official)) {
        state = Mutex(State(result: result))
    }

    public func setResult(_ result: Result<RcloneInstall, RcloneProblem>) {
        state.withLock { $0.result = result }
    }

    /// The `override` argument of every `locate` call.
    public var overrides: [URL?] { state.withLock { $0.overrides } }

    public func locate(override: URL?) async -> Result<RcloneInstall, RcloneProblem> {
        state.withLock { s in
            s.overrides.append(override)
            return s.result
        }
    }
}
