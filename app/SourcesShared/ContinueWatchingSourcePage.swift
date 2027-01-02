import SwiftUI

/// An explicit choice on one local queue card. Never substitute a newer profile, video or offset.
struct CWManualSourceRequest: Hashable {
    let card: AppleCWCard
    let title: String
    let owner: PlaybackMutationTarget
    let intent: HomeContinueWatchingSelection.Intent?
    var afterAutomaticLookup = false

    @MainActor var isCurrent: Bool {
        let core = CoreBridge.shared, profiles = ProfileStore.shared
        guard HomeCatalogueStore.shared.watchingOwner?.target == owner,
              owner.stillOwnsCurrentContext(core: core),
              intent?.isCurrent(core: core, profiles: profiles) != false,
              intent == nil || (intent?.source == .local && intent?.context.nativeTarget == owner),
              card.isLocalHistoryCurrent(core: core, profiles: profiles) else { return false }
        return true
    }
}

private enum ManualMovieSourcesKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var manualMovieSources: String? {
        get { self[ManualMovieSourcesKey.self] }
        set { self[ManualMovieSourcesKey.self] = newValue }
    }
}

/// Reuse the existing manual source lists. Only a user press can mount this destination.
/// Episode metadata is resolved before mounting the list. No source is chosen on appearance.
struct CWManualSourcePage: View {
    let request: CWManualSourceRequest
    private var core: CoreBridge { .shared }
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var playback = FullscreenPlaybackGate.shared
    @Environment(\.dismiss) private var dismiss
    @State private var resolved: Match?
    @State private var attempt = 0
    @State private var timedOut = false
    @State private var retired = false

    private struct Match {
        let meta: CoreMetaItem
        let video: CoreVideo
        let season: Int
        let ordered: [CoreVideo]
        let seconds: Double?
    }

    var body: some View {
        let card = request.card
        Group {
            // A player launched by this page owns its own admission. Its first progress write
            // replaces the queue card and must never tear down the presenting view underneath it.
            if retired || (!playback.playerActive && !request.isCurrent) {
                notice("This title is no longer available for this profile.")
            } else if card.type == "movie", card.target(in: []) != nil {
                #if os(tvOS)
                DetailView(type: card.type, id: card.id, suppressPreferenceAutoPlay: true,
                           initialResumeSeconds: card.seconds, initialVideoID: card.videoID,
                           initialContinueWatchingIntent: request.intent)
                    .environment(\.manualMovieSources, card.id)
                #else
                iOSDetailView(id: card.id, type: card.type, title: request.title,
                              initialResumeSeconds: card.seconds, initialVideoID: card.videoID,
                              initialContinueWatchingIntent: request.intent)
                    .environment(\.manualMovieSources, card.id)
                #endif
            } else if card.type != "series" || card.videoID?.isEmpty != false {
                notice("This title could not be matched to a source list.")
            } else if let match = resolved {
                #if os(tvOS)
                CoreEpisodeStreams(meta: match.meta, video: match.video, season: match.season,
                                   episodes: match.ordered, initialStartAtSeconds: match.seconds,
                                   initialContinueWatchingIntent: request.intent, autoPlayOnAppear: false,
                                   suppressPreferenceAutoPlay: true, keepsDownloadEpisode: true)
                    .environment(\.manualEpisodeSourceID, match.video.id)
                #else
                iOSEpisodeStreams(meta: match.meta, video: match.video, season: match.season,
                                  seasonEpisodes: match.ordered, initialStartAtSeconds: match.seconds,
                                  initialContinueWatchingIntent: request.intent, autoPlayOnAppear: false,
                                  suppressPreferenceAutoPlay: true, keepsDownloadEpisode: true)
                    .environment(\.manualEpisodeSourceID, match.video.id)
                #endif
            } else {
                notice(nil)
                    .task(id: attempt) {
                        guard !Task.isCancelled, request.isCurrent else { return }
                        timedOut = false
                        accept(core.metaDetails)
                        guard resolved == nil, request.isCurrent else { return }
                        // Do not turn a finished or timed-out press into another 15-second
                        // lookup. The publisher below still accepts a late matching reply.
                        if request.afterAutomaticLookup, attempt == 0,
                           let path = core.metaDetails?.selected?.metaPath, path.type == card.type,
                           path.id.utf8.elementsEqual(card.id.utf8) {
                            timedOut = true
                            return
                        }
                        core.loadMeta(type: "series", id: card.id)
                        do { try await Task.sleep(for: .seconds(15)) } catch { return }
                        if resolved == nil { timedOut = true }
                    }
                    .onReceive(core.metaDetailsPublisher) { accept($0) }
            }
        }
        .onReceive(profiles.$activeID.dropFirst()) { _ in retireIfNeeded() }
        .onReceive(core.homeHistoryPublished) { _ in retireIfNeeded() }
        .onReceive(core.homeProfilePublished) { _ in retireIfNeeded() }
        .onValueChange(of: playback.playerActive) { active in
            if !active, !request.isCurrent { dismiss() }
        }
    }

    private func retireIfNeeded() {
        if !playback.playerActive && !request.isCurrent { retired = true }
    }

    private func notice(_ message: LocalizedStringKey?) -> some View {
        VStack(spacing: Theme.Space.md) {
            if let message {
                Text(message)
            } else if timedOut {
                Text("This episode could not be matched to your catalog.")
                Button("Try again") { attempt += 1 }.buttonStyle(PrimaryActionStyle())
            } else { ProgressView("Finding episode…") }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(macOS)
        .macBackAffordance()
        #endif
    }

    private func accept(_ details: CoreMetaDetails?) {
        guard resolved == nil, !retired, request.isCurrent, let details,
              let target = request.card.target(in: details, core: core), let episode = target.episode,
              let (meta, videos) = request.card.playbackContext(in: details) else { return }
        guard let video = videos.first(where: {
            $0.id == episode.id && $0.season == episode.season && $0.episode == episode.episode
        }), request.isCurrent else { return }
        resolved = Match(meta: meta, video: video, season: episode.season,
                         ordered: videos.orderedBySeasonEpisode, seconds: target.seconds)
    }
}
