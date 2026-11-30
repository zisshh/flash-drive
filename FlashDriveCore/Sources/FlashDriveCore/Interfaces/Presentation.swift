// FROZEN CONTRACT (S0, revised by S0.1 = 01-architecture.md §13(b) Δ16–Δ17). View models, the S6 and S9 "Exposes" blocks (01-architecture.md §9, §6).
// Concrete types (owned by S6 and S9, Presentation/*):
//   public enum MenuPresenter {
//       public static func model(statuses: [RemoteID: MountStatus], remotes: [RemoteRecord],
//                                activity: [RemoteID: RemoteActivity], environment: EnvironmentSnapshot) -> MenuModel
//   }
//   public enum FirstRunChecklistBuilder {
//       public static func build(env: EnvironmentSnapshot, remotes: [RemoteRecord],
//                                statuses: [RemoteID: MountStatus]) -> FirstRunChecklist
//   }
//   public enum AddRemoteFlow {                                                    // S9
//       public static func validate(_ form: AddRemoteForm) -> [String]           // Drive id suffix, non-empty, name length
//       public static func newRemote(from form: AddRemoteForm) -> NewRemote?
//       public static func reduce(_ s: AddRemoteFlowState, progress: AuthProgress) -> AddRemoteFlowState
//       public static func message(for error: RemoteStoreError) -> String
//   }
import Foundation

// MARK: - S6: menu

public struct MenuModel: Equatable, Sendable {
    public var icon: MenuIcon
    public var banner: Banner?
    public var rows: [RemoteRow]
    public var cacheLine: String?
    public var showChecklist: Bool

    public init(icon: MenuIcon, banner: Banner? = nil, rows: [RemoteRow] = [], cacheLine: String? = nil,
                showChecklist: Bool = false) {
        self.icon = icon
        self.banner = banner
        self.rows = rows
        self.cacheLine = cacheLine
        self.showChecklist = showChecklist
    }
}

public enum MenuIcon: String, Sendable {
    case idle, ready, busy, attention
}

public struct Banner: Equatable, Sendable {
    public var text: String
    public var action: UIAction

    public init(text: String, action: UIAction) {
        self.text = text
        self.action = action
    }
}

public struct RemoteRow: Equatable, Identifiable, Sendable {
    public var id: RemoteID
    public var title: String
    public var subtitle: String
    public var chip: String
    public var chipTone: Tone
    public var actions: [UIAction]
    public var uploads: [UploadRow]

    public init(id: RemoteID, title: String, subtitle: String, chip: String, chipTone: Tone,
                actions: [UIAction] = [], uploads: [UploadRow] = []) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.chip = chip
        self.chipTone = chipTone
        self.actions = actions
        self.uploads = uploads
    }
}

public struct UploadRow: Equatable, Identifiable, Sendable {
    public var id: Int
    public var name: String
    public var progress: Double?
    public var detail: String
    /// rclone is sending this file now (`QueueItem.uploading`), so *Upload now* can't make it go sooner.
    public var isUploading: Bool

    public init(id: Int, name: String, progress: Double? = nil, detail: String, isUploading: Bool = false) {
        self.id = id
        self.name = name
        self.progress = progress
        self.detail = detail
        self.isUploading = isUploading
    }
}

public enum Tone: Sendable {
    case neutral, good, busy, warning, error
}

public enum UIAction: Equatable, Sendable {
    case mount(RemoteID), eject(RemoteID), forceEject(RemoteID), openInFinder(URL), refresh(RemoteID),
         signInAgain(RemoteID), retry(RemoteID), showLog(URL), uploadNow(RemoteID, Int), postpone(RemoteID, Int),
         clearCache(RemoteID), openChecklist, openURL(URL), openSystemSettingsExtensions, copyText(String),
         runQuarantineFix(URL), chooseRclone, addRemote(ProviderKind), probeAgain,
         ejectNow(RemoteID),        // stop waiting for the drain: draining → unmounting
         useBuiltInNFS,             // consented "Use without installing anything (experimental)": allowNFSFallback = true
         useFuseTNFS,               // FUSE-T NFS backend (route c1n): useFuseTNFSBackend = true
         remount(RemoteID),         // F18: restart(id, reason: .reconnect) (07 D10)
         preferRuntime(FuseRuntimeKind)  // checklist step 2 "Use macFUSE instead": preferredRuntime = kind (§6.4)
}

public struct EnvironmentSnapshot: Equatable, Sendable {
    public var rclone: Result<RcloneInstall, RcloneProblem>?
    public var fuse: FuseRuntimeReport?
    public var probe: ProbeResult?
    /// MountCommandBuilding.route(for:settings:); nil = no usable route.
    public var route: MountRoute?

    public init(rclone: Result<RcloneInstall, RcloneProblem>? = nil, fuse: FuseRuntimeReport? = nil,
                probe: ProbeResult? = nil, route: MountRoute? = nil) {
        self.rclone = rclone
        self.fuse = fuse
        self.probe = probe
        self.route = route
    }
}

// MARK: - S6: first-run checklist

public struct FirstRunChecklist: Equatable, Sendable {
    public var steps: [ChecklistStep]
    public var isComplete: Bool

    public init(steps: [ChecklistStep], isComplete: Bool) {
        self.steps = steps
        self.isComplete = isComplete
    }
}

public struct ChecklistStep: Equatable, Identifiable, Sendable {
    public enum ID: Int, Sendable {
        case rclone = 1, fuse, extensionOn, addRemote, mounted
    }

    public enum State: Sendable {
        case done, todo, blocked
    }

    public var id: ID
    public var title: String
    public var state: State
    public var detail: String
    public var actions: [UIAction]

    public init(id: ID, title: String, state: State, detail: String, actions: [UIAction] = []) {
        self.id = id
        self.title = title
        self.state = state
        self.detail = detail
        self.actions = actions
    }
}

// MARK: - S9: add-remote flow

public struct AddRemoteForm: Equatable, Sendable {
    public var provider: ProviderKind
    public var displayName: String
    public var clientID: String
    public var clientSecret: String

    public init(provider: ProviderKind, displayName: String = "", clientID: String = "", clientSecret: String = "") {
        self.provider = provider
        self.displayName = displayName
        self.clientID = clientID
        self.clientSecret = clientSecret
    }
}

public enum AddRemoteFlowState: Equatable, Sendable {
    /// `browserURL`: rclone's local sign-in page, which *Open the browser again* opens. `AddRemoteFlow.reduce` keeps it
    /// from `.openBrowser` through `.waitingForBrowser` (§6.3; Δ47). Never logged or shown, like `AuthProgress.openBrowser`.
    case editing(issues: [String]), signingIn(AuthProgress, browserURL: URL? = nil), done(RemoteRecord), failed(String)
}
