import AppKit
import FlashDriveCore

/// The quit gate (01-architecture.md §7 F8). Quitting rclone drops queued uploads unless the queue is flushed
/// first (06 §4.4), so `applicationShouldTerminate` always answers `.terminateLater` while a coordinator is set,
/// asks `QuitCoordinator.evaluate()` off the main thread's critical path, and replies later:
/// - `.quitNow` → `finalize()` (unmount all) → reply `true`.
/// - `.confirm(files, bytes)` → `onQuitNeedsConfirmation(files, bytes)`. S9's Quit sheet then calls exactly one of
///   `uploadThenQuit()` (default button), `quitAnyway()` or `cancelQuit()`.
///   - `uploadThenQuit()` drains with live `onDrainProgress(remaining)`; at 0 it finalizes and quits. At the
///     10-minute cap it calls `onDrainTimedOut(remaining)` and keeps the quit pending, so the sheet can offer
///     *Quit anyway* or *Cancel*.
///   - `quitAnyway()` finalizes (SIGTERM all; the files stay in the cache and upload on the next mount) and quits.
///   - `cancelQuit()` stops any drain and replies `false`.
///
/// Wiring (S9): `@NSApplicationDelegateAdaptor(AppDelegate.self)` in `FlashDriveApp`, then set `quitCoordinator`
/// and the three callbacks from AppEnvironment. With no coordinator set (before S9) it quits at once. With a
/// coordinator but no confirmation callback, it uploads first, then quits at 0 or at the cap.
///
/// Every step runs in a `Task` on the main actor and only awaits, so the main thread never blocks.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let drainTimeout: Duration = .minutes(10)

    var quitCoordinator: (any QuitCoordinating)?
    var onQuitNeedsConfirmation: ((_ pendingFiles: Int, _ pendingBytes: Int64) -> Void)?
    var onDrainProgress: ((_ remaining: Int) -> Void)?
    var onDrainTimedOut: ((_ remaining: Int) -> Void)?

    /// A `.terminateLater` is outstanding: AppKit waits for exactly one `reply(toApplicationShouldTerminate:)`.
    private(set) var quitPending = false
    private var work: Task<Void, Never>?

    /// S9b: connects the quit gate and runs the startup sequence (orphans, detection, checklist, auto-mount).
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppEnvironment.live.start(delegate: self)
        Entry.observeHandOver { AppEnvironment.live.reopen() }
        // After SwiftUI has finished building the main menu (shell review F2).
        DispatchQueue.main.async { _ = MainMenuFallback.checkAndInstall(in: NSApplication.shared) }
    }

    /// The running app opened again (a double click in the Finder, Spotlight, Launchpad): the checklist while a
    /// setup step is open, otherwise the menu panel; `false` keeps SwiftUI from opening its Settings window, which is
    /// empty (shell review F3).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppEnvironment.live.reopen()
        return false
    }

    /// A menu-bar app keeps running with no window open.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let coordinator = quitCoordinator else { return .terminateNow }
        guard !quitPending else { return .terminateLater }
        quitPending = true
        work = Task {
            let decision = await coordinator.evaluate()
            guard !Task.isCancelled else { return }
            switch decision {
            case .quitNow:
                await finish(coordinator)
            case .confirm(let files, let bytes):
                if let ask = onQuitNeedsConfirmation {
                    ask(files, bytes)
                } else {
                    uploadThenQuit()
                }
            }
        }
        return .terminateLater
    }

    /// Quit sheet, default button: drain every mount, then quit at 0 (or report the cap).
    func uploadThenQuit() {
        guard quitPending, let coordinator = quitCoordinator else { return }
        work?.cancel()
        work = Task {
            var remaining = -1
            for await count in coordinator.uploadThenQuit(timeout: Self.drainTimeout) {
                remaining = count
                onDrainProgress?(count)
            }
            guard !Task.isCancelled else { return }
            if remaining != 0, let timedOut = onDrainTimedOut {
                timedOut(remaining)
            } else {
                await finish(coordinator)
            }
        }
    }

    /// Quit sheet: quit without waiting; pending files upload the next time FlashDrive mounts that remote.
    func quitAnyway() {
        guard quitPending, let coordinator = quitCoordinator else { return }
        work?.cancel()
        work = Task { await finish(coordinator) }
    }

    /// Quit sheet: stay running.
    func cancelQuit() {
        guard quitPending else { return }
        work?.cancel()
        work = nil
        quitPending = false
        NSApplication.shared.reply(toApplicationShouldTerminate: false)
    }

    private func finish(_ coordinator: any QuitCoordinating) async {
        await coordinator.finalize()
        guard quitPending else { return }
        quitPending = false
        NSApplication.shared.reply(toApplicationShouldTerminate: true)
    }
}
