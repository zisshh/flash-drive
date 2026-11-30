/// Which windows to open, and when. Windows can only be opened once the window opener exists (since fix/statusitem
/// the app sets it at launch, in `AppEnvironment.makeShell`), but the first state, and with it the first-run
/// checklist, could arrive before that. A window asked for without an opener is owed, and opened as soon as the
/// opener exists.
public struct WindowOpenScheduler: Equatable, Sendable {
    private var hasOpener = false
    private var owed: [String] = []
    private var checklistOffered = false

    public init() {}

    /// A window asked for. Returns the windows to open now: this one, or none while there is no opener yet.
    public mutating func request(_ id: String) -> [String] {
        if hasOpener { return [id] }
        if !owed.contains(id) { owed.append(id) }
        return []
    }

    /// The opener exists from now on. Returns the windows owed, in the order they were asked for.
    public mutating func openerArrived() -> [String] {
        hasOpener = true
        defer { owed = [] }
        return owed
    }

    /// A new state. The first-run checklist opens by itself once: the first time a state asks for it with rclone
    /// found (otherwise the menu's own *Set up FlashDrive* row is the way in).
    public mutating func stateArrived(showChecklist: Bool, rcloneFound: Bool, checklist: String) -> [String] {
        guard !checklistOffered, showChecklist, rcloneFound else { return [] }
        checklistOffered = true
        return request(checklist)
    }
}
