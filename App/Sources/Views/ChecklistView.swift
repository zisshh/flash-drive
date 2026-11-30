import FlashDriveCore
import SwiftUI

/// The first-run checklist window (01-architecture.md §6.4). Renders a `FirstRunChecklist` from
/// FirstRunChecklistBuilder and sends each step's `UIAction`s; holds no logic. `.useBuiltInNFS` is sent as is:
/// the receiver must show the NFS consent sheet (§6.3) before changing any setting.
struct ChecklistView: View {
    static let windowID = "checklist"

    let checklist: FirstRunChecklist
    let send: (UIAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(StatusText.checklistWindowTitle)
                .font(.title2.weight(.semibold))
            ForEach(checklist.steps) { step in
                ChecklistStepView(step: step, send: send)
            }
        }
        .padding(20)
        .frame(width: 520, alignment: .leading)
    }
}

/// One step: state symbol, numbered title, detail (selectable, so commands can be copied by hand) and buttons.
struct ChecklistStepView: View {
    let step: ChecklistStep
    let send: (UIAction) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(tint)
                .accessibilityLabel(accessibilityState)
            VStack(alignment: .leading, spacing: 6) {
                Text("\(step.id.rawValue). \(step.title)")
                    .font(.headline)
                    .foregroundStyle(step.state == .blocked ? .secondary : .primary)
                Text(step.detail)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if !step.actions.isEmpty {
                    ActionButtons(actions: step.actions, send: send)
                        .controlSize(.small)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var symbol: String {
        switch step.state {
        case .done: "checkmark.circle.fill"
        case .todo: "circle"
        case .blocked: "lock.circle"
        }
    }

    private var tint: Color {
        switch step.state {
        case .done: .green
        case .todo: .accentColor
        case .blocked: .secondary
        }
    }

    private var accessibilityState: String {
        switch step.state {
        case .done: "Done"
        case .todo: "To do"
        case .blocked: "Waiting for an earlier step"
        }
    }
}

#if !NO_PREVIEW_MACROS  // the Command Line Tools have no Previews macro plugin (scripts/build-clt.sh)
#Preview("Checklist: no FUSE runtime") {
    ChecklistView(checklist: MenuFixtures.checklist, send: { _ in })
}

#Preview("Checklist: extension off") {
    ChecklistView(checklist: MenuFixtures.extensionOffChecklist, send: { _ in })
}

#Preview("Checklist: rclone quarantined") {
    ChecklistView(checklist: MenuFixtures.quarantinedChecklist, send: { _ in })
}
#endif
