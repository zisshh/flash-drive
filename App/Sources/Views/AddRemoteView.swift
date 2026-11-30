import FlashDriveCore
import SwiftUI

/// What the Add storage window can ask its owner to do. The owner (the later wiring task) runs the flow:
/// `AddRemoteFlow.start`, `RemoteStore.add`, `AddRemoteFlow.reduce` and cancelling the task.
struct AddRemoteActions {
    /// *Sign in* pressed with the current form.
    var signIn: () -> Void = {}
    /// *Cancel* while signing in: cancel the task consuming `RemoteStore.add` (SIGTERM to rclone, §5.5).
    var cancelSignIn: () -> Void = {}
    /// *Try again* after a failure: back to the form, values kept.
    var tryAgain: () -> Void = {}
    var mountNow: (RemoteRecord) -> Void = { _ in }
    /// *Cancel* on the form, *Not now* and *Close*.
    var close: () -> Void = {}
    /// "Where do I get these?": the local copy of the setup steps (§6.3).
    var openHelp: () -> Void = {}
    /// Opens rclone's local sign-in page again: `AddRemoteFlow.openBrowserAgainURL`, kept for the whole wait.
    var openBrowser: (URL) -> Void = { _ in }
    /// *Choose…* for the "Local folder (testing)" provider (`--dev-local-storage` only).
    var chooseFolder: () -> Void = {}
}

/// The Add storage window (01-architecture.md §5.1, §6.3): provider, name, client ID and secret (app key and
/// secret for Dropbox), validation messages, then the sign-in progress with *Cancel*, and the done and failed states.
/// Renders `AddRemoteFlowState`; every string comes from `AddRemoteFlow`. The fields are real AppKit text fields, so
/// ⌘V, ⌘C, ⌘X, ⌘A and ⌘Z work once the app has activated itself (08 D3).
struct AddRemoteView: View {
    static let windowID = "add-storage"

    @Binding var form: AddRemoteForm
    let state: AddRemoteFlowState
    var actions = AddRemoteActions()
    /// `AddRemoteFlow.providers(arguments:)`: Drive and Dropbox, plus the local folder with `--dev-local-storage`.
    var providers: [ProviderKind] = [.googleDrive, .dropbox]
    /// The folder chosen for the local provider.
    var localFolder: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WindowTitle(text: AddRemoteFlow.title)
            switch state {
            case .editing(let issues): editor(issues: issues)
            case .signingIn(let progress, _): signingIn(progress)
            case .done(let record): done(record)
            case .failed(let message): failed(message)
            }
        }
        .padding(20)
        .frame(width: 480, alignment: .leading)
    }

    // MARK: - Form

    private func editor(issues: [String]) -> some View {
        let isLocal = form.provider == .local
        return VStack(alignment: .leading, spacing: 14) {
            Form {
                Picker(AddRemoteFlow.providerLabel, selection: $form.provider) {
                    ForEach(providers, id: \.self) { kind in
                        Text(AddRemoteFlow.providerLabel(kind)).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                TextField(AddRemoteFlow.nameLabel, text: $form.displayName, prompt: Text(AddRemoteFlow.namePrompt))
                if isLocal {
                    LabeledContent(AddRemoteFlow.folderLabel) {
                        HStack {
                            Text(localFolder?.path ?? AddRemoteFlow.noFolderText)
                                .foregroundStyle(localFolder == nil ? .secondary : .primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button(AddRemoteFlow.chooseFolderLabel, action: actions.chooseFolder)
                        }
                    }
                } else {
                    let fields = AddRemoteFlow.fields(for: form.provider)
                    TextField(fields.idLabel, text: $form.clientID, prompt: Text(fields.idPrompt))
                    SecureField(fields.secretLabel, text: $form.clientSecret, prompt: Text(fields.secretPrompt))
                    LabeledContent {
                        Button(AddRemoteFlow.helpLinkLabel, action: actions.openHelp)
                            .buttonStyle(.link)
                    } label: {
                        EmptyView()
                    }
                }
            }
            .formStyle(.columns)
            .textFieldStyle(.roundedBorder)
            if !issues.isEmpty {
                IssueList(issues: issues)
            }
            Text(AddRemoteFlow.privacyNote)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(AddRemoteFlow.cancelLabel, action: actions.close)
                    .keyboardShortcut(.cancelAction)
                Button(isLocal ? AddRemoteFlow.addLocalLabel : AddRemoteFlow.signInLabel, action: actions.signIn)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: - Sign-in progress, done, failed

    private func signingIn(_ progress: AuthProgress) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(AddRemoteFlow.progressText(progress))
                    .font(.headline)
            }
            Text(AddRemoteFlow.waitingNote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if let url = AddRemoteFlow.openBrowserAgainURL(state) {
                    Button(AddRemoteFlow.openBrowserAgainLabel) { actions.openBrowser(url) }
                }
                Spacer()
                Button(AddRemoteFlow.cancelLabel, action: actions.cancelSignIn)
                    .keyboardShortcut(.cancelAction)
                    .disabled(!AddRemoteFlow.canCancel(state))   // the save cannot be stopped (§5.5)
            }
        }
    }

    private func done(_ record: RemoteRecord) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            outcome(symbol: "checkmark.circle.fill", tint: .green, text: AddRemoteFlow.doneText(record))
            HStack {
                Spacer()
                Button(AddRemoteFlow.notNowLabel, action: actions.close)
                    .keyboardShortcut(.cancelAction)
                Button(AddRemoteFlow.mountNowLabel) { actions.mountNow(record) }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func failed(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            outcome(symbol: "xmark.octagon.fill", tint: .red, text: message)
            HStack {
                Spacer()
                Button(AddRemoteFlow.closeLabel, action: actions.close)
                    .keyboardShortcut(.cancelAction)
                Button(AddRemoteFlow.tryAgainLabel, action: actions.tryAgain)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func outcome(symbol: String, tint: Color, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .font(.title3)
            Text(text)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Fixture states for previews and snapshots. The secret is a dummy; the field shows it as dots.
enum AddRemoteFixtures {
    static let driveFilled = AddRemoteForm(provider: .googleDrive, displayName: "Work Drive",
                                           clientID: "123456789012-abcdefghijk.apps.googleusercontent.com",
                                           clientSecret: "dummy-secret-for-snapshots")
    static let dropboxFilled = AddRemoteForm(provider: .dropbox, displayName: "Team Box", clientID: "a1b2c3d4e5f6g7h",
                                             clientSecret: "dummy-secret")
    static let driveWithIssues = AddRemoteForm(provider: .googleDrive, displayName: "Work/Drive",
                                               clientID: "123456789012-abcdefghijk", clientSecret: "")
    static let record = RemoteRecord(id: "work_drive", displayName: "Work Drive", provider: .googleDrive,
                                     autoMount: true, createdAt: MenuFixtures.now)
    static let authURL = URL(string: "http://127.0.0.1:53682/auth?state=fixture")!

    /// (state name, form, flow state)
    static let states: [(String, AddRemoteForm, AddRemoteFlowState)] = [
        ("google-drive-empty", AddRemoteForm(provider: .googleDrive), .editing(issues: [])),
        ("google-drive-with-issues", driveWithIssues, AddRemoteFlow.start(driveWithIssues)),
        ("dropbox-filled", dropboxFilled, .editing(issues: [])),
        ("signing-in-opening-browser", driveFilled, .signingIn(.openBrowser(authURL), browserURL: authURL)),
        ("signing-in-waiting", driveFilled, .signingIn(.waitingForBrowser, browserURL: authURL)),
        ("signing-in-saving", driveFilled, .signingIn(.saving)),
        ("done", driveFilled, .done(record)),
        ("failed-another-sign-in-open", driveFilled, .failed(AddRemoteFlow.message(for: .oauthPortBusy))),
        ("failed-rejected", driveFilled, .failed(AddRemoteFlow.message(for: .providerRejected("")))),
    ]
}

#if !NO_PREVIEW_MACROS  // the Command Line Tools have no Previews macro plugin (scripts/build-clt.sh)
#Preview("Add storage: issues") {
    AddRemoteView(form: .constant(AddRemoteFixtures.driveWithIssues),
                  state: AddRemoteFlow.start(AddRemoteFixtures.driveWithIssues))
}

#Preview("Add storage: waiting") {
    AddRemoteView(form: .constant(AddRemoteFixtures.driveFilled),
                  state: .signingIn(.waitingForBrowser, browserURL: AddRemoteFixtures.authURL))
}
#endif
