import Foundation
import Testing
@testable import FlashDriveCore

/// `ConfigPasswordProvider`: the rclone config-encryption password in the Keychain (01 §5.2), against `FakeSecretStore`.
@Suite("ConfigPasswordProvider")
struct ConfigPasswordProviderTests {
    static let service = "com.example.flashdrive.rclone-config"
    static let key = FakeSecretStore.Key(service: service, account: "default")

    @Test func defaultsNameTheDesignItem() {
        #expect(ConfigPasswordProvider.defaultService == Self.service)
        #expect(ConfigPasswordProvider.defaultAccount == "default")
    }

    @Test func createsA32BytePasswordOnFirstUse() throws {
        let store = FakeSecretStore()
        let provider = ConfigPasswordProvider(store: store)
        let password = try provider.passwordCreatingIfNeeded()
        let raw = try #require(Data(base64Encoded: password))
        #expect(raw.count == 32)
        #expect(store.items[Self.key] == Data(password.utf8))
        #expect(store.calls == [.read(service: Self.service, account: "default"),
                                .write(service: Self.service, account: "default")])
    }

    @Test func reusesTheExistingPassword() throws {
        let store = FakeSecretStore(items: [Self.key: Data("existing-password".utf8)])
        let provider = ConfigPasswordProvider(store: store)
        #expect(try provider.passwordCreatingIfNeeded() == "existing-password")
        #expect(try provider.password() == "existing-password")
        #expect(!store.calls.contains(.write(service: Self.service, account: "default")))
    }

    @Test func twoGeneratedPasswordsDiffer() throws {
        let a = try ConfigPasswordProvider(store: FakeSecretStore()).passwordCreatingIfNeeded()
        let b = try ConfigPasswordProvider(store: FakeSecretStore()).passwordCreatingIfNeeded()
        #expect(a != b)
    }

    @Test func passwordIsNilWhenMissing() throws {
        #expect(try ConfigPasswordProvider(store: FakeSecretStore()).password() == nil)
    }

    /// A denied prompt must never be "fixed" by writing a new password: that would lock out every existing <id>.conf.
    @Test func aReadErrorNeverCreatesANewPassword() {
        let store = FakeSecretStore()
        store.setErrors(read: CocoaError(.userCancelled))
        let provider = ConfigPasswordProvider(store: store)
        #expect(throws: CocoaError.self) { try provider.passwordCreatingIfNeeded() }
        #expect(store.calls == [.read(service: Self.service, account: "default")])
    }

    @Test func anEmptyOrUndecodableItemIsCorruptNotMissing() {
        for data in [Data(), Data([0xFF, 0xFE])] {
            let store = FakeSecretStore(items: [Self.key: data])
            let provider = ConfigPasswordProvider(store: store)
            #expect(throws: ConfigPasswordProvider.CorruptPassword.self) { try provider.password() }
            #expect(throws: ConfigPasswordProvider.CorruptPassword.self) { try provider.passwordCreatingIfNeeded() }
            #expect(store.items[Self.key] == data)
        }
    }

    @Test func resetDeletesTheItem() throws {
        let store = FakeSecretStore(items: [Self.key: Data("pw".utf8)])
        try ConfigPasswordProvider(store: store).reset()
        #expect(store.items.isEmpty)
    }

    @Test func customServiceAndAccount() throws {
        let store = FakeSecretStore()
        _ = try ConfigPasswordProvider(store: store, service: "svc", account: "acct").passwordCreatingIfNeeded()
        #expect(store.items[FakeSecretStore.Key(service: "svc", account: "acct")] != nil)
    }
}
