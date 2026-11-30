import AppKit
import FlashDriveCore
import Network
import Synchronization

/// Turns sleep, wake and network-path changes into `SystemEvent`s (01-architecture.md §7 F6, F7).
/// S9 (AppEnvironment) calls `start()` once and forwards every event to `MountManager.handle(_:)`:
///
///     let observer = SystemEventObserver()
///     observer.start()
///     Task { for await event in observer.events { await mounts.handle(event) } }
///
/// - `NSWorkspace.willSleepNotification` → `.willSleep`, `didWakeNotification` → `.didWake`.
/// - `NWPathMonitor`: `.networkLost` when the path stops being `.satisfied`, `.networkRestored` when it becomes
///   satisfied again. The first update only reports `.networkLost` (starting offline); starting online is silent.
///   Repeated updates with the same reachability are dropped.
///
/// Nothing here blocks: notifications and path updates only yield into the stream.
@MainActor
final class SystemEventObserver {
    let events: AsyncStream<SystemEvent>
    private let sink: AsyncStream<SystemEvent>.Continuation
    private var tokens: [any NSObjectProtocol] = []
    private var monitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "com.example.flashdrive.network-path")

    init() {
        (events, sink) = AsyncStream.makeStream(of: SystemEvent.self, bufferingPolicy: .bufferingNewest(32))
    }

    func start() {
        guard monitor == nil else { return }
        let continuation = sink
        let center = NSWorkspace.shared.notificationCenter
        tokens = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in
                continuation.yield(.willSleep)
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in
                continuation.yield(.didWake)
            },
        ]
        let tracker = ReachabilityTracker()
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { path in
            if let event = tracker.event(online: path.status == .satisfied) {
                continuation.yield(event)
            }
        }
        pathMonitor.start(queue: pathQueue)
        monitor = pathMonitor
    }

    /// Stops observing. The stream stays open, so `start()` may be called again.
    func stop() {
        let center = NSWorkspace.shared.notificationCenter
        for token in tokens { center.removeObserver(token) }
        tokens = []
        monitor?.cancel()
        monitor = nil
    }
}

/// Remembers the last reachability so only changes become events.
private final class ReachabilityTracker: Sendable {
    private let online = Mutex<Bool?>(nil)

    func event(online now: Bool) -> SystemEvent? {
        online.withLock { last in
            defer { last = now }
            switch (last, now) {
            case (nil, false), (true?, false): return .networkLost
            case (false?, true): return .networkRestored
            default: return nil
            }
        }
    }
}
