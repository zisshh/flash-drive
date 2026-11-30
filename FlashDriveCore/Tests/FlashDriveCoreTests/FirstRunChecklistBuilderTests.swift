import Foundation
import Testing
@testable import FlashDriveCore

/// First-run checklist (01-architecture.md §6.4). `todo` = the user has something to do now;
/// `blocked` = waiting on an earlier step.
@Suite("FirstRunChecklistBuilder")
struct FirstRunChecklistBuilderTests {
    typealias Fx = PresenterFixtures

    static func build(_ env: EnvironmentSnapshot = Fx.readyEnv, remotes: [RemoteRecord] = [Fx.work],
                      _ phase: MountPhase? = .mounted(.healthy)) -> FirstRunChecklist {
        let statuses = phase.map { ["work": Fx.status($0)] } ?? [:]
        return FirstRunChecklistBuilder.build(env: env, remotes: remotes, statuses: statuses)
    }

    static func step(_ id: ChecklistStep.ID, _ env: EnvironmentSnapshot = Fx.readyEnv, remotes: [RemoteRecord] = [Fx.work],
                     _ phase: MountPhase? = .mounted(.healthy)) -> ChecklistStep {
        build(env, remotes: remotes, phase).steps.first { $0.id == id }!
    }

    static func env(rclone: Result<RcloneInstall, RcloneProblem>? = .success(Fx.rclone),
                    fuse: FuseRuntimeReport? = Fx.report([Fx.fuseT]), probe: ProbeResult? = .ok(fsTypeName: nil),
                    route: MountRoute? = .fuseTFSKit) -> EnvironmentSnapshot {
        EnvironmentSnapshot(rclone: rclone, fuse: fuse, probe: probe, route: route)
    }

    static func allActions(_ c: FirstRunChecklist) -> [UIAction] { c.steps.flatMap(\.actions) }

    @Test func everythingDone() {
        let c = Self.build()
        #expect(c.steps.map(\.id) == [.rclone, .fuse, .extensionOn, .addRemote, .mounted])
        #expect(c.steps.map(\.id.rawValue) == [1, 2, 3, 4, 5])
        #expect(c.steps.allSatisfy { $0.state == .done })
        #expect(c.steps.allSatisfy { $0.actions.isEmpty })
        #expect(c.isComplete)
        #expect(c.steps.map(\.title) == ["Install rclone", "Install FUSE-T", "Turn on the file system extension",
                                         "Add your storage", "Mount it"])
    }

    // MARK: - Step 1: rclone

    @Test func rcloneStates() {
        let url = Fx.rclone.url
        let getIt: [UIAction] = [.openURL(StatusText.rcloneDownloadsURL), .chooseRclone]

        let found = Self.step(.rclone)
        #expect(found.state == .done)
        #expect(found.detail.contains("1.76.0"))
        #expect(found.detail.contains("/usr/local/bin/rclone"))

        let checking = Self.step(.rclone, Self.env(rclone: nil))
        #expect(checking.state == .todo)
        #expect(checking.actions.isEmpty)

        let missing = Self.step(.rclone, Self.env(rclone: .failure(.notFound(searched: [url]))))
        #expect(missing.state == .todo)
        #expect(missing.actions == getIt)

        let brew = Self.step(.rclone, Self.env(rclone: .failure(.homebrewBuild(url))))
        #expect(brew.state == .todo)
        #expect(brew.detail.contains("Homebrew"))
        #expect(brew.actions == getIt)

        let old = Self.step(.rclone, Self.env(rclone: .failure(.tooOld(found: SemanticVersion(major: 1, minor: 70, patch: 0),
                                                                        minimum: SemanticVersion(major: 1, minor: 76, patch: 0)))))
        #expect(old.state == .todo)
        #expect(old.detail.contains("1.70.0"))
        #expect(old.detail.contains("1.76.0"))
        #expect(old.actions == getIt)

        let broken = Self.step(.rclone, Self.env(rclone: .failure(.unrunnable(url, detail: "killed"))))
        #expect(broken.state == .todo)
        #expect(broken.actions == getIt)

        var noMount = Fx.rclone
        noMount.goTags = []
        noMount.supportsMount = false
        let cannotMount = Self.step(.rclone, Self.env(rclone: .success(noMount)))
        #expect(cannotMount.state == .todo)
        #expect(cannotMount.actions == getIt)
    }

    @Test func quarantinedRcloneOffersTheExactCommand() {
        let url = Fx.rclone.url
        let q = Self.step(.rclone, Self.env(rclone: .failure(.quarantined(url))))
        let command = "xattr -d com.apple.quarantine /usr/local/bin/rclone"
        #expect(q.state == .todo)
        #expect(q.detail.contains(command))
        #expect(q.actions == [.copyText(command), .runQuarantineFix(url), .chooseRclone])

        let spaced = URL(fileURLWithPath: "/Users/test/My Tools/rclone")
        #expect(StatusText.quarantineCommand(spaced) == "xattr -d com.apple.quarantine '/Users/test/My Tools/rclone'")
        let quote = URL(fileURLWithPath: "/Users/test/it's/rclone")
        #expect(StatusText.quarantineCommand(quote) == #"xattr -d com.apple.quarantine '/Users/test/it'\''s/rclone'"#)
    }

    // MARK: - Step 2: FUSE runtime

    @Test func fuseRuntimeStates() {
        #expect(Self.step(.fuse).state == .done)
        let checking = Self.step(.fuse, Self.env(fuse: nil, probe: nil, route: nil))
        #expect(checking.state == .todo)
        #expect(checking.actions.isEmpty)

        let mac = Self.step(.fuse, Self.env(fuse: Fx.report([Fx.macFUSE]), route: .macFUSEFSKit))
        #expect(mac.state == .done)
        #expect(mac.detail.contains("macFUSE"))

        let none = Self.step(.fuse, Self.env(fuse: Fx.report([]), probe: nil, route: nil), nil)
        #expect(none.state == .todo)
        #expect(none.detail.contains("free for personal, non-commercial use"))
        #expect(none.actions == [.openURL(StatusText.fuseTSiteURL), .copyText(StatusText.fuseTBrewCommand),
                                 .preferRuntime(.macFUSE), .useBuiltInNFS])
        #expect(StatusText.fuseTBrewCommand == "brew install macos-fuse-t/homebrew-cask/fuse-t")
    }

    /// §6.4 step 2: "Use macFUSE instead" sits after the brew command and the licence note, before the consented
    /// built-in NFS offer, and is offered only while step 2 still has something to do.
    @Test func useMacFUSEInsteadIsOfferedOnlyWhileNoRuntimeIsInstalled() {
        let none = Self.step(.fuse, Self.env(fuse: Fx.report([]), probe: nil, route: nil), nil)
        let index = none.actions.firstIndex(of: .preferRuntime(.macFUSE))
        #expect(index == 2)
        #expect(none.actions.firstIndex(of: .copyText(StatusText.fuseTBrewCommand)) == 1)
        #expect(none.actions.firstIndex(of: .useBuiltInNFS) == 3)
        #expect(StatusText.label(for: .preferRuntime(.macFUSE)) == "Use macFUSE instead")
        #expect(StatusText.label(for: .preferRuntime(.fuseT)) == "Use FUSE-T instead")

        let notOfferedWhen: [EnvironmentSnapshot] = [
            Self.env(),                                                                    // FUSE-T installed
            Self.env(fuse: Fx.report([Fx.macFUSE]), route: .macFUSEFSKit),                 // macFUSE installed
            Self.env(fuse: Fx.report([Fx.fuseT, Fx.macFUSE])),                             // both
            Self.env(fuse: nil, probe: nil, route: nil),                                   // not detected yet
            Self.env(fuse: Fx.report([]), probe: nil, route: .nfsmount),                   // route a chosen
            Self.env(probe: .extensionDisabled(detail: "x")),                              // FUSE-T, extension off
        ]
        for env in notOfferedWhen {
            #expect(!Self.allActions(Self.build(env)).contains(.preferRuntime(.macFUSE)))
        }
        let all = Self.allActions(Self.build(Self.env(fuse: Fx.report([]), probe: nil, route: nil)))
        #expect(all.filter { $0 == .preferRuntime(.macFUSE) }.count == 1)
    }

    @Test func builtInNFSIsOfferedOnlyWhenNoRuntimeIsDetected() {
        #expect(!Self.allActions(Self.build()).contains(.useBuiltInNFS))
        let probeFailed = Self.env(probe: .failed(detail: "x"))
        #expect(!Self.allActions(Self.build(probeFailed)).contains(.useBuiltInNFS))
        let macOnly = Self.env(fuse: Fx.report([Fx.macFUSE]), probe: .extensionDisabled(detail: "x"), route: .macFUSEFSKit)
        #expect(!Self.allActions(Self.build(macOnly)).contains(.useBuiltInNFS))
        let unchecked = Self.env(fuse: nil, probe: nil, route: nil)
        #expect(!Self.allActions(Self.build(unchecked)).contains(.useBuiltInNFS))
        let none = Self.env(fuse: Fx.report([]), probe: nil, route: nil)
        #expect(Self.allActions(Self.build(none)).filter { $0 == .useBuiltInNFS }.count == 1)
    }

    @Test func routeASkipsTheRuntimeStepAndSuggestsSwitchingLater() {
        let nfs = Self.env(fuse: Fx.report([]), probe: nil, route: .nfsmount)
        let skipped = Self.step(.fuse, nfs)
        #expect(skipped.state == .done)
        #expect(skipped.detail == "Skipped: using built-in NFS (experimental)")
        #expect(skipped.actions.isEmpty)

        let later = Self.step(.fuse, Self.env(fuse: Fx.report([Fx.fuseT]), probe: nil, route: .nfsmount))
        #expect(later.state == .done)
        #expect(later.detail.hasPrefix("Skipped: using built-in NFS (experimental)"))
        #expect(later.detail.contains("FUSE-T is installed now"))
    }

    // MARK: - Step 3: extension

    @Test func extensionStates() {
        #expect(Self.step(.extensionOn).state == .done)

        let notNeededC1n = Self.step(.extensionOn, Self.env(probe: .failed(detail: "x"), route: .fuseTNFS))
        #expect(notNeededC1n.state == .done)
        #expect(notNeededC1n.detail == "Not needed for FUSE-T's NFS mode")
        let notNeededA = Self.step(.extensionOn, Self.env(fuse: Fx.report([]), probe: nil, route: .nfsmount))
        #expect(notNeededA.state == .done)
        #expect(notNeededA.detail == "Not needed for built-in NFS (experimental)")

        #expect(Self.step(.extensionOn, Self.env(rclone: .failure(.notFound(searched: [])))).state == .blocked)
        #expect(Self.step(.extensionOn, Self.env(fuse: Fx.report([]), probe: nil, route: nil)).state == .blocked)

        let unchecked = Self.step(.extensionOn, Self.env(probe: nil))
        #expect(unchecked.state == .todo)
        #expect(unchecked.actions == [.probeAgain])

        let off = Self.step(.extensionOn, Self.env(fuse: Fx.report([Fx.fuseT], .disabled), probe: .extensionDisabled(detail: "x")))
        #expect(off.state == .todo)
        #expect(off.actions == [.useFuseTNFS, .openSystemSettingsExtensions, .probeAgain])
        #expect(off.detail.contains("Login Items & Extensions"))
        #expect(off.detail.contains("By Category"))
        #expect(off.detail.contains("fuse-t.app"))
        #expect(off.detail.contains("System Settings lists it as off"))

        let timedOut = Self.step(.extensionOn, Self.env(fuse: Fx.report([Fx.fuseT], .unknown), probe: .timedOut))
        #expect(timedOut.state == .todo)
        #expect(timedOut.actions == [.useFuseTNFS, .openSystemSettingsExtensions, .probeAgain])
        #expect(!timedOut.detail.contains("System Settings lists it as off"))
        #expect(timedOut.detail != off.detail)

        let macFailed = Self.step(.extensionOn, Self.env(fuse: Fx.report([Fx.macFUSE]), probe: .failed(detail: "x"), route: .macFUSEFSKit))
        #expect(macFailed.state == .todo)
        #expect(macFailed.actions == [.openSystemSettingsExtensions, .probeAgain])
        #expect(macFailed.detail.contains("macFUSE"))
    }

    @Test func fuseTNFSIsOfferedOnlyWhenFuseTIsPresentAndTheProbeFailed() {
        #expect(!Self.allActions(Self.build()).contains(.useFuseTNFS))
        #expect(!Self.allActions(Self.build(Self.env(probe: nil))).contains(.useFuseTNFS))
        #expect(!Self.allActions(Self.build(Self.env(fuse: Fx.report([]), probe: nil, route: nil))).contains(.useFuseTNFS))
        #expect(Self.allActions(Self.build(Self.env(probe: .failed(detail: "x")))).contains(.useFuseTNFS))
    }

    // MARK: - Steps 4 and 5

    @Test func addRemoteStates() {
        let done = Self.step(.addRemote)
        #expect(done.state == .done)
        #expect(done.detail.contains("Work Drive"))

        let todo = Self.step(.addRemote, remotes: [], nil)
        #expect(todo.state == .todo)
        #expect(todo.actions == [.addRemote(.googleDrive), .addRemote(.dropbox)])

        #expect(Self.step(.addRemote, Self.env(rclone: .failure(.notFound(searched: []))), remotes: [], nil).state == .blocked)
    }

    @Test func mountStates() {
        let done = Self.step(.mounted)
        #expect(done.state == .done)
        #expect(done.detail.contains("Work Drive"))

        let todo = Self.step(.mounted, Fx.readyEnv, .unmounted(lastKnownPending: 0))
        #expect(todo.state == .todo)
        #expect(todo.detail.contains("Work Drive"))
        #expect(todo.actions == [.mount("work")])

        let noStatus = Self.step(.mounted, Fx.readyEnv, nil)
        #expect(noStatus.state == .todo)
        #expect(noStatus.actions == [.mount("work")])

        let failed = Self.step(.mounted, Fx.readyEnv, .failed(.mountTimeout))
        #expect(failed.state == .todo)
        #expect(failed.detail.contains(StatusText.errorText(.mountTimeout, name: "Work Drive")))
        #expect(failed.actions == [.retry("work"), .showLog(Fx.workLog)])

        let offline = Self.step(.mounted, Fx.readyEnv, .mounted(.offline))
        #expect(offline.state == .todo)

        #expect(Self.step(.mounted, Fx.readyEnv, remotes: [], nil).state == .blocked)
        #expect(Self.step(.mounted, Self.env(probe: .extensionDisabled(detail: "x")), .unmounted(lastKnownPending: 0)).state == .blocked)
    }

    @Test func incompleteWhileAnyStepIsNotDone() {
        #expect(!Self.build(Fx.readyEnv, .unmounted(lastKnownPending: 0)).isComplete)
        #expect(!Self.build(Self.env(rclone: nil)).isComplete)
        let routeA = Self.env(fuse: Fx.report([]), probe: nil, route: .nfsmount)
        #expect(Self.build(routeA).isComplete)
    }
}
