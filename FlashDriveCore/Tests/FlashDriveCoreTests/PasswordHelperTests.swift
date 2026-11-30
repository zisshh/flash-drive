import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// `PasswordHelper`: the `--rclone-config-password` mode rclone runs as `--password-command` (01 §5.2, F14).
/// stdout carries nothing but the password; stderr carries only a fixed message, because rclone echoes it into its
/// own log (`ERROR : --password-command stderr: …`, verified).
@Suite("PasswordHelper")
struct PasswordHelperTests {
    static let key = FakeSecretStore.Key(service: ConfigPasswordProvider.defaultService, account: "default")
    static let args = ["/Applications/FlashDrive.app/Contents/MacOS/FlashDrive", PasswordHelperFlag.argument]

    final class Output: Sendable {
        private let state = Mutex<(out: [String], err: [String])>(([], []))
        var out: [String] { state.withLock { $0.out } }
        var err: [String] { state.withLock { $0.err } }
        func stdout(_ text: String) { state.withLock { $0.out.append(text) } }
        func stderr(_ text: String) { state.withLock { $0.err.append(text) } }
    }

    func run(_ store: FakeSecretStore, arguments: [String] = PasswordHelperTests.args) -> (Int32, Output) {
        let output = Output()
        let code = PasswordHelper.run(arguments: arguments, store: store, stdout: output.stdout, stderr: output.stderr)
        return (code, output)
    }

    @Test func printsOnlyThePasswordAndExits0() {
        let (code, output) = run(FakeSecretStore(items: [Self.key: Data("s3cret-pw".utf8)]))
        #expect(code == 0)
        #expect(output.out == ["s3cret-pw"])
        #expect(output.err.isEmpty)
    }

    @Test func missingItemExits1WithTheFixedMessage() {
        let (code, output) = run(FakeSecretStore())
        #expect(code == 1)
        #expect(output.out.isEmpty)
        #expect(output.err == [PasswordHelper.unavailableMessage])
    }

    @Test func keychainErrorExits1WithTheSameFixedMessage() {
        let store = FakeSecretStore(items: [Self.key: Data("s3cret-pw".utf8)])
        store.setErrors(read: NSError(domain: NSOSStatusErrorDomain, code: -128,
                                      userInfo: [NSLocalizedDescriptionKey: "detail with s3cret-pw"]))
        let (code, output) = run(store)
        #expect(code == 1)
        #expect(output.out.isEmpty)
        #expect(output.err == [PasswordHelper.unavailableMessage])
    }

    @Test func corruptItemExits1() {
        let (code, output) = run(FakeSecretStore(items: [Self.key: Data()]))
        #expect(code == 1)
        #expect(output.out.isEmpty)
        #expect(output.err == [PasswordHelper.unavailableMessage])
    }

    @Test func neverCreatesOrChangesTheItem() {
        let store = FakeSecretStore()
        _ = run(store)
        #expect(store.calls == [.read(service: ConfigPasswordProvider.defaultService, account: "default")])
        #expect(store.items.isEmpty)
    }

    @Test func withoutTheFlagItIsAUsageErrorAndReadsNothing() {
        let store = FakeSecretStore(items: [Self.key: Data("s3cret-pw".utf8)])
        let (code, output) = run(store, arguments: ["/Applications/FlashDrive.app/Contents/MacOS/FlashDrive"])
        #expect(code == PasswordHelper.usageExitCode)
        #expect(output.out.isEmpty)
        #expect(output.err == [PasswordHelper.usageMessage])
        #expect(store.calls.isEmpty)
    }

    @Test func theFixedMessagesHoldNoKeyMaterial() {
        for message in [PasswordHelper.unavailableMessage, PasswordHelper.usageMessage] {
            #expect(!message.isEmpty)
            #expect(!message.contains("\n"))
            #expect(Redactor.redact(message) == message)
        }
    }

    @Test func theFrozenOverloadIsCallable() {
        var printed: [String] = []
        let code = PasswordHelper.run(arguments: Self.args, store: FakeSecretStore(items: [Self.key: Data("pw".utf8)]),
                                      stdout: { printed.append($0) })
        #expect(code == 0)
        #expect(printed == ["pw"])
    }
}
