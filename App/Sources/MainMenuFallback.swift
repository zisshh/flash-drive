import AppKit
import FlashDriveCore
import os

/// The main menu's shortcuts (01-architecture.md §6.3, M-15, shell review F2). With no `MenuBarExtra` or `Window`
/// scene left, nothing guarantees that SwiftUI still builds File › Close (⌘W) and the Edit menu (⌘Z, ⇧⌘Z, ⌘X, ⌘C, ⌘V,
/// ⌘A) from the `Settings` scene alone, and without them those keys do nothing in our windows' text fields. At launch
/// the app logs what the main menu holds, once, and adds whatever `MainMenuCheck` finds missing to a menu of its own.
/// Nobody sees that menu (the app has no Dock icon and no menu bar of its own); it only carries the key equivalents.
@MainActor
enum MainMenuFallback {
    private static let logger = Logger(subsystem: "com.example.flashdrive", category: "app")

    /// Every item of `menu` and its submenus that has an action.
    static func entries(of menu: NSMenu?) -> [MainMenuEntry] {
        guard let menu else { return [] }
        var found: [MainMenuEntry] = []
        for item in menu.items {
            if let action = item.action {
                found.append(MainMenuEntry(title: item.title, action: NSStringFromSelector(action),
                                           key: item.keyEquivalent))
            }
            found += entries(of: item.submenu)
        }
        return found
    }

    /// Logs the main menu and installs the missing commands. Returns what it installed.
    @discardableResult
    static func checkAndInstall(in app: NSApplication) -> [MainMenuRequirement] {
        let present = entries(of: app.mainMenu)
        let described = MainMenuCheck.describe(present)
        logger.notice("main menu at launch: \(described, privacy: .public)")
        let missing = MainMenuCheck.missing(in: present)
        guard !missing.isEmpty else { return [] }
        let main = app.mainMenu ?? NSMenu(title: "Main Menu")
        let submenu = NSMenu(title: "Edit")
        for need in missing {
            let item = NSMenuItem(title: need.title, action: NSSelectorFromString(need.action), keyEquivalent: need.key)
            item.keyEquivalentModifierMask = need.shift ? [.command, .shift] : [.command]
            submenu.addItem(item)
        }
        let holder = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        holder.submenu = submenu
        main.addItem(holder)
        if app.mainMenu == nil { app.mainMenu = main }
        let names = missing.map(\.title).joined(separator: ", ")
        logger.notice("main menu lacked \(names, privacy: .public): installed them in a fallback menu")
        return missing
    }
}
