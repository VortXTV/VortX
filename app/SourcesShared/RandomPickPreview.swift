import SwiftUI

extension RandomPickPolicy.EpisodeSource {
    init(_ meta: CoreMetaItem) {
        self.init(identity: .init(type: meta.type, id: meta.id), name: meta.name,
                  poster: meta.poster, background: meta.background, videos: meta.videos ?? [])
    }
}

struct RandomPickLibraryRoute {
    let ticket: RandomPickPolicy.Ticket
    let item: CoreCWItem
    let access: RandomPickUIAccess
    let autoPlay: Bool
    var intent: RandomPickPlayIntent? = nil
}

struct RandomPickEpisodeRoute {
    let ticket: RandomPickPolicy.Ticket
    let meta: CoreMetaItem
    let video: CoreVideo
    let orderedEpisodes: [CoreVideo]
    let access: RandomPickUIAccess
    let autoPlay: Bool
    var intent: RandomPickPlayIntent? = nil
}

/// Snapshot the active viewer's filter rules at the deliberate pick. Recheck them and the
/// selected video's watched status at handoff without constructing another random draw.
@MainActor struct EpisodeShuffleAdmission {
    let choice: RandomPickPolicy.Shuffle
    private let snapshot: WholeEpisodeStore.Snapshot?
    private let excluded: Set<String>
    private let inPlayer: Bool
    private let defaultVideoID: String?
    private let title: String
    private let videos: [CoreVideo]

    init?(choice: RandomPickPolicy.Shuffle, meta: CoreMetaItem, core: CoreBridge, profiles: ProfileStore,
          inPlayer: Bool = false) {
        guard meta.type == "series", !meta.indicatesLive,
              let videos = meta.videos, profiles.active?.isKids == false, !profiles.needsPicker,
              profiles.pickerPresentation().pinChallenge == nil, !WatchPartyLobby.shared.connected else { return nil }
        self.choice = choice
        self.title = meta.id
        self.videos = videos
        self.inPlayer = inPlayer
        defaultVideoID = meta.behaviorHints?.defaultVideoId
        let snapshot = WholeEpisodeStore.shared.snapshot(.capture(core: core), core: core)
        self.snapshot = snapshot
        // The provider can expressly flag specials, trailers and unreleased videos even when a
        // regular number and an old date are present. Refuse every copy of a vetoed identity.
        var denied = Set(videos.lazy.filter {
            $0.shuffleVeto || !$0.labelScope.allows(meta.id) || !ReleaseAgenda.episodeHasAired($0.released)
        }.map(\.id))
        guard !core.usesNativeProfileState || snapshot?.choices != nil else { return nil }
        let rows = videos.map { AppleManualEpisodeNavigationCandidate(id: $0.id, season: $0.season, episode: $0.episode) }
        let index = WholeEpisodeIndex(series: meta.id, rows: rows, choices: snapshot?.choices ?? .init(),
                                      defaultVideoID: defaultVideoID, excluded: denied)
        // Validate against the unfiltered series. Filtering a season first could hide a conflicting
        // parent, duplicate video ID or a second video claiming the same numbered slot.
        for row in rows where index.coordinate(row) == nil { denied.insert(row.id) }
        denied.formUnion(index.hidden)
        denied.formUnion(index.omitted)
        excluded = denied
    }

    private func current(core: CoreBridge, profiles: ProfileStore) -> Bool {
        guard core.playerActive == inPlayer, profiles.active?.isKids == false,
              !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil,
              !WatchPartyLobby.shared.connected, let item = core.metaDetails?.meta,
              item.type == "series", item.id == title, !item.indicatesLive,
              item.behaviorHints?.defaultVideoId == defaultVideoID else { return false }
        if let snapshot {
            let store = WholeEpisodeStore.shared
            guard snapshot.revision == store.revision, store.key(snapshot.target, core: core) == snapshot.key else { return false }
        }
        return item.videos == videos
    }

    private func watched(_ rows: [CoreVideo], core: CoreBridge, profiles: ProfileStore) -> Set<String>? {
        guard choice.avoidRepeats else { return [] }
        guard let details = core.metaDetails else { return nil }
        if core.usesNativeProfileState {
            guard details.watchedVideoIds != nil,
                  core.nativePlaybackTargetIsCurrent(.capture(core: core)) else { return nil }
        }
        let local = core.usesNativeProfileState || profiles.activeUsesEngineHistory
            ? core.effectiveWatchedVideoIDs(for: details)
            : profiles.watchedVideoIds(forMeta: title)
        return local.union(TraktEpisodeShadow.watchedVideoIDs(showIdentity: title, videos: rows))
    }

    func candidates(core: CoreBridge, profiles: ProfileStore) -> [CoreVideo] {
        guard current(core: core, profiles: profiles) else { return [] }
        return choice.episodes(videos, watched: watched(videos, core: core, profiles: profiles),
                               excluded: excluded, now: Date())
    }

    func permits(_ video: CoreVideo, core: CoreBridge, profiles: ProfileStore) -> Bool {
        guard current(core: core, profiles: profiles), !excluded.contains(video.id),
              let marks = watched([video], core: core, profiles: profiles)
        else { return false }
        return !marks.contains(video.id) && ReleaseAgenda.episodeHasAired(video.released)
    }
}

extension View {
    func episodeShuffleNotice(_ presented: Binding<Bool>) -> some View {
        alert("Random episode", isPresented: presented) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("No eligible episodes. Wait for your watch history to load, choose the whole series or select Include watched.")
        }
    }
}

/// Uses the existing theme and focusable button styles. Vertical actions also
/// accommodate compact phones, long labels and accessibility text sizes.
struct RandomPickPreviewCard: View {
    let ticket: RandomPickPolicy.Ticket
    let onOpen: () -> Void
    var onPlay: (() -> Void)? = nil
    let onPickAgain: () -> Void
    var shuffle: RandomPickPolicy.Shuffle? = nil
    @State private var privateHelp = false
    @Environment(\.dismiss) private var dismiss

    private var cancelButton: some View {
        Button("Cancel", role: .cancel) { dismiss() }.buttonStyle(ChipButtonStyle())
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Label("Random pick", systemImage: "shuffle")
                    .font(Theme.Typography.eyebrow)
                    .foregroundStyle(Theme.Palette.accent)
                Text(shuffle == nil ? ticket.record.title : ticket.record.subtitle)
                    .font(Theme.Typography.screenTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(shuffle?.label ?? ticket.record.subtitle)
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Button(action: onOpen) { Label("Open", systemImage: "arrow.right") }
                        .buttonStyle(ChipButtonStyle())
                    if let onPlay {
                        Button(action: onPlay) { Label("Play", systemImage: "play.fill") }
                            .buttonStyle(PrimaryActionStyle())
                    }
                    if shuffle != nil {
                        Button { privateHelp = true } label: {
                            Label("How to play privately", systemImage: "eye.slash")
                        }
                        .buttonStyle(ChipButtonStyle())
                        .alert("Private playback", isPresented: $privateHelp) {
                            Button("Choose a source", action: onOpen)
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Open a direct video source’s menu, choose Play privately and confirm. Normal Play may save your progress.")
                        }
                    }
                    Button(action: onPickAgain) { Label("Pick again", systemImage: "shuffle") }
                        .buttonStyle(ChipButtonStyle())
                    if shuffle != nil { cancelButton }
                }
            }
            .padding(Theme.Space.lg)
            .frame(maxWidth: 620, alignment: .leading)
        }
        .vortxDialogSurface()
    }
}


/// Presentation-only preview from Home's resident public shelves. No source or playback authority.
struct HomeSurpriseItem {
    let id: String
    let type: String
    let name: String
    let poster: String?
    let background: String?
    let logo: String?
    let releaseInfo: String?

    init(_ meta: CoreMeta) {
        id = meta.id; type = meta.type; name = meta.name; poster = meta.poster
        background = meta.background; logo = meta.logo; releaseInfo = meta.releaseInfo
    }
    init(_ meta: MetaPreview) {
        id = meta.id; type = meta.type; name = meta.name; poster = meta.poster
        background = nil; logo = nil; releaseInfo = nil
    }
    var homeRecord: RandomPickPolicy.HomeRecord {
        .init(record: .init(identity: .init(type: type, id: id), title: name,
                            subtitle: type.capitalized, metadata: [poster, background, logo, releaseInfo]),
              releaseInfo: releaseInfo)
    }
}

struct HomeSurprisePool {
    var recommendations: [HomeSurpriseItem] = []
    var catalogs: [HomeSurpriseItem] = []
}

struct HomeSurpriseRoute: Identifiable, Hashable {
    let id = UUID()
    let item: HomeSurpriseItem
    let access: RandomPickUIAccess
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Shared touch/desktop/TV action. Build the pool only on a deliberate tap, never in body.
/// A choice opens the normal detail screen; it neither resolves nor auto-plays a source.
struct HomeSurpriseButton: View {
    var isActive = true
    let candidates: () -> HomeSurprisePool
    let onOpen: (HomeSurpriseRoute) -> Void
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var core: CoreBridge
    @State private var session = RandomPickPolicy.Session()
    @State private var message: String?

    var body: some View {
        Button(action: choose) { Label("Surprise me", systemImage: "shuffle") }
            .buttonStyle(ChipButtonStyle())
            .disabled(!isActive)
            .accessibilityHint(Text("Let VortX choose a movie or show from your Home recommendations and catalogs"))
            .alert("Surprise me", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK", role: .cancel) { message = nil }
            } message: { Text(message ?? "") }
    }

    private func choose() {
        guard isActive, let access = RandomPickUIAccess.capture(profiles: profiles, core: core) else {
            message = String(localized: "Choose a profile and let Home finish loading, then try again.")
            return
        }
        let pool = candidates()
        let records = RandomPickPolicy.homeRecords(recommendations: pool.recommendations.map(\.homeRecord),
            catalogs: pool.catalogs.map(\.homeRecord), watchedIDs: WatchedIndex.shared.ids, now: Date())
        var generator = SystemRandomNumberGenerator()
        guard let ticket = session.select(records, profileID: profiles.activeID, scope: "home", using: &generator),
              let item = (pool.recommendations + pool.catalogs).first(where: { $0.homeRecord.record == ticket.record }),
              access.isCurrent(profiles: profiles, core: core) else {
            message = String(localized: "No unwatched movies or shows are ready on Home yet. Let your catalogs load, then try again.")
            return
        }
        onOpen(HomeSurpriseRoute(item: item, access: access))
    }
}

/// Retire an accepted route on account/profile/Kids/PIN changes, like the existing Library pick.
struct HomeSurpriseDestination: View {
    let route: HomeSurpriseRoute
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var core: CoreBridge
    var body: some View {
        if route.access.isNavigationCurrent(profiles: profiles, core: core) {
            #if os(tvOS)
            DetailView(type: route.item.type, id: route.item.id)
            #else
            iOSDetailView(id: route.item.id, type: route.item.type, title: route.item.name,
                          seedBackdrop: route.item.background, seedLogo: route.item.logo)
            #endif
        }
    }
}
