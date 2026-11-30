import Foundation

/// The quit sheet (01-architecture.md §7 F8), shown when `QuitCoordinating.evaluate()` returns `.confirm`.
public struct QuitSheetModel: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// The first question.
        case asking
        /// *Upload, then quit* is running; `remaining` comes from `QuitCoordinating.uploadThenQuit`.
        case uploading(remaining: Int)
        /// The 10-minute cap ran out with files still pending.
        case timedOut(remaining: Int)
    }

    public var title: String
    public var message: String
    /// The live counter or the time-out sentence; nil while asking.
    public var status: String?
    /// The line under *Quit anyway*.
    public var quitAnywayNote: String
    /// Whether *Upload, then quit* is offered (not while it is already running).
    public var canUploadThenQuit: Bool
    public var isUploading: Bool
}

public enum QuitPresenter {
    public static let title = "Uploads aren't finished"
    public static let uploadThenQuitLabel = "Upload, then quit"
    public static let quitAnywayLabel = "Quit anyway"
    public static let cancelLabel = "Cancel"

    /// `remoteNames`: the storage that still has uploads; empty when unknown.
    public static func model(pendingFiles: Int, pendingBytes: Int64, remoteNames: [String] = [],
                             phase: QuitSheetModel.Phase) -> QuitSheetModel {
        let verb = pendingFiles == 1 ? "hasn't" : "haven't"
        let message = "\(StatusText.files(pendingFiles)) (\(StatusText.bytes(pendingBytes))) \(verb) finished uploading."
        let status: String?
        switch phase {
        case .asking: status = nil
        case .uploading(let remaining):
            status = remaining > 0 ? "Uploading… \(StatusText.files(remaining)) left" : "Finishing…"
        case .timedOut(let remaining):
            let verb = remaining == 1 ? "is" : "are"
            status = "\(StatusText.files(remaining)) \(verb) still uploading after 10 minutes."
        }
        let uploading = if case .uploading = phase { true } else { false }
        return QuitSheetModel(title: title, message: message, status: status,
                              quitAnywayNote: "They'll upload the next time FlashDrive mounts \(names(remoteNames)).",
                              canUploadThenQuit: !uploading, isUploading: uploading)
    }

    private static func names(_ names: [String]) -> String {
        guard let last = names.last else { return "that storage" }
        if names.count == 1 { return last }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }
}
