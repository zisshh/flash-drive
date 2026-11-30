import Foundation

/// Every user-visible string the menu, banner and checklist show (01-architecture.md §6, §7), so it is unit-tested
/// here and the views only render. Free text from rclone (summaries, details, log lines) is never shown: only
/// classified, fixed sentences, so no secret can reach the UI.
public enum StatusText {
    // MARK: - Links and commands

    /// Official rclone builds (§6.4 step 1, [R12]).
    public static let rcloneDownloadsURL = URL(string: "https://rclone.org/downloads/")!
    /// FUSE-T's home (§6.4 step 2, 05 [S22]).
    public static let fuseTSiteURL = URL(string: "https://github.com/macos-fuse-t/fuse-t")!
    /// The provider pages where the account's storage can be freed or upgraded (F13). UNVERIFIED: not in 04/05.
    public static let googleDriveStorageURL = URL(string: "https://drive.google.com/settings/storage")!
    public static let dropboxStorageURL = URL(string: "https://www.dropbox.com/account/plan")!
    /// The brew cask command shown for copying (05 §2(c)).
    public static let fuseTBrewCommand = "brew install macos-fuse-t/homebrew-cask/fuse-t"

    // MARK: - Footer and windows

    public static let addStorageLabel = "Add storage…"
    public static let settingsLabel = "Settings…"
    public static let checklistLabel = "Setup checklist"
    public static let quitLabel = "Quit FlashDrive"
    public static let checklistWindowTitle = "Set up FlashDrive"
    public static let uploadsHeading = "Uploads"
    public static let noRemotesText = "No storage yet. Choose Add storage… to connect Google Drive or Dropbox."

    // MARK: - Banners (§6.2 item 1)

    public static func rcloneBannerText(_ problem: RcloneProblem) -> String {
        switch problem {
        case .notFound: "FlashDrive needs rclone, and it isn't installed."
        case .quarantined: "macOS is blocking rclone from running."
        case .homebrewBuild: "The Homebrew build of rclone can't mount drives."
        case .tooOld: "rclone is too old for FlashDrive."
        case .unrunnable: "rclone is installed but won't run."
        }
    }

    public static let rcloneCannotMountBannerText = "This rclone build can't mount drives."
    public static let noRuntimeBannerText = "FlashDrive needs FUSE-T to show your storage in Finder."
    /// An upload row's detail while rclone is sending the file (`UploadRow.isUploading` is the flag to test).
    public static let uploadingDetail = "uploading"
    public static let passwordBannerText = "FlashDrive can't unlock its saved sign-ins."

    public static func extensionBannerText(_ kind: FuseRuntimeKind) -> String {
        "Turn on \(runtimeName(kind))'s file system extension to mount your storage."
    }

    public static func probeFailedBannerText(_ kind: FuseRuntimeKind) -> String {
        "The test mount with \(runtimeName(kind)) didn't work."
    }

    // MARK: - Errors and prerequisites

    /// The classified text for a mount error. Summaries are deliberately left out (they are in the log).
    public static func errorText(_ error: MountError, name: String) -> String {
        switch error {
        case .mountTimeout: "\(name) didn't appear in Finder in time."
        case .rcUnreachable: "FlashDrive lost contact with rclone."
        case .volumeVanished: "\(name) disappeared from Finder."
        case .authExpired: "Your sign-in for \(name) has expired."
        case .spuriousUnmount: "Another program kept disconnecting \(name)."
        case .unknownRemote: "rclone couldn't find the settings for \(name)."
        case .usageError: "rclone didn't accept the mount settings."
        case .exited(let code, _): "rclone stopped unexpectedly (exit code \(code))."
        case .fuseInitRace: "FUSE-T didn't finish starting \(name). Try again."
        }
    }

    public static func prerequisiteText(_ prerequisite: Prerequisite) -> String {
        switch prerequisite {
        case .rclone(let problem): rcloneBannerText(problem)
        case .noFuseRuntime: "FUSE-T isn't installed. Open the setup checklist."
        case .extensionDisabled(let kind): "\(runtimeName(kind))'s file system extension is turned off."
        case .mountPointNotEmpty(let url): "The folder \(url.path) isn't empty, so FlashDrive can't mount there."
        case .mountPointIsFile(let url): "\(url.path) is a file, not a folder."
        case .configPasswordUnavailable: passwordBannerText
        case .staleMountNotCleared(let url): "Couldn't clear an old mount at \(url.path)."
        case .mountPointUnavailable(let url, _): "FlashDrive couldn't create the mount folder \(url.path)."
        }
    }

    // MARK: - Sizes (binary units: 1 GB = 1024³, so numbers match the provider's page; 08 D6)

    /// Number and unit are joined by a no-break space, so a size never wraps between them.
    public static func bytes(_ count: Int64) -> String {
        guard count > 0 else { return "0\(noBreak)bytes" }
        if count == 1 { return "1\(noBreak)byte" }
        if count < 1024 { return "\(count)\(noBreak)bytes" }
        let units = ["KB", "MB", "GB", "TB", "PB"]
        var value = Double(count) / 1024
        var index = 0
        while value >= 1024, index < units.count - 1 {
            value /= 1024
            index += 1
        }
        return "\(number(value))\(noBreak)\(units[index])"
    }

    private static let noBreak = "\u{00A0}"

    /// One decimal below 100, dropping ".0"; whole numbers from 100 up.
    private static func number(_ value: Double) -> String {
        if value >= 100 { return String(Int(value.rounded())) }
        let tenths = (value * 10).rounded() / 10
        if tenths == tenths.rounded() { return String(Int(tenths)) }
        return String(format: "%.1f", tenths)
    }

    /// "12 GB of 15 GB used". Google Drive's "used" is the account quota, `used + other` (Gmail and Photos count
    /// against it); Dropbox and the rest use `used` alone (08 D6).
    public static func usage(_ space: SpaceUsage?, provider: ProviderKind) -> String? {
        guard let space, let used = space.used else { return nil }
        let shown = provider == .googleDrive ? used + (space.other ?? 0) : used
        if let total = space.total, total > 0 { return "\(bytes(shown)) of \(bytes(total)) used" }
        return "\(bytes(shown)) used"
    }

    /// "Cache 1.2 GB of 2 GB" (§6.2 item 3). The presenter has no settings, so it passes `limit: nil`;
    /// S9 may rebuild the line with `settings.cacheMaxSize`.
    public static func cacheLine(used: Int64, limit: ByteCount?) -> String {
        guard let limit else { return "Cache \(bytes(used))" }
        return "Cache \(bytes(used)) of \(bytes(limit.bytes))"
    }

    // MARK: - Actions

    // An exhaustive mapping: one case per UIAction, so a new action cannot go unlabelled.
    // swiftlint:disable:next cyclomatic_complexity
    public static func label(for action: UIAction) -> String {
        switch action {
        case .mount: "Mount"
        case .eject: "Eject"
        case .forceEject: "Force eject"
        case .openInFinder: "Open in Finder"
        case .refresh: "Refresh"
        case .signInAgain: "Sign in again"
        case .retry: "Retry"
        case .showLog: "Show log"
        case .uploadNow: "Upload now"
        case .postpone: "Postpone"
        case .clearCache: "Clear cache…"
        case .openChecklist: "Open setup checklist"
        case .openURL(let url): linkLabel(url)
        case .openSystemSettingsExtensions: "Open System Settings"
        case .copyText(let text): text == fuseTBrewCommand ? "Copy Homebrew command" : "Copy command"
        case .runQuarantineFix: "Run it for me"
        case .chooseRclone: "Choose rclone…"
        case .addRemote(let kind): "Add \(providerName(kind))"
        case .probeAgain: "Check again"
        case .ejectNow: "Eject now"
        case .useBuiltInNFS: "Use without installing anything (experimental)"
        case .useFuseTNFS: "Use FUSE-T's NFS mode instead"
        case .remount: "Remount"
        case .preferRuntime(let kind): "Use \(runtimeName(kind)) instead"
        }
    }

    private static func linkLabel(_ url: URL) -> String {
        switch url {
        case rcloneDownloadsURL: "Open rclone downloads"
        case fuseTSiteURL: "Open FUSE-T site"
        case googleDriveStorageURL, dropboxStorageURL: "Manage storage"
        default: "Open link"
        }
    }

    /// Tooltip text, where an action needs one.
    public static func help(for action: UIAction) -> String? {
        switch action {
        case .refresh: "Look for changes made elsewhere. If a new file still doesn't show, choose Remount."
        case .remount: "Reconnect the drive. Uploads that are waiting stay on this Mac and continue afterwards."
        case .forceEject: "Eject even though files are open. Waiting uploads stay on this Mac."
        case .useBuiltInNFS: "Uses rclone's built-in NFS server. Nothing gets installed. Experimental and slower."
        case .postpone: "Wait before uploading this file."
        case .preferRuntime(let kind): "Make \(runtimeName(kind)) the preferred runtime. You can change this in Settings."
        default: nil
        }
    }

    // MARK: - Menu-bar icon (§6.1)

    public static func symbolName(for icon: MenuIcon) -> String {
        switch icon {
        case .idle: "externaldrive"
        case .ready: "externaldrive.fill"
        case .busy: "arrow.up.circle"
        case .attention: "exclamationmark.triangle"
        }
    }

    /// The upload count shown next to the busy icon; nil when there is nothing to count.
    public static func badge(for model: MenuModel) -> String? {
        guard model.icon == .busy else { return nil }
        let count = model.rows.reduce(0) { $0 + $1.uploads.count }
        return count > 0 ? "\(count)" : nil
    }

    // MARK: - Names

    public static func providerName(_ kind: ProviderKind) -> String {
        switch kind {
        case .googleDrive: "Google Drive"
        case .dropbox: "Dropbox"
        case .local: "Local folder"
        case .sftp: "SFTP"
        }
    }

    public static func runtimeName(_ kind: FuseRuntimeKind) -> String {
        switch kind {
        case .fuseT: "FUSE-T"
        case .macFUSE: "macFUSE"
        }
    }

    /// The exact Terminal command that removes the quarantine flag (§6.4 step 1), shell-quoted when needed.
    public static func quarantineCommand(_ url: URL) -> String {
        "xattr -d com.apple.quarantine \(shellQuoted(url.path))"
    }

    private static func shellQuoted(_ text: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+:@,%=")
        if !text.isEmpty, text.unicodeScalars.allSatisfy({ safe.contains($0) }) { return text }
        return "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// `<logsDir>/<id>.log` in the standard layout. MenuPresenter's frozen signature carries no AppPaths.
    static func logFile(for id: RemoteID) -> URL {
        AppPaths.standard(home: URL.homeDirectory).logFile(for: id)
    }

    static func files(_ n: Int) -> String { n == 1 ? "1 file" : "\(n) files" }
    static func uploads(_ n: Int) -> String { n == 1 ? "1 upload" : "\(n) uploads" }
}
