import Foundation
import Testing
@testable import FlashDriveCore

/// S9a view models for the windows and sheets (01-architecture.md §6.3, §7 F4, F8, F14): the activity window, the quit
/// sheet, the settings window and the NFS consent sheet.
struct ActivityPresenterTests {
    typealias Fx = PresenterFixtures
    static let now = Fx.now

    static func item(_ id: Int, _ name: String, uploading: Bool = false, expiry: Double = 0, tries: Int = 0) -> QueueItem {
        QueueItem(name: name, id: id, size: 1024, expiry: expiry, tries: tries, delay: 0, uploading: uploading)
    }

    @Test func titleIsTheRemoteName() {
        #expect(ActivityPresenter.model(remote: Fx.work, activity: nil, log: [], now: Self.now).title == "Work Drive")
    }

    @Test func notMountedSaysWhereUploadsAppear() {
        let model = ActivityPresenter.model(remote: Fx.work, activity: nil, log: [], now: Self.now)
        #expect(model.summary == "Work Drive isn't mounted. Its uploads show here while it is.")
        #expect(model.uploads.isEmpty)
    }

    @Test func anEmptyQueueSaysEverythingIsUploaded() {
        let model = ActivityPresenter.model(remote: Fx.work, activity: RemoteActivity(), log: [], now: Self.now)
        #expect(model.summary == "Everything is uploaded.")
    }

    @Test func summaryCountsUploadingAndWaiting() {
        let activity = RemoteActivity(queue: [Self.item(1, "a", uploading: true), Self.item(2, "b"), Self.item(3, "c")])
        let model = ActivityPresenter.model(remote: Fx.work, activity: activity, log: [], now: Self.now)
        #expect(model.summary == "1 uploading, 2 waiting")
        #expect(model.uploads.map(\.id) == [1, 2, 3])
        #expect(model.uploads[0].detail == "uploading")
    }

    @Test func problemsComeFromTheClassifiedErrorFailedFilesAndTheCache() {
        let activity = RemoteActivity(cacheOutOfSpace: true, erroredFiles: 2, lastError: .dailyUploadLimit)
        let model = ActivityPresenter.model(remote: Fx.work, activity: activity, log: [], now: Self.now)
        #expect(model.problems == [
            "Daily upload limit reached: uploads resume after Google's reset",
            "2 files couldn't upload yet. rclone keeps trying.",
            "The disk holding the cache is full. Free up space on this Mac.",
        ])
    }

    @Test func anUnrecognisedErrorIsNeverQuoted() {
        let activity = RemoteActivity(lastError: .other("token=abc123"))
        let model = ActivityPresenter.model(remote: Fx.work, activity: activity, log: [], now: Self.now)
        #expect(model.problems == ["rclone reported a problem. The recent errors below have the details."])
    }

    @Test(arguments: [ClassifiedError.authExpired, .rateLimited, .quotaExceeded, .network, .configPasswordUnavailable])
    func everyUserFacingClassHasText(error: ClassifiedError) {
        #expect(ActivityPresenter.problemText(error) != nil)
    }

    @Test(arguments: [ClassifiedError.unmountDetected, .portInUse, .fuseMissing, .mountPointMissing, .unknownRemote])
    func mountLifecycleClassesAreLeftToTheRow(error: ClassifiedError) {
        #expect(ActivityPresenter.problemText(error) == nil)
    }

    @Test func recentErrorsAreErrorLevelNewestFirstAndRedacted() {
        let log = [
            RcloneLogLine(level: "info", message: "vfs cache: cleaned", time: Self.now.addingTimeInterval(-300)),
            RcloneLogLine(level: "error", message: "a.txt: upload failed: client_secret=GOCSPX-leak",
                          time: Self.now.addingTimeInterval(-120)),
            RcloneLogLine(level: "warning", message: "slow", time: Self.now.addingTimeInterval(-60)),
            RcloneLogLine(level: "CRITICAL", message: "b.txt: failed", time: Self.now.addingTimeInterval(-5)),
        ]
        let model = ActivityPresenter.model(remote: Fx.work, activity: RemoteActivity(), log: log, now: Self.now)
        #expect(model.errors.map(\.text) == ["b.txt: failed", "a.txt: upload failed: client_secret=\(Redactor.mask)"])
        #expect(model.errors.map(\.when) == ["just now", "2 min ago"])
        #expect(Set(model.errors.map(\.id)).count == 2)
    }

    @Test func recentErrorsAreCapped() {
        let log = (0..<50).map { RcloneLogLine(level: "error", message: "e\($0)", time: Self.now) }
        let model = ActivityPresenter.model(remote: Fx.work, activity: RemoteActivity(), log: log, now: Self.now)
        #expect(model.errors.count == ActivityPresenter.maxErrors)
        #expect(model.errors.first?.text == "e49")
    }

    @Test func ageText() {
        #expect(ActivityPresenter.age(of: nil, now: Self.now).isEmpty)
        #expect(ActivityPresenter.age(of: Self.now.addingTimeInterval(-9), now: Self.now) == "just now")
        #expect(ActivityPresenter.age(of: Self.now.addingTimeInterval(-42), now: Self.now) == "42 s ago")
        #expect(ActivityPresenter.age(of: Self.now.addingTimeInterval(-3599), now: Self.now) == "59 min ago")
        #expect(ActivityPresenter.age(of: Self.now.addingTimeInterval(-7200), now: Self.now) == "2 h ago")
        #expect(ActivityPresenter.age(of: Self.now.addingTimeInterval(-86_400), now: Self.now) == "1 day ago")
        #expect(ActivityPresenter.age(of: Self.now.addingTimeInterval(-3 * 86_400), now: Self.now) == "3 days ago")
    }

    @Test func theLogActionOpensThisRemotesLog() {
        let model = ActivityPresenter.model(remote: Fx.work, activity: nil, log: [], now: Self.now)
        #expect(model.logAction == .showLog(Fx.workLog))
    }

    @Test func noErrorsText() {
        #expect(ActivityPresenter.noErrorsText == "No errors recently.")
    }
}

struct QuitPresenterTests {
    @Test func askingStatesTheTotals() {
        let model = QuitPresenter.model(pendingFiles: 3, pendingBytes: 48 * 1_048_576, phase: .asking)
        #expect(model.message == "3 files (48\u{00A0}MB) haven't finished uploading.")
        #expect(model.status == nil)
        #expect(model.canUploadThenQuit)
    }

    @Test func oneFileIsSingular() {
        let model = QuitPresenter.model(pendingFiles: 1, pendingBytes: 2048, phase: .asking)
        #expect(model.message == "1 file (2\u{00A0}KB) hasn't finished uploading.")
    }

    @Test func uploadingShowsTheRemainingCounter() {
        let model = QuitPresenter.model(pendingFiles: 3, pendingBytes: 100, phase: .uploading(remaining: 2))
        #expect(model.status == "Uploading… 2 files left")
        #expect(!model.canUploadThenQuit)
        #expect(QuitPresenter.model(pendingFiles: 3, pendingBytes: 100, phase: .uploading(remaining: 1)).status
            == "Uploading… 1 file left")
        #expect(QuitPresenter.model(pendingFiles: 3, pendingBytes: 100, phase: .uploading(remaining: 0)).status
            == "Finishing…")
    }

    @Test func timingOutOffersBothChoicesAgain() {
        let model = QuitPresenter.model(pendingFiles: 3, pendingBytes: 100, phase: .timedOut(remaining: 2))
        #expect(model.status == "2 files are still uploading after 10 minutes.")
        #expect(model.canUploadThenQuit)
    }

    @Test func quitAnywayNoteNamesTheStorage() {
        #expect(QuitPresenter.model(pendingFiles: 1, pendingBytes: 1, phase: .asking).quitAnywayNote
            == "They'll upload the next time FlashDrive mounts that storage.")
        #expect(QuitPresenter.model(pendingFiles: 1, pendingBytes: 1, remoteNames: ["Work Drive"], phase: .asking)
            .quitAnywayNote == "They'll upload the next time FlashDrive mounts Work Drive.")
        #expect(QuitPresenter.model(pendingFiles: 1, pendingBytes: 1, remoteNames: ["A", "B", "C"], phase: .asking)
            .quitAnywayNote == "They'll upload the next time FlashDrive mounts A, B and C.")
    }

    @Test func buttonLabels() {
        #expect(QuitPresenter.uploadThenQuitLabel == "Upload, then quit")
        #expect(QuitPresenter.quitAnywayLabel == "Quit anyway")
        #expect(QuitPresenter.cancelLabel == "Cancel")
    }
}

struct SettingsPresenterTests {
    @Test func everyIssueHasAMessage() {
        #expect(SettingsPresenter.messages([.pollNotBelowDirCache, .cacheTooSmall, .mountRootInsideCache,
                                            .mountRootNotWritable]) == [
            "The change check must run more often than the folder listing expires.",
            "The cache needs at least 1\u{00A0}GB.",
            "Choose a mount folder outside FlashDrive's cache.",
            "FlashDrive can't create folders in the mount folder. Choose another one.",
        ])
    }

    @Test func cacheChoicesIncludeTheCurrentValueSorted() {
        let choices = SettingsPresenter.cacheSizeChoices(current: .gib(7))
        #expect(choices == [.gib(1), .gib(2), .gib(5), .gib(7), .gib(10), .gib(20), .gib(50), .gib(100)])
        #expect(SettingsPresenter.cacheSizeChoices(current: .gib(10)).count == 7)
    }

    @Test func readAheadChoicesStartAtNone() {
        let choices = SettingsPresenter.readAheadChoices(current: .mib(64))
        #expect(choices.first == ByteCount(bytes: 0))
        #expect(choices.contains(.mib(64)))
        #expect(SettingsPresenter.sizeLabel(ByteCount(bytes: 0)) == "None")
        #expect(SettingsPresenter.sizeLabel(.mib(64)) == "64\u{00A0}MB")
    }

    @Test func minFreeSpaceChoicesIncludeTheCurrentValue() {
        #expect(SettingsPresenter.minFreeSpaceChoices(current: .gib(3)).contains(.gib(3)))
    }

    @Test func pathsUnderHomeAreShortenedWithATilde() {
        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        #expect(SettingsPresenter.displayPath(URL(fileURLWithPath: "/Users/example/FlashDrive"), home: home) == "~/FlashDrive")
        #expect(SettingsPresenter.displayPath(URL(fileURLWithPath: "/Volumes/Data/FD"), home: home) == "/Volumes/Data/FD")
        #expect(SettingsPresenter.displayPath(URL(fileURLWithPath: "/Users/examples/x"), home: home) == "/Users/examples/x")
    }

    @Test func rclonePathTextSaysAutomaticWithoutAnOverride() {
        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        #expect(SettingsPresenter.rclonePathText(nil, home: home) == "Found automatically")
        #expect(SettingsPresenter.rclonePathText(URL(fileURLWithPath: "/Users/example/bin/rclone"), home: home) == "~/bin/rclone")
    }

    // MARK: Cache age (R4: "Free cached data after")

    @Test func cacheAgePresetsRunFromMinutesToADayAndIncludeTheDefault() {
        #expect(SettingsPresenter.cacheMaxAgeLabel == "Free cached data after")
        let presets = SettingsPresenter.cacheMaxAgeChoices(current: FlashDriveSettings.default.cacheMaxAge)
        #expect(presets == [.minutes(5), .minutes(15), .minutes(30), .hours(1), .hours(6), .hours(24)])
        #expect(presets.contains(.minutes(15)))
        #expect(presets.map(SettingsPresenter.ageLabel) ==
                ["5 minutes", "15 minutes", "30 minutes", "1 hour", "6 hours", "1 day"])
    }

    @Test func aStoredCacheAgeThatIsNotAPresetIsStillOfferedInOrder() {
        let choices = SettingsPresenter.cacheMaxAgeChoices(current: .minutes(45))
        #expect(choices == [.minutes(5), .minutes(15), .minutes(30), .minutes(45), .hours(1), .hours(6), .hours(24)])
        #expect(SettingsPresenter.cacheMaxAgeChoices(current: .hours(48)).last == .hours(48))
        #expect(SettingsPresenter.ageLabel(.minutes(45)) == "45 minutes")
        #expect(SettingsPresenter.ageLabel(.minutes(90)) == "1 hour 30 minutes")
        #expect(SettingsPresenter.ageLabel(.hours(48)) == "2 days")
        #expect(SettingsPresenter.ageLabel(.minutes(1)) == "1 minute")
        #expect(SettingsPresenter.ageLabel(.seconds(30)) == "30 seconds")
        #expect(SettingsPresenter.ageLabel(.seconds(0)) == "0 seconds")
    }

    @Test func cacheAgeMustBeBetweenAMinuteAndADay() {
        for ok in [Duration.minutes(1), .minutes(15), .minutes(45), .hours(24)] {
            #expect(SettingsPresenter.cacheMaxAgeMessage(ok) == nil)
        }
        for short in [Duration.seconds(59), .seconds(0), .seconds(-5)] {
            #expect(SettingsPresenter.cacheMaxAgeMessage(short) == "“Free cached data after” must be at least 1 minute.")
        }
        #expect(SettingsPresenter.cacheMaxAgeMessage(.hours(25)) ==
                "“Free cached data after” can be at most 1 day, so the space comes back soon after use.")
    }

    @Test func settingsMessagesAddTheCacheAgeProblemAfterTheIssues() {
        var s = FlashDriveSettings()
        #expect(SettingsPresenter.messages([], settings: s).isEmpty)
        s.cacheMaxAge = .seconds(30)
        #expect(SettingsPresenter.messages([.cacheTooSmall], settings: s) ==
                ["The cache needs at least 1\u{00A0}GB.", "“Free cached data after” must be at least 1 minute."])
    }

    // MARK: R4 cache help: one short explanation that follows the settings (docs/research/09-cache-footprint.md)

    /// The sentence both cases end with: eject and quit give the cache back once nothing is left to upload (R4c).
    static let cacheGivenBackLine =
        "Ejecting a drive or quitting FlashDrive gives the cache back at once when nothing is left to upload."

    /// Built-in mode off: every route is a FUSE route in `full` mode (MountCommandBuilder.cacheMode(for:)), so only
    /// the parts read are kept, the size is a soft limit during a full play (A), and pieces age out by themselves.
    @Test func cachedModeHelpSaysOnlyThePartsYouOpenAreKeptAndTheLimitIsSoft() {
        #expect(SettingsPresenter.cacheHelpLines(FlashDriveSettings()) == [
            "Only the parts of files you open are kept, and they are freed by themselves after 15\u{00A0}minutes unused.",
            "Cache size is a limit FlashDrive aims for: while a large file plays, the cache can briefly go over it.",
            Self.cacheGivenBackLine,
        ])
    }

    /// The age in the help is the one chosen in "Free cached data after", not a fixed 15 minutes, and it never
    /// breaks across lines (like the sizes).
    @Test func cachedModeHelpNamesTheChosenAge() {
        var s = FlashDriveSettings()
        s.cacheMaxAge = .minutes(45)
        #expect(SettingsPresenter.cacheHelpLines(s).first ==
                "Only the parts of files you open are kept, and they are freed by themselves after 45\u{00A0}minutes unused.")
    }

    /// Built-in mode on: settings alone can't say which route mounts, because nfsmount is used only when no FUSE
    /// runtime is installed (MountCommandBuilder.route(for:settings:)). So the help says when each holds, in one line
    /// each. nfsmount keeps what is read (plus its fixed 2 MiB read-ahead) for a fixed 30 s age, so up to about a minute after the last read (5 s grace,
    /// 30 s age, up to one 30 s poll), and a full play keeps the whole file for that time, above the size limit and,
    /// on a nearly full disk, below the keep-free amount (MountCommandBuilder.nfsmountCacheMaxAge; research 12,
    /// Measured outcome).
    @Test func builtInModeHelpSaysWhatIsReadIsKeptForUpToAboutAMinuteAndWhenTheChosenAgeAppliesInstead() {
        var s = FlashDriveSettings()
        s.allowNFSFallback = true
        #expect(SettingsPresenter.cacheHelpLines(s) == [
            "Without FUSE-T or macFUSE, the built-in mode keeps what you read and a little beyond it for up to about "
                + "a minute after you stop reading, even if the file is still open; “Free cached data after” does not apply to it. "
                + "Playing a whole video keeps all of it for that time, even above the cache size, and a file being "
                + "read can take the disk below “Keep free on disk”: on a nearly full Mac, down to almost nothing "
                + "free until rclone frees it and carries on.",
            "With either installed, the parts you open are kept until 15\u{00A0}minutes unused, "
                + "and a large file playing can briefly go over the cache size.",
            Self.cacheGivenBackLine,
        ])
        s.cacheMaxAge = .hours(6)
        #expect(SettingsPresenter.cacheHelpLines(s).first?.contains("up to about a minute") == true,
                "the built-in mode's age is fixed, whatever “Free cached data after” says")
    }

    /// With the built-in mode on, the help says outright that "Free cached data after" does not apply to it, and
    /// that a file being read can take the disk below "Keep free on disk" (a nearly full Mac; research 12).
    @Test func builtInModeHelpSaysTheAgeSettingDoesNotApplyAndTheKeepFreeAmountCanBePassed() {
        var s = FlashDriveSettings()
        s.allowNFSFallback = true
        let first = SettingsPresenter.cacheHelpLines(s).first ?? ""
        #expect(first.contains("“\(SettingsPresenter.cacheMaxAgeLabel)” does not apply to it"))
        #expect(first.contains("below “\(SettingsPresenter.minFreeSpaceLabel)”"))
        #expect(first.contains("nearly full Mac"))
    }

    /// The built-in mode's help never says that nothing is kept while reading (withdrawn, research 12), nor "while you
    /// use it" or "half a minute": what is read stays up to about a minute, also with the file open and idle.
    @Test func builtInModeHelpNoLongerSaysNothingIsKeptWhileReading() {
        var s = FlashDriveSettings()
        s.allowNFSFallback = true
        let all = SettingsPresenter.cacheHelpLines(s).joined(separator: " ").lowercased()
        for withdrawn in ["nothing is kept", "streams files", "holds only files being uploaded", "no disk",
                          "while you use it", "half a minute", "always left free"] {
            #expect(!all.contains(withdrawn), "still says “\(withdrawn)”")
        }
    }

    /// Never more than three lines, and never one line (or one explanation) that says the limit holds and that it
    /// can be passed.
    @Test(arguments: [false, true])
    func cacheHelpIsAtMostThreeLinesAndNeverContradictsItself(builtInMode: Bool) {
        var settings = FlashDriveSettings()
        settings.allowNFSFallback = builtInMode
        let lines = SettingsPresenter.cacheHelpLines(settings)
        let holds = ["stays under", "stay under", "never more than", "won't exceed", "never exceed", "at most"]
        let passes = ["grow past", "go over", "goes over", "exceed", "past this limit", "past the limit"]
        func says(_ words: [String], _ text: String) -> Bool { words.contains { text.lowercased().contains($0) } }
        #expect(!lines.isEmpty)
        #expect(lines.count <= 3)
        for line in lines {
            #expect(!(says(holds, line) && says(passes, line)), "contradicts itself: \(line)")
        }
        let all = lines.joined(separator: " ")
        #expect(!(says(holds, all) && says(passes, all)), "the lines contradict each other: \(all)")
        #expect(lines.last == Self.cacheGivenBackLine)
    }

    @Test func runtimeChoices() {
        #expect(SettingsPresenter.runtimeChoices == [nil, .fuseT, .macFUSE])
        #expect(SettingsPresenter.runtimeChoices.map(SettingsPresenter.runtimeLabel) == ["Automatic", "FUSE-T", "macFUSE"])
    }
}

struct NFSConsentTextTests {
    @Test func textFollowsTheDesign() {
        #expect(NFSConsentText.lines == [
            "FlashDrive will use rclone's built-in NFS server instead of FUSE-T. Nothing gets installed.",
            "It is experimental and slower.",
            "While mounted, other programs on this Mac can open your files through it without a password.",
            "If another program unmounts it, FlashDrive will remount it.",
            "In this mode, FlashDrive keeps Finder's hidden helper files (.DS_Store and names starting with ._) on this "
                + "Mac and never uploads them. They are discarded with the cache once nothing else is waiting to upload; "
                + "ones already on your storage are left alone. This mode itself cannot keep tags and other Finder "
                + "information on files you copy in, so a copy may say that it could not copy them.",
            "In this mode, the drive has no entry in Finder's sidebar or on the Desktop. Open it with “Open in Finder” "
                + "in the FlashDrive menu; you can drag its folder into the sidebar's Favorites.",
            "You can switch it off in Settings.",
        ])
        #expect(NFSConsentText.confirmLabel == "Use without installing")
        #expect(NFSConsentText.cancelLabel == "Cancel")
    }

    /// Route a is mounted `nobrowse` (docs/research/10-finder-presentation.md): the sheet says where the drive is found.
    @Test func itSaysHowToFindTheDriveInFinder() {
        #expect(NFSConsentText.lines.contains(NFSConsentText.finderLine))
        #expect(NFSConsentText.finderLine.contains("no entry in Finder's sidebar"))
        #expect(NFSConsentText.finderLine.contains(StatusText.label(for: .openInFinder(URL(fileURLWithPath: "/")))))
    }

    @Test func itSaysPlainlyThatTheExportIsUnauthenticated() {
        #expect(NFSConsentText.unauthenticatedLine.contains("without a password"))
        #expect(NFSConsentText.lines.contains(NFSConsentText.unauthenticatedLine))
    }
}
