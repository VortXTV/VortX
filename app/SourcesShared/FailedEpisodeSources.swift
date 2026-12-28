import SwiftUI

/// One user-requested exit to an episode page. No stream, queue ticket or playback intent crosses
/// the boundary. The resolver's title/video and the launching account must survive dismissal.
struct FailedEpisodeSources: Identifiable {
    let id = UUID()
    let target: FailedEpisodeSourceTarget
    private let owner: EpisodeSourceOwner
    private let viewer: PlaybackMutationTarget
    private let episodeGeneration: Int
    private let sourceGeneration: Int

    @MainActor init?(current: PlaybackMeta?, resolution: String?, resolvedVideo: CoreVideo? = nil,
                     issued: PlaybackMeta?, preparedLaunch: PlaybackMeta?,
                     hasAlternates: @autoclosure () -> Bool, rows: @autoclosure () -> [FailedEpisodeSourceTarget.Row],
                     account: StremioAccount, viewer: PlaybackMutationTarget, episodeGeneration: Int, sourceGeneration: Int) {
        guard let current, current.type == "series", issued == nil || issued?.libraryId == current.libraryId,
              let videoID = FailedEpisodeSourceTarget.failure(resolution: resolution, issued: issued?.videoId,
                  preparedLaunch: preparedLaunch?.libraryId == current.libraryId ? preparedLaunch?.videoId : nil,
                  current: current.videoId, hasAlternates: hasAlternates()) else { return nil }
        var attempted = [FailedEpisodeSourceTarget.Row]()
        for exact in [current, issued, preparedLaunch].compactMap({ $0 }) where exact.videoId == videoID {
            guard exact.libraryId == current.libraryId, exact.type == "series" else { return nil }
            attempted.append(.init(id: videoID, season: exact.season, episode: exact.episode))
        }
        if let resolvedVideo {
            attempted.append(.init(id: resolvedVideo.id, season: resolvedVideo.season, episode: resolvedVideo.episode))
        }
        guard let target = FailedEpisodeSourceTarget(titleID: current.libraryId, videoID: videoID,
                                                      rows: rows(), attempted: attempted) else { return nil }
        self.target = target
        self.viewer = viewer
        self.episodeGeneration = episodeGeneration
        self.sourceGeneration = sourceGeneration
        owner = EpisodeSourceOwner(core: .shared, account: account)
    }

    @MainActor var isCurrent: Bool {
        let profiles = ProfileStore.shared
        return !profiles.needsPicker && owner.isCurrent && viewer.stillOwnsCurrentContext(core: .shared)
    }

    @MainActor var canPresent: Bool {
        let queue = PlaybackTitleQueue.shared
        return isCurrent && queue.route == nil && queue.editorID == nil
    }

    @MainActor func admits(episode: Int, source: Int) -> Bool {
        episode == episodeGeneration && source == sourceGeneration && canPresent
    }
}

private enum ChooseEpisodeSourcesKey: EnvironmentKey {
    static let defaultValue: (@MainActor (FailedEpisodeSources) -> Bool)? = nil
}

private enum ManualEpisodeSourceKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var chooseEpisodeSources: (@MainActor (FailedEpisodeSources) -> Bool)? {
        get { self[ChooseEpisodeSourcesKey.self] }
        set { self[ChooseEpisodeSourcesKey.self] = newValue }
    }

    var manualEpisodeSourceID: String? {
        get { self[ManualEpisodeSourceKey.self] }
        set { self[ManualEpisodeSourceKey.self] = newValue }
    }
}

/// Reuse the ordinary episode page, including its filters, downloads and manual selection checks.
/// A source group's stream ID alone is insufficient to establish the episode's identity.
struct FailedEpisodeSourcePage: View {
    let request: FailedEpisodeSources
    private var core: CoreBridge { .shared }
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var resolved: Match?
    @State private var attempt = 0
    @State private var timedOut = false
    @State private var retired = false

    private struct Match {
        let meta: CoreMetaItem
        let video: CoreVideo
        let season: Int
        let ordered: [CoreVideo]
    }

    var body: some View {
        Group {
            if retired || !request.isCurrent {
                notice("This episode is no longer available for this profile.")
            } else if let match = resolved {
                #if os(tvOS)
                CoreEpisodeStreams(meta: match.meta, video: match.video, season: match.season,
                                   episodes: match.ordered, autoPlayOnAppear: false,
                                   suppressPreferenceAutoPlay: true, keepsDownloadEpisode: true)
                    .environment(\.manualEpisodeSourceID, match.video.id)
                #else
                iOSEpisodeStreams(meta: match.meta, video: match.video, season: match.season,
                                  seasonEpisodes: match.ordered, autoPlayOnAppear: false,
                                  suppressPreferenceAutoPlay: true, keepsDownloadEpisode: true)
                    .environment(\.manualEpisodeSourceID, match.video.id)
                #endif
            } else {
                notice(nil)
                    .task(id: attempt) {
                        guard !Task.isCancelled, request.canPresent else { return }
                        timedOut = false
                        accept(core.metaDetails)
                        guard resolved == nil else { return }
                        core.loadMeta(type: "series", id: request.target.titleID)
                        do { try await Task.sleep(for: .seconds(15)) } catch { return }
                        if resolved == nil { timedOut = true }
                    }
                    .onReceive(core.metaDetailsPublisher) { accept($0) }
            }
        }
        .onReceive(profiles.$activeID.dropFirst()) { _ in
            if !request.isCurrent { retired = true }
        }
    }

    private func notice(_ message: LocalizedStringKey?) -> some View {
        VStack(spacing: Theme.Space.md) {
            if let message {
                Text(message)
            } else if timedOut {
                Text("This episode could not be matched to your catalog.")
                Button("Try again") { attempt += 1 }.buttonStyle(PrimaryActionStyle())
            } else {
                ProgressView("Finding episode…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(macOS)
        .macBackAffordance()
        #endif
    }

    private func accept(_ details: CoreMetaDetails?) {
        guard resolved == nil, !retired, request.canPresent, let details else { return }
        // Retained display metadata is not a fresh response for this exact provider request.
        let videos = details.appleCWLaunchEpisodes(for: request.target.titleID)
        guard !videos.isEmpty, let meta = details.meta else { return }
        let rows = videos.map { FailedEpisodeSourceTarget.Row(id: $0.id, season: $0.season, episode: $0.episode) }
        guard let index = request.target.index(in: rows), let season = videos[index].season else { return }
        let sorted = videos.sorted {
            ($0.season ?? 0, $0.episode ?? 0, $0.id) < ($1.season ?? 0, $1.episode ?? 0, $1.id)
        }
        resolved = Match(meta: meta, video: videos[index], season: season, ordered: sorted)
    }
}
