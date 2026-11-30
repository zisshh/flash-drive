import FlashDriveCore
import SwiftUI

/// The activity window for one remote (01-architecture.md §6.2, §7): what is wrong now, the upload queue with
/// *Upload now* and *Postpone*, and the recent errors from rclone's log, already redacted. Renders an `ActivityModel`
/// from ActivityPresenter and sends `UIAction`s (`uploadNow`, `postpone`, `showLog`); holds no logic.
struct ActivityView: View {
    static let windowID = "activity"

    let remote: RemoteID
    let model: ActivityModel
    let send: (UIAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                WindowTitle(text: model.title)
                Text(model.summary)
                    .foregroundStyle(.secondary)
            }
            if !model.problems.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.problems, id: \.self) { problem in
                        Label {
                            Text(problem)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
            if !model.uploads.isEmpty {
                section(ActivityPresenter.uploadsHeading) {
                    ForEach(model.uploads) { upload in
                        UploadRowView(remote: remote, upload: upload, send: send)
                    }
                }
                .font(.callout)
            }
            section(ActivityPresenter.errorsHeading) {
                if model.errors.isEmpty {
                    Text(ActivityPresenter.noErrorsText)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.errors) { error in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(error.when)
                                .foregroundStyle(.secondary)
                                .frame(width: 70, alignment: .leading)
                            Text(error.text)
                                .lineLimit(3)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .font(.callout)
            HStack {
                Spacer()
                ActionButton(action: model.logAction, send: send)
            }
        }
        .padding(20)
        .frame(width: 480, alignment: .leading)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            content()
        }
    }
}

/// Fixture states for previews and snapshots, through the real ActivityPresenter.
enum ActivityFixtures {
    static let work = MenuFixtures.record("work", "Work Drive", .googleDrive)
    static let now = MenuFixtures.now

    static let log = [
        RcloneLogLine(level: "info", message: "vfs cache: cleaned: objects 12", time: now.addingTimeInterval(-900)),
        RcloneLogLine(level: "error", message: "Photos/beach.heic: Failed to copy: googleapi: Error 403: User rate limit "
                          + "exceeded., userRateLimitExceeded", time: now.addingTimeInterval(-420)),
        RcloneLogLine(level: "error", message: "notes.txt: vfs cache: failed to upload try #3, will retry in 20s: "
                          + "Post \"https://www.googleapis.com/upload/drive/v3/files\": dial tcp: i/o timeout",
                      time: now.addingTimeInterval(-40)),
    ]

    /// (state name, model)
    static let states: [(String, ActivityModel)] = [
        ("uploading-with-errors", ActivityPresenter.model(
            remote: work,
            activity: RemoteActivity(queue: MenuFixtures.workActivity.queue,
                                     transferring: MenuFixtures.workActivity.transferring,
                                     uploadsInProgress: 1, uploadsQueued: 2, erroredFiles: 1, lastError: .rateLimited),
            log: log, now: now)),
        ("everything-uploaded", ActivityPresenter.model(remote: work, activity: RemoteActivity(), log: [], now: now)),
        ("not-mounted", ActivityPresenter.model(remote: work, activity: nil, log: Array(log.prefix(2)), now: now)),
    ]
}

#if !NO_PREVIEW_MACROS  // the Command Line Tools have no Previews macro plugin (scripts/build-clt.sh)
#Preview("Activity: uploading") {
    ActivityView(remote: "work", model: ActivityFixtures.states[0].1, send: { _ in })
}
#endif
