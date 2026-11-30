import Foundation

/// The exact rclone command lines S5 runs (01 §4.4), each on the remote's own `remotes/<id>.conf` with the helper
/// as `--password-command` and `--ask-password=false`, in a child environment built from scratch (§4.1).
/// Pure: no IO, so the argv is pinned by RemoteStoreTests.
struct RcloneConfigCommands: Sendable {
    let rclone: URL
    let paths: AppPaths
    let helperExecutable: URL

    /// §4.1 without the rc and FUSE variables, which config commands do not use. HOME is the home that `paths`
    /// was built from (`<home>/Library/Application Support/<bundle id>`), so a test layout stays inside its own
    /// folder. The config password is never in the environment: rclone gets it from the helper.
    var environment: [String: String] {
        let home = paths.appSupport.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return [
            "HOME": home.path,
            "TMPDIR": FileManager.default.temporaryDirectory.path,
            "LANG": "en_US.UTF-8",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        ]
    }

    /// `"<helper>" --rclone-config-password`, quoted by rclone's CSV rule (S3's `PasswordCommandQuoting`, the same
    /// value `MountCommandBuilder` passes): rclone splits the value on spaces, so a path with a space is quoted.
    var passwordCommand: String {
        PasswordCommandQuoting.quote(helperExecutable, [PasswordHelperFlag.argument])
    }

    /// Writes an empty, encrypted file at a path that does not exist yet (mode 0600; the helper is called with
    /// `RCLONE_PASSWORD_CHANGE=1`). Always runs before `create` (review round 1, finding 7).
    func encryptionSet(_ id: RemoteID) -> ProcessSpec {
        spec(["config", "encryption", "set"], id)
    }

    /// Secrets travel only here, as `key=value` argv (masked by `ProcessSpec.redactedDescription`, §5.3).
    func create(_ id: RemoteID, _ remote: ValidatedRemote) -> ProcessSpec {
        let parameters: [String]
        switch remote.kind {
        case .googleDrive(let clientID, let clientSecret):
            parameters = ["drive", "client_id=\(clientID)", "client_secret=\(clientSecret)", "scope=drive"]
        case .dropbox(let appKey, let appSecret):
            parameters = ["dropbox", "client_id=\(appKey)", "client_secret=\(appSecret)"]
        case .local(let path):
            // A named `local` remote has no root option (`<id>:` is rclone's working directory, verified in S5),
            // so the folder is kept as the description: inside the encrypted file, shown by `listremotes --long`.
            parameters = ["local", "description=\(path.path)"]
        }
        return spec(["config", "create", id] + parameters, id)
    }

    /// `--auto-confirm` takes the default answer to any follow-up question, so a child whose stdin is /dev/null
    /// cannot stall (07 D15, 08 D1).
    func reconnect(_ id: RemoteID) -> ProcessSpec {
        spec(["config", "reconnect", "\(id):"], id, trailing: ["--auto-confirm"])
    }

    func listRemotes(_ id: RemoteID) -> ProcessSpec {
        spec(["listremotes", "--long"], id)
    }

    /// Only while `<id>` is not mounted (01 §3.3).
    func about(_ id: RemoteID) -> ProcessSpec {
        spec(["about", "\(id):", "--json"], id)
    }

    // MARK: - Internals

    private func spec(_ command: [String], _ id: RemoteID, trailing: [String] = []) -> ProcessSpec {
        let common = ["--config", paths.configFile(for: id).path, "--password-command", passwordCommand,
                      "--ask-password=false"]
        return ProcessSpec(executable: rclone, arguments: command + common + trailing, environment: environment)
    }
}

/// A `NewRemote` whose fields passed `RemoteStore`'s checks: trimmed, not blank, no whitespace inside credentials.
struct ValidatedRemote: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case googleDrive(clientID: String, clientSecret: String)
        case dropbox(appKey: String, appSecret: String)
        case local(path: URL)
    }

    var displayName: String
    var kind: Kind

    var provider: ProviderKind {
        switch kind {
        case .googleDrive: .googleDrive
        case .dropbox: .dropbox
        case .local: .local
        }
    }

    /// `RemoteRecord.rootPath`: a local remote's folder (the mount source is `<id>:<folder>`); nil = remote root.
    var rootPath: String? {
        if case .local(let path) = kind { return path.path }
        return nil
    }

    /// The values that must never appear in an error, a progress value or a log line.
    var secrets: [String] {
        switch kind {
        case .googleDrive(_, let secret), .dropbox(_, let secret): [secret]
        case .local: []
        }
    }

    /// Error texts are fixed strings: they never quote the rejected value.
    init(_ new: NewRemote) throws(RemoteStoreError) {
        switch new {
        case let .googleDrive(name, clientID, clientSecret):
            displayName = try Self.name(name)
            kind = .googleDrive(clientID: try Self.credential(clientID, "client ID"),
                                clientSecret: try Self.credential(clientSecret, "client secret"))
        case let .dropbox(name, appKey, appSecret):
            displayName = try Self.name(name)
            kind = .dropbox(appKey: try Self.credential(appKey, "app key"),
                            appSecret: try Self.credential(appSecret, "app secret"))
        case let .local(name, path):
            displayName = try Self.name(name)
            guard path.isFileURL, path.path.hasPrefix("/") else {
                throw .invalidInput("The folder must be a local folder.")
            }
            kind = .local(path: path.standardizedFileURL)
        }
    }

    static func name(_ raw: String) throws(RemoteStoreError) -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw .invalidInput("The name is empty.") }
        guard !name.contains(where: { $0.isNewline }), !name.unicodeScalars.contains(where: isControl) else {
            throw .invalidInput("The name must be a single line.")
        }
        return name
    }

    private static func credential(_ raw: String, _ label: String) throws(RemoteStoreError) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw .invalidInput("The \(label) is empty.") }
        guard !value.contains(where: { $0.isWhitespace }), !value.unicodeScalars.contains(where: isControl) else {
            throw .invalidInput("The \(label) must not contain spaces or line breaks.")
        }
        return value
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.controlCharacters.contains(scalar)
    }
}
