// The app shell's pure decisions around the status item (01-architecture.md §6.1, §6.3): whether the macOS 27
// session delegate is used, what closing each window means, where a window reopens, which main-menu commands must
// exist, and what reopening the app shows. The app target only carries them out.

/// Whether the status item takes part in macOS 27's expanded interface sessions. Off unless the owner turns it on:
/// a plain target-and-action item is the long-established path for an app built with the macOS 26 SDK, and the
/// owner's failing item was one with a session delegate and no action (session review F1).
public enum StatusItemSessionMode: String, Equatable, Sendable {
    /// Target and action only; no session delegate.
    case plain
    /// Target and action, plus the session delegate.
    case session

    /// The `UserDefaults` key in the app's own domain: `defaults write com.example.flashdrive StatusItemUsesSession
    /// -bool true` turns the session on at the next launch.
    public static let defaultsKey = "StatusItemUsesSession"

    public init(storedValue: Bool?) {
        self = storedValue == true ? .session : .plain
    }

    public var usesSession: Bool { self == .session }

    /// For the launch log line.
    public var logDescription: String {
        switch self {
        case .plain: "plain target/action (default; \(Self.defaultsKey) not set)"
        case .session: "target/action plus the expanded interface session delegate (\(Self.defaultsKey)=true)"
        }
    }
}

// MARK: - Windows

/// The IDs of the app's windows, the same ones the SwiftUI scenes used.
public enum AppWindowID {
    public static let checklist = "checklist"
    public static let addStorage = "add-storage"
    public static let settings = "settings"
    public static let activity = "activity"
    public static let consent = "nfs-consent"
    public static let quit = "quit"
    public static let clearCache = "clear-cache"
    public static let signInAgain = "sign-in-again"

    public static let all = [checklist, addStorage, settings, activity, consent, quit, clearCache, signInAgain]
}

/// What closing a window means beyond hiding it. The window host runs it from `windowWillClose`, so the question
/// windows are answered "Cancel" even if SwiftUI's `.onDisappear` never fires for a view in a plain `NSWindow`
/// (shell review F1). Each effect is safe to run twice.
public enum WindowCloseEffect: Equatable, Sendable {
    case none
    case cancelQuit
    case cancelClearCache
    case endActivity
    case cancelSignInAgain

    public init(window: String) {
        switch window {
        case AppWindowID.quit: self = .cancelQuit
        case AppWindowID.clearCache: self = .cancelClearCache
        case AppWindowID.activity: self = .endActivity
        case AppWindowID.signInAgain: self = .cancelSignInAgain
        default: self = .none
        }
    }
}

/// Where a window reopens: where it was last closed, while that place is still on a screen (shell review F5).
/// Positions are the window's top-left corner in screen points, AppKit's way round (y grows upwards).
public enum WindowPosition {
    /// The part of the title bar that must stay reachable: this far right of the left edge, this far down.
    static let grabWidth = 120.0
    static let titleBarHeight = 28.0

    public static func encode(_ topLeft: ScreenPoint) -> String {
        "\(topLeft.x),\(topLeft.y)"
    }

    public static func decode(_ text: String) -> ScreenPoint? {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2, let x = Double(parts[0]), let y = Double(parts[1]) else { return nil }
        return ScreenPoint(x: x, y: y)
    }

    /// The saved top-left when the left part of the title bar lies inside one screen's visible area (below the
    /// menu bar, off the Dock); nil otherwise, and the window is centred instead.
    public static func restoredTopLeft(saved: ScreenPoint?, size: ScreenSize,
                                       screens: [MenuPanelScreen]) -> ScreenPoint? {
        guard let saved else { return nil }
        let grabRight = saved.x + min(size.width, grabWidth)
        let onScreen = screens.contains { screen in
            let visible = screen.visibleFrame
            return saved.x >= visible.minX && grabRight <= visible.maxX
                && saved.y <= visible.maxY && saved.y - titleBarHeight >= visible.minY
        }
        return onScreen ? saved : nil
    }
}

// MARK: - Main menu

/// One item of the main menu as the launch log sees it.
public struct MainMenuEntry: Equatable, Sendable {
    public var title: String
    /// The action's selector name, e.g. `paste:`.
    public var action: String
    /// The key equivalent as `NSMenuItem` holds it ("" for none; an upper-case letter implies Shift).
    public var key: String

    public init(title: String, action: String, key: String) {
        self.title = title
        self.action = action
        self.key = key
    }
}

/// A command the main menu must carry so its shortcut reaches our windows (design §6.3, M-15).
public struct MainMenuRequirement: Equatable, Sendable {
    public var title: String
    public var action: String
    /// Lower case; `shift` says whether Shift is part of the shortcut.
    public var key: String
    public var shift: Bool
}

/// Which of the needed commands a main menu lacks. With no SwiftUI `MenuBarExtra` or `Window` scene left, nothing
/// guarantees SwiftUI still builds File › Close and the Edit menu (shell review F2); the app logs what is there and
/// installs the missing items in a menu nobody sees (the app has no Dock icon).
public enum MainMenuCheck {
    public static let required = [
        MainMenuRequirement(title: "Close", action: "performClose:", key: "w", shift: false),
        MainMenuRequirement(title: "Undo", action: "undo:", key: "z", shift: false),
        MainMenuRequirement(title: "Redo", action: "redo:", key: "z", shift: true),
        MainMenuRequirement(title: "Cut", action: "cut:", key: "x", shift: false),
        MainMenuRequirement(title: "Copy", action: "copy:", key: "c", shift: false),
        MainMenuRequirement(title: "Paste", action: "paste:", key: "v", shift: false),
        MainMenuRequirement(title: "Select All", action: "selectAll:", key: "a", shift: false),
    ]

    /// The requirements no entry meets: an entry meets one when it has the same action and a key equivalent of the
    /// same letter.
    public static func missing(in entries: [MainMenuEntry]) -> [MainMenuRequirement] {
        required.filter { need in
            !entries.contains { $0.action == need.action && $0.key.lowercased() == need.key }
        }
    }

    /// "Title ⌘key action" for each entry, joined with " | ", for one log line.
    public static func describe(_ entries: [MainMenuEntry]) -> String {
        guard !entries.isEmpty else { return "(no main menu)" }
        return entries.map { entry in
            let key = entry.key.isEmpty ? "(no key)" : "⌘" + entry.key
            return "\(entry.title) \(key) \(entry.action)"
        }.joined(separator: " | ")
    }
}

// MARK: - Reopen

/// What reopening the running app shows (a double click in the Finder, Spotlight, Launchpad, or a second copy
/// handing over): the setup checklist while a step is open, otherwise the menu panel. Never an empty Settings window
/// (shell review F3, F6).
public enum ReopenTarget: Equatable, Sendable {
    case checklist
    case menuPanel

    /// `stepsOpen` is nil while the app is still starting (no state yet).
    public init(stepsOpen: Bool?) {
        self = stepsOpen == true ? .checklist : .menuPanel
    }
}
