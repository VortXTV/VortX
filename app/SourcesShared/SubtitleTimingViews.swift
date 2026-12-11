import SwiftUI

// What the player surfaces show of subtitle timing (design 5.10, task A5): the timing notice, and the remote
// switch the community timing rides on. The status lines and rows come from SubtitleTimingCoordinator.page().

/// The timing notice: one short line over the video, never inside an alert and never focusable. The
/// coordinator clears it after `NOTICE_SECONDS`; a newer notice replaces an older one.
struct SubtitleTimingNoticeView: View {
    let notice: SubtitleTimingNotice?

    var body: some View {
        if let notice {
            Text(notice.text)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(.black.opacity(0.72), in: Capsule())
                .allowsHitTesting(false)
                .accessibilityAddTraits(.isStaticText)
                .transition(.opacity)
                .id(notice.id + notice.text)
        }
    }
}

enum SubtitleTimingGates {
    /// The remote switch for community timing (rule 3). The community post keeps its own consent and remote
    /// gates inside the pool client as well.
    static func communityOpen() -> Bool {
        RemoteConfig.snapshot.isFeatureOn("subtitleSync", default: RemoteConfigDefaults.featureSubtitleSync)
    }
}
