import AppKit
import FlashDriveCore
import os

/// Shows the menu content (01-architecture.md §6.2) for the status item. Today that is our own panel
/// (`MenuPanelPresenter`); a popover or a menu can be swapped in behind this protocol if the owner's probe shows only
/// one of those works inside a menu bar manager (research 11 §4).
@MainActor
protocol StatusItemPresenter: AnyObject {
    /// Closing events the presenter notices itself: Escape, a click outside.
    var onEvent: ((MenuPanelEvent) -> Void)? { get set }
    var isShown: Bool { get }
    /// The window that shows the content while it is shown (for the self-test and the logs).
    var shownWindow: NSWindow? { get }
    /// Shows the content for an item whose button sits at `itemFrame` (screen coordinates; nil or a stub frame
    /// when macOS doesn't give a usable one). Returns where it went.
    func show(itemFrame: NSRect?) -> MenuPanelPlacement
    func hide()
}

/// The menu bar item (§6.1): an AppKit `NSStatusItem` owned by the app, replacing SwiftUI's `MenuBarExtra`, so a menu
/// bar manager such as Bartender can identify it and open it (research 11 §2.6: a constant identity, the macOS 27
/// expanded interface session, and a placement that does not trust a stale frame).
///
/// - Identity never changes: `StatusItemIdentity`'s autosave name, accessibility identifier and title. The state goes
///   into the accessibility value and the tooltip.
/// - The button shows `StatusItemAppearance`: the same symbol and badge as the SwiftUI label it replaces.
/// - Opening and closing follow `MenuPanelLogic` (Core): the button's target and action, and on macOS 27 also the
///   expanded interface session when `StatusItemSessionMode` is `.session` (off by default: the `StatusItemUsesSession`
///   defaults key turns it on). Its commands are carried out on the presenter and the session.
@MainActor
final class StatusItemController: NSObject {
    let item: NSStatusItem
    let presenter: any StatusItemPresenter
    private let session = ExpandedInterfaceSessionBridge()
    private var logic = MenuPanelLogic()
    private(set) var appearance: StatusItemAppearance?
    /// Every event and command, for the self-test's log. The app logs them to the unified log as well, at notice
    /// level so `log show` finds them afterwards (02-acceptance asks the owner for them).
    var trace: ((String) -> Void)?
    private static let logger = Logger(subsystem: "com.example.flashdrive", category: "menubar")

    /// Whether the macOS 27 session delegate is installed (false in plain mode, before macOS 27, or if AppKit lacks
    /// the API).
    var sessionDelegateInstalled: Bool { session.installed }
    var isPanelOpen: Bool { logic.isOpen }
    let sessionMode: StatusItemSessionMode

    init(presenter: any StatusItemPresenter, autosaveName: String = StatusItemIdentity.autosaveName,
         sessionMode: StatusItemSessionMode = .plain) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.presenter = presenter
        self.sessionMode = sessionMode
        super.init()
        item.autosaveName = autosaveName
        if let button = item.button {
            button.target = self
            button.action = #selector(buttonClicked(_:))
            button.imagePosition = .imageLeading
            button.setAccessibilityIdentifier(StatusItemIdentity.accessibilityIdentifier)
            button.setAccessibilityTitle(StatusItemIdentity.accessibilityTitle)
        }
        presenter.onEvent = { [weak self] event in self?.handle(event) }
        session.onBegin = { [weak self] in self?.handle(.sessionBegan) }
        session.onEnd = { [weak self] in self?.handle(.sessionEnded) }
        if sessionMode.usesSession { session.install(on: item) }
        let ready = "status item ready: mode=\(sessionMode.logDescription) "
            + "session delegate installed=\(session.installed)"
        Self.logger.notice("\(ready, privacy: .public)")
        update(MenuModel(icon: .idle))
    }

    /// Shows the state of `model`; called on every new app state.
    func update(_ model: MenuModel) {
        let look = StatusItemAppearance(model)
        guard look != appearance, let button = item.button else { return }
        appearance = look
        // Named, so VoiceOver and a menu bar manager never meet an unnamed image (session review F7).
        let image = NSImage(systemSymbolName: look.symbolName,
                            accessibilityDescription: StatusItemIdentity.accessibilityTitle)
        image?.isTemplate = true
        button.image = image
        button.title = look.badge ?? ""
        // Set again after the title: the title is the badge, the accessibility title stays constant.
        button.setAccessibilityTitle(StatusItemIdentity.accessibilityTitle)
        button.setAccessibilityValue(look.accessibilityValue)
        button.toolTip = look.help
    }

    /// Closes the panel before one of our windows, alerts or file choosers shows.
    func closeForWindow() {
        handle(.presentingWindow)
    }

    /// Takes the item out of the menu bar (the self-test, at its end).
    func remove() {
        presenter.hide()
        NSStatusBar.system.removeStatusItem(item)
    }

    @objc private func buttonClicked(_ sender: Any?) {
        handle(.itemClicked)
    }

    func handle(_ event: MenuPanelEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        let began = logic.sessionBeganAt
        let commands = logic.handle(event, now: now)
        var line = "event=\(event) commands=\(commands.isEmpty ? "none" : commands.map { "\($0)" }.joined(separator: ","))"
        if event == .sessionEnded, let began {
            // How long the session lasted (session review F2): a few milliseconds means the system ended it at once.
            line += " session lasted \(Int(((now - began) * 1000).rounded())) ms"
        }
        Self.logger.notice("\(line, privacy: .public)")
        trace?(line)
        for command in commands {
            switch command {
            case .show(let path):
                let itemFrame = item.button?.window?.frame
                let placed = presenter.show(itemFrame: itemFrame)
                let opened = "panel opened path=\(path.rawValue) anchor=\(placed.anchor.rawValue) "
                    + "item=\(Self.describe(itemFrame)) panel=\(Self.describe(presenter.shownWindow?.frame)) "
                    + "screen=\(placed.screenIndex.map(String.init) ?? "none")"
                Self.logger.notice("\(opened, privacy: .public)")
                trace?(opened)
            case .hide(let reason):
                presenter.hide()
                Self.logger.notice("panel closed: \(reason.rawValue, privacy: .public)")
                trace?("panel closed: \(reason.rawValue)")
            case .endSession:
                // Logged before the call: `cancel()` ends the session synchronously, and its end arrives as a new event.
                Self.logger.notice("ending the expanded interface session: calling cancel() if there is one")
                trace?("calling session cancel()")
                let ended = session.endCurrentSession(of: item)
                let result = "session cancel() \(ended ? "called" : "not needed: no session")"
                Self.logger.notice("\(result, privacy: .public)")
                trace?(result)
            }
        }
    }

    static func describe(_ rect: NSRect?) -> String {
        guard let rect else { return "nil" }
        return "(x=\(Int(rect.minX)) y=\(Int(rect.minY)) w=\(Int(rect.width)) h=\(Int(rect.height)))"
    }
}

/// macOS 27's expanded interface session for a status item. No SDK on the build Mac declares it (Xcode 26.5), so it is
/// reached through the Objective-C runtime by its documented names, and every step is guarded: before macOS 27, or if
/// a selector is missing, nothing is installed and the button's target and action are the only way in.
///
/// Documented (macOS 27.0+): `NSStatusItem.expandedInterfaceDelegate` (weak), `expandedInterfaceSession`, the
/// delegate's `statusItem:didBeginExpandedInterfaceSession:` and `statusItemDidEndExpandedInterfaceSession:animated:`,
/// and `NSStatusItemExpandedInterfaceSession.cancel()`. The probe read the same names from the installed AppKit.
@MainActor
final class ExpandedInterfaceSessionBridge: NSObject {
    private static let setDelegate = NSSelectorFromString("setExpandedInterfaceDelegate:")
    private static let currentSession = NSSelectorFromString("expandedInterfaceSession")
    private static let cancel = NSSelectorFromString("cancel")

    var onBegin: (() -> Void)?
    var onEnd: (() -> Void)?
    private(set) var installed = false

    /// Becomes `item`'s delegate. The item holds its delegate weakly; the controller keeps this object.
    func install(on item: NSStatusItem) {
        guard #available(macOS 27, *) else { return }
        guard item.responds(to: Self.setDelegate), item.responds(to: Self.currentSession) else { return }
        item.perform(Self.setDelegate, with: self)
        installed = true
    }

    /// Ends the item's current session, if there is one. Returns whether `cancel()` was called.
    func endCurrentSession(of item: NSStatusItem) -> Bool {
        guard installed, item.responds(to: Self.currentSession),
              let session = item.perform(Self.currentSession)?.takeUnretainedValue() as? NSObject,
              session.responds(to: Self.cancel)
        else { return false }
        session.perform(Self.cancel)
        return true
    }

    @objc(statusItem:didBeginExpandedInterfaceSession:)
    func statusItem(_ statusItem: NSStatusItem, didBeginExpandedInterfaceSession session: NSObject) {
        onBegin?()
    }

    @objc(statusItemDidEndExpandedInterfaceSession:animated:)
    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        onEnd?()
    }
}
