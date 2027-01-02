#if os(tvOS)
import SwiftUI
import UIKit

/// The in-player episode list for the bare tvOS AVPlayer (#46). It is hosted inside
/// `AVPlayerViewController.customInfoViewControllers`, the Info-panel tab AVKit reveals when the viewer
/// swipes down on the Siri remote. AVKit owns the focus engine for that panel, so this focusable list never
/// competes with the remote the way a custom overlay would, which is exactly why the tvOS HLS / Dolby-Vision
/// path stays a bare `AVPlayerViewController` instead of routing through `TVPlayerView` (the focus invariant).
///
/// This delivers the "Prefer AVPlayer + in-player episode list" experience the redditors asked for: pick any
/// episode and `onSelect` resolves it through the engine and re-presents the player on the new episode.
struct TVPlayerEpisodePanel: View {
    let episodes: [CoreVideo]
    let currentVideoId: String
    let onSelect: (CoreVideo) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(episodes) { episode in
                        Button { onSelect(episode) } label: {
                            EpisodeRow(episode: episode, isCurrent: episode.id == currentVideoId)
                        }
                        .buttonStyle(.card)
                        .id(episode.id)
                    }
                }
                .padding(60)
            }
            // Land focus / scroll on the episode that's playing so the panel opens where the viewer is.
            .onAppear { proxy.scrollTo(currentVideoId, anchor: .center) }
        }
    }

    /// One episode: thumbnail, SxxExx label, title, and a "now playing" marker on the active episode.
    private struct EpisodeRow: View {
        let episode: CoreVideo
        let isCurrent: Bool

        var body: some View {
            HStack(spacing: 24) {
                AsyncImage(url: episode.thumbnail.flatMap(URL.init(string:))) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    Rectangle().fill(.white.opacity(0.08))
                }
                .frame(width: 214, height: 120)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text(label)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(isCurrent ? Theme.Palette.accent : .secondary)
                        if isCurrent {
                            Image(systemName: "play.fill")
                                .font(.caption2)
                                .foregroundStyle(Theme.Palette.accent)
                        }
                    }
                    Text(verbatim: episode.episodeTitle.addonDisplayText)
                        .font(.title3.weight(.medium))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let overview = episode.overview, !overview.isEmpty {
                        Text(verbatim: overview.addonDisplayParagraph)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        /// "S2E5" / "E5", numeric, not localized (episode numbering is universal).
        private var label: String {
            if let season = episode.season, season > 0 { return "S\(season)E\(episode.episodeNumber)" }
            return "E\(episode.episodeNumber)"
        }
    }
}

/// The in-player source / quality list for the bare tvOS AVPlayer (#46), the companion to the Episodes
/// panel and also hosted in `customInfoViewControllers`. It lists the ranked sources for the playing title,
/// marks the one playing (by ranking signature), and switches to any other without leaving the player. AVKit
/// owns the panel focus, same as the Episodes panel, so the Siri-remote focus invariant holds.
struct TVPlayerSourcesPanel: View {
    let groups: [CoreStreamSourceGroup]
    let currentSignature: String
    let onSelect: (CoreStream) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 28) {
                ForEach(groups, id: \.id) { group in
                    VStack(alignment: .leading, spacing: 12) {
                        if !group.addon.isEmpty {
                            Text(verbatim: group.addon.addonDisplayText).accessibilityAddTraits(.isHeader)
                                .font(.headline)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(Array(group.streams.enumerated()), id: \.offset) { _, stream in
                            if stream.playableURL(isEpisode: true) != nil {
                                Button { onSelect(stream) } label: {
                                    SourceRow(stream: stream, isCurrent: StreamRanking.signature(stream) == currentSignature)
                                }
                                .buttonStyle(.card)
                            }
                        }
                    }
                }
            }
            .padding(60)
        }
    }

    /// One source: the add-on's stream label, with a "now playing" marker on the active source.
    private struct SourceRow: View {
        let stream: CoreStream
        let isCurrent: Bool

        var body: some View {
            HStack(spacing: 16) {
                if isCurrent {
                    Image(systemName: "play.fill").font(.caption).foregroundStyle(Theme.Palette.accent)
                }
                Text(verbatim: label.addonDisplayText)
                    .font(.title3.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Theme.Palette.accent : .primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        /// Mirror of `TVPlayerView.sourceLabel`: the stream name's first line, else the description's, else
        /// a generic fallback.
        private var label: String {
            func firstLine(_ t: String?) -> String {
                (t ?? "").split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            }
            let name = firstLine(stream.name)
            if !name.isEmpty { return name }
            let desc = firstLine(stream.description)
            return desc.isEmpty ? String(localized: "Source") : desc
        }
    }
}

/// Resolve another episode of the playing series to a ready-to-present `PlaybackRequest`, the bare tvOS
/// AVPlayer's twin of `TVPlayerView.play(episode:)` and the iOS `iOSResolveEpisodeStream`. It loads the
/// episode's streams through an isolated bounded collector, waits on the same settle gate (so it lands on
/// the SAME quality the viewer was watching, not the first torrent that answers), ranks the best (honouring
/// the source pin), primes the torrent on the embedded server if the best is one, and hands back a request.
///
/// Re-presenting that request through `PlayerPresenter` re-runs the engine's routing decision: a non-torrent
/// best stays in this bare AVPlayer, a torrent best lands in `TVPlayerView`. @MainActor: touches `CoreBridge`.
@MainActor
func tvResolveEpisodeRequest(video v: CoreVideo, in episodes: [CoreVideo], seriesId: String,
                             seriesName: String, fallbackPoster: String?, continuity: String?,
                             binge: String?, core: CoreBridge, account: StremioAccount) async -> PlaybackRequest? {
    let episodeNumber = v.episodeNumber
    let episode = EpisodePlaybackIdentity.provenEpisodeNumbers(
        season: v.season, episode: episodeNumber
    ).map { DebridEpisode(season: $0.season, episode: $0.episode) }
    let budget = EpisodeResolutionBudget.current
        ?? EpisodeResolutionBudget(episodeID: v.id, origin: .manual, now: ProcessInfo.processInfo.systemUptime)
    guard budget.episodeID == v.id else { return nil }
    let owner = EpisodeSourceOwner(core: core, account: account)
    let choice = SeriesSourceSticky.snapshot(for: seriesId)
    func admitted() -> Bool {
        owner.isCurrent && SeriesSourceSticky.admits(choice)
    }
    guard let settledGroups = await EpisodeSourceCollection.collect(seriesID: seriesId, videoID: v.id,
        season: v.season, episode: v.episode, title: seriesName,
        providers: owner.providers(seriesID: seriesId, videoID: v.id, preferring: choice), wantedAddon: choice.addon,
        deadline: budget.startedAt + NextEpisodePreparationBudget.sourceWindow(wantedAddon: choice.addon, ordinary: SourceSettlementPolicy.maximumWait),
        isSignedIn: VortXSyncManager.shared.isSignedIn, purpose: .advance(nil), isCurrent: admitted), admitted() else { return nil }
    let groups = owner.automaticGroups(settledGroups, choice: choice, season: v.season, episode: v.episode, episodeTitle: v.title)
    let pin = SourcePinStore.shared.effectivePin(SourcePinContext(metaId: seriesId, isSeries: true))
    // The SAME sticky + provider-health terms the player and the preload rank with (diag-21). This is the lane
    // a viewer actually hits by tapping an episode, so ranking it without them would hand that tap to whichever
    // provider answers fastest while the player, one episode later, ranked by the remembered pick - the exact
    // "it switched my source again" report. `seriesId` is the show id, the same key `pin` above uses, and this
    // whole function is series-only by construction (`loadMeta(type: "series", …)`). @MainActor, so reading the
    // main-actor store here needs no snapshot.
    let sticky = choice.source
    // Even the bare AVPlayer's episode picker must resolve the watched source, or leave the choice open.
    let candidates = StreamRanking.rankedCandidates(
        groups, continuity: continuity, binge: binge, pin: pin,
        sticky: sticky, stickyAuthoritative: false,
        preserveChosenRelease: true, desiredAudioLanguage: choice.audioLanguage, qualityFloor: choice.resolution,
        keepInstantSource: choice.keepsInstantSource, strictEpisode: true, episodeTitle: v.title,
        providerPenalty: { ProviderHealth.penaltyActive(addonName: $0) }
    ).filter { !SeriesSourceSticky.rejectedStreams.contains($0.id) }
    var selected: (stream: CoreStream, url: URL, ref: DebridPlaybackRef?)?
    for (index, candidate) in candidates.enumerated() {
        guard admitted(), let legDeadline = EpisodeResolutionBudget.candidateLegDeadline(
            overallDeadline: budget.candidateDeadline, now: ProcessInfo.processInfo.systemUptime,
            isUsenet: candidate.isUsenet, remainingCandidates: candidates.count - index) else { return nil }
        let ref: DebridPlaybackRef?
        if episode != nil, candidate.isTorrent || candidate.isUsenet {
            ref = await BoundedPreloadWorkPool.valueBeforeDeadline(legDeadline) {
                await DebridCoordinator.shared.resolvedPlaybackRef(for: candidate, episode: episode,
                    waitForLocalUsenetNode: candidate.isUsenet,
                    usenetResolveTimeout: .seconds(max(0, legDeadline - ProcessInfo.processInfo.systemUptime)))
            } ?? nil
        } else {
            ref = nil
        }
        guard admitted(), budget.canAdmit(at: ProcessInfo.processInfo.systemUptime) else { return nil }
        if choice.keepsInstantSource, candidate.isTorrent, ref == nil { continue }
        if let url = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
            isUsenet: candidate.isUsenet, resolvedURL: ref?.url,
            fallbackURL: candidate.playableURL(isEpisode: true)
        ) {
            selected = (candidate, url, ref)
            break
        }
    }
    guard let selected, admitted(), budget.canAdmit(at: ProcessInfo.processInfo.systemUptime) else { return nil }
    let stream = selected.stream
    // The watched add-on's own group first when it supplied the row, else whichever add-on did: an automatic
    // pick may fall back to another add-on when the watched release has no row for this episode.
    let supplier = BingePickDiagnostics.supplyingAddon(of: stream, in: groups, chosenAddon: choice.addon)
    let rawBase = groups.first { $0.addon == supplier && $0.streams.contains(stream) }?.id
    let base = rawBase.flatMap { URL(string: $0)?.scheme == nil ? nil : $0 }
    let bindingSucceeded = core.loadEnginePlayer(
        for: stream, videoId: v.id, libraryId: seriesId, base: base, resolvedURL: selected.ref?.url
    )
    let engineVideoID = EpisodePlaybackIdentity.boundVideoID(
        requestedVideoID: v.id, bindingSucceeded: bindingSucceeded
    )
    if selected.ref == nil { tvPrimeTorrentStream(stream) }
    let meta = PlaybackMeta(libraryId: seriesId, videoId: v.id, type: "series",
                            name: seriesName, poster: v.thumbnail ?? fallbackPoster,
                            season: v.season, episode: v.episode)
    let title = "\(seriesName)  ·  S\(v.season ?? 0)E\(v.episodeNumber)"
    return PlaybackRequest(url: selected.url, title: title, meta: meta, episodes: episodes,
                           sourceHint: StreamRanking.signature(stream),
                           torrent: selected.ref == nil && stream.isTorrent,
                           bingeGroup: stream.behaviorHints?.bingeGroup,
                           headers: stream.requestHeaders, debridRef: selected.ref,
                           sourceStream: stream, enginePlayerVideoId: engineVideoID)
}

/// Tell the embedded server to create the torrent engine (POST /{hash}/create) before the player opens its
/// loopback URL, a self-contained copy of `TVPlayerView.prepareTorrent`, since the re-present path resolves
/// the episode/source outside any player view. Stateless and fire-and-forget; a no-op for direct / debrid
/// streams. File-internal (not private) so the Sources-panel switch in RootTabView can prime too.
func tvPrimeTorrentStream(_ stream: CoreStream) {
    guard !PlaybackSettings.torrentsDisabled else { return }
    guard stream.url == nil, let hash = stream.infoHash?.lowercased(),
          let url = URL(string: "\(StremioServer.base)/\(hash)/create") else { return }
    let sources = TorrentTrackers.sources(forHash: hash, streamSources: stream.sources)
    let body: [String: Any] = ["torrent": ["infoHash": hash],
                               "peerSearch": ["sources": sources, "min": 40, "max": 150]]
    guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = data
    URLSession.shared.dataTask(with: request).resume()
}
#endif
