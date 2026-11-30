import Foundation
import Synchronization
@testable import FlashDriveCore

/// A manually advanced clock: `sleep(for:)` suspends until `advance(by:)` moves time past the deadline,
/// so backoff and polling tests run instantly.
///
///     let clock = FakeClock()
///     let task = Task { try await clock.sleep(for: .seconds(2)) }
///     #expect(await clock.waitForSleepers(1))
///     clock.advance(by: .seconds(2))          // the sleeper wakes
///
/// Cancelling a sleeping task makes its `sleep` throw `CancellationError`, like `Task.sleep`.
public final class FakeClock: Clock {
    public static let epoch = Date(timeIntervalSince1970: 1_800_000_000)   // 2027-01-15, a fixed start

    private struct Sleeper {
        var id: UUID
        var deadline: Date
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: Date
        var sleepers: [Sleeper] = []
        var cancelled: Set<UUID> = []
        var sleepCalls: [Duration] = []
    }

    private let state: Mutex<State>

    public init(now: Date = FakeClock.epoch) {
        state = Mutex(State(now: now))
    }

    public func now() -> Date { state.withLock { $0.now } }

    public func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Outcome { case wait, wake, cancel }
                let outcome = state.withLock { s -> Outcome in
                    s.sleepCalls.append(duration)
                    if s.cancelled.remove(id) != nil { return .cancel }
                    if duration <= .zero { return .wake }
                    s.sleepers.append(Sleeper(id: id, deadline: s.now.addingTimeInterval(Self.seconds(duration)),
                                              continuation: continuation))
                    return .wait
                }
                switch outcome {
                case .wait: break
                case .wake: continuation.resume()
                case .cancel: continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let sleeper = state.withLock { s -> Sleeper? in
                guard let index = s.sleepers.firstIndex(where: { $0.id == id }) else {
                    s.cancelled.insert(id)   // cancelled before it started waiting
                    return nil
                }
                return s.sleepers.remove(at: index)
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves time forward and wakes every sleeper whose deadline has passed, earliest first.
    public func advance(by duration: Duration) {
        let due = state.withLock { s -> [Sleeper] in
            s.now = s.now.addingTimeInterval(Self.seconds(duration))
            let now = s.now
            let due = s.sleepers.filter { $0.deadline <= now }.sorted { $0.deadline < $1.deadline }
            s.sleepers.removeAll { $0.deadline <= now }
            return due
        }
        due.forEach { $0.continuation.resume() }
    }

    /// Number of tasks currently suspended in `sleep(for:)`.
    public var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    /// Every duration ever passed to `sleep(for:)`, in call order.
    public var sleepCalls: [Duration] { state.withLock { $0.sleepCalls } }

    /// Yields until at least `count` tasks are sleeping. Returns false if that never happens.
    @discardableResult
    public func waitForSleepers(_ count: Int, maxYields: Int = 10_000) async -> Bool {
        for _ in 0..<maxYields {
            if sleeperCount >= count { return true }
            await Task.yield()
        }
        return sleeperCount >= count
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
