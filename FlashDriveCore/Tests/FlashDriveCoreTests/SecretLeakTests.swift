import Foundation
import Testing
@testable import FlashDriveCore

/// No fixture secret may reach anything S5 records or returns (01 §3.0, §3.3, §5.5; S5 tests). Checked over:
/// every recorded `ProcessSpec.redactedDescription` and child environment value, every `AuthProgress` value, every
/// error, everything written to `remotes.json`, the helper's stderr, and every fixture line once it has been
/// through `AuthOutputParser` or `Redactor` (the only forms in which another slice could ever log it).
/// `RemoteStore` itself has no logger, so there is no other log line to check.
/// The secrets include the `success.txt` section: what `rclone config create` prints on stdout when it succeeds.
@Suite("SecretLeak")
struct SecretLeakTests {
    static let clientSecret = "FIXTURE-SECRET-1"     // also the client_secret in success.txt
    static let appSecret = "FIXTURE-SECRET-4"
    static let configPassword = "FIXTURE-SECRET-PW"
    static let allSecrets = ConfigCreateFixture.secrets + [appSecret, configPassword]

    typealias Harness = RemoteStoreTests.Harness

    /// Collects every observable string of one scenario.
    final class Observed: @unchecked Sendable {
        var texts: [(source: String, text: String)] = []

        func add(_ source: String, _ text: String) { texts.append((source, text)) }

        func add(_ harness: Harness) throws {
            for spec in harness.runner.recorded {
                add("redactedDescription", spec.redactedDescription)
                for (key, value) in spec.environment { add("env \(key)", value) }
            }
            if let index = harness.fs.node(harness.paths.remotesIndex) {
                add("remotes.json", String(decoding: index.data, as: UTF8.self))
            }
        }

        func add(_ consumer: RemoteStoreTests.Consumer) {
            for event in consumer.events {
                add("progress", String(describing: event))
                add("progress", String(reflecting: event))
            }
            if let error = consumer.error { add(error) }
        }

        func add(_ error: any Error) {
            add("error", String(describing: error))
            add("error", String(reflecting: error))
            add("error", error.localizedDescription)
        }

        func expectClean(_ secrets: [String] = SecretLeakTests.allSecrets, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(!texts.isEmpty, sourceLocation: sourceLocation)
            for (source, text) in texts {
                for secret in secrets {
                    #expect(!text.contains(secret), "\(secret) leaked via \(source): \(text)", sourceLocation: sourceLocation)
                }
            }
        }
    }

    static let secretStdout: [String] = {
        (try? ConfigCreateFixture.lines("success")) ?? []
    }()

    static let secretStderr = [
        "2026/11/27 12:00:00 ERROR : token refresh: client_secret = FIXTURE-SECRET-1",
        #"2026/11/27 12:00:00 ERROR : got token = {"access_token":"FIXTURE-SECRET-2","refresh_token":"FIXTURE-SECRET-3"}"#,
        "2026/11/27 12:00:00 ERROR : --password-command stderr: \(PasswordHelper.unavailableMessage)",
    ]

    // MARK: - Sign-in flows

    @Test func driveAddSuccessPrintsTheSecretSectionButNothingKeepsIt() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive")
        h.scriptOAuth("create", FakeRunningProcess(stdout: Self.secretStdout,
                                                   stderr: try ConfigCreateFixture.lines("drive-auth-url"), exitCode: 0))
        let consumer = await RemoteStoreTests.Consumer(h.store.add(RemoteStoreTests.drive)).finished()
        #expect(consumer.error == nil)
        let observed = Observed()
        try observed.add(h)
        observed.add(consumer)
        observed.expectClean()
        // The secret really was on the child's argv: redaction, not absence, is what keeps it out.
        #expect(h.runner.recorded.last?.arguments.contains("client_secret=\(Self.clientSecret)") == true)
    }

    @Test func dropboxAddFailureWithSecretsOnBothStreams() async throws {
        let h = Harness()
        h.scriptEncryptionSet("dropbox")
        h.scriptOAuth("create", FakeRunningProcess(stdout: Self.secretStdout, stderr: Self.secretStderr, exitCode: 1))
        let consumer = await RemoteStoreTests.Consumer(
            h.store.add(.dropbox(displayName: "Dropbox", appKey: "fixturekey", appSecret: Self.appSecret))).finished()
        #expect(consumer.error != nil)
        let observed = Observed()
        try observed.add(h)
        observed.add(consumer)
        observed.expectClean()
    }

    @Test(arguments: ["port-busy", "drive-auth-url"])
    func reconnectOutcomesWithSecretOutput(stderrFixture: String) async throws {
        let h = Harness()
        try h.addRecord(RemoteStoreTests.record())
        let exitCode: Int32 = stderrFixture == "port-busy" ? 1 : 0
        h.scriptOAuth("reconnect", FakeRunningProcess(
            stdout: Self.secretStdout, stderr: try ConfigCreateFixture.lines(stderrFixture) + Self.secretStderr,
            exitCode: exitCode))
        let consumer = await RemoteStoreTests.Consumer(h.store.reconnect("gd")).finished()
        let observed = Observed()
        try observed.add(h)
        observed.add(consumer)
        observed.expectClean()
    }

    @Test func timeoutAndCancelCarryNoSecrets() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive")
        let child = FakeRunningProcess(stdout: Self.secretStdout, stderr: try ConfigCreateFixture.lines("drive-auth-url"))
        h.scriptOAuth("create", child)
        let timedOut = RemoteStoreTests.Consumer(h.store.add(RemoteStoreTests.drive))
        #expect(await eventually { timedOut.events.contains(.waitingForBrowser) })
        #expect(await h.clock.waitForSleepers(1))
        h.clock.advance(by: .seconds(300))
        _ = await timedOut.finished()
        #expect(timedOut.storeError == .browserTimedOut)

        let child2 = FakeRunningProcess(stdout: Self.secretStdout, stderr: try ConfigCreateFixture.lines("drive-auth-url"))
        h.scriptOAuth("create", child2)
        let cancelled = RemoteStoreTests.Consumer(h.store.add(RemoteStoreTests.drive))
        #expect(await eventually { cancelled.events.contains(.waitingForBrowser) })
        cancelled.task.cancel()
        #expect(await eventually { !h.store.isSignInInFlight })

        let observed = Observed()
        try observed.add(h)
        observed.add(timedOut)
        observed.add(cancelled)
        observed.expectClean()
    }

    @Test func invalidInputNeverQuotesTheRejectedValue() async throws {
        let h = Harness()
        let observed = Observed()
        for new in [
            NewRemote.googleDrive(displayName: "Drive", clientID: "id.apps.googleusercontent.com",
                                  clientSecret: "\(Self.clientSecret) with space"),
            NewRemote.dropbox(displayName: "Box", appKey: "k", appSecret: "\(Self.appSecret)\nx"),
            NewRemote.dropbox(displayName: "  ", appKey: "k", appSecret: Self.appSecret),
        ] {
            let consumer = await RemoteStoreTests.Consumer(h.store.add(new)).finished()
            guard case .invalidInput = consumer.storeError else {
                Issue.record("expected invalidInput, got \(String(describing: consumer.error))")
                continue
            }
            observed.add(consumer)
        }
        observed.expectClean()
    }

    // MARK: - Short commands

    @Test func listAndAboutFailuresAreRedacted() async throws {
        let h = Harness()
        try h.addRecord(RemoteStoreTests.record())
        let stderr = Data((Self.secretStdout + Self.secretStderr).joined(separator: "\n").utf8)
        h.runner.on(argsPrefix: ["listremotes"], respond: .result(ProcessResult(exitCode: 1, stdout: Data(), stderr: stderr)))
        h.runner.on(argsPrefix: ["about"], respond: .result(ProcessResult(exitCode: 1, stdout: Data(), stderr: stderr)))
        let observed = Observed()
        for call in [{ _ = try await h.store.list() }, { _ = try await h.store.spaceUsage("gd") }] as [() async throws -> Void] {
            do {
                try await call()
                Issue.record("expected a failure")
            } catch {
                observed.add(error)
            }
        }
        // Each secret-bearing line, as the last stderr line, must be masked too.
        for line in Self.secretStdout + Self.secretStderr {
            let result = ProcessResult(exitCode: 1, stderr: Data(line.utf8))
            observed.add(RemoteStore.failure(result, command: "about"))
        }
        try observed.add(h)
        observed.expectClean()
    }

    @Test func encryptionSetFailureIsRedacted() async throws {
        let h = Harness()
        h.scriptEncryptionSet("google_drive", content: nil, code: 1, stderr: Self.secretStderr.reversed())
        let consumer = await RemoteStoreTests.Consumer(h.store.add(RemoteStoreTests.drive)).finished()
        #expect(consumer.error != nil)
        let observed = Observed()
        try observed.add(h)
        observed.add(consumer)
        observed.expectClean()
    }

    // MARK: - Lines, helper

    @Test func everyFixtureLineIsSafeOnceParsedOrRedacted() throws {
        let observed = Observed()
        let lines = try ["success", "drive-auth-url", "port-busy"].flatMap(ConfigCreateFixture.lines) + Self.secretStderr
        for line in lines {
            if let event = AuthOutputParser.parse(line) { observed.add("parser event", String(describing: event)) }
            observed.add("Redactor.redact", Redactor.redact(line))
        }
        observed.expectClean()
    }

    @Test func helperStderrNeverHoldsThePassword() {
        let key = FakeSecretStore.Key(service: ConfigPasswordProvider.defaultService, account: "default")
        let observed = Observed()
        let failing = FakeSecretStore(items: [key: Data(Self.configPassword.utf8)])
        failing.setErrors(read: NSError(domain: NSOSStatusErrorDomain, code: -25_293,
                                        userInfo: [NSLocalizedDescriptionKey: "item \(Self.configPassword)"]))
        for store in [FakeSecretStore(), failing, FakeSecretStore(items: [key: Data(Self.configPassword.utf8)])] {
            var stdout: [String] = []
            _ = PasswordHelper.run(arguments: PasswordHelperTests.args, store: store,
                                   stdout: { stdout.append($0) }, stderr: { observed.add("helper stderr", $0) })
            #expect(stdout.isEmpty || stdout == [Self.configPassword])
        }
        observed.add("message", PasswordHelper.unavailableMessage)
        observed.expectClean()
    }
}
