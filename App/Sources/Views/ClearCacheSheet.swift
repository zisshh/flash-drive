import FlashDriveCore
import SwiftUI

/// The question *Clear cache…* asks first (01-architecture.md §6.3, §7 F16): the drive is ejected and mounted again,
/// files open from it are interrupted, and how much space it frees. *Cancel* is the default button. Renders a
/// `ClearCacheQuestion` from ClearCachePresenter; holds no logic.
struct ClearCacheSheet: View {
    let question: ClearCacheQuestion
    /// Run `FlashDriveComposition.confirmClearCache(_:)` for the question's remote.
    var confirm: () -> Void = {}
    var cancel: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "externaldrive.badge.xmark")
                    .font(.system(size: 34))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 8) {
                    Text(question.title)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(question.message)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                Button(ClearCachePresenter.confirmLabel, action: confirm)
                Button(ClearCachePresenter.cancelLabel, action: cancel)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440, alignment: .leading)
    }
}

/// Fixture states for previews and snapshots.
enum ClearCacheFixtures {
    /// (state name, question)
    static let states: [(String, ClearCacheQuestion)] = [
        ("work-drive-1-2-gb", ClearCachePresenter.question(id: "work", name: "Work Drive", bytes: 1_288_490_189)),
        ("long-name-820-mb", ClearCachePresenter.question(id: "family", name: "Family Photos and Videos Archive",
                                                          bytes: 820 * 1_048_576)),
        ("size-not-measured-yet", ClearCachePresenter.question(id: "box", name: "Team Box", bytes: nil)),
    ]
}

#if !NO_PREVIEW_MACROS  // the Command Line Tools have no Previews macro plugin (scripts/build-clt.sh)
#Preview("Clear cache") {
    ClearCacheSheet(question: ClearCacheFixtures.states[0].1)
}
#endif
