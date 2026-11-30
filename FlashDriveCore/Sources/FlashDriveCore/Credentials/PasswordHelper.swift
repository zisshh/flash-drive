import Foundation

/// Helper mode: rclone runs `"<FlashDrive executable> --rclone-config-password"` as its `--password-command`
/// (01 §5.2). `Entry.swift` calls `run` before any UI starts and exits with its result.
///
/// - stdout gets the password and nothing else. rclone strips the trailing newline, so the caller may write
///   the string as-is or followed by "\n".
/// - stderr gets only a fixed message: rclone copies the helper's stderr into its own log
///   (`ERROR : --password-command stderr: …`, verified), so it must never hold key material or Keychain detail.
/// - It only reads. Creating the password is the app's job (`ConfigPasswordProvider.passwordCreatingIfNeeded()`),
///   so a missing item makes rclone fail with `password command failed: exit status 1` (F14).
public enum PasswordHelper {
    public static let unavailableMessage = "FlashDrive could not read its rclone config password from the Keychain."
    public static let usageMessage = "FlashDrive helper mode runs only as rclone's password command."
    /// Exit codes: 0 = password printed, 1 = unavailable (missing, unreadable, prompt denied), 64 = no flag.
    public static let usageExitCode: Int32 = 64

    /// The frozen S5 form; stderr goes to the process's standard error.
    public static func run(arguments: [String], store: any SecretStoring, stdout: (String) -> Void) -> Int32 {
        run(arguments: arguments, store: store, stdout: stdout) { message in
            FileHandle.standardError.write(Data((message + "\n").utf8))
        }
    }

    public static func run(arguments: [String], store: any SecretStoring, stdout: (String) -> Void,
                           stderr: (String) -> Void) -> Int32 {
        guard arguments.contains(PasswordHelperFlag.argument) else {
            stderr(usageMessage)
            return usageExitCode
        }
        guard let password = try? ConfigPasswordProvider(store: store).password() else {
            stderr(unavailableMessage)
            return 1
        }
        stdout(password)
        return 0
    }
}
