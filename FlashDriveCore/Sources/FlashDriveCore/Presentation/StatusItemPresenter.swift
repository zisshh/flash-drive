// The menu bar item's pure decisions (01-architecture.md §6.1, research 11 §3.3-§4): what the AppKit status item
// shows, where its panel goes, and when the panel opens and closes. The app target only carries them out.

/// What a menu bar manager keys on. None of it ever changes, whatever the state (research 11 §2.2).
public enum StatusItemIdentity {
    /// The status item's `autosaveName`: macOS and menu bar managers remember the item's place under it.
    public static let autosaveName = "FlashDrive.StatusItem"
    /// The button's accessibility identifier.
    public static let accessibilityIdentifier = "com.example.flashdrive.status-item"
    /// The button's accessibility title. The state goes into the value and the help text instead.
    public static let accessibilityTitle = "FlashDrive"
}

/// What the status item's button shows for one menu model: the same symbol and badge as the SwiftUI label it
/// replaces (`StatusText.symbolName`, `StatusText.badge`), plus the state in words.
public struct StatusItemAppearance: Equatable, Sendable {
    public var symbolName: String
    /// Text beside the symbol (the upload count while busy); nil shows the symbol alone.
    public var badge: String?
    /// The state for VoiceOver and menu bar managers. The accessibility title stays `StatusItemIdentity`'s.
    public var accessibilityValue: String
    /// The tooltip.
    public var help: String

    public init(_ model: MenuModel) {
        symbolName = StatusText.symbolName(for: model.icon)
        badge = StatusText.badge(for: model)
        switch model.icon {
        case .idle:
            accessibilityValue = "No drive mounted"
        case .ready:
            accessibilityValue = "Ready"
        case .busy:
            let count = Int(badge ?? "") ?? 0
            accessibilityValue = count > 0 ? "Uploading \(count) \(count == 1 ? "file" : "files")" : "Uploading"
        case .attention:
            accessibilityValue = "Needs attention"
        }
        help = "\(StatusItemIdentity.accessibilityTitle): \(accessibilityValue)"
    }
}

// MARK: - Placement

/// Screen coordinates in points, AppKit's way round: the origin is the bottom-left of the primary screen and y grows
/// upwards. Plain values, so Core needs no AppKit.
public struct ScreenPoint: Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct ScreenSize: Equatable, Sendable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

public struct ScreenRect: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Double { x }
    public var maxX: Double { x + width }
    public var minY: Double { y }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }

    public func intersects(_ other: ScreenRect) -> Bool {
        minX < other.maxX && other.minX < maxX && minY < other.maxY && other.minY < maxY
    }

    /// The pointer's test: the left and bottom edges count, the right edge doesn't, the top edge does (the pointer
    /// sits on the top row of the menu bar).
    public func contains(_ point: ScreenPoint) -> Bool {
        point.x >= minX && point.x < maxX && point.y >= minY && point.y <= maxY
    }
}

/// One screen: its whole frame and the part not covered by the menu bar and the Dock.
public struct MenuPanelScreen: Equatable, Sendable {
    public var frame: ScreenRect
    public var visibleFrame: ScreenRect

    public init(frame: ScreenRect, visibleFrame: ScreenRect) {
        self.frame = frame
        self.visibleFrame = visibleFrame
    }
}

public enum MenuPanelAnchor: String, Sendable {
    /// Under the status item.
    case statusItem
    /// Under the pointer, because the item's frame could not be used.
    case mouse
}

/// Where the panel goes: centred under the status item, or under the pointer when the item's frame is unusable (on
/// macOS 27 it can be a stub at the origin, research 11 §2.6), and always inside one screen's visible area.
public struct MenuPanelPlacement: Equatable, Sendable {
    /// The panel's bottom-left corner.
    public var origin: ScreenPoint
    public var anchor: MenuPanelAnchor
    /// The index into the screens given, or nil when there were none.
    public var screenIndex: Int?

    /// The gap between the item and the panel's top edge.
    public static let itemGap = 4.0
    /// The gap between the pointer and the panel's top edge.
    public static let mouseGap = 8.0
    /// The panel keeps this far from a screen's left, right and bottom edges.
    public static let edgeMargin = 4.0
    /// How far to the side of the item the pointer may be for the item's frame to be trusted (session review F4).
    public static let pointerSlack = 20.0
    /// A pointer this close below the top of the usable area is in a menu bar manager's own bar (Bartender's,
    /// Ice's), which hangs just below the menu bar; the panel then keeps `managerBarGap` below the pointer instead
    /// of `mouseGap`, so it does not cover that bar (session review F6).
    public static let managerBarBand = 40.0
    public static let managerBarGap = 32.0

    public init(origin: ScreenPoint, anchor: MenuPanelAnchor, screenIndex: Int?) {
        self.origin = origin
        self.anchor = anchor
        self.screenIndex = screenIndex
    }

    /// An item frame can anchor the panel when it has a real size, is not the stub at the origin, and lies on a
    /// screen.
    public static func isUsable(_ frame: ScreenRect?, screens: [MenuPanelScreen]) -> Bool {
        guard let frame, frame.width > 1, frame.height > 1 else { return false }
        if frame.minX <= 1 && frame.minY <= 1 { return false }
        return screens.contains { $0.frame.intersects(frame) }
    }

    /// The screen an item frame is on: the one holding its centre, else the first it overlaps.
    static func screenIndex(of item: ScreenRect, screens: [MenuPanelScreen]) -> Int? {
        let centre = ScreenPoint(x: item.midX, y: item.midY)
        return screens.firstIndex { $0.frame.contains(centre) } ?? screens.firstIndex { $0.frame.intersects(item) }
    }

    /// True when the pointer is on the item: within `pointerSlack` to either side, and in the menu bar's band of
    /// the item's screen. macOS 27 reported real-looking frames for items that were not there (session review F4),
    /// so a frame away from the pointer is not trusted.
    public static func pointerIsOver(_ item: ScreenRect, mouse: ScreenPoint, screens: [MenuPanelScreen]) -> Bool {
        guard let index = screenIndex(of: item, screens: screens) else { return false }
        let screen = screens[index]
        let bandBottom = min(item.minY, screen.visibleFrame.maxY) - 2
        let bandTop = max(item.maxY, screen.frame.maxY) + 1
        return mouse.x >= item.minX - pointerSlack && mouse.x <= item.maxX + pointerSlack
            && mouse.y >= bandBottom && mouse.y <= bandTop
    }

    public static func place(panel: ScreenSize, itemFrame: ScreenRect?, mouse: ScreenPoint,
                             screens: [MenuPanelScreen]) -> MenuPanelPlacement {
        let anchor: MenuPanelAnchor
        let top: ScreenPoint
        let index: Int?
        if isUsable(itemFrame, screens: screens), let item = itemFrame,
           pointerIsOver(item, mouse: mouse, screens: screens) {
            anchor = .statusItem
            top = ScreenPoint(x: item.midX, y: item.minY - itemGap)
            index = screenIndex(of: item, screens: screens)
        } else {
            anchor = .mouse
            index = screens.firstIndex { $0.frame.contains(mouse) } ?? (screens.isEmpty ? nil : 0)
            var gap = mouseGap
            if let index {
                let usableTop = screens[index].visibleFrame.maxY
                if mouse.y > usableTop - managerBarBand && mouse.y <= usableTop { gap = managerBarGap }
            }
            top = ScreenPoint(x: mouse.x, y: mouse.y - gap)
        }
        var origin = ScreenPoint(x: top.x - panel.width / 2, y: top.y - panel.height)
        if let index {
            let visible = screens[index].visibleFrame
            let rightmost = visible.maxX - panel.width - edgeMargin
            origin.x = max(visible.minX + edgeMargin, min(origin.x, rightmost))
            // The bottom edge first, then the top: a panel taller than the screen keeps its top (and buttons) visible.
            origin.y = max(origin.y, visible.minY + edgeMargin)
            origin.y = min(origin.y, visible.maxY - panel.height)
        }
        return MenuPanelPlacement(origin: origin, anchor: anchor, screenIndex: index)
    }
}

// MARK: - Opening and closing

/// What happened to the status item or its panel.
public enum MenuPanelEvent: Equatable, Sendable {
    /// The button's target and action fired: an ordinary click, `performClick`, or an accessibility press.
    case itemClicked
    /// macOS 27 began an expanded interface session for the item (`statusItem(_:didBegin:)`).
    case sessionBegan
    /// macOS 27 ended the item's session (`statusItemDidEndExpandedInterfaceSession(_:animated:)`).
    case sessionEnded
    case escapePressed
    /// A mouse click outside the panel: in another app, in the menu bar, or in one of our other windows.
    case clickedOutside
    /// One of our windows, alerts or file choosers is about to show.
    case presentingWindow
    /// The running app was opened again (`applicationShouldHandleReopen`, or a second copy handing over) and the
    /// menu panel is what it should show.
    case reopenRequested
}

public enum MenuPanelOpenPath: String, Sendable {
    case targetAction = "target/action"
    case session = "expanded interface session"
    case reopen = "app reopened"
}

public enum MenuPanelCloseReason: String, Sendable {
    case itemClickedAgain = "item clicked again"
    case escape = "Escape"
    case clickedOutside = "click outside"
    case sessionEnded = "session ended by the system"
    case presentingWindow = "one of our windows is opening"
}

public enum MenuPanelCommand: Equatable, Sendable {
    case show(MenuPanelOpenPath)
    case hide(MenuPanelCloseReason)
    /// End the item's expanded interface session (`cancel()`), so the system and any menu bar manager know the
    /// item's interface is gone.
    case endSession
}

/// When the panel opens and closes. `handle` takes the time explicitly (seconds, any steady clock), so every rule
/// is tested without a clock.
public struct MenuPanelLogic: Equatable, Sendable {
    /// A click this soon after a session began is the click that began it.
    public static let sessionClickGrace = 0.5
    /// A click on the item this soon after an outside click or the session's end closed the panel is that same click.
    public static let reopenGuard = 0.3
    /// An outside click this soon after the panel opened is part of how it was opened (a menu bar manager revealing
    /// the item and replaying the click), not the user closing it.
    public static let openGuard = 0.25
    /// A session that ends this soon after the panel opened did not end because the user was done (a menu bar
    /// manager re-hiding the item, its own outside-click monitor): the panel stays open, and Escape, a click outside
    /// or on the item close it later (session review F2).
    public static let earlySessionEnd = 1.0

    public private(set) var isOpen = false
    public private(set) var sessionActive = false
    private var openedAt: Double?
    /// When the last session began; the app logs how long each session lasted.
    public private(set) var sessionBeganAt: Double?
    private var closedByClickAt: Double?

    public init() {}

    public mutating func handle(_ event: MenuPanelEvent, now: Double) -> [MenuPanelCommand] {
        switch event {
        case .itemClicked:
            if let began = sessionBeganAt, sessionActive, now - began < Self.sessionClickGrace { return [] }
            if isOpen { return close(.itemClickedAgain) }
            if let closed = closedByClickAt, now - closed < Self.reopenGuard { return [] }
            return open(.targetAction, now: now)
        case .sessionBegan:
            sessionBeganAt = now
            // Begun by the same click that just closed the panel (session review F3): end it and stay shut.
            if !isOpen, let closed = closedByClickAt, now - closed < Self.reopenGuard { return [.endSession] }
            sessionActive = true
            return isOpen ? [] : open(.session, now: now)
        case .sessionEnded:
            sessionActive = false
            guard isOpen else { return [] }
            if let opened = openedAt, now - opened < Self.earlySessionEnd { return [] }
            closedByClickAt = now
            return close(.sessionEnded)
        case .escapePressed:
            return isOpen ? close(.escape) : []
        case .clickedOutside:
            guard isOpen else { return [] }
            if let opened = openedAt, now - opened < Self.openGuard { return [] }
            closedByClickAt = now
            return close(.clickedOutside)
        case .presentingWindow:
            return isOpen ? close(.presentingWindow) : []
        case .reopenRequested:
            return isOpen ? [] : open(.reopen, now: now)
        }
    }

    private mutating func open(_ path: MenuPanelOpenPath, now: Double) -> [MenuPanelCommand] {
        isOpen = true
        openedAt = now
        return [.show(path)]
    }

    private mutating func close(_ reason: MenuPanelCloseReason) -> [MenuPanelCommand] {
        isOpen = false
        openedAt = nil
        guard sessionActive else { return [.hide(reason)] }
        sessionActive = false
        return [.hide(reason), .endSession]
    }
}

// MARK: - The shell self-test's home

/// `--self-test-shell` (DEBUG builds) runs only with `FLASHDRIVE_HOME` inside a temporary folder, so it can never
/// touch the owner's files.
public enum SelfTestHome {
    /// True when `path` (absolute, symbolic links already resolved) lies strictly inside one of `roots`.
    public static func isScratch(_ path: String, roots: [String]) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.contains(".."), !components.contains(".") else { return false }
        let normal = "/" + components.joined(separator: "/")
        return roots.contains { root in
            let base = root.hasSuffix("/") ? String(root.dropLast()) : root
            return !base.isEmpty && normal.hasPrefix(base + "/") && normal.count > base.count + 1
        }
    }

    /// The system's temporary folders, and this process's own (`FileManager.default.temporaryDirectory`).
    public static func roots(temporaryDirectory: String) -> [String] {
        var roots = ["/private/tmp", "/private/var/folders"]
        let own = temporaryDirectory.hasSuffix("/") ? String(temporaryDirectory.dropLast()) : temporaryDirectory
        if !own.isEmpty, !roots.contains(own) { roots.append(own) }
        return roots
    }
}
