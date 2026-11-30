import Foundation
import Synchronization

/// Everything the views show, recomputed whenever the mounts, the activity or the settings change.
public struct AppState: Equatable, Sendable {
    public var menu: MenuModel
    public var checklist: FirstRunChecklist
    public var environment: EnvironmentSnapshot
    public var settings: FlashDriveSettings
    public var settingsIssues: [SettingsIssue]
    public var remotes: [RemoteRecord]
    public var statuses: [RemoteID: MountStatus]
    public var activity: [RemoteID: RemoteActivity]
    /// From `RemoteStore.spaceUsage`, asked only while the remote is unmounted (§3.3). A mounted remote's usage comes
    /// from its own rc server through `activity[id].space`.
    public var unmountedSpace: [RemoteID: SpaceUsage]
    public var paths: AppPaths
}

/// What only the app can do for an action: open things, copy, show a window or ask the user first.
public enum UIEffect: Equatable, Sendable {
    case open(URL)
    case copy(String)
    case openSystemSettingsExtensions
    case showChecklist
    case showAddStorage(ProviderKind)
    /// Show `NFSConsentSheet`; call `confirmBuiltInNFS()` only on confirm.
    case askNFSConsent
    /// Show the clear-cache window (F16); call `confirmClearCache(_:)` only on its *Clear cache*.
    case askClearCache(ClearCacheQuestion)
    /// Ask before running `/usr/bin/xattr`; call `runQuarantineFix(_:)` only on confirm.
    case askQuarantineFix(URL)
    /// Show a file picker; pass the choice to `setRcloneOverride(_:)`.
    case chooseRclone
    /// Show the sign-in progress sheet consuming `signInAgain(_:)`, with *Cancel* cancelling its task.
    case showSignInAgain(RemoteID)
    /// A fixed sentence to show the user.
    case notice(String)
}

extension FlashDriveComposition {
    /// The actions that only ask the app to do something (open, copy, show a window or a sheet).
    static func routed(_ action: UIAction) -> UIEffect? {
        switch action {
        case .signInAgain(let id): .showSignInAgain(id)
        case .openInFinder(let url), .openURL(let url): .open(url)
        case .copyText(let text): .copy(text)
        case .openChecklist: .showChecklist
        case .openSystemSettingsExtensions: .openSystemSettingsExtensions
        case .runQuarantineFix(let url): .askQuarantineFix(url)
        case .chooseRclone: .chooseRclone
        case .addRemote(let kind): .showAddStorage(kind)
        case .useBuiltInNFS: .askNFSConsent
        default: nil
        }
    }

    static func isMountedLike(_ phase: MountPhase) -> Bool {
        switch phase {
        case .mounted, .draining, .unmounting, .unmountStuck: true
        default: false
        }
    }

    static let settingsNotSaved = "FlashDrive couldn't save the settings. Try again."

    /// The checklist's confirmed *Run it for me*: `/usr/bin/xattr -d com.apple.quarantine <rclone>`, then a re-check.
    /// A failure is logged; the re-check shows the owner whether rclone is usable now.
    public func runQuarantineFix(_ url: URL) async {
        let spec = ProcessSpec(executable: URL(fileURLWithPath: "/usr/bin/xattr"),
                               arguments: ["-d", "com.apple.quarantine", url.path],
                               environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"])
        do {
            let result = try await services.runner.run(spec, stdin: nil, timeout: .seconds(10))
            if result.exitCode != 0 {
                let detail = String(decoding: result.stderr.prefix(500), as: UTF8.self)
                services.log.error("quarantine fix for \(url.path) failed: exit \(result.exitCode): \(detail)")
            }
        } catch {
            services.log.error("quarantine fix for \(url.path) failed: \(error)")
        }
        await recheckEnvironment()
    }
}

/// Fans one value out to every subscriber; a new subscriber gets the latest value first.
final class StateBroadcaster: Sendable {
    private let state = Mutex<(latest: AppState?, sinks: [UUID: AsyncStream<AppState>.Continuation])>((nil, [:]))

    var latest: AppState? { state.withLock { $0.latest } }

    func subscribe() -> AsyncStream<AppState> {
        let (stream, sink) = AsyncStream.makeStream(of: AppState.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        let latest = state.withLock { s in
            s.sinks[id] = sink
            return s.latest
        }
        if let latest { sink.yield(latest) }
        sink.onTermination = { [weak self] _ in self?.state.withLock { _ = $0.sinks.removeValue(forKey: id) } }
        return stream
    }

    func publish(_ value: AppState) {
        let sinks = state.withLock { s -> [AsyncStream<AppState>.Continuation] in
            guard s.latest != value else { return [] }
            s.latest = value
            return Array(s.sinks.values)
        }
        sinks.forEach { $0.yield(value) }
    }
}
