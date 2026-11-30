import Foundation

/// The password that encrypts every `remotes/<id>.conf` (rclone config encryption, 01 §5.2): 32 random bytes,
/// base64, kept only in the login Keychain as a generic password (service `com.example.flashdrive.rclone-config`,
/// account `default`). Losing it loses every saved sign-in; rclone has "no way to recover" (F14).
public struct ConfigPasswordProvider: Sendable {
    public static let defaultService = "com.example.flashdrive.rclone-config"
    public static let defaultAccount = "default"

    /// The item exists but is empty or not UTF-8. Reported, never overwritten: a new password would lock out
    /// every existing config file.
    public struct CorruptPassword: Error, Equatable, Sendable {}

    private let store: any SecretStoring
    private let service: String
    private let account: String

    public init(store: any SecretStoring, service: String = ConfigPasswordProvider.defaultService,
                account: String = ConfigPasswordProvider.defaultAccount) {
        self.store = store
        self.service = service
        self.account = account
    }

    /// The stored password, or a new one written to the store if (and only if) the item does not exist.
    /// A read error (for example a denied Keychain prompt) is thrown, never answered by creating a password.
    public func passwordCreatingIfNeeded() throws -> String {
        if let existing = try password() { return existing }
        let created = Self.generate()
        try store.write(Data(created.utf8), service: service, account: account)
        return created
    }

    /// The stored password, or nil if there is no item.
    public func password() throws -> String? {
        guard let data = try store.read(service: service, account: account) else { return nil }
        guard !data.isEmpty, let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            throw CorruptPassword()
        }
        return text
    }

    /// Deletes the item ("Reset sign-ins", F14). The caller deletes the config files it protected.
    public func reset() throws {
        try store.delete(service: service, account: account)
    }

    static func generate() -> String {
        var generator = SystemRandomNumberGenerator()   // arc4random: cryptographically secure on Darwin
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString()
    }
}
