import Foundation

/// Pure state → view model for the menu-bar panel (01-architecture.md §6.1, §6.2, §7). The views only render
/// the result and send its `UIAction`s back.
public enum MenuPresenter {
    /// The frozen S6 signature. Uses the wall clock for the "Retrying in 8 s" countdown.
    public static func model(statuses: [RemoteID: MountStatus], remotes: [RemoteRecord],
                             activity: [RemoteID: RemoteActivity], environment: EnvironmentSnapshot) -> MenuModel {
        model(statuses: statuses, remotes: remotes, activity: activity, environment: environment, now: Date())
    }

    /// Same, with an explicit clock reading, so tests (and previews) are deterministic.
    public static func model(statuses: [RemoteID: MountStatus], remotes: [RemoteRecord],
                             activity: [RemoteID: RemoteActivity], environment: EnvironmentSnapshot,
                             now: Date) -> MenuModel {
        let known = remotes.compactMap { statuses[$0.id] }
        let rows = remotes.map { row(for: $0, status: statuses[$0.id], activity: activity[$0.id], now: now) }
        let banner = banner(environment: environment, statuses: known)
        let listedActivity = remotes.compactMap { activity[$0.id] }
        let cacheBytes = listedActivity.compactMap(\.cacheBytesUsed)
        let checklist = FirstRunChecklistBuilder.build(env: environment, remotes: remotes, statuses: statuses)
        return MenuModel(
            icon: icon(banner: banner, statuses: known, activity: activity),
            banner: banner,
            rows: rows,
            cacheLine: cacheBytes.isEmpty ? nil : StatusText.cacheLine(used: cacheBytes.reduce(0, +), limit: nil),
            showChecklist: !checklist.isComplete
        )
    }

    // MARK: - Icon (§6.1): attention > busy > ready > idle

    static func icon(banner: Banner?, statuses: [MountStatus], activity: [RemoteID: RemoteActivity]) -> MenuIcon {
        let needsAttention = banner != nil || statuses.contains { status in
            switch status.phase {
            case .blocked, .failed, .mounted(.authExpired), .mounted(.quotaExceeded), .mounted(.cacheFull): true
            case .mounted: activity[status.remoteID]?.cacheOutOfSpace == true
            default: false
            }
        }
        if needsAttention { return .attention }
        let uploading = statuses.contains { status in
            guard let a = activity[status.remoteID] else { return false }
            return !a.queue.isEmpty || a.uploadsInProgress > 0 || a.uploadsQueued > 0
        }
        if uploading { return .busy }
        let anyMounted = statuses.contains { if case .mounted = $0.phase { true } else { false } }
        return anyMounted ? .ready : .idle
    }

    // MARK: - Banner (§6.2 item 1): rclone > runtime > extension > saved sign-ins

    static func banner(environment env: EnvironmentSnapshot, statuses: [MountStatus]) -> Banner? {
        let blocked: [Prerequisite] = statuses.compactMap { if case .blocked(let p) = $0.phase { p } else { nil } }
        if let text = rcloneBanner(env, blocked) { return Banner(text: text, action: .openChecklist) }
        if runtimeMissing(env, blocked) { return Banner(text: StatusText.noRuntimeBannerText, action: .openChecklist) }
        if let text = extensionBanner(env, blocked) { return Banner(text: text, action: .openChecklist) }
        if let locked = statuses.first(where: { $0.phase == .blocked(.configPasswordUnavailable) }) {
            return Banner(text: StatusText.passwordBannerText, action: .retry(locked.remoteID))
        }
        return nil
    }

    private static func rcloneBanner(_ env: EnvironmentSnapshot, _ blocked: [Prerequisite]) -> String? {
        switch env.rclone {
        case .failure(let problem): return StatusText.rcloneBannerText(problem)
        case .success(let install): return install.supportsMount ? nil : StatusText.rcloneCannotMountBannerText
        case nil:
            for case .rclone(let problem) in blocked { return StatusText.rcloneBannerText(problem) }
            return nil
        }
    }

    private static func runtimeMissing(_ env: EnvironmentSnapshot, _ blocked: [Prerequisite]) -> Bool {
        if env.route == .nfsmount { return false }
        guard let fuse = env.fuse else { return blocked.contains(.noFuseRuntime) }
        return fuse.installed.isEmpty
    }

    private static func extensionBanner(_ env: EnvironmentSnapshot, _ blocked: [Prerequisite]) -> String? {
        if env.route == .fuseTNFS || env.route == .nfsmount { return nil }
        guard let probe = env.probe else {
            for case .extensionDisabled(let kind) in blocked { return StatusText.extensionBannerText(kind) }
            return nil
        }
        let kind = FirstRunChecklistBuilder.runtimeKind(env)
        switch probe {
        case .ok: return nil
        case .extensionDisabled: return StatusText.extensionBannerText(kind)
        case .timedOut, .failed: return StatusText.probeFailedBannerText(kind)
        }
    }

    // MARK: - Rows (§6.2 item 2)

    /// Chip, tone, actions and the state sentence of one row.
    struct RowState {
        var chip: String
        var tone: Tone
        var actions: [UIAction] = []
        var detail: String?
        var showsLocation = false
    }

    static func row(for remote: RemoteRecord, status: MountStatus?, activity: RemoteActivity?, now: Date) -> RemoteRow {
        let phase = status?.phase ?? .unmounted(lastKnownPending: 0)
        let mountPoint = status?.mountPoint ?? URL(fileURLWithPath: "/")
        var state = rowState(phase, remote: remote, mountPoint: mountPoint, activity: activity, now: now)
        // Only while an rclone of ours may be running on route (a): the next launch re-plans its route, so a row with no
        // process is on no route yet and must not say experimental.
        if status?.route == .nfsmount, phase.mayRunProcess { state.chip += " · experimental" }
        var parts = [StatusText.providerName(remote.provider)]
        if let detail = state.detail { parts.append(detail) }
        if state.showsLocation {
            parts.append(mountPoint.path)
            if let usage = StatusText.usage(activity?.space, provider: remote.provider) { parts.append(usage) }
        }
        return RemoteRow(id: remote.id, title: remote.displayName, subtitle: parts.joined(separator: " · "),
                         chip: state.chip, chipTone: state.tone, actions: state.actions,
                         uploads: uploadRows(activity))
    }

    static func rowState(_ phase: MountPhase, remote: RemoteRecord, mountPoint: URL, activity: RemoteActivity?,
                         now: Date) -> RowState {
        let id = remote.id
        let name = remote.displayName
        let log = StatusText.logFile(for: id)
        switch phase {
        case .unmounted(let pending):
            let note = pending > 0 ? "\(StatusText.files(pending)) will upload next time you mount \(name)" : nil
            return RowState(chip: "Not mounted", tone: .neutral, actions: [.mount(id)], detail: note)
        case .blocked(let prerequisite):
            return blockedState(prerequisite, id: id, log: log)
        case .preparing:
            return RowState(chip: "Starting…", tone: .busy)
        case .starting(let attempt):
            return RowState(chip: "Starting…", tone: .busy, detail: attempt > 1 ? "Attempt \(attempt)" : nil)
        case .mounted(let health):
            return mountedState(health, remote: remote, mountPoint: mountPoint, activity: activity)
        case .draining(let remaining, let reason):
            let verb = isRestart(reason) ? "Restarting" : "Ejecting"
            return RowState(chip: remaining >= 0 ? "\(verb) (\(remaining) left)" : "\(verb)…", tone: .busy,
                            actions: reason == .user ? [.ejectNow(id)] : [],
                            detail: remaining > 0 ? "Waiting for \(StatusText.uploads(remaining)) to finish" : nil)
        case .unmounting(let reason):
            return RowState(chip: isRestart(reason) ? "Restarting…" : "Ejecting…", tone: .busy)
        case .unmountStuck:
            return RowState(chip: "Files still open", tone: .warning, actions: [.forceEject(id)],
                            detail: "Files on \(name) are still open")
        case .stopping:
            return RowState(chip: "Stopping…", tone: .busy)
        case .backingOff(_, let until, let last):
            let seconds = Int(until.timeIntervalSince(now).rounded(.up))
            return RowState(chip: seconds > 0 ? "Retrying in \(seconds) s" : "Retrying…", tone: .warning,
                            actions: [.retry(id), .showLog(log)], detail: StatusText.errorText(last, name: name))
        case .failed(.authExpired):
            return RowState(chip: "Sign-in needed", tone: .error, actions: [.signInAgain(id), .showLog(log)],
                            detail: StatusText.errorText(.authExpired, name: name))
        case .failed(let error):
            return RowState(chip: "Error", tone: .error, actions: [.retry(id), .showLog(log)],
                            detail: StatusText.errorText(error, name: name))
        }
    }

    private static func isRestart(_ reason: UnmountReason) -> Bool {
        reason == .settingsChanged || reason == .reconnect
    }

    private static func blockedState(_ prerequisite: Prerequisite, id: RemoteID, log: URL) -> RowState {
        let detail = StatusText.prerequisiteText(prerequisite)
        switch prerequisite {
        case .rclone, .noFuseRuntime, .extensionDisabled:
            return RowState(chip: "Setup needed", tone: .warning, actions: [.openChecklist], detail: detail)
        case .mountPointNotEmpty(let url):
            return RowState(chip: "Folder isn't empty", tone: .warning, actions: [.openInFinder(url), .retry(id)], detail: detail)
        case .mountPointIsFile(let url):
            return RowState(chip: "Mount folder is a file", tone: .warning, actions: [.openInFinder(url), .retry(id)],
                            detail: detail)
        case .mountPointUnavailable:
            return RowState(chip: "Can't use the mount folder", tone: .warning, actions: [.retry(id)], detail: detail)
        case .configPasswordUnavailable:
            return RowState(chip: "Can't unlock", tone: .error, actions: [.retry(id)], detail: detail)
        case .staleMountNotCleared:
            return RowState(chip: "Old mount stuck", tone: .error, actions: [.retry(id), .showLog(log)], detail: detail)
        }
    }

    private static func mountedState(_ reported: MountHealth, remote: RemoteRecord, mountPoint: URL,
                                     activity: RemoteActivity?) -> RowState {
        let id = remote.id
        let base: [UIAction] = [.openInFinder(mountPoint), .refresh(id), .eject(id), .remount(id), .clearCache(id)]
        let health = reported == .healthy && activity?.cacheOutOfSpace == true ? .cacheFull : reported
        var state: RowState
        switch health {
        case .healthy:
            state = RowState(chip: "Mounted", tone: .good, actions: base)
        case .offline:
            state = RowState(chip: "Offline", tone: .warning, actions: base,
                             detail: "Offline: changes will upload when you're back online")
        case .authExpired:
            state = RowState(chip: "Sign-in needed", tone: .error, actions: [.signInAgain(id)] + base,
                             detail: StatusText.errorText(.authExpired, name: remote.displayName))
        case .rateLimited where activity?.lastError == .dailyUploadLimit:
            state = RowState(chip: "Daily upload limit", tone: .warning, actions: base,
                             detail: "Daily upload limit reached: uploads resume after Google's reset")
        case .rateLimited:
            state = RowState(chip: "Rate-limited", tone: .warning, actions: base, detail: "Rate-limited, retrying")
        case .quotaExceeded:
            let page = storagePage(remote.provider).map { [UIAction.openURL($0)] } ?? []
            state = RowState(chip: "Storage full", tone: .error, actions: page + base,
                             detail: "Your storage is full. Free up space to keep uploading.")
        case .cacheFull:
            state = RowState(chip: "Cache disk full", tone: .error,
                             actions: [.clearCache(id)] + base.filter { $0 != .clearCache(id) },
                             detail: "The disk that holds FlashDrive's cache is full. Clear the cache or lower the "
                                 + "minimum free space in Settings.")
        }
        state.showsLocation = true
        return state
    }

    private static func storagePage(_ provider: ProviderKind) -> URL? {
        switch provider {
        case .googleDrive: StatusText.googleDriveStorageURL
        case .dropbox: StatusText.dropboxStorageURL
        case .local, .sftp: nil
        }
    }

    // MARK: - Upload rows (§6.2, expandable list)

    /// rclone's "upload as soon as possible" and "postpone" expiries are ±1e9 s [R3]; anything this far out is postponed.
    static let postponedThreshold: Double = 1e8

    static func uploadRows(_ activity: RemoteActivity?) -> [UploadRow] {
        guard let activity else { return [] }
        return activity.queue.map { item in
            let transfer = activity.transferring.first { $0.name == item.name }
            return UploadRow(id: item.id, name: item.name, progress: transfer.flatMap(progress), detail: uploadDetail(item),
                             isUploading: item.uploading)
        }
    }

    private static func progress(_ transfer: CoreStats.Transfer) -> Double? {
        if let percentage = transfer.percentage { return min(max(Double(percentage) / 100, 0), 1) }
        guard transfer.size > 0 else { return nil }
        return min(max(Double(transfer.bytes) / Double(transfer.size), 0), 1)
    }

    /// The buttons for one upload row. An item rclone is already uploading gets no *Upload now*: it can't go sooner.
    public static func uploadActions(remote: RemoteID, upload: UploadRow) -> [UIAction] {
        let postpone = UIAction.postpone(remote, upload.id)
        return upload.isUploading ? [postpone] : [.uploadNow(remote, upload.id), postpone]
    }

    private static func uploadDetail(_ item: QueueItem) -> String {
        if item.uploading { return StatusText.uploadingDetail }
        if item.expiry >= postponedThreshold { return "postponed" }
        if item.tries > 0 {
            let delay = Int(item.delay.rounded(.up))
            return delay > 0 ? "retry \(item.tries), next in \(delay) s" : "retry \(item.tries)"
        }
        let wait = Int(item.expiry.rounded(.up))
        return wait > 0 ? "waiting \(wait) s" : "starting"
    }
}
