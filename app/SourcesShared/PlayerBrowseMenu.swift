import SwiftUI

/// A title tap stages navigation after playback teardown. No source URL or
/// entitlement is carried from the outgoing movie into the new detail page.
struct PlayerTitleRequest: Identifiable {
    let id = UUID()
    let title: MetaPreview
    let viewer: PlaybackMutationTarget
    let owner: EpisodeSourceOwner
    let savedOrder: PlayerSavedOrder.Authority?

    @MainActor var canPresent: Bool {
        let queue = PlaybackTitleQueue.shared
        return owner.isCurrent && viewer.stillOwnsCurrentContext(core: .shared)
            && PlayerBrowseMenu.viewerReady && queue.route == nil && queue.editorID == nil
            && savedOrder?.isCurrent != false
    }
}

private enum OfferPostPlayKey: EnvironmentKey {
    static let defaultValue: (@MainActor (PostPlayRequest) -> Bool)? = nil
}

private enum ChoosePlayerTitleKey: EnvironmentKey {
    static let defaultValue: (@MainActor (PlayerTitleRequest) -> Bool)? = nil
}

extension EnvironmentValues {
    var offerPostPlay: (@MainActor (PostPlayRequest) -> Bool)? {
        get { self[OfferPostPlayKey.self] }
        set { self[OfferPostPlayKey.self] = newValue }
    }

    var choosePlayerTitle: (@MainActor (PlayerTitleRequest) -> Bool)? {
        get { self[ChoosePlayerTitleKey.self] }
        set { self[ChoosePlayerTitleKey.self] = newValue }
    }
}

enum PlayerDestination: Identifiable {
    case postPlay(PostPlayRequest)
    case sources(FailedEpisodeSources)
    case title(PlayerTitleRequest)

    var id: UUID {
        switch self {
        case .postPlay(let request): return request.id
        case .sources(let request): return request.id
        case .title(let request): return request.id
        }
    }

    @MainActor var canPresent: Bool {
        switch self {
        case .postPlay(let request): return request.canPresent
        case .sources(let request): return request.canPresent
        case .title(let request): return request.canPresent
        }
    }

    @ViewBuilder @MainActor var page: some View {
        switch self {
        case .postPlay(let request):
            PostPlayView(request: request)
        case .sources(let request):
            FailedEpisodeSourcePage(request: request)
        case .title(let request):
            if request.canPresent {
                #if os(tvOS)
                DetailView(type: request.title.type, id: request.title.id,
                           autoPlayOnAppear: false, suppressPreferenceAutoPlay: true)
                #else
                iOSDetailView(id: request.title.id, type: request.title.type,
                              title: request.title.name, seedBackdrop: request.title.poster, autoPlayOnAppear: false)
                #endif
            }
        }
    }
}

extension PlayerBrowsePolicy.Episode {
    init?(_ video: CoreVideo) {
        guard let number = video.episode else { return nil }
        self.init(id: video.id, season: video.season ?? 1, number: number, thumbnail: video.thumbnail,
                  overview: video.overview, released: ReleaseAgenda.automaticEpisodeDate(video.released), title: video.title)
    }
}

/// A short-lived snapshot owned by the active player. Metadata may enrich the
/// rows, but never supplies a new playback target or changes Next ordering.
@MainActor
struct PlayerBrowseMenu {
    typealias Cell = PlayerBrowsePolicy.Cell
    typealias Row = PlayerBrowsePolicy.Row

    var id: UUID { policy.id }
    let meta: PlaybackMeta
    let viewer: PlaybackMutationTarget
    let owner: EpisodeSourceOwner
    let episodeGeneration: Int
    let sourceGeneration: Int
    let remote: Bool
    let catalog: CoreMetaItem?
    let catalogID: String?
    let allowsTitles: Bool
    let allowsShuffle: Bool
    struct ShuffleRequest: Identifiable {
        let id = UUID()
        let drawer: UUID
        let season: Int
        let revision: Int
    }
    var shuffleRequest: ShuffleRequest?
    #if os(macOS)
    private(set) var windowLease = MiniPlayerWindowLease()
    #endif
    private(set) var mini: MiniPlayerOwner?
    private(set) var home: [MetaPreview] = []

    mutating func dock(_ visit: MiniPlayerOwner) {
        mini = visit
        if allowsTitles { home = MiniPlayerHome.titles(for: viewer, excluding: meta) }
        if remote { policy.focus(.init(row: .mini, index: 0)) }
    }

    mutating func refreshHome() {
        guard mini != nil, !home.isEmpty else { return }
        let current = MiniPlayerHome.titles(for: viewer, excluding: meta)
        guard !home.allSatisfy(current.contains) else { return }
        home.removeAll()
        if policy.focus?.row == .home { policy.focus(.init(row: .mini, index: 0)) }
    }
    var policy: PlayerBrowsePolicy
    var posters = [Int: String]()
    var ratings: [Int: [Int: Double]] { policy.ratings }
    var collection = [MetaPreview]()
    var collectionTitle = ""
    private var completedFilms = Set<String>()
    var currentMovieID: String?
    var movieStart: Int? {
        guard let currentMovieID, let index = collection.firstIndex(where: { $0.id == currentMovieID }) else { return nil }
        return min(index + 1, collection.count - 1)
    }
    private(set) var savedOrderProof: PlayerSavedOrder.Proof?
    let recommendationViewer: RecommendationFeedback.Viewer?
    private var loadedSimilar = [MetaPreview]()
    private(set) var similar = [MetaPreview]()
    private(set) var recommendationRevision = 0
    var recommendationNotice: RecommendationNotice?
    #if os(tvOS)
    var recommendationMenuTarget: Cell?
    #endif
    var loading = true
    var imdb: String?

    static var viewerReady: Bool {
        let profiles = ProfileStore.shared
        return profiles.active?.isKids == false && !profiles.needsPicker &&
            profiles.pickerPresentation().pinChallenge == nil
    }

    static func catalogID(for meta: PlaybackMeta) -> String? {
        if PlayerBrowsePolicy.publicID(meta.libraryId, type: meta.type) { return meta.libraryId }
        guard let item = CoreBridge.shared.metaDetails?.meta, item.id == meta.libraryId, item.type == meta.type,
              let key = item.behaviorHints?.defaultVideoId, key.hasPrefix("tt"),
              PlayerBrowsePolicy.publicID(key, type: meta.type) else { return nil }
        return key
    }

    init?(meta: PlaybackMeta, rows: [PlayerBrowsePolicy.Episode], current: String,
          viewer: PlaybackMutationTarget, account: StremioAccount, episodeGeneration: Int,
          sourceGeneration: Int, remote: Bool, canOpenTitles: Bool, canShuffle: Bool = false) {
        let core = CoreBridge.shared
        let owner = EpisodeSourceOwner(core: core, account: account)
        guard Self.viewerReady, viewer.stillOwnsCurrentContext(core: core), owner.isCurrent else { return nil }
        self.meta = meta
        self.viewer = viewer
        recommendationViewer = RecommendationFeedback.shared.viewer
        self.owner = owner
        self.episodeGeneration = episodeGeneration
        self.sourceGeneration = sourceGeneration
        self.remote = remote
        let details = core.metaDetails.flatMap {
            $0.meta?.id == meta.libraryId && $0.meta?.type == meta.type ? $0 : nil
        }
        let resident = details?.meta
        catalog = resident
        allowsShuffle = canShuffle && meta.type == "series" && meta.usesSeriesLifecycle
            && resident?.indicatesLive == false && (resident?.videos?.count ?? 0) > 1
        let canonical = catalog?.behaviorHints?.defaultVideoId
        let lookup = canonical.flatMap { $0.hasPrefix("tt") && PlayerBrowsePolicy.publicID($0, type: meta.type) ? $0 : nil }
            ?? Self.catalogID(for: meta)
        catalogID = lookup
        allowsTitles = canOpenTitles && lookup != nil && ["movie", "series"].contains(meta.type)
        let profiles = ProfileStore.shared
        let watched = profiles.activeUsesEngineHistory
            ? details.map { core.effectiveWatchedVideoIDs(for: $0) } ?? []
            : profiles.watchedVideoIds(forMeta: meta.libraryId)
        let protect = (UserDefaults.standard.object(forKey: "vortx.detail.spoilerSafe") as? Bool ?? true)
            || SpoilerBlurSetting.isEnabled
        let imported = meta.usesSeriesLifecycle
            ? TraktEpisodeShadow.watchedVideoIDs(showIdentity: meta.libraryId, videos: catalog?.videos ?? []) : []
        policy = PlayerBrowsePolicy(ordered: meta.usesSeriesLifecycle ? rows : [], current: current,
                                    watched: watched, protect: protect, now: Date(), additionalWatched: imported)
        guard !policy.episodes.isEmpty || allowsTitles else { return nil }
        if remote { seedRemoteFocus() }
    }

    var isCurrent: Bool {
        owner.isCurrent && viewer.stillOwnsCurrentContext(core: .shared) && Self.viewerReady
            && savedOrderProof?.isCurrent != false
    }

    func matches(_ current: PlaybackMeta?, episode: Int, source: Int) -> Bool {
        current == meta && episode == episodeGeneration && source == sourceGeneration && isCurrent
    }

    var counts: [(Row, Int)] {
        [(.mini, mini == nil ? 0 : MiniPlayerAction.allCases.count),
         (.episodes, policy.episodes.count), (.navigator, navigatorCount),
         (.seasons, policy.seasons.count > 1 ? policy.seasons.count : 0), (.home, home.count),
         (.collection, collection.count), (.related, similar.count)]
    }

    // Fixed search and order slots keep range actions stable when ratings arrive.
    private var firstSection: Int { (policy.navigation.filtered ? 3 : 2) + (allowsShuffle ? 1 : 0) }

    mutating func beginShuffle() {
        guard allowsShuffle, isCurrent, shuffleRequest == nil, policy.canNavigate,
              let season = policy.activeSeason, policy.episodeSearchID == nil else { return }
        shuffleRequest = ShuffleRequest(drawer: id, season: season, revision: policy.navigationRevision)
    }

    var navigatorCount: Int { remote && policy.canNavigate ? firstSection + policy.sections.count : 0 }

    mutating func restoreSelection(from previous: Self) -> Bool {
        guard remote == previous.remote, isCurrent,
              previous.matches(meta, episode: episodeGeneration, source: sourceGeneration),
              policy.restoreRemoteSelection(from: previous.policy) else { return false }
        if previous.policy.focus?.row == .navigator, previous.allowsShuffle != allowsShuffle { return false }
        #if os(macOS)
        windowLease = previous.windowLease
        #endif
        mini = previous.mini
        home = previous.home
        refreshHome()
        posters = previous.posters
        if !previous.loading || !previous.collection.isEmpty {
            guard previous.savedOrderProof?.revalidate() != false else { return false }
            savedOrderProof = previous.savedOrderProof
            guard recommendationViewer == previous.recommendationViewer else { return false }
            loadedSimilar = previous.loadedSimilar
            similar = previous.similar
            recommendationRevision = previous.recommendationRevision
            recommendationNotice = previous.recommendationNotice
            collection = previous.collection
            collectionTitle = previous.collectionTitle
            completedFilms = previous.completedFilms
            currentMovieID = previous.currentMovieID
            imdb = previous.imdb
            loading = previous.loading
            refreshRecommendations()
        }
        return policy.focus.map(contains) ?? true
    }

    mutating func seedRemoteFocus() {
        guard remote, policy.focus == nil else { return }
        if counts.first(where: { $0.1 > 0 })?.0 == .collection, let movieStart {
            policy.focus(Cell(row: .collection, index: movieStart), seed: true)
        } else {
            _ = policy.move(horizontal: 0, vertical: 0, counts: counts)
        }
    }

    func contains(_ cell: Cell) -> Bool {
        counts.contains { $0.0 == cell.row && (0..<$0.1).contains(cell.index) }
    }

    func title(_ cell: Cell) -> MetaPreview? {
        guard contains(cell), allowsTitles else { return nil }
        switch cell.row {
        case .home: return home[cell.index]
        case .collection: return collection[cell.index]
        case .related: return similar[cell.index]
        default: return nil
        }
    }

    func label(_ cell: Cell) -> String {
        guard contains(cell) else { return "" }
        switch cell.row {
        case .episodes:
            let episode = policy.episodes[cell.index]
            let coordinate = "S\(episode.season) E\(episode.number)"
            if policy.navigation.filtered, !policy.concealed(cell.index), let title = episode.title, !title.isEmpty {
                return coordinate + " · " + title.addonDisplayText
            }
            return coordinate
        case .navigator:
            if cell.index == 0 {
                let action = String(localized: "Search episodes")
                let words = policy.navigation.text
                return words.isEmpty ? action : action + " · " + words
            }
            if cell.index == 1 { return String(localized: "Episode order") + " · " + policy.navigation.order.label }
            if allowsShuffle, cell.index == 2 { return String(localized: "Random episode") }
            if cell.index < firstSection { return String(localized: "Show all episodes") }
            return policy.sections[cell.index - firstSection].label
        case .seasons: return "Season \(policy.seasons[cell.index])"
        case .mini: return MiniPlayerAction(rawValue: cell.index)?.label(paused: false) ?? ""
        case .home, .collection, .related: return title(cell)?.name.addonDisplayText ?? ""
        }
    }

    func caption(_ cell: Cell) -> String {
        guard cell.row == .episodes, contains(cell), !policy.concealed(cell.index) else { return "" }
        return PlayerBrowsePolicy.teaser(policy.episodes[cell.index].overview).addonDisplayText
    }

    func score(_ cell: Cell) -> String? {
        if cell.row == .episodes {
            guard contains(cell), !policy.concealed(cell.index) else { return nil }
            let item = policy.episodes[cell.index]
            guard let rating = ratings[item.season]?[item.number], rating.isFinite, rating > 0, rating <= 10 else { return nil }
            return String(format: "%.1f", rating)
        }
        guard cell.row == .related, let rating = title(cell)?.imdbScore else { return nil }
        return String(format: "%.1f", rating)
    }

    func filmWatched(_ cell: Cell) -> Bool {
        guard cell.row == .collection, let film = title(cell) else { return false }
        return completedFilms.contains(film.id)
    }

    func spoken(_ cell: Cell) -> String {
        var text = [label(cell)]
        if cell.row == .navigator {
            if cell.index == 0 && policy.episodes.isEmpty { text.append(String(localized: "No matching episodes")) }
            if cell.index == 1 { text.append(String(localized: "Select to change the episode order.")) }
            if cell.index >= firstSection { text.insert(String(localized: "Episode range"), at: 0) }
        }
        if filmWatched(cell) { text.append("Watched") }
        if let score = score(cell) { text.append("\(score) out of 10") }
        if cell.row == .episodes, contains(cell) {
            if policy.concealed(cell.index) { text.append("Preview hidden") }
            else { text.append(caption(cell)) }
        }
        return text.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    // Keep the virtual remote accessible for long-running shows without
    // materialising hundreds of descriptions on every transport tick.
    var cells: [Cell] {
        counts.flatMap { row, n -> [Cell] in
            let anchor = row == .episodes ? policy.episodeStart ?? 0 : 0
            let range = row == .episodes ? max(0, anchor - 12)..<min(n, anchor + 13) : 0..<n
            return range.map { Cell(row: row, index: $0) }
        }
    }

    func accessibilityID(_ cell: Cell) -> String {
        let base = "\(cell.key).\(id).\(policy.navigationRevision)"
        return cell.row == .related ? base + ".\(recommendationRevision)" : base
    }

    mutating func installCollection(_ result: TMDBClient.CollectionChronology?, saved: PlayerSavedOrder?,
                                    guide: FilmWatchOrders.Match?) {
        guard allowsTitles, meta.type == "movie", collection.isEmpty else { return }
        if let saved, saved.proof.isCurrent {
            savedOrderProof = saved.proof
            collectionTitle = saved.name
            currentMovieID = saved.currentMovieID
            let posters: [MetaPreview] = saved.movies.compactMap { movie in
                guard let film = FilmWatchOrders.bundled?.match(type: movie.type, ids: [movie.id])?.current else { return nil }
                return MetaPreview(id: movie.id, type: movie.type, name: movie.name, poster: film.poster,
                                   posterShape: nil, popularity: nil)
            }
            collection = PlayerBrowsePolicy.addingMoviePosters(to: saved.movies, from: (result?.collection.parts ?? []) + posters)
            seedRemoteFocus()
            return
        }
        if let guide, let viewer = ProfileStore.shared.activeID {
            let release = FilmOrderChoice.shared.release(for: viewer)
            collectionTitle = guide.name + (release ? " · Release order" : " · Story order")
            currentMovieID = guide.current.imdb
            if isCurrent { completedFilms = guide.completed(WatchedIndex.currentMarks()) }
            collection = guide.films(release: release).map {
                MetaPreview(id: $0.imdb, type: "movie", name: $0.title, poster: $0.poster,
                            posterShape: nil, popularity: nil)
            }
            seedRemoteFocus()
            return
        }
        guard let result else { return }
        let id = "tmdb:\(result.currentTMDBID)"
        let titles = result.collection.parts.filter { $0.type == "movie" && PlayerBrowsePolicy.publicID($0.id, type: $0.type) }
        guard titles.count > 1, titles.contains(where: { $0.id == id }) else { return }
        collectionTitle = TMDBClient.collectionRowTitle(result.collection.name)
        currentMovieID = id
        collection = titles
        seedRemoteFocus()
    }

    mutating func installSimilar(_ items: [MetaPreview]) {
        if savedOrderProof != nil {
            collection = PlayerBrowsePolicy.addingMoviePosters(to: collection, from: items)
        }
        var seen = Set([meta.libraryId, currentMovieID, imdb].compactMap { $0 })
        for movie in collection {
            seen.insert(movie.id)
            if let film = FilmWatchOrders.bundled?.match(type: movie.type, ids: [movie.id])?.current {
                seen.formUnion(film.aliases)
            }
        }
        loadedSimilar = PlayerBrowsePolicy.related(items, excluding: seen, type: meta.type)
        loading = false
        refreshRecommendations()
        seedRemoteFocus()
    }

    /// Keep the original results for Undo, without re-running title or collection requests.
    mutating func refreshRecommendations() {
        let feedback = RecommendationFeedback.shared
        let next = recommendationViewer == feedback.viewer ? feedback.visible(loadedSimilar) : []
        guard next != similar else { return }
        let previous = similar
        similar = next
        recommendationRevision &+= 1
        #if os(tvOS)
        recommendationMenuTarget = nil
        #endif
        guard let focus = policy.focus else { seedRemoteFocus(); return }
        guard focus.row == .related else { return }
        if next.isEmpty {
            policy.focus(nil)
            seedRemoteFocus()
        } else {
            // An action can remove its own cell. Return to the poster before another Select.
            let kept = previous.indices.contains(focus.index) ? next.firstIndex(of: previous[focus.index]) : nil
            policy.focus(.init(row: .related, index: kept ?? min(focus.index, next.count - 1)))
        }
    }

    mutating func hideRecommendation(_ index: Int) {
        guard isCurrent, let recommendationViewer, recommendationViewer == RecommendationFeedback.shared.viewer,
              similar.indices.contains(index) else { return }
        recommendationNotice = .init(undo: RecommendationFeedback.shared.hide(similar[index], for: recommendationViewer))
        refreshRecommendations()
    }

    enum Pick {
        case episode(String)
        case title(PlayerTitleRequest)
        case current
    }

    mutating func pick(_ cell: Cell) -> Pick? {
        guard contains(cell), isCurrent else { return nil }
        switch cell.row {
        case .navigator:
            if cell.index == 0 {
                _ = policy.beginEpisodeSearch()
            } else if cell.index == 1 {
                policy.cycleEpisodeOrder()
            } else if allowsShuffle, cell.index == 2 {
                beginShuffle()
            } else if cell.index < firstSection {
                policy.clearEpisodeNavigation(focusEpisode: true)
            } else {
                var next = policy.navigation
                next.jump(to: policy.sections[cell.index - firstSection])
                policy.navigateEpisodes(next, focusEpisode: true)
            }
            return nil
        case .seasons:
            policy.jump(to: policy.seasons[cell.index], focusEpisode: remote)
            return nil
        case .episodes:
            if policy.concealed(cell.index) {
                policy.focus(cell)
                return nil
            }
            let episode = policy.episodes[cell.index]
            guard (episode.released ?? .distantPast) <= Date() else { return nil }
            return episode.id == policy.current ? .current : .episode(episode.id)
        case .mini: return nil
        case .home, .collection, .related:
            guard let title = title(cell) else { return nil }
            if cell.row == .home {
                guard mini != nil, MiniPlayerHome.titles(for: viewer, excluding: meta).contains(title) else { return nil }
            }
            if cell.row == .related {
                guard let recommendationViewer, recommendationViewer == RecommendationFeedback.shared.viewer,
                      RecommendationFeedback.shared.mask?.allows(type: title.type, id: title.id) == true else { return nil }
            }
            let proof = cell.row == .collection ? savedOrderProof : nil
            guard proof?.revalidate() != false else { return nil }
            if title.id == currentMovieID { return .current }
            return .title(PlayerTitleRequest(title: title, viewer: viewer, owner: owner,
                                             savedOrder: proof?.authority))
        }
    }
}
