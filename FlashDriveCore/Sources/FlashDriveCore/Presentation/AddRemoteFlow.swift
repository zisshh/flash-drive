import Foundation

/// The Add storage flow (01-architecture.md §5.1, §5.5, §6.3, §9 S9): validates the form, turns it into a `NewRemote`
/// for `RemoteStore.add`, reduces the sign-in progress into `AddRemoteFlowState` and gives a fixed message for every
/// `RemoteStoreError`. No text here ever quotes rclone output, the client ID or the secret.
public enum AddRemoteFlow {
    /// Labels and placeholders for the ID and secret fields of one provider.
    public struct Fields: Equatable, Sendable {
        public var idLabel: String
        public var idPrompt: String
        public var secretLabel: String
        public var secretPrompt: String
    }

    /// The display name becomes the mount folder and the Finder volume name, so it stays short.
    public static let maxNameLength = 40
    /// Every Google OAuth client ID ends with this (§5.1 step 2).
    public static let googleClientIDSuffix = ".apps.googleusercontent.com"
    /// For an error that is not a `RemoteStoreError`, or a sign-in that stopped without a result.
    public static let genericFailureMessage = "Sign-in stopped before the storage was saved. Try again."

    // MARK: - Labels (§6.3)

    public static let title = "Add storage"
    public static let providerLabel = "Storage"
    /// The *Sign in again* window (§5.5): progress, then one of these.
    public static let signInAgainTitle = "Sign in again"
    public static let signedInAgainText = "Signed in again. FlashDrive is reconnecting."
    public static let nameLabel = "Name"
    public static let namePrompt = "Shown in Finder, e.g. Work Drive"
    public static let helpLinkLabel = "Where do I get these?"
    public static let privacyNote = "Sign in opens your browser. The ID and secret are kept only in FlashDrive's "
        + "encrypted rclone settings."
    public static let signInLabel = "Sign in"
    public static let cancelLabel = "Cancel"
    public static let waitingNote = "Finish in your browser. This window updates when you're done."
    public static let openBrowserAgainLabel = "Open the browser again"
    public static let mountNowLabel = "Mount now"
    public static let notNowLabel = "Not now"
    public static let tryAgainLabel = "Try again"
    public static let closeLabel = "Close"

    // MARK: - Validation

    /// Every problem with the form, in field order. Empty means the form can be submitted.
    public static func validate(_ form: AddRemoteForm) -> [String] {
        validate(form, existingNames: [])
    }

    /// As `validate(_:)`, and the name must differ (ignoring case, as Finder does) from every existing remote's,
    /// because two remotes with one name would share a mount folder.
    public static func validate(_ form: AddRemoteForm, existingNames: [String]) -> [String] {
        guard form.provider == .googleDrive || form.provider == .dropbox else {
            return ["This kind of storage can't be added here."]
        }
        let fields = fields(for: form.provider)
        var issues: [String] = []
        if let issue = nameIssue(trimmed(form.displayName), existingNames: existingNames) { issues.append(issue) }

        let id = trimmed(form.clientID)
        if id.isEmpty {
            issues.append("Enter the \(fields.idLabel.lowercasedFirst).")
        } else if id.contains(where: \.isWhitespace) {
            issues.append("The \(fields.idLabel.lowercasedFirst) can't contain spaces.")
        } else if form.provider == .googleDrive, !id.hasSuffix(googleClientIDSuffix) {
            issues.append("A Google client ID ends in \(googleClientIDSuffix). Copy the whole ID.")
        }

        let secret = trimmed(form.clientSecret)
        if secret.isEmpty {
            issues.append("Enter the \(fields.secretLabel.lowercasedFirst).")
        } else if secret.contains(where: \.isWhitespace) {
            issues.append("The \(fields.secretLabel.lowercasedFirst) can't contain spaces.")
        }
        return issues
    }

    private static func nameIssue(_ name: String, existingNames: [String]) -> String? {
        if name.isEmpty { return "Enter a name for this storage." }
        if name.count > maxNameLength { return "Use a name of at most \(maxNameLength) characters." }
        if name.hasPrefix(".") { return "A name can't start with a dot." }
        if name.contains("/") || name.contains(":") { return "A name can't contain / or :." }
        if name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return "A name can't contain control characters."
        }
        if existingNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            return "You already have storage called “\(name)”. Choose another name."
        }
        return nil
    }

    // MARK: - Conversion

    /// The remote to pass to `RemoteStore.add`, with surrounding whitespace (often pasted along) removed.
    /// nil while the form has any issue.
    public static func newRemote(from form: AddRemoteForm) -> NewRemote? {
        guard validate(form).isEmpty else { return nil }
        let name = trimmed(form.displayName), id = trimmed(form.clientID), secret = trimmed(form.clientSecret)
        switch form.provider {
        case .googleDrive: return .googleDrive(displayName: name, clientID: id, clientSecret: secret)
        case .dropbox: return .dropbox(displayName: name, appKey: id, appSecret: secret)
        case .local, .sftp: return nil
        }
    }

    // MARK: - Local folder (developer aid)

    #if DEBUG
    /// Started with this argument, a DEBUG build's Add storage also offers a local folder, so a drive can be seen in
    /// Finder before any Google setup. A release build has neither the argument nor the choice (`NewRemote.local` is
    /// dev and tests only).
    public static let devLocalStorageArgument = "--dev-local-storage"
    public static let localFolderLabel = "Local folder (testing)"
    #endif
    public static let folderLabel = "Folder"
    public static let chooseFolderLabel = "Choose…"
    public static let noFolderText = "No folder chosen"
    public static let addLocalLabel = "Add"

    /// The providers the Add storage picker offers for this process's arguments.
    public static func providers(arguments: [String]) -> [ProviderKind] {
        #if DEBUG
        if arguments.contains(devLocalStorageArgument) { return [.googleDrive, .dropbox, .local] }
        #endif
        return [.googleDrive, .dropbox]
    }

    public static func providerLabel(_ kind: ProviderKind) -> String {
        #if DEBUG
        if kind == .local { return localFolderLabel }
        #endif
        return StatusText.providerName(kind)
    }

    /// Name issues as for any storage, then the folder.
    public static func validateLocal(_ form: AddRemoteForm, folder: URL?, existingNames: [String] = []) -> [String] {
        var issues: [String] = []
        if let issue = nameIssue(trimmed(form.displayName), existingNames: existingNames) { issues.append(issue) }
        if folder == nil { issues.append("Choose a folder.") }
        return issues
    }

    public static func newLocalRemote(from form: AddRemoteForm, folder: URL?, existingNames: [String] = []) -> NewRemote? {
        guard form.provider == .local, let folder, validateLocal(form, folder: folder, existingNames: existingNames).isEmpty
        else { return nil }
        return .local(displayName: trimmed(form.displayName), path: folder)
    }

    /// As `start(_:existingNames:)` for a local folder.
    public static func startLocal(_ form: AddRemoteForm, folder: URL?, existingNames: [String] = []) -> AddRemoteFlowState {
        let issues = validateLocal(form, folder: folder, existingNames: existingNames)
        return issues.isEmpty ? .signingIn(.starting) : .editing(issues: issues)
    }

    // MARK: - States

    /// Pressing *Sign in*: `.signingIn(.starting)` when the form is valid (then call `RemoteStore.add`), otherwise
    /// `.editing` with the issues to show.
    public static func start(_ form: AddRemoteForm, existingNames: [String] = []) -> AddRemoteFlowState {
        let issues = validate(form, existingNames: existingNames)
        return issues.isEmpty ? .signingIn(.starting) : .editing(issues: issues)
    }

    /// One element of the `RemoteStore.add` (or `reconnect`) stream. `.done` and `.failed` are final.
    /// rclone's sign-in address arrives once, in `.openBrowser`, and `.waitingForBrowser` follows at once, so the
    /// address is kept through the wait for *Open the browser again* (§6.3) and dropped when the browser part ends.
    public static func reduce(_ s: AddRemoteFlowState, progress: AuthProgress) -> AddRemoteFlowState {
        switch s {
        case .done, .failed: return s
        case .editing, .signingIn:
            switch progress {
            case .finished(let record): return .done(record)
            case .openBrowser(let url): return .signingIn(progress, browserURL: url)
            case .waitingForBrowser: return .signingIn(progress, browserURL: openBrowserAgainURL(s))
            case .starting, .saving: return .signingIn(progress)
            }
        }
    }

    /// The address *Open the browser again* opens, or nil when the button is not shown.
    public static func openBrowserAgainURL(_ s: AddRemoteFlowState) -> URL? {
        if case .signingIn(_, let url) = s { return url }
        return nil
    }

    /// Whether *Cancel* can be pressed in this state. Not while saving: rclone has finished, and the storage is
    /// saved and the list reloaded without a pause, so a cancel there would show the form for a saved storage.
    public static func canCancel(_ s: AddRemoteFlowState) -> Bool {
        if case .signingIn(.saving, _) = s { return false }
        return true
    }

    /// The stream threw. Cancelling (*Cancel* cancels the consuming task, §5.5; `follow` reports it as a
    /// `CancellationError`) returns to the form with the values kept; any other error fails with a fixed message.
    public static func reduce(_ s: AddRemoteFlowState, error: any Error) -> AddRemoteFlowState {
        if case .done = s { return s }
        if error is CancellationError { return .editing(issues: []) }
        if let storeError = error as? RemoteStoreError { return .failed(message(for: storeError)) }
        return .failed(genericFailureMessage)
    }

    /// The stream finished without throwing. Still signing in means it stopped without a result.
    public static func streamEnded(_ s: AddRemoteFlowState) -> AddRemoteFlowState {
        if case .signingIn = s { return .failed(genericFailureMessage) }
        return s
    }

    // MARK: - Following a sign-in

    /// A change to the window's flow state, handed to the window by `follow`.
    public typealias Change = (AddRemoteFlowState) -> AddRemoteFlowState

    /// Turns a `RemoteStore.add` (or `reconnect`) stream into flow states, as the Add storage and Sign in again
    /// windows show them: `apply` gets each change, on the caller's actor. *Cancel* cancels the task running this.
    /// A cancelled task's stream just ends (no error), so the end of a cancelled task counts as the cancel and
    /// returns to the form (§5.5); only an end without a result in a task nobody cancelled is a failure.
    public static func follow(_ stream: AsyncThrowingStream<AuthProgress, any Error>,
                              isolation: isolated (any Actor)? = #isolation,
                              apply: (Change) -> Void) async {
        do {
            for try await step in stream { apply { reduce($0, progress: step) } }
            if Task.isCancelled { apply { reduce($0, error: CancellationError()) } } else { apply(streamEnded) }
        } catch {
            let error: any Error = Task.isCancelled ? CancellationError() : error
            apply { reduce($0, error: error) }
        }
    }

    // MARK: - Text

    /// A fixed sentence per error. The associated values come from rclone or the form and are never shown.
    public static func message(for error: RemoteStoreError) -> String {
        switch error {
        case .invalidInput: "Some of the details weren't accepted. Check the name, ID and secret, then try again."
        case .oauthPortBusy: "Another sign-in is still open"
        case .browserTimedOut: "Sign-in timed out"
        case .providerRejected: "The sign-in was turned down. Check the ID and secret, and that your account may use this app."
        case .configPasswordUnavailable: "FlashDrive can't unlock its saved sign-ins. Allow access when macOS asks, then try again."
        case .rcloneFailed: "rclone stopped before the storage was saved. Try again."
        case .notFound: "This storage isn't set up in FlashDrive any more."
        }
    }

    public static func fields(for provider: ProviderKind) -> Fields {
        switch provider {
        case .dropbox:
            Fields(idLabel: "App key", idPrompt: "From your Dropbox app's settings",
                   secretLabel: "App secret", secretPrompt: "Shown next to the app key")
        case .googleDrive, .local, .sftp:
            Fields(idLabel: "Client ID", idPrompt: "…apps.googleusercontent.com",
                   secretLabel: "Client secret", secretPrompt: "From the same Google Cloud page")
        }
    }

    /// The sign-in sheet's status line (§6.3). The auth URL is never shown.
    public static func progressText(_ progress: AuthProgress) -> String {
        switch progress {
        case .starting: "Starting sign-in…"
        case .openBrowser: "Opening your browser…"
        case .waitingForBrowser: "Waiting for you to finish in the browser"
        case .saving: "Saving"
        case .finished: "Done"
        }
    }

    public static func doneText(_ record: RemoteRecord) -> String {
        "\(record.displayName) is ready. Mount it now?"
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private extension String {
    /// "Client ID" → "client ID": only the first letter, so acronyms keep their case.
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}

/// The form prints and dumps with its secret masked, so a log line, a test failure or a debugger summary of the
/// Add storage view's state cannot leak it (§5.5). The client ID is not secret (04 §1.1) and stays readable.
extension AddRemoteForm: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "AddRemoteForm(provider: \(provider.rawValue), displayName: \(displayName), clientID: \(clientID), "
            + "clientSecret: \(Redactor.mask))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["provider": provider, "displayName": displayName, "clientID": clientID,
                                "clientSecret": Redactor.mask], displayStyle: .struct)
    }
}
