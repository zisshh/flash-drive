import Foundation
import Testing
@testable import FlashDriveCore

/// Shared inputs for the S6 presenter and checklist tests (01-architecture.md §6, §7, §9 S6).
enum PresenterFixtures {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let work = RemoteRecord(id: "work", displayName: "Work Drive", provider: .googleDrive, autoMount: true, createdAt: now)
    static let box = RemoteRecord(id: "box", displayName: "Box Files", provider: .dropbox, autoMount: true, createdAt: now)
    static let mountPoint = URL(fileURLWithPath: "/Users/test/FlashDrive/Work Drive", isDirectory: true)
    static let workLog = AppPaths.standard(home: URL.homeDirectory).logFile(for: "work")

    static let rclone = RcloneInstall(url: URL(fileURLWithPath: "/usr/local/bin/rclone"),
                                      version: SemanticVersion(major: 1, minor: 76, patch: 0),
                                      goTags: ["cmount"], supportsMount: true)
    static let fuseT = FuseRuntime(kind: .fuseT, libraryPath: URL(fileURLWithPath: "/usr/local/lib/libfuse-t.dylib"), version: "1.0.49")
    static let macFUSE = FuseRuntime(kind: .macFUSE, libraryPath: URL(fileURLWithPath: "/usr/local/lib/libfuse.2.dylib"), version: "5.5.0")

    static func report(_ installed: [FuseRuntime], _ state: ExtensionState = .enabled) -> FuseRuntimeReport {
        FuseRuntimeReport(installed: installed, extensionState: [.fuseT: state, .macFUSE: .notListed])
    }

    /// rclone found, FUSE-T installed, probe ok, default route.
    static let readyEnv = EnvironmentSnapshot(rclone: .success(rclone), fuse: report([fuseT]),
                                              probe: .ok(fsTypeName: "fuse-t"), route: .fuseTFSKit)

    static func status(_ phase: MountPhase, id: RemoteID = "work", route: MountRoute? = .fuseTFSKit) -> MountStatus {
        MountStatus(remoteID: id, phase: phase, mountPoint: mountPoint, route: route)
    }

    static func model(_ phase: MountPhase, activity: RemoteActivity? = nil, route: MountRoute? = .fuseTFSKit,
                      env: EnvironmentSnapshot = readyEnv) -> MenuModel {
        MenuPresenter.model(statuses: ["work": status(phase, route: route)], remotes: [work],
                            activity: activity.map { ["work": $0] } ?? [:], environment: env, now: now)
    }

    static func row(_ phase: MountPhase, activity: RemoteActivity? = nil, route: MountRoute? = .fuseTFSKit) -> RemoteRow {
        model(phase, activity: activity, route: route).rows[0]
    }
}

struct PhaseCase: Sendable, CustomTestStringConvertible {
    var phase: MountPhase
    var chip: String
    var tone: Tone
    var actions: [UIAction]
    var testDescription: String { "\(phase)" }
}

@Suite("MenuPresenter")
struct MenuPresenterTests {
    typealias Fx = PresenterFixtures
    static let id: RemoteID = "work"
    static let mp = PresenterFixtures.mountPoint
    static let log = PresenterFixtures.workLog
    static let mountedActions: [UIAction] = [.openInFinder(mp), .refresh(id), .eject(id), .remount(id), .clearCache(id)]

    static let phaseCases: [PhaseCase] = [
        PhaseCase(phase: .unmounted(lastKnownPending: 0), chip: "Not mounted", tone: .neutral, actions: [.mount(id)]),
        PhaseCase(phase: .unmounted(lastKnownPending: 3), chip: "Not mounted", tone: .neutral, actions: [.mount(id)]),
        PhaseCase(phase: .blocked(.rclone(.notFound(searched: []))), chip: "Setup needed", tone: .warning, actions: [.openChecklist]),
        PhaseCase(phase: .blocked(.noFuseRuntime), chip: "Setup needed", tone: .warning, actions: [.openChecklist]),
        PhaseCase(phase: .blocked(.extensionDisabled(.fuseT)), chip: "Setup needed", tone: .warning, actions: [.openChecklist]),
        PhaseCase(phase: .blocked(.mountPointNotEmpty(mp)), chip: "Folder isn't empty", tone: .warning,
                  actions: [.openInFinder(mp), .retry(id)]),
        PhaseCase(phase: .blocked(.mountPointIsFile(mp)), chip: "Mount folder is a file", tone: .warning,
                  actions: [.openInFinder(mp), .retry(id)]),
        PhaseCase(phase: .blocked(.mountPointUnavailable(mp, detail: "no permission")), chip: "Can't use the mount folder",
                  tone: .warning, actions: [.retry(id)]),
        PhaseCase(phase: .blocked(.configPasswordUnavailable), chip: "Can't unlock", tone: .error, actions: [.retry(id)]),
        PhaseCase(phase: .blocked(.staleMountNotCleared(mp)), chip: "Old mount stuck", tone: .error,
                  actions: [.retry(id), .showLog(log)]),
        PhaseCase(phase: .preparing, chip: "Starting…", tone: .busy, actions: []),
        PhaseCase(phase: .starting(attempt: 1), chip: "Starting…", tone: .busy, actions: []),
        PhaseCase(phase: .mounted(.healthy), chip: "Mounted", tone: .good, actions: mountedActions),
        PhaseCase(phase: .mounted(.offline), chip: "Offline", tone: .warning, actions: mountedActions),
        PhaseCase(phase: .mounted(.authExpired), chip: "Sign-in needed", tone: .error, actions: [.signInAgain(id)] + mountedActions),
        PhaseCase(phase: .mounted(.rateLimited), chip: "Rate-limited", tone: .warning, actions: mountedActions),
        PhaseCase(phase: .mounted(.quotaExceeded), chip: "Storage full", tone: .error,
                  actions: [.openURL(StatusText.googleDriveStorageURL)] + mountedActions),
        PhaseCase(phase: .mounted(.cacheFull), chip: "Cache disk full", tone: .error,
                  actions: [.clearCache(id), .openInFinder(mp), .refresh(id), .eject(id), .remount(id)]),
        PhaseCase(phase: .draining(remaining: 3, reason: .user), chip: "Ejecting (3 left)", tone: .busy, actions: [.ejectNow(id)]),
        PhaseCase(phase: .draining(remaining: -1, reason: .user), chip: "Ejecting…", tone: .busy, actions: [.ejectNow(id)]),
        PhaseCase(phase: .draining(remaining: 2, reason: .clearCache), chip: "Ejecting (2 left)", tone: .busy, actions: []),
        PhaseCase(phase: .draining(remaining: 2, reason: .settingsChanged), chip: "Restarting (2 left)", tone: .busy, actions: []),
        PhaseCase(phase: .unmounting(.user), chip: "Ejecting…", tone: .busy, actions: []),
        PhaseCase(phase: .unmounting(.reconnect), chip: "Restarting…", tone: .busy, actions: []),
        PhaseCase(phase: .unmountStuck(.user), chip: "Files still open", tone: .warning, actions: [.forceEject(id)]),
        PhaseCase(phase: .stopping(next: .unmounted(.user)), chip: "Stopping…", tone: .busy, actions: []),
        PhaseCase(phase: .stopping(next: .backoff(last: .rcUnreachable)), chip: "Stopping…", tone: .busy, actions: []),
        PhaseCase(phase: .backingOff(attempt: 2, until: PresenterFixtures.now.addingTimeInterval(8), last: .mountTimeout),
                  chip: "Retrying in 8 s", tone: .warning, actions: [.retry(id), .showLog(log)]),
        PhaseCase(phase: .failed(.mountTimeout), chip: "Error", tone: .error, actions: [.retry(id), .showLog(log)]),
        PhaseCase(phase: .failed(.fuseInitRace), chip: "Error", tone: .error, actions: [.retry(id), .showLog(log)]),
        PhaseCase(phase: .failed(.authExpired), chip: "Sign-in needed", tone: .error, actions: [.signInAgain(id), .showLog(log)]),
    ]

    // MARK: - Rows

    @Test(arguments: phaseCases)
    func everyPhaseMapsToChipToneAndActions(_ c: PhaseCase) {
        let row = Fx.row(c.phase)
        #expect(row.id == "work")
        #expect(row.title == "Work Drive")
        #expect(row.chip == c.chip)
        #expect(row.chipTone == c.tone)
        #expect(row.actions == c.actions)
        #expect(row.subtitle.hasPrefix("Google Drive"))
    }

    @Test func dropboxQuotaLinksToDropboxStoragePage() {
        let model = MenuPresenter.model(statuses: ["box": Fx.status(.mounted(.quotaExceeded), id: "box")], remotes: [Fx.box],
                                        activity: [:], environment: Fx.readyEnv, now: Fx.now)
        #expect(model.rows[0].actions.first == .openURL(StatusText.dropboxStorageURL))
        #expect(model.rows[0].subtitle.hasPrefix("Dropbox"))
    }

    @Test func mountedSubtitleShowsPathAndAccountUsage() {
        let space = SpaceUsage(total: 15 * 1_073_741_824, used: 10 * 1_073_741_824, other: 2 * 1_073_741_824)
        let row = Fx.row(.mounted(.healthy), activity: RemoteActivity(space: space))
        #expect(row.subtitle == "Google Drive · /Users/test/FlashDrive/Work Drive · 12\u{00A0}GB of 15\u{00A0}GB used")
        #expect(Fx.row(.mounted(.healthy)).subtitle == "Google Drive · /Users/test/FlashDrive/Work Drive")
    }

    @Test func dailyUploadLimitHasItsOwnChipAndDetail() {
        let row = Fx.row(.mounted(.rateLimited), activity: RemoteActivity(lastError: .dailyUploadLimit))
        #expect(row.chip == "Daily upload limit")
        #expect(row.chipTone == .warning)
        #expect(row.subtitle.contains("Daily upload limit reached: uploads resume after Google's reset"))
        #expect(Fx.row(.mounted(.rateLimited)).subtitle.contains("Rate-limited, retrying"))
    }

    @Test func offlineAndStuckAndPendingDetails() {
        #expect(Fx.row(.mounted(.offline)).subtitle.contains("Offline: changes will upload when you're back online"))
        #expect(Fx.row(.unmountStuck(.user)).subtitle.contains("Files on Work Drive are still open"))
        #expect(Fx.row(.unmounted(lastKnownPending: 3)).subtitle.contains("3 files will upload next time you mount Work Drive"))
        #expect(Fx.row(.unmounted(lastKnownPending: 1)).subtitle.contains("1 file will upload next time you mount Work Drive"))
        #expect(!Fx.row(.unmounted(lastKnownPending: 0)).subtitle.contains("upload"))
        #expect(Fx.row(.draining(remaining: 3, reason: .user)).subtitle.contains("Waiting for 3 uploads to finish"))
        #expect(Fx.row(.blocked(.mountPointNotEmpty(Fx.mountPoint))).subtitle.contains("isn't empty"))
        #expect(Fx.row(.blocked(.staleMountNotCleared(Fx.mountPoint))).subtitle.contains("Couldn't clear an old mount"))
        #expect(Fx.row(.blocked(.configPasswordUnavailable)).subtitle.contains("can't unlock its saved sign-ins"))
    }

    @Test func cacheOutOfSpaceFromActivityShowsCacheDiskFull() {
        let row = Fx.row(.mounted(.healthy), activity: RemoteActivity(cacheOutOfSpace: true))
        #expect(row.chip == "Cache disk full")
        #expect(row.actions.first == .clearCache("work"))
    }

    @Test func fuseInitRaceHasItsOwnText() {
        let race = Fx.row(.failed(.fuseInitRace)).subtitle
        let timeout = Fx.row(.failed(.mountTimeout)).subtitle
        #expect(race != timeout)
        #expect(race.contains("FUSE-T"))
    }

    @Test func everyMountErrorHasDistinctText() {
        let errors: [MountError] = [.mountTimeout, .rcUnreachable, .volumeVanished, .authExpired, .spuriousUnmount,
                                    .unknownRemote(summary: "x"), .usageError(summary: "x"), .exited(code: 1, summary: "x"),
                                    .fuseInitRace]
        let texts = errors.map { StatusText.errorText($0, name: "Work Drive") }
        #expect(texts.allSatisfy { !$0.isEmpty })
        #expect(Set(texts).count == errors.count)
        #expect(StatusText.errorText(.exited(code: 3, summary: ""), name: "W").contains("3"))
    }

    @Test func everyPrerequisiteHasDistinctText() {
        let url = Fx.mountPoint
        let all: [Prerequisite] = [
            .rclone(.notFound(searched: [])), .rclone(.quarantined(url)), .rclone(.homebrewBuild(url)),
            .rclone(.tooOld(found: SemanticVersion(major: 1, minor: 70, patch: 0),
                            minimum: SemanticVersion(major: 1, minor: 76, patch: 0))),
            .rclone(.unrunnable(url, detail: "x")), .noFuseRuntime, .extensionDisabled(.fuseT), .extensionDisabled(.macFUSE),
            .mountPointNotEmpty(url), .mountPointIsFile(url), .configPasswordUnavailable, .staleMountNotCleared(url),
            .mountPointUnavailable(url, detail: "x"),
        ]
        let texts = all.map { StatusText.prerequisiteText($0) }
        #expect(texts.allSatisfy { !$0.isEmpty })
        #expect(Set(texts).count == all.count)
    }

    @Test func anUnavailableMountFolderNamesTheFolderButNotTheDetail() {
        let text = StatusText.prerequisiteText(.mountPointUnavailable(Fx.mountPoint, detail: "secret-ish detail"))
        #expect(text.contains(Fx.mountPoint.path))
        #expect(!text.contains("secret-ish detail"))
    }

    @Test func experimentalChipOnRouteA() {
        #expect(Fx.row(.mounted(.healthy), route: .nfsmount).chip == "Mounted · experimental")
        #expect(Fx.row(.starting(attempt: 1), route: .nfsmount).chip == "Starting… · experimental")
        #expect(Fx.row(.mounted(.healthy), route: .fuseTNFS).chip == "Mounted")
        #expect(Fx.row(.mounted(.healthy), route: nil).chip == "Mounted")
    }

    @Test func backoffCountdownRoundsUp() {
        let soon = MountPhase.backingOff(attempt: 1, until: Fx.now.addingTimeInterval(7.2), last: .rcUnreachable)
        #expect(Fx.row(soon).chip == "Retrying in 8 s")
        let due = MountPhase.backingOff(attempt: 1, until: Fx.now.addingTimeInterval(-1), last: .rcUnreachable)
        #expect(Fx.row(due).chip == "Retrying…")
    }

    @Test func rowsFollowRemoteOrderAndMissingStatusIsNotMounted() {
        let model = MenuPresenter.model(statuses: ["box": Fx.status(.mounted(.healthy), id: "box"),
                                                   "ghost": Fx.status(.mounted(.healthy), id: "ghost")],
                                        remotes: [Fx.work, Fx.box], activity: [:], environment: Fx.readyEnv, now: Fx.now)
        #expect(model.rows.map(\.id) == ["work", "box"])
        #expect(model.rows[0].chip == "Not mounted")
        #expect(model.rows[0].actions == [.mount("work")])
        #expect(model.rows[0].subtitle == "Google Drive")
    }

    @Test func frozenSignatureMatchesTheTimedOverload() {
        let statuses = ["work": Fx.status(.mounted(.healthy))]
        let a = MenuPresenter.model(statuses: statuses, remotes: [Fx.work], activity: [:], environment: Fx.readyEnv)
        let b = MenuPresenter.model(statuses: statuses, remotes: [Fx.work], activity: [:], environment: Fx.readyEnv, now: Fx.now)
        #expect(a == b)
    }

    // MARK: - Upload rows

    @Test func uploadRowsShowWaitingRetryAndProgress() {
        let queue = [
            QueueItem(name: "a.txt", id: 11, size: 100, expiry: 3.4, tries: 0, delay: 0, uploading: false),
            QueueItem(name: "b.pdf", id: 12, size: 100, expiry: 0, tries: 3, delay: 20, uploading: false),
            QueueItem(name: "c.mov", id: 13, size: 200, expiry: 0, tries: 0, delay: 0, uploading: true),
            QueueItem(name: "d.zip", id: 14, size: 200, expiry: 0, tries: 0, delay: 0, uploading: true),
            QueueItem(name: "e.doc", id: 15, size: 1, expiry: 1e9, tries: 0, delay: 0, uploading: false),
            QueueItem(name: "f.doc", id: 16, size: 1, expiry: -2, tries: 0, delay: 0, uploading: false),
        ]
        let transferring = [
            CoreStats.Transfer(name: "c.mov", size: 200, bytes: 100, percentage: nil),
            CoreStats.Transfer(name: "d.zip", size: 200, bytes: 10, percentage: 25),
        ]
        let row = Fx.row(.mounted(.healthy), activity: RemoteActivity(queue: queue, transferring: transferring, uploadsQueued: 6))
        #expect(row.uploads == [
            UploadRow(id: 11, name: "a.txt", progress: nil, detail: "waiting 4 s"),
            UploadRow(id: 12, name: "b.pdf", progress: nil, detail: "retry 3, next in 20 s"),
            UploadRow(id: 13, name: "c.mov", progress: 0.5, detail: "uploading", isUploading: true),
            UploadRow(id: 14, name: "d.zip", progress: 0.25, detail: "uploading", isUploading: true),
            UploadRow(id: 15, name: "e.doc", progress: nil, detail: "postponed"),
            UploadRow(id: 16, name: "f.doc", progress: nil, detail: "starting"),
        ])
    }

    @Test func uploadRowsAreEmptyWithoutActivity() {
        #expect(Fx.row(.mounted(.healthy)).uploads.isEmpty)
    }

    @Test func anItemAlreadyUploadingIsNotOfferedUploadNow() {
        let queue = [
            QueueItem(name: "a.txt", id: 11, size: 100, expiry: 3, tries: 0, delay: 0, uploading: false),
            QueueItem(name: "c.mov", id: 13, size: 200, expiry: 0, tries: 0, delay: 0, uploading: true),
            QueueItem(name: "e.doc", id: 15, size: 1, expiry: 1e9, tries: 0, delay: 0, uploading: false),
        ]
        let row = Fx.row(.mounted(.healthy), activity: RemoteActivity(queue: queue, uploadsInProgress: 1, uploadsQueued: 2))
        #expect(MenuPresenter.uploadActions(remote: "work", upload: row.uploads[0]) == [.uploadNow("work", 11), .postpone("work", 11)])
        #expect(MenuPresenter.uploadActions(remote: "work", upload: row.uploads[1]) == [.postpone("work", 13)])
        #expect(MenuPresenter.uploadActions(remote: "work", upload: row.uploads[2]) == [.uploadNow("work", 15), .postpone("work", 15)])
    }

    /// The rule keys on the flag, not on the wording of the detail line.
    @Test func uploadNowFollowsTheFlagNotTheDetailText() {
        #expect(UploadRow(id: 1, name: "a", detail: "x").isUploading == false)
        let sending = UploadRow(id: 1, name: "a", progress: 0.4, detail: "sending", isUploading: true)
        #expect(MenuPresenter.uploadActions(remote: "work", upload: sending) == [.postpone("work", 1)])
        let waiting = UploadRow(id: 2, name: "b", detail: StatusText.uploadingDetail, isUploading: false)
        #expect(MenuPresenter.uploadActions(remote: "work", upload: waiting) == [.uploadNow("work", 2), .postpone("work", 2)])
    }

    // MARK: - Icon (§6.1)

    @Test func iconAggregation() {
        let queued = RemoteActivity(queue: [QueueItem(name: "a", id: 1, size: 1, expiry: 5, tries: 0, delay: 0, uploading: false)],
                                    uploadsQueued: 1)
        #expect(MenuPresenter.model(statuses: [:], remotes: [], activity: [:], environment: Fx.readyEnv, now: Fx.now).icon == .idle)
        #expect(Fx.model(.unmounted(lastKnownPending: 0)).icon == .idle)
        #expect(Fx.model(.mounted(.healthy)).icon == .ready)
        #expect(Fx.model(.mounted(.offline)).icon == .ready)
        #expect(Fx.model(.mounted(.rateLimited)).icon == .ready)
        #expect(Fx.model(.mounted(.healthy), activity: queued).icon == .busy)
        #expect(Fx.model(.mounted(.healthy), activity: RemoteActivity(uploadsInProgress: 1)).icon == .busy)
        #expect(Fx.model(.mounted(.offline), activity: queued).icon == .busy)
        #expect(Fx.model(.blocked(.noFuseRuntime)).icon == .attention)
        #expect(Fx.model(.failed(.mountTimeout)).icon == .attention)
        #expect(Fx.model(.mounted(.authExpired), activity: queued).icon == .attention)
        #expect(Fx.model(.mounted(.quotaExceeded)).icon == .attention)
        #expect(Fx.model(.mounted(.cacheFull)).icon == .attention)
        #expect(Fx.model(.mounted(.healthy), activity: RemoteActivity(cacheOutOfSpace: true)).icon == .attention)
        var noRclone = Fx.readyEnv
        noRclone.rclone = .failure(.notFound(searched: []))
        #expect(Fx.model(.mounted(.healthy), env: noRclone).icon == .attention)
    }

    @Test func iconSymbolsAndBadge() {
        #expect(StatusText.symbolName(for: .idle) == "externaldrive")
        #expect(StatusText.symbolName(for: .ready) == "externaldrive.fill")
        #expect(StatusText.symbolName(for: .busy) == "arrow.up.circle")
        #expect(StatusText.symbolName(for: .attention) == "exclamationmark.triangle")
        let queue = (1...3).map { QueueItem(name: "f\($0)", id: $0, size: 1, expiry: 5, tries: 0, delay: 0, uploading: false) }
        #expect(StatusText.badge(for: Fx.model(.mounted(.healthy), activity: RemoteActivity(queue: queue, uploadsQueued: 3))) == "3")
        #expect(StatusText.badge(for: Fx.model(.mounted(.healthy))) == nil)
    }

    // MARK: - Banner (§6.2 item 1), precedence rclone > runtime > extension

    @Test func bannerPrecedence() {
        let allBad = EnvironmentSnapshot(rclone: .failure(.notFound(searched: [])), fuse: Fx.report([]),
                                         probe: .extensionDisabled(detail: "x"), route: nil)
        let rcloneBanner = Fx.model(.unmounted(lastKnownPending: 0), env: allBad).banner
        #expect(rcloneBanner == Banner(text: StatusText.rcloneBannerText(.notFound(searched: [])), action: .openChecklist))

        var noRuntime = allBad
        noRuntime.rclone = .success(Fx.rclone)
        #expect(Fx.model(.unmounted(lastKnownPending: 0), env: noRuntime).banner?.text == StatusText.noRuntimeBannerText)

        let extOff = EnvironmentSnapshot(rclone: .success(Fx.rclone), fuse: Fx.report([Fx.fuseT], .disabled),
                                         probe: .extensionDisabled(detail: "x"), route: .fuseTFSKit)
        let extBanner = Fx.model(.unmounted(lastKnownPending: 0), env: extOff).banner
        #expect(extBanner?.text == StatusText.extensionBannerText(.fuseT))
        #expect(extBanner?.action == .openChecklist)

        #expect(Fx.model(.mounted(.healthy)).banner == nil)
    }

    @Test func noBannerWhenTheRouteNeedsNoRuntimeOrExtension() {
        let nfs = EnvironmentSnapshot(rclone: .success(Fx.rclone), fuse: Fx.report([]), probe: nil, route: .nfsmount)
        #expect(Fx.model(.unmounted(lastKnownPending: 0), env: nfs).banner == nil)
        let c1n = EnvironmentSnapshot(rclone: .success(Fx.rclone), fuse: Fx.report([Fx.fuseT]), probe: .failed(detail: "x"),
                                      route: .fuseTNFS)
        #expect(Fx.model(.unmounted(lastKnownPending: 0), env: c1n).banner == nil)
        let unchecked = EnvironmentSnapshot()
        #expect(Fx.model(.unmounted(lastKnownPending: 0), env: unchecked).banner == nil)
    }

    @Test func bannerFallsBackToBlockedStatusesAndPasswordBannerIsLast() {
        let unchecked = EnvironmentSnapshot()
        let rclone = Fx.model(.blocked(.rclone(.homebrewBuild(Fx.rclone.url))), env: unchecked).banner
        #expect(rclone?.text == StatusText.rcloneBannerText(.homebrewBuild(Fx.rclone.url)))
        #expect(Fx.model(.blocked(.noFuseRuntime), env: unchecked).banner?.text == StatusText.noRuntimeBannerText)
        #expect(Fx.model(.blocked(.extensionDisabled(.macFUSE)), env: unchecked).banner?.text == StatusText.extensionBannerText(.macFUSE))
        let password = Fx.model(.blocked(.configPasswordUnavailable)).banner
        #expect(password == Banner(text: "FlashDrive can't unlock its saved sign-ins.", action: .retry("work")))

        let both = MenuPresenter.model(
            statuses: ["work": Fx.status(.blocked(.configPasswordUnavailable)), "box": Fx.status(.blocked(.noFuseRuntime), id: "box")],
            remotes: [Fx.work, Fx.box], activity: [:], environment: unchecked, now: Fx.now)
        #expect(both.banner?.text == StatusText.noRuntimeBannerText)
    }

    @Test func showChecklistWhileAnyStepIsNotDone() {
        #expect(!Fx.model(.mounted(.healthy)).showChecklist)
        var noRclone = Fx.readyEnv
        noRclone.rclone = .failure(.notFound(searched: []))
        #expect(Fx.model(.mounted(.healthy), env: noRclone).showChecklist)
        #expect(MenuPresenter.model(statuses: [:], remotes: [], activity: [:], environment: Fx.readyEnv, now: Fx.now).showChecklist)
    }

    // MARK: - Cache line and StatusText

    @Test func cacheLineSumsCacheBytesAcrossRemotes() {
        let model = MenuPresenter.model(
            statuses: ["work": Fx.status(.mounted(.healthy)), "box": Fx.status(.mounted(.healthy), id: "box")],
            remotes: [Fx.work, Fx.box],
            activity: ["work": RemoteActivity(cacheBytesUsed: 1_073_741_824),
                       "box": RemoteActivity(cacheBytesUsed: 205 * 1_048_576)],
            environment: Fx.readyEnv, now: Fx.now)
        #expect(model.cacheLine == "Cache 1.2\u{00A0}GB")
        #expect(Fx.model(.mounted(.healthy)).cacheLine == nil)
        #expect(StatusText.cacheLine(used: 1_073_741_824 + 205 * 1_048_576, limit: .gib(2)) == "Cache 1.2\u{00A0}GB of 2\u{00A0}GB")
    }

    /// A size never breaks across lines between number and unit ("12 GB" wrapping as "12 / GB" in the panel).
    @Test func sizesKeepNumberAndUnitTogether() {
        for count: Int64 in [2, 5 * 1024, 7 * 1_048_576, 12 * 1_073_741_824] {
            #expect(!StatusText.bytes(count).contains(" "))
        }
        #expect(StatusText.bytes(12 * 1_073_741_824) == "12\u{00A0}GB")
    }

    /// The copy buttons say what they copy.
    @Test func copyLabelsNameWhatTheyCopy() {
        #expect(StatusText.label(for: .copyText(StatusText.fuseTBrewCommand)) == "Copy Homebrew command")
        let quarantine = StatusText.quarantineCommand(URL(fileURLWithPath: "/usr/local/bin/rclone"))
        #expect(StatusText.label(for: .copyText(quarantine)) == "Copy command")
    }

    @Test func bytesUseBinaryUnits() {
        #expect(StatusText.bytes(0) == "0\u{00A0}bytes")
        #expect(StatusText.bytes(1) == "1\u{00A0}byte")
        #expect(StatusText.bytes(1000) == "1000\u{00A0}bytes")
        #expect(StatusText.bytes(1024) == "1\u{00A0}KB")
        #expect(StatusText.bytes(1536) == "1.5\u{00A0}KB")
        #expect(StatusText.bytes(48 * 1_048_576) == "48\u{00A0}MB")
        #expect(StatusText.bytes(1_000_000_000) == "954\u{00A0}MB")
        #expect(StatusText.bytes(10 * 1_073_741_824) == "10\u{00A0}GB")
        #expect(StatusText.bytes(4 * 1_073_741_824 + 205 * 1_048_576) == "4.2\u{00A0}GB")
        #expect(StatusText.bytes(150 * 1_073_741_824 + 400 * 1_048_576) == "150\u{00A0}GB")
        #expect(StatusText.bytes(1_099_511_627_776) == "1\u{00A0}TB")
        #expect(StatusText.bytes(-5) == "0\u{00A0}bytes")
    }

    @Test func usageLineIsUsedPlusOtherOnDriveAndUsedOnDropbox() {
        let gib: Int64 = 1_073_741_824
        let drive = SpaceUsage(total: 15 * gib, used: 10 * gib, free: 3 * gib, other: 2 * gib)
        #expect(StatusText.usage(drive, provider: .googleDrive) == "12\u{00A0}GB of 15\u{00A0}GB used")
        #expect(StatusText.usage(SpaceUsage(total: 15 * gib, used: 10 * gib), provider: .googleDrive)
                == "10\u{00A0}GB of 15\u{00A0}GB used")
        #expect(StatusText.usage(drive, provider: .dropbox) == "10\u{00A0}GB of 15\u{00A0}GB used")
        #expect(StatusText.usage(SpaceUsage(used: 10 * gib), provider: .dropbox) == "10\u{00A0}GB used")
        #expect(StatusText.usage(SpaceUsage(total: 15 * gib), provider: .googleDrive) == nil)
        #expect(StatusText.usage(nil, provider: .googleDrive) == nil)
    }

    @Test func actionLabelsAndHelp() {
        let url = URL(fileURLWithPath: "/x")
        let all: [UIAction] = [
            .mount("w"), .eject("w"), .forceEject("w"), .openInFinder(url), .refresh("w"), .signInAgain("w"), .retry("w"),
            .showLog(url), .uploadNow("w", 1), .postpone("w", 1), .clearCache("w"), .openChecklist, .openURL(url),
            .openSystemSettingsExtensions, .copyText("x"), .runQuarantineFix(url), .chooseRclone, .addRemote(.googleDrive),
            .addRemote(.dropbox), .probeAgain, .ejectNow("w"), .useBuiltInNFS, .useFuseTNFS, .remount("w"),
            .preferRuntime(.macFUSE), .preferRuntime(.fuseT),
        ]
        #expect(all.allSatisfy { !StatusText.label(for: $0).isEmpty })
        #expect(StatusText.label(for: .useBuiltInNFS) == "Use without installing anything (experimental)")
        #expect(StatusText.label(for: .useFuseTNFS) == "Use FUSE-T's NFS mode instead")
        #expect(StatusText.label(for: .ejectNow("w")) == "Eject now")
        #expect(StatusText.label(for: .forceEject("w")) == "Force eject")
        #expect(StatusText.label(for: .remount("w")) == "Remount")
        #expect(StatusText.label(for: .openChecklist) == "Open setup checklist")
        #expect(StatusText.label(for: .clearCache("w")) == "Clear cache…")
        #expect(StatusText.label(for: .addRemote(.dropbox)) == "Add Dropbox")
        #expect(StatusText.label(for: .openURL(StatusText.rcloneDownloadsURL)) == "Open rclone downloads")
        #expect(StatusText.label(for: .openURL(StatusText.fuseTSiteURL)) == "Open FUSE-T site")
        #expect(StatusText.help(for: .refresh("w"))?.contains("If a new file still doesn't show, choose Remount.") == true)
        #expect(StatusText.help(for: .mount("w")) == nil)
    }

    // MARK: - No secrets

    @Test func noSecretsReachAnyString() {
        let secret = "FIXTURE-SECRET-7"
        let url = URL(fileURLWithPath: "/usr/local/bin/rclone")
        let records = (0..<6).map {
            RemoteRecord(id: "r\($0)", displayName: "R\($0)", provider: .googleDrive, autoMount: true, createdAt: Fx.now)
        }
        let phases: [MountPhase] = [
            .failed(.exited(code: 1, summary: "token \(secret)")), .failed(.unknownRemote(summary: secret)),
            .failed(.usageError(summary: secret)),
            .backingOff(attempt: 1, until: Fx.now, last: .exited(code: 2, summary: secret)),
            .stopping(next: .failed(.usageError(summary: secret))),
            .mounted(.rateLimited),
        ]
        var statuses: [RemoteID: MountStatus] = [:]
        for (i, phase) in phases.enumerated() { statuses["r\(i)"] = Fx.status(phase, id: "r\(i)") }
        let activity: [RemoteID: RemoteActivity] = ["r5": RemoteActivity(lastError: .other("bearer \(secret)"))]
        for env in [
            EnvironmentSnapshot(rclone: .failure(.unrunnable(url, detail: secret)), fuse: Fx.report([]), probe: .failed(detail: secret)),
            EnvironmentSnapshot(rclone: .success(Fx.rclone), fuse: Fx.report([Fx.fuseT]), probe: .extensionDisabled(detail: secret),
                                route: .fuseTFSKit),
            EnvironmentSnapshot(rclone: .success(Fx.rclone), fuse: Fx.report([Fx.fuseT]), probe: .failed(detail: secret),
                                route: .fuseTFSKit),
        ] {
            let model = MenuPresenter.model(statuses: statuses, remotes: records, activity: activity, environment: env, now: Fx.now)
            let checklist = FirstRunChecklistBuilder.build(env: env, remotes: records, statuses: statuses)
            #expect(!String(describing: model).contains(secret))
            #expect(!String(describing: checklist).contains(secret))
        }
    }
}
