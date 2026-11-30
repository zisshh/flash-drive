import Foundation

/// The question *Clear cache…* asks first (01-architecture.md §6.3, §7 F16). Clearing ejects the drive, deletes its
/// cache and mounts it again, so a file open from it (a video that is playing) is interrupted; the question says so,
/// and how much space it frees. `UIEffect.askClearCache` carries it; only its *Clear cache* calls
/// `FlashDriveComposition.confirmClearCache(_:)`.
public struct ClearCacheQuestion: Equatable, Sendable {
    public var remoteID: RemoteID
    public var remoteName: String
    /// The allocated size on disk of this remote's cache, the figure the menu's cache line sums
    /// (`RemoteActivity.cacheBytesUsed`). nil while the activity monitor has not measured it yet.
    public var bytes: Int64?
    public var title: String
    public var message: String
}

public enum ClearCachePresenter {
    public static let windowTitle = "Clear cache"
    public static let confirmLabel = "Clear cache"
    /// The default button: the safe choice.
    public static let cancelLabel = "Cancel"

    public static func question(id: RemoteID, name: String, bytes: Int64?) -> ClearCacheQuestion {
        let title = bytes.map { "Remove \(StatusText.bytes($0)) of downloaded copies from this Mac?" }
            ?? "Remove the downloaded copies of \(name) from this Mac?"
        let message = "FlashDrive will eject \(name) and mount it again, so any file open from it, such as a playing "
            + "video, will be interrupted. Your files stay in \(name) and download again when opened."
        return ClearCacheQuestion(remoteID: id, remoteName: name, bytes: bytes, title: title, message: message)
    }
}

/// The open question in the app's window. It is answered at most once: *Clear cache* hands back the remote once,
/// and *Cancel* or closing the window drops it. Closing the window after an answer, or a second click, does nothing.
public struct ClearCacheAsking: Equatable, Sendable {
    public private(set) var question: ClearCacheQuestion?

    public init() {}

    /// Shows `question`; one not answered yet is replaced.
    public mutating func ask(_ question: ClearCacheQuestion) {
        self.question = question
    }

    /// *Clear cache*: the remote to clear, or nil when nothing is open (already answered).
    public mutating func confirm() -> RemoteID? {
        defer { question = nil }
        return question?.remoteID
    }

    /// *Cancel* or the window closing. Returns whether a question was still open.
    @discardableResult
    public mutating func cancel() -> Bool {
        defer { question = nil }
        return question != nil
    }
}
