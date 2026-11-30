import Foundation

/// A `SecretStoring` that keeps each item in its own owner-only (0600) file inside `directory`.
///
/// For development and tests ONLY: a debug build started with `FLASHDRIVE_HOME` uses it, so a test launch never
/// touches the login Keychain. Release builds always use `KeychainSecretStore` (§5.2). The file names are the hex
/// of service and account, so no name can climb out of `directory`. Nothing here ever prints a secret.
public struct FileSecretStore: SecretStoring, CustomStringConvertible {
    public let directory: URL
    let fs: any FileSystemProbing

    public init(directory: URL, fs: any FileSystemProbing = LocalFileSystem()) {
        self.directory = directory
        self.fs = fs
    }

    /// `<home>/Library/Application Support/<bundle>/dev-secrets` in the standard layout.
    public static func standard(home: URL) -> FileSecretStore {
        FileSecretStore(directory: AppPaths.standard(home: home).appSupport
            .appending(path: "dev-secrets", directoryHint: .isDirectory))
    }

    public var description: String { "FileSecretStore(\(directory.path))" }

    public func read(service: String, account: String) throws -> Data? {
        let file = file(service: service, account: account)
        guard fs.exists(file) else { return nil }
        return try fs.readFile(file, offset: 0, maxLength: nil)
    }

    public func write(_ data: Data, service: String, account: String) throws {
        if !fs.exists(directory) { try fs.createDirectory(directory) }
        try fs.writeFile(data, to: file(service: service, account: account), posixPermissions: 0o600)
    }

    public func delete(service: String, account: String) throws {
        let file = file(service: service, account: account)
        if fs.exists(file) { try fs.removeItem(file) }
    }

    private func file(service: String, account: String) -> URL {
        let hex = { (text: String) in text.utf8.map { String($0, radix: 16) }.joined() }
        return directory.appending(path: "\(hex(service))-\(hex(account))", directoryHint: .notDirectory)
    }
}
