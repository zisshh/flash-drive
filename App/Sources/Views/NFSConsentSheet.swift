import FlashDriveCore
import SwiftUI

/// The consent sheet for the experimental built-in mode (01-architecture.md §6.3, §6.4 route a), shown before
/// `allowNFSFallback` is ever set: from the checklist's `.useBuiltInNFS` and from the Settings switch. It says plainly
/// that the local export has no password. *Cancel* is the default button. Text from `NFSConsentText`; no logic.
struct NFSConsentSheet: View {
    /// Set `allowNFSFallback = true`, then `recheckBlocked()`.
    var confirm: () -> Void = {}
    var cancel: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 10) {
                    Text(NFSConsentText.title)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(NFSConsentText.lines, id: \.self) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("•")
                            Text(line)
                                .fontWeight(line == NFSConsentText.unauthenticatedLine ? .semibold : .regular)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button(NFSConsentText.confirmLabel, action: confirm)
                Button(NFSConsentText.cancelLabel, action: cancel)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460, alignment: .leading)
    }
}

#if !NO_PREVIEW_MACROS  // the Command Line Tools have no Previews macro plugin (scripts/build-clt.sh)
#Preview("NFS consent") {
    NFSConsentSheet()
}
#endif
