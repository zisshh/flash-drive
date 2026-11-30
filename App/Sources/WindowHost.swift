import AppKit
import FlashDriveCore
import SwiftUI

/// Opens and closes the app's windows (01-architecture.md §6.3) as plain AppKit windows hosting their SwiftUI views
/// (research 11 §3.2, anchor 2). With no `MenuBarExtra` there is no scene on screen from launch to hand over SwiftUI's
/// `openWindow`, so the windows no longer are `Window` scenes. Every window opens the same way whatever the menu bar
/// item is built from, and `WindowOpenScheduler` is told once at start that the opener exists.
///
/// One window per ID.
/// - Closing a window runs its spec's `onClose` from `windowWillClose` (quit, clear cache, activity and sign in again
///   treat closing as *Cancel*, `WindowCloseEffect`). It then drops the hosting controller, which should also end
///   the view and run its `.onDisappear`; that path is UNVERIFIED in a plain `NSWindow`, so it is only a second
///   chance (shell review F1). Every cancel is safe to run twice.
/// - Windows never join as tabs (shell review F4).
/// - A window reopens where it was last closed while that place is on a screen, else centred (`WindowPosition`,
///   shell review F5). The top-left is kept under `positionPrefix` + ID in the app's defaults.
@MainActor
final class WindowHost: NSObject, NSWindowDelegate {
    struct Spec {
        let title: String
        let content: () -> AnyView
        /// What closing the window means beyond hiding it (`AppEnvironment.windowClosed`).
        let onClose: () -> Void
    }

    static let positionPrefix = "FlashDrive.window."

    private let specs: [String: Spec]
    private let positionPrefix: String
    private var windows: [String: NSWindow] = [:]
    /// Called before any window shows: closes the menu bar panel.
    var willPresent: (() -> Void)?

    init(specs: [String: Spec], positionPrefix: String = WindowHost.positionPrefix) {
        self.specs = specs
        self.positionPrefix = positionPrefix
    }

    /// The open window for `id`, if any (the self-test reads it).
    func window(_ id: String) -> NSWindow? { windows[id] }

    func open(_ id: String) {
        willPresent?()
        if let window = windows[id] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        guard let spec = specs[id] else { return }
        let controller = NSHostingController(rootView: spec.content())
        // The window follows the view's size and can't be resized by hand (the scenes' `.contentSize`).
        controller.sizingOptions = .standardBounds
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.title = spec.title
        window.identifier = NSUserInterfaceItemIdentifier(id)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        // The window starts at 1 × 32 pt and takes the view's size on the first layout, keeping its bottom edge, so
        // a top-left set now would move up by the content's height. Size it to the content first.
        window.setContentSize(controller.view.fittingSize)
        if let topLeft = savedTopLeft(id, size: window.frame.size) {
            window.setFrameTopLeftPoint(NSPoint(x: topLeft.x, y: topLeft.y))
        } else {
            window.center()
        }
        windows[id] = window
        window.makeKeyAndOrderFront(nil)
    }

    func close(_ id: String) {
        windows[id]?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = windows.first(where: { $0.value === window })?.key
        else { return }
        windows[id] = nil
        let frame = window.frame
        UserDefaults.standard.set(WindowPosition.encode(ScreenPoint(x: frame.minX, y: frame.maxY)),
                                  forKey: positionPrefix + id)
        // The window's cancel, explicitly (after `windows[id] = nil`, so a cancel that closes the window again finds
        // nothing to close).
        specs[id]?.onClose()
        // After the close finishes: taking the hosting controller away ends the view (and should run `.onDisappear`).
        DispatchQueue.main.async { window.contentViewController = nil }
    }

    /// Where window `id` was last closed, if that place is still on a screen.
    private func savedTopLeft(_ id: String, size: NSSize) -> ScreenPoint? {
        let saved = UserDefaults.standard.string(forKey: positionPrefix + id).flatMap(WindowPosition.decode)
        let screens = NSScreen.screens.map { MenuPanelScreen(frame: ScreenRect($0.frame), visibleFrame: ScreenRect($0.visibleFrame)) }
        return WindowPosition.restoredTopLeft(saved: saved, size: ScreenSize(width: size.width, height: size.height),
                                              screens: screens)
    }
}

/// The app's windows: the eight scenes `FlashDriveApp` used to declare, with the same titles, IDs and contents.
@MainActor
enum AppWindows {
    /// The same IDs, in the same order, as Core's `AppWindowID.all` (the self-test compares them).
    static let all = [
        ChecklistView.windowID, AddRemoteView.windowID, SettingsView.windowID, ActivityView.windowID,
        AppEnvironment.WindowID.consent, AppEnvironment.WindowID.quit, AppEnvironment.WindowID.clearCache,
        AppEnvironment.WindowID.signInAgain,
    ]

    static func specs(env: AppEnvironment) -> [String: WindowHost.Spec] {
        let titles: [String: String] = [
            ChecklistView.windowID: StatusText.checklistWindowTitle,
            AddRemoteView.windowID: AddRemoteFlow.title,
            SettingsView.windowID: SettingsPresenter.title,
            ActivityView.windowID: "Activity",
            AppEnvironment.WindowID.consent: NFSConsentText.title,
            AppEnvironment.WindowID.quit: QuitPresenter.title,
            AppEnvironment.WindowID.clearCache: ClearCachePresenter.windowTitle,
            AppEnvironment.WindowID.signInAgain: AddRemoteFlow.signInAgainTitle,
        ]
        var specs: [String: WindowHost.Spec] = [:]
        for id in all {
            specs[id] = WindowHost.Spec(
                title: titles[id] ?? "FlashDrive",
                content: { [weak env] in
                    guard let env else { return AnyView(EmptyView()) }
                    return AnyView(WindowContent(env: env, id: id))
                },
                onClose: { [weak env] in env?.windowClosed(id) })
        }
        return specs
    }
}

/// One window's view, observing the environment like the scenes did.
struct WindowContent: View {
    @ObservedObject var env: AppEnvironment
    let id: String

    var body: some View {
        switch id {
        case ChecklistView.windowID:
            if let checklist = env.state?.checklist {
                ChecklistView(checklist: checklist, send: { env.send($0) })
            } else {
                ProgressView().padding(40)
            }
        case AddRemoteView.windowID:
            AddRemoteView(form: $env.addForm, state: env.addState, actions: env.addActions,
                          providers: env.providers, localFolder: env.localFolder)
        case SettingsView.windowID:
            SettingsView(settings: $env.settingsDraft, issues: env.draftIssues, actions: env.settingsActions)
        case ActivityView.windowID:
            Group {
                if let remote = env.activityRemote, let model = env.activityModel {
                    ActivityView(remote: remote, model: model, send: { env.send($0) })
                } else {
                    ProgressView().padding(40)
                }
            }
            .onDisappear { env.activityClosed() }
        case AppEnvironment.WindowID.consent:
            NFSConsentSheet(confirm: { env.confirmConsent() }, cancel: { env.cancelConsent() })
        case AppEnvironment.WindowID.quit:
            Group {
                if let model = env.quitModel {
                    QuitSheet(model: model, uploadThenQuit: { env.quitUploadThenQuit() },
                              quitAnyway: { env.quitAnyway() }, cancel: { env.quitCancelled() })
                }
            }
            // Closing the window is *Cancel* (a no-op once the quit has been answered).
            .onDisappear { env.quitCancelled() }
        case AppEnvironment.WindowID.clearCache:
            Group {
                if let question = env.clearCache.question {
                    ClearCacheSheet(question: question, confirm: { env.confirmClearCache() },
                                    cancel: { env.cancelClearCache() })
                }
            }
            // Closing the window is *Cancel* (a no-op once the question has been answered).
            .onDisappear { env.cancelClearCache() }
        case AppEnvironment.WindowID.signInAgain:
            SignInAgainView(state: env.signInAgain?.state, cancel: { env.cancelSignInAgain() })
        default:
            EmptyView()
        }
    }
}
