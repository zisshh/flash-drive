import AppKit
import FlashDriveCore
import os
import SwiftUI

/// The object the views observe (01-architecture.md §9 S9). A thin adapter: `FlashDriveComposition` in Core does the
/// work; this class publishes its `AppState`, keeps the window-only state (forms, drafts, sheets), performs the
/// `UIEffect`s that need AppKit, and always activates the app before showing a window (§6.3, 08 D3).
@MainActor
final class AppEnvironment: ObservableObject {
    static let live = AppEnvironment(launch: .current())

    /// Window IDs of the windows `WindowHost` opens (`AppWindows`).
    enum WindowID {
        static let consent = AppWindowID.consent
        static let quit = AppWindowID.quit
        static let signInAgain = AppWindowID.signInAgain
        static let clearCache = AppWindowID.clearCache
    }

    enum ConsentSource { case checklist, settings }

    let launch: LaunchConfiguration
    let composition: FlashDriveComposition
    let providers: [ProviderKind]

    @Published private(set) var state: AppState?
    // Add storage
    @Published var addForm = AddRemoteForm(provider: .googleDrive)
    @Published private(set) var addState: AddRemoteFlowState = .editing(issues: [])
    @Published var localFolder: URL?
    // Settings
    @Published var settingsDraft = FlashDriveSettings() {
        didSet { if settingsDraft != oldValue { validateDraft() } }
    }
    /// The draft's issues, found off the main actor once per draft value (they write a probe file).
    @Published private(set) var draftIssues: [SettingsIssue] = []
    // Sheets
    @Published private(set) var consentSource: ConsentSource = .checklist
    @Published private(set) var quitModel: QuitSheetModel?
    @Published private(set) var signInAgain: (id: RemoteID, state: AddRemoteFlowState)?
    /// The open clear-cache question (F16), answered at most once.
    @Published private(set) var clearCache = ClearCacheAsking()
    // Activity
    @Published private(set) var activityRemote: RemoteID?
    @Published private(set) var activityModel: ActivityModel?

    /// Opens a window by ID: `WindowHost.open`, set once the shell exists (`makeShell`), so non-view code (startup,
    /// effects, the quit gate) can open windows. Windows asked for before that are owed (`WindowOpenScheduler`).
    var windowOpener: ((String) -> Void)? {
        didSet { if windowOpener != nil { open(windows.openerArrived()) } }
    }
    var windowCloser: ((String) -> Void)?
    /// The menu bar item (§6.1) and the windows, made by `makeShell`.
    private(set) var statusItem: StatusItemController?
    private(set) var windowHost: WindowHost?

    private weak var delegate: AppDelegate?
    private let observer = SystemEventObserver()
    /// Each window's sign-in; a new run replaces the one before, which can then no longer change the window.
    private let addRun = SignInRun()
    private let signInAgainRun = SignInRun()
    private var started = false
    /// Windows asked for before the window opener exists are owed, not lost (the first-run checklist).
    private var windows = WindowOpenScheduler()
    private var draftValidator: SettingsDraftValidator?
    private var pendingQuit: (files: Int, bytes: Int64)?
    private static let logger = Logger(subsystem: "com.example.flashdrive", category: "app")

    init(launch: LaunchConfiguration) {
        self.launch = launch
        composition = FlashDriveComposition(basics: launch.basics())
        providers = AddRemoteFlow.providers(arguments: launch.arguments)
        #if DEBUG
        if launch.isolated {
            Self.logger.notice("\(LaunchConfiguration.isolationNotice, privacy: .public) \(launch.home.path, privacy: .public)")
        }
        #endif
    }

    // MARK: - Startup

    /// Called once from `applicationDidFinishLaunching`: connects the quit gate, then runs the startup sequence.
    func start(delegate: AppDelegate) {
        guard !started else { return }
        started = true
        self.delegate = delegate
        delegate.quitCoordinator = composition
        delegate.onQuitNeedsConfirmation = { [weak self] files, bytes in self?.askToQuit(files: files, bytes: bytes) }
        delegate.onDrainProgress = { [weak self] remaining in self?.quitPhase(.uploading(remaining: remaining)) }
        delegate.onDrainTimedOut = { [weak self] remaining in self?.quitPhase(.timedOut(remaining: remaining)) }
        makeShell()

        let states = composition.states()
        Task { [weak self] in
            for await next in states { self?.received(next) }
        }
        observer.start()
        let events = observer.events, composition = composition
        Task {
            for await event in events { await composition.handle(event) }
        }
        Task { await composition.start() }
    }

    private func received(_ next: AppState) {
        state = next
        statusItem?.update(next.menu)
        open(windows.stateArrived(showChecklist: next.menu.showChecklist, rcloneFound: next.environment.rclone != nil,
                                  checklist: ChecklistView.windowID))
        if let id = activityRemote { Task { await refreshActivity(id) } }
    }

    // MARK: - Actions

    /// Every `UIAction` from the menu, the checklist and the activity window. A *Show log* in the menu opens the
    /// activity window of that remote, which lists its recent errors and offers the full log.
    func send(_ action: UIAction, fromMenu: Bool = false) {
        if fromMenu, case .showLog(let url) = action {
            openActivity(url.deletingPathExtension().lastPathComponent)
            return
        }
        Task {
            if let effect = await composition.perform(action) { perform(effect) }
        }
    }

    func perform(_ effect: UIEffect) {
        switch effect {
        case .open(let url):
            NSWorkspace.shared.open(url)
        case .copy(let text):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        case .openSystemSettingsExtensions:
            if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        case .showChecklist:
            show(ChecklistView.windowID)
            Task { await composition.recheckEnvironment() }
        case .showAddStorage(let kind):
            openAddStorage(kind)
        case .askNFSConsent:
            consentSource = .checklist
            show(WindowID.consent)
        case .askClearCache(let question):
            clearCache.ask(question)
            show(WindowID.clearCache)
        case .askQuarantineFix(let url):
            confirmQuarantineFix(url)
        case .chooseRclone:
            if let url = chooseFile(prompt: "Choose rclone") {
                Task {
                    if let effect = await composition.setRcloneOverride(url) { perform(effect) }
                }
            }
        case .showSignInAgain(let id):
            startSignInAgain(id)
        case .notice(let text):
            notify(text)
        }
    }

    func footer(_ item: MenuFooterItem) {
        switch item {
        case .addStorage: openAddStorage(.googleDrive)
        case .settings: openSettings()
        case .checklist: perform(.showChecklist)
        case .quit: NSApplication.shared.terminate(nil)
        }
    }

    // MARK: - Windows

    func show(_ id: String) {
        let now = windows.request(id)
        if now.isEmpty { Self.logger.notice("window \(id, privacy: .public) owed until a window opener exists") }
        open(now)
    }

    private func open(_ ids: [String]) {
        guard !ids.isEmpty, let windowOpener else { return }
        NSApplication.shared.activate()
        for id in ids { windowOpener(id) }
    }

    func close(_ id: String) {
        windowCloser?(id)
    }

    // MARK: - Add storage

    var existingNames: [String] { state?.remotes.map(\.displayName) ?? [] }

    func openAddStorage(_ kind: ProviderKind) {
        if case .signingIn = addState {} else {
            addForm = AddRemoteForm(provider: providers.contains(kind) ? kind : .googleDrive)
            addState = .editing(issues: [])
            localFolder = nil
        }
        show(AddRemoteView.windowID)
    }

    var addActions: AddRemoteActions {
        var actions = AddRemoteActions()
        actions.signIn = { [weak self] in self?.signIn() }
        actions.cancelSignIn = { [weak self] in
            guard let self else { return }
            self.addRun.cancel(in: self.addState)   // not while saving (§5.5)
        }
        actions.tryAgain = { [weak self] in self?.addState = .editing(issues: []) }
        actions.mountNow = { [weak self] record in
            self?.send(.mount(record.id))
            self?.closeAddStorage()
        }
        actions.close = { [weak self] in self?.closeAddStorage() }
        actions.openHelp = { [weak self] in self?.openHelp() }
        actions.openBrowser = { url in NSWorkspace.shared.open(url) }
        actions.chooseFolder = { [weak self] in
            if let folder = self?.chooseFolder(prompt: "Use this folder") { self?.localFolder = folder }
        }
        return actions
    }

    private func signIn() {
        let new: NewRemote?
        if addForm.provider == .local {
            addState = AddRemoteFlow.startLocal(addForm, folder: localFolder, existingNames: existingNames)
            new = AddRemoteFlow.newLocalRemote(from: addForm, folder: localFolder, existingNames: existingNames)
        } else {
            addState = AddRemoteFlow.start(addForm, existingNames: existingNames)
            new = AddRemoteFlow.newRemote(from: addForm)
        }
        guard case .signingIn = addState, let new else { return }
        // *Cancel* cancels the run; `follow` then returns to the form (§5.5), with `addForm` untouched.
        addRun.start({ [composition] in composition.addRemote(new) }, apply: { [weak self] change in
            guard let self else { return }
            self.addState = change(self.addState)
        })
    }

    private func closeAddStorage() {
        addRun.cancel(in: addState)
        addState = .editing(issues: [])
        close(AddRemoteView.windowID)
    }

    private func openHelp() {
        let page = addForm.provider == .dropbox
            ? "https://rclone.org/dropbox/#get-your-own-dropbox-app-id"
            : "https://rclone.org/drive/#making-your-own-client-id"
        if let url = URL(string: page) { NSWorkspace.shared.open(url) }
    }

    // MARK: - Sign in again

    private func startSignInAgain(_ id: RemoteID) {
        signInAgain = (id, .signingIn(.starting))
        show(WindowID.signInAgain)
        // Replaces a run that is still going: its late changes no longer reach this window (review S1).
        signInAgainRun.start({ [composition] in composition.signInAgain(id) }, apply: { [weak self] change in
            guard let self, let current = self.signInAgain else { return }   // nil: *Cancel* closed the window
            self.signInAgain = (current.id, change(current.state))
        })
    }

    /// *Cancel*, *Close* and closing the window. While saving the run is left to finish (the remount follows).
    func cancelSignInAgain() {
        if let state = signInAgain?.state { signInAgainRun.cancel(in: state) }
        signInAgain = nil
        close(WindowID.signInAgain)
    }

    // MARK: - Settings

    func openSettings() {
        if let current = state?.settings { settingsDraft = current }
        validateDraft()
        show(SettingsView.windowID)
    }

    /// Validates the draft on `SettingsDraftValidator` (off the main actor, cached per value); a result for a draft
    /// that has since changed is dropped.
    private func validateDraft() {
        let draft = settingsDraft
        guard let paths = state?.paths else {
            draftIssues = draft.validated()
            return
        }
        let validator = draftValidator ?? SettingsDraftValidator(paths: paths, fs: LocalFileSystem())
        draftValidator = validator
        Task { [weak self] in
            let found = await validator.issues(for: draft)
            if self?.settingsDraft == draft { self?.draftIssues = found }
        }
    }

    var settingsActions: SettingsActions {
        var actions = SettingsActions()
        actions.chooseMountRoot = { [weak self] in
            if let folder = self?.chooseFolder(prompt: "Mount here") { self?.settingsDraft.mountRoot = folder }
        }
        actions.setNFSFallback = { [weak self] on in
            guard let self else { return }
            if on {
                consentSource = .settings
                show(WindowID.consent)
            } else {
                settingsDraft.allowNFSFallback = false
            }
        }
        actions.chooseRclone = { [weak self] in
            if let url = self?.chooseFile(prompt: "Choose rclone") { self?.settingsDraft.rclonePathOverride = url }
        }
        actions.useAutomaticRclone = { [weak self] in self?.settingsDraft.rclonePathOverride = nil }
        actions.revealLogs = { [weak self] in
            guard let logs = self?.state?.paths.logsDir else { return }
            NSWorkspace.shared.activateFileViewerSelecting([logs])
        }
        actions.save = { [weak self] in
            guard let self else { return }
            let draft = settingsDraft, composition = composition
            close(SettingsView.windowID)
            Task { [weak self] in
                do { try await composition.saveSettings(draft) } catch {
                    self?.notify("FlashDrive couldn't save the settings. Try again.")
                }
            }
        }
        actions.cancel = { [weak self] in self?.close(SettingsView.windowID) }
        return actions
    }

    // MARK: - Consent

    func confirmConsent() {
        close(WindowID.consent)
        switch consentSource {
        case .checklist:
            Task {
                if let effect = await composition.confirmBuiltInNFS() { perform(effect) }
            }
        case .settings: settingsDraft.allowNFSFallback = true
        }
    }

    func cancelConsent() {
        close(WindowID.consent)
    }

    // MARK: - Clear cache (F16)

    /// *Clear cache*: clears the asked remote once; a second click or the window closing afterwards does nothing.
    func confirmClearCache() {
        guard let id = clearCache.confirm() else { return }
        close(WindowID.clearCache)
        let composition = composition
        Task {
            if let effect = await composition.confirmClearCache(id) { perform(effect) }
        }
    }

    /// *Cancel*, or the window closing: nothing is cleared.
    func cancelClearCache() {
        if clearCache.cancel() { close(WindowID.clearCache) }
    }

    // MARK: - Activity

    func openActivity(_ id: RemoteID) {
        activityRemote = id
        Task { await refreshActivity(id) }
        show(ActivityView.windowID)
    }

    private func refreshActivity(_ id: RemoteID) async {
        let model = await composition.activityModel(for: id)
        if activityRemote == id { activityModel = model }
    }

    func activityClosed() {
        activityRemote = nil
        activityModel = nil
    }

    // MARK: - Quit (F8): quitting never drops a pending upload silently

    private func askToQuit(files: Int, bytes: Int64) {
        guard windowOpener != nil else {
            // No way to ask: upload first, as the delegate does without a sheet.
            delegate?.uploadThenQuit()
            return
        }
        pendingQuit = (files, bytes)
        quitPhase(.asking)
        show(WindowID.quit)
    }

    private func quitPhase(_ phase: QuitSheetModel.Phase) {
        guard let pending = pendingQuit else { return }
        let names = (state?.remotes ?? []).filter { remote in
            guard let activity = state?.activity[remote.id] else { return false }
            return !activity.queue.isEmpty
        }.map(\.displayName)
        quitModel = QuitPresenter.model(pendingFiles: pending.files, pendingBytes: pending.bytes,
                                        remoteNames: names, phase: phase)
    }

    func quitUploadThenQuit() { delegate?.uploadThenQuit() }

    func quitAnyway() { delegate?.quitAnyway() }

    func quitCancelled() {
        guard pendingQuit != nil else { return }
        pendingQuit = nil
        quitModel = nil
        delegate?.cancelQuit()
        close(WindowID.quit)
    }

    // MARK: - AppKit helpers

    private func confirmQuarantineFix(_ url: URL) {
        closeMenuPanel()
        NSApplication.shared.activate()
        let alert = NSAlert()
        alert.messageText = "Remove the download flag from rclone?"
        alert.informativeText = "FlashDrive will run: \(StatusText.quarantineCommand(url))"
        alert.addButton(withTitle: "Run it")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await composition.runQuarantineFix(url) }
    }

    func notify(_ text: String) {
        closeMenuPanel()
        NSApplication.shared.activate()
        let alert = NSAlert()
        alert.messageText = text
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func chooseFolder(prompt: String) -> URL? {
        closeMenuPanel()
        NSApplication.shared.activate()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func chooseFile(prompt: String) -> URL? {
        closeMenuPanel()
        NSApplication.shared.activate()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// The menu bar item and the windows (01-architecture.md §6.1). In this file so `makeShell` can set `statusItem` and
/// `windowHost`.
extension AppEnvironment {
    /// Makes the menu bar item, its panel and the window host, and hands the opener over. `start` calls it once; the
    /// DEBUG shell self-test calls it without `start`, so nothing else runs. With no `sessionMode` given, the
    /// `StatusItemUsesSession` defaults key decides (off unless set, session review F1).
    func makeShell(autosaveName: String = StatusItemIdentity.autosaveName, sessionMode: StatusItemSessionMode? = nil,
                   windowPositionPrefix: String = WindowHost.positionPrefix) {
        guard statusItem == nil else { return }
        let stored = UserDefaults.standard.object(forKey: StatusItemSessionMode.defaultsKey) as? Bool
        let mode = sessionMode ?? StatusItemSessionMode(storedValue: stored)
        let panel = MenuPanelPresenter { [weak self] in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(MenuRoot(env: self))
        }
        let item = StatusItemController(presenter: panel, autosaveName: autosaveName, sessionMode: mode)
        item.update(state?.menu ?? MenuModel(icon: .idle))
        let host = WindowHost(specs: AppWindows.specs(env: self), positionPrefix: windowPositionPrefix)
        host.willPresent = { [weak self] in self?.closeMenuPanel() }
        statusItem = item
        windowHost = host
        windowCloser = { [weak self] id in self?.windowHost?.close(id) }
        windowOpener = { [weak self] id in self?.windowHost?.open(id) }
    }

    /// The menu bar panel closes before any of our windows, alerts or file choosers shows (§6.1).
    func closeMenuPanel() {
        statusItem?.closeForWindow()
    }

    /// What closing window `id` means (shell review F1). `WindowHost` runs it from `windowWillClose`; the views'
    /// `.onDisappear` may run it again, which changes nothing.
    func windowClosed(_ id: String) {
        switch WindowCloseEffect(window: id) {
        case .none: break
        case .cancelQuit: quitCancelled()
        case .cancelClearCache: cancelClearCache()
        case .endActivity: activityClosed()
        case .cancelSignInAgain: cancelSignInAgain()
        }
    }

    /// The running app was opened again: a double click in the Finder, Spotlight, Launchpad, or a second copy
    /// handing over (shell review F3, F6). The checklist while a setup step is open, otherwise the menu panel.
    func reopen() {
        let target = ReopenTarget(stepsOpen: state?.menu.showChecklist)
        Self.logger.notice("app reopened: showing the \(target == .checklist ? "checklist" : "menu panel", privacy: .public)")
        switch target {
        case .checklist: perform(.showChecklist)
        case .menuPanel: statusItem?.handle(.reopenRequested)
        }
    }
}

/// Where this process keeps its files and secrets. Release builds always use the real home and the login Keychain.
/// A DEBUG build started with `FLASHDRIVE_HOME=<folder>` uses that folder as its home and a file secret store inside
/// it, so a test launch never touches the owner's Keychain, application-support folder or mount folder (§9 S9b).
struct LaunchConfiguration: Sendable {
    #if DEBUG
    static let homeVariable = "FLASHDRIVE_HOME"
    /// Logged at launch by a DEBUG build with an isolated home; a release build has no such text.
    static let isolationNotice = "DEBUG build with an isolated home (FLASHDRIVE_HOME or a helper HOME):"
    #endif

    var home: URL
    var isolated: Bool
    var arguments: [String]

    static func current() -> LaunchConfiguration {
        resolve(environment: ProcessInfo.processInfo.environment, arguments: CommandLine.arguments)
    }

    /// In helper mode rclone starts us with the child environment (§4.1): `HOME` is the composition's home and
    /// `FLASHDRIVE_HOME` is not passed on, so a DEBUG helper also treats a `HOME` other than the user's as isolated.
    static func resolve(environment: [String: String], arguments: [String], helperMode: Bool = false) -> LaunchConfiguration {
        let real = URL(fileURLWithPath: NSHomeDirectoryForUser(NSUserName()) ?? NSHomeDirectory(), isDirectory: true)
        #if DEBUG
        if let custom = environment[homeVariable], !custom.isEmpty {
            return LaunchConfiguration(home: URL(fileURLWithPath: custom, isDirectory: true), isolated: true,
                                       arguments: arguments)
        }
        if helperMode, let home = environment["HOME"], !home.isEmpty,
           URL(fileURLWithPath: home).standardizedFileURL.path != real.standardizedFileURL.path {
            return LaunchConfiguration(home: URL(fileURLWithPath: home, isDirectory: true), isolated: true,
                                       arguments: arguments)
        }
        #endif
        return LaunchConfiguration(home: real, isolated: false, arguments: arguments)
    }

    var secrets: any SecretStoring {
        isolated ? FileSecretStore.standard(home: home) : KeychainSecretStore()
    }

    func basics() -> CompositionBasics {
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        return CompositionBasics(home: home, runner: SystemProcessRunner(), fs: LocalFileSystem(), clock: SystemClock(),
                                 secrets: secrets, helperExecutable: executable)
    }
}
