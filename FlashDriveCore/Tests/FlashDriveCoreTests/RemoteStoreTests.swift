import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// `RemoteStore` against `FakeProcessRunner`, `FakeFileSystem` and `FakeClock` (01 §3.3, §4.4, §5; S5 tests).
@Suite("RemoteStore")
struct RemoteStoreTests {
    // MARK: - Harness

    static let home = URL(fileURLWithPath: "/Users/tester")
    static let helper = URL(fileURLWithPath: "/Applications/Flash Drive.app/Contents/MacOS/FlashDrive")
    /// The helper path has a space, so rclone's CSV rule needs it quoted (verified, 01 §5.2).
    static let passwordCommand = "\"/Applications/Flash Drive.app/Contents/MacOS/FlashDrive\" --rclone-config-password"
    static let encrypted = Data("# Encrypted rclone configuration File\n\nRCLONE_ENCRYPT_V0:\nq83vEjRWeJA=\n".utf8)
    static let drive = NewRemote.googleDrive(displayName: "Google Drive",
                                             clientID: "123456789012-fixture.apps.googleusercontent.com",
                                             clientSecret: "FIXTURE-SECRET-1")

    final class Harness: Sendable {
        let runner = FakeProcessRunner()
        let fs = FakeFileSystem()
        let clock = FakeClock()
        let locator = FakeRcloneLocator()
        let paths = AppPaths.standard(home: RemoteStoreTests.home)
        let store: RemoteStore

        init(signInTimeout: Duration = .seconds(300)) {
            store = RemoteStore(runner: runner, locator: locator, paths: paths, fs: fs,
                                helperExecutable: RemoteStoreTests.helper, clock: clock, signInTimeout: signInTimeout)
        }

        var rclone: URL { FakeRcloneLocator.official.url }
        func conf(_ id: RemoteID) -> URL { paths.configFile(for: id) }

        /// `config encryption set` that writes `content` to `<id>.conf` (as rclone does) and exits `code`.
        func scriptEncryptionSet(_ id: RemoteID, content: Data? = RemoteStoreTests.encrypted, code: Int32 = 0,
                                 stdout: [String] = [], stderr: [String] = []) {
            let fs = fs
            let url = conf(id)
            runner.on(argsPrefix: ["config", "encryption", "set"], respond: .process {
                if let content { fs.writeFileUnchecked(content, to: url) }
                return FakeRunningProcess(stdout: stdout, stderr: stderr, exitCode: code)
            })
        }

        /// `config create` / `config reconnect` handing out `child`.
        func scriptOAuth(_ verb: String, _ child: FakeRunningProcess) {
            runner.on(argsPrefix: ["config", verb], once: true, respond: .process { child })
        }

        func addRecord(_ record: RemoteRecord, conf hasConf: Bool = true) throws {
            var records = try RemoteIndex(file: paths.remotesIndex, fs: fs).load()
            records.append(record)
            try RemoteIndex(file: paths.remotesIndex, fs: fs).save(records)
            if hasConf { fs.addFile(conf(record.id), data: RemoteStoreTests.encrypted) }
        }

        func index() throws -> [RemoteRecord] { try RemoteIndex(file: paths.remotesIndex, fs: fs).load() }
    }

    /// Consumes a stream in the background, recording each value and the final error.
    final class Recorder: Sendable {
        private let state = Mutex<(events: [AuthProgress], error: (any Error)?)>(([], nil))
        var events: [AuthProgress] { state.withLock { $0.events } }
        var error: (any Error)? { state.withLock { $0.error } }
        func append(_ event: AuthProgress) { state.withLock { $0.events.append(event) } }
        func fail(_ error: any Error) { state.withLock { $0.error = error } }
    }

    final class Consumer: Sendable {
        private let recorder = Recorder()
        let task: Task<Void, Never>

        init(_ stream: AsyncThrowingStream<AuthProgress, any Error>) {
            let recorder = recorder
            task = Task {
                do {
                    for try await event in stream { recorder.append(event) }
                } catch {
                    recorder.fail(error)
                }
            }
        }

        var events: [AuthProgress] { recorder.events }
        var error: (any Error)? { recorder.error }
        var storeError: RemoteStoreError? { error as? RemoteStoreError }

        func finished() async -> Self {
            await task.value
            return self
        }
    }

    static func record(_ id: RemoteID = "gd", _ name: String = "Google Drive", _ provider: ProviderKind = .googleDrive)
        -> RemoteRecord {
        RemoteRecord(id: id, displayName: name, provider: provider, autoMount: true, createdAt: FakeClock.epoch)
    }

    static var authURL: URL { URL(string: ConfigCreateFixture.authURL)! }   // swiftlint:disable:this force_unwrapping

    // MARK: - Add: argv, order, environment

    @Test func driveAddRunsEncryptionSetThenCreateOnTheSamePath() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive")
        let child = FakeRunningProcess(stdout: try ConfigCreateFixture.lines("success"),
                                       stderr: try ConfigCreateFixture.lines("drive-auth-url"), exitCode: 0)
        h.scriptOAuth("create", child)

        let consumer = await Consumer(h.store.add(Self.drive)).finished()
        #expect(consumer.error == nil)
        let conf = h.conf("google_drive").path
        let specs = h.runner.recorded
        try #require(specs.count == 2)
        #expect(specs[0].executable == h.rclone)
        #expect(specs[0].arguments == ["config", "encryption", "set", "--config", conf,
                                       "--password-command", Self.passwordCommand, "--ask-password=false"])
        #expect(specs[1].arguments == [
            "config", "create", "google_drive", "drive",
            "client_id=123456789012-fixture.apps.googleusercontent.com", "client_secret=FIXTURE-SECRET-1", "scope=drive",
            "--config", conf, "--password-command", Self.passwordCommand, "--ask-password=false",
        ])
        let record = RemoteRecord(id: "google_drive", displayName: "Google Drive", provider: .googleDrive,
                                  autoMount: true, createdAt: FakeClock.epoch)
        #expect(consumer.events == [.starting, .openBrowser(Self.authURL), .waitingForBrowser, .saving, .finished(record)])
        #expect(try h.index() == [record])
        #expect(record.rootPath == nil)   // Drive and Dropbox mount the remote root
        #expect(h.fs.exists(h.conf("google_drive")))
    }

    @Test func childEnvironmentIsBuiltFromScratchWithoutAnyPassword() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive")
        h.scriptOAuth("create", FakeRunningProcess(exitCode: 0))
        _ = await Consumer(h.store.add(Self.drive)).finished()
        for spec in h.runner.recorded {
            #expect(spec.environment == [
                "HOME": "/Users/tester", "LANG": "en_US.UTF-8", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "TMPDIR": FileManager.default.temporaryDirectory.path,
            ])
            #expect(!spec.arguments.contains { $0.contains("RCLONE_CONFIG_PASS") })
        }
    }

    @Test func dropboxArgv() async throws {
        let h = Harness()
        h.scriptEncryptionSet("dropbox")
        h.scriptOAuth("create", FakeRunningProcess(exitCode: 0))
        let consumer = await Consumer(h.store.add(.dropbox(displayName: "Dropbox", appKey: "fixturekey",
                                                           appSecret: "FIXTURE-SECRET-4"))).finished()
        #expect(consumer.error == nil)
        #expect(h.runner.recorded.last?.arguments == [
            "config", "create", "dropbox", "dropbox", "client_id=fixturekey", "client_secret=FIXTURE-SECRET-4",
            "--config", h.conf("dropbox").path, "--password-command", Self.passwordCommand, "--ask-password=false",
        ])
        #expect(try h.index().map(\.provider) == [.dropbox])
    }

    /// A named `local` remote has no root option (verified: `fd1:` is rclone's working directory), so the path is
    /// kept as the remote's `description`, inside the encrypted file; `listremotes --long` shows it.
    @Test func localArgvKeepsThePathAsTheDescription() async throws {
        let h = Harness()
        h.scriptEncryptionSet("scratch")
        h.scriptOAuth("create", FakeRunningProcess(exitCode: 0))
        let path = URL(fileURLWithPath: "/tmp/fd it/src")
        let consumer = await Consumer(h.store.add(.local(displayName: "Scratch", path: path))).finished()
        #expect(consumer.error == nil)
        #expect(h.runner.recorded.last?.arguments == [
            "config", "create", "scratch", "local", "description=/tmp/fd it/src",
            "--config", h.conf("scratch").path, "--password-command", Self.passwordCommand, "--ask-password=false",
        ])
        var record = Self.record("scratch", "Scratch", .local)
        record.rootPath = "/tmp/fd it/src"
        #expect(consumer.events == [.starting, .saving, .finished(record)])
        #expect(try h.index() == [record])
    }

    @Test func helperPathWithoutSpacesIsNotQuoted() async throws {
        let h = Harness()
        let store = RemoteStore(runner: h.runner, locator: h.locator, paths: h.paths, fs: h.fs,
                                helperExecutable: URL(fileURLWithPath: "/Applications/FlashDrive.app/Contents/MacOS/FlashDrive"),
                                clock: h.clock)
        h.scriptEncryptionSet("google_drive")
        h.scriptOAuth("create", FakeRunningProcess(exitCode: 0))
        _ = await Consumer(store.add(Self.drive)).finished()
        #expect(h.runner.recorded.first?.arguments.contains(
            "/Applications/FlashDrive.app/Contents/MacOS/FlashDrive --rclone-config-password") == true)
    }

    // MARK: - Add: encryption set is a hard gate (no plaintext window)

    @Test func encryptionSetFailureStopsEverything() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive", content: nil, code: 2, stderr: ["Error: something broke"])
        let consumer = await Consumer(h.store.add(Self.drive)).finished()
        guard case .rcloneFailed(exitCode: 2, _) = consumer.storeError else {
            Issue.record("expected rcloneFailed(2), got \(String(describing: consumer.error))")
            return
        }
        #expect(h.runner.recorded.count == 1)
        #expect(consumer.events == [.starting])
        #expect(!h.fs.exists(h.conf("google_drive")))
        #expect(try h.index().isEmpty)
    }

    /// Verified on rclone v1.76.0: with a failing helper, `config encryption set` still exits 0 and leaves an
    /// EMPTY, unencrypted file. `config create` into it would write plaintext, so the store must check the file.
    /// The "password command failed" line goes to **stdout**; stderr has only the two ERROR lines (verified).
    @Test(arguments: [true, false])
    func encryptionSetThatExits0WithAFailedHelperIsConfigPasswordUnavailable(withStdoutLine: Bool) async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive", content: Data(), code: 0, stdout: withStdoutLine ? [
            "Failed to read new password with --password-command: password command failed: exit status 1",
        ] : [], stderr: [
            "2026/11/27 14:41:42 ERROR : Using --password-command returned: exit status 1",
            "2026/11/27 14:41:42 ERROR : --password-command stderr: \(PasswordHelper.unavailableMessage)",
        ])
        let consumer = await Consumer(h.store.add(Self.drive)).finished()
        #expect(consumer.storeError == .configPasswordUnavailable)
        #expect(h.runner.recorded.count == 1)
        #expect(!h.fs.exists(h.conf("google_drive")))
    }

    /// `remotes.json` keeps whole seconds (ISO 8601), so the record `.finished` hands out must too: otherwise the
    /// next `list()` returns a record that is not equal to it (found by I2 with the real clock).
    @Test func theFinishedRecordEqualsTheStoredOneWithASubsecondClock() async throws {
        let h = Harness()
        h.clock.advance(by: .milliseconds(1_250))
        h.scriptEncryptionSet("google_drive")
        h.scriptOAuth("create", FakeRunningProcess(exitCode: 0))
        let consumer = await Consumer(h.store.add(Self.drive)).finished()
        guard case .finished(let record)? = consumer.events.last else {
            Issue.record("no .finished: \(consumer.events)")
            return
        }
        #expect(record.createdAt == FakeClock.epoch.addingTimeInterval(1))
        #expect(try h.index() == [record])
    }

    @Test func encryptionSetThatLeavesAPlaintextFileIsRefused() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive", content: Data("[x]\ntype = local\n".utf8))
        let consumer = await Consumer(h.store.add(Self.drive)).finished()
        guard case .rcloneFailed(exitCode: 0, let summary) = consumer.storeError else {
            Issue.record("expected rcloneFailed(0), got \(String(describing: consumer.error))")
            return
        }
        #expect(summary.contains("not encrypted"))
        #expect(h.runner.recorded.count == 1)
        #expect(!h.fs.exists(h.conf("google_drive")))
    }

    // MARK: - Add: failures of the OAuth child

    @Test func portBusyMapsToOauthPortBusyAndDeletesTheFile() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive")
        h.scriptOAuth("create", FakeRunningProcess(stderr: try ConfigCreateFixture.lines("port-busy"), exitCode: 1))
        let consumer = await Consumer(h.store.add(Self.drive)).finished()
        #expect(consumer.storeError == .oauthPortBusy)
        #expect(!h.fs.exists(h.conf("google_drive")))
        #expect(try h.index().isEmpty)
    }

    @Test func providerRejectionCarriesTheCode() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive")
        h.scriptOAuth("create", FakeRunningProcess(stderr: [#"CRITICAL: oauth2: "invalid_client" "Unauthorized""#], exitCode: 1))
        let consumer = await Consumer(h.store.add(Self.drive)).finished()
        #expect(consumer.storeError == .providerRejected("invalid_client"))
        #expect(!h.fs.exists(h.conf("google_drive")))
    }

    @Test func otherCreateFailuresNeverQuoteRcloneOutput() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive")
        h.scriptOAuth("create", FakeRunningProcess(stdout: ["[google_drive]", "client_secret = FIXTURE-SECRET-1"],
                                                   stderr: ["CRITICAL: something odd FIXTURE-SECRET-2"], exitCode: 3))
        let consumer = await Consumer(h.store.add(Self.drive)).finished()
        #expect(consumer.storeError == .rcloneFailed(exitCode: 3, summary: "rclone config create exited with code 3"))
        #expect(!h.fs.exists(h.conf("google_drive")))
    }

    @Test func passwordFailureDuringCreate() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive")
        h.scriptOAuth("create", FakeRunningProcess(stderr: [
            #"CRITICAL: Failed to load config file "/x": password command failed: exit status 1"#], exitCode: 1))
        let consumer = await Consumer(h.store.add(Self.drive)).finished()
        #expect(consumer.storeError == .configPasswordUnavailable)
    }

    @Test func rcloneThatCannotBeLocatedFailsBeforeAnyChild() async throws {
        let h = Harness()
        h.locator.setResult(.failure(.notFound(searched: [URL(fileURLWithPath: "/usr/local/bin/rclone")])))
        let consumer = await Consumer(h.store.add(Self.drive)).finished()
        #expect(consumer.storeError == .rcloneFailed(exitCode: -1, summary: "rclone was not found"))
        #expect(h.runner.recorded.isEmpty)
    }

    @Test func aHomebrewRcloneIsGoodEnoughForConfigCommands() async throws {
        let h = Harness()
        let brew = URL(fileURLWithPath: "/opt/homebrew/bin/rclone")
        h.locator.setResult(.failure(.homebrewBuild(brew)))
        h.scriptEncryptionSet("google_drive")
        h.scriptOAuth("create", FakeRunningProcess(exitCode: 0))
        let consumer = await Consumer(h.store.add(Self.drive)).finished()
        #expect(consumer.error == nil)
        #expect(h.runner.recorded.allSatisfy { $0.executable == brew })
    }

    @Test func launchFailureIsRcloneFailed() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive")
        h.runner.on(argsPrefix: ["config", "create"], respond: .failure(.executableMissing(h.rclone)))
        let consumer = await Consumer(h.store.add(Self.drive)).finished()
        #expect(consumer.storeError == .rcloneFailed(exitCode: -1, summary: "rclone could not be started"))
        #expect(!h.fs.exists(h.conf("google_drive")))
    }

    @Test(arguments: [
        NewRemote.googleDrive(displayName: "  ", clientID: "x.apps.googleusercontent.com", clientSecret: "s"),
        NewRemote.googleDrive(displayName: "Drive", clientID: "", clientSecret: "s"),
        NewRemote.googleDrive(displayName: "Drive", clientID: "x.apps.googleusercontent.com", clientSecret: " \n"),
        NewRemote.googleDrive(displayName: "Drive", clientID: "x y", clientSecret: "s"),
        NewRemote.dropbox(displayName: "Box", appKey: "k", appSecret: "a\nb"),
        NewRemote.dropbox(displayName: "Line\nbreak", appKey: "k", appSecret: "s"),
        NewRemote.local(displayName: "Local", path: URL(string: "https://example.com/x")!),   // swiftlint:disable:this force_unwrapping
    ])
    func invalidInputLaunchesNothing(new: NewRemote) async throws {
        let h = Harness()
        let consumer = await Consumer(h.store.add(new)).finished()
        guard case .invalidInput = consumer.storeError else {
            Issue.record("expected invalidInput, got \(String(describing: consumer.error))")
            return
        }
        #expect(h.runner.recorded.isEmpty)
        #expect(consumer.events.isEmpty)
    }

    @Test func credentialsAndNameAreTrimmed() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive")
        h.scriptOAuth("create", FakeRunningProcess(exitCode: 0))
        let new = NewRemote.googleDrive(displayName: " Google Drive \n", clientID: " id.apps.googleusercontent.com\n",
                                        clientSecret: "\tFIXTURE-SECRET-1 ")
        _ = await Consumer(h.store.add(new)).finished()
        let args = try #require(h.runner.recorded.last?.arguments)
        #expect(args.contains("client_id=id.apps.googleusercontent.com"))
        #expect(args.contains("client_secret=FIXTURE-SECRET-1"))
        #expect(try h.index().first?.displayName == "Google Drive")
    }

    // MARK: - Slugs

    @Test func slugIsUniqueAgainstTheIndexAndStrayConfigFiles() async throws {
        let h = Harness()
        try h.addRecord(Self.record("google_drive"))
        h.fs.addFile(h.conf("google_drive_2"), data: Self.encrypted)   // left behind, not in the index
        h.scriptEncryptionSet("google_drive_3")
        h.scriptOAuth("create", FakeRunningProcess(exitCode: 0))
        let consumer = await Consumer(h.store.add(Self.drive)).finished()
        #expect(consumer.error == nil)
        #expect(try h.index().map(\.id) == ["google_drive", "google_drive_3"])
    }

    @Test func renameChangesOnlyTheDisplayName() async throws {
        let h = Harness()
        try h.addRecord(Self.record("gd", "Google Drive"))
        try await h.store.rename("gd", displayName: "  Work Drive ")
        #expect(try h.index() == [RemoteRecord(id: "gd", displayName: "Work Drive", provider: .googleDrive,
                                               autoMount: true, createdAt: FakeClock.epoch)])
        #expect(h.fs.exists(h.conf("gd")))
        #expect(h.runner.recorded.isEmpty)
    }

    @Test func renameErrors() async throws {
        let h = Harness()
        try h.addRecord(Self.record("gd"))
        await #expect(throws: RemoteStoreError.notFound("nope")) { try await h.store.rename("nope", displayName: "X") }
        await #expect(throws: RemoteStoreError.self) { try await h.store.rename("gd", displayName: " ") }
        #expect(try h.index().first?.displayName == "Google Drive")
    }
}

extension RemoteStoreTests {
    // MARK: - Reconnect

    @Test func reconnectArgvHasAskPasswordFalseAndAutoConfirm() async throws {
        let h = Harness()
        let record = Self.record()
        try h.addRecord(record)
        h.scriptOAuth("reconnect", FakeRunningProcess(stdout: try ConfigCreateFixture.lines("success"),
                                                      stderr: try ConfigCreateFixture.lines("drive-auth-url"), exitCode: 0))
        let consumer = await Consumer(h.store.reconnect("gd")).finished()
        #expect(consumer.error == nil)
        #expect(h.runner.recorded.map(\.arguments) == [[
            "config", "reconnect", "gd:", "--config", h.conf("gd").path,
            "--password-command", Self.passwordCommand, "--ask-password=false", "--auto-confirm",
        ]])
        #expect(consumer.events == [.starting, .openBrowser(Self.authURL), .waitingForBrowser, .saving, .finished(record)])
        #expect(try h.index() == [record])
    }

    @Test func reconnectUnknownRemote() async throws {
        let h = Harness()
        #expect(await Consumer(h.store.reconnect("nope")).finished().storeError == .notFound("nope"))
        try h.addRecord(Self.record("gd"), conf: false)
        #expect(await Consumer(h.store.reconnect("gd")).finished().storeError == .notFound("gd"))
        #expect(h.runner.recorded.isEmpty)
    }

    @Test func failedReconnectKeepsTheConfigFile() async throws {
        let h = Harness()
        try h.addRecord(Self.record())
        h.scriptOAuth("reconnect", FakeRunningProcess(stderr: try ConfigCreateFixture.lines("port-busy"), exitCode: 1))
        #expect(await Consumer(h.store.reconnect("gd")).finished().storeError == .oauthPortBusy)
        #expect(h.fs.exists(h.conf("gd")))
        #expect(try h.index().count == 1)
    }

    // MARK: - Single flight, cancel, timeout (08 D2)

    @Test func aSecondSignInWhileOneRunsFailsAtOnceAndLaunchesNothing() async throws {
        let h = Harness()
        try h.addRecord(Self.record())
        h.scriptEncryptionSet("google_drive")
        let child = FakeRunningProcess(stderr: try ConfigCreateFixture.lines("drive-auth-url"))
        h.scriptOAuth("create", child)
        let first = Consumer(h.store.add(Self.drive))
        #expect(await eventually { first.events.contains(.waitingForBrowser) })
        #expect(h.store.isSignInInFlight)
        let launchedBefore = h.runner.recorded.count

        let second = await Consumer(h.store.add(.dropbox(displayName: "Box", appKey: "k", appSecret: "s"))).finished()
        let third = await Consumer(h.store.reconnect("gd")).finished()
        #expect(second.storeError == .oauthPortBusy)
        #expect(third.storeError == .oauthPortBusy)
        #expect(second.events.isEmpty && third.events.isEmpty)
        #expect(h.runner.recorded.count == launchedBefore)

        child.exit(0)
        _ = await first.finished()
        #expect(first.error == nil)
        #expect(await eventually { !h.store.isSignInInFlight })
        h.scriptOAuth("reconnect", FakeRunningProcess(exitCode: 0))
        #expect(await Consumer(h.store.reconnect("gd")).finished().error == nil)
    }

    @Test func cancellingAddSendsSIGTERMAndDeletesTheHalfWrittenFile() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive")
        let child = FakeRunningProcess(stderr: try ConfigCreateFixture.lines("drive-auth-url"))
        h.scriptOAuth("create", child)
        let consumer = Consumer(h.store.add(Self.drive))
        #expect(await eventually { consumer.events.contains(.waitingForBrowser) })
        #expect(h.fs.exists(h.conf("google_drive")))

        consumer.task.cancel()
        #expect(await eventually { child.receivedSignals == [.terminate] })
        #expect(await eventually { !h.fs.exists(h.conf("google_drive")) && !h.store.isSignInInFlight })
        #expect(try h.index().isEmpty)
        #expect(!consumer.events.contains { if case .finished = $0 { true } else { false } })
    }

    @Test func cancellingReconnectSendsSIGTERMAndKeepsTheFile() async throws {
        let h = Harness()
        try h.addRecord(Self.record())
        let child = FakeRunningProcess(stderr: try ConfigCreateFixture.lines("drive-auth-url"))
        h.scriptOAuth("reconnect", child)
        let consumer = Consumer(h.store.reconnect("gd"))
        #expect(await eventually { consumer.events.contains(.waitingForBrowser) })
        consumer.task.cancel()
        #expect(await eventually { child.receivedSignals == [.terminate] && !h.store.isSignInInFlight })
        #expect(h.fs.exists(h.conf("gd")))
        #expect(try h.index().count == 1)
    }

    @Test func timeoutSendsSIGTERMDeletesTheFileAndReportsBrowserTimedOut() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive")
        let child = FakeRunningProcess(stderr: try ConfigCreateFixture.lines("drive-auth-url"))
        h.scriptOAuth("create", child)
        let consumer = Consumer(h.store.add(Self.drive))
        #expect(await eventually { consumer.events.contains(.waitingForBrowser) })
        #expect(await h.clock.waitForSleepers(1))
        h.clock.advance(by: .seconds(299))
        #expect(child.receivedSignals.isEmpty)
        h.clock.advance(by: .seconds(1))
        _ = await consumer.finished()
        #expect(consumer.storeError == .browserTimedOut)
        #expect(child.receivedSignals == [.terminate])
        #expect(!h.fs.exists(h.conf("google_drive")))
        #expect(h.clock.sleepCalls.first == .seconds(300))
    }

    @Test func aCustomTimeoutAndAStubbornChildGetSIGKILLAfterTheGrace() async throws {
        let h = Harness(signInTimeout: .seconds(5))
        try h.addRecord(Self.record())
        let child = FakeRunningProcess()
        child.setExitOnSignal(.terminate, code: nil)   // ignores SIGTERM
        h.scriptOAuth("reconnect", child)
        let consumer = Consumer(h.store.reconnect("gd"))
        #expect(await eventually { consumer.events == [.starting] })
        #expect(await h.clock.waitForSleepers(1))
        h.clock.advance(by: .seconds(5))
        #expect(await eventually { child.receivedSignals == [.terminate] })
        #expect(await h.clock.waitForSleepers(1))
        h.clock.advance(by: RemoteStore.terminateGrace)
        _ = await consumer.finished()
        #expect(child.receivedSignals == [.terminate, .kill])
        #expect(consumer.storeError == .browserTimedOut)
        #expect(h.fs.exists(h.conf("gd")))
    }
}

/// Polls `condition` (real time, up to `timeout`) while other tasks run.
func eventually(timeout: Duration = .seconds(3), _ condition: @Sendable () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return condition()
}

extension FakeFileSystem {
    /// For scripted children that "write" a file the way rclone would.
    func writeFileUnchecked(_ data: Data, to url: URL) {
        try? writeFile(data, to: url, posixPermissions: 0o600)
    }
}
