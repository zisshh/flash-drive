import Foundation

/// Wall-clock time and real sleeping. Tests use FakeClock instead.
public struct SystemClock: Clock {
    public init() {}

    public func now() -> Date { Date() }

    public func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}
