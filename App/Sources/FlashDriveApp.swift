import AppKit
import FlashDriveCore
import SwiftUI

/// The menu-bar app (01-architecture.md §6). Started from `Entry.main()`, so there is no `@main` here.
/// The menu bar item is an AppKit status item with its own panel (`StatusItemController`, `MenuPanelPresenter`) and
/// the windows are AppKit windows hosting their SwiftUI views (`WindowHost`), both made in `AppEnvironment.start`:
/// SwiftUI's window-style `MenuBarExtra` could not be opened from inside a menu bar manager (§6.1, research 11).
/// An `App` needs one scene; this one never shows, and its *Settings* command is taken away so ⌘, opens nothing.
/// No window opens at launch except the checklist when the first-run steps are not all done.
struct FlashDriveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Settings { EmptyView() }
            .commands { CommandGroup(replacing: .appSettings) {} }
    }
}

/// The icon in the menu bar (§6.1), with the upload count beside it while busy, as a SwiftUI view: the snapshots
/// draw it ("menubar-icons"). The status item shows the same symbol and badge (`StatusItemAppearance`).
struct MenuBarLabel: View {
    let model: MenuModel

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: StatusText.symbolName(for: model.icon))
            if let badge = StatusText.badge(for: model) {
                Text(badge)
            }
        }
        .accessibilityLabel("FlashDrive")
    }
}

/// The panel: the real menu model and its actions.
struct MenuRoot: View {
    @ObservedObject var env: AppEnvironment

    var body: some View {
        MenuContentView(model: env.state?.menu ?? MenuModel(icon: .idle),
                        send: { env.send($0, fromMenu: true) }, footer: { env.footer($0) })
    }
}

/// *Sign in again* (§5.5): the progress of `RemoteStore.reconnect` with *Cancel*, then the outcome.
struct SignInAgainView: View {
    let state: AddRemoteFlowState?
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            WindowTitle(text: AddRemoteFlow.signInAgainTitle)
            switch state {
            case .signingIn(let progress, let browserURL):
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(AddRemoteFlow.progressText(progress)).font(.headline)
                }
                Text(AddRemoteFlow.waitingNote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    if let url = browserURL {
                        Button(AddRemoteFlow.openBrowserAgainLabel) { NSWorkspace.shared.open(url) }
                    }
                    Spacer()
                    Button(AddRemoteFlow.cancelLabel, action: cancel).keyboardShortcut(.cancelAction)
                        .disabled(!AddRemoteFlow.canCancel(.signingIn(progress)))   // the save cannot be stopped
                }
            case .done:
                Text(AddRemoteFlow.signedInAgainText).font(.headline)
                HStack { Spacer(); Button(AddRemoteFlow.closeLabel, action: cancel).keyboardShortcut(.defaultAction) }
            case .failed(let message):
                Text(message).font(.headline).fixedSize(horizontal: false, vertical: true)
                HStack { Spacer(); Button(AddRemoteFlow.closeLabel, action: cancel).keyboardShortcut(.defaultAction) }
            case .editing, nil:
                HStack { Spacer(); Button(AddRemoteFlow.closeLabel, action: cancel).keyboardShortcut(.cancelAction) }
            }
        }
        .padding(20)
        .frame(width: 420, alignment: .leading)
        .onDisappear(perform: cancel)
    }
}
