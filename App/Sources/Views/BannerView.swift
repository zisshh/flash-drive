import FlashDriveCore
import SwiftUI

/// The attention banner at the top of the panel (01-architecture.md §6.2 item 1): one sentence and one button.
/// Renders a `Banner` from MenuPresenter; holds no logic.
struct BannerView: View {
    let banner: Banner
    let send: (UIAction) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text(banner.text)
                    .fixedSize(horizontal: false, vertical: true)
                Button(StatusText.label(for: banner.action)) { send(banner.action) }
                    .controlSize(.small)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

#if !NO_PREVIEW_MACROS  // the Command Line Tools have no Previews macro plugin (scripts/build-clt.sh)
#Preview("Banner: rclone missing") {
    BannerView(banner: Banner(text: StatusText.rcloneBannerText(.notFound(searched: [])), action: .openChecklist),
               send: { _ in })
        .padding()
        .frame(width: 360)
}

#Preview("Banner: saved sign-ins locked") {
    BannerView(banner: Banner(text: StatusText.passwordBannerText, action: .retry("work")), send: { _ in })
        .padding()
        .frame(width: 360)
}
#endif
