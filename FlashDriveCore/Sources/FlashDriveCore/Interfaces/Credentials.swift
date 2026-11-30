// FROZEN CONTRACT (S0). Credentials, 01-architecture.md §5 and the S5 "Exposes" block.
// Concrete types (owned by S5, Credentials/*):
//   public struct KeychainSecretStore: SecretStoring { public init() }          // login keychain, generic password
//   public struct ConfigPasswordProvider: Sendable {
//       public init(store: any SecretStoring, service: String = "com.example.flashdrive.rclone-config",
//                   account: String = "default")
//       public func passwordCreatingIfNeeded() throws -> String
//       public func password() throws -> String?
//       public func reset() throws
//   }
//   public enum PasswordHelper { public static func run(arguments: [String], store: any SecretStoring,
//                                                        stdout: (String) -> Void) -> Int32 }   // 0 ok, 1 unavailable
//   public actor RemoteStore: RemoteStoring {
//       public init(runner: any ProcessRunning, locator: any RcloneLocating, paths: AppPaths,
//                   fs: any FileSystemProbing, helperExecutable: URL, clock: any Clock,
//                   signInTimeout: Duration = .seconds(300))
//   }
import Foundation

public protocol SecretStoring: Sendable {
    func read(service: String, account: String) throws -> Data?
    func write(_ data: Data, service: String, account: String) throws   // add-or-update
    func delete(service: String, account: String) throws
}

/// The `--password-command` flag argument that puts our executable into helper mode (§5.2).
public enum PasswordHelperFlag {
    public static let argument = "--rclone-config-password"
}
