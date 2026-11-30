import Foundation
import Testing
@testable import FlashDriveCore

/// S9 add-storage flow (01-architecture.md §5.1, §5.5, §6.3, §9 S9): form validation, conversion to a `NewRemote`,
/// the sign-in progress reducer and the fixed error messages.
struct AddRemoteFlowTests {
    static let googleID = "123456-abc.apps.googleusercontent.com"
    static let secret = "GOCSPX-very-secret-value"
    static let record = RemoteRecord(id: "work_drive", displayName: "Work Drive", provider: .googleDrive, autoMount: true,
                                     createdAt: Date(timeIntervalSince1970: 1_800_000_000))

    static func drive(name: String = "Work Drive", id: String = googleID, secret: String = secret) -> AddRemoteForm {
        AddRemoteForm(provider: .googleDrive, displayName: name, clientID: id, clientSecret: secret)
    }

    static func dropbox(name: String = "Team Box", key: String = "abc123key", secret: String = "dbx-secret") -> AddRemoteForm {
        AddRemoteForm(provider: .dropbox, displayName: name, clientID: key, clientSecret: secret)
    }

    // MARK: - Validation

    @Test func aCompleteDriveFormHasNoIssues() {
        #expect(AddRemoteFlow.validate(Self.drive()).isEmpty)
    }

    @Test func aCompleteDropboxFormHasNoIssues() {
        #expect(AddRemoteFlow.validate(Self.dropbox()).isEmpty)
    }

    @Test func anEmptyDriveFormNamesEveryMissingField() {
        let issues = AddRemoteFlow.validate(AddRemoteForm(provider: .googleDrive))
        #expect(issues == [
            "Enter a name for this storage.",
            "Enter the client ID.",
            "Enter the client secret.",
        ])
    }

    @Test func anEmptyDropboxFormUsesAppKeyWording() {
        let issues = AddRemoteFlow.validate(AddRemoteForm(provider: .dropbox))
        #expect(issues == [
            "Enter a name for this storage.",
            "Enter the app key.",
            "Enter the app secret.",
        ])
    }

    @Test func whitespaceOnlyCountsAsBlank() {
        let issues = AddRemoteFlow.validate(Self.drive(name: "  ", id: " \n", secret: "\t"))
        #expect(issues == [
            "Enter a name for this storage.",
            "Enter the client ID.",
            "Enter the client secret.",
        ])
    }

    @Test func aDriveClientIDMustEndWithTheGoogleSuffix() {
        let issues = AddRemoteFlow.validate(Self.drive(id: "123456-abc"))
        #expect(issues == ["A Google client ID ends in .apps.googleusercontent.com. Copy the whole ID."])
    }

    @Test func aDropboxAppKeyNeedsNoGoogleSuffix() {
        #expect(AddRemoteFlow.validate(Self.dropbox(key: "k3y")).isEmpty)
    }

    @Test func pastedValuesWithSurroundingWhitespaceAreAccepted() {
        let form = Self.drive(name: " Work Drive ", id: "  \(Self.googleID)\n", secret: "\(Self.secret)\n")
        #expect(AddRemoteFlow.validate(form).isEmpty)
    }

    @Test func spacesInsideTheIDOrSecretAreRejected() {
        let issues = AddRemoteFlow.validate(Self.drive(id: "123 456.apps.googleusercontent.com", secret: "two words"))
        #expect(issues == [
            "The client ID can't contain spaces.",
            "The client secret can't contain spaces.",
        ])
    }

    @Test func aNameIsLimitedInLength() {
        let limit = AddRemoteFlow.maxNameLength
        #expect(AddRemoteFlow.validate(Self.drive(name: String(repeating: "a", count: limit))).isEmpty)
        #expect(AddRemoteFlow.validate(Self.drive(name: String(repeating: "a", count: limit + 1)))
            == ["Use a name of at most \(limit) characters."])
    }

    @Test(arguments: ["Work/Drive", "Work:Drive"])
    func aNameCannotContainPathSeparators(name: String) {
        #expect(AddRemoteFlow.validate(Self.drive(name: name)) == ["A name can't contain / or :."])
    }

    @Test(arguments: [".hidden", ".", ".."])
    func aNameCannotStartWithADot(name: String) {
        #expect(AddRemoteFlow.validate(Self.drive(name: name)) == ["A name can't start with a dot."])
    }

    @Test func aNameCannotContainControlCharacters() {
        #expect(AddRemoteFlow.validate(Self.drive(name: "Work\u{0}Drive")) == ["A name can't contain control characters."])
    }

    @Test func aNameAlreadyInUseIsRejectedIgnoringCase() {
        let issues = AddRemoteFlow.validate(Self.drive(name: "work drive"), existingNames: ["Photos", "Work Drive"])
        #expect(issues == ["You already have storage called “work drive”. Choose another name."])
        #expect(AddRemoteFlow.validate(Self.drive(), existingNames: ["Photos"]).isEmpty)
    }

    @Test(arguments: [ProviderKind.local, .sftp])
    func providersWithoutAFormAreRejected(provider: ProviderKind) {
        let form = AddRemoteForm(provider: provider, displayName: "X", clientID: "a", clientSecret: "b")
        #expect(AddRemoteFlow.validate(form) == ["This kind of storage can't be added here."])
        #expect(AddRemoteFlow.newRemote(from: form) == nil)
    }

    @Test func noIssueEverQuotesTheSecretOrTheID() {
        let leaky = "S3CRET VALUE"
        let forms = [
            Self.drive(id: "leaky id", secret: leaky),
            Self.drive(id: "leaky-id-without-suffix", secret: leaky),
            Self.dropbox(key: "leaky id", secret: leaky),
        ]
        for form in forms {
            for issue in AddRemoteFlow.validate(form) {
                #expect(!issue.contains("S3CRET"))
                #expect(!issue.contains("leaky"))
            }
        }
    }

    // MARK: - Conversion

    @Test func aDriveFormBecomesATrimmedGoogleDriveRemote() {
        let form = Self.drive(name: " Work Drive ", id: " \(Self.googleID)\n", secret: "\(Self.secret)\n")
        #expect(AddRemoteFlow.newRemote(from: form)
            == .googleDrive(displayName: "Work Drive", clientID: Self.googleID, clientSecret: Self.secret))
    }

    @Test func aDropboxFormBecomesADropboxRemote() {
        #expect(AddRemoteFlow.newRemote(from: Self.dropbox())
            == .dropbox(displayName: "Team Box", appKey: "abc123key", appSecret: "dbx-secret"))
    }

    @Test func anInvalidFormGivesNoRemote() {
        #expect(AddRemoteFlow.newRemote(from: Self.drive(id: "no-suffix")) == nil)
        #expect(AddRemoteFlow.newRemote(from: AddRemoteForm(provider: .dropbox)) == nil)
    }

    // MARK: - Starting

    @Test func startingAValidFormGoesToSigningIn() {
        #expect(AddRemoteFlow.start(Self.drive()) == .signingIn(.starting))
    }

    @Test func startingAnInvalidFormStaysEditingWithItsIssues() {
        #expect(AddRemoteFlow.start(Self.drive(id: "x")) == .editing(issues: AddRemoteFlow.validate(Self.drive(id: "x"))))
        #expect(AddRemoteFlow.start(Self.drive(), existingNames: ["Work Drive"])
            == .editing(issues: ["You already have storage called “Work Drive”. Choose another name."]))
    }

    // MARK: - Progress reducer

    @Test func progressMovesThroughTheSignInSteps() {
        let url = URL(string: "http://127.0.0.1:53682/auth?state=abc")!
        var state = AddRemoteFlow.start(Self.drive())
        state = AddRemoteFlow.reduce(state, progress: .openBrowser(url))
        #expect(state == .signingIn(.openBrowser(url), browserURL: url))
        state = AddRemoteFlow.reduce(state, progress: .waitingForBrowser)
        #expect(state == .signingIn(.waitingForBrowser, browserURL: url))
        state = AddRemoteFlow.reduce(state, progress: .saving)
        #expect(state == .signingIn(.saving))
        state = AddRemoteFlow.reduce(state, progress: .finished(Self.record))
        #expect(state == .done(Self.record))
    }

    /// rclone sends the address once and goes straight on to waiting (`RemoteStore` yields `.openBrowser(url)` then
    /// `.waitingForBrowser`), so the waiting state must still hold it, or *Open the browser again* has nothing to open.
    @Test func theSignInAddressIsKeptWhileWaitingForTheBrowser() {
        let url = URL(string: "http://127.0.0.1:53682/auth?state=abc")!
        var state = AddRemoteFlow.reduce(AddRemoteFlow.start(Self.drive()), progress: .starting)
        #expect(AddRemoteFlow.openBrowserAgainURL(state) == nil)
        state = AddRemoteFlow.reduce(state, progress: .openBrowser(url))
        #expect(AddRemoteFlow.openBrowserAgainURL(state) == url)
        state = AddRemoteFlow.reduce(state, progress: .waitingForBrowser)
        #expect(AddRemoteFlow.progressText(.waitingForBrowser) == "Waiting for you to finish in the browser")
        #expect(AddRemoteFlow.openBrowserAgainURL(state) == url)
        state = AddRemoteFlow.reduce(state, progress: .saving)
        #expect(AddRemoteFlow.openBrowserAgainURL(state) == nil)   // the browser part is over
    }

    @Test func cancellingOrTimingOutClearsTheSignInAddress() {
        let url = URL(string: "http://127.0.0.1:53682/auth?state=abc")!
        let waiting = AddRemoteFlow.reduce(AddRemoteFlow.reduce(.signingIn(.starting), progress: .openBrowser(url)),
                                           progress: .waitingForBrowser)
        #expect(AddRemoteFlow.openBrowserAgainURL(waiting) == url)
        let cancelled = AddRemoteFlow.reduce(waiting, error: CancellationError())
        #expect(cancelled == .editing(issues: []))
        #expect(AddRemoteFlow.openBrowserAgainURL(cancelled) == nil)
        let timedOut = AddRemoteFlow.reduce(waiting, error: RemoteStoreError.browserTimedOut)
        #expect(timedOut == .failed("Sign-in timed out"))
        #expect(AddRemoteFlow.openBrowserAgainURL(timedOut) == nil)
        #expect(AddRemoteFlow.openBrowserAgainURL(AddRemoteFlow.streamEnded(waiting)) == nil)
        // The next sign-in starts without the old address.
        #expect(AddRemoteFlow.openBrowserAgainURL(AddRemoteFlow.start(Self.drive())) == nil)
    }

    @Test func progressFromEditingStartsSigningIn() {
        #expect(AddRemoteFlow.reduce(.editing(issues: []), progress: .starting) == .signingIn(.starting))
    }

    @Test func doneAndFailedIgnoreLateProgress() {
        #expect(AddRemoteFlow.reduce(.done(Self.record), progress: .saving) == .done(Self.record))
        #expect(AddRemoteFlow.reduce(.failed("x"), progress: .waitingForBrowser) == .failed("x"))
    }

    @Test func aStoreErrorFailsWithItsFixedMessage() {
        let state = AddRemoteFlow.reduce(.signingIn(.waitingForBrowser), error: RemoteStoreError.browserTimedOut)
        #expect(state == .failed("Sign-in timed out"))
    }

    @Test func cancellingReturnsToTheFormWithoutIssues() {
        #expect(AddRemoteFlow.reduce(.signingIn(.waitingForBrowser), error: CancellationError()) == .editing(issues: []))
    }

    @Test func anUnknownErrorGetsAGenericMessageThatQuotesNothing() {
        struct Leaky: Error, CustomStringConvertible { var description: String { "token=abc123 secret" } }
        let state = AddRemoteFlow.reduce(.signingIn(.saving), error: Leaky())
        #expect(state == .failed(AddRemoteFlow.genericFailureMessage))
        #expect(!AddRemoteFlow.genericFailureMessage.contains("abc123"))
    }

    @Test func anErrorAfterDoneIsIgnored() {
        #expect(AddRemoteFlow.reduce(.done(Self.record), error: RemoteStoreError.oauthPortBusy) == .done(Self.record))
    }

    @Test func aStreamThatEndsWithoutFinishingFails() {
        #expect(AddRemoteFlow.streamEnded(.signingIn(.saving)) == .failed(AddRemoteFlow.genericFailureMessage))
        #expect(AddRemoteFlow.streamEnded(.done(Self.record)) == .done(Self.record))
        #expect(AddRemoteFlow.streamEnded(.editing(issues: [])) == .editing(issues: []))
    }

    // MARK: - Error messages

    @Test func portBusyAndTimeoutReadAsSpecified() {
        #expect(AddRemoteFlow.message(for: .oauthPortBusy) == "Another sign-in is still open")
        #expect(AddRemoteFlow.message(for: .browserTimedOut) == "Sign-in timed out")
    }

    @Test func everyStoreErrorHasAFixedMessage() {
        #expect(AddRemoteFlow.message(for: .invalidInput("x"))
            == "Some of the details weren't accepted. Check the name, ID and secret, then try again.")
        #expect(AddRemoteFlow.message(for: .providerRejected("invalid_client"))
            == "The sign-in was turned down. Check the ID and secret, and that your account may use this app.")
        #expect(AddRemoteFlow.message(for: .configPasswordUnavailable)
            == "FlashDrive can't unlock its saved sign-ins. Allow access when macOS asks, then try again.")
        #expect(AddRemoteFlow.message(for: .rcloneFailed(exitCode: 1, summary: "x"))
            == "rclone stopped before the storage was saved. Try again.")
        #expect(AddRemoteFlow.message(for: .notFound("work")) == "This storage isn't set up in FlashDrive any more.")
    }

    @Test func noMessageQuotesRcloneOutputOrSecrets() {
        let leak = "client_secret=GOCSPX-leak token={\"access_token\":\"ya29\"}"
        let errors: [RemoteStoreError] = [
            .invalidInput(leak), .oauthPortBusy, .browserTimedOut, .providerRejected(leak), .configPasswordUnavailable,
            .rcloneFailed(exitCode: 7, summary: leak), .notFound(leak),
        ]
        for error in errors {
            let text = AddRemoteFlow.message(for: error)
            #expect(!text.contains("GOCSPX"))
            #expect(!text.contains("ya29"))
            #expect(!text.contains("leak"))
            #expect(!text.contains("7"))
        }
    }

    // MARK: - Text for the view

    @Test func fieldLabelsFollowTheProvider() {
        let drive = AddRemoteFlow.fields(for: .googleDrive)
        #expect(drive.idLabel == "Client ID")
        #expect(drive.secretLabel == "Client secret")
        #expect(drive.idPrompt == "…apps.googleusercontent.com")
        let box = AddRemoteFlow.fields(for: .dropbox)
        #expect(box.idLabel == "App key")
        #expect(box.secretLabel == "App secret")
    }

    @Test func progressTextFollowsTheDesign() {
        #expect(AddRemoteFlow.progressText(.starting) == "Starting sign-in…")
        #expect(AddRemoteFlow.progressText(.openBrowser(URL(string: "http://127.0.0.1:53682/auth?state=x")!))
            == "Opening your browser…")
        #expect(AddRemoteFlow.progressText(.waitingForBrowser) == "Waiting for you to finish in the browser")
        #expect(AddRemoteFlow.progressText(.saving) == "Saving")
        #expect(AddRemoteFlow.progressText(.finished(Self.record)) == "Done")
    }

    @Test func progressTextNeverShowsTheAuthURL() {
        let text = AddRemoteFlow.progressText(.openBrowser(URL(string: "http://127.0.0.1:53682/auth?state=nonce")!))
        #expect(!text.contains("127.0.0.1"))
        #expect(!text.contains("nonce"))
    }

    // MARK: - No secret in a description

    @Test func theFormNeverPrintsItsSecret() {
        let form = Self.drive()
        var dumped = ""
        dump(form, to: &dumped)
        for text in [String(describing: form), String(reflecting: form), dumped, "\(form)"] {
            #expect(!text.contains(Self.secret))
            #expect(text.contains(Redactor.mask))
            #expect(text.contains("Work Drive"))
        }
        #expect(!Mirror(reflecting: form).children.contains { "\($0.value)".contains(Self.secret) })
    }

    @Test func aStateHoldingTheFormPrintsNoSecret() {
        struct Holder { var form: AddRemoteForm; var state: AddRemoteFlowState }
        var dumped = ""
        dump(Holder(form: Self.dropbox(secret: "dbx-leak"), state: .editing(issues: [])), to: &dumped)
        #expect(!dumped.contains("dbx-leak"))
    }

    @Test func doneTextNamesTheNewStorage() {
        #expect(AddRemoteFlow.doneText(Self.record) == "Work Drive is ready. Mount it now?")
    }
}

/// The developer aid (§9 S9b part 4): with `--dev-local-storage`, Add storage also offers a local folder, so the
/// owner can see a drive in Finder before any Google setup. Without the argument it is not offered at all.
struct AddRemoteLocalFolderTests {
    static let folder = URL(fileURLWithPath: "/Users/tester/Test Data", isDirectory: true)

    @Test func theLocalFolderIsOfferedOnlyWithTheArgument() {
        #expect(AddRemoteFlow.providers(arguments: ["FlashDrive"]) == [.googleDrive, .dropbox])
        #expect(AddRemoteFlow.providers(arguments: ["FlashDrive", "--dev-local-storage"]) == [.googleDrive, .dropbox, .local])
        #expect(AddRemoteFlow.devLocalStorageArgument == "--dev-local-storage")
        #expect(AddRemoteFlow.providerLabel(.local) == "Local folder (testing)")
        #expect(AddRemoteFlow.providerLabel(.googleDrive) == "Google Drive")
    }

    @Test func aNamedFormWithAFolderBecomesALocalRemote() {
        let form = AddRemoteForm(provider: .local, displayName: "  Test  ")
        #expect(AddRemoteFlow.validateLocal(form, folder: Self.folder, existingNames: []).isEmpty)
        #expect(AddRemoteFlow.newLocalRemote(from: form, folder: Self.folder) == .local(displayName: "Test", path: Self.folder))
        #expect(AddRemoteFlow.startLocal(form, folder: Self.folder) == .signingIn(.starting))
    }

    @Test func itNeedsAFolderAndAUsableName() {
        let form = AddRemoteForm(provider: .local, displayName: "")
        #expect(AddRemoteFlow.validateLocal(form, folder: nil, existingNames: [])
            == ["Enter a name for this storage.", "Choose a folder."])
        #expect(AddRemoteFlow.newLocalRemote(from: form, folder: nil) == nil)
        #expect(AddRemoteFlow.startLocal(form, folder: nil) == .editing(issues: ["Enter a name for this storage.", "Choose a folder."]))
        let taken = AddRemoteForm(provider: .local, displayName: "work")
        #expect(AddRemoteFlow.validateLocal(taken, folder: Self.folder, existingNames: ["Work"])
            == ["You already have storage called “work”. Choose another name."])
    }

    @Test func aCloudFormIsNotALocalOne() {
        let form = AddRemoteForm(provider: .googleDrive, displayName: "Test")
        #expect(AddRemoteFlow.newLocalRemote(from: form, folder: Self.folder) == nil)
    }
}
