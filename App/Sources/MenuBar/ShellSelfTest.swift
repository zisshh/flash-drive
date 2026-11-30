#if DEBUG
import AppKit
import FlashDriveCore
import SwiftUI

/// `FlashDrive --self-test-shell` (DEBUG builds only, 01-architecture.md §6.1): checks the menu bar item, its panel
/// and the window host in a real AppKit process, then exits by itself, so the shell can be checked while the owner's
/// own FlashDrive is running (it is handled before the single-instance lock, like `--render-snapshots`).
///
/// - It runs only with `FLASHDRIVE_HOME` set to an existing folder inside a temporary folder (`SelfTestHome`), and
///   writes its log there (`self-test-shell.log`).
/// - It never calls `AppEnvironment.start`: no rclone, no mount, no Keychain (an isolated home uses a file store, and
///   nothing here reads it). It makes the status item, the panel and the window host with `makeShell`.
/// - It shows a second FlashDrive item in the live menu bar for the length of the run (about 15 s). The item uses its
///   own autosave name, so it never takes the real item's place, but a menu bar manager such as Bartender may still
///   list it for a while. Its defaults keys (the item's, and the window positions under the same name) are taken away
///   at the start of the run, in case an earlier run ended early, and again at the end.
/// - It opens the panel through the button's `performClick`, closes it by a second click, by Escape, by a click in one
///   of our windows and by a window opening, opens it as a reopen of the app does, then opens and closes every window
///   (no tabs; closing the activity window runs its cancel at once; a window reopens where it was). It installs the
///   fallback main menu into its own, plain `NSApplication` (not SwiftUI's) and checks the commands are there. The
///   Escape key and the click are events posted to this process only. It can't begin a macOS 27 expanded interface
///   session (no public API does), click in another app, or reopen the app from the Finder; the Core tests cover
///   those decisions.
/// - It exits within `deadline` seconds: 0 when every check passed, 1 when one failed, 3 if the watchdog fired.
@MainActor
enum ShellSelfTest {
    static let argument = "--self-test-shell"
    static let logName = "self-test-shell.log"
    static let autosaveName = "FlashDrive.SelfTest"
    nonisolated static let deadline = 20.0

    static func run(environment: [String: String], arguments: [String]) -> Int32 {
        guard let raw = environment[LaunchConfiguration.homeVariable], !raw.isEmpty else {
            return refuse("\(LaunchConfiguration.homeVariable) is not set. Point it at a new folder inside a temporary folder.")
        }
        guard let home = realPath(raw) else {
            return refuse("\(LaunchConfiguration.homeVariable) (\(raw)) does not exist.")
        }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: home, isDirectory: &isFolder), isFolder.boolValue else {
            return refuse("\(LaunchConfiguration.homeVariable) (\(home)) is not a folder.")
        }
        let temporary = realPath(NSTemporaryDirectory()) ?? NSTemporaryDirectory()
        guard SelfTestHome.isScratch(home, roots: SelfTestHome.roots(temporaryDirectory: temporary)) else {
            return refuse("\(LaunchConfiguration.homeVariable) (\(home)) is not inside a temporary folder "
                + "(\(SelfTestHome.roots(temporaryDirectory: temporary).joined(separator: ", "))).")
        }
        let launch = LaunchConfiguration.resolve(environment: environment, arguments: arguments)
        guard launch.isolated else { return refuse("the launch is not isolated.") }
        guard let log = SelfTestLog(file: URL(fileURLWithPath: home).appending(path: logName)) else {
            return refuse("can't write \(logName) in \(home).")
        }
        log.write("SELF-TEST SHELL start pid=\(ProcessInfo.processInfo.processIdentifier) "
            + "macOS=\(ProcessInfo.processInfo.operatingSystemVersionString) home=\(home)")
        DispatchQueue.global().asyncAfter(deadline: .now() + deadline) {
            log.write("WATCHDOG: still running after \(deadline) s, exiting 3")
            exit(3)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let runner = SelfTestRunner(launch: launch, log: log)
        app.delegate = runner
        withExtendedLifetime(runner) { app.run() }
        return 0
    }

    private static func refuse(_ reason: String) -> Int32 {
        FileHandle.standardError.write(Data("FlashDrive \(argument): refused: \(reason)\n".utf8))
        return 77
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// The log file, written from the main actor and once from the watchdog's queue.
final class SelfTestLog: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private let started = Date()

    init?(file: URL) {
        guard FileManager.default.createFile(atPath: file.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: file)
        else { return nil }
        self.handle = handle
    }

    func write(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        let stamp = String(format: "t+%06.3f", Date().timeIntervalSince(started))
        handle.write(Data("\(stamp) \(line)\n".utf8))
    }
}

@MainActor
final class SelfTestRunner: NSObject, NSApplicationDelegate {
    private let launch: LaunchConfiguration
    private let log: SelfTestLog
    private var passed = 0
    private var failed = 0

    init(launch: LaunchConfiguration, log: SelfTestLog) {
        self.launch = launch
        self.log = log
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { [weak self] in
            guard let self else { return }
            await steps()
            finish()
        }
    }

    // MARK: - Steps

    private func steps() async {
        let screens = NSScreen.screens.enumerated().map { index, screen in
            "#\(index) frame=\(StatusItemController.describe(screen.frame)) "
                + "visible=\(StatusItemController.describe(screen.visibleFrame))"
        }
        log.write("SCREENS count=\(screens.count) \(screens.joined(separator: " "))")
        removeDefaults(when: "at the start")
        let env = AppEnvironment(launch: launch)
        env.makeShell(autosaveName: ShellSelfTest.autosaveName,
                      windowPositionPrefix: ShellSelfTest.autosaveName + ".window.")
        guard let controller = env.statusItem, let host = env.windowHost, let button = controller.item.button else {
            check("the shell exists", false, "makeShell made no status item, button or window host")
            return
        }
        controller.trace = { [log] line in log.write("  controller: \(line)") }
        await pause(0.5)
        identity(controller, button)
        await panelOpensAndCloses(controller, button)
        await panelClosesOnAClickInOurWindow(env, controller, button, host)
        await panelClosesBeforeAWindowOpens(env, controller, button, host)
        await panelOpensOnReopen(env, controller, button)
        await everyWindowOpensAndCloses(env, host)
        await closingRunsTheCancelAndPositionsAreKept(env, host)
        checkMainMenu()
        log.write("NOT CHECKED HERE: a macOS 27 expanded interface session (no public API begins one), a click in "
            + "another app, a reopen from the Finder or a second copy, SwiftUI's own main menu, and a menu bar "
            + "manager. MenuPanelLogicTests and AppShellTests cover those decisions.")
        controller.remove()
        removeDefaults(when: "at the end")
    }

    private func identity(_ controller: StatusItemController, _ button: NSStatusBarButton) {
        let item = controller.item
        check("autosave name", item.autosaveName == ShellSelfTest.autosaveName, item.autosaveName)
        check("accessibility identifier", button.accessibilityIdentifier() == StatusItemIdentity.accessibilityIdentifier,
              button.accessibilityIdentifier())
        check("accessibility title", button.accessibilityTitle() == StatusItemIdentity.accessibilityTitle,
              button.accessibilityTitle() ?? "nil")
        log.write("ITEM visible=\(item.isVisible) button.window=\(StatusItemController.describe(button.window?.frame)) "
            + "image=\(button.image.map { "\(Int($0.size.width))x\(Int($0.size.height)) template=\($0.isTemplate)" } ?? "nil") "
            + "title=\"\(button.title)\" value=\"\(button.accessibilityValue() as? String ?? "nil")\" "
            + "help=\"\(button.toolTip ?? "nil")\" sessionDelegateInstalled=\(controller.sessionDelegateInstalled)")
        // The mode comes from the StatusItemUsesSession defaults key: plain (no session delegate) unless it is set.
        let stored = UserDefaults.standard.object(forKey: StatusItemSessionMode.defaultsKey) as? Bool
        let mode = StatusItemSessionMode(storedValue: stored)
        log.write("MODE \(mode.logDescription)")
        check("session mode read from the defaults", controller.sessionMode == mode, controller.sessionMode.rawValue)
        if #available(macOS 27, *), mode.usesSession {
            check("macOS 27 session delegate installed in session mode", controller.sessionDelegateInstalled, "")
        } else {
            check("no session delegate in plain mode", !controller.sessionDelegateInstalled, "")
        }
        check("the image is named FlashDrive", button.image?.accessibilityDescription == StatusItemIdentity.accessibilityTitle,
              button.image?.accessibilityDescription ?? "nil")
        check("idle image", button.image != nil && button.title.isEmpty, "title=\"\(button.title)\"")

        let busy = StatusItemAppearance(MenuFixtures.uploading)
        controller.update(MenuFixtures.uploading)
        check("busy shows the badge", button.title == (busy.badge ?? ""), "title=\"\(button.title)\"")
        check("busy keeps the accessibility title", button.accessibilityTitle() == StatusItemIdentity.accessibilityTitle,
              button.accessibilityTitle() ?? "nil")
        check("busy puts the state in the value", (button.accessibilityValue() as? String) == busy.accessibilityValue,
              button.accessibilityValue() as? String ?? "nil")
        check("busy help", button.toolTip == busy.help, button.toolTip ?? "nil")
        controller.update(MenuModel(icon: .idle))
        check("back to idle", button.title.isEmpty && button.toolTip == StatusItemAppearance(MenuModel(icon: .idle)).help,
              "title=\"\(button.title)\"")
    }

    private func panelOpensAndCloses(_ controller: StatusItemController, _ button: NSStatusBarButton) async {
        log.write("STEP performClick opens the panel")
        button.performClick(nil)
        await pause(0.4)
        checkPanelOpen(controller, "performClick")

        log.write("STEP a second performClick closes it")
        button.performClick(nil)
        await pause(0.3)
        checkPanelClosed(controller, "second click")

        log.write("STEP Escape closes it")
        button.performClick(nil)
        await pause(0.4)
        checkPanelOpen(controller, "performClick again")
        if let panel = controller.presenter.shownWindow,
           let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}",
                                         charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) {
            NSApp.postEvent(escape, atStart: false)
        }
        await pause(0.3)
        checkPanelClosed(controller, "Escape")
    }

    private func panelClosesOnAClickInOurWindow(_ env: AppEnvironment, _ controller: StatusItemController,
                                                _ button: NSStatusBarButton, _ host: WindowHost) async {
        log.write("STEP a click in one of our windows closes it")
        env.show(SettingsView.windowID)
        await pause(0.4)
        button.performClick(nil)
        await pause(0.4)
        checkPanelOpen(controller, "performClick with the settings window open")
        if let window = host.window(SettingsView.windowID) {
            // In the title bar, where a click does nothing; the mouse-up ends AppKit's title bar tracking.
            let point = NSPoint(x: window.frame.width / 2, y: window.frame.height - 6)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let click = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                  clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) {
                    NSApp.postEvent(click, atStart: false)
                }
            }
        } else {
            check("settings window for the click", false, "not open")
        }
        await pause(0.3)
        checkPanelClosed(controller, "click in our window")
        env.close(SettingsView.windowID)
        await pause(0.2)
    }

    private func panelClosesBeforeAWindowOpens(_ env: AppEnvironment, _ controller: StatusItemController,
                                               _ button: NSStatusBarButton, _ host: WindowHost) async {
        log.write("STEP opening a window closes it first")
        button.performClick(nil)
        await pause(0.4)
        checkPanelOpen(controller, "performClick before a window")
        env.show(ChecklistView.windowID)
        await pause(0.4)
        checkPanelClosed(controller, "window opening")
        check("the checklist window opened", host.window(ChecklistView.windowID)?.isVisible == true, "")
        env.close(ChecklistView.windowID)
        await pause(0.2)
    }

    private func panelOpensOnReopen(_ env: AppEnvironment, _ controller: StatusItemController,
                                    _ button: NSStatusBarButton) async {
        log.write("STEP reopening the app opens the panel (no state yet, so no checklist)")
        env.reopen()
        await pause(0.4)
        checkPanelOpen(controller, "reopen")
        env.reopen()
        await pause(0.2)
        check("a second reopen leaves it open", controller.isPanelOpen, "")
        button.performClick(nil)
        await pause(0.3)
        checkPanelClosed(controller, "a click after the reopen")
    }

    private func closingRunsTheCancelAndPositionsAreKept(_ env: AppEnvironment, _ host: WindowHost) async {
        log.write("STEP closing the activity window runs its cancel at once")
        env.openActivity("self-test-remote")
        await pause(0.35)
        check("activity window opened for a remote", env.activityRemote == "self-test-remote"
            && host.window(ActivityView.windowID)?.isVisible == true, "")
        env.close(ActivityView.windowID)
        // No pause: `onClose` runs inside `windowWillClose`, before the view's `.onDisappear` could.
        check("closing the activity window cleared it", env.activityRemote == nil, env.activityRemote ?? "nil")
        await pause(0.2)

        log.write("STEP a window reopens where it was closed")
        env.show(SettingsView.windowID)
        await pause(0.35)
        guard let window = host.window(SettingsView.windowID), let visible = window.screen?.visibleFrame else {
            check("settings window for the position", false, "not open or on no screen")
            return
        }
        let wanted = NSPoint(x: visible.minX + 60, y: visible.maxY - 40)
        window.setFrameTopLeftPoint(wanted)
        env.close(SettingsView.windowID)
        await pause(0.2)
        env.show(SettingsView.windowID)
        await pause(0.35)
        let again = host.window(SettingsView.windowID)?.frame
        check("settings reopened at the same place", again.map { $0.minX == wanted.x && $0.maxY == wanted.y } == true,
              StatusItemController.describe(again))
        env.close(SettingsView.windowID)
        await pause(0.2)
    }

    private func checkMainMenu() {
        log.write("STEP the fallback main menu")
        log.write("MAINMENU before: \(MainMenuCheck.describe(MainMenuFallback.entries(of: NSApp.mainMenu)))")
        let installed = MainMenuFallback.checkAndInstall(in: NSApp)
        log.write("MAINMENU installed: \(installed.isEmpty ? "nothing" : installed.map(\.title).joined(separator: ", "))")
        let missing = MainMenuCheck.missing(in: MainMenuFallback.entries(of: NSApp.mainMenu))
        check("main menu has Close and the Edit commands", missing.isEmpty, missing.map(\.title).joined(separator: ", "))
    }

    private func everyWindowOpensAndCloses(_ env: AppEnvironment, _ host: WindowHost) async {
        check("the window IDs are Core's", AppWindows.all == AppWindowID.all, AppWindows.all.joined(separator: ","))
        let titles = AppWindows.specs(env: env).mapValues(\.title)
        for id in AppWindows.all {
            env.show(id)
            await pause(0.35)
            let window = host.window(id)
            let frame = window?.frame
            log.write("WINDOW \(id) title=\"\(window?.title ?? "nil")\" frame=\(StatusItemController.describe(frame)) "
                + "visible=\(window?.isVisible == true) key=\(window?.isKeyWindow == true)")
            check("window \(id) opened", window?.isVisible == true, "")
            check("window \(id) title", window?.title == titles[id], window?.title ?? "nil")
            check("window \(id) on a screen", frame.map(Self.onAScreen) == true, StatusItemController.describe(frame))
            check("window \(id) never joins as a tab", window?.tabbingMode == .disallowed, "")
            env.close(id)
            await pause(0.2)
            check("window \(id) closed", host.window(id) == nil && window?.isVisible != true, "")
        }
    }

    // MARK: - Checks

    private func checkPanelOpen(_ controller: StatusItemController, _ how: String) {
        let panel = controller.presenter.shownWindow
        check("panel open after \(how)", controller.isPanelOpen && panel?.isVisible == true, "")
        guard let panel else { return }
        let frame = panel.frame
        log.write("PANEL frame=\(StatusItemController.describe(frame)) key=\(panel.isKeyWindow) "
            + "item=\(StatusItemController.describe(controller.item.button?.window?.frame))")
        check("panel on a screen", Self.onAScreen(frame), StatusItemController.describe(frame))
        guard let content = panel.contentView?.subviews.first else {
            check("menu content hosted", false, "no hosting view")
            return
        }
        let colours = Self.colourCount(content)
        let fitting = content.fittingSize
        check("menu content rendered", colours >= 8 && Int(fitting.width) == 360 && fitting.height > 40,
              "\(type(of: content)) fitting=\(Int(fitting.width))x\(Int(fitting.height)) colours=\(colours)")
    }

    private func checkPanelClosed(_ controller: StatusItemController, _ how: String) {
        check("panel closed by \(how)", !controller.isPanelOpen && controller.presenter.shownWindow == nil, "")
    }

    private func check(_ name: String, _ ok: Bool, _ detail: String?) {
        if ok { passed += 1 } else { failed += 1 }
        let note = (detail ?? "").isEmpty ? "" : " (\(detail ?? ""))"
        log.write("CHECK \(ok ? "pass" : "FAIL") \(name)\(note)")
    }

    private static func onAScreen(_ frame: NSRect) -> Bool {
        NSScreen.screens.contains { $0.frame.contains(frame) }
    }

    /// How many different colours the view draws (sampled), from its own drawing: more than a few means real content.
    private static func colourCount(_ view: NSView) -> Int {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return 0 }
        view.cacheDisplay(in: view.bounds, to: rep)
        var colours = Set<UInt32>()
        for y in stride(from: 0, to: rep.pixelsHigh, by: 3) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 3) {
                guard let colour = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let parts = [colour.redComponent, colour.greenComponent, colour.blueComponent, colour.alphaComponent]
                colours.insert(parts.reduce(UInt32(0)) { $0 << 8 | UInt32(($1 * 255).rounded()) })
            }
        }
        return colours.count
    }

    private func removeDefaults(when: String) {
        let defaults = UserDefaults.standard
        let keys = defaults.dictionaryRepresentation().keys.filter { $0.contains(ShellSelfTest.autosaveName) }.sorted()
        for key in keys { defaults.removeObject(forKey: key) }
        log.write("DEFAULTS \(when) took away the self-test's keys: \(keys.isEmpty ? "none" : keys.joined(separator: ", "))")
    }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    private func finish() {
        log.write("RESULT passed=\(passed) failed=\(failed)")
        log.write("SELF-TEST SHELL end, exiting \(failed == 0 ? 0 : 1)")
        exit(failed == 0 ? 0 : 1)
    }
}
#endif
