// FROZEN CONTRACT (S0). rclone and FUSE runtime detection, 01-architecture.md §3.1–3.2. Implemented by S1.
import Foundation

// MARK: - §3.1 RcloneLocator

public struct RcloneInstall: Equatable, Sendable {
    public var url: URL
    public var version: SemanticVersion
    /// From the `rclone version` "- go/tags:" line.
    public var goTags: [String]
    /// goTags contains "cmount" and not "brew".
    public var supportsMount: Bool

    public init(url: URL, version: SemanticVersion, goTags: [String], supportsMount: Bool) {
        self.url = url
        self.version = version
        self.goTags = goTags
        self.supportsMount = supportsMount
    }
}

public enum RcloneProblem: Error, Equatable, Sendable {
    case notFound(searched: [URL])
    case quarantined(URL)                 // com.apple.quarantine xattr present
    case homebrewBuild(URL)               // no mount support
    case tooOld(found: SemanticVersion, minimum: SemanticVersion)
    case unrunnable(URL, detail: String)  // exec failed / killed by Gatekeeper
}

public protocol RcloneLocating: Sendable {
    /// 1.76.0 = the version 05 researched [S48].
    static var minimumVersion: SemanticVersion { get }
    func locate(override: URL?) async -> Result<RcloneInstall, RcloneProblem>
}

// MARK: - §3.2 FuseRuntimeDetector + MountProbe

public enum FuseRuntimeKind: String, Codable, Sendable {
    case fuseT, macFUSE
}

public struct FuseRuntime: Equatable, Sendable {
    public var kind: FuseRuntimeKind
    /// Passed as CGOFUSE_LIBFUSE_PATH.
    public var libraryPath: URL
    /// Best effort.
    public var version: String?

    public init(kind: FuseRuntimeKind, libraryPath: URL, version: String? = nil) {
        self.kind = kind
        self.libraryPath = libraryPath
        self.version = version
    }
}

public enum ExtensionState: Equatable, Sendable {
    case enabled, disabled, notListed, unknown
}

public struct FuseRuntimeReport: Equatable, Sendable {
    public var installed: [FuseRuntime]
    /// From pluginkit (advisory; MountProbe is authoritative).
    public var extensionState: [FuseRuntimeKind: ExtensionState]

    public init(installed: [FuseRuntime], extensionState: [FuseRuntimeKind: ExtensionState]) {
        self.installed = installed
        self.extensionState = extensionState
    }

    /// The chosen kind if installed, else FUSE-T, else macFUSE, else nil.
    public func preferred(_ choice: FuseRuntimeKind?) -> FuseRuntime? {
        if let choice, let match = installed.first(where: { $0.kind == choice }) { return match }
        return installed.first { $0.kind == .fuseT } ?? installed.first { $0.kind == .macFUSE }
    }
}

public enum ProbeResult: Equatable, Sendable {
    case ok(fsTypeName: String?)            // mounted, listed, unmounted cleanly
    case extensionDisabled(detail: String)  // classified from rclone stderr
    case timedOut
    case failed(detail: String)             // redacted stderr summary
}

public protocol FuseRuntimeDetecting: Sendable {
    func detect() async -> FuseRuntimeReport
}

public protocol MountProbing: Sendable {
    func probe(runtime: FuseRuntime, rclone: RcloneInstall, scratch: URL) async -> ProbeResult
}
