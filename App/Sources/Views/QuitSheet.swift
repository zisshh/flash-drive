import FlashDriveCore
import SwiftUI

/// The quit sheet (01-architecture.md §7 F8): how many files and bytes haven't uploaded, *Upload, then quit* with a
/// live remaining counter, *Quit anyway* with what happens to the files, and *Cancel*. Renders a `QuitSheetModel`
/// from QuitPresenter; holds no logic.
struct QuitSheet: View {
    let model: QuitSheetModel
    /// Start `QuitCoordinating.uploadThenQuit(timeout:)` and feed its counts back as `.uploading(remaining:)`.
    var uploadThenQuit: () -> Void = {}
    /// SIGTERM everything now; the files stay in the cache (F8).
    var quitAnyway: () -> Void = {}
    var cancel: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.title)
                        .font(.headline)
                    Text(model.message)
                        .fixedSize(horizontal: false, vertical: true)
                    if let status = model.status {
                        HStack(spacing: 8) {
                            if model.isUploading {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Text(status)
                                .monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Text(model.quitAnywayNote)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Button(QuitPresenter.cancelLabel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(QuitPresenter.quitAnywayLabel, action: quitAnyway)
                if model.canUploadThenQuit {
                    Button(QuitPresenter.uploadThenQuitLabel, action: uploadThenQuit)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 440, alignment: .leading)
    }
}

/// Fixture states for previews and snapshots.
enum QuitFixtures {
    private static let pendingBytes: Int64 = 48 * 1_048_576

    /// (state name, model)
    static let states: [(String, QuitSheetModel)] = [
        ("asking", QuitPresenter.model(pendingFiles: 3, pendingBytes: pendingBytes, remoteNames: ["Work Drive"],
                                       phase: .asking)),
        ("uploading-two-left", QuitPresenter.model(pendingFiles: 3, pendingBytes: pendingBytes,
                                                   remoteNames: ["Work Drive"], phase: .uploading(remaining: 2))),
        ("timed-out-two-storages", QuitPresenter.model(pendingFiles: 12, pendingBytes: 1_536 * 1_048_576,
                                                       remoteNames: ["Work Drive", "Team Box"],
                                                       phase: .timedOut(remaining: 1))),
    ]
}

#if !NO_PREVIEW_MACROS  // the Command Line Tools have no Previews macro plugin (scripts/build-clt.sh)
#Preview("Quit: asking") {
    QuitSheet(model: QuitFixtures.states[0].1)
}

#Preview("Quit: uploading") {
    QuitSheet(model: QuitFixtures.states[1].1)
}
#endif
