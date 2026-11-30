import AppKit
import FlashDriveCore
import SwiftUI

/// The borderless panel the status item opens (01-architecture.md §6.2, research 11 candidate (d)): it hosts the
/// menu content unchanged, hangs under the item (or under the pointer when the item's frame is unusable), follows
/// the content's height, and reports Escape and clicks outside to the controller, which decides what closes it.
/// It never closes on losing key status: a menu bar manager may take the focus back while revealing the item.
@MainActor
final class MenuPanelPresenter: StatusItemPresenter {
    var onEvent: ((MenuPanelEvent) -> Void)?
    private let makeContent: () -> AnyView
    private var panel: MenuPanelWindow?
    private var monitors: [Any] = []
    /// What the panel was placed from, kept so a change of height places it again the same way.
    private var anchorFrame: NSRect?
    private var anchorMouse = NSPoint.zero

    var isShown: Bool { panel?.isVisible == true }
    var shownWindow: NSWindow? { isShown ? panel : nil }

    init(content: @escaping () -> AnyView) {
        makeContent = content
    }

    func show(itemFrame: NSRect?) -> MenuPanelPlacement {
        hide()
        anchorFrame = itemFrame
        anchorMouse = NSEvent.mouseLocation
        let window = MenuPanelWindow()
        window.onEscape = { [weak self] in self?.onEvent?(.escapePressed) }
        let host = NSHostingView(rootView: AnyView(
            makeContent()
                .fixedSize()
                .onGeometryChange(for: CGSize.self) { proxy in proxy.size } action: { [weak self] size in
                    self?.contentResized(to: size)
                }))
        host.sizingOptions = [.intrinsicContentSize]
        window.setContent(host)
        let size = host.fittingSize
        let placed = place(window, size: size)
        window.makeKeyAndOrderFront(nil)
        panel = window
        installMonitors()
        return placed
    }

    func hide() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        guard let closing = panel else { return }
        panel = nil
        closing.orderOut(nil)
        // A footer button closes the panel from inside its own action: let the panel outlive that call.
        DispatchQueue.main.async { withExtendedLifetime(closing) {} }
    }

    @discardableResult
    private func place(_ window: NSWindow, size: NSSize) -> MenuPanelPlacement {
        let screens = NSScreen.screens.map { screen in
            MenuPanelScreen(frame: ScreenRect(screen.frame), visibleFrame: ScreenRect(screen.visibleFrame))
        }
        let placed = MenuPanelPlacement.place(panel: ScreenSize(width: size.width, height: size.height),
                                              itemFrame: anchorFrame.map(ScreenRect.init),
                                              mouse: ScreenPoint(x: anchorMouse.x, y: anchorMouse.y), screens: screens)
        window.setFrame(NSRect(x: placed.origin.x, y: placed.origin.y, width: size.width, height: size.height),
                        display: true)
        window.invalidateShadow()
        return placed
    }

    /// The content changed height (a row's upload list opened, a row appeared): place the panel again.
    private func contentResized(to size: CGSize) {
        guard let panel, size.width >= 1, size.height >= 1, panel.frame.size != size else { return }
        place(panel, size: size)
    }

    private func installMonitors() {
        // Clicks in other apps and in the menu bar. Mouse events need no accessibility permission.
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown],
                                                          handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.onEvent?(.clickedOutside) }
        }) {
            monitors.append(global)
        }
        // Clicks in our other windows, and Escape in the panel.
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown],
                                                        handler: { [weak self] event in
            let isEscape = event.type == .keyDown && event.keyCode == 53
            let isKey = event.type == .keyDown
            let eventWindow = event.window
            let swallow = MainActor.assumeIsolated { () -> Bool in
                guard let self, let panel = self.panel, panel.isVisible else { return false }
                if isKey {
                    guard isEscape, eventWindow === panel else { return false }
                    self.onEvent?(.escapePressed)
                    return true
                }
                // A click in the panel is the panel's; a click on the item's own button (AppKit's status bar window)
                // is a click of the item, which the controller handles.
                if eventWindow === panel { return false }
                if let window = eventWindow, window.className.contains("NSStatusBarWindow") { return false }
                self.onEvent?(.clickedOutside)
                return false
            }
            return swallow ? nil : event
        }) {
            monitors.append(local)
        }
    }
}

/// Borderless, can become key (so Escape and the footer's shortcuts reach it) without activating the app, sits above
/// other windows like a menu, and joins every Space.
final class MenuPanelWindow: NSPanel {
    var onEscape: (@MainActor () -> Void)?

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .popUpMenu
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        setAccessibilityTitle(StatusItemIdentity.accessibilityTitle)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    /// The content on a menu-like material with rounded corners, like the window-style menu bar extra it replaces.
    func setContent(_ host: NSView) {
        let backdrop = NSVisualEffectView()
        backdrop.material = .menu
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 10
        backdrop.layer?.masksToBounds = true
        host.autoresizingMask = [.width, .height]
        backdrop.addSubview(host)
        contentView = backdrop
        let size = host.fittingSize
        backdrop.frame = NSRect(origin: .zero, size: size)
        host.frame = backdrop.bounds
    }
}

extension ScreenRect {
    init(_ rect: NSRect) {
        self.init(x: rect.origin.x, y: rect.origin.y, width: rect.size.width, height: rect.size.height)
    }
}
