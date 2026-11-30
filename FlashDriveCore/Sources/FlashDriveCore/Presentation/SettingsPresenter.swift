import Foundation

/// Text and choices for the Settings window (01-architecture.md §6.3). Validation itself is
/// `FlashDriveSettings.validated(paths:fs:)` (S3); this only words its issues.
public enum SettingsPresenter {
    public static let title = "FlashDrive Settings"
    public static let mountRootLabel = "Mount folder"
    public static let chooseLabel = "Choose…"
    public static let cacheSizeLabel = "Cache size"
    public static let minFreeSpaceLabel = "Keep free on disk"
    /// R4: how long an unused cached piece stays before the cleaner removes it (`cacheMaxAge`).
    public static let cacheMaxAgeLabel = "Free cached data after"
    /// R4: the help under the cache group, at most three lines, true for the mode the settings allow
    /// (docs/research/09-cache-footprint.md).
    /// - Built-in mode off: every route is a FUSE route in `full` cache mode (`MountCommandBuilder.cacheMode(for:)`),
    ///   so only the parts read are kept, the size is a soft limit during a full play (A), and pieces age out (B, C).
    /// - Built-in mode on: settings alone can't tell which route mounts, because nfsmount is used only when no FUSE
    ///   runtime is installed (`MountCommandBuilder.route(for:settings:)`). So it says when each holds, one line
    ///   each. nfsmount keeps what is read for a fixed 30 s age, not the chosen one, so up to about a minute after the
    ///   last read; a full play keeps the whole file until then, above the size limit and, on a nearly full disk,
    ///   below the keep-free amount (`MountCommandBuilder.nfsmountCacheMaxAge`;
    ///   docs/research/12-read-performance-built-in-mode.md, Measured outcome).
    /// - Both: the cache is given back at eject and quit once nothing is left to upload (R4c).
    public static func cacheHelpLines(_ settings: FlashDriveSettings) -> [String] {
        // Like the sizes, the age never breaks across lines ("15 / minutes").
        let age = ageLabel(settings.cacheMaxAge).replacing(" ", with: "\u{00A0}")
        let modeLines = settings.allowNFSFallback
            ? [builtInModeLine,
               "With either installed, the parts you open are kept until \(age) unused, "
                + "and a large file playing can briefly go over the cache size."]
            : ["Only the parts of files you open are kept, and they are freed by themselves after \(age) unused.",
               "Cache size is a limit FlashDrive aims for: while a large file plays, the cache can briefly go over it."]
        return modeLines + [cacheGivenBackLine]
    }

    /// R4, built-in mode on, line 1. What is read, and the fixed 2 MiB read-ahead past each place read ("a little
    /// beyond it"), stays for the 5 s handle grace, then the fixed 30 s age, then up to one 30 s poll: up to about a
    /// minute after the last read (35-58 s measured), also with the file still open.
    /// A file being read is skipped by rclone's clean-up while in its grace, so "Keep free on disk" cannot trim it;
    /// only a real "no space left" frees it (3.7 MB left on a nearly full disk, playback carried on; research 12, Measured outcome).
    public static let builtInModeLine =
        "Without FUSE-T or macFUSE, the built-in mode keeps what you read and a little beyond it for up to about "
        + "a minute after you stop reading, even if the file is still open; “\(cacheMaxAgeLabel)” does not apply to it. "
        + "Playing a whole video keeps all of it for that time, even above the cache size, and a file being read can "
        + "take the disk below “\(minFreeSpaceLabel)”: on a nearly full Mac, down to almost nothing "
        + "free until rclone frees it and carries on."

    /// R4c: eject and quit with nothing left to upload remove the cache at once.
    public static let cacheGivenBackLine =
        "Ejecting a drive or quitting FlashDrive gives the cache back at once when nothing is left to upload."
    public static let readAheadLabel = "Read ahead"
    public static let runtimeLabel = "File system runtime"
    public static let fuseTNFSLabel = "Use FUSE-T's NFS mode"
    public static let fuseTNFSHelp = "Works without the file system extension. Try it if mounting with FUSE-T fails."
    public static let nfsFallbackLabel = "Use without installing anything (experimental)"
    public static let nfsFallbackHelp = "rclone's built-in NFS server, for when no FUSE runtime is installed."
    public static let noMtimeLabel = "Don't let previews change modified dates"
    public static let rcloneLabel = "rclone"
    public static let rcloneAutomaticText = "Found automatically"
    public static let useAutomaticRcloneLabel = "Find automatically"
    public static let logsLabel = "Logs"
    public static let revealLogsLabel = "Reveal logs"
    public static let applyNote = "Changes apply the next time each storage mounts."
    public static let saveLabel = "Save"
    public static let cancelLabel = "Cancel"

    public static func message(for issue: SettingsIssue) -> String {
        switch issue {
        case .pollNotBelowDirCache: "The change check must run more often than the folder listing expires."
        case .cacheTooSmall: "The cache needs at least \(StatusText.bytes(ByteCount.gib(1).bytes))."
        case .mountRootInsideCache: "Choose a mount folder outside FlashDrive's cache."
        case .mountRootNotWritable: "FlashDrive can't create folders in the mount folder. Choose another one."
        }
    }

    public static func messages(_ issues: [SettingsIssue]) -> [String] {
        issues.map(message(for:))
    }

    /// Every problem the Settings window shows: the `SettingsIssue`s, then the cache age check, which the frozen
    /// `SettingsIssue` has no case for. *Save* is off while this is non-empty.
    public static func messages(_ issues: [SettingsIssue], settings: FlashDriveSettings) -> [String] {
        messages(issues) + [cacheMaxAgeMessage(settings.cacheMaxAge)].compactMap { $0 }
    }

    /// R4 keeps the cache short-lived: from a minute (pieces of a file still being read stay useful) to a day.
    public static let cacheMaxAgeRange: ClosedRange<Duration> = .minutes(1) ... .hours(24)

    public static func cacheMaxAgeMessage(_ age: Duration) -> String? {
        let name = "“\(cacheMaxAgeLabel)”"
        if age < cacheMaxAgeRange.lowerBound { return "\(name) must be at least \(ageLabel(cacheMaxAgeRange.lowerBound))." }
        if age > cacheMaxAgeRange.upperBound {
            return "\(name) can be at most \(ageLabel(cacheMaxAgeRange.upperBound)), so the space comes back soon after use."
        }
        return nil
    }

    public static func cacheSizeChoices(current: ByteCount) -> [ByteCount] {
        choices([1, 2, 5, 10, 20, 50, 100].map { ByteCount.gib($0) }, current: current)
    }

    public static func minFreeSpaceChoices(current: ByteCount) -> [ByteCount] {
        choices([1, 2, 5, 10, 20].map { ByteCount.gib($0) }, current: current)
    }

    /// From a few minutes to a day, with R4's 15-minute default.
    public static func cacheMaxAgeChoices(current: Duration) -> [Duration] {
        let presets: [Duration] = [.minutes(5), .minutes(15), .minutes(30), .hours(1), .hours(6), .hours(24)]
        return Array(Set(presets + [current])).sorted()
    }

    /// "15 minutes", "1 hour 30 minutes", "1 day": the two largest non-zero units, in whole seconds.
    public static func ageLabel(_ age: Duration) -> String {
        let total = max(age.components.seconds, 0)
        let units: [(Int64, String)] = [(86_400, "day"), (3600, "hour"), (60, "minute"), (1, "second")]
        var rest = total, parts: [String] = []
        for (size, name) in units where rest >= size {
            let count = rest / size
            rest -= count * size
            parts.append("\(count) \(name)\(count == 1 ? "" : "s")")
        }
        return parts.isEmpty ? "0 seconds" : parts.prefix(2).joined(separator: " ")
    }

    public static func readAheadChoices(current: ByteCount) -> [ByteCount] {
        choices([ByteCount(bytes: 0)] + [16, 32, 64, 128, 256].map { ByteCount.mib($0) }, current: current)
    }

    /// A value read from settings.json that isn't a preset is still offered, so the picker never shows blank.
    private static func choices(_ presets: [ByteCount], current: ByteCount) -> [ByteCount] {
        Array(Set(presets + [current])).sorted()
    }

    public static func sizeLabel(_ size: ByteCount) -> String {
        size.bytes == 0 ? "None" : StatusText.bytes(size.bytes)
    }

    /// A path for display: under the home folder it starts with "~".
    public static func displayPath(_ url: URL, home: URL = URL.homeDirectory) -> String {
        let path = url.standardizedFileURL.path, homePath = home.standardizedFileURL.path
        if path == homePath { return "~" }
        if path.hasPrefix(homePath + "/") { return "~" + path.dropFirst(homePath.count) }
        return path
    }

    public static func rclonePathText(_ override: URL?, home: URL = URL.homeDirectory) -> String {
        override.map { displayPath($0, home: home) } ?? rcloneAutomaticText
    }

    /// nil means automatic: FUSE-T if present, else macFUSE.
    public static let runtimeChoices: [FuseRuntimeKind?] = [nil, .fuseT, .macFUSE]

    public static func runtimeLabel(_ kind: FuseRuntimeKind?) -> String {
        kind.map(StatusText.runtimeName) ?? "Automatic"
    }
}

/// The consent sheet for the experimental built-in NFS route (01-architecture.md §6.3, §6.4 route a). It must say
/// plainly that the local export has no password. Cancel is the default button.
public enum NFSConsentText {
    public static let title = "Use FlashDrive without installing anything?"
    /// The line the sheet emphasises: the local NFS export has no authentication (§4.6, §5.5).
    public static let unauthenticatedLine =
        "While mounted, other programs on this Mac can open your files through it without a password."
    /// Route a is mounted `nobrowse`: its sidebar entry would read "localhost" and refuse drops, so it has none
    /// (docs/research/10-finder-presentation.md). The menu's *Open in Finder* opens the drive's folder.
    public static let finderLine =
        "In this mode, the drive has no entry in Finder's sidebar or on the Desktop. Open it with “Open in Finder” "
            + "in the FlashDrive menu; you can drag its folder into the sidebar's Favorites."
    public static let lines = [
        "FlashDrive will use rclone's built-in NFS server instead of FUSE-T. Nothing gets installed.",
        "It is experimental and slower.",
        unauthenticatedLine,
        "If another program unmounts it, FlashDrive will remount it.",
        // Over NFS the excludes only hide Finder's metadata files; new ones are held back, never uploaded (§4.6, F20).
        "In this mode, FlashDrive keeps Finder's hidden helper files (.DS_Store and names starting with ._) on this "
            + "Mac and never uploads them. They are discarded with the cache once nothing else is waiting to upload; "
            + "ones already on your storage are left alone. This mode itself cannot keep tags and other Finder "
            + "information on files you copy in, so a copy may say that it could not copy them.",
        finderLine,
        "You can switch it off in Settings.",
    ]
    public static let confirmLabel = "Use without installing"
    public static let cancelLabel = "Cancel"
}
