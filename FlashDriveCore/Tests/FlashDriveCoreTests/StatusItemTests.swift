import Testing
@testable import FlashDriveCore

/// The menu bar item (01-architecture.md §6.1): an AppKit status item with its own panel, so a menu bar manager can
/// identify it and open it (research 11). Everything that can be decided without AppKit is decided here.
struct StatusItemAppearanceTests {
    typealias Fx = PresenterFixtures

    static func uploads(_ count: Int) -> RemoteActivity {
        let queue = (1...count).map { QueueItem(name: "f\($0)", id: $0, size: 1, expiry: 5, tries: 0, delay: 0, uploading: false) }
        return RemoteActivity(queue: queue, uploadsQueued: count)
    }

    @Test func theIdentityNeverChanges() {
        #expect(StatusItemIdentity.autosaveName == "FlashDrive.StatusItem")
        #expect(StatusItemIdentity.accessibilityIdentifier == "com.example.flashdrive.status-item")
        #expect(StatusItemIdentity.accessibilityTitle == "FlashDrive")
    }

    @Test func eachStateShowsTheIconAndBadgeOfTheMenuBarLabel() {
        for icon in [MenuIcon.idle, .ready, .busy, .attention] {
            let model = MenuModel(icon: icon)
            let look = StatusItemAppearance(model)
            #expect(look.symbolName == StatusText.symbolName(for: icon))
            #expect(look.badge == StatusText.badge(for: model))
        }
        #expect(StatusItemAppearance(MenuModel(icon: .idle)).symbolName == "externaldrive")
        #expect(StatusItemAppearance(MenuModel(icon: .ready)).symbolName == "externaldrive.fill")
        #expect(StatusItemAppearance(MenuModel(icon: .attention)).symbolName == "exclamationmark.triangle")
        let busy = StatusItemAppearance(Fx.model(.mounted(.healthy), activity: Self.uploads(3)))
        #expect(busy.symbolName == "arrow.up.circle")
        #expect(busy.badge == "3")
        #expect(StatusItemAppearance(Fx.model(.mounted(.healthy))).badge == nil)
    }

    @Test func theStateGoesInTheAccessibilityValueAndHelpNeverTheTitle() {
        #expect(StatusItemAppearance(MenuModel(icon: .idle)).accessibilityValue == "No drive mounted")
        #expect(StatusItemAppearance(MenuModel(icon: .ready)).accessibilityValue == "Ready")
        #expect(StatusItemAppearance(MenuModel(icon: .busy)).accessibilityValue == "Uploading")
        #expect(StatusItemAppearance(Fx.model(.mounted(.healthy), activity: Self.uploads(1))).accessibilityValue
            == "Uploading 1 file")
        #expect(StatusItemAppearance(Fx.model(.mounted(.healthy), activity: Self.uploads(3))).accessibilityValue
            == "Uploading 3 files")
        #expect(StatusItemAppearance(MenuModel(icon: .attention)).accessibilityValue == "Needs attention")
        #expect(StatusItemAppearance(MenuModel(icon: .ready)).help == "FlashDrive: Ready")
        #expect(StatusItemAppearance(Fx.model(.mounted(.healthy), activity: Self.uploads(3))).help
            == "FlashDrive: Uploading 3 files")
    }
}

struct MenuPanelPlacementTests {
    /// This Mac's built-in screen: 1728 x 1117 with a 33 pt menu bar, and a second screen to its right.
    static let laptop = MenuPanelScreen(frame: ScreenRect(x: 0, y: 0, width: 1728, height: 1117),
                                        visibleFrame: ScreenRect(x: 0, y: 0, width: 1728, height: 1084))
    static let right = MenuPanelScreen(frame: ScreenRect(x: 1728, y: 0, width: 1920, height: 1080),
                                       visibleFrame: ScreenRect(x: 1728, y: 0, width: 1920, height: 1050))
    static let screens = [laptop, right]
    static let panel = ScreenSize(width: 360, height: 200)
    static let mouse = ScreenPoint(x: 600, y: 1100)

    static func place(item: ScreenRect?, panel: ScreenSize = panel, mouse: ScreenPoint = mouse,
                      screens: [MenuPanelScreen] = screens) -> MenuPanelPlacement {
        MenuPanelPlacement.place(panel: panel, itemFrame: item, mouse: mouse, screens: screens)
    }

    /// The pointer on the item, as it is when the user clicks the item in the menu bar.
    static let onItem = ScreenPoint(x: 990, y: 1100)

    @Test func thePanelHangsCentredUnderTheItem() {
        let placed = Self.place(item: ScreenRect(x: 974, y: 1084, width: 37, height: 33), mouse: Self.onItem)
        #expect(placed.anchor == .statusItem)
        #expect(placed.screenIndex == 0)
        #expect(placed.origin == ScreenPoint(x: 812.5, y: 880))
    }

    @Test func itStaysInsideTheScreenAtTheRightAndLeftEdges() {
        let atRight = Self.place(item: ScreenRect(x: 1700, y: 1084, width: 28, height: 33),
                                 mouse: ScreenPoint(x: 1710, y: 1100))
        #expect(atRight.origin == ScreenPoint(x: 1364, y: 880))
        let atLeft = Self.place(item: ScreenRect(x: 10, y: 1084, width: 36, height: 33), mouse: ScreenPoint(x: 20, y: 1100))
        #expect(atLeft.origin == ScreenPoint(x: 4, y: 880))
    }

    @Test func anItemOnTheSecondScreenPlacesThePanelThere() {
        let placed = Self.place(item: ScreenRect(x: 3500, y: 1050, width: 30, height: 30),
                                mouse: ScreenPoint(x: 3510, y: 1065))
        #expect(placed.anchor == .statusItem)
        #expect(placed.screenIndex == 1)
        #expect(placed.origin == ScreenPoint(x: 3284, y: 846))
    }

    @Test func aRealLookingFrameAwayFromThePointerIsNotTrusted() {
        // Review F4: macOS 27 reported several items at x≈974 that were not visibly there. The item frame anchors the
        // panel only while the pointer is over the item (within 20 pt to the side, in the menu bar band).
        let item = ScreenRect(x: 974, y: 1084, width: 37, height: 33)
        let farAway = Self.place(item: item, mouse: ScreenPoint(x: 600, y: 1100))
        #expect(farAway.anchor == .mouse)
        #expect(farAway.origin == ScreenPoint(x: 420, y: 884))
        #expect(Self.place(item: item, mouse: ScreenPoint(x: 954, y: 1100)).anchor == .statusItem)   // 20 pt left
        #expect(Self.place(item: item, mouse: ScreenPoint(x: 1031, y: 1100)).anchor == .statusItem)  // 20 pt right
        #expect(Self.place(item: item, mouse: ScreenPoint(x: 953, y: 1100)).anchor == .mouse)
        #expect(Self.place(item: item, mouse: ScreenPoint(x: 1032, y: 1100)).anchor == .mouse)
        // Below the menu bar (a menu bar manager's own bar, a hotkey, its command bar): the pointer, not the item.
        #expect(Self.place(item: item, mouse: ScreenPoint(x: 990, y: 1070)).anchor == .mouse)
        #expect(Self.place(item: item, mouse: ScreenPoint(x: 990, y: 600)).anchor == .mouse)
    }

    @Test func aPointerJustBelowTheMenuBarKeepsThePanelClearOfAManagersBar() {
        // Review F6: the pointer in the top 40 pt of the usable area (where a manager's bar hangs) puts the panel's top
        // 32 pt below the pointer instead of 8 pt.
        let inBar = Self.place(item: nil, mouse: ScreenPoint(x: 600, y: 1070))
        #expect(inBar.anchor == .mouse)
        #expect(inBar.origin == ScreenPoint(x: 420, y: 838))
        let atEdgeOfBand = Self.place(item: nil, mouse: ScreenPoint(x: 600, y: 1045))
        #expect(atEdgeOfBand.origin == ScreenPoint(x: 420, y: 813))
        let lower = Self.place(item: nil, mouse: ScreenPoint(x: 600, y: 1043))
        #expect(lower.origin == ScreenPoint(x: 420, y: 835))
        // In the real menu bar the top stays at the top of the usable area.
        #expect(Self.place(item: nil, mouse: ScreenPoint(x: 600, y: 1100)).origin == ScreenPoint(x: 420, y: 884))
    }

    @Test func anUnusableItemFrameFallsBackToTheMouse() {
        let unusable: [ScreenRect?] = [
            nil,
            ScreenRect(x: 974, y: 1084, width: 0, height: 33),
            ScreenRect(x: 0, y: -33, width: 37, height: 33),       // the stub at the origin seen by the probe
            ScreenRect(x: 9000, y: 9000, width: 37, height: 33),   // on no screen
        ]
        for frame in unusable {
            #expect(!MenuPanelPlacement.isUsable(frame, screens: Self.screens))
            let placed = Self.place(item: frame)
            #expect(placed.anchor == .mouse)
            #expect(placed.screenIndex == 0)
            // Under the pointer, but never above the top of the screen's usable area.
            #expect(placed.origin == ScreenPoint(x: 420, y: 884))
        }
        #expect(MenuPanelPlacement.isUsable(ScreenRect(x: 974, y: 1084, width: 37, height: 33), screens: Self.screens))
    }

    @Test func theMouseFallbackUsesTheScreenUnderThePointer() {
        let placed = Self.place(item: nil, mouse: ScreenPoint(x: 2500, y: 600))
        #expect(placed.anchor == .mouse)
        #expect(placed.screenIndex == 1)
        #expect(placed.origin == ScreenPoint(x: 2320, y: 392))
    }

    @Test func aPointerOffEveryScreenUsesTheFirstScreen() {
        let placed = Self.place(item: nil, mouse: ScreenPoint(x: -50, y: -50))
        #expect(placed.screenIndex == 0)
        #expect(placed.origin == ScreenPoint(x: 4, y: 4))
    }

    @Test func aPanelTallerThanTheScreenKeepsItsTopVisible() {
        let placed = Self.place(item: ScreenRect(x: 974, y: 1084, width: 37, height: 33),
                                panel: ScreenSize(width: 360, height: 1500), mouse: Self.onItem)
        #expect(placed.origin == ScreenPoint(x: 812.5, y: -416))
    }

    @Test func withNoScreensAtAllItStillGivesAnOrigin() {
        let placed = Self.place(item: ScreenRect(x: 974, y: 1084, width: 37, height: 33), screens: [])
        #expect(placed.anchor == .mouse)
        #expect(placed.screenIndex == nil)
        #expect(placed.origin == ScreenPoint(x: 420, y: 892))
    }
}

struct MenuPanelLogicTests {
    @Test func aClickOpensThePanelAndASecondClickClosesIt() {
        var logic = MenuPanelLogic()
        #expect(logic.handle(.itemClicked, now: 10) == [.show(.targetAction)])
        #expect(logic.isOpen)
        #expect(logic.handle(.itemClicked, now: 12) == [.hide(.itemClickedAgain)])
        #expect(!logic.isOpen)
        #expect(logic.handle(.itemClicked, now: 14) == [.show(.targetAction)])
    }

    @Test func aSessionOpensThePanelAndTheClickThatStartedItIsIgnored() {
        var logic = MenuPanelLogic()
        #expect(logic.handle(.sessionBegan, now: 10) == [.show(.session)])
        #expect(logic.handle(.itemClicked, now: 10.2) == [])
        #expect(logic.isOpen)
        #expect(logic.sessionActive)
    }

    @Test func aSessionThatBeginsAfterTheClickDrivesThePanelAlreadyOpen() {
        var logic = MenuPanelLogic()
        #expect(logic.handle(.itemClicked, now: 10) == [.show(.targetAction)])
        #expect(logic.handle(.sessionBegan, now: 10.05) == [])
        #expect(logic.handle(.sessionEnded, now: 12) == [.hide(.sessionEnded)])
        #expect(!logic.isOpen)
        #expect(!logic.sessionActive)
    }

    @Test func closingThePanelEndsTheSession() {
        var logic = MenuPanelLogic()
        _ = logic.handle(.sessionBegan, now: 10)
        #expect(logic.handle(.escapePressed, now: 11) == [.hide(.escape), .endSession])
        #expect(!logic.sessionActive)
        // The system's own end of that session afterwards changes nothing.
        #expect(logic.handle(.sessionEnded, now: 11.01) == [])
    }

    @Test func aSecondClickDuringASessionClosesThePanelAndEndsTheSession() {
        var logic = MenuPanelLogic()
        _ = logic.handle(.sessionBegan, now: 10)
        #expect(logic.handle(.itemClicked, now: 11) == [.hide(.itemClickedAgain), .endSession])
    }

    @Test func theClickOnTheItemThatClosedThePanelDoesNotReopenIt() {
        // The click lands on the item, which another process draws, so the outside-click monitor sees it first.
        var logic = MenuPanelLogic()
        _ = logic.handle(.itemClicked, now: 10)
        #expect(logic.handle(.clickedOutside, now: 11) == [.hide(.clickedOutside)])
        #expect(logic.handle(.itemClicked, now: 11.1) == [])
        #expect(!logic.isOpen)
        #expect(logic.handle(.itemClicked, now: 12) == [.show(.targetAction)])
    }

    @Test func theSameHoldsWhenTheSystemEndedTheSessionFirst() {
        var logic = MenuPanelLogic()
        _ = logic.handle(.sessionBegan, now: 10)
        #expect(logic.handle(.sessionEnded, now: 11.5) == [.hide(.sessionEnded)])
        #expect(logic.handle(.itemClicked, now: 11.6) == [])
    }

    @Test func anOutsideClickRightAfterOpeningIsIgnored() {
        // A menu bar manager reveals the item and replays the click; its own events must not close the panel at once.
        var logic = MenuPanelLogic()
        _ = logic.handle(.itemClicked, now: 10)
        #expect(logic.handle(.clickedOutside, now: 10.1) == [])
        #expect(logic.isOpen)
        #expect(logic.handle(.clickedOutside, now: 10.5) == [.hide(.clickedOutside)])
    }

    @Test func escapeAnOutsideClickAndOurOwnWindowsCloseThePanel() {
        let closers: [(MenuPanelEvent, MenuPanelCloseReason)] = [
            (.escapePressed, .escape), (.clickedOutside, .clickedOutside), (.presentingWindow, .presentingWindow),
        ]
        for (event, reason) in closers {
            var logic = MenuPanelLogic()
            _ = logic.handle(.itemClicked, now: 10)
            #expect(logic.handle(event, now: 11) == [.hide(reason)])
            #expect(!logic.isOpen)
        }
    }

    @Test func aSessionThatEndsRightAfterItBeganLeavesThePanelOpen() {
        // Review F2: the system may end the session within milliseconds (a manager re-hiding the item, its own
        // outside-click monitor). The panel stays; Escape, a click outside or on the item still close it later.
        var logic = MenuPanelLogic()
        #expect(logic.handle(.sessionBegan, now: 10) == [.show(.session)])
        #expect(logic.handle(.sessionEnded, now: 10.1) == [])
        #expect(logic.isOpen)
        #expect(!logic.sessionActive)
        #expect(logic.handle(.escapePressed, now: 12) == [.hide(.escape)])
    }

    @Test func aSessionThatEndsRightAfterTheClickOpenedThePanelLeavesItOpen() {
        var logic = MenuPanelLogic()
        #expect(logic.handle(.itemClicked, now: 10) == [.show(.targetAction)])
        #expect(logic.handle(.sessionBegan, now: 10.02) == [])
        #expect(logic.handle(.sessionEnded, now: 10.1) == [])
        #expect(logic.isOpen)
        // Not a close by click: a click on the item right afterwards closes the panel as usual.
        #expect(logic.handle(.itemClicked, now: 10.7) == [.hide(.itemClickedAgain)])
    }

    @Test func theSessionStartsAreKeptForTheLog() {
        var logic = MenuPanelLogic()
        #expect(logic.sessionBeganAt == nil)
        _ = logic.handle(.sessionBegan, now: 10)
        #expect(logic.sessionBeganAt == 10)
    }

    @Test func aSessionBeginningRightAfterAClickClosedThePanelIsEndedAndThePanelStaysShut() {
        // Review F3: the click on the item (drawn by another process) closes the panel through the outside-click
        // monitor; if the system then begins a session from that same click, it must not reopen the panel.
        var logic = MenuPanelLogic()
        _ = logic.handle(.itemClicked, now: 10)
        #expect(logic.handle(.clickedOutside, now: 11) == [.hide(.clickedOutside)])
        #expect(logic.handle(.sessionBegan, now: 11.05) == [.endSession])
        #expect(!logic.isOpen)
        #expect(!logic.sessionActive)
        #expect(logic.handle(.sessionEnded, now: 11.06) == [])
        // Later, a session opens it as usual.
        #expect(logic.handle(.sessionBegan, now: 12) == [.show(.session)])
    }

    @Test func reopeningTheAppOpensThePanelButNeverClosesIt() {
        // Shell review F3: a double click on the app in the Finder, Spotlight or Launchpad, or a second copy handing
        // over (F6), opens the panel when no setup step is open.
        var logic = MenuPanelLogic()
        #expect(logic.handle(.reopenRequested, now: 10) == [.show(.reopen)])
        #expect(logic.handle(.reopenRequested, now: 11) == [])
        #expect(logic.isOpen)
        #expect(MenuPanelOpenPath.reopen.rawValue == "app reopened")
    }

    @Test func eventsWhileClosedDoNothing() {
        var logic = MenuPanelLogic()
        for event in [MenuPanelEvent.escapePressed, .clickedOutside, .presentingWindow, .sessionEnded] {
            #expect(logic.handle(event, now: 10) == [])
        }
        #expect(!logic.isOpen)
    }
}

struct SelfTestHomeTests {
    static let roots = ["/private/tmp", "/private/var/folders"]

    @Test func aFolderInsideATemporaryLocationIsScratch() {
        #expect(SelfTestHome.isScratch("/private/tmp/flashdrive-self-test/home", roots: Self.roots))
        #expect(SelfTestHome.isScratch("/private/var/folders/ab/xyz/T/home", roots: Self.roots))
    }

    @Test func anythingElseIsRefused() {
        for path in ["", "/private/tmp", "/private/tmp/", "/private/tmpfoo/home", "/private/tmp/../Users/someone",
                     "private/tmp/home", "/Users/someone/FlashDrive-trial", "/Applications/home"] {
            #expect(!SelfTestHome.isScratch(path, roots: Self.roots), "\(path)")
        }
    }

    @Test func theRootsAreTheSystemTemporaryFolders() {
        let roots = SelfTestHome.roots(temporaryDirectory: "/private/var/folders/ab/cd/T/")
        #expect(roots == ["/private/tmp", "/private/var/folders", "/private/var/folders/ab/cd/T"])
    }
}
