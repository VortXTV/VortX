import SwiftUI

/// Use the series' trailer, never an episode's sources, next episode or thumbnail URL.
struct EpisodeDetailTrailer: View {
    let parent: CoreMetaItem
    let video: CoreVideo
    let hidden: Bool
    var height: CGFloat = 0

    @AppStorage("stremiox.autoplayTrailers") private var autoplayTrailers = true
    @ReducedMotion private var reduceMotion

    static func permits(parent: CoreMetaItem, video: CoreVideo, hidden: Bool, now: Date) -> Bool {
        guard !hidden, parent.type == "series", !parent.id.isEmpty, !video.id.isEmpty, parent.id != video.id,
              parent.permitsRelease, LiveStationPrivacy.permitsTrailer(parent),
              video.permitsDetailPreview, video.permitsAirInventory, video.permitsCWPlayback(in: parent.id) else { return false }
        guard video.released != nil else { return true }
        return EpisodeDetailPage.airDate(video).map { $0 <= now } == true
    }

    var body: some View {
        if autoplayTrailers, !reduceMotion, Self.permits(parent: parent, video: video, hidden: hidden, now: .now) {
            let trailer = TrailerRequest.from(meta: parent)
            TrailerAutoplayView(metaID: parent.id, type: parent.type, defaultURL: trailer?.playableURL,
                                defaultYouTubeID: trailer?.directURL == nil ? trailer?.youTubeID : nil,
                                detailTitle: parent.name, height: height)
                .id(video.id)
        }
    }
}

/// Source pickers are siblings of the backdrop and can keep it mounted beneath a modal.
struct DetailTrailerCoverKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

private struct DetailTrailerCovers: ViewModifier {
    @State private var covered = false

    func body(content: Content) -> some View {
        content
            .trailerAutoplayCovered(covered)
            .onPreferenceChange(DetailTrailerCoverKey.self) { [binding = $covered] in
                binding.wrappedValue = $0
            }
    }
}

extension View {
    func observeDetailTrailerCovers() -> some View { modifier(DetailTrailerCovers()) }
}
