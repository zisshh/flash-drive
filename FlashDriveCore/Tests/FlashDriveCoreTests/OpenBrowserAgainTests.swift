import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// *Open the browser again* (§6.3) end to end in Core: rclone's output line → `RemoteStore.add` → `AddRemoteFlow.reduce`
/// → the address the button opens. The views call `actions.openBrowser` with `AddRemoteFlow.openBrowserAgainURL(state)`,
/// as `press` does here.
@Suite("Open the browser again")
struct OpenBrowserAgainTests {
    typealias Harness = RemoteStoreTests.Harness

    /// Runs a sign-in stream through `AddRemoteFlow.follow`, as `AppEnvironment` does.
    final class Flow: Sendable {
        final class Box: Sendable {
            private let state = Mutex<AddRemoteFlowState>(.signingIn(.starting))
            var current: AddRemoteFlowState { state.withLock { $0 } }
            func update(_ change: (AddRemoteFlowState) -> AddRemoteFlowState) { state.withLock { $0 = change($0) } }
        }

        private let box = Box()
        let task: Task<Void, Never>

        init(_ stream: AsyncThrowingStream<AuthProgress, any Error>) {
            let box = box
            task = Task { await AddRemoteFlow.follow(stream) { box.update($0) } }
        }

        var current: AddRemoteFlowState { box.current }
        var isWaiting: Bool {
            if case .signingIn(.waitingForBrowser, _) = current { true } else { false }
        }

        /// What pressing the button would open: nothing when the button is not shown.
        func press() -> [URL] { AddRemoteFlow.openBrowserAgainURL(current).map { [$0] } ?? [] }
    }

    static func waitingSignIn(_ h: Harness) throws -> (Flow, FakeRunningProcess) {
        h.scriptEncryptionSet("google_drive")
        let child = FakeRunningProcess(stderr: try ConfigCreateFixture.lines("drive-auth-url"))
        h.scriptOAuth("create", child)
        return (Flow(h.store.add(RemoteStoreTests.drive)), child)
    }

    @Test func theButtonOpensExactlyTheAddressRclonePrinted() async throws {
        let h = Harness()
        let (flow, child) = try Self.waitingSignIn(h)
        #expect(await eventually { flow.isWaiting })
        let opened = flow.press()
        #expect(opened.map(\.absoluteString) == [ConfigCreateFixture.authURL])
        #expect(flow.press() == opened)   // pressing again opens the same page again

        flow.task.cancel()
        #expect(await eventually { child.receivedSignals == [.terminate] && !h.store.isSignInInFlight })
        _ = await flow.task.value
        #expect(flow.current == .editing(issues: []))
        #expect(flow.press().isEmpty)
    }

    @Test func theTimeoutStillEndsTheWaitAndHidesTheButton() async throws {
        let h = Harness()
        let (flow, child) = try Self.waitingSignIn(h)
        #expect(await eventually { flow.isWaiting })
        #expect(flow.press().count == 1)
        #expect(await h.clock.waitForSleepers(1))
        #expect(h.clock.sleepCalls.first == .seconds(300))   // the timeout is unchanged
        h.clock.advance(by: .seconds(300))
        _ = await flow.task.value
        #expect(child.receivedSignals == [.terminate])
        #expect(flow.current == .failed("Sign-in timed out"))
        #expect(flow.press().isEmpty)
    }
}
