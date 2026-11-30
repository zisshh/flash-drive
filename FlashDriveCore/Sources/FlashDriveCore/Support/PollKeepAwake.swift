import Foundation
import Synchronization

/// Keeps the app's timers running while a drive is mounted (01-architecture.md §4.6, F20).
///
/// FlashDrive is a menu-bar-only app, so macOS may put it in App Nap when no window is showing, and then defer its
/// timers. The activity monitor's poll (every 5 s) holds Finder helper files back within their 30 s write-back delay,
/// and the drains tick on the same clock, so a deferred poll could let a helper file upload. While at least one drive
/// has an rclone process (from its start until it has stopped), the app holds a process activity that opts out of
/// App Nap but still lets the Mac sleep when idle; it ends when the last drive is unmounted.
///
/// The decision is here and pure; the Foundation call is `SystemProcessActivity`.
public struct PollKeepAwake: Equatable, Sendable {
    /// What the holder must do after a change of the mount statuses.
    public enum Change: Equatable, Sendable {
        case begin
        case end
    }

    /// The reason given to macOS for the activity.
    public static let reason = "Polling mounted drives to hold Finder helper files back"

    public private(set) var holding = false

    public init() {}

    /// Whether any drive has an rclone process that may be holding files: starting, mounted, draining, unmounting
    /// (stuck or not) or stopping. Not while unmounted, blocked, preparing, backing off or failed (no process).
    public static func wanted(_ statuses: [RemoteID: MountStatus]) -> Bool {
        statuses.values.contains { status in
            switch status.phase {
            case .starting, .mounted, .draining, .unmounting, .unmountStuck, .stopping: true
            case .unmounted, .blocked, .preparing, .backingOff, .failed: false
            }
        }
    }

    /// The change to make for `statuses`, or nil when nothing changes (so each begin and end happens once).
    public mutating func update(_ statuses: [RemoteID: MountStatus]) -> Change? {
        let want = Self.wanted(statuses)
        guard want != holding else { return nil }
        holding = want
        return want ? .begin : .end
    }
}

/// Begins and ends the one process activity `PollKeepAwake` decides on.
public protocol ProcessActivityHolding: Sendable {
    func begin(reason: String)
    func end()
}

/// `ProcessInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep)`: opts the app out of App Nap and
/// timer coalescing without preventing the Mac's idle sleep. Holds at most one activity.
public final class SystemProcessActivity: ProcessActivityHolding {
    private let token = Mutex<(any NSObjectProtocol)?>(nil)

    public init() {}

    public func begin(reason: String) {
        token.withLock { held in
            guard held == nil else { return }
            held = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                          reason: reason)
        }
    }

    public func end() {
        token.withLock { held in
            if let activity = held { ProcessInfo.processInfo.endActivity(activity) }
            held = nil
        }
    }
}
