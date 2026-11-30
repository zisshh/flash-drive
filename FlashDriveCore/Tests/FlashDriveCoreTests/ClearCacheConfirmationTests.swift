import Foundation
import Testing
@testable import FlashDriveCore

/// F16: *Clear cache…* asks first. Clearing ejects the drive and mounts it again, so a file open from it (a video
/// that is playing) is interrupted; the question names the drive and the space it frees, and only *Clear cache*
/// in that window clears, once.
@Suite("Clear cache confirmation")
struct ClearCacheConfirmationTests {
    /// 1.2 GB in the menu's binary units.
    static let onDisk: Int64 = 1_288_490_189

    /// A started composition with "work" mounted and the activity monitor's figure for it published.
    static func mountedWork(_ activity: RemoteActivity = RemoteActivity(cacheBytesUsed: onDisk)) async
        -> CompositionHarness {
        let h = CompositionHarness()
        await h.composition.start()
        h.status("work", .mounted(.healthy))
        h.activity.inner.publish(["work": activity])
        _ = await h.state { $0.activity["work"] == activity }
        return h
    }

    static func question(_ effect: UIEffect?, sourceLocation: SourceLocation = #_sourceLocation)
        -> ClearCacheQuestion? {
        guard case .askClearCache(let question)? = effect else {
            Issue.record("expected the clear-cache question, got \(String(describing: effect))",
                         sourceLocation: sourceLocation)
            return nil
        }
        return question
    }

    static func ejects(_ h: CompositionHarness) -> [FakeMountManager.Call] {
        h.mounts.calls.filter { if case .eject = $0 { true } else { false } }
    }

    // MARK: - Choosing Clear cache… only asks

    @Test func choosingClearCacheAsksAndClearsNothing() async {
        let h = await Self.mountedWork()
        let effect = await h.composition.perform(.clearCache("work"))
        let question = Self.question(effect)
        #expect(question?.remoteID == "work")
        #expect(question?.remoteName == "Work")
        #expect(question?.bytes == Self.onDisk)
        #expect(h.janitor.cleared.isEmpty)
        #expect(Self.ejects(h).isEmpty)
    }

    @Test func theSizeIsTheTrueDiskFigureTheMenuShows() async {
        let h = await Self.mountedWork()
        let state = await h.composition.current()
        let effect = await h.composition.perform(.clearCache("work"))
        #expect(Self.question(effect)?.bytes == state?.activity["work"]?.cacheBytesUsed)
        #expect(state?.menu.cacheLine == StatusText.cacheLine(used: Self.onDisk, limit: .gib(2)))
        #expect(Self.question(effect)?.title.contains(StatusText.bytes(Self.onDisk)) == true)
    }

    @Test func noFigureYetAsksWithoutANumber() async {
        let h = CompositionHarness()
        await h.composition.start()
        h.status("work", .mounted(.healthy))
        let question = Self.question(await h.composition.perform(.clearCache("work")))
        #expect(question?.bytes == nil)
        #expect(question == ClearCachePresenter.question(id: "work", name: "Work", bytes: nil))
        #expect(h.janitor.cleared.isEmpty)
    }

    // MARK: - Answering

    @Test func confirmingRunsTheExistingClearExactlyOnce() async {
        let h = await Self.mountedWork()
        guard let question = Self.question(await h.composition.perform(.clearCache("work"))) else { return }
        var asking = ClearCacheAsking()
        asking.ask(question)
        let chosen = asking.confirm()
        #expect(chosen == "work")
        #expect(asking.confirm() == nil)        // a second click, or Return after the click
        #expect(asking.cancel() == false)       // the window closing after the answer
        #expect(asking.question == nil)
        if let chosen { #expect(await h.composition.confirmClearCache(chosen) == nil) }
        #expect(h.janitor.cleared == ["work"])
    }

    @Test func cancellingOrClosingTheWindowDoesNothing() async {
        let h = await Self.mountedWork()
        guard let question = Self.question(await h.composition.perform(.clearCache("work"))) else { return }
        var asking = ClearCacheAsking()
        asking.ask(question)
        #expect(asking.cancel() == true)        // Cancel
        #expect(asking.cancel() == false)       // then the window's close
        #expect(asking.confirm() == nil)
        #expect(asking.question == nil)
        #expect(h.janitor.cleared.isEmpty)
        #expect(Self.ejects(h).isEmpty)
    }

    @Test func aRefusalAfterConfirmingIsTheExistingNotice() async {
        let h = await Self.mountedWork()
        h.janitor.fail(with: CacheJanitorError.pendingUploads(2))
        let effect = await h.composition.confirmClearCache("work")
        #expect(effect == .notice("Work still has 2 files to upload. Clear the cache once they're uploaded."))
        #expect(h.janitor.cleared == ["work"])
    }

    // MARK: - No question when it would be refused anyway, or once the quit has started

    @Test(arguments: [
        RemoteActivity(uploadsQueued: 2, cacheBytesUsed: onDisk),
        RemoteActivity(uploadsInProgress: 1, uploadsQueued: 1, cacheBytesUsed: onDisk),
        RemoteActivity(queue: [QueueItem(name: "a.mov", id: 1, size: 1, expiry: 5, tries: 0, delay: 0, uploading: false),
                               QueueItem(name: "b.mov", id: 2, size: 1, expiry: 5, tries: 0, delay: 0, uploading: false)],
                       cacheBytesUsed: onDisk),
    ])
    func pendingUploadsShowTheRefusalWithoutAsking(_ activity: RemoteActivity) async {
        let h = await Self.mountedWork(activity)
        let effect = await h.composition.perform(.clearCache("work"))
        #expect(effect == .notice("Work still has 2 files to upload. Clear the cache once they're uploaded."))
        #expect(h.janitor.cleared.isEmpty)
        #expect(Self.ejects(h).isEmpty)
    }

    @Test func afterTheQuitStartedNeitherChoosingNorConfirmingDoesAnything() async {
        let h = await Self.mountedWork()
        await h.composition.finalize()
        #expect(await h.composition.perform(.clearCache("work")) == nil)
        #expect(await h.composition.confirmClearCache("work") == nil)
        #expect(h.janitor.cleared.isEmpty)
    }

    @Test func aQuestionAskedBeforeTheQuitIsIgnoredWhenConfirmedAfterIt() async {
        let h = await Self.mountedWork()
        guard let question = Self.question(await h.composition.perform(.clearCache("work"))) else { return }
        await h.composition.finalize()
        #expect(await h.composition.confirmClearCache(question.remoteID) == nil)
        #expect(h.janitor.cleared.isEmpty)
    }

    // MARK: - Wording

    @Test func theQuestionSaysWhatHappensAndHowMuchIsFreed() {
        let question = ClearCachePresenter.question(id: "work", name: "Work Drive", bytes: Self.onDisk)
        #expect(question.title == "Remove 1.2\u{00A0}GB of downloaded copies from this Mac?")
        #expect(question.message == "FlashDrive will eject Work Drive and mount it again, so any file open from it, "
                + "such as a playing video, will be interrupted. Your files stay in Work Drive and download again "
                + "when opened.")
        #expect(ClearCachePresenter.confirmLabel == "Clear cache")
        #expect(ClearCachePresenter.cancelLabel == "Cancel")
        #expect(ClearCachePresenter.windowTitle == "Clear cache")
    }

    @Test func withoutAFigureTheTitleNamesTheDrive() {
        let question = ClearCachePresenter.question(id: "work", name: "Work Drive", bytes: nil)
        #expect(question.title == "Remove the downloaded copies of Work Drive from this Mac?")
        #expect(question.message.hasPrefix("FlashDrive will eject Work Drive and mount it again"))
    }

    @Test func aNewQuestionReplacesAnUnansweredOne() {
        var asking = ClearCacheAsking()
        asking.ask(ClearCachePresenter.question(id: "work", name: "Work", bytes: 1))
        asking.ask(ClearCachePresenter.question(id: "home", name: "Home", bytes: 2))
        #expect(asking.confirm() == "home")
        #expect(asking.confirm() == nil)
    }
}
