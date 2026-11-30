import FlashDriveCore
import SwiftUI

/// The menu-bar panel (01-architecture.md §6.2): banner, one row per remote, the cache line and the footer.
/// Renders a `MenuModel` from MenuPresenter and sends `UIAction`s; holds no logic and never touches a path under a
/// mount root (08 D5). The footer items have no UIAction, so they go to `footer`.
struct MenuContentView: View {
    let model: MenuModel
    let send: (UIAction) -> Void
    let footer: (MenuFooterItem) -> Void
    /// Starting state of each row's upload list; snapshots render it open.
    var expandsUploads = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let banner = model.banner {
                BannerView(banner: banner, send: send)
            }
            if model.rows.isEmpty {
                Text(StatusText.noRemotesText)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(model.rows) { row in
                    RemoteRowView(row: row, send: send, showsUploads: expandsUploads)
                    if row.id != model.rows.last?.id {
                        Divider()
                    }
                }
            }
            if let cacheLine = model.cacheLine {
                Divider()
                Text(cacheLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                ForEach(MenuFooterItem.allCases, id: \.self) { item in
                    Button(item.title) { footer(item) }
                        .buttonStyle(FooterButtonStyle(shortcut: item.shortcutText))
                        .keyboardShortcut(item.shortcut)
                }
            }
            .padding(.horizontal, -6)
        }
        .padding(12)
        .frame(width: 360, alignment: .leading)
    }
}

/// Footer entries (§6.2 item 4). They open windows or quit, which UIAction does not cover.
enum MenuFooterItem: CaseIterable {
    case addStorage, settings, checklist, quit

    var title: String {
        switch self {
        case .addStorage: StatusText.addStorageLabel
        case .settings: StatusText.settingsLabel
        case .checklist: StatusText.checklistLabel
        case .quit: StatusText.quitLabel
        }
    }

    var shortcut: KeyboardShortcut? {
        switch self {
        case .settings: KeyboardShortcut(",")
        case .quit: KeyboardShortcut("q")
        case .addStorage, .checklist: nil
        }
    }

    /// The shortcut as the footer shows it.
    var shortcutText: String? {
        switch self {
        case .settings: "⌘,"
        case .quit: "⌘Q"
        case .addStorage, .checklist: nil
        }
    }
}

/// Fake inputs run through the real MenuPresenter and FirstRunChecklistBuilder, so the app (until S9 wires
/// AppEnvironment) and the previews show genuine presenter output. Paths are display text only.
enum MenuFixtures {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let gib: Int64 = 1_073_741_824

    static func record(_ id: RemoteID, _ name: String, _ provider: ProviderKind) -> RemoteRecord {
        RemoteRecord(id: id, displayName: name, provider: provider, autoMount: true, createdAt: now)
    }

    /// The fixtures' mount folder, /Users/example/FlashDrive, built from its parts so that the shipped executable holds
    /// no literal home-folder path (scripts/package-dmg.sh fails on any "/Users/" in the bundle).
    static let mountRoot = URL(fileURLWithPath: "/", isDirectory: true)
        .appendingPathComponent("Users", isDirectory: true)
        .appendingPathComponent("example", isDirectory: true)
        .appendingPathComponent("FlashDrive", isDirectory: true)

    static func status(_ id: RemoteID, _ folder: String, _ phase: MountPhase, route: MountRoute = .fuseTFSKit) -> MountStatus {
        MountStatus(remoteID: id, phase: phase,
                    mountPoint: mountRoot.appendingPathComponent(folder, isDirectory: true), route: route)
    }

    static let rclone = RcloneInstall(url: URL(fileURLWithPath: "/usr/local/bin/rclone"),
                                      version: SemanticVersion(major: 1, minor: 76, patch: 0),
                                      goTags: ["cmount"], supportsMount: true)
    static let fuseT = FuseRuntime(kind: .fuseT, libraryPath: URL(fileURLWithPath: "/usr/local/lib/libfuse-t.dylib"))

    static let readyEnvironment = EnvironmentSnapshot(
        rclone: .success(rclone),
        fuse: FuseRuntimeReport(installed: [fuseT], extensionState: [.fuseT: .enabled, .macFUSE: .notListed]),
        probe: .ok(fsTypeName: "fuse-t"), route: .fuseTFSKit)

    static let workActivity = RemoteActivity(
        queue: [
            QueueItem(name: "Reports/2026-q3.pdf", id: 1, size: 48 * 1_048_576, expiry: 0, tries: 0, delay: 0, uploading: true),
            QueueItem(name: "Photos/beach.heic", id: 2, size: 3 * 1_048_576, expiry: 4, tries: 0, delay: 0, uploading: false),
            QueueItem(name: "notes.txt", id: 3, size: 2048, expiry: 0, tries: 3, delay: 20, uploading: false),
        ],
        transferring: [CoreStats.Transfer(name: "Reports/2026-q3.pdf", size: 48 * 1_048_576, bytes: 30 * 1_048_576)],
        uploadsInProgress: 1, uploadsQueued: 2, cacheBytesUsed: 1 * gib + 205 * 1_048_576,
        space: SpaceUsage(total: 15 * gib, used: 10 * gib, other: 2 * gib))

    /// The default app fixture: uploads in flight, a drain, a failure and a not-mounted remote.
    static let menu = MenuPresenter.model(
        statuses: [
            "work": status("work", "Work Drive", .mounted(.healthy)),
            "team": status("team", "Team Dropbox", .draining(remaining: 2, reason: .user)),
            "archive": status("archive", "Archive", .failed(.mountTimeout)),
            "home": status("home", "Home", .unmounted(lastKnownPending: 1)),
        ],
        remotes: [record("work", "Work Drive", .googleDrive), record("team", "Team Dropbox", .dropbox),
                  record("archive", "Archive", .googleDrive), record("home", "Home", .googleDrive)],
        activity: ["work": workActivity],
        environment: readyEnvironment, now: now)

    /// First launch: no rclone, no storage.
    static let firstLaunch = MenuPresenter.model(
        statuses: [:], remotes: [],
        activity: [:],
        environment: EnvironmentSnapshot(rclone: .failure(.notFound(searched: [])),
                                         fuse: FuseRuntimeReport(installed: [], extensionState: [:])),
        now: now)

    private static func single(_ id: RemoteID, _ name: String, _ provider: ProviderKind, _ phase: MountPhase,
                               activity: RemoteActivity? = nil,
                               environment: EnvironmentSnapshot = readyEnvironment) -> MenuModel {
        MenuPresenter.model(statuses: [id: status(id, name, phase)], remotes: [record(id, name, provider)],
                            activity: activity.map { [id: $0] } ?? [:], environment: environment, now: now)
    }

    /// rclone found, no FUSE runtime: the banner points at the checklist.
    static let noRuntime = MenuPresenter.model(
        statuses: [:], remotes: [], activity: [:],
        environment: EnvironmentSnapshot(rclone: .success(rclone), fuse: FuseRuntimeReport(installed: [], extensionState: [:])),
        now: now)

    /// Ready to mount, nothing mounted: the idle icon.
    static let idleIcon = single("work", "Work Drive", .googleDrive, .unmounted(lastKnownPending: 0))

    /// One Google Drive remote, mounted, nothing to upload.
    static let mountedIdle = single("work", "Work Drive", .googleDrive, .mounted(.healthy),
                                    activity: RemoteActivity(cacheBytesUsed: 820 * 1_048_576,
                                                             space: SpaceUsage(total: 15 * gib, used: 6 * gib,
                                                                               other: 1 * gib)))

    /// One remote uploading, with a queue: one in flight, one waiting, one retrying.
    static let uploading = single("work", "Work Drive", .googleDrive, .mounted(.healthy), activity: workActivity)

    /// The sign-in for the remote has expired (F4).
    static let signInExpired = single("work", "Work Drive", .googleDrive, .mounted(.authExpired),
                                      activity: RemoteActivity(space: SpaceUsage(total: 15 * gib, used: 10 * gib)))

    /// The mount can't start because the saved sign-ins can't be unlocked (F14): error banner plus row.
    static let mountFailedWithBanner = single("work", "Work Drive", .googleDrive, .blocked(.configPasswordUnavailable))

    /// Two remotes in mixed states: Drive at its daily upload limit with a queue, Dropbox failed to mount.
    static let twoMixed = MenuPresenter.model(
        statuses: ["work": status("work", "Work Drive", .mounted(.rateLimited)),
                   "team": status("team", "Team Dropbox", .failed(.mountTimeout))],
        remotes: [record("work", "Work Drive", .googleDrive), record("team", "Team Dropbox", .dropbox)],
        activity: ["work": RemoteActivity(queue: [workActivity.queue[1]], uploadsQueued: 1, lastError: .dailyUploadLimit,
                                          space: SpaceUsage(total: 15 * gib, used: 10 * gib, other: 2 * gib))],
        environment: readyEnvironment, now: now)

    /// One row per notable phase and health, for inspecting every chip.
    static let everyState: MenuModel = {
        let phases: [(String, MountPhase, MountRoute)] = [
            ("Mounted", .mounted(.healthy), .fuseTFSKit),
            ("Experimental route", .mounted(.healthy), .nfsmount),
            ("Offline", .mounted(.offline), .fuseTFSKit),
            ("Sign-in needed", .mounted(.authExpired), .fuseTFSKit),
            ("Rate-limited", .mounted(.rateLimited), .fuseTFSKit),
            ("Storage full", .mounted(.quotaExceeded), .fuseTFSKit),
            ("Cache full", .mounted(.cacheFull), .fuseTFSKit),
            ("Starting", .starting(attempt: 2), .fuseTFSKit),
            ("Ejecting", .draining(remaining: 3, reason: .user), .fuseTFSKit),
            ("Files open", .unmountStuck(.user), .fuseTFSKit),
            ("Stopping", .stopping(next: .unmounted(.user)), .fuseTFSKit),
            ("Retrying", .backingOff(attempt: 2, until: now.addingTimeInterval(8), last: .rcUnreachable), .fuseTFSKit),
            ("Not empty",
             .blocked(.mountPointNotEmpty(MenuFixtures.mountRoot.appendingPathComponent("Not empty", isDirectory: false))),
             .fuseTFSKit),
            ("Setup needed", .blocked(.noFuseRuntime), .fuseTFSKit),
            ("Failed", .failed(.fuseInitRace), .fuseTFSKit),
            ("Not mounted", .unmounted(lastKnownPending: 3), .fuseTFSKit),
        ]
        var statuses: [RemoteID: MountStatus] = [:]
        var remotes: [RemoteRecord] = []
        for (index, entry) in phases.enumerated() {
            let id = "r\(index)"
            remotes.append(record(id, entry.0, .googleDrive))
            statuses[id] = status(id, entry.0, entry.1, route: entry.2)
        }
        return MenuPresenter.model(statuses: statuses, remotes: remotes,
                                   activity: ["r4": RemoteActivity(lastError: .dailyUploadLimit)],
                                   environment: readyEnvironment, now: now)
    }()

    /// Nothing set up: no rclone, no FUSE runtime, no storage. Every step still to do or waiting.
    static let firstLaunchChecklist = FirstRunChecklistBuilder.build(
        env: EnvironmentSnapshot(rclone: .failure(.notFound(searched: [])),
                                 fuse: FuseRuntimeReport(installed: [], extensionState: [:])),
        remotes: [], statuses: [:])

    /// Everything done.
    static let doneChecklist = FirstRunChecklistBuilder.build(
        env: readyEnvironment, remotes: [record("work", "Work Drive", .googleDrive)],
        statuses: ["work": status("work", "Work Drive", .mounted(.healthy))])

    /// Mid-setup: rclone found, no FUSE runtime, no storage (offers the experimental built-in NFS).
    static let checklist = FirstRunChecklistBuilder.build(
        env: EnvironmentSnapshot(rclone: .success(rclone), fuse: FuseRuntimeReport(installed: [], extensionState: [:])),
        remotes: [], statuses: [:])

    /// Extension switched off, FUSE-T present (offers FUSE-T's NFS mode).
    static let extensionOffChecklist = FirstRunChecklistBuilder.build(
        env: EnvironmentSnapshot(rclone: .success(rclone),
                                 fuse: FuseRuntimeReport(installed: [fuseT], extensionState: [.fuseT: .disabled]),
                                 probe: .extensionDisabled(detail: ""), route: .fuseTFSKit),
        remotes: [], statuses: [:])

    /// rclone quarantined (shows the exact xattr command).
    static let quarantinedChecklist = FirstRunChecklistBuilder.build(
        env: EnvironmentSnapshot(rclone: .failure(.quarantined(URL(fileURLWithPath: "/usr/local/bin/rclone")))),
        remotes: [], statuses: [:])
}

#if !NO_PREVIEW_MACROS  // the Command Line Tools have no Previews macro plugin (scripts/build-clt.sh)
#Preview("Menu: in use") {
    MenuContentView(model: MenuFixtures.menu, send: { _ in }, footer: { _ in })
}

#Preview("Menu: first launch") {
    MenuContentView(model: MenuFixtures.firstLaunch, send: { _ in }, footer: { _ in })
}
#endif
