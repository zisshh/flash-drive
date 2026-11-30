/// The Settings window's issues for its draft, off the main actor. `validated(paths:fs:)` writes (and removes) a
/// probe file in the mount folder, so it runs once per draft value, not on every render.
public actor SettingsDraftValidator {
    let paths: AppPaths
    let fs: any FileSystemProbing
    private var last: (draft: FlashDriveSettings, issues: [SettingsIssue])?

    public init(paths: AppPaths, fs: any FileSystemProbing) {
        self.paths = paths
        self.fs = fs
    }

    public func issues(for draft: FlashDriveSettings) -> [SettingsIssue] {
        if let last, last.draft == draft { return last.issues }
        let found = draft.validated(paths: paths, fs: fs)
        last = (draft, found)
        return found
    }
}
