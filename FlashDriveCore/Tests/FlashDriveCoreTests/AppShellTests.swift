import Testing
@testable import FlashDriveCore

/// The app shell's pure decisions after the status-item rebuild (01-architecture.md §6.1, §6.3): the session switch,
/// what closing each window means, where a window reopens, which main-menu commands must exist, and what reopening
/// the app shows.
struct StatusItemSessionModeTests {
    @Test func theSessionIsOffUnlessTheDefaultsKeySaysOn() {
        // Session review F1: a plain target-and-action item by default; `defaults write … StatusItemUsesSession -bool
        // true` turns the macOS 27 session delegate on without a rebuild.
        #expect(StatusItemSessionMode.defaultsKey == "StatusItemUsesSession")
        #expect(StatusItemSessionMode(storedValue: nil) == .plain)
        #expect(StatusItemSessionMode(storedValue: false) == .plain)
        #expect(StatusItemSessionMode(storedValue: true) == .session)
        #expect(!StatusItemSessionMode.plain.usesSession)
        #expect(StatusItemSessionMode.session.usesSession)
    }
}

struct WindowCloseTests {
    @Test func theWindowIDsAreTheOnesTheScenesUsed() {
        #expect(AppWindowID.all == ["checklist", "add-storage", "settings", "activity", "nfs-consent", "quit",
                                    "clear-cache", "sign-in-again"])
        #expect(Set(AppWindowID.all).count == AppWindowID.all.count)
    }

    @Test func closingTheFourQuestionWindowsIsTheirCancel() {
        // Shell review F1: the window host runs these from `windowWillClose`, not only from SwiftUI's `.onDisappear`.
        #expect(WindowCloseEffect(window: AppWindowID.quit) == .cancelQuit)
        #expect(WindowCloseEffect(window: AppWindowID.clearCache) == .cancelClearCache)
        #expect(WindowCloseEffect(window: AppWindowID.activity) == .endActivity)
        #expect(WindowCloseEffect(window: AppWindowID.signInAgain) == .cancelSignInAgain)
    }

    @Test func closingTheOtherWindowsDoesNothingMore() {
        for id in [AppWindowID.checklist, AppWindowID.addStorage, AppWindowID.settings, AppWindowID.consent, "other"] {
            #expect(WindowCloseEffect(window: id) == .none)
        }
    }
}

struct WindowPositionTests {
    static let laptop = MenuPanelScreen(frame: ScreenRect(x: 0, y: 0, width: 1728, height: 1117),
                                        visibleFrame: ScreenRect(x: 0, y: 0, width: 1728, height: 1084))
    static let above = MenuPanelScreen(frame: ScreenRect(x: 805, y: 1117, width: 2560, height: 1440),
                                       visibleFrame: ScreenRect(x: 805, y: 1117, width: 2560, height: 1410))
    static let size = ScreenSize(width: 480, height: 335)

    @Test func aSavedTopLeftIsWrittenAndReadBack() {
        let text = WindowPosition.encode(ScreenPoint(x: 120.5, y: 900))
        #expect(WindowPosition.decode(text) == ScreenPoint(x: 120.5, y: 900))
        #expect(WindowPosition.decode("") == nil)
        #expect(WindowPosition.decode("12") == nil)
        #expect(WindowPosition.decode("a,b") == nil)
    }

    @Test func aWindowReopensWhereItWasWhileThatPlaceIsOnAScreen() {
        // Shell review F5: SwiftUI's scenes remembered where each window was; the window host does it itself.
        let screens = [Self.laptop, Self.above]
        #expect(WindowPosition.restoredTopLeft(saved: ScreenPoint(x: 100, y: 900), size: Self.size, screens: screens)
            == ScreenPoint(x: 100, y: 900))
        #expect(WindowPosition.restoredTopLeft(saved: ScreenPoint(x: 1000, y: 2000), size: Self.size, screens: screens)
            == ScreenPoint(x: 1000, y: 2000))
    }

    @Test func aPlaceNoLongerOnAnyScreenIsForgotten() {
        let screens = [Self.laptop]
        #expect(WindowPosition.restoredTopLeft(saved: nil, size: Self.size, screens: screens) == nil)
        // The screen above was unplugged.
        #expect(WindowPosition.restoredTopLeft(saved: ScreenPoint(x: 1000, y: 2000), size: Self.size,
                                               screens: screens) == nil)
        // The title bar would sit under the menu bar.
        #expect(WindowPosition.restoredTopLeft(saved: ScreenPoint(x: 100, y: 1110), size: Self.size,
                                               screens: screens) == nil)
        // Its left part (where the title bar can be grabbed) is off the screen's left edge.
        #expect(WindowPosition.restoredTopLeft(saved: ScreenPoint(x: -100, y: 900), size: Self.size,
                                               screens: screens) == nil)
        #expect(WindowPosition.restoredTopLeft(saved: ScreenPoint(x: 100, y: 900), size: Self.size, screens: []) == nil)
    }
}

struct MainMenuCheckTests {
    static func entry(_ title: String, _ action: String, _ key: String) -> MainMenuEntry {
        MainMenuEntry(title: title, action: action, key: key)
    }

    static let complete = [
        entry("Close", "performClose:", "w"), entry("Undo", "undo:", "z"), entry("Redo", "redo:", "Z"),
        entry("Cut", "cut:", "x"), entry("Copy", "copy:", "c"), entry("Paste", "paste:", "v"),
        entry("Select All", "selectAll:", "a"),
    ]

    @Test func closeAndTheEditCommandsAreRequired() {
        // Shell review F2 and design §6.3 (M-15): ⌘W, ⌘Z, ⇧⌘Z, ⌘X, ⌘C, ⌘V and ⌘A must reach our windows.
        #expect(MainMenuCheck.required.map(\.action)
            == ["performClose:", "undo:", "redo:", "cut:", "copy:", "paste:", "selectAll:"])
        #expect(MainMenuCheck.required.map(\.key) == ["w", "z", "z", "x", "c", "v", "a"])
        #expect(MainMenuCheck.required.filter(\.shift).map(\.action) == ["redo:"])
        #expect(MainMenuCheck.missing(in: []).count == 7)
    }

    @Test func aCompleteMenuMissesNothing() {
        #expect(MainMenuCheck.missing(in: Self.complete).isEmpty)
        // Extra items and other menus don't matter.
        #expect(MainMenuCheck.missing(in: Self.complete + [Self.entry("Hide FlashDrive", "hide:", "h")]).isEmpty)
    }

    @Test func aCommandWithoutItsKeyIsMissing() {
        var menu = Self.complete
        menu[0] = Self.entry("Close", "performClose:", "")
        #expect(MainMenuCheck.missing(in: menu).map(\.action) == ["performClose:"])
        menu = Self.complete.filter { $0.action != "paste:" }
        #expect(MainMenuCheck.missing(in: menu).map(\.action) == ["paste:"])
    }

    @Test func theLogLineListsEveryItemWithItsKey() {
        let line = MainMenuCheck.describe([Self.entry("Paste", "paste:", "v"), Self.entry("About", "orderFront:", "")])
        #expect(line == "Paste ⌘v paste: | About (no key) orderFront:")
        #expect(MainMenuCheck.describe([]) == "(no main menu)")
    }
}

struct ReopenTargetTests {
    @Test func reopeningShowsTheChecklistWhileAStepIsOpenAndOtherwiseThePanel() {
        // Shell review F3: never an empty Settings window.
        #expect(ReopenTarget(stepsOpen: true) == .checklist)
        #expect(ReopenTarget(stepsOpen: false) == .menuPanel)
        #expect(ReopenTarget(stepsOpen: nil) == .menuPanel)   // still starting: the panel
    }
}
