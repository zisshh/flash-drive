import Foundation

/// Pure state → first-run checklist (01-architecture.md §6.4). A step is `todo` when the user has something to do
/// now, and `blocked` while it waits on an earlier step.
public enum FirstRunChecklistBuilder {
    public static func build(env: EnvironmentSnapshot, remotes: [RemoteRecord],
                             statuses: [RemoteID: MountStatus]) -> FirstRunChecklist {
        let rclone = rcloneStep(env)
        let fuse = fuseStep(env)
        let ext = extensionStep(env, earlierDone: rclone.state == .done && fuse.state == .done)
        let add = addRemoteStep(remotes, rcloneDone: rclone.state == .done)
        let earlier = [rclone, fuse, ext, add].allSatisfy { $0.state == .done }
        let mount = mountStep(remotes, statuses: statuses, earlierDone: earlier)
        let steps = [rclone, fuse, ext, add, mount]
        return FirstRunChecklist(steps: steps, isComplete: steps.allSatisfy { $0.state == .done })
    }

    /// The runtime the extension step talks about: the route's, else the detected preference, else FUSE-T.
    static func runtimeKind(_ env: EnvironmentSnapshot) -> FuseRuntimeKind {
        switch env.route {
        case .fuseTFSKit, .fuseTNFS: .fuseT
        case .macFUSEFSKit: .macFUSE
        case .nfsmount, nil: env.fuse?.preferred(nil)?.kind ?? .fuseT
        }
    }

    // MARK: - Step 1: rclone

    static func rcloneStep(_ env: EnvironmentSnapshot) -> ChecklistStep {
        let getIt: [UIAction] = [.openURL(StatusText.rcloneDownloadsURL), .chooseRclone]
        func step(_ state: ChecklistStep.State, _ detail: String, _ actions: [UIAction] = []) -> ChecklistStep {
            ChecklistStep(id: .rclone, title: "Install rclone", state: state, detail: detail, actions: actions)
        }
        switch env.rclone {
        case nil:
            return step(.todo, "Checking for rclone…")
        case .success(let install) where install.supportsMount:
            return step(.done, "rclone \(install.version) at \(install.url.path)")
        case .success(let install):
            return step(.todo, "The rclone at \(install.url.path) can't mount drives. Install the official build from rclone.org.",
                        getIt)
        case .failure(.notFound):
            return step(.todo, "rclone isn't installed. Download the official build from rclone.org, or choose where your copy is.",
                        getIt)
        case .failure(.quarantined(let url)):
            let command = StatusText.quarantineCommand(url)
            return step(.todo, "macOS has quarantined rclone at \(url.path). To allow it, run this in Terminal: \(command)",
                        [.copyText(command), .runQuarantineFix(url), .chooseRclone])
        case .failure(.homebrewBuild(let url)):
            return step(.todo, "The Homebrew build of rclone at \(url.path) can't mount drives. "
                            + "Install the official build from rclone.org.", getIt)
        case .failure(.tooOld(let found, let minimum)):
            return step(.todo, "rclone \(found) is too old. FlashDrive needs \(minimum) or newer.", getIt)
        case .failure(.unrunnable(let url, _)):
            return step(.todo, "rclone at \(url.path) won't run. Install the official build from rclone.org.", getIt)
        }
    }

    // MARK: - Step 2: FUSE runtime

    static func fuseStep(_ env: EnvironmentSnapshot) -> ChecklistStep {
        func step(_ state: ChecklistStep.State, _ detail: String, _ actions: [UIAction] = []) -> ChecklistStep {
            ChecklistStep(id: .fuse, title: "Install FUSE-T", state: state, detail: detail, actions: actions)
        }
        let installed = env.fuse?.installed ?? []
        if env.route == .nfsmount {
            var detail = "Skipped: using built-in NFS (experimental)"
            // Condition 7: suggest switching, never switch automatically.
            if let runtime = env.fuse?.preferred(nil) {
                detail += ". \(StatusText.runtimeName(runtime.kind)) is installed now: to use it, turn off "
                    + "\"Use without installing anything\" in Settings."
            }
            return step(.done, detail)
        }
        guard let fuse = env.fuse else { return step(.todo, "Checking for FUSE-T…") }
        if let fuseT = fuse.installed.first(where: { $0.kind == .fuseT }) {
            return step(.done, "FUSE-T\(version(fuseT)) is installed.")
        }
        if let mac = installed.first(where: { $0.kind == .macFUSE }) {
            return step(.done, "Using macFUSE\(version(mac)).")
        }
        return step(.todo, "FUSE-T lets your storage appear in Finder. It is free for personal, non-commercial use. "
                        + "Install it from its site, or copy the Homebrew command.",
                    [.openURL(StatusText.fuseTSiteURL), .copyText(StatusText.fuseTBrewCommand),
                     .preferRuntime(.macFUSE), .useBuiltInNFS])
    }

    private static func version(_ runtime: FuseRuntime) -> String {
        runtime.version.map { " \($0)" } ?? ""
    }

    // MARK: - Step 3: file system extension

    static func extensionStep(_ env: EnvironmentSnapshot, earlierDone: Bool) -> ChecklistStep {
        func step(_ state: ChecklistStep.State, _ detail: String, _ actions: [UIAction] = []) -> ChecklistStep {
            ChecklistStep(id: .extensionOn, title: "Turn on the file system extension", state: state, detail: detail,
                          actions: actions)
        }
        if env.route == .fuseTNFS { return step(.done, "Not needed for FUSE-T's NFS mode") }
        if env.route == .nfsmount { return step(.done, "Not needed for built-in NFS (experimental)") }
        guard earlierDone else { return step(.blocked, "Finish steps 1 and 2 first.") }
        guard let probe = env.probe else { return step(.todo, "Checking the file system extension…", [.probeAgain]) }
        let kind = runtimeKind(env)
        let name = StatusText.runtimeName(kind)
        let lead: String
        switch probe {
        case .ok: return step(.done, "The file system extension is on.")
        case .extensionDisabled: lead = "\(name)'s file system extension is turned off."
        case .timedOut: lead = "The test mount with \(name) didn't finish in time."
        case .failed: lead = "The test mount with \(name) didn't work."
        }
        var detail = lead + " Open System Settings → General → Login Items & Extensions → File System Extensions "
            + "and switch \(name) on. If the switch is greyed out, choose By Category."
        if kind == .fuseT { detail += " Opening fuse-t.app also shows instructions." }
        if env.fuse?.extensionState[kind] == .disabled { detail += " System Settings lists it as off." }
        let fuseTInstalled = env.fuse?.installed.contains { $0.kind == .fuseT } ?? false
        let actions: [UIAction] = (fuseTInstalled ? [.useFuseTNFS] : []) + [.openSystemSettingsExtensions, .probeAgain]
        return step(.todo, detail, actions)
    }

    // MARK: - Steps 4 and 5

    static func addRemoteStep(_ remotes: [RemoteRecord], rcloneDone: Bool) -> ChecklistStep {
        func step(_ state: ChecklistStep.State, _ detail: String, _ actions: [UIAction] = []) -> ChecklistStep {
            ChecklistStep(id: .addRemote, title: "Add your storage", state: state, detail: detail, actions: actions)
        }
        if !remotes.isEmpty { return step(.done, "Added: " + remotes.map(\.displayName).joined(separator: ", ")) }
        guard rcloneDone else { return step(.blocked, "Finish step 1 first.") }
        return step(.todo, "Connect Google Drive or Dropbox with your own app credentials. The setup guide explains how.",
                    [.addRemote(.googleDrive), .addRemote(.dropbox)])
    }

    static func mountStep(_ remotes: [RemoteRecord], statuses: [RemoteID: MountStatus], earlierDone: Bool) -> ChecklistStep {
        func step(_ state: ChecklistStep.State, _ detail: String, _ actions: [UIAction] = []) -> ChecklistStep {
            ChecklistStep(id: .mounted, title: "Mount it", state: state, detail: detail, actions: actions)
        }
        if let mounted = remotes.first(where: { statuses[$0.id]?.phase == .mounted(.healthy) }) {
            return step(.done, "\(mounted.displayName) is mounted.")
        }
        guard earlierDone, let remote = remotes.first else { return step(.blocked, "Finish the steps above first.") }
        let id = remote.id
        let name = remote.displayName
        let log = StatusText.logFile(for: id)
        switch statuses[id]?.phase ?? .unmounted(lastKnownPending: 0) {
        case .unmounted:
            return step(.todo, "Mount \(name) to see it in Finder.", [.mount(id)])
        case .failed(.authExpired):
            return step(.todo, StatusText.errorText(.authExpired, name: name), [.signInAgain(id), .showLog(log)])
        case .failed(let error), .backingOff(_, _, let error):
            return step(.todo, StatusText.errorText(error, name: name), [.retry(id), .showLog(log)])
        case .blocked(let prerequisite):
            return step(.todo, StatusText.prerequisiteText(prerequisite))
        case .mounted:
            return step(.todo, "\(name) is mounted, but it reports a problem. Its row in the menu says what to do.")
        case .preparing, .starting, .draining, .unmounting, .unmountStuck, .stopping:
            return step(.todo, "Waiting for \(name)…")
        }
    }
}
