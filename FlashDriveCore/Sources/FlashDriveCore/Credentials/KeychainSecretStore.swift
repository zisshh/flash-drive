import Foundation
import Security

/// A Security framework status other than "not found". Carries the code only: never the item's data.
public struct KeychainError: Error, Equatable, Sendable, CustomStringConvertible {
    public let status: OSStatus

    public init(status: OSStatus) {
        self.status = status
    }

    public var description: String {
        let text = SecCopyErrorMessageString(status, nil) as String? ?? "unknown error"
        return "Keychain error \(status): \(text)"
    }
}

/// The file-based login keychain, `kSecClassGenericPassword` (01 §5.1). The data protection keychain is not used:
/// it needs signing entitlements that an ad-hoc signed app does not have. Not synchronizable.
///
/// The first access after a rebuild may raise the system's "FlashDrive wants to use … in your keychain" prompt
/// (UNVERIFIED, manual check M-8). Covered by I5 only (`FLASHDRIVE_KEYCHAIN=1`), never by unit tests.
public struct KeychainSecretStore: SecretStoring {
    public init() {}

    public func read(service: String, account: String) throws -> Data? {
        var query = Self.query(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw KeychainError(status: errSecInternalError) }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError(status: status)
        }
    }

    /// Update if present, add otherwise.
    public func write(_ data: Data, service: String, account: String) throws {
        let query = Self.query(service: service, account: account)
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        switch update {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "FlashDrive rclone config password"
            let add = SecItemAdd(item as CFDictionary, nil)
            guard add == errSecSuccess else { throw KeychainError(status: add) }
        default:
            throw KeychainError(status: update)
        }
    }

    /// Deleting an item that does not exist is not an error.
    public func delete(service: String, account: String) throws {
        let status = SecItemDelete(Self.query(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    static func query(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }
}
