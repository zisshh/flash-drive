import FlashDriveCore
import SwiftUI

/// One remote in the panel (01-architecture.md §6.2 item 2): name, state chip, one detail line, its buttons and an
/// expandable upload list. Renders a `RemoteRow` from MenuPresenter and sends its `UIAction`s; holds no logic.
/// Every action is a visible button; they wrap onto a second line rather than hiding in a menu.
struct RemoteRowView: View {
    let row: RemoteRow
    let send: (UIAction) -> Void
    @State private var showsUploads: Bool

    /// `showsUploads` only sets the disclosure's starting state (snapshots render the list open).
    init(row: RemoteRow, send: @escaping (UIAction) -> Void, showsUploads: Bool = false) {
        self.row = row
        self.send = send
        _showsUploads = State(initialValue: showsUploads)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 8)
                ChipView(text: row.chip, tone: row.chipTone)
            }
            Text(row.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !row.actions.isEmpty {
                ActionButtons(actions: row.actions, send: send)
                    .controlSize(.small)
            }
            if !row.uploads.isEmpty {
                DisclosureGroup("\(StatusText.uploadsHeading) (\(row.uploads.count))", isExpanded: $showsUploads) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(row.uploads) { upload in
                            UploadRowView(remote: row.id, upload: upload, send: send)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption)
            }
        }
        .padding(.vertical, 4)
    }

}

/// A button labelled from StatusText, with its help text as the tooltip.
struct ActionButton: View {
    let action: UIAction
    let send: (UIAction) -> Void

    var body: some View {
        Button(StatusText.label(for: action)) { send(action) }
            .help(StatusText.help(for: action) ?? StatusText.label(for: action))
    }
}

/// The state chip: a coloured dot and the state in the primary text colour on a lightly tinted capsule, so it reads
/// in both appearances. The colour comes only from the presenter's `Tone`.
struct ChipView: View {
    let text: String
    let tone: Tone

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tone.color)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(tone.color.opacity(0.14), in: Capsule())
        .fixedSize()
    }
}

/// One pending upload: name, progress bar while rclone reports one, the waiting/retry text and its buttons from
/// `MenuPresenter.uploadActions` (no *Upload now* for an item already uploading).
struct UploadRowView: View {
    let remote: RemoteID
    let upload: UploadRow
    let send: (UIAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(upload.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(upload.detail)
                    .foregroundStyle(.secondary)
            }
            if let progress = upload.progress {
                ProgressView(value: progress)
                    .progressViewStyle(BarProgressStyle())
            }
            HStack(spacing: 6) {
                ForEach(Array(MenuPresenter.uploadActions(remote: remote, upload: upload).enumerated()), id: \.offset) { _, action in
                    ActionButton(action: action, send: send)
                }
            }
            .controlSize(.mini)
        }
    }
}

extension Tone {
    var color: Color {
        switch self {
        case .neutral: .secondary
        case .good: .green
        case .busy: .blue
        case .warning: .orange
        case .error: .red
        }
    }
}

#if !NO_PREVIEW_MACROS  // the Command Line Tools have no Previews macro plugin (scripts/build-clt.sh)
#Preview("Rows: every state") {
    ScrollView {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(MenuFixtures.everyState.rows) { row in
                RemoteRowView(row: row, send: { _ in })
                Divider()
            }
        }
        .padding()
    }
    .frame(width: 360, height: 700)
}

#Preview("Row: uploading") {
    RemoteRowView(row: MenuFixtures.menu.rows[0], send: { _ in })
        .padding()
        .frame(width: 360)
}
#endif
