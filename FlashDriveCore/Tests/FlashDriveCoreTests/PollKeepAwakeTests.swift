import Foundation
import Synchronization
import Testing
@testable import FlashDriveCore

/// Review N2: while a drive has an rclone process, the app holds one process activity that keeps its timers (the
/// poll that holds Finder helper files back) out of App Nap, and ends it with the last drive (01-architecture.md §4.6).
@Suite("Poll keep-awake (App Nap)")
struct PollKeepAwakeTests {
    static let point = URL(fileURLWithPath: "/Users/tester/FlashDrive/x", isDirectory: true)

    static func statuses(_ phases: [MountPhase]) -> [RemoteID: MountStatus] {
        Dictionary(uniqueKeysWithValues: phases.enumerated().map { index, phase in
            let id = RemoteID("r\(index)")
            return (id, MountStatus(remoteID: id, phase: phase, mountPoint: point))
        })
    }

    static let running: [MountPhase] = [.starting(attempt: 1), .mounted(.healthy), .mounted(.offline),
                                        .draining(remaining: 2, reason: .user), .unmounting(.quit),
                                        .unmountStuck(.user), .stopping(next: .failed(.rcUnreachable))]
    static let stopped: [MountPhase] = [.unmounted(lastKnownPending: 0), .unmounted(lastKnownPending: 3),
                                        .blocked(.noFuseRuntime), .preparing,
                                        .backingOff(attempt: 1, until: Date(timeIntervalSince1970: 0),
                                                    last: .rcUnreachable),
                                        .failed(.rcUnreachable)]

    @Test(arguments: running)
    func aRunningDriveWantsIt(_ phase: MountPhase) {
        #expect(PollKeepAwake.wanted(Self.statuses([phase])))
        #expect(PollKeepAwake.wanted(Self.statuses([.unmounted(lastKnownPending: 0), phase])))
    }

    @Test(arguments: stopped)
    func noRunningDriveDoesNot(_ phase: MountPhase) {
        #expect(!PollKeepAwake.wanted(Self.statuses([phase])))
    }

    @Test func noDriveAtAllDoesNot() {
        #expect(!PollKeepAwake.wanted([:]))
    }

    @Test func itBeginsOnceAndEndsOnceWithTheLastDrive() {
        var keep = PollKeepAwake()
        #expect(keep.update([:]) == nil)
        #expect(keep.update(Self.statuses([.starting(attempt: 1)])) == .begin)
        #expect(keep.update(Self.statuses([.mounted(.healthy)])) == nil)
        #expect(keep.update(Self.statuses([.mounted(.healthy), .mounted(.healthy)])) == nil)
        #expect(keep.update(Self.statuses([.mounted(.healthy), .unmounted(lastKnownPending: 0)])) == nil)
        #expect(keep.holding)
        #expect(keep.update(Self.statuses([.unmounted(lastKnownPending: 0), .failed(.rcUnreachable)])) == .end)
        #expect(!keep.holding)
        #expect(keep.update(Self.statuses([.unmounted(lastKnownPending: 0)])) == nil)
        #expect(keep.update(Self.statuses([.mounted(.healthy)])) == .begin)
    }

    @Test func theCompositionHoldsItWhileADriveIsMountedAndLogsEachChangeOnce() async {
        let h = CompositionHarness()
        await h.composition.start()
        #expect(h.keepAwake.calls.isEmpty)
        h.status("work", .starting(attempt: 1))
        #expect(await eventually { h.keepAwake.calls == [.begin(PollKeepAwake.reason)] })
        h.status("work", .mounted(.healthy))
        h.status("home", .mounted(.healthy))
        h.status("home", .unmounted(lastKnownPending: 0))
        _ = await h.state { $0.statuses["home"]?.phase == .unmounted(lastKnownPending: 0) }
        #expect(h.keepAwake.calls == [.begin(PollKeepAwake.reason)])
        h.status("work", .unmounted(lastKnownPending: 0))
        #expect(await eventually { h.keepAwake.calls == [.begin(PollKeepAwake.reason), .end] })
        let lines = h.log.lines.map(\.text).filter { $0.hasPrefix("App Nap") }
        #expect(lines == ["App Nap: off while a drive is mounted, so the poll keeps holding Finder helper files back",
                          "App Nap: allowed again, no drive is mounted"])
    }
}

/// Records what the composition asks of the process activity.
final class RecordingKeepAwake: ProcessActivityHolding {
    enum Call: Equatable, Sendable {
        case begin(String)
        case end
    }

    private let recorded = Mutex<[Call]>([])
    var calls: [Call] { recorded.withLock { $0 } }

    func begin(reason: String) { recorded.withLock { $0.append(.begin(reason)) } }
    func end() { recorded.withLock { $0.append(.end) } }
}
