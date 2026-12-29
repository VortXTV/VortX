import Foundation

/// This preference belongs to one profile on this device. The viewer also captures
/// account replacement, PIN and profile epochs, including a switch away and back.
@MainActor
struct PostPlayAccess {
    let viewer: RecommendationFeedback.Viewer
    let profile: UUID
    let target: PlaybackMutationTarget
    let owner: EpisodeSourceOwner

    static func optedIn() -> Self? {
        let feedback = RecommendationFeedback.shared
        guard let viewer = feedback.viewer, feedback.postPlayEnabled(for: viewer) else { return nil }
        return Self()
    }

    init?() {
        let target = PlaybackMutationTarget.capture(core: .shared)
        guard let viewer = RecommendationFeedback.shared.viewer,
              let profile = PlayerAutomaticCaptionChoice.preferenceProfile(target, core: .shared) else { return nil }
        self.viewer = viewer
        self.profile = profile
        self.target = target
        owner = EpisodeSourceOwner(legacySources: [], legacyIsCurrent: { true })
    }

    private var current: Bool {
        viewer == RecommendationFeedback.shared.viewer && target.stillOwnsCurrentContext(core: .shared)
    }

    var enabled: Bool { current && RecommendationFeedback.shared.postPlayEnabled(for: viewer) }

    func set(_ enabled: Bool) {
        guard current else { return }
        RecommendationFeedback.shared.setPostPlay(enabled, for: viewer)
        if !enabled { PostPlayCatalog.forget() }
    }
}

/// Reuse bounded, already requested Detail results. Hold no playback URL,
/// episode synopsis or saved list. A request that outlives its owner is inert.
@MainActor
final class PostPlayCatalog {
    private static var recent = [PostPlayCatalog]()
    private let access: PostPlayAccess
    private let id, type: String
    private(set) var related = [MetaPreview]()
    private(set) var order = [MetaPreview]()
    private(set) var aliases = [String]()
    private(set) var finale: PostPlayPolicy.Finale?

    private init(id: String, type: String, access: PostPlayAccess) {
        self.id = id
        self.type = type
        self.access = access
    }

    static func forget() { recent.removeAll() }

    static func capture(id: String, type: String) -> PostPlayCatalog? {
        guard PlayerBrowsePolicy.publicID(id, type: type), let access = PostPlayAccess.optedIn(),
              access.enabled, access.owner.isCurrent else { return nil }
        recent.removeAll { $0.access.viewer != access.viewer || !$0.access.owner.isCurrent }
        if let row = recent.first(where: { $0.id == id && $0.type == type }) { return row }
        let row = PostPlayCatalog(id: id, type: type, access: access)
        if recent.count == 6 { recent.removeFirst() }
        recent.append(row)
        return row
    }

    func setRelated(_ items: [MetaPreview]) {
        guard access.enabled, access.owner.isCurrent else { return }
        let eligible = items.filter { $0.adult?.isAdult != true }
        related = PlayerBrowsePolicy.related(eligible, excluding: [id], type: type).map(PostPlayPolicy.preview)
    }

    func setOrder(_ movies: [MetaPreview], imdb: String, tmdb: Int) {
        guard access.enabled, access.owner.isCurrent, type == "movie",
              id == imdb || PlayerBrowsePolicy.comparisonID(id, type: type) == "tmdb:movie:\(tmdb)" else { return }
        aliases = [imdb, "tmdb:\(tmdb)"]
        order = movies.prefix(512).map(PostPlayPolicy.preview)
    }

    func setFinale(_ evidence: PostPlayPolicy.Finale?) {
        guard access.enabled, access.owner.isCurrent, type == "series" else { return }
        finale = evidence
    }
}

@MainActor
struct PostPlayRequest {
    let id = UUID()
    let picks: [PostPlayPolicy.Pick]
    private let access: PostPlayAccess

    private static var available: Bool {
        let queue = PlaybackTitleQueue.shared
        return queue.route == nil && queue.editorID == nil && queue.count == 0 && !queue.awaitingQueueStart
            && !queue.completionPaused && !WatchPartyLobby.shared.connected
    }

    var canPresent: Bool { Self.available && access.enabled && access.owner.isCurrent }

    init?(meta: PlaybackMeta, target: PlaybackMutationTarget, access: PostPlayAccess?,
          inventory: AppleCWSeriesInventory?) {
        guard let access, target == access.target, access.enabled, access.owner.isCurrent, Self.available,
              let seed = PostPlayCatalog.capture(id: meta.libraryId, type: meta.type),
              let mask = RecommendationFeedback.shared.mask,
              let history = PostPlayPolicy.History(CoreBridge.shared.nativePlaybackSnapshot()) else { return nil }
        if meta.type == "series" {
            guard let last = inventory?.ordered.last, last.season == meta.season, last.episode == meta.episode,
                  seed.finale?.completed(inventory: inventory, current: meta.videoId,
                                         watched: history.episodes[meta.libraryId] ?? []) == true else { return nil }
        } else {
            guard meta.type == "movie", meta.videoId == meta.libraryId, meta.season == nil, meta.episode == nil else { return nil }
        }
        let playing = [meta.libraryId] + seed.aliases
        let guides = FilmWatchOrders.bundled
        let guide = guides?.match(type: meta.type, ids: playing)
        let order = guide?.films(release: FilmOrderChoice.shared.release(for: access.profile)).map {
            MetaPreview(id: $0.imdb, type: "movie", name: $0.title, poster: $0.poster, posterShape: nil, popularity: nil)
        } ?? seed.order
        picks = PostPlayPolicy.picks(type: meta.type, playing: playing, order: order, related: seed.related,
                                     history: history, guides: guides, allowed: mask.allows)
        self.access = access
        guard !picks.isEmpty, canPresent else { return nil }
    }

    /// No re-ranking on Select. A stale card must never open its replacement.
    func destination(_ pick: PostPlayPolicy.Pick) -> PlayerTitleRequest? {
        guard canPresent, picks.contains(pick), let mask = RecommendationFeedback.shared.mask,
              let history = PostPlayPolicy.History(CoreBridge.shared.nativePlaybackSnapshot()),
              !PostPlayPolicy.picks(type: pick.title.type, playing: [], order: [], related: [pick.title],
                                    history: history, guides: FilmWatchOrders.bundled, allowed: mask.allows).isEmpty else { return nil }
        let request = PlayerTitleRequest(title: pick.title, viewer: access.target, owner: access.owner, savedOrder: nil)
        return request.canPresent ? request : nil
    }
}
