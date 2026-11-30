import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// *Cancel* during a sign-in (§5.5, §6.3), driven as the app drives it: the real `RemoteStore` against
/// `FakeProcessRunner` with the `drive-auth-url` rclone output (or the composition, for the save), each window's
/// sign-in run by `SignInRun` as `AppEnvironment` runs it, and *Cancel* going through `SignInRun.cancel(in:)`.
@MainActor
@Suite("Cancel during sign-in")
struct SignInCancelTests {
    typealias Harness = RemoteStoreTests.Harness
    typealias Adding = (NewRemote) -> AsyncThrowingStream<AuthProgress, any Error>

    /// What the Add storage window holds: the typed form and the flow state (`AppEnvironment.addForm`, `addState`).
    @MainActor
    final class AddStorageWindow {
        let form: AddRemoteForm
        private(set) var flow: AddRemoteFlowState = .editing(issues: [])
        private let run = SignInRun()
        init(_ form: AddRemoteForm) { self.form = form }

        /// *Sign in*, as `AppEnvironment.signIn`: validate, then follow `add` in the window's run.
        @discardableResult
        func signIn(_ add: @escaping Adding) -> Task<Void, Never> {
            flow = AddRemoteFlow.start(form)
            let new = AddRemoteFlow.newRemote(from: form)!   // swiftlint:disable:this force_unwrapping
            return run.start({ add(new) }, apply: { change in self.flow = change(self.flow) })
        }

        @discardableResult
        func signIn(_ store: RemoteStore) -> Task<Void, Never> { signIn { store.add($0) } }

        /// *Cancel*, as `AddRemoteActions.cancelSignIn`.
        func cancel() { run.cancel(in: flow) }

        /// *Cancel* on the form, *Not now* or *Close*, as `AppEnvironment.closeAddStorage`.
        func close() {
            run.cancel(in: flow)
            flow = .editing(issues: [])
        }

        var isWaiting: Bool { if case .signingIn(.waitingForBrowser, _) = flow { true } else { false } }
    }

    /// What the Sign in again window holds (`AppEnvironment.signInAgain`): nil while it is not open.
    @MainActor
    final class SignInAgainWindow {
        private(set) var flow: AddRemoteFlowState?
        private let run = SignInRun()

        /// As `AppEnvironment.startSignInAgain` (also when it is chosen again while one runs).
        @discardableResult
        func start(_ store: RemoteStore, _ id: RemoteID) -> Task<Void, Never> {
            flow = .signingIn(.starting)
            return run.start({ store.reconnect(id) }, apply: { change in
                if let current = self.flow { self.flow = change(current) }
            })
        }

        /// As `AppEnvironment.cancelSignInAgain`: cancel the run, then close the window.
        func cancel() {
            if let flow { run.cancel(in: flow) }
            flow = nil
        }

        var isWaiting: Bool { if case .signingIn(.waitingForBrowser, _)? = flow { true } else { false } }
    }

    /// Polls `condition` on the main actor (real time, up to 3 s) while other tasks run.
    static func soon(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return condition()
    }

    nonisolated static func creates(_ h: Harness) -> Int {
        h.runner.recorded.filter { $0.arguments.starts(with: ["config", "create"]) }.count
    }

    static let typed = AddRemoteForm(provider: .googleDrive, displayName: "Work Drive",
                                     clientID: "123456789012-fixture.apps.googleusercontent.com",
                                     clientSecret: "FIXTURE-SECRET-1")

    static func waitingChild() throws -> FakeRunningProcess {
        FakeRunningProcess(stderr: try ConfigCreateFixture.lines("drive-auth-url"))
    }

    // MARK: - Add storage

    @Test func cancelWhileWaitingReturnsToTheFormWithWhatWasTyped() async throws {
        let h = Harness()
        h.scriptEncryptionSet("work_drive")
        let child = try Self.waitingChild()
        h.scriptOAuth("create", child)
        let window = AddStorageWindow(Self.typed)
        let task = window.signIn(h.store)
        #expect(await Self.soon { window.isWaiting })

        window.cancel()   // *Cancel*: `AddRemoteActions.cancelSignIn`
        await task.value
        #expect(window.flow == .editing(issues: []))   // the form, with no error line
        #expect(window.form == Self.typed)             // name, client ID and secret kept
        #expect(await eventually { child.receivedSignals == [.terminate] && !h.store.isSignInInFlight })
        #expect(!h.fs.exists(h.conf("work_drive")))
        #expect(try h.index().isEmpty)
    }

    @Test func cancelBeforeTheBrowserStepAlsoReturnsToTheForm() async throws {
        let h = Harness()
        h.scriptEncryptionSet("work_drive")
        let child = FakeRunningProcess()   // rclone has printed nothing yet
        h.scriptOAuth("create", child)
        let window = AddStorageWindow(Self.typed)
        let task = window.signIn(h.store)
        #expect(await eventually { h.runner.recorded.count == 2 })
        window.cancel()
        await task.value
        #expect(window.flow == .editing(issues: []))
        #expect(await eventually { child.receivedSignals == [.terminate] && !h.store.isSignInInFlight })
    }

    @Test func aSecondSignInRightAfterCancelWorks() async throws {
        let h = Harness()
        // `encryption set` writes the file it is given, as rclone does: a second add that did not wait would get
        // `work_drive_2` (the first's file still exists) and reach its own `config create`.
        let fs = h.fs, first1 = h.conf("work_drive"), second2 = h.conf("work_drive_2")
        h.runner.on(argsPrefix: ["config", "encryption", "set"], respond: .process {
            fs.writeFileUnchecked(RemoteStoreTests.encrypted, to: fs.exists(first1) ? second2 : first1)
            return FakeRunningProcess(exitCode: 0)
        })
        let first = try Self.waitingChild()
        first.setExitOnSignal(.terminate, code: nil)   // still stopping when the person presses *Sign in* again
        let second = try Self.waitingChild()
        h.scriptOAuth("create", first)
        h.scriptOAuth("create", second)
        let window = AddStorageWindow(Self.typed)
        let firstTask = window.signIn(h.store)
        #expect(await Self.soon { window.isWaiting })
        window.cancel()
        await firstTask.value
        #expect(window.flow == .editing(issues: []))
        #expect(h.store.isSignInInFlight)   // our own first child has not exited yet

        let secondTask = window.signIn(h.store)
        #expect(await h.clock.waitForSleepers(3))   // the 5-minute timeout, the SIGTERM grace and the wait's bound
        #expect(window.flow != .failed(AddRemoteFlow.message(for: .oauthPortBusy)))
        _ = await eventually(timeout: .milliseconds(300)) { Self.creates(h) > 1 }   // give a wrong second time to start
        #expect(Self.creates(h) == 1)   // no second rclone sign-in child while the first has not exited
        h.clock.advance(by: RemoteStore.terminateGrace)   // the first child gets SIGKILL and exits
        #expect(await Self.soon { window.isWaiting })
        #expect(first.receivedSignals == [.terminate, .kill])
        #expect(AddRemoteFlow.openBrowserAgainURL(window.flow)?.absoluteString == ConfigCreateFixture.authURL)
        #expect(Self.creates(h) == 2)

        window.cancel()
        await secondTask.value
        #expect(window.flow == .editing(issues: []))
        #expect(await eventually { second.receivedSignals == [.terminate] && !h.store.isSignInInFlight })
    }

    @Test func cancellingTheSecondSignInWhileItWaitsLaunchesNothingAndFreesTheSlot() async throws {
        let h = Harness()
        h.scriptEncryptionSet("work_drive")
        let first = try Self.waitingChild()
        first.setExitOnSignal(.terminate, code: nil)
        let third = try Self.waitingChild()
        h.scriptOAuth("create", first)
        h.scriptOAuth("create", third)   // only the third sign-in may launch it
        let window = AddStorageWindow(Self.typed)
        let firstTask = window.signIn(h.store)
        #expect(await Self.soon { window.isWaiting })
        window.cancel()
        await firstTask.value

        let secondTask = window.signIn(h.store)   // waits for the first, which is still stopping
        #expect(await h.clock.waitForSleepers(3))
        window.cancel()
        await secondTask.value
        #expect(window.flow == .editing(issues: []))   // a cancel, never a failure

        h.clock.advance(by: RemoteStore.terminateGrace)   // the first child gets SIGKILL and exits
        #expect(await eventually { first.hasExited && !h.store.isSignInInFlight })
        for _ in 0..<200 { await Task.yield() }
        #expect(h.runner.recorded.count == 2)   // the first's `encryption set` and `create`: the second ran nothing
        #expect(!h.store.isSignInInFlight)

        let thirdTask = window.signIn(h.store)
        #expect(await Self.soon { window.isWaiting })
        #expect(h.runner.recorded.count == 4 && Self.creates(h) == 2)
        window.cancel()
        await thirdTask.value
        #expect(await eventually { third.receivedSignals == [.terminate] && !h.store.isSignInInFlight })
    }

    @Test func aSecondSignInDoesNotWaitForeverForAFlightThatNeverStops() async throws {
        let h = Harness()
        h.scriptEncryptionSet("work_drive")
        let first = try Self.waitingChild()
        first.setExitOnSignal(.terminate, code: nil)
        first.setExitOnSignal(.kill, code: nil)   // as when a grandchild keeps rclone's output open: it never ends
        h.scriptOAuth("create", first)
        let window = AddStorageWindow(Self.typed)
        let firstTask = window.signIn(h.store)
        #expect(await Self.soon { window.isWaiting })
        window.cancel()
        await firstTask.value

        window.signIn(h.store)
        #expect(await h.clock.waitForSleepers(3))   // the timeout, the SIGTERM grace and the bound on the wait
        h.clock.advance(by: RemoteStore.terminateGrace)   // SIGKILL, and still no exit
        for _ in 0..<200 { await Task.yield() }
        #expect(window.flow == .signingIn(.starting))
        h.clock.advance(by: RemoteStore.cancelledFlightWait - RemoteStore.terminateGrace)
        #expect(await Self.soon { window.flow == .failed("Another sign-in is still open") })
        #expect(Self.creates(h) == 1)
        first.exit(137)
        #expect(await eventually { !h.store.isSignInInFlight })
    }

    @Test func aSecondSignInWhileTheFirstStillRunsIsStillTurnedDown() async throws {
        let h = Harness()
        h.scriptEncryptionSet("work_drive")
        let child = try Self.waitingChild()
        h.scriptOAuth("create", child)
        let window = AddStorageWindow(Self.typed)
        window.signIn(h.store)
        #expect(await Self.soon { window.isWaiting })

        let other = AddStorageWindow(AddRemoteForm(provider: .googleDrive, displayName: "Other",
                                                   clientID: Self.typed.clientID, clientSecret: "x"))
        await other.signIn(h.store).value
        #expect(other.flow == .failed("Another sign-in is still open"))
        #expect(window.isWaiting)
        window.cancel()
        #expect(await eventually { !h.store.isSignInInFlight })
    }

    // MARK: - Restart while one runs (review S1)

    @Test func addStorageClosedAndSignedInAgainShowsOnlyTheNewSignIn() async throws {
        let h = Harness()
        h.scriptEncryptionSet("work_drive")
        let first = try Self.waitingChild()
        first.setExitOnSignal(.terminate, code: nil)
        let second = try Self.waitingChild()
        h.scriptOAuth("create", first)
        h.scriptOAuth("create", second)
        let window = AddStorageWindow(Self.typed)
        let old = window.signIn(h.store)
        #expect(await Self.soon { window.isWaiting })

        window.close()                         // closed while it waits, then opened again
        let new = window.signIn(h.store)       // and *Sign in*, before the old run has ended
        await old.value
        #expect(window.flow == .signingIn(.starting))   // the old run's cancel did not reach the new run
        #expect(await h.clock.waitForSleepers(3))
        #expect(window.flow == .signingIn(.starting))   // the new run is waiting, not turned down
        h.clock.advance(by: RemoteStore.terminateGrace)
        #expect(await Self.soon { window.isWaiting })
        window.cancel()
        await new.value
        #expect(window.flow == .editing(issues: []))
        #expect(await eventually { second.receivedSignals == [.terminate] && !h.store.isSignInInFlight })
    }

    @Test func signInAgainChosenAgainWhileOneRunsShowsOnlyTheNewSignIn() async throws {
        let h = Harness()
        try h.addRecord(RemoteStoreTests.record())
        let first = try Self.waitingChild()
        first.setExitOnSignal(.terminate, code: nil)   // the old child is still stopping
        let second = try Self.waitingChild()
        h.scriptOAuth("reconnect", first)
        h.scriptOAuth("reconnect", second)
        let window = SignInAgainWindow()
        let old = window.start(h.store, "gd")
        #expect(await Self.soon { window.isWaiting })

        let new = window.start(h.store, "gd")   // *Sign in again* chosen from the menu again
        await old.value
        #expect(window.flow == .signingIn(.starting))   // not `.editing`, a window with only *Close*
        #expect(await h.clock.waitForSleepers(3))
        #expect(window.flow == .signingIn(.starting))   // the new run is waiting, not turned down
        h.clock.advance(by: RemoteStore.terminateGrace)   // the old child gets SIGKILL and exits
        #expect(await Self.soon { window.isWaiting })
        #expect(first.receivedSignals == [.terminate, .kill])
        window.cancel()
        await new.value
        #expect(window.flow == nil)
        #expect(await eventually { second.receivedSignals == [.terminate] && !h.store.isSignInInFlight })
    }

    // MARK: - Cancel while saving (review S2)

    @Test func cancelWhileSavingCannotBePressedAndTheStorageIsDone() async throws {
        let h = CompositionHarness(records: [])
        await h.composition.start()
        let added = RemoteRecord(id: "work_drive", displayName: "Work Drive", provider: .googleDrive, autoMount: true,
                                 createdAt: Date(timeIntervalSince1970: 0))
        let url = try #require(URL(string: ConfigCreateFixture.authURL))
        h.remotes.setAddScript([.starting, .openBrowser(url), .waitingForBrowser, .saving, .finished(added)])
        h.remotes.holdList()   // the composition reloads the storage list before it passes `.finished` on
        let window = AddStorageWindow(Self.typed)
        let task = window.signIn { h.composition.addRemote($0) }
        #expect(await Self.soon { window.flow == .signingIn(.saving) && h.remotes.heldLists == 1 })

        #expect(!AddRemoteFlow.canCancel(window.flow))   // both windows disable *Cancel* here
        window.cancel()                                   // pressed anyway (e.g. Escape): it does nothing
        h.remotes.releaseList()
        await task.value
        #expect(window.flow == .done(added))
        let state = await h.state { $0.remotes.map(\.id) == ["work_drive"] }
        #expect(state?.remotes == [added])
    }

    @Test func cancelCanBePressedInEveryOtherSignInStep() throws {
        let url = try #require(URL(string: ConfigCreateFixture.authURL))
        #expect(AddRemoteFlow.canCancel(.signingIn(.starting)))
        #expect(AddRemoteFlow.canCancel(.signingIn(.openBrowser(url), browserURL: url)))
        #expect(AddRemoteFlow.canCancel(.signingIn(.waitingForBrowser, browserURL: url)))
        #expect(!AddRemoteFlow.canCancel(.signingIn(.saving)))
        #expect(AddRemoteFlow.canCancel(.editing(issues: [])))
    }

    // MARK: - Ends that are not a cancel

    @Test func rcloneDyingStillShowsTheFailure() async throws {
        let h = Harness()
        h.scriptEncryptionSet("work_drive")
        let child = try Self.waitingChild()
        h.scriptOAuth("create", child)
        let window = AddStorageWindow(Self.typed)
        let task = window.signIn(h.store)
        #expect(await Self.soon { window.isWaiting })
        child.exit(1)
        await task.value
        #expect(window.flow == .failed("rclone stopped before the storage was saved. Try again."))
        #expect(window.form == Self.typed)
    }

    @Test func aStreamThatEndsWithoutAResultStillFails() async {
        let (stream, sink) = AsyncThrowingStream.makeStream(of: AuthProgress.self)
        sink.yield(.starting)
        sink.yield(.waitingForBrowser)
        sink.finish()
        let state = Mutex<AddRemoteFlowState>(.signingIn(.starting))
        await AddRemoteFlow.follow(stream) { change in state.withLock { $0 = change($0) } }
        #expect(state.withLock { $0 } == .failed(AddRemoteFlow.genericFailureMessage))
    }

    @Test func aFinishedSignInIsDone() async {
        let record = RemoteStoreTests.record()
        let (stream, sink) = AsyncThrowingStream.makeStream(of: AuthProgress.self)
        [.starting, .saving, .finished(record)].forEach { sink.yield($0) }
        sink.finish()
        let state = Mutex<AddRemoteFlowState>(.signingIn(.starting))
        await AddRemoteFlow.follow(stream) { change in state.withLock { $0 = change($0) } }
        #expect(state.withLock { $0 } == .done(record))
    }

    // MARK: - Sign in again

    @Test func cancellingSignInAgainClosesItWithoutAFailure() async throws {
        let h = Harness()
        try h.addRecord(RemoteStoreTests.record())
        let child = try Self.waitingChild()
        h.scriptOAuth("reconnect", child)
        let window = SignInAgainWindow()
        let task = window.start(h.store, "gd")
        #expect(await Self.soon { window.isWaiting })

        window.cancel()
        await task.value
        #expect(window.flow == nil)   // closed, as before it was opened; never "failed"
        #expect(await eventually { child.receivedSignals == [.terminate] && !h.store.isSignInInFlight })
        #expect(h.fs.exists(h.conf("gd")))
    }

    @Test func theLoopAloneTurnsACancelledSignInAgainIntoNoFailure() async throws {
        // Even if the window were left open, the loop reports the cancel as a cancel.
        let h = Harness()
        try h.addRecord(RemoteStoreTests.record())
        let child = try Self.waitingChild()
        h.scriptOAuth("reconnect", child)
        let window = SignInAgainWindow()
        let task = window.start(h.store, "gd")
        #expect(await Self.soon { window.isWaiting })
        task.cancel()
        await task.value
        #expect(window.flow == .editing(issues: []))
        #expect(await eventually { child.receivedSignals == [.terminate] && !h.store.isSignInInFlight })
    }
}

/// The single sign-in slot's tickets (`Flight`, 08 D2): only the flight that owns the slot can mark it as stopping
/// or free it, so a late cancel never lets a new sign-in in while one is really running.
@Suite("Single sign-in slot")
struct SignInSlotTests {
    static func isBusy(_ claim: Flight.Claim) -> Bool { if case .busy = claim { true } else { false } }
    static func isClaimed(_ claim: Flight.Claim) -> Bool { if case .claimed = claim { true } else { false } }
    static func waitsFor(_ claim: Flight.Claim) -> Task<Void, Never>? { if case .after(let t) = claim { t } else { nil } }

    @Test func aLateCancelFromAFlightThatAlreadyEndedDoesNotMarkTheNextOne() {
        var flight = Flight()
        #expect(Self.isClaimed(flight.claim(1)))
        flight.release(1)
        #expect(Self.isClaimed(flight.claim(2)))
        flight.stopping(1, Task {})   // the first flight's cancel, arriving after it had released the slot
        #expect(Self.isBusy(flight.claim(3)))   // the second is really running: turned down at once
    }

    @Test func aWaiterThatNeverOwnedTheSlotCannotMarkOrFreeIt() {
        var flight = Flight()
        let stoppingFirst = Task<Void, Never> {}
        #expect(Self.isClaimed(flight.claim(1)))
        flight.stopping(1, stoppingFirst)
        #expect(Self.waitsFor(flight.claim(2)) == stoppingFirst)
        flight.stopping(2, Task {})   // the waiter is cancelled too
        flight.release(2)
        #expect(Self.waitsFor(flight.claim(3)) == stoppingFirst)   // still the first's stop, still owned by it
        flight.release(1)
        #expect(Self.isClaimed(flight.claim(3)))
        #expect(Self.isBusy(flight.claim(4)))
    }
}
