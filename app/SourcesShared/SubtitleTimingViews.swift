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

extension PlayerLocalSubtitleSource {
    /// This pick's cues for the frame rate fix (design 5.7), read off the main actor from the bytes the pick
    /// already holds and only while it still owns them. Nothing is fetched again and the text stays on the
    /// device. ASS styling is flattened to text, as the renderer reads it.
    var subtitleTimingCues: SubtitleTimingCueSource {
        let source = self
        let cues: SubtitleTimingCueSource = {
            guard source.permitsUse() else { return nil }
            let parsed = SubtitleCueRenderer.parse(data: source.data)
            guard !parsed.isEmpty else { return nil }
            var timed: [SubtitleTimedCue] = []
            timed.reserveCapacity(parsed.count)
            for cue in parsed {
                guard let next = SubtitleTimedCue(startSeconds: cue.start, endSeconds: cue.end, text: cue.text) else {
                    return nil
                }
                timed.append(next)
            }
            return source.permitsUse() ? timed : nil
        }
        return cues
    }
}
