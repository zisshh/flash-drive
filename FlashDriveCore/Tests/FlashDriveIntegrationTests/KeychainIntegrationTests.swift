import Foundation
import Testing
@testable import FlashDriveCore

/// I5 (01-architecture.md §8.2): the real `KeychainSecretStore` against the login keychain. Runs only with
/// `FLASHDRIVE_KEYCHAIN=1` (`scripts/integration.sh --keychain`), because it writes to the owner's keychain and may
/// raise a system prompt. It uses a service name unique to this run and deletes its item at the end, so it never
/// touches FlashDrive's real config password item.
@Suite("I5 KeychainSecretStore against the login keychain", .serialized)
struct KeychainIntegrationTests {
    @Test(.requiresKeychain) func writeReadUpdateDelete() throws {
        let store = KeychainSecretStore()
        let service = "com.example.flashdrive.it-i5-\(UUID().uuidString)"
        let account = "i5"
        defer { try? store.delete(service: service, account: account) }

        #expect(try store.read(service: service, account: account) == nil)
        try store.write(Data("first".utf8), service: service, account: account)
        #expect(try store.read(service: service, account: account) == Data("first".utf8))
        try store.write(Data("second".utf8), service: service, account: account)   // update, not a duplicate
        #expect(try store.read(service: service, account: account) == Data("second".utf8))
        try store.delete(service: service, account: account)
        #expect(try store.read(service: service, account: account) == nil)
        try store.delete(service: service, account: account)                         // missing is not an error
    }

    /// The provider and the helper over the real store: what S9 and helper mode do on first launch.
    @Test(.requiresKeychain) func providerAndHelperRoundTrip() throws {
        let store = KeychainSecretStore()
        let service = "com.example.flashdrive.it-i5-\(UUID().uuidString)"
        let provider = ConfigPasswordProvider(store: store, service: service)
        defer { try? provider.reset() }

        let created = try provider.passwordCreatingIfNeeded()
        #expect(try provider.passwordCreatingIfNeeded() == created)
        #expect(try provider.password() == created)
        try provider.reset()
        #expect(try provider.password() == nil)
    }
}
