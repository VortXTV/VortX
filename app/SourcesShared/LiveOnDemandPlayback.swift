import SwiftUI

/// This route deliberately has its own provider-bound lookup. A generic title
/// destination can search several installed add-ons for the same public ID.
struct LiveOnDemandDestination: View {
    let snapshot: LiveOnDemandSnapshot
    let entry: LiveOnDemandIndex.Entry
    @ObservedObject private var core = CoreBridge.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var party = WatchPartyLobby.shared
    #if os(tvOS)
    @EnvironmentObject private var presenter: PlayerPresenter
    #else
    @EnvironmentObject private var account: StremioAccount
    @State private var launch: iOSPlayerLaunch?
    #endif
    @State private var owner: (@MainActor () -> Bool)?
    @State private var release: (@MainActor () -> Void)?
    @State private var request = UUID()
    @State private var target: LiveOnDemandMedia.Target?
    @State private var media: LiveOnDemandMedia?
    @State private var failed = false
    @State private var opening = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                if snapshot.selected(entry), !party.connected {
                    Text(verbatim: entry.title.addonDisplayText).font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                    Text(verbatim: entry.origin.addonDisplayText).font(Theme.Typography.label)
                    if let target {
                        Button("Choose another video") { load(nil) }.buttonStyle(.bordered)
                        videoLabel(target)
                    }
                    if failed {
                        unavailable
                    } else if let media {
                        if owner?() != true { unavailable }
                        else if let target { streams(media, target: target) }
                        else if media.targets.isEmpty { unavailable }
                        else {
                            ForEach(media.targets) { video in
                                Button { load(video) } label: {
                                    videoLabel(video)
                                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    } else {
                        ProgressView("Checking this source")
                    }
                } else { Text("This source is no longer available.") }
            }
            .padding(Theme.Space.md)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .task(id: request) { await refresh(request) }
        .onValueChange(of: snapshot.selected(entry) && !party.connected) { current in
            if !current { retire() }
        }
        .onDisappear {
            if !opening { retire() }
        }
        #if !os(tvOS)
        .iOSPlayerCover($launch, account: account, core: core)
        .onValueChange(of: launch?.id) { if $0 == nil { opening = false } }
        #else
        .onValueChange(of: presenter.request?.id) { if $0 == nil { opening = false } }
        #endif
    }

    private var unavailable: some View {
        Group {
            Text("No direct videos are available from this source.")
            Button("Try again") { load(target) }.buttonStyle(.bordered)
        }
    }

    @ViewBuilder private func videoLabel(_ value: LiveOnDemandMedia.Target) -> some View {
        HStack {
            if let season = value.season, let episode = value.episode { Text("S\(season) · E\(episode)") }
            else { Text("Show streams") }
            if let name = value.title { Text(verbatim: name.addonDisplayText) }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func streams(_ media: LiveOnDemandMedia, target: LiveOnDemandMedia.Target) -> some View {
        let indices = media.streams.indices.filter { location(media.streams[$0], target: target) != nil }
        if indices.isEmpty { unavailable }
        else if !recordsProgress(target) {
            Text("This video plays without saving progress or automatically playing another episode.")
                .foregroundStyle(Theme.Palette.textSecondary)
        }
        ForEach(indices, id: \.self) { index in
            let stream = media.streams[index]
            Button { play(stream, target: target) } label: {
                HStack {
                    Label("Play \(index + 1)", systemImage: "play.fill")
                    if let label = stream.name.flatMap(LiveOnDemandIndex.publicLabel) { Text(verbatim: label.addonDisplayText) }
                    Text(verbatim: StreamRanking.signature(stream))
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
            .buttonStyle(.bordered)
            .disabled(opening)
        }
    }

    private func location(_ stream: CoreStream, target: LiveOnDemandMedia.Target) -> URL? {
        let file = stream.behaviorHints?.filename
        guard let raw = stream.url, let url = URL(string: raw), AppleCWCard.permitsPlaybackURL(url),
              AppleCWCard.permitsMediaLocation(url, season: target.season, episode: target.episode, filename: file),
              AppleCWCard.permitsMedia(file, season: target.season, episode: target.episode, filename: file),
              StreamRanking.passesUserFilters(stream) else { return nil }
        return url
    }

    private var valid: Bool {
        !opening && !party.connected && !core.playerActive && !FullscreenPlaybackGate.shared.playerActive &&
            snapshot.selected(entry)
    }

    private func retire() {
        if !opening && !core.playerActive && !FullscreenPlaybackGate.shared.playerActive { release?() }
        owner = nil
        release = nil
        media = nil
        target = nil
    }

    private func load(_ next: LiveOnDemandMedia.Target?) {
        guard valid else { return }
        target = next
        media = nil
        failed = false
        request = UUID()
    }

    private func currentMedia() -> LiveOnDemandMedia? {
        guard valid, owner?() == true, let raw = core.onDemandFrame(provider: entry.source),
              LiveOnDemandMedia.settled(raw) else { return nil }
        return LiveOnDemandMedia(raw, entry: entry, target: target, membership: LiveStationPrivacy.membership,
                                 country: snapshot.country)
    }

    @MainActor private func refresh(_ ticket: UUID) async {
        guard media == nil, !failed, !Task.isCancelled, request == ticket else { return }
        guard valid, let lookup = core.beginOnDemandLookup(type: entry.type, id: entry.titleID,
            provider: entry.source, videoID: target?.id) else { failed = true; return }
        let owns = lookup.current
        owner = owns
        release = lookup.release
        let complete = await core.awaitCWPublication(deadline: .now + .seconds(15), isCurrent: {
            request == ticket && valid && owns()
        }, ready: {
            core.onDemandFrame(provider: entry.source).map(LiveOnDemandMedia.settled) == true
        })
        guard !Task.isCancelled, request == ticket, owner != nil else { return }
        guard complete, let result = currentMedia() else { failed = true; return }
        media = result
    }

    private func recordsProgress(_ video: LiveOnDemandMedia.Target) -> Bool {
        video.id == entry.titleID && snapshot.index.permitsHistory(entry) && core.onDemandMovieUnclaimed(entry.titleID)
    }

    private func play(_ stream: CoreStream, target: LiveOnDemandMedia.Target) {
        guard target == self.target, let current = currentMedia(), current.streams.contains(stream),
              let url = location(stream, target: target) else { failed = true; return }
        let meta = recordsProgress(target) ? PlaybackMeta(libraryId: entry.titleID, videoId: target.id, type: entry.type,
                                                        name: entry.title, poster: nil, season: nil, episode: nil) : nil
        let installation = PlaybackInstallation.token(for: current.base, profile: profiles.activeID?.uuidString ?? "")
        let quality = StreamRanking.signature(stream)
        guard valid, owner?() == true,
              meta == nil || core.loadEnginePlayer(for: stream, sourceGroupID: current.base) else {
            failed = true
            return
        }
        opening = true
        #if os(tvOS)
        presenter.request = PlaybackRequest(url: url, title: entry.title, meta: meta, sourceHint: quality,
            bingeGroup: stream.behaviorHints?.bingeGroup, headers: stream.requestHeaders, sourceStream: stream,
            sourceAddon: entry.origin, sourceInstallation: installation, enginePlayerVideoId: meta?.videoId, wasExplicitPick: true)
        #else
        launch = iOSPlayerLaunch(url: url, title: entry.title, headers: stream.requestHeaders, meta: meta,
            qualityText: quality, bingeGroup: stream.behaviorHints?.bingeGroup, sourceStream: stream,
            sourceAddon: entry.origin, sourceInstallation: installation, enginePlayerVideoId: meta?.videoId, wasExplicitPick: true)
        #endif
    }
}
