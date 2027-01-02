import Foundation

/// Codable mirrors of the `stremio-core` JSON shapes we read via `CoreBridge`. Field names match the
/// engine's serde output (camelCase, with a few explicit renames). `Core`-prefixed to avoid clashing
/// with the legacy hand-rolled models (MetaPreview, Descriptor, …) during the screen-by-screen migration.

/// A whole-seconds count to a compact timecode: "M:SS" under an hour, "H:MM:SS" past it. The shared
/// "resume 1:03" / "45:12" / "1:12:30" affordance used on Continue Watching cards and the detail
/// primary button (mirrors the webapp's `formatTime`). Returns nil for non-positive input so callers
/// can cleanly omit the badge / suffix when there is nothing to resume.
func resumeTimecode(_ seconds: Double) -> String? {
    // Provider/persisted durations can be finite yet outside Int's range. The upper bound must be
    // strict because Double(Int.max) rounds up on 64-bit platforms; converting that value traps.
    guard seconds.isFinite, seconds >= 1, seconds < Double(Int.max) else { return nil }
    let total = Int(seconds)
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    return h > 0
        ? String(format: "%lld:%02lld:%02lld", Int64(h), Int64(m), Int64(s))
        : String(format: "%lld:%02lld", Int64(m), Int64(s))
}

// MARK: continue_watching_preview

struct CoreCWPreview: Decodable {
    let items: [CoreCWItem]
}

struct CoreCWItem: Decodable, Identifiable, Sendable {
    let id: String
    let type: String
    let name: String
    let poster: String?
    let state: CoreLibState
    /// Library bookkeeping: a removed entry stays in the bucket flagged `removed`,
    /// and watched-from-catalog markers are `temp`. "In the library" means neither.
    var removed: Bool? = nil
    var temp: Bool? = nil
    /// A native Library row for a title watched or started but never saved: listed, not saved membership.
    var previouslyWatched: Bool? = nil
    /// Optional accepted catalog facts; absence means unknown, including older saved rows.
    var genres: [String]? = nil

    /// Lightweight saved rows and suggestions may still carry explicit live hints.
    /// Retain only positive evidence, never a provider's whole hint object.
    struct LiveFlag: Decodable, Equatable, Sendable {
        let marked: Bool
        private var onlySchedule = false
        var defaultVideoId, featuredVideoId: String?
        private enum Video: String, CodingKey { case defaultVideoId, featuredVideoId }
        private enum Key: String, CodingKey, CaseIterable {
            case live, isLive, is_live, scheduled, isScheduled, is_scheduled, hasScheduledVideos, has_scheduled_videos
        }
        init(from decoder: Decoder) {
            if let hints = try? decoder.container(keyedBy: Key.self) {
                let video = try? decoder.container(keyedBy: Video.self)
                defaultVideoId = try? video?.decode(String.self, forKey: .defaultVideoId)
                featuredVideoId = try? video?.decode(String.self, forKey: .featuredVideoId)
                let raised = Key.allCases.filter { (try? hints.decode(Bool.self, forKey: $0)) == true }
                marked = !raised.isEmpty
                onlySchedule = raised == [.hasScheduledVideos] && defaultVideoId == nil && featuredVideoId == nil
            } else {
                marked = (try? decoder.singleValueContainer().decode(Bool.self)) == true
            }
        }

        /// Film and anime catalogues raise the schedule hint on every series, finished ones too.
        /// Alone on a series it is an episode calendar, never a channel.
        func marksLive(type: String, id: String) -> Bool {
            marked && !(onlySchedule && type == "series" && Self.canHaveEpisodeCalendar(id))
        }

        /// Only the number of a known series catalogue. Any other id may belong to a channel, so a lock keeps covering it.
        static func canHaveEpisodeCalendar(_ id: String) -> Bool {
            if isIMDb(id) { return true }
            let parts = id.split(omittingEmptySubsequences: false, whereSeparator: { ":_-".contains($0) })
            guard parts.count == 2 || (parts.count == 3 && ["tv", "series", "show", "anime"].contains(parts[1])),
                  ["kitsu", "mal", "anilist", "anidb", "tmdb", "tvdb", "tvmaze", "trakt", "simkl"].contains(parts[0]) else { return false }
            return (1...10).contains(parts[parts.count - 1].utf8.count) && parts[parts.count - 1].utf8.allSatisfy { (48...57).contains($0) }
        }

        static func isIMDb(_ id: some StringProtocol) -> Bool {
            id.hasPrefix("tt") && (8...12).contains(id.utf8.count) && id.utf8.dropFirst(2).allSatisfy { (48...57).contains($0) }
        }
    }

    var live, isLive, is_live, scheduled, isScheduled, is_scheduled, hasScheduledVideos, has_scheduled_videos, behaviorHints: CoreCWItem.LiveFlag?
    var indicatesLive: Bool {
        [live, isLive, is_live, scheduled, isScheduled, is_scheduled, hasScheduledVideos, has_scheduled_videos]
            .contains { $0?.marked == true } || behaviorHints?.marksLive(type: type, id: id) == true
    }

    enum CodingKeys: String, CodingKey {
        case id = "_id", type, name, poster, state, removed, temp, previouslyWatched, genres
        case live, isLive, is_live, scheduled, isScheduled, is_scheduled, hasScheduledVideos, has_scheduled_videos, behaviorHints
    }

    /// 0…1 watch progress (timeOffset/duration; both in ms).
    var progress: Double {
        guard state.duration > 0 else { return 0 }
        return min(max(state.timeOffset / state.duration, 0), 1)
    }

    /// The saved resume position in whole seconds (`timeOffset` is ms), so a card can show where
    /// playback will pick up ("Resume 1:03"). 0 when nothing has been played into this title.
    var resumeSeconds: Double { max(0, state.timeOffset / 1000) }

    /// Whether this title is effectively FINISHED and should drop out of Continue Watching.
    ///
    /// The engine's `is_in_continue_watching()` is just `time_offset > 0` with no completion check, so a
    /// title watched to the end (or marked watched, or finished on another device and synced down) keeps a
    /// non-zero offset and lingers in the rail forever. The runtime rewind (`finishedWatching`) only fires
    /// from a local play-to-EOF, so nothing catches the marked-watched or watched-elsewhere cases. This is
    /// the data-layer backstop CoreBridge applies before publishing the rail.
    ///
    /// - Movie: finished when it is at/past the engine's own 0.9 credits threshold, OR when the engine
    ///   flagged it watched (`flaggedWatched`/`timesWatched > 0`) AND it is not currently being re-watched.
    ///   A movie the user finished once and is now re-watching has its offset reset to a low/mid value, so
    ///   it sits in the live-in-progress band (`resumeFloor`…0.9); that must KEEP it in the rail so the
    ///   rewatch shows and resumes, even though the watched counters are non-zero. A movie parked at the
    ///   credits, or freshly flagged-watched with no active offset, has no in-progress position and clears.
    /// - Series: Continue Watching membership belongs to the engine/account or the active overlay profile.
    ///   App-side progress cannot prove that a title is a true series finale, so series entries stay present
    ///   here until the authoritative player/engine lifecycle changes membership.
    var isFinished: Bool {
        if EpisodePlaybackIdentity.usesSeriesLifecycle(type: type) { return false }
        let watchedToEnd = progress >= 0.9
        // A live, resumable position (progress above the resume floor but below the finished ceiling)
        // means an active watch/rewatch: keep it even if the watched counters are set.
        let resumeFloor = 0.0
        let inProgress = progress > resumeFloor && progress < 0.9
        if inProgress { return false }
        return watchedToEnd || state.flaggedWatched > 0 || state.timesWatched > 0
    }

    /// A series whose latest episode is finished. The native engine keeps it in Continue Watching with no
    /// offset and flagged watched, so a tap opens the next episode instead of replaying the finished one.
    var isUpNext: Bool {
        EpisodePlaybackIdentity.usesSeriesLifecycle(type: type) && state.flaggedWatched > 0 && state.timeOffset <= 0
    }

    /// The engine's own "has been watched" predicate (upstream `LibraryItem::watched()`:
    /// `times_watched > 0`), driving the Library poster badge (docs/DESIGN-SYSTEM.md section 3,
    /// "Poster card": watched is dim plus a check badge). `LibraryItemMarkAsWatched` and every finished play/episode bump
    /// `timesWatched`; unmark resets it to 0. `flaggedWatched` is deliberately NOT consulted:
    /// upstream documents it as a per-video "watched event sent" latch, not the indicator.
    /// Distinct from `isFinished`, which answers the Continue-Watching prune question.
    var isWatched: Bool { state.timesWatched > 0 }
}

struct CoreLibState: Decodable, Sendable {
    let timeOffset: Double
    let duration: Double
    let videoId: String?
    let lastWatched: String?
    /// Engine watched-bookkeeping. `flaggedWatched` (movies) flips to 1 when a movie is marked/played
    /// to the end; `timesWatched` counts finished plays (movies) or watched episodes (series). Both are
    /// camelCase in the engine's serialization and default to 0 for older/sparser entries that omit them.
    let flaggedWatched: Int
    let timesWatched: Int

    enum CodingKeys: String, CodingKey {
        case timeOffset, duration, videoId = "video_id", lastWatched, flaggedWatched, timesWatched
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        timeOffset = (try c.decodeIfPresent(Double.self, forKey: .timeOffset)) ?? 0
        duration = (try c.decodeIfPresent(Double.self, forKey: .duration)) ?? 0
        videoId = try c.decodeIfPresent(String.self, forKey: .videoId)
        lastWatched = try c.decodeIfPresent(String.self, forKey: .lastWatched)
        flaggedWatched = (try c.decodeIfPresent(Int.self, forKey: .flaggedWatched)) ?? 0
        timesWatched = (try c.decodeIfPresent(Int.self, forKey: .timesWatched)) ?? 0
    }

    /// Explicit memberwise init: declaring `init(from:)` above suppresses the synthesized one, and the
    /// overlay-profile builders in Profiles.swift construct states by hand. The two watched-count fields
    /// default to 0 (the overlay rail does its own finished-movie pruning), so those call sites are
    /// unchanged. `nil` videoId keeps the movie case working.
    init(timeOffset: Double, duration: Double, videoId: String?, lastWatched: String? = nil,
         flaggedWatched: Int = 0, timesWatched: Int = 0) {
        self.timeOffset = timeOffset
        self.duration = duration
        self.videoId = videoId
        self.lastWatched = lastWatched
        self.flaggedWatched = flaggedWatched
        self.timesWatched = timesWatched
    }
}

// MARK: Continue-Watching exact-source resume

extension LastStreamStore.Entry {
    @MainActor var installedServiceID: UUID? {
        guard let service = debridService.flatMap(DebridService.init(rawValue:)) else { return nil }
        return CoreBridge.shared.restoredDebridID(slot: debridOrigin, service: service)
    }
}

/// The URL a Continue-Watching resume should hand the player for the EXACT source this title last played,
/// PLUS whether that URL was freshly minted for that same source. Owner requirement: resume plays THAT
/// source (source #3 the user chose), not a re-run of source selection across all add-ons.
///
/// When the stored entry carries native-debrid provenance (`debridService` + `infoHash`, recorded on play
/// in `LastStreamStore.record`), we mint a FRESH direct link for that same file through the same provider
/// via `DebridCoordinator.reresolve` (a single `requestdl` on TorBox's stored torrentId/fileId, no full
/// add-on re-resolve, no auto-pick. Debrid links are time-limited and expire between sessions, so replaying
/// the stored `url` alone dead-ends on "this source didn't load" and the player then hops across every
/// source (the "Tried N sources" failure); reresolving the SAME source avoids that entirely.
///
/// Fail-soft and provenance-optional: an entry with no debrid ids (a plain-direct or torrent/loopback
/// resume) returns the stored `url` unchanged with `refreshed == false`, so those paths are byte-identical.
/// A debrid entry whose file is genuinely gone (reresolve throws `.notCached`/`.noKey`) also falls back to
/// the stored `url`; the caller's existing player failover is the last resort only when the SAME source is
/// truly unavailable.
@MainActor
enum CWResume {
    /// How recently the stored debrid link must have been minted for a resume to replay it INSTANTLY without
    /// a reresolve round-trip. Debrid direct links live for hours, so a link minted within this window is
    /// almost certainly still valid; a conservative 20 minutes keeps the "quick pause then resume" case
    /// instant while anything older takes the reliable reresolve path.
    private static let freshLinkWindow: TimeInterval = 20 * 60

    /// Resolve the exact stored source to a playable URL. `refreshed` is true when the URL is AUTHORITATIVE
    /// and should be played directly (a freshly minted debrid link, OR a stored link still inside the fresh
    /// window); false only when we fell back to a possibly-stale stored link because the source could not be
    /// reresolved, so the caller keeps its stale-link failover priming. Never throws.
    static func resolvedURL(for entry: LastStreamStore.Entry) async
        -> (url: URL, refreshed: Bool, torrentId: Int?, fileId: Int?) {
        let stored = entry.url.isEmpty ? nil : URL(string: entry.url)
        // A plain direct or peer link does not ask a debrid account for playback.
        guard let serviceRaw = entry.debridService, let service = DebridService(rawValue: serviceRaw) else {
            return (stored ?? URL(fileURLWithPath: "/"), false, nil, nil)
        }
        let origin = entry.installedServiceID
        guard InstalledDebridAccess.shared.permits(origin, service) else {
            return (URL(fileURLWithPath: "/"), false, nil, nil)
        }
        // NZB cloud links also need permission even though they have no torrent hash to renew.
        guard let infoHash = entry.infoHash, !infoHash.isEmpty else {
            return (stored ?? URL(fileURLWithPath: "/"), false, nil, nil)
        }
        // An episodic provider-array fallback needs a positive S/E hint. The original Stremio fileIdx is
        // source provenance only and cannot index a provider-local array. TorBox's stored torrentId+fileId
        // pair is an exact fast path, but a failure there must still close before an unscoped re-add.
        // The stored direct URL is already a concrete file, so return that exact URL unchanged and let the
        // platform decide whether it is safe to replay (raw loopback torrents still require fileIdx).
        let episodeHint = entry.season.flatMap { season in
            entry.episode.flatMap { episode in
                season >= 0 && episode > 0 ? DebridEpisode(season: season, episode: episode) : nil
            }
        }
        let isEpisode = EpisodePlaybackIdentity.isEpisodicContext(
            type: entry.type, season: entry.season, episode: entry.episode,
            videoID: entry.videoId
        )
        let hasExactProviderIDs = service == .torBox
            && entry.debridTorrentId != nil && entry.debridFileId != nil
        if isEpisode, episodeHint == nil, !hasExactProviderIDs {
            return (stored ?? URL(fileURLWithPath: "/"), false, nil, nil)
        }
        // INSTANT RESUME (Step 4): the previous behaviour reresolved a fresh link on EVERY resume, a blocking
        // network round-trip before the player appeared (the "CW resume is slow" regression). But a debrid
        // link minted moments ago is still valid, so when the stored link is inside the fresh window hand it
        // straight back with refreshed:true. The caller plays it immediately and attaches the debridRef, whose
        // ids let the player's own load-failure failover mint a fresh link ONLY if this fresh link somehow
        // dead-ends (strictly safer than today's fallback, which already plays a possibly-STALE stored link).
        if let stored, let savedAt = entry.linkSavedAt {
            let age = Date().timeIntervalSince(savedAt)
            if age >= 0, age < Self.freshLinkWindow,
               EpisodePlaybackIdentity.DeliveryQuery.permitsPlaybackURL(stored, now: Date()) {
                return (stored, true, entry.debridTorrentId, entry.debridFileId)
            }
        }
        // Older than the window (or no mint timestamp): mint a FRESH link for the SAME file through the SAME
        // provider. An older entry may not yet have provider IDs. Carry any verified IDs forward
        // so the next renewal stays pinned to the transfer that supplied this URL.
        if let fresh = try? await DebridCoordinator.shared.reresolve(
            service: service, infoHash: infoHash,
            torrentId: entry.debridTorrentId, fileId: entry.debridFileId, fileIdx: entry.fileIdx,
            episode: episodeHint, requiresSemanticSelection: isEpisode, installedServiceID: origin) {
            return (fresh.url, true, fresh.torrentId, fresh.fileId)
        }
        guard InstalledDebridAccess.shared.permits(origin, service) else {
            return (URL(fileURLWithPath: "/"), false, nil, nil)
        }
        // Same source is genuinely unavailable (evicted / no key): fall back to the stored link, letting the
        // player's existing load-failure failover take over only now.
        return (stored ?? URL(fileURLWithPath: "/"), false, nil, nil)
    }
}

// MARK: board (catalogs_with_extra)

struct CoreBoardState: Decodable {
    /// The engine's `Option<Selected>` for this CatalogsWithExtra field. It is set synchronously by the
    /// same `Load` that starts a search and cleared by `Unload`, so a field that was never loaded (or was
    /// unloaded) serializes `"selected": null`.
    ///
    /// This is the ONLY thing in the payload that separates "never searched" from "searching": `catalogs`
    /// is `[]` in both cases, so a page-count test alone reads an idle field as an in-flight one. Callers
    /// deriving a loading flag must gate on `selected != nil` first.
    let selected: CoreSearchSelected?
    let catalogs: [[CoreCatalogPage]]
}

/// Presence marker for `CatalogsWithExtra.selected`. Nothing app-side needs the selection's CONTENTS (the
/// query and type are already app-side state), only whether a selection exists at all, so this decodes
/// nothing and accepts any payload the engine emits: the object it sends today
/// (`{"type":...,"extra":[["search","..."]]}`), and any future reshape of it.
///
/// The tolerance is load-bearing, not defensive dressing. A throw here would fail the enclosing
/// `CoreBoardState` decode, and a failed decode is read downstream as zero pages, which is the same shape
/// as an idle field. An engine-side rename of `Selected`'s members would then silently turn a real
/// in-flight search into "No results". Decoding nothing cannot throw, so only the key's presence matters.
///
/// JSON `null` never reaches this initializer: `decodeIfPresent`, which the synthesized decoder uses for
/// the optional property above, resolves both a null value and a missing key to `nil` before calling it.
struct CoreSearchSelected: Decodable {
    init(from _: Decoder) throws {}
}

/// A bad row in one provider's title list must not turn a whole page into an error.
/// This tolerance belongs to search results only. Other models keep their strict decoding.
struct CoreSearchCard: Decodable {
    let card: CoreMeta?
    init(from decoder: Decoder) throws {
        let value = try? CoreMeta(from: decoder)
        card = value.flatMap { $0.hiddenFromTitleResults || $0.name.allSatisfy(\.isWhitespace) ? nil : $0 }
    }
}

struct CoreSearchBoard: Decodable {
    struct Page: Decodable {
        let request: CoreResourceRequest
        let content: CoreLoadable<[CoreSearchCard]>?
    }
    let selected: CoreSearchSelected?
    let catalogs: [[Page]]
}

struct CoreCatalogPage: Decodable {
    let pageGeneration: String?
    let request: CoreResourceRequest
    let content: CoreLoadable<[CoreMeta]>?
}

struct CoreResourceRequest: Decodable, Sendable {
    let base: String
    let path: CoreResourcePath
}

struct CoreResourcePath: Decodable, Sendable {
    let resource: String
    let type: String
    let id: String
}

/// Mirrors `Loadable<R, E>` = `#[serde(tag = "type", content = "content")]`:
/// `{"type":"Loading"}` | `{"type":"Ready","content":R}` | `{"type":"Err","content":E}`.
enum CoreLoadable<T: Decodable>: Decodable {
    case loading
    case ready(T)
    case err

    private enum CodingKeys: String, CodingKey { case type, content }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try container.decode(String.self, forKey: .type)
        switch tag {
        case "Ready":
            // These are provider resource payloads, not account/checkpoint authority.
            // One malformed provider must settle as failed without preventing healthy
            // peer catalogs, metadata or streams in the same snapshot from publishing.
            do { self = .ready(try container.decode(T.self, forKey: .content)) }
            catch is DecodingError {
                NSLog("%@", "[core] CoreLoadable invalid Ready payload; treating as terminal (.err)")
                self = .err
            }
        case "Err": self = .err
        case "Loading": self = .loading
        // Any other tag (an engine "Err"-shape rename, or a genuinely errored group with an
        // unknown tag) is TERMINAL, not still-loading. Decoding it as .loading would leave
        // streamLoadProgress stuck at N-1/N and spin the source list forever. Treat it as
        // terminal (.err, which streamLoadProgress already counts as settled) and log the
        // surprise so an engine tag rename is visible instead of silent.
        default:
            NSLog("%@", "[core] CoreLoadable unknown tag '\(tag)'; treating as terminal (.err)")
            self = .err
        }
    }

    var ready: T? { if case let .ready(value) = self { return value } else { return nil } }
    var isLoading: Bool { if case .loading = self { return true } else { return false } }
}

extension CoreLoadable: Sendable where T: Sendable {}

struct CoreMeta: Decodable, Identifiable, Sendable {
    var catalogIdentity: [String] { [type, id] }
    let id: String
    let type: String
    let name: String
    let poster: String?
    let posterShape: String?
    /// The channel mark on live (tv/channel/events) catalog previews; channels publish a `logo`
    /// instead of box-art, so the Live surface's `ChannelTile` prefers it over `poster`. Optional;
    /// VOD previews omit it and decode fine.
    let logo: String?
    // Optional preview details most catalog add-ons include; they power the focused-hero
    // backdrop on the browse pages. All optional so older/sparser add-ons still decode.
    let background: String?
    let description: String?
    let releaseInfo: String?
    /// Rating + genres live in `links` in the engine's catalog-preview serialization (category "imdb"
    /// carries the rating in its name; category "Genres" carries each genre), NOT as top-level fields.
    /// The engine never emits a top-level `imdbRating`/`genres` for a preview, so the old stored
    /// properties decoded nil every time and the featured hero never showed a rating. Read them from
    /// `links` instead, the same place CoreMetaItem (the full detail meta) reads them.
    let links: [CoreLink]?

    /// Some catalogs attach facts directly as well as via links. Keep malformed evidence
    /// distinct from absence without letting one optional field discard a page of titles.
    struct PreviewFact<Value: Decodable & Sendable>: Decodable, Sendable {
        let value: Value?
        init(from decoder: Decoder) { value = try? decoder.singleValueContainer().decode(Value.self) }
    }
    var previewGenres, previewKeywords: PreviewFact<[String]>?
    var previewGenre, previewKeyword: PreviewFact<String>?
    var previewRuntime, previewDuration: PreviewFact<String>?
    var previewRuntimeMinutesField, previewDurationMinutes: PreviewFact<Int>?
    var previewCertification, previewAgeRating, previewContentRating: PreviewFact<String>?
    var previewMPAA, previewMPAARating, previewRated: PreviewFact<String>?
    var previewMaturityRating, previewMaturity, previewParentalRating: PreviewFact<String>?
    var previewRestricted, previewIsRestricted, previewBlocked, previewIsReleased: PreviewFact<Bool>?
    var ageRestricted, isAgeRestricted, age_restricted, is_age_restricted: PreviewFact<Bool>?
    var hiddenFromTitleResults: Bool { liveAllowance.hiddenFromSearch || excludesTitleSearch }

    var excludesTitleSearch: Bool {
        if behaviorHints?.excludesTitleSearch == true { return true }
        let flags = [ageRestricted, isAgeRestricted, age_restricted, is_age_restricted, previewSnakeIsScheduled]
        if flags.contains(where: { $0 != nil && $0?.value != false }) { return true }
        return (links ?? []).contains { link in
            guard link.category.utf8.count <= 64 else { return true }
            let key = link.category.lowercased().filter(\.isLetter)
            guard key == "agerestricted" || key == "isagerestricted" else { return false }
            return link.name.utf8.count > 5 || link.name.lowercased() != "false"
        }
    }
    var previewScheduled, previewIsScheduled, previewSnakeIsScheduled, previewUpcoming, previewUnreleased: PreviewFact<Bool>?
    var previewAliasID: PreviewFact<String>?
    struct StationVideo: Decodable, Sendable {
        let id: String
        var season, episode: Int?
        var conflictingNumbers = false
        private enum Key: CodingKey { case id, season, seasonNumber, season_number, episode, episodeNumber, episode_number }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            id = try fields.decode(String.self, forKey: .id)
            // Retain the ID for station lock checks even when labels are withheld.
            if CoreLink.permitsSearchHint(decoder) {
                func claims(_ keys: [Key]) -> Set<Int> {
                    Set(keys.compactMap { try? fields.decode(CatalogFact.self, forKey: $0).searchNumber })
                }
                let seasons = claims([.season, .seasonNumber, .season_number])
                let episodes = claims([.episode, .episodeNumber, .episode_number])
                conflictingNumbers = seasons.count > 1 || episodes.count > 1
                if !conflictingNumbers { season = seasons.first; episode = episodes.first }
            }
        }
    }
    var stationVideos: PreviewFact<[StationVideo]>?
    // Assigned only by the catalogue publisher. Provider data cannot claim another installation.
    var listingProvider: String?
    var listingCatalog: String?

    /// Optional display hints, never launch IDs. Accept both plain names and labelled rows.
    /// Cap each field during decoding and ignore malformed entries without dropping the card.
    struct SearchNames: Decodable, Sendable {
        let values: [String]
        private struct Field: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }
        init(from decoder: Decoder) {
            func read(_ row: Decoder) -> String? {
                if let value = try? row.singleValueContainer().decode(String.self) { return value }
                let accepted = ["title", "name", "iso_3166_1", "iso_639_1", "region", "country", "language", "type"]
                guard let fields = try? row.container(keyedBy: Field.self),
                      fields.allKeys.allSatisfy({ accepted.contains($0.stringValue) }) else { return nil }
                for key in ["title", "name", "iso_3166_1"] {
                    if let value = try? fields.decode(String.self, forKey: Field(stringValue: key)) { return value }
                }
                return nil
            }
            var names: [String] = []
            if var list = try? decoder.unkeyedContainer() {
                while list.currentIndex < 16, !list.isAtEnd, let item = try? list.superDecoder() {
                    if let value = read(item), value.utf8.count <= 192 { names.append(value) }
                }
            } else if let value = read(decoder), value.utf8.count <= 192 { names.append(value) }
            values = names
        }
    }
    var aliases, alternateTitles, alternativeTitles, alternateNames, aka, transliterations: SearchNames?
    var originalTitle, originalName, snakeOriginalTitle, snakeOriginalName: SearchNames?
    var region, country, countries, originCountry, snakeOriginCountry: SearchNames?
    struct SearchEdition: Decodable, Sendable {
        let value: String?
        let identities: [String]
        private enum Key: CodingKey {
            case id, title, name, label, editionId, editionID, edition_id, cutId, cutID, cut_id, versionId, versionID, version_id
        }
        init(from decoder: Decoder) {
            if let fields = try? decoder.container(keyedBy: Key.self) {
                guard CoreLink.permitsSearchHint(decoder) else { value = nil; identities = []; return }
                let keys: [Key] = [.id, .editionId, .editionID, .edition_id, .cutId, .cutID, .cut_id, .versionId, .versionID, .version_id]
                identities = keys.compactMap { try? fields.decode(CatalogFact.self, forKey: $0).value }
                value = [Key.name, .title, .label].compactMap { try? fields.decode(CatalogFact.self, forKey: $0).value }.first
            } else {
                value = CatalogFact(from: decoder).value
                identities = []
            }
        }
    }
    var season, seasonNumber, editionId, editionID, snakeEditionId, cutId, cutID, snakeCutId: CatalogFact?
    var edition, cut, editionName, cutName, version, variant: SearchEdition?
    var versionId, versionID, snakeVersionId, snakeSeasonNumber: CatalogFact?
    var searchDefaultVideoId, searchFeaturedVideoId: PreviewFact<String>?
    struct SearchSeasons: Decodable, Sendable {
        let numbers: [String]
        private enum Key: String, CodingKey { case season, number, seasonNumber, snake = "season_number" }
        init(from decoder: Decoder) {
            var values: [String] = []
            if var rows = try? decoder.unkeyedContainer() {
                while rows.currentIndex < 512, !rows.isAtEnd, let row = try? rows.superDecoder() {
                    if let fields = try? row.container(keyedBy: Key.self) {
                        guard CoreLink.permitsSearchHint(row) else { continue }
                        let keys = [Key.season, .number, .seasonNumber, .snake].filter(fields.contains)
                        let facts = keys.compactMap { try? fields.decode(CatalogFact.self, forKey: $0).value }
                        if facts.count == keys.count, let value = facts.first, facts.allSatisfy({ $0 == value }) {
                            values.append(value)
                        }
                    } else if let value = CatalogFact(from: row).value {
                        values.append(value)
                    }
                }
            }
            numbers = values
        }
    }
    var seasons: SearchSeasons?
    var previewGeoBlocked, previewHiddenRecommendations, previewSnakeSchedule: PreviewFact<Bool>?
    var previewYear, previewReleaseYear: ReleaseYear?
    var previewReleaseDate, previewFirstAirDate: ReleaseStamp?

    struct ReleaseYear: Decodable, Sendable {
        let value: String?
        init(from decoder: Decoder) {
            let field = try? decoder.singleValueContainer()
            let text = (try? field?.decode(String.self)) ?? (try? field?.decode(Int.self)).map(String.init)
            value = text.flatMap { $0.utf8.count == 4 && $0.utf8.allSatisfy { (48...57).contains($0) } ? $0 : nil }
        }
    }
    var previewExplicit, previewIsExplicit, previewSnakeExplicit: PreviewFact<Bool>?
    var previewSpoiler, previewIsSpoiler, previewSnakeSpoiler: PreviewFact<Bool>?
    var previewAdult, previewIsAdult, previewNSFW, previewIsNSFW: PreviewFact<Bool>?
    var previewSensitive, previewIsSensitive, previewHidden, previewIsHidden: PreviewFact<Bool>?
    var previewDismissed, previewNotInterested, previewIsLive, previewRegionBlocked: PreviewFact<Bool>?
    var previewPrivate, previewIsPrivate, previewLive: PreviewFact<Bool>?
    var previewVisible, previewAvailable, previewRegionAvailable, previewAvailableInRegion: PreviewFact<Bool>?
    var previewAllowedRegions, previewAvailableRegions, previewBlockedRegions: PreviewFact<[String]>?
    var canPlay, allowPlayback: PreviewFact<Bool>?

    typealias LiveAllowance = CoreLink.LiveAllowance
    private(set) var liveAllowance = LiveAllowance()

    /// A sparse or malformed release field must never discard the rest of the catalogue.
    struct ReleaseStamp: Decodable, Sendable {
        let value: String?
        init(from decoder: Decoder) {
            let text = try? decoder.singleValueContainer().decode(String.self)
            value = text.flatMap { (10...35).contains($0.utf8.count) ? $0 : nil }
        }
    }
    var released: ReleaseStamp?
    var releaseDate: ReleaseStamp?

    // Decode optional catalogue facts independently. A malformed hint remains present
    // with a nil value, so a second, conflicting spelling cannot silently win.
    struct CatalogFact: Decodable, Sendable {
        let value: String?
        var searchNumber: Int? {
            guard let value, value.utf8.count <= 4, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(value)
        }
        init(from decoder: Decoder) {
            let input = try? decoder.singleValueContainer()
            if let raw = try? input?.decode(String.self) {
                value = raw.utf8.count <= 64 ? raw : nil
            } else {
                value = (try? input?.decode(Int.self)).map(String.init)
            }
        }
    }
    struct PreviewScore: Decodable, Sendable {
        let value: Double?
        init(from decoder: Decoder) {
            let input = try? decoder.singleValueContainer()
            if let text = try? input?.decode(String.self) {
                value = Self.parse(text)
            } else if let score = try? input?.decode(Double.self), (0...10).contains(score) {
                value = score
            } else { value = nil }
        }

        static func parse(_ raw: String) -> Double? {
            guard raw.utf8.count <= 16 else { return nil }
            let text = raw.trimmingCharacters(in: .whitespaces)
            guard text.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }),
                  let score = Double(text), (0...10).contains(score) else { return nil }
            return score
        }
    }
    var previewIMDbScore, previewSnakeIMDbScore: PreviewScore?
    var voteCount, votes, snakeVoteCount, imdbVotes, snakeIMDbVotes: CatalogFact?
    var status, seriesStatus, snakeSeriesStatus, releaseStage, snakeReleaseStage: CatalogFact?
    var theatricalReleaseDate, digitalReleaseDate, homeReleaseDate, physicalReleaseDate: ReleaseStamp?
    var snakeTheatricalDate, snakeDigitalDate, snakeHomeDate, snakePhysicalDate: ReleaseStamp?

    /// A malformed optional schedule hint must never hide a channel or opt it out of guide reads.
    struct ScheduleHints: Decodable, Sendable {
        let hasScheduledVideos: Bool?
        let indicatesLive: Bool
        let excludesGroupPicks: Bool
        let futureOnly: Bool
        let certificates: [PreviewFact<String>]
        let releaseStamps: [ReleaseStamp]
        let years: [ReleaseYear]
        let edition, cut, editionName, cutName, version, variant: SearchEdition?
        let editionIDs, cutIDs, versionIDs: [String]
        let seasonNumbers: [Int]
        let excludesTitleSearch: Bool
        private enum SearchKey: String, CodingKey {
            case edition, cut, editionId, editionID, cutId, cutID
            case editionName, cutName, version, variant, versionId, versionID, snakeVersion = "version_id"
            case season, seasonNumber, snakeSeason = "season_number"
            case ageRestricted, isAgeRestricted, age_restricted, is_age_restricted
            case snakeEdition = "edition_id", snakeCut = "cut_id"
        }
        let genres, keywords: PreviewFact<[String]>?
        let genre, keyword: PreviewFact<String>?
        let defaultVideoId, featuredVideoId: String?
        let allowedRegions, availableRegions, blockedRegions: PreviewFact<[String]>?
        private enum CodingKeys: String, CodingKey, CaseIterable {
            case explicit, isExplicit, is_explicit, spoiler, isSpoiler, is_spoiler
            case genre, genres, keyword, keywords
            case hasScheduledVideos, live, isLive, adult, isAdult, nsfw, isNSFW, sensitive, isSensitive
            case hidden, isHidden, dismissed, notInterested, regionBlocked, isPrivate, `private`
            case availableInRegion, regionAvailable, available, visible
            case allowedRegions, availableRegions, blockedRegions
            case restricted, isRestricted, blocked, isReleased
            case certification, ageRating, contentRating, mpaa, mpaaRating, rated, maturityRating, maturity, parentalRating
            case released, releaseDate, alternateDate = "release_date", firstAirDate, year, releaseYear, defaultVideoId, featuredVideoId
            case snakeLive = "is_live", snakeSchedule = "has_scheduled_videos"
            case geoBlocked, hiddenFromRecommendations
            case scheduled, isScheduled, is_scheduled, upcoming, unreleased
        }
        init(from decoder: Decoder) {
            let hints = try? decoder.container(keyedBy: CodingKeys.self)
            hasScheduledVideos = try? hints?.decode(Bool.self, forKey: .hasScheduledVideos)
            indicatesLive = [CodingKeys.isLive, .live, .snakeLive, .scheduled, .isScheduled, .is_scheduled, .snakeSchedule].contains { key in
                (try? hints?.decode(Bool.self, forKey: key)) == true
            }
            allowedRegions = try? hints?.decode(PreviewFact<[String]>.self, forKey: .allowedRegions)
            availableRegions = try? hints?.decode(PreviewFact<[String]>.self, forKey: .availableRegions)
            blockedRegions = try? hints?.decode(PreviewFact<[String]>.self, forKey: .blockedRegions)
            let ratings: [CodingKeys] = [.certification, .ageRating, .contentRating, .mpaa, .mpaaRating, .rated,
                                          .maturityRating, .maturity, .parentalRating]
            certificates = ratings.compactMap { try? hints?.decode(PreviewFact<String>.self, forKey: $0) }
            releaseStamps = [CodingKeys.released, .releaseDate, .alternateDate, .firstAirDate].compactMap {
                try? hints?.decode(ReleaseStamp.self, forKey: $0)
            }
            years = [CodingKeys.year, .releaseYear].compactMap { try? hints?.decode(ReleaseYear.self, forKey: $0) }
            let fields = try? decoder.container(keyedBy: SearchKey.self)
            excludesTitleSearch = [SearchKey.ageRestricted, .isAgeRestricted, .age_restricted, .is_age_restricted].contains { key in
                fields?.contains(key) == true && (try? fields?.decode(Bool.self, forKey: key)) != false
            }
            edition = try? fields?.decode(SearchEdition.self, forKey: .edition)
            cut = try? fields?.decode(SearchEdition.self, forKey: .cut)
            editionName = try? fields?.decode(SearchEdition.self, forKey: .editionName)
            cutName = try? fields?.decode(SearchEdition.self, forKey: .cutName)
            version = try? fields?.decode(SearchEdition.self, forKey: .version)
            variant = try? fields?.decode(SearchEdition.self, forKey: .variant)
            versionIDs = [SearchKey.versionId, .versionID, .snakeVersion].compactMap {
                try? fields?.decode(CatalogFact.self, forKey: $0).value
            }
            seasonNumbers = [SearchKey.season, .seasonNumber, .snakeSeason].compactMap {
                try? fields?.decode(CatalogFact.self, forKey: $0).searchNumber
            }
            editionIDs = [SearchKey.editionId, .editionID, .snakeEdition].compactMap {
                try? fields?.decode(CatalogFact.self, forKey: $0).value
            }
            cutIDs = [SearchKey.cutId, .cutID, .snakeCut].compactMap {
                try? fields?.decode(CatalogFact.self, forKey: $0).value
            }
            genre = try? hints?.decode(PreviewFact<String>.self, forKey: .genre)
            keyword = try? hints?.decode(PreviewFact<String>.self, forKey: .keyword)
            genres = try? hints?.decode(PreviewFact<[String]>.self, forKey: .genres)
            keywords = try? hints?.decode(PreviewFact<[String]>.self, forKey: .keywords)
            defaultVideoId = try? hints?.decode(String.self, forKey: .defaultVideoId)
            featuredVideoId = try? hints?.decode(String.self, forKey: .featuredVideoId)
            futureOnly = (try? hints?.decode(Bool.self, forKey: .upcoming)) == true
                || (try? hints?.decode(Bool.self, forKey: .unreleased)) == true
                || (try? hints?.decode(Bool.self, forKey: .isReleased)) == false
            excludesGroupPicks = hints == nil || CodingKeys.allCases.contains { key in
                guard let hints, hints.contains(key), !ratings.contains(key) else { return false }
                switch key {
                case .genre, .genres, .keyword, .keywords,
                     .allowedRegions, .availableRegions, .blockedRegions, .released, .releaseDate, .alternateDate,
                     .firstAirDate, .year, .releaseYear, .defaultVideoId, .featuredVideoId: return false
                case .upcoming, .unreleased, .isReleased:
                    return (try? hints.decode(Bool.self, forKey: key)) == nil
                case .availableInRegion, .regionAvailable, .available, .visible:
                    return (try? hints.decode(Bool.self, forKey: key)) != true
                default: return (try? hints.decode(Bool.self, forKey: key)) != false
                }
            }
        }
    }
    var behaviorHints: ScheduleHints?

    /// A safe-looking top-level list cannot override a restricted singular tag
    /// or a second label inside the provider's hints. Malformed input stays unknown.
    private func previewLabels(_ list: PreviewFact<[String]>?, _ single: PreviewFact<String>?,
                               _ nestedList: PreviewFact<[String]>?, _ nestedSingle: PreviewFact<String>?,
                               limit: Int) -> [String]? {
        var result: [String] = []
        for case let field? in [list, nestedList] {
            guard let labels = field.value, labels.count <= limit - result.count else { return nil }
            result.append(contentsOf: labels)
        }
        for case let field? in [single, nestedSingle] {
            guard let label = field.value, result.count < limit else { return nil }
            result.append(label)
        }
        return result
    }

    var previewGenreLabels: [String]? {
        previewLabels(previewGenres, previewGenre, behaviorHints?.genres, behaviorHints?.genre, limit: 32)
    }

    var previewKeywordLabels: [String]? {
        previewLabels(previewKeywords, previewKeyword, behaviorHints?.keywords, behaviorHints?.keyword, limit: 128)
    }

    struct ScheduleFlag: Decodable, Sendable {
        let value: Bool?
        init(from decoder: Decoder) { value = try? decoder.singleValueContainer().decode(Bool.self) }
    }
    var hasScheduledVideos: ScheduleFlag?
    var snakeLiveFlag: PreviewFact<Bool>?
    /// Film and anime catalogues raise the schedule hint on every series, finished ones too. Alone on
    /// a series it is an episode calendar. The title page still checks each listed episode.
    private var isEpisodeCalendar: Bool {
        type == "series" && behaviorHints?.defaultVideoId == nil && behaviorHints?.featuredVideoId == nil &&
            CoreCWItem.LiveFlag.canHaveEpisodeCalendar(id)
    }
    var indicatesLive: Bool {
        hasScheduledVideos?.value == true || (behaviorHints?.hasScheduledVideos == true && !isEpisodeCalendar) ||
            behaviorHints?.indicatesLive == true || previewLive?.value == true ||
            previewIsLive?.value == true || snakeLiveFlag?.value == true || previewScheduled?.value == true ||
            previewIsScheduled?.value == true || previewSnakeIsScheduled?.value == true || previewSnakeSchedule?.value == true
    }
    var scheduleDisabled: Bool { hasScheduledVideos?.value == false || behaviorHints?.hasScheduledVideos == false }

    /// Accept only an explicit keypad number. A malformed optional field must not drop its whole catalog.
    struct ChannelNumber: Decodable, Sendable {
        let value: Int?
        init(from decoder: Decoder) throws {
            let field = try decoder.singleValueContainer()
            if let number = try? field.decode(Int.self), (1...9999).contains(number) {
                value = number
            } else if let text = try? field.decode(String.self), (1...4).contains(text.utf8.count),
                      text.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(text), number > 0 {
                value = number
            } else {
                value = nil
            }
        }
    }
    var channelNumber: ChannelNumber?
    var tvgChno: ChannelNumber?
    var providerNumbers: Set<Int> { Set([channelNumber?.value, tvgChno?.value].compactMap { $0 }) }

    /// Catalogue credits are display names only. Never turn an add-on's IDs or links
    /// into person routes. A malformed optional field must not discard the card.
    struct PreviewCast: Decodable, Sendable {
        let names: [String]
        private enum Key: CodingKey { case name }
        init(from decoder: Decoder) {
            func name(_ row: Decoder) -> String? {
                if let raw = try? row.singleValueContainer().decode(String.self) {
                    return CoreMetaItem.Credit.text(raw)
                }
                guard CoreLink.permitsSearchHint(row), CoreLink.acting(row),
                      let fields = try? row.container(keyedBy: Key.self) else { return nil }
                return CoreMetaItem.Credit.text(try? fields.decode(String.self, forKey: .name))
            }
            guard var list = try? decoder.unkeyedContainer() else {
                names = name(decoder).map { [$0] } ?? []
                return
            }
            var result: [String] = []
            while list.currentIndex < 64, !list.isAtEnd, let row = try? list.superDecoder() {
                if let person = name(row) { result.append(person) }
            }
            names = result
        }
    }
    var castRows, actors, actor: PreviewCast?

    private enum CodingKeys: String, CodingKey {
        case id, type, name, poster, posterShape, logo, background, description, releaseInfo, links, channelNumber, behaviorHints
        case hasScheduledVideos, released, releaseDate
        case canPlay, allowPlayback
        case castRows = "cast", actors, actor
        case aliases, alternateTitles, alternativeTitles, alternateNames, aka, transliterations, originalTitle, originalName
        case snakeOriginalTitle = "original_title", snakeOriginalName = "original_name"
        case region, country, countries, originCountry, snakeOriginCountry = "origin_country"
        case season, seasons, seasonNumber, edition, cut, editionId, editionID, cutId, cutID
        case snakeEditionId = "edition_id", snakeCutId = "cut_id"
        case editionName, cutName, version, variant, versionId, versionID, snakeVersionId = "version_id"
        case snakeSeasonNumber = "season_number"
        case searchDefaultVideoId = "defaultVideoId", searchFeaturedVideoId = "featuredVideoId"
        case voteCount, votes, imdbVotes, status, seriesStatus, releaseStage
        case previewIMDbScore = "imdbRating", previewSnakeIMDbScore = "imdb_rating"
        case previewGenre = "genre", previewKeyword = "keyword", previewKeywords = "keywords"
        case snakeLiveFlag = "is_live"
        case snakeIMDbVotes = "imdb_votes"
        case snakeSeriesStatus = "series_status"
        case snakeVoteCount = "vote_count"
        case snakeReleaseStage = "release_stage"
        case theatricalReleaseDate, digitalReleaseDate, homeReleaseDate, physicalReleaseDate
        case snakeTheatricalDate = "theatrical_release_date"
        case snakeDigitalDate = "digital_release_date"
        case snakeHomeDate = "home_release_date"
        case snakePhysicalDate = "physical_release_date"
        case tvgChno = "tvg-chno"
        case previewGenres = "genres", previewRuntime = "runtime", previewDuration = "duration"
        case previewCertification = "certification", previewAgeRating = "ageRating"
        case previewContentRating = "contentRating", previewMPAA = "mpaa"
        case previewExplicit = "explicit", previewIsExplicit = "isExplicit", previewSnakeExplicit = "is_explicit"
        case previewSpoiler = "spoiler", previewIsSpoiler = "isSpoiler", previewSnakeSpoiler = "is_spoiler"
        case previewAdult = "adult", previewIsAdult = "isAdult", previewNSFW = "nsfw"
        case previewIsNSFW = "isNSFW", previewSensitive = "sensitive", previewIsSensitive = "isSensitive"
        case previewHidden = "hidden", previewIsHidden = "isHidden"
        case previewAliasID = "_id", previewGeoBlocked = "geoBlocked", stationVideos = "videos"
        case previewHiddenRecommendations = "hiddenFromRecommendations", previewSnakeSchedule = "has_scheduled_videos"
        case previewRuntimeMinutesField = "runtimeMinutes", previewDurationMinutes = "durationMinutes"
        case previewMPAARating = "mpaaRating", previewRated = "rated"
        case previewMaturityRating = "maturityRating", previewMaturity = "maturity", previewParentalRating = "parentalRating"
        case previewRestricted = "restricted", previewIsRestricted = "isRestricted", previewBlocked = "blocked"
        case ageRestricted, isAgeRestricted, age_restricted, is_age_restricted
        case previewIsReleased = "isReleased", previewScheduled = "scheduled", previewIsScheduled = "isScheduled"
        case previewSnakeIsScheduled = "is_scheduled"
        case previewUpcoming = "upcoming", previewUnreleased = "unreleased"
        case previewYear = "year", previewReleaseYear = "releaseYear"
        case previewReleaseDate = "release_date", previewFirstAirDate = "firstAirDate"
        case previewDismissed = "dismissed", previewNotInterested = "notInterested", previewIsLive = "isLive"
        case previewPrivate = "private", previewIsPrivate = "isPrivate", previewLive = "live"
        case previewVisible = "visible", previewAvailable = "available", previewRegionAvailable = "regionAvailable"
        case previewRegionBlocked = "regionBlocked", previewAvailableInRegion = "availableInRegion"
        case previewAllowedRegions = "allowedRegions", previewAvailableRegions = "availableRegions"
        case previewBlockedRegions = "blockedRegions"
    }

    init(id: String, type: String, name: String, poster: String?, posterShape: String?, logo: String?,
         background: String?, description: String?, releaseInfo: String?, links: [CoreLink]?,
         released: ReleaseStamp? = nil, releaseDate: ReleaseStamp? = nil) {
        self.id = id
        self.type = type
        self.name = name
        self.poster = poster
        self.posterShape = posterShape
        self.logo = logo
        self.background = background
        self.description = description
        self.releaseInfo = releaseInfo
        self.links = links
        self.released = released
        self.releaseDate = releaseDate
    }

    // Read the original row once for policy, including spellings outside CodingKeys.
    // Only decode present preview fields. Listing ownership still comes from the host.
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        type = try fields.decode(String.self, forKey: .type)
        name = try fields.decode(String.self, forKey: .name)
        poster = try fields.decodeIfPresent(String.self, forKey: .poster)
        posterShape = try fields.decodeIfPresent(String.self, forKey: .posterShape)
        logo = try fields.decodeIfPresent(String.self, forKey: .logo)
        background = try fields.decodeIfPresent(String.self, forKey: .background)
        description = try fields.decodeIfPresent(String.self, forKey: .description)
        releaseInfo = try fields.decodeIfPresent(String.self, forKey: .releaseInfo)
        links = try fields.decodeIfPresent([CoreLink].self, forKey: .links)
        liveAllowance = LiveAllowance(from: decoder)
        for key in fields.allKeys {
            func read<T: Decodable>(_ value: inout T?) throws {
                value = try fields.decodeIfPresent(T.self, forKey: key)
            }
            switch key {
            case .id, .type, .name, .poster, .posterShape, .logo, .background, .description, .releaseInfo, .links:
                continue
            case .channelNumber: try read(&channelNumber)
            case .behaviorHints: try read(&behaviorHints)
            case .hasScheduledVideos: try read(&hasScheduledVideos)
            case .released: try read(&released)
            case .releaseDate: try read(&releaseDate)
            case .canPlay: try read(&canPlay)
            case .allowPlayback: try read(&allowPlayback)
            case .castRows: try read(&castRows)
            case .actors: try read(&actors)
            case .actor: try read(&actor)
            case .aliases: try read(&aliases)
            case .alternateTitles: try read(&alternateTitles)
            case .alternativeTitles: try read(&alternativeTitles)
            case .alternateNames: try read(&alternateNames)
            case .aka: try read(&aka)
            case .transliterations: try read(&transliterations)
            case .originalTitle: try read(&originalTitle)
            case .originalName: try read(&originalName)
            case .snakeOriginalTitle: try read(&snakeOriginalTitle)
            case .snakeOriginalName: try read(&snakeOriginalName)
            case .region: try read(&region)
            case .country: try read(&country)
            case .countries: try read(&countries)
            case .originCountry: try read(&originCountry)
            case .snakeOriginCountry: try read(&snakeOriginCountry)
            case .season: try read(&season)
            case .seasons: try read(&seasons)
            case .seasonNumber: try read(&seasonNumber)
            case .edition: try read(&edition)
            case .cut: try read(&cut)
            case .editionId: try read(&editionId)
            case .editionID: try read(&editionID)
            case .cutId: try read(&cutId)
            case .cutID: try read(&cutID)
            case .snakeEditionId: try read(&snakeEditionId)
            case .snakeCutId: try read(&snakeCutId)
            case .editionName: try read(&editionName)
            case .cutName: try read(&cutName)
            case .version: try read(&version)
            case .variant: try read(&variant)
            case .versionId: try read(&versionId)
            case .versionID: try read(&versionID)
            case .snakeVersionId: try read(&snakeVersionId)
            case .snakeSeasonNumber: try read(&snakeSeasonNumber)
            case .searchDefaultVideoId: try read(&searchDefaultVideoId)
            case .searchFeaturedVideoId: try read(&searchFeaturedVideoId)
            case .voteCount: try read(&voteCount)
            case .votes: try read(&votes)
            case .imdbVotes: try read(&imdbVotes)
            case .status: try read(&status)
            case .seriesStatus: try read(&seriesStatus)
            case .releaseStage: try read(&releaseStage)
            case .previewIMDbScore: try read(&previewIMDbScore)
            case .previewSnakeIMDbScore: try read(&previewSnakeIMDbScore)
            case .previewGenre: try read(&previewGenre)
            case .previewKeyword: try read(&previewKeyword)
            case .previewKeywords: try read(&previewKeywords)
            case .snakeLiveFlag: try read(&snakeLiveFlag)
            case .snakeIMDbVotes: try read(&snakeIMDbVotes)
            case .snakeSeriesStatus: try read(&snakeSeriesStatus)
            case .snakeVoteCount: try read(&snakeVoteCount)
            case .snakeReleaseStage: try read(&snakeReleaseStage)
            case .theatricalReleaseDate: try read(&theatricalReleaseDate)
            case .digitalReleaseDate: try read(&digitalReleaseDate)
            case .homeReleaseDate: try read(&homeReleaseDate)
            case .physicalReleaseDate: try read(&physicalReleaseDate)
            case .snakeTheatricalDate: try read(&snakeTheatricalDate)
            case .snakeDigitalDate: try read(&snakeDigitalDate)
            case .snakeHomeDate: try read(&snakeHomeDate)
            case .snakePhysicalDate: try read(&snakePhysicalDate)
            case .tvgChno: try read(&tvgChno)
            case .previewGenres: try read(&previewGenres)
            case .previewRuntime: try read(&previewRuntime)
            case .previewDuration: try read(&previewDuration)
            case .previewCertification: try read(&previewCertification)
            case .previewAgeRating: try read(&previewAgeRating)
            case .previewContentRating: try read(&previewContentRating)
            case .previewMPAA: try read(&previewMPAA)
            case .previewExplicit: try read(&previewExplicit)
            case .previewIsExplicit: try read(&previewIsExplicit)
            case .previewSnakeExplicit: try read(&previewSnakeExplicit)
            case .previewSpoiler: try read(&previewSpoiler)
            case .previewIsSpoiler: try read(&previewIsSpoiler)
            case .previewSnakeSpoiler: try read(&previewSnakeSpoiler)
            case .previewAdult: try read(&previewAdult)
            case .previewIsAdult: try read(&previewIsAdult)
            case .previewNSFW: try read(&previewNSFW)
            case .previewIsNSFW: try read(&previewIsNSFW)
            case .previewSensitive: try read(&previewSensitive)
            case .previewIsSensitive: try read(&previewIsSensitive)
            case .previewHidden: try read(&previewHidden)
            case .previewIsHidden: try read(&previewIsHidden)
            case .previewAliasID: try read(&previewAliasID)
            case .previewGeoBlocked: try read(&previewGeoBlocked)
            case .stationVideos: try read(&stationVideos)
            case .previewHiddenRecommendations: try read(&previewHiddenRecommendations)
            case .previewSnakeSchedule: try read(&previewSnakeSchedule)
            case .previewRuntimeMinutesField: try read(&previewRuntimeMinutesField)
            case .previewDurationMinutes: try read(&previewDurationMinutes)
            case .previewMPAARating: try read(&previewMPAARating)
            case .previewRated: try read(&previewRated)
            case .previewMaturityRating: try read(&previewMaturityRating)
            case .previewMaturity: try read(&previewMaturity)
            case .previewParentalRating: try read(&previewParentalRating)
            case .previewRestricted: try read(&previewRestricted)
            case .previewIsRestricted: try read(&previewIsRestricted)
            case .previewBlocked: try read(&previewBlocked)
            case .ageRestricted: try read(&ageRestricted)
            case .isAgeRestricted: try read(&isAgeRestricted)
            case .age_restricted: try read(&age_restricted)
            case .is_age_restricted: try read(&is_age_restricted)
            case .previewIsReleased: try read(&previewIsReleased)
            case .previewScheduled: try read(&previewScheduled)
            case .previewIsScheduled: try read(&previewIsScheduled)
            case .previewSnakeIsScheduled: try read(&previewSnakeIsScheduled)
            case .previewUpcoming: try read(&previewUpcoming)
            case .previewUnreleased: try read(&previewUnreleased)
            case .previewYear: try read(&previewYear)
            case .previewReleaseYear: try read(&previewReleaseYear)
            case .previewReleaseDate: try read(&previewReleaseDate)
            case .previewFirstAirDate: try read(&previewFirstAirDate)
            case .previewDismissed: try read(&previewDismissed)
            case .previewNotInterested: try read(&previewNotInterested)
            case .previewIsLive: try read(&previewIsLive)
            case .previewPrivate: try read(&previewPrivate)
            case .previewIsPrivate: try read(&previewIsPrivate)
            case .previewLive: try read(&previewLive)
            case .previewVisible: try read(&previewVisible)
            case .previewAvailable: try read(&previewAvailable)
            case .previewRegionAvailable: try read(&previewRegionAvailable)
            case .previewRegionBlocked: try read(&previewRegionBlocked)
            case .previewAvailableInRegion: try read(&previewAvailableInRegion)
            case .previewAllowedRegions: try read(&previewAllowedRegions)
            case .previewAvailableRegions: try read(&previewAvailableRegions)
            case .previewBlockedRegions: try read(&previewBlockedRegions)
            }
        }
    }

    var imdbRating: String? {
        (links ?? []).first { $0.category.caseInsensitiveCompare("imdb") == .orderedSame }?.name
    }
    var genres: [String]? {
        let g = (links ?? []).filter { ["genre", "genres"].contains($0.category.lowercased()) }.map(\.name)
        return g.isEmpty ? nil : g
    }
}

struct CoreLocalSearchState: Decodable {
    let searchResults: [CoreSearchSuggestion]
}

// Checked value graph for native callback worker samples. All stored members are
// scalars, immutable value models, or standard Sendable collections; Any stays UI-local.
extension CoreCWPreview: Sendable {}
extension CoreBoardState: Sendable {}
extension CoreSearchSelected: Sendable {}
extension CoreCatalogPage: Sendable {}
extension CoreLocalSearchState: Sendable {}
extension CoreSearchSuggestion: Sendable {}
extension CoreCtx: Sendable {}
extension CoreProfile: Sendable {}
extension CoreDescriptor: Sendable {}
extension CoreManifest: Sendable {}
extension CoreManifestBehaviorHints: Sendable {}
extension CoreManifestResource: Sendable {}
extension CoreDescriptorFlags: Sendable {}
extension CoreManifestCatalog: Sendable {}
extension CoreBoardRow: Sendable {}
extension CoreDiscover: Sendable {}
extension CoreDiscoverSelectable: Sendable {}
extension CoreSelectablePage: Sendable {}
extension CoreSelectableType: Sendable {}
extension CoreSelectableCatalog: Sendable {}
extension CoreSelectableExtra: Sendable {}
extension CoreSelectableExtraOption: Sendable {}
extension CoreLibrary: Sendable {}
extension CoreLibrarySelectable: Sendable {}
extension CoreLibType: Sendable {}
extension CoreLibSort: Sendable {}
extension CoreRequest: Sendable {}
extension CoreRequestPath: Sendable {}
extension CoreLibraryRequest: Sendable {}

struct CoreSearchSuggestion: Decodable, Identifiable {
    let id: String
    let name: String
    let type: String
    let poster: String?
    let releaseInfo: String?
    var live, isLive, is_live, scheduled, isScheduled, is_scheduled, hasScheduledVideos, has_scheduled_videos, behaviorHints: CoreCWItem.LiveFlag?
    var indicatesLive: Bool {
        [live, isLive, is_live, scheduled, isScheduled, is_scheduled, hasScheduledVideos, has_scheduled_videos]
            .contains { $0?.marked == true } || behaviorHints?.marksLive(type: type, id: id) == true
    }
}

// MARK: ctx (only what we need: addon manifests for catalog row titles)

struct CoreCtx: Decodable {
    let profile: CoreProfile
}

struct CoreProfile: Decodable {
    let addons: [CoreDescriptor]
}

struct CoreDescriptor: Decodable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible {
    // Manifest links can grant access to hosted playlists or include personal add-on keys.
    var description: String { "CoreDescriptor" }
    var debugDescription: String { description }

    let manifest: CoreManifest
    let transportUrl: String
    let flags: CoreDescriptorFlags?
    var liveAllowance: CoreMeta.LiveAllowance?
    var onDemandAllowance: CoreMeta.LiveAllowance?
    var id: String { transportUrl }
    /// Default addons (Cinemeta, the local addon) the engine refuses to uninstall.
    var isProtected: Bool { flags?.protected ?? false }
    /// A Stremio default/official add-on (Cinemeta, the local add-on, WatchHub, Public Domain, …). A
    /// logout resets the profile to ONLY these, so "every add-on is official" means the user's installed
    /// add-ons were wiped.
    var isOfficial: Bool { flags?.official ?? false }

    var providesStreams: Bool { (manifest.resources ?? []).contains { $0.name == "stream" } }
    var providesMeta: Bool { (manifest.resources ?? []).contains { $0.name == "meta" } }
    var providesSubtitles: Bool { (manifest.resources ?? []).contains { $0.name == "subtitles" } }
    /// True when this add-on can resolve a raw `tmdb:` catalog id to meta: it exposes a `meta` resource AND
    /// declares an id-prefix that a `tmdb:` id starts with (per-resource idPrefixes on the `meta` resource,
    /// or manifest-level idPrefixes). This is the gate for keeping a `tt`-less India title as a `tmdb:` tile:
    /// the engine resolves `tmdb:` meta ONLY through such an add-on, so without one a `tmdb:` tile dead-taps
    /// (no meta, and imdb-keyed stream add-ons never match a `tmdb:` id). Rule lives in CatalogRowResolution
    /// (pure, tested); here we just gather the prefixes it judges.
    var providesTMDBMeta: Bool {
        let metaResourcePrefixes = (manifest.resources ?? [])
            .filter { $0.name == "meta" }
            .flatMap { $0.idPrefixes ?? [] }
        let prefixes = metaResourcePrefixes + (manifest.idPrefixes ?? [])
        return CatalogRowResolution.metaHandlesTMDB(providesMeta: providesMeta, idPrefixes: prefixes)
    }
    /// Base URL for resource requests: the transport URL minus the trailing `/manifest.json` (mirrors
    /// `AddonDescriptor.baseUrl`). The engine's installed add-ons became the source of truth once VortX went
    /// account-primary, so the subtitle fetch hits `\(baseUrl)/subtitles/…` off this.
    var baseUrl: String { transportUrl.replacingOccurrences(of: "/manifest.json", with: "") }
    var hasCatalogs: Bool { !manifest.catalogs.isEmpty }
    /// Host only (the full transportUrl can embed a debrid config token).
    var host: String { URL(string: transportUrl)?.host ?? transportUrl }
    /// True when the add-on declares a web configuration page (manifest behaviorHints.configurable).
    var isConfigurable: Bool { manifest.behaviorHints?.configurable == true }
    /// The add-on's configuration page: the manifest URL with the trailing `manifest.json` swapped for
    /// `configure` (the Stremio convention). Opens in a browser on iPhone/iPad/Mac; on Apple TV the
    /// Configure sheet shows it as a QR to finish on a phone (or via the web dashboard).
    var configureURL: URL? {
        guard isConfigurable else { return nil }
        if transportUrl.hasSuffix("/manifest.json") {
            return URL(string: String(transportUrl.dropLast("manifest.json".count)) + "configure")
        }
        return URL(string: transportUrl)
    }
    /// "Catalogs · Streams · Subtitles", the resource kinds the addon exposes.
    var capabilities: String {
        var caps: [String] = []
        if hasCatalogs { caps.append("Catalogs") }
        if providesStreams { caps.append("Streams") }
        if providesMeta { caps.append("Metadata") }
        if providesSubtitles { caps.append("Subtitles") }
        return caps.isEmpty ? "Add-on" : caps.joined(separator: " · ")
    }
}

extension CoreDescriptor {
    private enum Key: CodingKey { case manifest, transportUrl, flags }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        manifest = try fields.decode(CoreManifest.self, forKey: .manifest)
        transportUrl = try fields.decode(String.self, forKey: .transportUrl)
        flags = try fields.decodeIfPresent(CoreDescriptorFlags.self, forKey: .flags)
        liveAllowance = CoreMeta.LiveAllowance(from: decoder)
        onDemandAllowance = CoreMeta.LiveAllowance(declaration: decoder)
    }
}

/// A thread-safe, launch-persistent flag for "is a `tmdb:`-capable metadata add-on installed", so the
/// off-main catalog resolvers can gate the `tmdb:` provider fallback without hopping to the MainActor
/// `CoreBridge`. `CoreBridge.refreshAddons` (the SINGLE publish point for the installed add-on set) writes
/// it from the final published descriptors; `TMDBClient`'s resolve loop reads it. Backed by UserDefaults so
/// it is already correct on the first fetch after launch (from the last known state) and then kept current
/// on every ctx cycle. Mirrors the nonisolated UserDefaults pattern `selectedProviders()` uses.
enum AddonMetaGate {
    private static let key = "vortx.addons.tmdbMetaInstalled"
    nonisolated static func publish(_ installed: Bool) {
        UserDefaults.standard.set(installed, forKey: key)
    }
    nonisolated static func tmdbMetaInstalled() -> Bool {
        UserDefaults.standard.bool(forKey: key)
    }
}

struct CoreManifest: Decodable {
    let id: String?
    let types: [String]?
    let name: String
    let catalogs: [CoreManifestCatalog]
    let resources: [CoreManifestResource]?
    /// Manifest-level `idPrefixes` (Stremio convention): the id-prefix set the add-on serves when a resource
    /// does not carry its own. Read by `CoreDescriptor.providesTMDBMeta` to detect a `tmdb:`-capable meta
    /// add-on (a TMDB add-on typically declares `["tmdb:"]` here with bare-string resources). Optional.
    let idPrefixes: [String]?
    /// Manifest-level behaviorHints; `configurable` means the add-on exposes a web configuration page.
    let behaviorHints: CoreManifestBehaviorHints?
    /// The add-on's logo URL (Stremio `manifest.logo`). AIOManager bakes a user's custom logo here, so
    /// VortX renders it on the add-on row for parity. Optional; older/sparser manifests omit it.
    let logo: String?
}

/// Manifest-level `behaviorHints` (distinct from the meta-level + per-stream ones). `configurable` flags
/// that the add-on has a config page (Stremio convention: its manifest URL with `manifest.json` -> `configure`).
struct CoreManifestBehaviorHints: Decodable {
    let configurable: Bool?
    let configurationRequired: Bool?
}

/// `ManifestResource` is `#[serde(untagged)]`: either a bare string ("stream") or an object
/// ({ name: "stream", types: [...], idPrefixes: [...] }). Decode either into the resource name, plus the
/// optional per-resource `types` / `idPrefixes` an object form may carry (a `meta` resource often scopes its
/// own `tmdb:` id-prefix here rather than at manifest level).
struct CoreManifestResource: Decodable {
    let name: String
    let invalidTypes: Bool
    let invalidPrefixes: Bool
    let onDemandAllowance: CoreMeta.LiveAllowance
    let types: [String]?
    let idPrefixes: [String]?
    init(from decoder: Decoder) throws {
        if let short = try? decoder.singleValueContainer().decode(String.self) {
            name = short; types = nil; invalidTypes = false; idPrefixes = nil
            invalidPrefixes = false
            onDemandAllowance = .init()
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        types = try? container.decode([String].self, forKey: .types)
        invalidTypes = container.contains(.types) && types == nil
        idPrefixes = try? container.decode([String].self, forKey: .idPrefixes)
        invalidPrefixes = container.contains(.idPrefixes) && idPrefixes == nil
        onDemandAllowance = .init(declaration: decoder)
    }
    // A malformed selector cannot create a route. Keep a possibly applicable
    // refusal when the provider also supplies a broader declaration.
    func mayApply(to type: String, id: String, defaultPrefixes: [String]? = nil) -> Bool {
        guard types?.contains(type) != false else { return false }
        let prefixes = idPrefixes ?? defaultPrefixes
        return prefixes?.contains(where: { !$0.isEmpty && id.utf8.starts(with: $0.utf8) }) != false
    }
    enum CodingKeys: String, CodingKey { case name, types, idPrefixes }
}

struct CoreDescriptorFlags: Decodable {
    let official: Bool?
    let `protected`: Bool?
}

struct CoreManifestCatalog: Decodable {
    let onDemandAllowance: CoreMeta.LiveAllowance
    let id: String
    let type: String
    let name: String?
    let permitsHome: Bool
    let searchOnly: Bool

    let permitsSearch: Bool
    let permitsGenre: Bool
    let genreOptions: [String]?
    private let searchOptions: [String]?
    let permitsSkip: Bool
    private let skipOptions: [String]?

    private enum CodingKeys: CodingKey { case id, type, name, extra, extraRequired, extraSupported }
    private struct Extra: Decodable {
        let name: String
        let isRequired: Bool?
        let options: [String]?
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        type = try fields.decode(String.self, forKey: .type)
        name = try fields.decodeIfPresent(String.self, forKey: .name)
        onDemandAllowance = .init(declaration: decoder)
        // A malformed declaration hides this choice without losing other working catalogues.
        let extras = fields.contains(.extra) ? try? fields.decode([Extra].self, forKey: .extra) : []
        let legacy = fields.contains(.extraRequired) ? try? fields.decode([String].self, forKey: .extraRequired) : []
        let optional = fields.contains(.extraSupported) ? try? fields.decode([String].self, forKey: .extraSupported) : []
        guard let extras, let legacy, let optional, !id.isEmpty, !type.isEmpty,
              extras.allSatisfy({ !$0.name.isEmpty }), Set(extras.map(\.name)).count == extras.count,
              (legacy + optional).allSatisfy({ !$0.isEmpty }) else {
            permitsHome = false
            searchOnly = false
            permitsSearch = false
            permitsGenre = false
            genreOptions = nil
            searchOptions = nil
            permitsSkip = false
            skipOptions = nil
            return
        }
        let required = Set(legacy + extras.filter { $0.isRequired == true }.map(\.name))
        let supported = Set(optional + extras.map(\.name))
        permitsHome = required.isEmpty
        genreOptions = extras.first { $0.name == "genre" }?.options
        permitsGenre = permitsHome && supported.contains("genre") && genreOptions?.isEmpty != true
        searchOptions = extras.first { $0.name == "search" }?.options
        skipOptions = extras.first { $0.name == "skip" }?.options
        permitsSearch = (required == ["search"] || (required.isEmpty && supported.contains("search")))
            && searchOptions?.isEmpty != true
        searchOnly = !permitsHome && permitsSearch
        permitsSkip = supported.contains("skip")
    }

    func accepts(query: String?, skip: Int?) -> Bool {
        if let query {
            guard permitsSearch, !query.isEmpty, query.utf8.count <= 256,
                  query.rangeOfCharacter(from: .controlCharacters) == nil,
                  searchOptions?.contains(query) ?? true else { return false }
        } else if !permitsHome { return false }
        if let skip {
            guard skip > 0, permitsSkip, skipOptions?.contains(String(skip)) ?? true else { return false }
        }
        return true
    }
}

// MARK: assembled UI row

/// One Home board row: a titled, horizontally-scrolling catalog of meta previews. `type` is the
/// catalog's content type (the per-row `request.path.type`, e.g. "movie" / "series" / "tv"), so a
/// caller can pick out the Live rows (`LiveTypes`) without re-decoding the board state.
struct CoreBoardRow: Identifiable {
    var pageGeneration: String? = nil
    var pageFailed = false
    var pageIncomplete = false
    let id: String
    let title: String
    let type: String
    let items: [CoreMeta]
    /// Index of this catalog in the engine's `board.catalogs`, so a Home row can ask the engine to
    /// `LoadNextPage(engineIndex)` for its own horizontal infinite scroll (#95). Stable across page
    /// loads and board widening; `buildBoardRows` captures it before the display filter/sort.
    let engineIndex: Int
}

/// The content types Stremio treats as Live TV (the same set tvOS uses for its live-tuned player
/// path): broadcast TV, individual channels, and live events. Shared so the Live surface, the live
/// detail branch, and the player all agree on what "live" means.
enum LiveTypes {
    /// Add-ons label live content inconsistently, so match CASE-INSENSITIVELY across the common variants
    /// instead of one exact set, which is why a "sport" / "Sports" / "live" / "linear" feed used to be
    /// misread as VOD (the player must open in live mode or an HLS feed plays a few seconds and quits).
    /// Builds on #94, which added "sport". Exact tokens only, never substrings, so "tv" can't swallow "tvshow".
    static let all: Set<String> = [
        "tv", "channel", "channels", "events", "event",
        "sport", "sports", "live", "linear", "iptv",
    ]
    static func contains(_ type: String) -> Bool {
        all.contains(type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

// MARK: meta_details

/// The engine selection that owns the current `metaItems` payload. A detail page must fence terminal
/// empty/error state to this ID, just as it already fences ready metadata, or title A can trigger
/// title B's fallback while the shared bridge slot is changing pages.
struct CoreMetaSelection: Decodable, Sendable {
    let metaPath: CoreResourcePath
    /// Opaque only for a station with more than one catalogue provider.
    var liveProvider: String? = nil
    var onDemandProvider: String? = nil
    /// The exact episode stream request selected by the engine. Optional for movie/meta-only loads.
    let streamPath: CoreResourcePath?
}

struct CoreMetaDetails: Decodable, Sendable {
    let selected: CoreMetaSelection?
    let metaItems: [CoreMetaEntry]
    let streams: [CoreStreamGroup]
    /// Streams EMBEDDED in the meta itself (`MetaDetails.meta_streams`): the engine lifts the selected
    /// video's `video.streams` array into this parallel surface. Catalog add-ons that serve plain HTTP or
    /// HLS links usually inline them in the meta's videos instead of implementing a separate `stream`
    /// resource, so official clients list `metaStreams` alongside `streams`. Ignoring this field made every
    /// such add-on show zero sources (#122). Optional so an older payload without it still decodes.
    let metaStreams: [CoreStreamGroup]?
    /// The engine's library entry for this title (its state.timeOffset drives resume), if saved.
    let libraryItem: CoreCWItem?
    /// Watched episode ids, computed engine-side from the WatchedBitField (which isn't itself in JSON).
    let watchedVideoIds: [String]?

    /// Meta-embedded stream groups plus the stream-resource responses, in the engine's own
    /// `[meta_streams, streams]` concat order. The single source every stream surface should walk, so a
    /// meta-embedded HTTP/HLS source is never invisible to a path that only read `streams`.
    var allStreamGroups: [CoreStreamGroup] { (metaStreams ?? []) + streams }

    /// A provider can fail while reloading metadata for an already corrected movie ID.
    /// Don't let a fallback without a default video replace a pending or usable lookup.
    func coversMovieLookup(for id: String, type: String, streamID: String, isLive: Bool) -> Bool {
        guard let selected, selected.metaPath.id == id, selected.metaPath.type == type else { return false }
        if streams.contains(where: { $0.request.path.id == streamID })
            || metaStreams?.contains(where: { $0.request.path.id == streamID }) == true { return true }
        guard !isLive, selected.liveProvider == nil, type == "movie", selected.metaPath.resource == "meta",
              !id.isEmpty, !id.hasPrefix("tt"), streamID == id,
              let path = selected.streamPath, path.resource == "stream", path.type == type,
              !path.id.isEmpty, path.id != id, let movie = meta, movie.id == id, movie.type == type,
              movie.behaviorHints?.defaultVideoId?.isEmpty != false,
              movie.behaviorHints?.hasScheduledVideos != true, (movie.videos?.count ?? 0) <= 1 else { return false }
        return allStreamGroups.contains { group in
            let request = group.request.path
            return request.resource == path.resource && request.type == type && request.id == path.id
                && (group.content?.isLoading == true || group.content?.ready?.isEmpty == false)
        }
    }

    /// First fully-loaded meta, chosen by the user's ADD-ON PRIORITY order rather than the engine's raw
    /// `profile.addons` order. The catalog list, Home board and add-on list are display-sorted by the
    /// user's applied order (`VortXSyncManager.appliedAddonOrder`, set by the in-app Reorder screen or the
    /// dashboard drag); the engine's `meta_items` are NOT (a reorder never rewrites the engine's
    /// `profile.addons` Vec, which is what `AggrRequest::AllOfResource` walks). Without this a user whose
    /// #1 add-on is a localized meta provider (e.g. a French Cinemeta) sees French on the catalog but the
    /// DETAIL synopsis resolves from whichever add-on the engine lists first (the protected English
    /// Cinemeta, always seeded at index 0), i.e. English text under a French title (#144). Pick the ready
    /// meta whose add-on is earliest in the applied order so the detail honors the same priority the
    /// catalog does. With no applied order this is exactly the old `.first` (engine order) behavior, so
    /// English users and un-reordered accounts are unchanged.
    var meta: CoreMetaItem? { preferredMetadata?.meta }

    private var preferredMetadata: (entry: CoreMetaEntry, meta: CoreMetaItem)? {
        let disabled = ProfileStore.activeDisabledAddons()
        let order = ProfileStore.activeAddonOrder(accountOrder: VortXSyncManager.appliedAddonOrder)
        var ranks: [String: Int] = [:]
        var best: (entry: CoreMetaEntry, meta: CoreMetaItem)?
        var bestRank = Int.max
        for entry in metaItems {
            guard let display = entry.content?.ready
                ?? (entry.content?.isLoading == true ? entry.retainedWhileLoading?.ready : nil) else { continue }
            if order.isEmpty && disabled.isEmpty { return (entry, display) }
            let identity = ProfileAddonPreferencesPolicy.identity(entry.request.base)
            guard !disabled.contains(identity) else { continue }
            if order.isEmpty { return (entry, display) }
            // Build once, only if any enabled metadata is ready. First appearance wins
            // both in the profile's ordering and among ties in the engine response.
            if ranks.isEmpty {
                for (index, base) in order.enumerated() {
                    let key = ProfileAddonPreferencesPolicy.identity(base)
                    if ranks[key] == nil { ranks[key] = index }
                }
            }
            let rank = ranks[identity] ?? Int.max
            if rank == 0 { return (entry, display) }
            if best == nil || rank < bestRank {
                best = (entry, display)
                bestRank = rank
            }
        }
        return best
    }

    var selectedEpisodeProvider: String? { preferredMetadata?.entry.request.base }

    var selectedMetaID: String? { selected?.metaPath.id }

    /// A retained picture or another provider's response cannot supply content warnings.
    var advisoryMetadata: CoreMetaItem? {
        guard let selected, selected.liveProvider == nil, let entry = preferredMetadata?.entry,
              let item = entry.content?.ready, !item.indicatesLive,
              [selected.metaPath, entry.request.path].allSatisfy({
                  $0.resource == "meta" && $0.type == item.type && $0.id.utf8.elementsEqual(item.id.utf8)
              }) else { return nil }
        return item
    }

    /// A direct resume can time out while the shared slot still displays a different request.
    /// Keep duplicate rows intact so the editor can decline ambiguous episodes.
    func appleCWLaunchEpisodes(for requestedID: String) -> [CoreVideo] {
        guard !requestedID.isEmpty, let selectedPath = selected?.metaPath,
              let entry = preferredMetadata?.entry,
              [selectedPath, entry.request.path].allSatisfy({
                  $0.resource == "meta" && $0.type.lowercased() == "series" && $0.id == requestedID
              }),
              let item = entry.content?.ready, item.id == requestedID,
              item.type.lowercased() == "series" else { return [] }
        return item.videos ?? []
    }

    /// Navigation only: an episode list does not depend on unrelated stream searches completing.
    /// Callers must also own the bridge refresh generation. This is never proof of series finality.
    func appleCWNavigationMeta(for requestedID: String, streamID: String) -> CoreMetaItem? {
        guard selectedMetaID == requestedID, let candidate = meta,
              let videos = candidate.videos,
              EpisodePlaybackIdentity.appleCWSeriesInventory(from: videos, authority: .launch) != nil,
              videos.contains(where: { $0.id == streamID })
                || allStreamGroups.contains(where: { $0.request.path.id == streamID }) else { return nil }
        return candidate
    }

    /// Only a resume of an already identified episode can ignore a secondary
    /// provider's title alias. Wait for settlement, use the exact preferred row,
    /// and never take embedded streams from a conflicting response. Up Next and
    /// completion decisions still require the stricter all-provider proof below.
    func appleCWResumeMeta(for requestedID: String) -> CoreMetaItem? {
        guard let item = advisoryMetadata, item.type == "series", item.permitsRelease,
              item.id.utf8.elementsEqual(requestedID.utf8) else { return nil }
        for entry in metaItems {
            let path = entry.request.path
            guard path.resource == "meta", path.type == "series",
                  path.id.utf8.elementsEqual(requestedID.utf8) else { return nil }
            switch entry.content {
            case .ready(let other)?:
                if other.type != "series" || !other.id.utf8.elementsEqual(requestedID.utf8) {
                    guard metaStreams?.contains(where: { $0.request.base == entry.request.base }) != true
                    else { return nil }
                }
            case .err?: continue
            case .loading?, .none: return nil
            }
        }
        return item
    }

    /// A movie needs one exact answer, not every installed add-on's. The preferred ready row names the
    /// title, and a row for another title cannot bring its embedded streams along.
    func appleCWMovieMeta(for requestedID: String) -> CoreMetaItem? {
        guard let item = advisoryMetadata, item.type == "movie", item.permitsRelease,
              item.id.utf8.elementsEqual(requestedID.utf8) else { return nil }
        let conflicts = metaItems.contains { entry in
            guard let other = entry.content?.ready, !other.id.utf8.elementsEqual(requestedID.utf8) else { return false }
            return metaStreams?.contains(where: { $0.request.base == entry.request.base }) == true
        }
        return conflicts ? nil : item
    }

    /// Whether a later answer still describes the title a press started with. Add-ons word a movie
    /// differently, so only its identity counts there.
    static func isSameCWTitle(_ later: CoreMetaItem?, as started: CoreMetaItem) -> Bool {
        guard let later, later.id.utf8.elementsEqual(started.id.utf8), later.type == started.type else { return false }
        if started.type == "movie" {
            return (later.behaviorHints?.defaultVideoId ?? later.id) == (started.behaviorHints?.defaultVideoId ?? started.id)
        }
        return later.name == started.name && later.behaviorHints?.defaultVideoId == started.behaviorHints?.defaultVideoId
    }

    /// End the wait on a conclusive miss only for the exact request. An empty bridge
    /// slot, an older episode or a provider still loading cannot resolve this press.
    func appleCWLookupSettled(type: String, id: String, videoID: String?) -> Bool {
        guard let selected, selected.metaPath.resource == "meta", selected.metaPath.type == type,
              selected.metaPath.id.utf8.elementsEqual(id.utf8), !metaItems.isEmpty else { return false }
        if let videoID {
            guard let stream = selected.streamPath, stream.resource == "stream", stream.type == type,
                  stream.id.utf8.elementsEqual(videoID.utf8) else { return false }
        } else if selected.streamPath != nil { return false }
        return metaItems.allSatisfy { entry in
            guard entry.request.path == selected.metaPath else { return false }
            switch entry.content {
            case .ready?, .err?: return true
            case .loading?, .none: return false
            }
        }
    }

    enum CWPlayIntent {
        case current
        case resume
        case advance(watched: Set<String>)
    }

    /// An unnumbered extra cannot invalidate a positive offset for one unique episode.
    /// Return only that row, never a filtered list that could falsely establish a successor.
    private static func resumeListing(_ rows: [CoreVideo], anchor: String) -> [CoreVideo] {
        guard rows.contains(where: { $0.season == nil || $0.episode == nil }) else { return rows }
        guard let match = rows.first(where: { $0.id.utf8.elementsEqual(anchor.utf8) }),
              let season = match.season, season >= 0, let episode = match.episode, episode > 0,
              rows.filter({ $0.id == anchor || ($0.season == season && $0.episode == episode) }).count == 1
        else { return [] }
        return [match]
    }

    /// A same-season step is conclusive. A missing step or a rollover could be a
    /// partial provider response, including after a run of already watched episodes.
    private static func needsNextListing(_ rows: [CoreVideo], anchor: String, watched: Set<String>) -> Bool {
        let ordered = rows.orderedBySeasonEpisode
        guard let index = ordered.firstIndex(where: { $0.id.utf8.elementsEqual(anchor.utf8) }) else { return true }
        var previous = ordered[index]
        for next in ordered.dropFirst(index + 1) {
            guard next.season == previous.season, let number = next.episode, number > 0,
                  previous.episode == number - 1 else { return true }
            if !watched.contains(next.id) { return false }
            previous = next
        }
        return true
    }

    /// A press can use the current preferred listing before unrelated lower-ranked
    /// metadata settles. This is a navigation decision only, never a completion proof.
    func appleCWPlayEpisodes(for requestedID: String, anchor: String, intent: CWPlayIntent = .current) -> [CoreVideo] {
        guard !anchor.isEmpty, let preferred = advisoryMetadata, preferred.type == "series", preferred.permitsRelease,
              preferred.id.utf8.elementsEqual(requestedID.utf8), let path = selected?.metaPath else { return [] }
        let primary = preferred.videos ?? []
        if case .resume = intent, appleCWResumeMeta(for: requestedID) != nil,
           primary.contains(where: { $0.id.utf8.elementsEqual(anchor.utf8) }) {
            return Self.resumeListing(primary, anchor: anchor)
        }
        let needsListing: Bool
        if case let .advance(watched) = intent {
            needsListing = Self.needsNextListing(primary, anchor: anchor, watched: watched)
        } else {
            needsListing = primary.isEmpty
        }
        func agrees(_ a: CoreVideo, _ b: CoreVideo) -> Bool {
            a.id.utf8.elementsEqual(b.id.utf8) && a.season == b.season && a.episode == b.episode
                && a.released == b.released && a.permitsCWPlayback(in: requestedID) == b.permitsCWPlayback(in: requestedID)
        }
        let disabled = ProfileStore.activeDisabledAddons()
        let order = ProfileStore.activeAddonOrder(accountOrder: VortXSyncManager.appliedAddonOrder)
        let ranked = ProfileAddonPreferencesPolicy.sorted(metaItems, order: order, key: { $0.request.base })
        var reachedPreferred = false
        var supplemental: [CoreVideo]?
        for entry in ranked {
            guard entry.request.path == path, entry.request.path.id.utf8.elementsEqual(requestedID.utf8) else { return [] }
            let base = entry.request.base
            if !disabled.isEmpty && disabled.contains(ProfileAddonPreferencesPolicy.identity(base)) { continue }
            guard case let .ready(item)? = entry.content else {
                if case .err? = entry.content { continue }
                // A pending higher-ranked response can still change the selected title.
                guard reachedPreferred, !needsListing,
                      metaStreams?.contains(where: { $0.request.base == base }) != true else { return [] }
                continue
            }
            if item.type != "series" || !item.id.utf8.elementsEqual(requestedID.utf8) || item.indicatesLive {
                guard reachedPreferred, metaStreams?.contains(where: { $0.request.base == base }) != true else { return [] }
                continue
            }
            if !reachedPreferred {
                reachedPreferred = true
                continue
            }
            // A donor must provide a whole listing, never a union of partial timelines.
            guard needsListing, let rows = item.videos, !rows.isEmpty else { continue }
            guard item.permitsRelease, Self.agreeOnYear(preferred.releaseInfo, item.releaseInfo),
                  Self.consistentEpisodes(rows, title: requestedID, preferred: preferred, donor: item),
                  !rows.contains(where: \.indicatesLive) else { return [] }
            // Keep specials, future rows and all vetoes in order. Never copy donor artwork or text.
            var candidates = rows.orderedBySeasonEpisode.map {
                $0.preview(showTitle: false, showOverview: false, showArtwork: false)
            }
            if !primary.isEmpty {
                guard primary.contains(where: { $0.id.utf8.elementsEqual(anchor.utf8) }),
                      Self.consistentEpisodes(primary, title: requestedID, preferred: preferred, donor: item)
                else { return [] }
                let positions = Dictionary(uniqueKeysWithValues: candidates.indices.map { (candidates[$0].id, $0) })
                for original in primary {
                    guard let index = positions[original.id], agrees(original, candidates[index]) else { return [] }
                    candidates[index] = original
                }
                if primary.count == rows.count { continue }
            }
            if let supplemental, !supplemental.elementsEqual(candidates, by: agrees) { return [] }
            supplemental = candidates
        }
        let episodes = supplemental ?? primary
        guard reachedPreferred, episodes.contains(where: { $0.id.utf8.elementsEqual(anchor.utf8) }) else { return [] }
        if case .resume = intent { return Self.resumeListing(episodes, anchor: anchor) }
        return episodes
    }

    /// A terminal exact-title meta response for Apple refreshes. General `metaResolution` is intentionally
    /// broader: it becomes `.ready` when ANY provider is ready. This seam waits for every provider entry to
    /// be terminal (`Ready` or `Err`), requires at least one ready item for the exact selected title, rejects
    /// a ready item for another title, and returns the normal priority-selected item. Its videos are the
    /// unfiltered videos from that settled response, not a season-scoped player list. This is not an
    /// all-season completeness marker; title-finality authority remains pending the explicit consensus seam.
    /// The optional stream id adds the exact stream-path response fence used by Apple refreshes; a matching
    /// stream group must exist and be terminal.
    func appleCWTerminalFullMeta(for requestedID: String, streamID requestedStreamID: String? = nil) -> CoreMetaItem? {
        guard selectedMetaID == requestedID, !metaItems.isEmpty else { return nil }
        if let requestedStreamID {
            let matchingGroups = streams.filter {
                $0.request.path.resource == "stream" && $0.request.path.id == requestedStreamID
            }
            guard !matchingGroups.isEmpty,
                  matchingGroups.allSatisfy({ group in
                      switch group.content {
                      case .ready?, .err?: return true
                      case .loading?, .none: return false
                      }
                  }) else { return nil }
        }
        var hasReadyExactTitle = false
        for entry in metaItems {
            switch entry.content {
            case .ready(let item)?:
                guard item.id == requestedID else { return nil }
                hasReadyExactTitle = true
            case .err?:
                continue
            case .loading?, .none:
                return nil
            }
        }
        guard hasReadyExactTitle else { return nil }
        return meta
    }

    private var metaEntryStates: [DetailMetaRecoveryPolicy.EntryState] {
        metaItems.map { entry in
            switch entry.content {
            case .ready?:      return .ready
            case .loading?:    return .loading
            case .err?:        return .failed
            case .none:        return .notStarted
            }
        }
    }

    /// Unscoped state used by CoreBridge to notice pending-to-terminal transitions. Detail surfaces
    /// must call `metaResolution(for:)` so a stale selected title cannot drive the current page.
    var metaResolution: DetailMetaRecoveryPolicy.Resolution {
        DetailMetaRecoveryPolicy.resolution(entries: metaEntryStates)
    }

    func metaResolution(for requestedID: String) -> DetailMetaRecoveryPolicy.Resolution? {
        DetailMetaRecoveryPolicy.resolution(
            selectedID: selectedMetaID,
            requestedID: requestedID,
            entries: metaEntryStates
        )
    }

    var watchedIds: Set<String> { Set(watchedVideoIds ?? []) }
}

extension CoreMetaDetails {
    /// Filter the full response before selecting a preferred provider. In particular,
    /// a retained preview or a secondary episode list must pass the same check as the
    /// preferred title. Preserve terminal requests so settlement still completes.
    func onDemandProjection(withholds: (String, String) -> Bool,
                            permitsMetadata: (CoreMetaItem, String) -> Bool) -> Self {
        let selectedIDs = [selected?.metaPath.id, selected?.streamPath?.id].compactMap { $0 }
        func blocked(_ request: CoreResourceRequest) -> Bool {
            withholds(request.path.id, request.base) ||
                selectedIDs.contains { withholds($0, request.base) }
        }
        var denied = Set<Data>()
        let metadata: [CoreMetaEntry] = metaItems.map { entry in
            let base = entry.request.base
            let refused = blocked(entry.request) || entry.content?.ready.map { !permitsMetadata($0, base) } == true
            if refused {
                denied.insert(Data(base.utf8))
                return .init(request: entry.request, content: .err, retainedWhileLoading: nil)
            }
            if let retained = entry.retainedWhileLoading?.ready, !permitsMetadata(retained, base) {
                if entry.content?.ready == nil { denied.insert(Data(base.utf8)) }
                return .init(request: entry.request, content: entry.content, retainedWhileLoading: nil)
            }
            return entry
        }
        func admitted(_ group: CoreStreamGroup) -> CoreStreamGroup {
            if blocked(group.request) || denied.contains(Data(group.request.base.utf8)) {
                return .init(request: group.request, content: .err)
            }
            guard let streams = group.content?.ready else { return group }
            let permitted = streams.filter { !$0.indicatesLive && !LiveTypes.contains($0.declaredType ?? "") }
            return permitted.count == streams.count ? group : .init(request: group.request, content: .ready(permitted))
        }
        return .init(selected: selected, metaItems: metadata, streams: streams.map(admitted),
                     metaStreams: metaStreams?.map(admitted), libraryItem: libraryItem, watchedVideoIds: watchedVideoIds)
    }

    /// Manual detail choices only. Never promote a secondary list into the preferred metadata
    /// used by progress, completion, automatic playback or download season boundaries.
    func supplementalEpisodes(for requestedID: String, streamID: String? = nil, admitted: Bool) -> [CoreVideo] {
        guard admitted, !requestedID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let path = selected?.metaPath, path.resource == "meta", path.type == "series",
              path.id == requestedID,
              selected?.streamPath == streamID.map({ CoreResourcePath(resource: "stream", type: "series", id: $0) }),
              let primary = preferredMetadata?.entry,
              primary.request.path == path, let shell = primary.content?.ready,
              shell.id == requestedID, shell.type == path.type, shell.videos?.isEmpty != false,
              !shell.indicatesLive else { return [] }

        let identity = ProfileAddonPreferencesPolicy.identity
        let primaryBase = identity(primary.request.base)
        guard !primaryBase.isEmpty else { return [] }
        let disabled = ProfileStore.activeDisabledAddons()
        let order = ProfileStore.activeAddonOrder(accountOrder: VortXSyncManager.appliedAddonOrder)
        let ranked = ProfileAddonPreferencesPolicy.sorted(metaItems, order: order, key: { $0.request.base })
        for entry in ranked {
            let base = identity(entry.request.base)
            guard !base.isEmpty, base != primaryBase, !disabled.contains(base),
                  entry.request.path == path, let candidate = entry.content?.ready,
                  candidate.id == requestedID, candidate.type == path.type,
                  !candidate.indicatesLive,
                  let videos = candidate.videos, !videos.isEmpty else { continue }
            guard Self.agreeOnYear(shell.releaseInfo, candidate.releaseInfo),
                  Self.consistentEpisodes(videos, title: requestedID, preferred: shell, donor: candidate) else { continue }
            // A subsequent episode page can load artwork and persist launch metadata. Hand it only
            // the verified routing fields, never the secondary add-on's URLs, text or release date.
            return videos.orderedBySeasonEpisode.map {
                CoreVideo(id: $0.id, title: nil, released: nil, overview: nil, thumbnail: nil,
                          season: $0.season, episode: $0.episode)
            }
        }
        return []
    }

    private static func agreeOnYear(_ primary: String?, _ secondary: String?) -> Bool {
        var known: Int?
        for raw in [primary, secondary].compactMap({ $0 }) {
            guard raw.utf8.count <= 32 else { return false }
            let years = raw.components(separatedBy: CharacterSet(charactersIn: "-–—"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard years.count <= 2, years[0].count == 4, let start = Int(years[0]),
                  (1900...2099).contains(start), known == nil || known == start else { return false }
            if years.count == 2, !years[1].isEmpty {
                guard years[1].count == 4, let end = Int(years[1]), (start...2099).contains(end) else { return false }
            }
            known = start
        }
        return true
    }

    /// A matching envelope cannot override a contradictory episode ID. Keep opaque IDs opaque,
    /// but require all known title heads to agree within each namespace throughout the list.
    private static func consistentEpisodes(_ videos: [CoreVideo], title: String,
                                           preferred: CoreMetaItem, donor: CoreMetaItem) -> Bool {
        var heads: [String: Substring] = [:]
        func matches(_ raw: String, video: CoreVideo? = nil) -> Bool {
            guard !raw.isEmpty, raw.utf8.count <= 128, raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
                  raw.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
            var parts = raw.split(separator: ":", omittingEmptySubsequences: false)[...]
            let namespace: String
            let head: Substring
            if raw.hasPrefix("tt") {
                namespace = "tt"
                head = parts.removeFirst().dropFirst(2)
            } else if raw.hasPrefix("tmdb:") || raw.hasPrefix("kitsu:") {
                namespace = String(parts.removeFirst())
                head = parts.removeFirst()
            } else {
                return true
            }
            guard !head.isEmpty, head.allSatisfy({ $0.isASCII && $0.isNumber }),
                  heads[namespace] == nil || heads[namespace] == head else { return false }
            heads[namespace] = head
            if parts.isEmpty { return video == nil }
            guard parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
                  let last = parts.last, let episode = Int(last) else { return false }
            if namespace == "kitsu", parts.count == 1 { return video == nil || video?.episode == episode }
            guard parts.count == 2, let season = Int(parts[parts.startIndex]) else { return false }
            return video == nil || (video?.season == season && video?.episode == episode)
        }
        let hints = [preferred.behaviorHints?.defaultVideoId, donor.behaviorHints?.defaultVideoId]
        guard matches(title), hints.compactMap({ $0 }).allSatisfy({ matches($0) }) else { return false }
        var ids = Set<String>(), coordinates = Set<[Int]>()
        return videos.allSatisfy { video in
            guard let season = video.season, season >= 0, let episode = video.episode, episode > 0 else { return false }
            return video.id != title && matches(video.id, video: video)
                && ids.insert(video.id).inserted && coordinates.insert([season, episode]).inserted
        }
    }
}

/// `ResourceLoadable<MetaItem>`, one addon's meta response ({request, content}).
struct CoreMetaEntry: Decodable, Sendable {
    let request: CoreResourceRequest
    let content: CoreLoadable<CoreMetaItem>?
    /// Same-owner display continuity only. `content` retains the actual request's freshness state.
    let retainedWhileLoading: CoreLoadable<CoreMetaItem>?
}

struct CoreMetaItem: Decodable, Sendable {
    let id: String
    let type: String
    let name: String
    let poster: String?
    let background: String?
    let logo: String?
    let description: String?
    let releaseInfo: String?
    let runtime: String?
    let links: [CoreLink]?
    let videos: [CoreVideo]?
    let contentAdvisories: CoreVideo.Advisories?
    /// Trailer streams the meta add-on attached (camelCase `trailerStreams` in the engine JSON).
    /// Each is a full `Stream`, so a YouTube trailer flattens to a top-level `ytId` (see
    /// `meta_item.rs` / `serialize_meta_details.rs`). Optional so sparser add-ons still decode.
    let trailerStreams: [CoreStream]?
    /// Meta-level behaviorHints (camelCase `behaviorHints` in the engine JSON; the bridge decoder
    /// uses the default key strategy, same as `trailerStreams`). Distinct from the per-STREAM
    /// `CoreStreamBehaviorHints`. Live/EPG add-ons set `hasScheduledVideos` here to flag that
    /// `videos[]` is a now/next schedule rather than an episode list. Optional so sparse add-ons decode.
    let behaviorHints: CoreMetaBehaviorHints?
    // Some providers put the refusal directly on the item. Only a literal false overrides a schedule.
    private struct ScheduleFlag: Decodable, Equatable, Sendable {
        let value: Bool?
        init(from decoder: Decoder) { value = try? decoder.singleValueContainer().decode(Bool.self) }
    }
    private let hasScheduledVideos, live, isLive, is_live, scheduled, isScheduled, is_scheduled, has_scheduled_videos: ScheduleFlag?
    let indicatesLive: Bool
    var scheduleDisabled: Bool { hasScheduledVideos?.value == false || behaviorHints?.hasScheduledVideos == false }
    private let castRows, actors, actor, director, directorRows, writer, writerRows: CreditRows?
    let showDetailCredits: Bool
    let episodeGuests: [String: [Credit]]
    let originalDetailLogo: String?
    struct BoxOffice: Equatable, Sendable {
        let currency: String
        let budget: Int?
        let revenue: Int?
    }
    let boxOffice: BoxOffice?

    private enum CodingKeys: String, CodingKey {
        case id, type, name, poster, background, logo, description, releaseInfo, runtime
        case links, videos, trailerStreams, behaviorHints, hasScheduledVideos, actors, actor, director, writer, contentAdvisories
        case live, isLive, is_live, scheduled, isScheduled, is_scheduled, has_scheduled_videos
        case castRows = "cast", directorRows = "directors", writerRows = "writers"
        case images, originalLanguage, original_language, budget, revenue, currency
    }

    // Preserve only the provider's decision for counts and dates. A partial or private
    // catalogue may still be usable for ordinary Details and manual playback.
    let permitsAirInventory: Bool
    let permitsRelease: Bool
    let liveAllowance: CoreLink.LiveAllowance

    /// An alternate inventory is optional display evidence. Malformed numbering must
    /// never discard the ordinary episode list or become a fallback playback list.
    struct DeclaredOrder: Decodable, Equatable, Sendable {
        let order: String
        let seriesID: String
        let videos: [CoreVideo]
        private enum Key: String, CodingKey {
            case order, seriesId, videos, episodeOrders, parentId, showId, id, type
        }
        init(from decoder: Decoder) throws {
            let input = try decoder.container(keyedBy: Key.self)
            order = try input.decode(String.self, forKey: .order)
            let seriesID = try input.decode(String.self, forKey: .seriesId)
            self.seriesID = seriesID
            guard try CoreVideo.allowsAirInventory(decoder, titleID: seriesID),
                  try CoreVideo.permitsNumbering(decoder, titleID: seriesID, order: order),
                  !input.contains(.episodeOrders),
                  (try input.decodeIfPresent(String.self, forKey: .type) ?? "series") == "series",
                  try [Key.parentId, .showId, .id].allSatisfy({ key in
                      try !input.contains(key) || input.decode(String.self, forKey: key).utf8.elementsEqual(seriesID.utf8)
                  }) else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid episode order")) }
            var list = try input.nestedUnkeyedContainer(forKey: .videos)
            guard let count = list.count, (1...10_000).contains(count) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid order size"))
            }
            var records = [CoreVideo]()
            while !list.isAtEnd {
                let row = try list.superDecoder()
                guard try CoreVideo.permitsNumbering(row, titleID: seriesID, order: order) else {
                    throw DecodingError.dataCorrupted(.init(codingPath: row.codingPath, debugDescription: "Conflicting episode order"))
                }
                records.append(try CoreVideo(from: row))
            }
            videos = records
        }
    }
    let episodeOrders: [DeclaredOrder]?

    private static func declaredOrders(_ decoder: Decoder, title: String) throws -> [DeclaredOrder]? {
        enum Key: String, CodingKey { case episodeOrders }
        guard try CoreVideo.permitsNumbering(decoder, titleID: title) else { return nil }
        let input = try decoder.container(keyedBy: Key.self)
        guard input.contains(.episodeOrders) else { return [] }
        var list = try input.nestedUnkeyedContainer(forKey: .episodeOrders)
        guard let count = list.count, count <= 3 else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Too many episode orders"))
        }
        var orders = [DeclaredOrder]()
        while !list.isAtEnd { orders.append(try list.decode(DeclaredOrder.self)) }
        return orders
    }

    init(from decoder: Decoder) throws {
        let row = try decoder.container(keyedBy: CodingKeys.self)
        id = try row.decode(String.self, forKey: .id)
        type = try row.decode(String.self, forKey: .type)
        name = try row.decode(String.self, forKey: .name)
        poster = try row.decodeIfPresent(String.self, forKey: .poster)
        background = try row.decodeIfPresent(String.self, forKey: .background)
        logo = try row.decodeIfPresent(String.self, forKey: .logo)
        description = try row.decodeIfPresent(String.self, forKey: .description)
        releaseInfo = try row.decodeIfPresent(String.self, forKey: .releaseInfo)
        runtime = try row.decodeIfPresent(String.self, forKey: .runtime)
        links = try row.decodeIfPresent([CoreLink].self, forKey: .links)
        contentAdvisories = try row.decodeIfPresent(CoreVideo.Advisories.self, forKey: .contentAdvisories)
        trailerStreams = try row.decodeIfPresent([CoreStream].self, forKey: .trailerStreams)
        behaviorHints = try row.decodeIfPresent(CoreMetaBehaviorHints.self, forKey: .behaviorHints)
        hasScheduledVideos = try row.decodeIfPresent(ScheduleFlag.self, forKey: .hasScheduledVideos)
        live = try row.decodeIfPresent(ScheduleFlag.self, forKey: .live)
        isLive = try row.decodeIfPresent(ScheduleFlag.self, forKey: .isLive)
        is_live = try row.decodeIfPresent(ScheduleFlag.self, forKey: .is_live)
        scheduled = try row.decodeIfPresent(ScheduleFlag.self, forKey: .scheduled)
        isScheduled = try row.decodeIfPresent(ScheduleFlag.self, forKey: .isScheduled)
        is_scheduled = try row.decodeIfPresent(ScheduleFlag.self, forKey: .is_scheduled)
        has_scheduled_videos = try row.decodeIfPresent(ScheduleFlag.self, forKey: .has_scheduled_videos)
        let available = CoreLink.permitsSearchHint(decoder, detail: true) && CoreLink.permitsDetails(links)
        showDetailCredits = available
        var inventory = try row.decodeIfPresent([CoreVideo].self, forKey: .videos)
        if !available, let indices = inventory?.indices {
            for i in indices { inventory?[i].withholdPreview() }
        }
        videos = inventory
        indicatesLive = [hasScheduledVideos, live, isLive, is_live, scheduled, isScheduled, is_scheduled, has_scheduled_videos]
            .contains { $0?.value == true } || behaviorHints?.marksLiveTitle(type: type, id: id, videos: inventory) == true ||
            inventory?.contains(where: \.indicatesLive) == true
        castRows = try row.decodeIfPresent(CreditRows.self, forKey: .castRows)
        actors = try row.decodeIfPresent(CreditRows.self, forKey: .actors)
        actor = try row.decodeIfPresent(CreditRows.self, forKey: .actor)
        director = try row.decodeIfPresent(CreditRows.self, forKey: .director)
        directorRows = try row.decodeIfPresent(CreditRows.self, forKey: .directorRows)
        writer = try row.decodeIfPresent(CreditRows.self, forKey: .writer)
        writerRows = try row.decodeIfPresent(CreditRows.self, forKey: .writerRows)
        episodeGuests = showDetailCredits && type == "series" ? Self.guests(row) : [:]
        originalDetailLogo = showDetailCredits ? Self.originalLogo(row) : nil
        if showDetailCredits, type == "movie", let currency = try? row.decode(String.self, forKey: .currency),
           Locale.commonISOCurrencyCodes.contains(currency) {
            let budget = (try? row.decode(Int.self, forKey: .budget)).flatMap { $0 > 0 ? $0 : nil }
            let revenue = (try? row.decode(Int.self, forKey: .revenue)).flatMap { $0 > 0 ? $0 : nil }
            boxOffice = budget == nil && revenue == nil ? nil : .init(currency: currency, budget: budget, revenue: revenue)
        } else { boxOffice = nil }
        permitsAirInventory = (try? CoreVideo.allowsAirInventory(decoder, titleID: id)) == true
        permitsRelease = (try? CoreVideo.ReleasePermission(from: decoder).allowed) == true
        liveAllowance = CoreLink.LiveAllowance(from: decoder)
        episodeOrders = try? Self.declaredOrders(decoder, title: id)
    }

    /// A title ID is not a version of its metadata. A higher-priority add-on can finish later with
    /// artwork or an episode inventory that the first response lacked. Compare the visible payload
    /// so the bridge publishes that arrival without rebuilding sources for unrelated image changes.
    func hasSamePresentation(as other: CoreMetaItem) -> Bool {
        id == other.id && type == other.type && name == other.name
            && poster == other.poster && background == other.background && logo == other.logo
            && description == other.description && releaseInfo == other.releaseInfo
            && runtime == other.runtime && links == other.links && videos == other.videos
            && contentAdvisories == other.contentAdvisories && indicatesLive == other.indicatesLive
            && permitsAirInventory == other.permitsAirInventory && permitsRelease == other.permitsRelease && episodeOrders == other.episodeOrders
            && liveAllowance == other.liveAllowance
            && detailCastCredits == other.detailCastCredits && directors == other.directors && writers == other.writers
            && showDetailCredits == other.showDetailCredits
            && episodeGuests == other.episodeGuests && originalDetailLogo == other.originalDetailLogo && boxOffice == other.boxOffice
            && trailerStreams == other.trailerStreams
            && behaviorHints == other.behaviorHints && scheduleDisabled == other.scheduleDisabled
    }

    var genres: [String] {
        // The engine emits the genres link category as "Genres" (PLURAL); the old "Genre" (singular)
        // filter matched nothing, so detail + episode headers always showed empty genres. Accept both.
        (links ?? []).filter { ["genre", "genres"].contains($0.category.lowercased()) }.map(\.name)
    }

    /// A PROVISIONAL playback duration in seconds parsed from the human `runtime` string ("60 min",
    /// "1h 32m", "92 min", "2:05:00"). Used by community trickplay to key + start capture at the first
    /// positive timePos, BEFORE mpv emits its `duration` event (which a debrid MKV may never deliver). The
    /// real mpv duration later refines the bucket. Returns nil when no number can be read.
    var runtimeSeconds: Double? {
        guard let r = runtime?.lowercased() else { return nil }
        // `runtime` is add-on-supplied, so everything below computes in Double and caps each field: a garbage
        // value like "3000000000000000:00:00" must yield nil, not trap on Int overflow or poison the community
        // trickplay duration bucket. A single field over 24h (86_400s) is dropped; the final total must be
        // finite and positive and is clamped to a 24h ceiling.
        let maxSeconds = 86_400.0
        func field(_ raw: Substring) -> Double? {
            guard let n = Double(raw.trimmingCharacters(in: .whitespaces)),
                  n.isFinite, n >= 0, n <= maxSeconds else { return nil }
            return n
        }
        func finalize(_ seconds: Double) -> Double? {
            guard seconds.isFinite, seconds > 0 else { return nil }
            return min(seconds, maxSeconds)
        }
        // "h:mm:ss" or "mm:ss" colon form first.
        if r.contains(":") {
            let parts = r.split(separator: ":").compactMap { field($0) }
            if parts.count == 3 { return finalize(parts[0] * 3600 + parts[1] * 60 + parts[2]) }
            if parts.count == 2 { return finalize(parts[0] * 60 + parts[1]) }
        }
        // "1h 32m" / "1 h 32 min" form: sum hours + minutes when an explicit hour marker is present.
        var totalMinutes = 0.0
        var matched = false
        let scanner = Scanner(string: r)
        scanner.charactersToBeSkipped = CharacterSet.alphanumerics.inverted
        while !scanner.isAtEnd {
            guard let n = scanner.scanInt(), n >= 0 else { break }
            let value = Double(n)
            guard value <= maxSeconds else { return nil }
            let unit = scanner.scanCharacters(from: CharacterSet.lowercaseLetters) ?? ""
            if unit.hasPrefix("h") { totalMinutes += value * 60; matched = true }
            else { totalMinutes += value; matched = true }   // bare number or "min" -> minutes
        }
        guard matched else { return nil }
        return finalize(totalMinutes * 60)
    }
    var imdbRating: String? {
        (links ?? []).first { $0.category.caseInsensitiveCompare("imdb") == .orderedSame }?.name
    }

    // Only display text belongs to a credit. An add-on cannot supply a person route or a headshot.
    struct Credit: Equatable, Sendable {
        let name: String
        let character: String?
        var additionalRoles: [String] = []
        var roleNames: [String] { [character].compactMap { $0 } + additionalRoles }

        static func text(_ raw: String?) -> String? {
            guard let raw, raw.utf8.count <= 160 else { return nil }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.lowercased() != "null",
                  !value.contains("://"), !value.hasPrefix("/"),
                  value.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:|[<>@\\]"#, options: .regularExpression) == nil,
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            return value
        }

        private enum Key: CodingKey { case name, character, role, roles }
        static func read(_ decoder: Decoder, cast: Bool) -> Credit? {
            if let raw = try? decoder.singleValueContainer().decode(String.self) {
                return text(raw).map { Credit(name: $0, character: nil) }
            }
            guard CoreLink.permitsSearchHint(decoder), let row = try? decoder.container(keyedBy: Key.self),
                  let name = text(try? row.decode(String.self, forKey: .name)) else { return nil }
            if cast, !CoreLink.acting(decoder) { return nil }
            var labels: [String] = []
            func add(_ value: String?) {
                guard let label = text(value), !labels.contains(label) else { return }
                labels.append(label)
            }
            func readLabels(_ fields: KeyedDecodingContainer<Key>) {
                add(try? fields.decode(String.self, forKey: .character))
                add(try? fields.decode(String.self, forKey: .role))
            }
            readLabels(row)
            if var roles = try? row.nestedUnkeyedContainer(forKey: .roles) {
                while !roles.isAtEnd, roles.currentIndex < 64, let role = try? roles.superDecoder() {
                    if let value = try? role.singleValueContainer().decode(String.self) {
                        add(value)
                    } else if CoreLink.permitsSearchHint(role), let fields = try? role.container(keyedBy: Key.self), CoreLink.acting(role) {
                        readLabels(fields)
                    }
                }
            }
            return Credit(name: name, character: labels.first, additionalRoles: Array(labels.dropFirst()))
        }
    }

    private struct CreditRows: Decodable, Equatable, Sendable {
        let rows: [Credit]
        init(from decoder: Decoder) throws {
            let cast = ["cast", "actors", "actor", "guestStars", "guest_stars"].contains(decoder.codingPath.last?.stringValue ?? "")
            guard var list = try? decoder.unkeyedContainer() else {
                rows = Credit.read(decoder, cast: cast).map { [$0] } ?? []
                return
            }
            var people: [Credit] = []
            while list.currentIndex < 128, !list.isAtEnd, let row = try? list.superDecoder() {
                if let entry = Credit.read(row, cast: cast) { people.append(entry) }
            }
            rows = people
        }
    }

    // A name is display text, not an identity. Keep separate source rows separate on Detail,
    // even when the compact name list used elsewhere has already shown that spelling.
    var detailCastCredits: [Credit] {
        guard showDetailCredits else { return [] }
        var people = [castRows, actors, actor].compactMap { $0 }.flatMap(\.rows)
        for link in (links ?? []).prefix(256) where link.searchVisible && ["actor", "actors", "cast"].contains(link.category.lowercased()) {
            if let name = Credit.text(link.name) { people.append(.init(name: name, character: link.character)) }
        }
        return people
    }

    /// Preserve only display text from the selected inventory. No add-on person ID, URL or photo
    /// becomes a route. Only the independently validated season response can supply a person link.
    private static func guests(_ row: KeyedDecodingContainer<CodingKeys>) -> [String: [Credit]] {
        enum VideoKey: CodingKey { case id, guestStars, guest_stars, links }
        guard var videos = try? row.nestedUnkeyedContainer(forKey: .videos) else { return [:] }
        var result: [String: [Credit]] = [:]
        while !videos.isAtEnd, let decoder = try? videos.superDecoder() {
            guard CoreLink.permitsSearchHint(decoder, detail: true),
                  let fields = try? decoder.container(keyedBy: VideoKey.self),
                  fields.contains(.guestStars) || fields.contains(.guest_stars),
                  CoreLink.permitsDetails(try? fields.decodeIfPresent([CoreLink].self, forKey: .links)),
                  let id = try? fields.decode(String.self, forKey: .id), !id.isEmpty,
                  let rows = try? fields.decode(CreditRows.self, forKey: fields.contains(.guestStars) ? .guestStars : .guest_stars),
                  !rows.rows.isEmpty else { continue }
            result[id] = rows.rows
        }
        return result
    }

    /// Only an explicit language match among distinct, provider-tagged logo files is an
    /// original-language alternative. Never reinterpret a language-neutral image or a URL.
    private static func originalLogo(_ row: KeyedDecodingContainer<CodingKeys>) -> String? {
        enum ImageKey: CodingKey { case logos, iso_639_1, file_path }
        let primary = try? row.decode(String.self, forKey: .original_language)
        let alternate = try? row.decode(String.self, forKey: .originalLanguage)
        guard let code = primary ?? alternate, !row.contains(.original_language) || primary == code,
              !row.contains(.originalLanguage) || alternate == code,
              code.range(of: #"^[a-z]{2}$"#, options: .regularExpression) != nil,
              let group = try? row.superDecoder(forKey: .images), CoreLink.permitsSearchHint(group),
              let images = try? group.container(keyedBy: ImageKey.self),
              var logos = try? images.nestedUnkeyedContainer(forKey: .logos) else { return nil }
        var original: String?
        var alternatives: Set<String> = []
        while !logos.isAtEnd, logos.currentIndex < 128, let decoder = try? logos.superDecoder() {
            guard CoreLink.permitsSearchHint(decoder), let logo = try? decoder.container(keyedBy: ImageKey.self),
                  let language = try? logo.decode(String.self, forKey: .iso_639_1),
                  language.range(of: #"^[a-z]{2}$"#, options: .regularExpression) != nil,
                  let path = try? logo.decode(String.self, forKey: .file_path),
                  path.range(of: #"^/[A-Za-z0-9_-]{1,96}\.png\z"#, options: .regularExpression) != nil else { continue }
            if language == code { original = original ?? path } else { alternatives.insert(path) }
        }
        guard let original, alternatives.contains(where: { $0 != original }) else { return nil }
        return "https://image.tmdb.org/t/p/w500" + original
    }

    var castCredits: [Credit] { credits([castRows, actors, actor], ["cast", "actors", "actor"]) }
    var cast: [String] { castCredits.map(\.name) }
    var directors: [String] { credits([director, directorRows], ["director", "directors"]).map(\.name) }
    var writers: [String] { credits([writer, writerRows], ["writer", "writers"]).map(\.name) }

    private func credits(_ fields: [CreditRows?], _ categories: Set<String>) -> [Credit] {
        guard showDetailCredits else { return [] }
        var people: [Credit] = []
        var indices: [String: Int] = [:]
        func add(_ credit: Credit) {
            if let index = indices[credit.name] {
                if people[index].character == nil, credit.character != nil { people[index] = credit }
            } else if people.count < 64 {
                indices[credit.name] = people.count
                people.append(credit)
            }
        }
        for field in fields { field?.rows.forEach(add) }
        for link in (links ?? []).prefix(256) where link.searchVisible && categories.contains(link.category.lowercased()) {
            guard let name = Credit.text(link.name) else { continue }
            add(Credit(name: name, character: link.character))
        }
        return people
    }

    /// The first trailer's YouTube id, if the meta carries a playable YouTube trailer. Stremio metas
    /// expose trailers via `trailerStreams` whose source is a YouTube id; some older add-ons only
    /// fill `links` with a "Trailer" category pointing at a youtube.com URL, so fall back to that.
    var trailerYouTubeID: String? {
        if let yt = (trailerStreams ?? []).compactMap(\.ytId).first(where: { !$0.isEmpty }) {
            return yt
        }
        let trailerLinks = (links ?? []).filter { $0.category.caseInsensitiveCompare("Trailer") == .orderedSame }
        for link in trailerLinks {
            if let url = link.url, let id = Self.youTubeID(from: url) { return id }
        }
        for link in trailerLinks {
            if let id = Self.youTubeID(from: link.name) { return id }
        }
        return nil
    }

    /// All episodes ordered (season, then episode, then id) across EVERY season, the list handed to the
    /// player so in-player Next / auto-advance rolls past the season boundary into the next season's first
    /// episode (was per-season, so it dead-ended at the last episode of a season).
    var orderedEpisodes: [CoreVideo] { (videos ?? []).orderedBySeasonEpisode }

    /// Extract a YouTube video id from a watch / share / embed URL (or a bare 11-char id).
    static func youTubeID(from string: String) -> String? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), let host = url.host?.lowercased() {
            if host.contains("youtu.be") {
                let id = url.lastPathComponent
                return id.isEmpty ? nil : id
            }
            if host.contains("youtube.com") {
                if let v = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "v" })?.value, !v.isEmpty {
                    return v
                }
                // /embed/<id>, /shorts/<id>, /v/<id>
                let last = url.lastPathComponent
                return last.isEmpty ? nil : last
            }
        }
        // Bare 11-character YouTube id.
        let idChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        if trimmed.count == 11, trimmed.unicodeScalars.allSatisfy({ idChars.contains($0) }) {
            return trimmed
        }
        return nil
    }

    /// A minimal placeholder meta for a title whose Cinemeta meta is nil (a brand-new/unreleased title:
    /// the `tt` exists at TMDB but is not yet in Cinemeta). The detail page is driven entirely by this
    /// meta, so meta=nil used to leave an empty hero AND blocked the sources list. This synthesizes just
    /// enough (id, type, name, and Stremio's standard metahub-by-tt backdrop/logo) so the hero paints and
    /// the stream request can still fire on the `tt`. Built via JSON decode so it tracks the struct's own
    /// field set with no manual memberwise init. Returns nil only if the decoder itself fails (never, here).
    static func placeholder(id: String, type: String, name: String) -> CoreMetaItem? {
        let bg = id.hasPrefix("tt") ? "https://images.metahub.space/background/big/\(id)/img" : ""
        let logo = id.hasPrefix("tt") ? "https://images.metahub.space/logo/medium/\(id)/img" : ""
        let json: [String: Any] = [
            "id": id, "type": type, "name": name,
            "background": bg, "logo": logo,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(CoreMetaItem.self, from: data)
    }
}

/// Meta-level `behaviorHints` (NOT the per-stream `CoreStreamBehaviorHints`). All fields optional so
/// sparse add-ons decode. A schedule can describe a channel guide or a series' episode calendar.
struct CoreMetaBehaviorHints: Decodable, Equatable, Sendable {
    let hasScheduledVideos: Bool?
    let featuredVideoId: String?
    /// The canonical video id for a single-video title (a movie). For a title from a TMDB/Kitsu catalog
    /// the meta `id` is tmdb:/kitsu: but `defaultVideoId` carries the imdb id (tt...). Official Stremio
    /// uses this as the movie stream-path id, so imdb-keyed stream add-ons (idPrefixes ["tt"]) match;
    /// passing the raw tmdb id instead silently drops every imdb add-on from the plan.
    let defaultVideoId: String?

    private let explicitLive: Bool
    var indicatesLive: Bool { explicitLive || hasScheduledVideos == true }

    /// Cinemeta sets this hint even on completed series. Only treat it as an
    /// episode calendar when every entry identifies an episode of this series.
    func marksLiveTitle(type: String, id: String, videos: [CoreVideo]?) -> Bool {
        guard hasScheduledVideos == true, !explicitLive else { return explicitLive }
        guard type == "series", featuredVideoId == nil, defaultVideoId == nil,
              CoreCWItem.LiveFlag.canHaveEpisodeCalendar(id), let videos, !videos.isEmpty else { return true }
        // An anime catalogue counts without seasons, and others list every episode under the show's one IMDb number.
        let isIMDb = CoreCWItem.LiveFlag.isIMDb(id)
        let alias = isIMDb ? nil : videos.first?.id.split(separator: ":").first.flatMap { CoreCWItem.LiveFlag.isIMDb($0) ? $0 : nil }
        return !videos.allSatisfy { video in
            guard let season = video.season, season >= 0, let episode = video.episode, episode > 0,
                  video.advisoryScope.allows(id) || video.releaseScope.allows(id) else { return false }
            return video.id == "\(id):\(season):\(episode)" || (!isIMDb && video.id == "\(id):\(episode)")
                || alias.map { video.id == "\($0):\(season):\(episode)" } == true
        }
    }

    private enum CodingKeys: String, CodingKey {
        case hasScheduledVideos, featuredVideoId, defaultVideoId, live, isLive, is_live, scheduled, isScheduled, is_scheduled, has_scheduled_videos
    }
    init(from decoder: Decoder) {
        let hints = try? decoder.container(keyedBy: CodingKeys.self)
        explicitLive = [CodingKeys.live, .isLive, .is_live, .scheduled, .isScheduled, .is_scheduled, .has_scheduled_videos]
            .contains { (try? hints?.decode(Bool.self, forKey: $0)) == true }
        hasScheduledVideos = try? hints?.decode(Bool.self, forKey: .hasScheduledVideos)
        featuredVideoId = try? hints?.decode(String.self, forKey: .featuredVideoId)
        defaultVideoId = try? hints?.decode(String.self, forKey: .defaultVideoId)
    }
}


/// Pure, engine-free now/next selection over a live channel's scheduled `videos[]`. Mirrors the
/// reference serializer's now/next rule: NOW is the latest program that has already started
/// (`released <= reference`), NEXT is the earliest program still to come (`released > reference`).
/// Unit-testable in isolation: inject `reference` for deterministic results. Returns nil (so callers
/// fall back to the description / hide the strip) unless the meta is flagged scheduled AND at least
/// one dated program resolves to now or next.
struct EPGSchedule {
    let now: CoreVideo?
    let next: CoreVideo?

    init?(meta: CoreMetaItem, reference: Date = Date()) {
        guard !meta.scheduleDisabled, meta.behaviorHints?.hasScheduledVideos == true,
              let videos = meta.videos else { return nil }
        let dated = videos.compactMap { v -> (CoreVideo, Date)? in v.releasedDate.map { (v, $0) } }
        guard !dated.isEmpty else { return nil }
        now  = dated.filter { $0.1 <= reference }.max { $0.1 < $1.1 }?.0
        next = dated.filter { $0.1 >  reference }.min { $0.1 < $1.1 }?.0
        guard now != nil || next != nil else { return nil }
    }
}

struct CoreLink: Decodable, Equatable, Sendable {
    let name: String
    let category: String
    let url: String?

    let character: String?
    let restrictedForDiscovery: Bool
    /// Absent means unmarked. An invalid flag prevents use as a content advisory.
    let advisorySpoiler: Bool?
    private enum CodingKeys: String, CodingKey {
        case explicit, isExplicit, is_explicit, is_spoiler
        case name, category, url, character, role, spoiler, isSpoiler
        case id, titleId, seriesId, libraryId, metaId, videoId, episodeId, season, episode, parentId
        case titleID, seriesID, libraryID, metaID, videoID, episodeID, parentID
        case title_id, series_id, library_id, meta_id, video_id, episode_id, parent_id, seasonNumber, episodeNumber, behaviorHints
    }

    let searchVisible: Bool

    /// Optional nested labels do not grant access independently of the enclosing title.
    fileprivate static func permitsDetails(_ links: [CoreLink]?) -> Bool {
        (links ?? []).allSatisfy { link in
            switch link.category.lowercased().filter(\.isLetter) {
            case "agerestricted", "isagerestricted", "adult", "isadult", "nsfw", "isnsfw", "hidden",
                 "ishidden", "restricted", "isrestricted", "blocked", "sensitive", "explicit":
                return link.name.lowercased() == "false"
            case "agerating", "certification", "contentrating", "mpaa", "mpaarating", "rated",
                 "maturityrating", "maturity", "parentalrating": return CoreLink.eligibleCertificate(link.name)
            default: return true
            }
        }
    }

    static func eligibleCertificate(_ value: String) -> Bool {
        LiveAllowance.eligibleCertificate(value)
    }

    /// Keep only counts and denials, never an account dictionary or credentials.
    /// Failed conversions reduce availability instead of invalidating a catalogue.
    struct LiveAllowance: Decodable, Equatable, Sendable {
        struct Count: Decodable, Sendable {
            let value: UInt16?
            init(from decoder: Decoder) {
                let field = try? decoder.singleValueContainer()
                if let text = try? field?.decode(String.self) {
                    value = text.utf8.count <= 5 && text.utf8.allSatisfy { (48...57).contains($0) } ? UInt16(text) : nil
                } else {
                    value = try? field?.decode(UInt16.self)
                }
            }
        }

        private var maximum: UInt16?
        private var used: UInt16 = 0
        private(set) var hiddenFromSearch = false
        private var playbackDenied = false
        private var recordingDenied = false
        private var multiviewDenied = false
        private var deniesOnDemand = false
        private(set) var deniesLive = false
        private var allowedRegions: Set<String>?
        private var blockedRegions = Set<String>()
        private var notBefore: Date?

        func permitsLive(in country: String) -> Bool {
            permitsSinglePlayback && !deniesLive && permitsRegion(country)
        }

        func permitsOnDemand(in country: String) -> Bool {
            permitsSinglePlayback && !deniesOnDemand && (notBefore.map { $0 <= Date() } ?? true) && permitsRegion(country)
        }

        func permitsRegion(_ country: String) -> Bool {
            guard allowedRegions != nil || !blockedRegions.isEmpty else { return true }
            guard Self.region(country) else { return false }
            let code = country.uppercased()
            return allowedRegions?.contains(code) != false && !blockedRegions.contains(code)
        }

        static func eligibleCertificate(_ value: String) -> Bool {
            guard !value.isEmpty, value.utf8.count <= 40 else { return false }
            let code = value.uppercased().filter { $0.isLetter || $0.isNumber }
            return !code.isEmpty && !["NC17", "X", "XX", "XXX", "R18", "18", "18A", "X18", "TVX"].contains(code)
        }

        private static func region(_ value: String) -> Bool {
            value.utf8.count == 2 && value.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) }
        }

        private mutating func include(_ regions: Set<String>) {
            allowedRegions = allowedRegions?.intersection(regions) ?? regions
        }

        // Dates constrain on-demand playback only. A future release remains calendar evidence.
        private mutating func observeRelease(_ value: String) {
            guard (4...35).contains(value.utf8.count) else { return }
            let stamp: String
            if value.count == 4 || value.count == 5 || value.count == 9 {
                stamp = String(value.prefix(4)) + "-01-01T00:00:00Z"
            } else {
                stamp = value.count == 10 ? value + "T00:00:00Z" : value
            }
            guard let date = (try? Date(stamp, strategy: .iso8601)) ??
                    (try? Date(stamp, strategy: .iso8601.time(includingFractionalSeconds: true))) else { return }
            if date > (notBefore ?? .distantPast) { notBefore = date }
        }

        var remaining: Int? { maximum.map { max(0, Int($0) - Int(used)) } ?? (used > 0 ? 0 : nil) }

        init() {}
        /// A one-at-a-time player does not claim recording or multiview rights.
        var permitsSinglePlayback: Bool { !playbackDenied && maximum != 0 }

        func permits(recording: Bool) -> Bool {
            !playbackDenied && !(recording ? recordingDenied : multiviewDenied)
        }
        mutating func restrict(to value: Int) {
            maximum = min(maximum ?? .max, UInt16(exactly: value) ?? 0)
        }
        mutating func observe(active: Int) { used = max(used, UInt16(clamping: active)) }
        mutating func merge(_ other: Self?) {
            guard let other else { return }
            if let maximum = other.maximum { restrict(to: Int(maximum)) }
            used = max(used, other.used)
            hiddenFromSearch = hiddenFromSearch || other.hiddenFromSearch
            playbackDenied = playbackDenied || other.playbackDenied
            recordingDenied = recordingDenied || other.recordingDenied
            multiviewDenied = multiviewDenied || other.multiviewDenied
            deniesOnDemand = deniesOnDemand || other.deniesOnDemand
            deniesLive = deniesLive || other.deniesLive
            if let regions = other.allowedRegions { include(regions) }
            blockedRegions.formUnion(other.blockedRegions)
            if let date = other.notBefore, date > (notBefore ?? .distantPast) { notBefore = date }
        }

        private struct Key: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }

        // Inspect every spelling independently so a grant cannot mask another alias's veto.
        static func playbackFlag(_ name: String) -> Bool? {
            switch name {
            case "canplay", "allowplayback", "playbackallowed", "playable", "isplayable", "canstream",
                 "available", "isavailable", "visible", "isvisible", "regionallowed", "regionavailable",
                 "availableinregion", "isavailableinregion", "isreleased", "enabled", "isenabled":
                return true
            case "withdrawn", "iswithdrawn", "removed", "isremoved", "disabled", "isdisabled",
                 "hidden", "ishidden", "private", "isprivate", "blocked", "isblocked", "restricted", "isrestricted",
                 "geoblocked", "isgeoblocked", "regionblocked", "isregionblocked", "georestricted", "isgeorestricted",
                 "regionrestricted", "isregionrestricted", "unavailable", "isunavailable",
                 "upcoming", "isupcoming", "unreleased", "isunreleased", "adult", "isadult", "nsfw", "isnsfw",
                 "sensitive", "issensitive", "drm", "isdrm", "drmprotected", "isdrmprotected", "requiresdrm",
                 "encrypted", "isencrypted", "protected", "isprotected", "copyprotected":
                return false
            default: return nil
            }
        }

        init(from decoder: Decoder) {
            self.init()
            read(decoder, depth: 0)
        }

        // VOD resolves an exact catalogue and the matching resources at selection.
        // Keep their policies out of the installation's own permissions.
        init(declaration decoder: Decoder) {
            self.init()
            read(decoder, depth: 0, includeDeclarations: false)
        }

        /// A bare resource name has no additional policy. Metadata and movie-only
        /// resources must not change the budget of a linear stream.
        private enum ResourceKey: CodingKey { case name, types }

        private static func isStreamResource(_ decoder: Decoder) -> Bool {
            guard let resource = try? decoder.container(keyedBy: ResourceKey.self),
                  (try? resource.decode(String.self, forKey: .name)) == "stream" else { return false }
            guard let types = try? resource.decode([String].self, forKey: .types) else { return true }
            return types.contains { ["tv", "channel", "channels", "live", "linear", "iptv"].contains($0.lowercased()) }
        }

        private mutating func read(_ decoder: Decoder, depth: Int, includeDeclarations: Bool = true) {
            guard depth < 6, let fields = try? decoder.container(keyedBy: Key.self) else { restrict(to: 0); return }
            for key in fields.allKeys {
                guard key.stringValue.utf8.count <= 64 else { continue }
                let name = key.stringValue.lowercased().filter({ $0 != "_" && $0 != "-" })
                // Fold listing decisions while reading the original nested policy once.
                // An upcoming title may still be searchable before it is playable.
                switch name {
                case "visible", "isvisible", "available", "isavailable", "regionallowed", "regionavailable", "availableinregion":
                    if (try? fields.decode(Bool.self, forKey: key)) != true { hiddenFromSearch = true }
                case "hiddenfromsearch", "ishiddenfromsearch", "excludefromsearch", "hidden", "ishidden",
                     "withdrawn", "iswithdrawn", "removed", "isremoved", "deleted", "private", "isprivate",
                     "blocked", "isblocked", "restricted", "isrestricted", "geoblocked", "regionblocked",
                     "sensitive", "issensitive", "adult", "isadult", "nsfw", "isnsfw", "spoiler", "isspoiler",
                     "unavailable", "isunavailable", "explicit", "isexplicit", "agerestricted", "isagerestricted":
                    if (try? fields.decode(Bool.self, forKey: key)) != false { hiddenFromSearch = true }
                default: break
                }
                switch name {
                case "rights", "permissions", "userinfo", "behaviorhints", "behaviourhints", "manifest":
                    if (try? fields.decodeNil(forKey: key)) == true { continue }
                    guard let nested = try? fields.superDecoder(forKey: key) else { restrict(to: 0); continue }
                    read(nested, depth: depth + 1, includeDeclarations: includeDeclarations)
                case "catalogs", "resources":
                    guard includeDeclarations else { continue }
                    if (try? fields.decodeNil(forKey: key)) == true { continue }
                    guard var list = try? fields.nestedUnkeyedContainer(forKey: key) else { restrict(to: 0); continue }
                    while !list.isAtEnd {
                        guard let child = try? list.superDecoder() else { restrict(to: 0); return }
                        if name == "resources" && !Self.isStreamResource(child) { continue }
                        read(child, depth: depth + 1)
                    }
                case "maxconnections", "maxstreams", "maxconcurrentstreams", "connectionlimit", "streamlimit", "concurrentstreams":
                    restrict(to: Int((try? fields.decode(Count.self, forKey: key).value) ?? 0))
                case "activecons", "activeconnections", "activestreams":
                    guard let value = try? fields.decode(Count.self, forKey: key).value else { restrict(to: 0); continue }
                    observe(active: Int(value))
                case "agerating", "certification", "contentrating", "mpaa", "mpaarating", "rated",
                     "maturityrating", "maturity", "parentalrating":
                    if (try? fields.decode(String.self, forKey: key)).map(Self.eligibleCertificate) != true {
                        deniesOnDemand = true
                    }
                case "allowedregions", "availableregions", "blockedregions":
                    guard let codes = try? fields.decode([String].self, forKey: key), codes.count <= 256,
                          codes.allSatisfy(Self.region) else { playbackDenied = true; continue }
                    let regions = Set(codes.map { $0.uppercased() })
                    if name == "blockedregions" { blockedRegions.formUnion(regions) } else { include(regions) }
                case "released", "releasedate", "firstairdate", "releaseinfo", "year", "releaseyear":
                    if let value = try? fields.decode(String.self, forKey: key) { observeRelease(value) }
                    else if let year = try? fields.decode(Int.self, forKey: key) { observeRelease(String(year)) }
                case "live", "islive":
                    let value = try? fields.decode(Bool.self, forKey: key)
                    if value != true { deniesLive = true }
                    if value != false { deniesOnDemand = true }
                case "scheduled", "isscheduled", "hasscheduledvideos", "dismissed", "notinterested",
                     "hiddenfromrecommendations", "agerestricted", "isagerestricted", "explicit", "isexplicit", "spoiler", "isspoiler":
                    if (try? fields.decode(Bool.self, forKey: key)) != false { deniesOnDemand = true }
                case "allowmultiview", "multiviewallowed":
                    if (try? fields.decode(Bool.self, forKey: key)) != true { multiviewDenied = true }
                case "allowrecording", "recordable", "isrecordable", "canrecord", "allowtimeshift",
                     "recordingallowed", "cantimeshift", "timeshiftallowed":
                    if (try? fields.decode(Bool.self, forKey: key)) != true { recordingDenied = true }
                case "norecord", "norecording":
                    if (try? fields.decode(Bool.self, forKey: key)) != false { recordingDenied = true }
                default:
                    if let expected = Self.playbackFlag(name), (try? fields.decode(Bool.self, forKey: key)) != expected {
                        playbackDenied = true
                    }
                }
            }
        }
    }
    fileprivate static func permitsSearchHint(_ decoder: Decoder, detail: Bool = false, nested: Bool = false) -> Bool {
        enum Policy: String, CodingKey {
            case hidden, isHidden, is_hidden, dismissed, notInterested, hiddenFromRecommendations, removed
            case adult, isAdult, is_adult, nsfw, isNSFW, sensitive, isSensitive, blocked, restricted, isRestricted
            case ageRestricted, isAgeRestricted, age_restricted, is_age_restricted
            case geoBlocked, regionBlocked, isPrivate, `private`, visible, available, regionAvailable, availableInRegion
            case ageRating, certification, contentRating, allowedRegions, availableRegions, blockedRegions, behaviorHints
            case spoiler, isSpoiler, explicit, isExplicit, mpaa, mpaaRating, rated, maturityRating, maturity, parentalRating
            case behavior_hints, behaviourHints, behaviour_hints
        }
        guard let flags = try? decoder.container(keyedBy: Policy.self) else { return false }
        return flags.allKeys.allSatisfy { key in
            switch key {
            case .available, .visible, .regionAvailable, .availableInRegion:
                return (try? flags.decode(Bool.self, forKey: key)) == true
            case .ageRating, .certification, .contentRating, .mpaa, .mpaaRating, .rated, .maturityRating, .maturity, .parentalRating:
                guard detail, let value = try? flags.decode(String.self, forKey: key) else { return false }
                return eligibleCertificate(value)
            case .behaviorHints, .behavior_hints, .behaviourHints, .behaviour_hints:
                guard detail, !nested, let hints = try? flags.superDecoder(forKey: key) else { return false }
                return permitsSearchHint(hints, detail: true, nested: true)
            case .allowedRegions, .availableRegions, .blockedRegions: return false
            default: return (try? flags.decode(Bool.self, forKey: key)) == false
            }
        }
    }

    /// A performer can also direct or write. Prefer an explicit acting job on this title
    /// over a biographical department, but never use a crew credit for a match.
    fileprivate static func acting(_ decoder: Decoder) -> Bool {
        enum Key: String, CodingKey {
            case job, department, knownForDepartment, knownDepartment = "known_for_department"
            case role, character, type, creditType, creditKind = "credit_type", isActor, isCrew, uncredited
        }
        guard let row = try? decoder.container(keyedBy: Key.self) else { return false }
        func value(_ key: Key) -> String {
            guard let raw = try? row.decode(String.self, forKey: key), raw.utf8.count <= 160 else { return "" }
            return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        guard !row.contains(.isActor) || (try? row.decode(Bool.self, forKey: .isActor)) == true,
              !row.contains(.isCrew) || (try? row.decode(Bool.self, forKey: .isCrew)) == false,
              !row.contains(.uncredited) || (try? row.decode(Bool.self, forKey: .uncredited)) == false else { return false }
        let current = [Key.job, .department].filter(row.contains)
        for key in current.isEmpty ? [Key.knownDepartment, .knownForDepartment].filter(row.contains) : current {
            guard ["acting", "actor", "actress", "cast", "voice actor", "voice actress", "performer"].contains(value(key))
            else { return false }
        }
        for key in [Key.role, .character, .type, .creditType, .creditKind] where row.contains(key) {
            if ["director", "directing", "writer", "writing", "screenplay", "producer", "production", "executive producer",
                "crew", "editor", "editing", "composer", "cinematographer", "uncredited"].contains(value(key)) { return false }
        }
        return true
    }

    init(from decoder: Decoder) throws {
        searchVisible = Self.permitsSearchHint(decoder)
        // Add-on links are untrusted: a malformed row must not erase all otherwise-valid links.
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else {
            name = ""
            category = ""
            url = nil
            character = nil
            restrictedForDiscovery = false
            advisorySpoiler = nil
            return
        }
        // A link may be flagged independently of the title or carry a nested veto.
        func restricted(_ row: KeyedDecodingContainer<CodingKeys>) -> Bool {
            [CodingKeys.explicit, .isExplicit, .is_explicit, .spoiler, .isSpoiler, .is_spoiler].contains { key in
                row.contains(key) && (try? row.decode(Bool.self, forKey: key)) != false
            }
        }
        let kind = (try? c.decode(String.self, forKey: .category)) ?? ""
        // A private keyword, rating or release fact must not justify a public match.
        // Optional cast and alias links keep their own visibility rules.
        func restrictedFact(_ searchVisible: Bool) -> Bool {
            guard !searchVisible, kind.utf8.count <= 64 else { return false }
            switch kind.lowercased().filter(\.isLetter) {
            case "genre", "genres", "keyword", "keywords", "imdb", "imdbrating", "votes", "votecount", "imdbvotes",
                 "status", "seriesstatus", "releasestage", "theatricalrelease", "theatricalreleasedate",
                 "homerelease", "homereleasedate", "digitalrelease", "digitalreleasedate", "physicalrelease",
                 "physicalreleasedate", "released", "releasedate", "releaseinfo", "firstairdate", "year", "releaseyear",
                 "certification", "mpaa", "mpaarating", "rated", "contentrating", "agerating", "maturityrating",
                 "maturity", "parentalrating", "runtime", "duration", "runtimeminutes", "durationminutes", "season", "seasons":
                return !Self.permitsSearchHint(decoder, detail: true)
            default: return false
            }
        }
        let denied = restricted(c) || restrictedFact(searchVisible)
        if c.contains(.behaviorHints) {
            let hints = try? c.nestedContainer(keyedBy: CodingKeys.self, forKey: .behaviorHints)
            restrictedForDiscovery = denied || hints.map(restricted) != false
        } else { restrictedForDiscovery = denied }
        // Advisory links inherit the selected title. A nested target is outside this format.
        if c.allKeys.allSatisfy({ [.name, .category, .url, .character, .role, .spoiler, .isSpoiler,
                                   .explicit, .isExplicit, .is_explicit, .is_spoiler].contains($0) }),
           let direct = c.contains(.spoiler) ? try? c.decode(Bool.self, forKey: .spoiler) : false,
           let alias = c.contains(.isSpoiler) ? try? c.decode(Bool.self, forKey: .isSpoiler) : false {
            advisorySpoiler = direct || alias
        } else {
            advisorySpoiler = nil
        }
        character = CoreMetaItem.Credit.text(try? c.decode(String.self, forKey: .character))
            ?? CoreMetaItem.Credit.text(try? c.decode(String.self, forKey: .role))
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        category = ["actor", "actors", "cast"].contains(kind.lowercased()) && !Self.acting(decoder) ? "" : kind
        url = try? c.decode(String.self, forKey: .url)
    }
}

struct CoreVideo: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    private(set) var title: String?
    let released: String?
    private(set) var overview: String?
    private(set) var thumbnail: String?
    private(set) var permitsDetailPreview = true
    /// Work on a value copy so hiding fields cannot reset the provider's live or routing flags.
    func preview(showTitle: Bool, showOverview: Bool, showArtwork: Bool) -> Self {
        var copy = self
        if !showTitle { copy.title = nil }
        if !showOverview { copy.overview = nil }
        if !showArtwork { copy.thumbnail = nil }
        return copy
    }

    fileprivate mutating func withholdPreview() {
        permitsDetailPreview = false
        overview = nil
        thumbnail = nil
    }
    let season: Int?
    let episode: Int?

    /// Retain the provider's veto without keeping raw metadata or suppressing manual playback.
    enum LabelScope: Equatable, Sendable {
        case ordinary, series(String), refused

        func allows(_ seriesID: String) -> Bool {
            switch self {
            case .ordinary: return true
            case .series(let parent): return parent.utf8.elementsEqual(seriesID.utf8)
            case .refused: return false
            }
        }
    }
    let labelScope: LabelScope
    let releaseScope: LabelScope

    /// Only a label belonging to this series can explain a language or
    /// extras keyword in the filename of a candidate episode.
    func episodeSourceTitle(for seriesID: String) -> String? {
        labelScope.allows(seriesID) ? title : nil
    }

    /// Specials can have their own warnings even when they are not numbered for automatic skipping.
    let advisoryScope: LabelScope
    /// Additional provider aliases affect shuffle only, never labels, advisories or Next.
    let shuffleVeto: Bool
    /// Empty means absent. A failed or contradictory alias disables numbering review.
    private(set) var alternateNumbers: [String: Int]? = [:]
    private(set) var indicatesLive = false

    init(id: String, title: String?, released: String?, overview: String?, thumbnail: String?, season: Int?, episode: Int?) {
        self.id = id
        self.title = title
        self.released = released
        self.overview = overview
        self.thumbnail = thumbnail
        self.season = season
        self.episode = episode
        self.labelScope = .ordinary
        self.releaseScope = .ordinary
        self.permitsRelease = true
        self.advisoryScope = .ordinary
        self.shuffleVeto = false
        self.permitsAirInventory = true
        self.liveAllowance = .init()
    }

    private enum Field: String, CodingKey {
        case id, title, released, overview, thumbnail, season, episode, type, behaviorHints, behavior_hints, contentAdvisories, links
        case seasonNumber, season_number, episodeNumber, episode_number, showId, showID, show_id
        case metaId, seriesId, parentId, videoId, isReleased, isSpecial, special, isTrailer, partId, partNumber
        case is_released, is_special, is_scheduled, part_id, part_number, partID, isPart, is_part, trailer
        case metaID, seriesID, parentID, videoID, titleId, titleID, episodeId, episodeID
        case meta_id, series_id, parent_id, video_id, title_id, episode_id, is_live, is_trailer, has_scheduled_videos
        case live, isLive, scheduled, isScheduled, hasScheduledVideos
        case airedSeason, aired_season, airedEpisode, aired_episode, airedEpisodeNumber, aired_episode_number
        case dvdSeason, dvd_season, dvdEpisode, dvd_episode, dvdEpisodeNumber, dvd_episode_number
        case absoluteNumber, absolute_number
    }

    init(from decoder: Decoder) throws {
        let row = try decoder.container(keyedBy: Field.self)
        id = try row.decode(String.self, forKey: .id)
        title = try row.decodeIfPresent(String.self, forKey: .title)
        released = try row.decodeIfPresent(String.self, forKey: .released)
        let links = try? row.decodeIfPresent([CoreLink].self, forKey: .links)
        let available = CoreLink.permitsSearchHint(decoder, detail: true) && CoreLink.permitsDetails(links)
        permitsDetailPreview = available
        overview = available ? try row.decodeIfPresent(String.self, forKey: .overview) : nil
        thumbnail = available ? try row.decodeIfPresent(String.self, forKey: .thumbnail) : nil
        season = try row.decodeIfPresent(Int.self, forKey: .season)
        episode = try row.decodeIfPresent(Int.self, forKey: .episode)
        permitsAirInventory = (try? Self.allowsAirInventory(decoder)) == true
        let hints = try? row.nestedContainer(keyedBy: Field.self, forKey: .behaviorHints)
        indicatesLive = [Field.live, .isLive, .is_live, .scheduled, .isScheduled, .is_scheduled, .hasScheduledVideos, .has_scheduled_videos]
            .contains { (try? row.decode(Bool.self, forKey: $0)) == true || (try? hints?.decode(Bool.self, forKey: $0)) == true }
        let scope = try? Self.scope(row, id: id)
        labelScope = scope?.label ?? .refused
        permitsRelease = (try? Self.ReleasePermission(from: decoder).allowed) == true
        liveAllowance = CoreLink.LiveAllowance(from: decoder)
        releaseScope = labelScope == .refused
            ? ((try? Self.scope(row, id: id, forecast: true).label) ?? .refused) : labelScope
        advisoryScope = scope?.advisory ?? .refused
        shuffleVeto = (try? Self.vetoesShuffle(row)) ?? true
        alternateNumbers = (try? Self.permitsNumbering(decoder)) == true ? try? Self.numbers(row) : nil
        contentAdvisories = try? row.decodeIfPresent(Advisories.self, forKey: .contentAdvisories)
    }

    fileprivate static func permitsNumbering(_ decoder: Decoder, titleID: String? = nil, order: String? = nil) throws -> Bool {
        enum Key: String, CodingKey {
            case behaviorHints, behavior_hints, restricted, isRestricted, is_restricted
            case blocked, isBlocked, is_blocked, deleted, isDeleted, is_deleted
            case locked, isLocked, is_locked, hasAired, has_aired, isAired, is_aired
            case unavailable, isUnavailable, is_unavailable, geoBlocked, regionBlocked
            case upcoming, isUpcoming, is_upcoming, unreleased, isUnreleased, is_unreleased
            case future, isFuture, is_future, unaired, isUnaired, is_unaired
            case parentId, parentID, parent_id, showId, showID, show_id
            case source, sourceId, sourceID, source_id, provider, providerId, providerID, provider_id
            case addon, addonId, addonID, addon_id, installationId, installationID, installation_id
            case manifestUrl, manifestURL, manifest_url, sourceUrl, sourceURL, source_url
            case addonUrl, addonURL, addon_url, addonBase, addon_base, providerUrl, providerURL, provider_url
            case transportUrl, transportURL, transport_url, order, episodeOrder, episode_order
        }
        let input = try decoder.container(keyedBy: Key.self)
        var layers = [input]
        var declared = order
        for key: Key in [.behaviorHints, .behavior_hints] where input.contains(key) {
            if try !input.decodeNil(forKey: key) { layers.append(try input.nestedContainer(keyedBy: Key.self, forKey: key)) }
        }
        for layer in layers {
            for key in layer.allKeys {
                switch key {
                case .behaviorHints, .behavior_hints: continue
                case .parentId, .parentID, .parent_id, .showId, .showID, .show_id:
                    if let titleID, try !layer.decode(String.self, forKey: key).utf8.elementsEqual(titleID.utf8) { return false }
                case .source, .sourceId, .sourceID, .source_id, .provider, .providerId, .providerID, .provider_id,
                     .addon, .addonId, .addonID, .addon_id, .installationId, .installationID, .installation_id,
                     .transportUrl, .transportURL, .transport_url,
                     .manifestUrl, .manifestURL, .manifest_url, .sourceUrl, .sourceURL, .source_url,
                     .addonUrl, .addonURL, .addon_url, .addonBase, .addon_base, .providerUrl, .providerURL, .provider_url:
                    // Only the selected installation's request can attest the source.
                    return false
                case .order, .episodeOrder, .episode_order:
                    let value = try layer.decode(String.self, forKey: key)
                    guard ["provider", "aired", "dvd", "absolute"].contains(value),
                          declared == nil || declared == value else { return false }
                    declared = value
                case .hasAired, .has_aired, .isAired, .is_aired:
                    if try !layer.decode(Bool.self, forKey: key) { return false }
                default:
                    if try layer.decode(Bool.self, forKey: key) { return false }
                }
            }
        }
        return true
    }

    private static func numbers(_ row: KeyedDecodingContainer<Field>) throws -> [String: Int]? {
        var sources = [row]
        for key: Field in [.behaviorHints, .behavior_hints] where row.contains(key) {
            if try !row.decodeNil(forKey: key) { sources.append(try row.nestedContainer(keyedBy: Field.self, forKey: key)) }
        }
        var result = [String: Int]()
        for aliases: [Field] in [[.airedSeason, .aired_season],
                                 [.airedEpisode, .aired_episode, .airedEpisodeNumber, .aired_episode_number],
                                 [.dvdSeason, .dvd_season], [.dvdEpisode, .dvd_episode, .dvdEpisodeNumber, .dvd_episode_number],
                                 [.absoluteNumber, .absolute_number]] {
            let name = aliases[0].rawValue
            for source in sources {
                for key in aliases where source.contains(key) {
                    let value = try source.decode(Int.self, forKey: key)
                    guard result[name] == nil || result[name] == value else { return nil }
                    result[name] = value
                }
            }
        }
        return result
    }

    private static func vetoesShuffle(_ row: KeyedDecodingContainer<Field>) throws -> Bool {
        var sources = [row]
        for key: Field in [.behaviorHints, .behavior_hints] where row.contains(key) {
            if try !row.decodeNil(forKey: key) {
                sources.append(try row.nestedContainer(keyedBy: Field.self, forKey: key))
            }
        }
        for source in sources {
            if try source.decodeIfPresent(Bool.self, forKey: .is_released) == false { return true }
            // Providers may also supply a trailer URL for an ordinary episode.
            if (try? source.decode(Bool.self, forKey: .trailer)) == true { return true }
            for field: Field in [.is_special, .is_scheduled, .part_id, .part_number, .partID, .isPart, .is_part] {
                // Non-boolean part IDs or numbers also veto through the caller's fail-closed decode.
                if try source.decodeIfPresent(Bool.self, forKey: field) == true { return true }
            }
        }
        return false
    }

    private static func scope(_ row: KeyedDecodingContainer<Field>, id: String, forecast: Bool = false) throws
        -> (label: LabelScope, advisory: LabelScope) {
        var parent: String?
        var special = false
        var sources = [row]
        for key: Field in [.behaviorHints, .behavior_hints] where row.contains(key) {
            if try !row.decodeNil(forKey: key) {
                sources.append(try row.nestedContainer(keyedBy: Field.self, forKey: key))
            }
        }
        for source in sources {
            if let type = try source.decodeIfPresent(String.self, forKey: .type), type.lowercased() != "episode" {
                return (.refused, .refused)
            }
            for field: Field in [.live, .isLive, .is_live, .scheduled, .isScheduled, .is_scheduled, .hasScheduledVideos,
                                 .has_scheduled_videos, .isTrailer, .is_trailer, .partId, .partNumber] {
                if try source.decodeIfPresent(Bool.self, forKey: field) == true { return (.refused, .refused) }
            }
            if !forecast, try source.decodeIfPresent(Bool.self, forKey: .isReleased) == false { return (.refused, .refused) }
            for field: Field in [.isSpecial, .special] {
                if try source.decodeIfPresent(Bool.self, forKey: field) == true { special = true }
            }
            for field: Field in [.season, .seasonNumber, .season_number, .episode, .episodeNumber, .episode_number] where source.contains(field) {
                let expected: Field = field == .season || field == .seasonNumber || field == .season_number ? .season : .episode
                if try source.decodeIfPresent(Int.self, forKey: field) != row.decodeIfPresent(Int.self, forKey: expected) {
                    return (.refused, .refused)
                }
            }
            for field: Field in [.id, .videoId, .videoID, .video_id, .episodeId, .episodeID, .episode_id] {
                if let video = try source.decodeIfPresent(String.self, forKey: field), !video.utf8.elementsEqual(id.utf8) {
                    return (.refused, .refused)
                }
            }
            for field: Field in [.seriesId, .parentId, .metaId, .titleId, .seriesID, .parentID, .metaID, .titleID,
                                 .series_id, .parent_id, .meta_id, .title_id, .showId, .showID, .show_id] {
                guard let value = try source.decodeIfPresent(String.self, forKey: field) else { continue }
                if let parent, !parent.utf8.elementsEqual(value.utf8) { return (.refused, .refused) }
                parent = value
            }
        }
        let evidence = parent.map(LabelScope.series) ?? .ordinary
        return (special ? .refused : evidence, evidence)
    }

    /// Keep only bounded structured inputs. Malformed optional data cannot drop a title or
    /// episode, and free-form notes, links and other fields never become advisory text.
    struct Advisories: Decodable, Equatable, Sendable {
        struct Row: Decodable, Equatable, Sendable {
            let category: String
            let severity: String
            let spoiler: Bool
            private enum CodingKeys: String, CodingKey {
                case category, severity, spoiler, isSpoiler
                case id, titleId, seriesId, libraryId, metaId, videoId, episodeId, season, episode, parentId
                case titleID, seriesID, libraryID, metaID, videoID, episodeID, parentID
                case title_id, series_id, library_id, meta_id, video_id, episode_id, parent_id, seasonNumber, episodeNumber, behaviorHints
            }

            init(from decoder: Decoder) throws {
                let input = try decoder.container(keyedBy: CodingKeys.self)
                category = try input.decode(String.self, forKey: .category)
                severity = try input.decode(String.self, forKey: .severity)
                guard input.allKeys.allSatisfy({ [.category, .severity, .spoiler, .isSpoiler].contains($0) }) else {
                    throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Nested advisory target"))
                }
                let direct = input.contains(.spoiler) ? try input.decode(Bool.self, forKey: .spoiler) : false
                let alias = input.contains(.isSpoiler) ? try input.decode(Bool.self, forKey: .isSpoiler) : false
                spoiler = direct || alias
            }
        }
        let rows: [Row]?
        init(from decoder: Decoder) {
            guard var list = try? decoder.unkeyedContainer(), let count = list.count, count <= 32 else {
                rows = nil
                return
            }
            var accepted = [Row]()
            while !list.isAtEnd, let decoder = try? list.superDecoder() {
                if let row = try? Row(from: decoder), row.category.utf8.count <= 48,
                   row.severity.utf8.count <= 16 { accepted.append(row) }
            }
            rows = accepted
        }
    }

    var contentAdvisories: Advisories? = nil
    let permitsAirInventory: Bool
    let permitsRelease: Bool
    let liveAllowance: CoreLink.LiveAllowance

    func permitsCWPlayback(in titleID: String) -> Bool {
        permitsRelease && !indicatesLive && labelScope.allows(titleID) &&
            releaseScope.allows(titleID) && advisoryScope.allows(titleID)
    }

    /// A provider may explicitly say a future episode has not been released.
    /// This does not override a restriction on showing that episode at all.
    struct ReleasePermission: Decodable {
        let allowed: Bool
        private enum Flag: String, CodingKey {
            case behaviorHints, behavior_hints, withdrawn, isWithdrawn, is_withdrawn, removed, hidden, isHidden, is_hidden
            case isPrivate, is_private, privateFlag = "private", blocked, isBlocked, is_blocked, disabled
        }
        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: Flag.self)
            var layers = [root]
            for key: Flag in [.behaviorHints, .behavior_hints] where root.contains(key) {
                if try !root.decodeNil(forKey: key) { layers.append(try root.nestedContainer(keyedBy: Flag.self, forKey: key)) }
            }
            allowed = layers.allSatisfy { row in
                row.allKeys.allSatisfy { key in
                    key == .behaviorHints || key == .behavior_hints || (try? row.decode(Bool.self, forKey: key)) == false
                }
            }
        }
    }

    /// Consult both layers on the original decoder. Never retain provider metadata or
    /// reinterpret a malformed refusal as permission to publish a count or release date.
    fileprivate static func allowsAirInventory(_ decoder: Decoder, titleID: String? = nil) throws -> Bool {
        enum Key: String, CodingKey {
            case behaviorHints, behavior_hints, live, isLive, is_live, scheduled, isScheduled, is_scheduled
            case hasScheduledVideos, has_scheduled_videos, partial, isPartial, is_partial, hasMore, has_more
            case withdrawn, isWithdrawn, is_withdrawn, removed, hidden, isHidden, is_hidden
            case isPrivate, is_private, privateFlag = "private"
            case available, isAvailable, is_available, complete, isComplete, is_complete
            case isReleased, is_released, is_special, part_id, part_number, partID, isPart, is_part
            case seriesId, seriesID, series_id, metaId, metaID, meta_id, titleId, titleID, title_id
        }
        let row = try decoder.container(keyedBy: Key.self)
        var layers = [row]
        for key: Key in [.behaviorHints, .behavior_hints] where row.contains(key) {
            if try !row.decodeNil(forKey: key) {
                layers.append(try row.nestedContainer(keyedBy: Key.self, forKey: key))
            }
        }
        for layer in layers {
            for key in layer.allKeys {
                switch key {
                case .behaviorHints, .behavior_hints: continue
                case .available, .isAvailable, .is_available, .complete, .isComplete, .is_complete,
                     .isReleased, .is_released:
                    if try !layer.decode(Bool.self, forKey: key) { return false }
                case .seriesId, .seriesID, .series_id, .metaId, .metaID, .meta_id, .titleId, .titleID, .title_id:
                    if let titleID, try !layer.decode(String.self, forKey: key).utf8.elementsEqual(titleID.utf8) { return false }
                default:
                    if try layer.decode(Bool.self, forKey: key) { return false }
                }
            }
        }
        return true
    }

    /// Display helpers used by the player's episode list and Prev/Next buttons.
    ///
    /// DISPLAY ONLY. `episode ?? 0` collapses "not resolved yet" and "explicitly episode 0" (specials are
    /// legitimately numbered E0) into the same value, so this must never enter a fetch, cache, pool, or
    /// publication identity. Identity paths read the optional `episode` directly and treat absence as absence;
    /// see `SourceIndexIdentity.contentKey`, which rejects a PARTIAL coordinate pair rather than widening it.
    var episodeNumber: Int { episode ?? 0 }
    var episodeTitle: String {
        if let title, !title.isEmpty { return title }
        return "Episode \(episode ?? 0)"
    }

    /// The `released` string parsed as a `Date` (non-breaking; display still uses the raw string).
    /// Live/EPG schedules carry an ISO-8601 UTC timestamp here; try the plain form first, then the
    /// fractional-seconds variant some add-ons emit. Returns nil when absent or unparseable.
    var releasedDate: Date? {
        guard let released else { return nil }
        return ISO8601DateFormatter.epg.date(from: released)
            ?? ISO8601DateFormatter.epgFractional.date(from: released)
    }
}

extension Array where Element == CoreVideo {
    /// Episodes ordered by (season, episode, id) across all seasons. The cross-season player list, so
    /// auto-advance rolls from a season's last episode into the next season's first (shared by the iOS/Mac
    /// and tvOS detail screens). Specials (season 0) sort first and don't interrupt end-of-season advance.
    var orderedBySeasonEpisode: [CoreVideo] {
        sorted {
            let ls = $0.season ?? 0, rs = $1.season ?? 0
            if ls != rs { return ls < rs }
            let le = $0.episode ?? 0, re = $1.episode ?? 0
            if le != re { return le < re }
            return $0.id < $1.id
        }
    }
}

extension ISO8601DateFormatter {
    /// Immutable parser handles: no cross-thread formatter sharing, actor hop or per-video allocation.
    /// Keep the existing `.epg.date(from:)` API for episode, watched and Trakt readers.
    struct EPGParser: Sendable {
        private let includingFractionalSeconds: Bool

        init(includingFractionalSeconds: Bool) {
            self.includingFractionalSeconds = includingFractionalSeconds
        }

        func date(from value: String) -> Date? {
            // Preserve the existing formatter's precision and leniency. Each thread owns at most
            // these two fixed-key instances; no formatter escapes this synchronous parsing call.
            let key = includingFractionalSeconds ? "tv.vortx.epg.fractional.v1" : "tv.vortx.epg.plain.v1"
            let storage = Thread.current.threadDictionary
            let formatter: ISO8601DateFormatter
            if let cached = storage[key] as? ISO8601DateFormatter {
                formatter = cached
            } else {
                let created = ISO8601DateFormatter()
                if includingFractionalSeconds {
                    created.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                }
                storage[key] = created
                formatter = created
            }
            return formatter.date(from: value)
        }
    }

    static let epg = EPGParser(includingFractionalSeconds: false)
    static let epgFractional = EPGParser(includingFractionalSeconds: true)
}

/// One addon's stream response for the selected meta/episode (`ResourceLoadable<Vec<Stream>>`).
struct CoreStreamGroup: Decodable, Sendable {
    let request: CoreResourceRequest
    let content: CoreLoadable<[CoreStream]>?
}

/// Opaque identity for one logical media load. Equality is the only supported operation: callers use it
/// to prove that an engine callback came from the load whose state they are about to publish.
struct PlayerLoadToken: Hashable, Sendable {
    private let value = UUID()

    init() {}

    /// Names this load in a diagnostics line so the lines of one load can be read together. Random per load
    /// and never used for ownership.
    var diagnosticLabel: String { String(value.uuidString.prefix(6)).lowercased() }
}

/// A play-head sample with the exact logical load that produced it. URL equality is deliberately absent:
/// proxies, redirects, remux mounts, and repeated CDN URLs can all rewrite or reuse a URL.
struct PlayerTimePositionEvent: Sendable {
    let seconds: Double
    let loadToken: PlayerLoadToken
    /// MPV's attributed settlement evidence takes precedence; other engines can explicitly distinguish
    /// optimistic seek targets from completed/observed positions without fabricating an MPV receipt.
    let mpvSeekSettlement: MPVSeekSettlementEvidence?
    private let nonMPVPositionSettled: Bool
    var positionSettled: Bool { mpvSeekSettlement?.settled ?? nonMPVPositionSettled }
    var transportSettled: Bool {
        guard let evidence = mpvSeekSettlement else { return nonMPVPositionSettled }
        return evidence.settled && evidence.attributed
    }

    init(seconds: Double, loadToken: PlayerLoadToken,
         mpvSeekSettlement: MPVSeekSettlementEvidence? = nil,
         positionSettled: Bool = true) {
        self.seconds = seconds
        self.loadToken = loadToken
        self.mpvSeekSettlement = mpvSeekSettlement
        self.nonMPVPositionSettled = positionSettled
    }
}

/// Pure callback-provenance state used by the libmpv bridge and its standalone regressions. The controller
/// serializes mutations with its own lock; this value only defines the fail-closed state transitions.
struct PlayerLoadProvenanceState: Sendable {
    struct CommandResultField: Equatable {
        let key: String
        let int64Value: Int64?
    }

    private var requestedTokens: [Int64: PlayerLoadToken] = [:]
    private(set) var activeEntryID: Int64?
    private(set) var activeToken: PlayerLoadToken?
    private(set) var fileLoaded = false

    mutating func invalidate() {
        requestedTokens.removeAll(keepingCapacity: true)
        activeEntryID = nil
        activeToken = nil
        fileLoaded = false
    }

    mutating func registerRequest(entryID: Int64, token: PlayerLoadToken) {
        guard entryID > 0 else { return }
        requestedTokens[entryID] = token
        // `loadfile replace` succeeded and the exact playlist entry is now registered. Publish the
        // request token immediately so the caller can prove issuance synchronously. Property callbacks
        // still stay closed until `bindStart` because `callbackToken` requires an active entry below.
        activeEntryID = nil
        activeToken = token
        fileLoaded = false
    }

    /// Complete one synchronous `loadfile replace` attempt. A rejected command did not change mpv's
    /// playlist, so the previous request remains the only callback owner. An accepted command retires the
    /// previous provenance and publishes the new request atomically. If mpv accepted the command but did not
    /// expose a usable playlist-entry ID, invalidate instead of falsely restoring a token for media mpv has
    /// already replaced.
    @discardableResult
    mutating func completeReplacement(commandSucceeded: Bool, entryID: Int64,
                                      token: PlayerLoadToken) -> Bool {
        guard commandSucceeded else { return false }
        guard entryID > 0 else {
            invalidate()
            return false
        }
        invalidate()
        registerRequest(entryID: entryID, token: token)
        return true
    }

    /// Extract the one immutable playlist entry id returned by `loadfile`. Missing, mistyped, duplicate,
    /// or non-positive fields are unusable because associating the request with a guessed playlist entry
    /// would let a later callback publish the wrong media identity.
    static func playlistEntryID(from fields: [CommandResultField]) -> Int64? {
        let matches = fields.filter { $0.key == "playlist_entry_id" }
        guard matches.count == 1, let entryID = matches[0].int64Value, entryID > 0 else { return nil }
        return entryID
    }

    mutating func bindStart(entryID: Int64) {
        // `loadfile replace` can leave an old START_FILE already queued behind the controller lock. Accepted
        // replacement retired that entry's mapping, so ignore it instead of clearing the new request's
        // provisional active token. Callbacks remain closed until the registered new entry starts.
        guard let token = requestedTokens[entryID] else { return }
        activeEntryID = entryID
        activeToken = token
        fileLoaded = false
    }

    mutating func markFileLoaded() {
        fileLoaded = activeToken != nil
    }

    mutating func propagateRedirect(from entryID: Int64, firstInsertedID: Int64, count: Int) {
        guard let token = requestedTokens[entryID], firstInsertedID > 0, count > 0 else { return }
        for offset in 0..<count { requestedTokens[firstInsertedID + Int64(offset)] = token }
    }

    func callbackToken(requiresLoadedFile: Bool = false) -> PlayerLoadToken? {
        guard activeEntryID != nil else { return nil }
        guard !requiresLoadedFile || fileLoaded else { return nil }
        return activeToken
    }

    func token(forEntryID entryID: Int64) -> PlayerLoadToken? {
        requestedTokens[entryID]
    }

    static func accepts(callbackToken: PlayerLoadToken?, activeToken: PlayerLoadToken?) -> Bool {
        guard let callbackToken, let activeToken else { return false }
        return callbackToken == activeToken
    }

    /// AVPlayer callbacks must prove both halves of their provenance: the token belongs to the current
    /// logical request and the observer's captured item is still the item mounted by the player.
    static func acceptsAVCallback(callbackToken: PlayerLoadToken?, activeToken: PlayerLoadToken?,
                                  capturedItemIsCurrent: Bool) -> Bool {
        capturedItemIsCurrent && accepts(callbackToken: callbackToken, activeToken: activeToken)
    }

    static func canCommit(callbackToken: PlayerLoadToken?, activeToken: PlayerLoadToken?,
                          pendingToken: PlayerLoadToken?) -> Bool {
        accepts(callbackToken: callbackToken, activeToken: activeToken)
            && callbackToken == pendingToken
    }
}

/// Pure watchdog discrimination for the tvOS player's terminal (end-of-file) freeze. Kept outside the view so
/// its boundary cases are unit-testable without the full player, mirroring `TVAVStartWatchdogPolicy`.
enum TerminalPlaybackWatchdogPolicy {
    /// The stall watchdog must NOT be blinded by `buffering` when the player is frozen on the FINAL frame at
    /// end-of-file. At the EOF boundary mpv reports paused-for-cache=true, which the app maps to buffering, so
    /// the watchdog's normal `!buffering` stand-down would wait on it forever when the next source never
    /// resolves (diag-22: a dead TorBox hung the final frame ~15 min). A terminal freeze - the play head at
    /// pos ~= duration with the EOF event already delivered (`atEOF`) - is recoverable REGARDLESS of buffering
    /// and is driven into the bounded advance-or-exit fallback. A genuine mid-stream rebuffer (play head still
    /// short of the duration) is NOT this case: it returns false and stays owned by the normal buffering path,
    /// exactly as before. `buffering` is deliberately absent from the signature - the whole point is that the
    /// classification does not depend on it.
    static func eofFreezeIsRecoverable(atEOF: Bool, currentTime: Double, duration: Double,
                                       hasStartedPlaying: Bool, loadFailed: Bool,
                                       tolerance: Double = 1.5) -> Bool {
        guard atEOF, hasStartedPlaying, !loadFailed, duration > 0 else { return false }
        return currentTime >= duration - tolerance
    }
}

/// Small, pure identity decisions shared by the engine bridge, episode play paths, and native-debrid
/// file selection. Keeping these decisions together prevents one surface from treating a torrent as
/// hash-only while another treats `(infoHash,fileIdx)` as the actual media identity.
enum EpisodePlaybackIdentity {
    enum TerminalEventRoute: Equatable {
        case committed
        case pending
        case superseded
        case outgoingCommittedWhileResolving
        case stale
    }

    enum TerminalEventKind: Equatable {
        case error
        case eof
    }

    enum TerminalEventAction: Equatable {
        case handleCommitted
        case handlePending
        case markSupersededTerminal
        case persistOutgoingCompletionOnly
        case ignoreOutgoingError
        case ignoreStale
    }

    enum EngineBindingSource: Equatable {
        case original
        case resolvedDirectURL(String)
    }

    struct FileCandidate: Equatable {
        let offset: Int
        let name: String
        let size: Int64
        let isVideo: Bool
    }

    struct EpisodeNumbers: Equatable {
        let season: Int
        let episode: Int
    }

    /// A rotated address can point at a different episode even when the filename is unchanged.
    /// Short e is an episode number only with a season. Real timestamps remain deadlines.
    enum DeliveryQuery {
        case absent, invalid, pair(EpisodeNumbers, shortE: Bool)

        init(_ fields: [URLQueryItem]) {
            let seasons = fields.filter { ["s", "season"].contains($0.name.lowercased()) }
            guard !seasons.isEmpty else { self = .absent; return }
            let episodes = fields.filter {
                let key = $0.name.lowercased()
                return key == "episode" || (key == "e" && (Int64($0.value ?? "") ?? -1) <= 999_999)
            }
            guard !episodes.isEmpty else { self = .absent; return }
            guard seasons.count == 1, episodes.count == 1,
                  let season = Int(seasons[0].value ?? ""), (0...9999).contains(season),
                  let episode = Int(episodes[0].value ?? ""), (1...999_999).contains(episode) else {
                self = .invalid
                return
            }
            self = .pair(EpisodeNumbers(season: season, episode: episode), shortE: episodes[0].name.lowercased() == "e")
        }

        /// A submitted debrid link can expire before its local replay window ends.
        static func permitsPlaybackURL(_ url: URL, now: Date) -> Bool {
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  ["http", "https"].contains(parts.scheme?.lowercased() ?? ""), parts.host?.isEmpty == false,
                  parts.user == nil, parts.password == nil, parts.fragment == nil else { return false }
            let fields = parts.queryItems ?? []
            let coordinates = Self(fields)
            if case .invalid = coordinates { return false }
            // Object-store signatures give a lifetime relative to their own issue
            // time. Never measure it from the later time playback was recorded.
            for prefix in ["x-amz-", "x-goog-"] {
                let lifetimes = fields.filter { $0.name.lowercased() == prefix + "expires" }
                guard !lifetimes.isEmpty else { continue }
                let dates = fields.filter { $0.name.lowercased() == prefix + "date" }
                guard lifetimes.count == 1, dates.count == 1,
                      let lifetime = Int(lifetimes[0].value ?? ""), lifetime > 0,
                      let issued = dates[0].value, issued.utf8.count == 16 else { return false }
                let parser = DateFormatter()
                parser.locale = Locale(identifier: "en_US_POSIX")
                parser.timeZone = TimeZone(secondsFromGMT: 0)
                parser.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
                guard let start = parser.date(from: issued), parser.string(from: start) == issued,
                      start.addingTimeInterval(TimeInterval(lifetime)) > now else { return false }
            }
            for key in fields where ["expires", "expire", "expiry", "exp", "e"].contains(key.name.lowercased()) {
                guard let value = key.value, let raw = Int64(value), raw > 0 else { return false }
                if coordinates.isEpisodeField(key) { continue }
                guard TimeInterval(raw > 10_000_000_000 ? raw / 1000 : raw) > now.timeIntervalSince1970 else { return false }
            }
            return true
        }

        func isEpisodeField(_ item: URLQueryItem) -> Bool {
            guard case .pair(_, true) = self else { return false }
            return item.name.lowercased() == "e" && (Int64(item.value ?? "") ?? -1) <= 999_999
        }

        func matches(season: Int?, episode: Int?) -> Bool {
            switch self {
            case .absent: return true
            case .invalid: return false
            case .pair(let numbers, _): return numbers.season == season && numbers.episode == episode
            }
        }
    }

    static func provenEpisodeNumbers(season: Int?, episode: Int?) -> EpisodeNumbers? {
        guard let season, season >= 0, let episode, episode > 0 else { return nil }
        return EpisodeNumbers(season: season, episode: episode)
    }

    /// Conservative beta fence for title lifecycle and state semantics. Only canonical `series` metadata
    /// may use episode-scoped resume, watched, navigation, terminal, scrobble, and download behavior. Broad
    /// physical-media safety remains in `isEpisodicContext`. INS-260720-03 dissolves this fence after catalog
    /// identities are normalized end to end.
    static func usesSeriesLifecycle(type: String?) -> Bool {
        type?.caseInsensitiveCompare("series") == .orderedSame
    }

    /// A provider-array fallback may use movie heuristics only for a known movie. Episode retries need an
    /// independent semantic selector because the raw torrent fileIdx is not a provider-array position.
    static func providerArrayFallbackAllowed(requiresSemanticSelection: Bool,
                                             season: Int?, episode: Int?,
                                             sourceFilename: String? = nil) -> Bool {
        guard requiresSemanticSelection else { return true }
        if provenEpisodeNumbers(season: season, episode: episode) != nil { return true }
        guard let sourceFilename else { return false }
        return !sourceFilename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Identify episode-like playback from durable media identity, not only the metadata type. Collection
    /// and franchise pages can retain their non-series type while carrying S/E fields. The canonical id:S:E
    /// suffix is independent evidence when those fields are unavailable. A different video id alone is not
    /// enough because some movies use a distinct default video id and retain hash-only movie compatibility.
    static func isEpisodicContext(type: String?, season: Int?, episode: Int?,
                                  videoID: String) -> Bool {
        if type?.caseInsensitiveCompare("series") == .orderedSame { return true }
        if let season, season >= 0, let episode, episode > 0 { return true }
        let parts = videoID.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 3,
              let season = Int(parts[parts.count - 2]), season >= 0,
              let episode = Int(parts[parts.count - 1]), episode > 0 else { return false }
        return true
    }

    /// A saved title-level resume belongs to the requested episode only when their exact video ids match.
    /// Movies retain title-level resume compatibility, even when their default video id differs from the
    /// library id.
    static func savedResumeTargetsDifferentEpisode(usesSeriesLifecycle: Bool, savedVideoID: String?,
                                                    requestedVideoID: String) -> Bool {
        usesSeriesLifecycle && savedVideoID.map { $0 != requestedVideoID } == true
    }

    /// This legacy compatibility shape is intentionally conservative for series. A count and index alone
    /// cannot prove a title inventory is complete, so current Apple series routing does not use it for removal.
    static func canRewindWholeTitleAtTerminal(usesSeriesLifecycle: Bool,
                                              currentEpisodeIndex: Int?, episodeCount: Int) -> Bool {
        guard !usesSeriesLifecycle else { return false }
        _ = currentEpisodeIndex
        _ = episodeCount
        return true
    }

    /// Convert CoreVideo metadata into the Apple inventory contract without discarding raw ordering. The
    /// settled-backfill case rejects partial coordinates and duplicate identities; all metadata remains usable
    /// only for safe successor navigation because CoreMetaDetails has no completeness marker.
    static func appleCWSeriesInventory(from episodes: [CoreVideo],
                                       authority: AppleCWSeriesInventory.Authority) -> AppleCWSeriesInventory? {
        let identities = episodes.compactMap { video -> AppleCWSeriesEpisode? in
            guard let season = video.season, let episode = video.episode else { return nil }
            return AppleCWSeriesEpisode(id: video.id, season: season, episode: episode)
        }
        guard identities.count == episodes.count else { return nil }
        return AppleCWSeriesInventory(raw: identities, authority: authority)
    }

    /// Accept a later settled backfill when it is fuller than, or an exact identity match for, the launch list.
    /// The candidate remains raw while the inventory validates coordinates and derives navigation order. This seam may
    /// establish a successor for navigation, never destructive series finality.
    static func appleCWAuthoritativeBackfill(from episodes: [CoreVideo],
                                             replacing launchEpisodes: [CoreVideo]) -> [CoreVideo]? {
        guard episodes.count >= launchEpisodes.count,
              let candidate = appleCWSeriesInventory(from: episodes, authority: .authoritativeFullSeries) else {
            return nil
        }
        guard !launchEpisodes.isEmpty else { return episodes }
        guard let launch = appleCWSeriesInventory(from: launchEpisodes, authority: .launch) else { return nil }
        if episodes.count == launchEpisodes.count {
            guard candidate.ordered == launch.ordered else { return nil }
        } else {
            guard launch.ordered.allSatisfy({ launchEpisode in
                candidate.ordered.contains(launchEpisode)
            }) else { return nil }
        }
        return episodes
    }

    /// Decide terminal series behavior. A successor can advance from a normalized launch list; rewind can
    /// happen only after an explicit ordered full-series inventory is available.
    static func appleCWTerminalDecision(currentVideoID: String?, episodes: [CoreVideo],
                                        authority: AppleCWSeriesInventory.Authority,
                                        refresh: AppleCWSeriesRefreshResult) -> AppleCWSeriesTerminalDecision {
        guard let currentVideoID,
              let inventory = appleCWSeriesInventory(from: episodes, authority: authority) else {
            return refresh == .notAttempted ? .refresh : .keepState
        }
        return AppleCWSeriesTerminalPolicy.decide(currentID: currentVideoID,
                                                  inventory: inventory,
                                                  refresh: refresh)
    }

    /// Accept an async media result only while both its request generation and target identity remain
    /// current. Cancellation is advisory, so callers also run this check after every awaited provider call.
    static func asyncMediaResultIsCurrent(capturedGeneration: Int, currentGeneration: Int,
                                          capturedVideoID: String?, currentVideoID: String?) -> Bool {
        capturedGeneration == currentGeneration && capturedVideoID == currentVideoID
    }

    /// Route a terminal callback by exact physical-load identity. A newer target can be resolving while an
    /// older issued target is still the active file, so `switchingEpisode` or `pending.issued` alone cannot
    /// distinguish the published outgoing file from that superseded physical load.
    static func terminalEventRoute(callbackToken: PlayerLoadToken?, activeToken: PlayerLoadToken?,
                                   committedToken: PlayerLoadToken?,
                                   pendingToken: PlayerLoadToken?, pendingIssued: Bool,
                                   supersededToken: PlayerLoadToken? = nil,
                                   supersededIssued: Bool = false,
                                   switchingEpisode: Bool) -> TerminalEventRoute {
        guard PlayerLoadProvenanceState.accepts(
            callbackToken: callbackToken, activeToken: activeToken
        ), let callbackToken else { return .stale }
        if pendingIssued, callbackToken == pendingToken { return .pending }
        if supersededIssued, callbackToken == supersededToken { return .superseded }
        if switchingEpisode, !pendingIssued {
            return callbackToken == committedToken ? .outgoingCommittedWhileResolving : .stale
        }
        if committedToken == nil || callbackToken == committedToken { return .committed }
        return .stale
    }

    /// Shared option-C policy used by both player surfaces. An outgoing committed EOF may persist that exact
    /// completion but cannot advance or exit while the requested target is resolving. Its error is ignored.
    static func terminalEventAction(route: TerminalEventRoute,
                                    kind: TerminalEventKind) -> TerminalEventAction {
        switch route {
        case .committed:
            return .handleCommitted
        case .pending:
            return .handlePending
        case .superseded:
            return .markSupersededTerminal
        case .outgoingCommittedWhileResolving:
            return kind == .eof ? .persistOutgoingCompletionOnly : .ignoreOutgoingError
        case .stale:
            return .ignoreStale
        }
    }

    /// Whether a terminal EOF action leaves the session waiting on an EXTERNAL resolve with no advance or exit
    /// of its own, so the call site MUST cover it with a bounded terminal deadline. `.persistOutgoing-
    /// CompletionOnly` records the outgoing completion but, by contract, "cannot advance or exit while the
    /// requested target is resolving"; `.markSupersededTerminal` parks a superseded terminal the same way. In
    /// diag-22 both hung indefinitely when the requested next source never resolved (a dead TorBox left an
    /// episode frozen ~15 min on its final frame). The other actions each own their follow-through:
    /// `.handleCommitted` advances, `.handlePending` fails the load, and `.ignoreOutgoingError` /
    /// `.ignoreStale` belong to a stale or superseded physical load whose current session is a different, live
    /// one, so they need no deadline here. This is a pure classification only: the route logic above is
    /// unchanged and the bound is ENFORCED entirely at the TVPlayerView call site.
    static func terminalActionRequiresBoundedDeadline(_ action: TerminalEventAction) -> Bool {
        switch action {
        case .persistOutgoingCompletionOnly, .markSupersededTerminal:
            return true
        case .handleCommitted, .handlePending, .ignoreOutgoingError, .ignoreStale:
            return false
        }
    }

    /// A raw NZB URL is a descriptor, not playable media. Keep `CoreStream.playableURL` available for row
    /// eligibility, but episodic playback and download selection must require a resolved direct URL.
    static func resolvedEpisodeMediaURL(isUsenet: Bool, resolvedURL: URL?, fallbackURL: URL?) -> URL? {
        if isUsenet { return resolvedURL }
        return resolvedURL ?? fallbackURL
    }

    /// Torrent identity is the complete pair. A season pack can reuse one hash for every episode, so a
    /// hash-only match is never enough to recover the selected raw stream from engine state.
    static func torrentMatches(rawInfoHash: String?, rawFileIdx: Int?,
                               selectedInfoHash: String?, selectedFileIdx: Int?,
                               isEpisode: Bool = true) -> Bool {
        guard let rawInfoHash, let selectedInfoHash,
              rawInfoHash.caseInsensitiveCompare(selectedInfoHash) == .orderedSame else { return false }
        if !isEpisode, rawFileIdx == nil, selectedFileIdx == nil { return true }
        guard
              let rawFileIdx, rawFileIdx >= 0,
              let selectedFileIdx, selectedFileIdx >= 0 else { return false }
        return rawFileIdx == selectedFileIdx
    }

    /// A hash names a transfer, never the first media file. Either kind of playback needs a selector.
    static func playableTorrentFileIndex(fileIdx: Int?, isEpisode: Bool) -> Int? {
        guard let fileIdx, fileIdx >= 0 else { return nil }
        return fileIdx
    }

    /// A legacy movie URL can end in /0 even when no file was selected. Only replay an explicit
    /// peer selector or the provider's separately confirmed direct link.
    static func needsMovieFileSelection(torrent: Bool?, fileIdx: Int?, isEpisode: Bool, refreshed: Bool) -> Bool {
        !isEpisode && torrent == true && !refreshed &&
            playableTorrentFileIndex(fileIdx: fileIdx, isEpisode: false) == nil
    }

    /// Own-provider resolution is distinct from a P2P URL. Movies need an own configured resolver;
    /// episodes additionally need a positive semantic target. Neither case fabricates a URL or file index.
    static func mayResolveTorrentWithoutURL(isEpisode: Bool, isRawTorrent: Bool, hasPlayableURL: Bool,
                                           hasOwnResolver: Bool, hasSemanticEpisode: Bool) -> Bool {
        isRawTorrent && !hasPlayableURL && hasOwnResolver && (!isEpisode || hasSemanticEpisode)
    }

    /// The native server's unpublished port-zero placeholder is not usable media. This predicate does not
    /// alter CoreStream.playableURL or P2P startup/ranking; explicit own-resolver choices use it locally.
    static func usableTorrentFallbackURL(_ url: URL?) -> URL? {
        guard let url, url.port != 0 else { return nil }
        return url
    }

    /// A hash-only episode can be selected for native resolution without inventing a torrent file index.
    /// This admits an attempt only: the owner-scoped resolver still proves the semantic episode file and URL.
    static func mayResolveEpisodeTorrentWithoutURL(isEpisode: Bool, isRawTorrent: Bool,
                                                  hasPlayableURL: Bool, hasOwnEpisodeResolver: Bool) -> Bool {
        isEpisode && mayResolveTorrentWithoutURL(isEpisode: true, isRawTorrent: isRawTorrent,
            hasPlayableURL: hasPlayableURL, hasOwnResolver: hasOwnEpisodeResolver,
            hasSemanticEpisode: hasOwnEpisodeResolver)
    }

    /// Unconfirmed hashes may spend a bounded own-provider resolve only for an explicit user choice when
    /// the eligible torrent source has no usable embedded fallback. Ordinary fast picks keep their cache gate.
    static func mayResolveUncachedTorrentPick(isExplicitChoice: Bool, resolverOnlyEligible: Bool) -> Bool {
        isExplicitChoice && resolverOnlyEligible
    }

    /// Keep automatic fallback candidate order unchanged. Only an explicit user choice may retain a
    /// resolver-only labeled episode source instead of the next candidate with an already safe media URL.
    static func episodePlaybackFallback(_ labeledBest: CoreStream, candidates: [CoreStream],
                                        hasOwnEpisodeResolver: Bool, isExplicitChoice: Bool) -> CoreStream? {
        func eligible(_ stream: CoreStream) -> Bool {
            guard !stream.isUsenet else { return false }
            let hasURL = stream.playableURL(isEpisode: true) != nil
            if hasURL { return true }
            return mayResolveUncachedTorrentPick(isExplicitChoice: isExplicitChoice,
                resolverOnlyEligible: mayResolveEpisodeTorrentWithoutURL(
                    isEpisode: true, isRawTorrent: stream.isTorrent, hasPlayableURL: hasURL,
                    hasOwnEpisodeResolver: hasOwnEpisodeResolver))
        }
        return eligible(labeledBest) ? labeledBest : candidates.first(where: eligible)
    }

    /// Pick the stream shape for an explicit episode engine load. Direct streams remain unchanged even when
    /// they also carry provenance fields. A raw hash-only torrent can bind only through the concrete direct
    /// URL that native debrid actually resolved; no provider-local file offset is treated as a torrent index.
    static func engineBindingSource(isRawTorrent: Bool, fileIdx: Int?, resolvedURL: String?)
        -> EngineBindingSource? {
        if let resolvedURL, !resolvedURL.isEmpty { return .resolvedDirectURL(resolvedURL) }
        guard isRawTorrent else { return .original }
        return playableTorrentFileIndex(fileIdx: fileIdx, isEpisode: true).map { _ in .original }
    }

    /// A caller records an engine request identity only after CoreBridge confirms that it dispatched a valid
    /// binding. Failed bindings return nil, keeping every progress/watched gate closed.
    static func boundVideoID(requestedVideoID: String, bindingSucceeded: Bool) -> String? {
        bindingSucceeded ? requestedVideoID : nil
    }

    /// Engine progress/watched writes are safe only when the Player's successfully bound request names the
    /// same video as the media identity currently published by the native player.
    static func engineWritesAllowed(boundVideoID: String?, displayedVideoID: String?) -> Bool {
        guard let boundVideoID, let displayedVideoID else { return false }
        return boundVideoID == displayedVideoID
    }

    /// A different episode must issue different media. Treating the outgoing URL as a successful advance
    /// would publish and scrobble the target while the previous episode keeps rendering.
    static func canIssueEpisodeSwitch(currentVideoID: String?, targetVideoID: String,
                                      currentURL: URL?, targetURL: URL) -> Bool {
        guard currentVideoID != targetVideoID else { return false }
        return currentURL != targetURL
    }

    /// Choose a file from a provider-returned array. A raw torrent's `fileIdx` is deliberately absent here:
    /// provider order and ids are independent from torrent-metainfo order. Semantic identity wins, followed
    /// by an exact normalized source path/name when available, then a sole effective file; ambiguity closes.
    static func pickFileOffset(_ files: [FileCandidate], season: Int?, episode: Int?,
                               sourceFilename: String? = nil) -> Int? {
        guard (sourceFilename?.utf8.count ?? 0) <= 4096 else { return nil }
        let semanticFilename = sourceFilename?.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = semanticFilename.flatMap { $0.isEmpty ? nil : normalizedFileIdentity($0) }
        let videos = files.filter(\.isVideo)
        let pool = videos.isEmpty ? files : videos
        if let numbers = provenEpisodeNumbers(season: season, episode: episode) {
            let scored = pool.map { candidate in
                (candidate, episodeMatchScore(
                    filename: candidate.name, season: numbers.season, episode: numbers.episode
                ))
            }
            let matches = scored.filter { $0.1 > 0 }
            if matches.count == 1 {
                let match = matches[0].0
                if let source, source.path != source.name {
                    let candidate = normalizedFileIdentity(match.name)
                    guard candidate.path == source.path || candidate.path == source.name else { return nil }
                }
                return match.offset
            }
        }
        if let source {
            let exactPath = pool.filter { normalizedFileIdentity($0.name).path == source.path }
            if exactPath.count == 1 { return exactPath[0].offset }
            let exactName = pool.filter { normalizedFileIdentity($0.name).name == source.name }
            if exactName.count == 1 {
                let candidate = normalizedFileIdentity(exactName[0].name)
                guard source.path == source.name || candidate.path == candidate.name else { return nil }
                return exactName[0].offset
            }
            if source.path != source.name { return nil }
        }
        let attemptedSemanticSelection = season != nil || episode != nil || source != nil
        if !attemptedSemanticSelection {
            return pool.max(by: { $0.size < $1.size })?.offset
        }
        return pool.count == 1 ? pool[0].offset : nil
    }

    private static func normalizedFileIdentity(_ raw: String) -> (path: String, name: String) {
        let decoded = raw.removingPercentEncoding ?? raw
        let slashPath = decoded.replacingOccurrences(of: "\\", with: "/")
        let parts = slashPath.split(separator: "/").map(String.init).filter { $0 != "." }
        let path = parts.joined(separator: "/").lowercased()
        return (path, parts.last?.lowercased() ?? "")
    }

    private static func episodeMatchScore(filename: String, season: Int, episode: Int) -> Int {
        let lower = normalizedFileIdentity(filename).name
        let sxe = "(?<![0-9])s0*\(season)e0*\(episode)(?![0-9])"
        if lower.range(of: sxe, options: .regularExpression) != nil { return 3 }
        let oneX = "(?<![0-9])\(season)x0*\(episode)(?![0-9])"
        if lower.range(of: oneX, options: .regularExpression) != nil { return 2 }
        let words = "(?<![0-9])season[ ._-]+0*\(season)[ ._-]+episode[ ._-]+0*\(episode)(?![0-9])"
        if lower.range(of: words, options: .regularExpression) != nil { return 1 }
        return 0
    }
}

/// A playable stream. `StreamSource` is `#[serde(untagged)]` + flattened, so the source fields
/// (url / ytId / infoHash / externalUrl) sit at the top level, decode them all optionally.
struct CoreStream: Decodable, Identifiable, Equatable, Sendable {
    let url: String?
    let ytId: String?
    let infoHash: String?
    private(set) var fileIdx: Int?
    let sources: [String]?
    let externalUrl: String?
    private(set) var name: String?
    private(set) var description: String?
    private(set) var behaviorHints: CoreStreamBehaviorHints?
    private(set) var indicatesLive = false
    private(set) var declaredType: String?
    /// Native Stremio USENET source fields (part of the stream spec, alongside url / ytId / infoHash):
    /// `nzbUrl` is an http(s) link to an `.nzb`, and `fileMustInclude` is an optional regex that picks the
    /// video inside the (potentially multi-file) usenet download. A stream with a non-nil `nzbUrl` is a
    /// USENET stream; it resolves through the user's own usenet-capable debrid account (TorBox), never a
    /// torrent swarm. All optional so a stream without them (every torrent/direct/YouTube source) still
    /// decodes byte-identically to before.
    let nzbUrl: String?
    /// Add-ons may provide several NZB mirrors and their own NNTP server hints.  Keep these raw fields so
    /// a stream can round-trip through CoreBridge; the computed accessors below validate before use.
    let nzbUrls: [String]?
    let servers: [String]?
    let fileMustInclude: String?

    /// Display evidence only. No locator or pattern survives decoding or grants playback.
    struct Archive: Equatable, Sendable {
        let ordinal: Int
        let name: String
        let description: String
        let member: Int?
        let lengths: [Int64?]
    }
    private(set) var archive: Archive? = nil

    /// Menu choices only. Never add these files to the player's network inputs when opening a stream.
    struct StreamSubtitle: Equatable, Sendable {
        let id: String
        let url: String
        let lang: String
        let label: String?
        let forced: Bool

        private enum Key: String, CodingKey {
            case id, url, lang, label, name, subtitleFileName, forced, headers, requestHeaders, proxyHeaders
        }

        private static func directURL(_ raw: String) -> URL? {
            guard raw.utf8.count <= 4096, !raw.contains("\\"), !raw.contains(where: \.isWhitespace),
                  let url = URL(string: raw), url.scheme?.lowercased() == "https",
                  url.user == nil, url.password == nil, url.port == nil,
                  url.query == nil, url.fragment == nil,
                  let host = url.host?.lowercased(), host.contains("."), host.last?.isLetter == true,
                  ![".local", ".localhost", ".internal", ".lan", ".home.arpa"].contains(where: host.hasSuffix)
            else { return nil }
            return url
        }

        static func read(from decoder: Decoder, stream: String) -> [Self] {
            guard let media = directURL(stream),
                  ["mp4", "m4v", "mov", "mkv", "webm"].contains(media.pathExtension.lowercased()),
                  var rows = try? decoder.unkeyedContainer() else { return [] }
            var ids = Set<String>(), urls = Set<String>(), result = [Self]()
            while !rows.isAtEnd && rows.currentIndex < 512 && result.count < 48 {
                guard let next = try? rows.superDecoder() else { break }
                guard let row = try? next.container(keyedBy: Key.self),
                      !row.contains(.headers), !row.contains(.requestHeaders), !row.contains(.proxyHeaders),
                      let raw = try? row.decode(String.self, forKey: .url),
                      let url = directURL(raw), url.host?.lowercased() == media.host?.lowercased(),
                      url.path != media.path, !url.lastPathComponent.isEmpty,
                      let lang = try? row.decode(String.self, forKey: .lang), lang.utf8.count <= 35,
                      lang.range(of: #"^[a-zA-Z]{2,3}([-_][a-zA-Z0-9]{2,8}){0,3}$"#, options: .regularExpression) != nil
                else { continue }
                let id = (try? row.decode(String.self, forKey: .id)) ?? raw
                guard !id.isEmpty, id.utf8.count <= 4096, !ids.contains(id), !urls.contains(raw) else { continue }
                let label = [Key.label, .name, .subtitleFileName].lazy.compactMap {
                    try? row.decode(String.self, forKey: $0)
                }.first {
                    $0.utf8.count <= 128 && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                        $0.rangeOfCharacter(from: .controlCharacters) == nil &&
                        $0.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\?@=")) == nil
                }
                ids.insert(id); urls.insert(raw)
                result.append(Self(id: id, url: raw, lang: lang, label: label,
                                   forced: (try? row.decode(Bool.self, forKey: .forced)) == true))
            }
            return result
        }
    }
    var streamSubtitles: [StreamSubtitle] = []

    /// Preserve only the refusal, never unknown license or authorization values.
    private(set) var blocksOfflineCopy = false
    private(set) var hasNonProxyPlaybackRestrictions = false
    private(set) var hasEmptyProxyHeaders = false

    /// VortX provenance marker: the server UUID string on a synthetic MEDIA-SERVER stream (Plex/Jellyfin/Emby),
    /// nil on every engine-decoded stream. This is the STRUCTURAL, text-independent classification hook the
    /// ranker keys on (a media-server stream ranks in its own tier, is exempt from the instant-only filter, and
    /// gets the honest direct-play error). Optional, so the synthesized `Decodable` uses `decodeIfPresent` and
    /// engine JSON WITHOUT the key decodes byte-identically; set only by `MediaServerSource`'s synthetic mapping.
    let vortxProvider: String?
    /// Native-only playback handoff from MediaServerSource. This is deliberately
    /// absent from CodingKeys, stream identity, and any source a remote add-on can set.
    var mediaServerPlaybackURL: URL?
    var mediaServerSelectionID: UUID?
    var mediaServerLinkedFile: Bool?
    var mediaServerEditionDigest: String?
    var mediaServerGrantRevision: UUID?
    var mediaServerResumeID: UUID?
    /// Direct search observations are never decoded from a remote add-on or exported to playback.
    var waitingObservedAt: Date?
    var waitingSeeders: Int?
    var waitingAgeSeconds: Int?
    /// Only the local script source can issue this. Never decode it from a stream or persist it.
    var communityPlaybackGrant: UUID?
    /// Process-local proof of the exact installed source. Add-on JSON cannot set this.
    var installedServiceID: UUID?
    /// Issued only for a native Newznab search result. Deliberately absent from CodingKeys.
    struct IndexerEvidence: Equatable, Sendable, Decodable {
        let scope: Data
        let provider: Data
        let link: Data
        var bytes: Int64?
    }
    var indexerEvidence: IndexerEvidence?

    /// Community JavaScript results must use the guarded routing contract before any direct URL reaches a
    /// player, download, subtitle, or warm path. Other stream classes preserve their established routing.
    var isCommunityJavaScriptProvider: Bool { vortxProvider?.hasPrefix("jsplugin:") == true }

    var id: String {
        if let archive { return "archive:\(archive.ordinal):\(archive.name)" }
        if mediaServerSelectionID != nil, let url { return url }
        return UsenetStreamValidation.streamIdentity(url: url, externalURL: externalUrl, infoHash: infoHash, singular: nzbUrl, plural: nzbUrls) + "#" + (name ?? "") + (description ?? "")
    }
    var isTorrent: Bool { UsenetStreamValidation.isTorrent(url: url, infoHash: infoHash, singular: nzbUrl, plural: nzbUrls) }

    /// A USENET stream: no direct `url` yet, but an `.nzb` link to resolve through a usenet-capable debrid
    /// account. Like a raw torrent, it needs resolution before it is playable, the usenet analogue of
    /// `isTorrent`. Kept mutually exclusive from `isTorrent` (which now also checks `nzbUrl == nil`) so a
    /// stream is classified as exactly one of torrent / usenet / direct.
    var isUsenet: Bool { UsenetStreamValidation.isUsenet(url: url, singular: nzbUrl, plural: nzbUrls) }

    /// Public HTTP(S) NZB descriptors only.  Reject malformed/non-web values before they can reach the
    /// local resolver; preserve order and de-duplicate so an add-on's preferred mirror remains first.
    var usenetURLs: [String] {
        UsenetStreamValidation.nzbURLs(singular: nzbUrl, plural: nzbUrls)
    }

    /// NNTP endpoints from an add-on are kept only when they are syntactically safe NNTP(S) URLs.  They
    /// can carry provider credentials, therefore they are never logged or persisted outside engine state.
    var usenetServers: [String] {
        UsenetStreamValidation.nntpServers(servers)
    }

    /// A bare YouTube source (`ytId`, no direct `url`): a trailer/clip from a trailer add-on like
    /// Streailer, not a full feature stream. Playable (via the `/yt` route in `playableURL`) so the
    /// user can tap it, but excluded from quality RANKING and the one-press auto-pick; otherwise an
    /// unscored "🎬 Trailer" row could become `StreamRanking.best` and play the trailer in place of
    /// the movie (and a trailer must never be recorded as Continue Watching).
    var isYouTubeTrailer: Bool { url == nil && infoHash == nil && (ytId.map { !$0.isEmpty } ?? false) }

    /// Direct/debrid URLs play as-is; community-provider direct URLs are converted to an opaque loopback
    /// route before any Apple consumer can hand them to a player or URLSession; torrents go through the
    /// embedded streaming server.
    ///
    /// A `ytId`-only stream is a YouTube source (e.g. a trailer add-on like Streailer returns
    /// `{ "ytId": "…" }` streams, no `url`/`infoHash`): play it through the remote resolver's
    /// `/yt/{id}` route, the same path the Trailer button uses (`TrailerRequest`). The remote
    /// resolver needs no embedded server, so this is playable on every scheme including Lite.
    /// Without this, every Streailer stream rendered as an inert lock-icon row.
    var playableURL: URL? { playableURL(isEpisode: false) }

    /// A candidate for an explicit movie lookup, never an episode fallback or a playback URL.
    var needsMovieFile: Bool {
        guard isTorrent, fileIdx == nil, !PlaybackSettings.torrentsDisabled, !isCommunityJavaScriptProvider,
              ytId?.isEmpty != false, externalUrl?.isEmpty != false,
              let hash = infoHash, hash.utf8.count == 40 else { return false }
        return hash.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    /// Keep the old candidate set for ranking only. A playable URL still requires a proven index.
    var isPlaybackCandidate: Bool { playableURL != nil || needsMovieFile }

    /// Removing an invented URL must not change when an explicit tap can create a provider transfer.
    var hasMoviePeerRoute: Bool {
        needsMovieFile && URL(string: StremioServer.base).map { $0.port != 0 } == true
    }

    func selectingMovieFile(_ index: Int, filename: String, length: Int64, alternative: Bool) -> Self? {
        guard needsMovieFile, index >= 0, !filename.isEmpty, length > 0 else { return nil }
        var selected = self
        selected.fileIdx = index
        if alternative {
            selected.name = filename
            selected.description = nil
        }
        selected.behaviorHints = CoreStreamBehaviorHints(notWebReady: behaviorHints?.notWebReady,
            bingeGroup: behaviorHints?.bingeGroup, filename: filename, proxyHeaders: behaviorHints?.proxyHeaders,
            videoHash: nil, videoSize: length)
        return selected
    }

    /// Episode-aware playable URL. Direct, usenet, and YouTube sources keep their existing behavior. Raw
    /// episode torrents require an explicit file selector so a season-pack hash can never default to file 0.
    func playableURL(isEpisode: Bool) -> URL? {
        guard archive == nil else { return nil }
        if let mediaServerPlaybackURL { return mediaServerPlaybackURL }
        if let url, let parsed = URL(string: url) {
            guard parsed.scheme?.lowercased() != "vortx-media" else { return nil }
            guard isCommunityJavaScriptProvider else { return parsed }
            return CommunityStreamGateway.shared.localURLIfReady(for: self, upstream: parsed)
        }
        // USENET: playable when a usenet source can be resolved, i.e. the user has a TorBox key OR (on a
        // full target) their own usenet provider configured (`DebridPlaybackAvailability.canResolveUsenet`).
        // The play path (`DebridCoordinator.resolvedPlaybackRef`) turns the nzb into a playable URL BEFORE
        // the player sees any URL - a TorBox direct https link, or a loopback stream from the embedded NNTP
        // engine for the built-in provider path; the nzb link here only makes the row tappable / identifies
        // it. Without this, every usenet row rendered as a dead disabled label (every row gate keys on this
        // property). Neither configured -> nil, the pre-usenet behavior. Deliberately NOT behind the torrents
        // gate: the TorBox path resolves to a remote link (Lite plays it); the built-in path is full-target
        // only and gated inside `canResolveUsenet`.
        if isUsenet {
            guard DebridPlaybackAvailability.shared.canResolveUsenet(
                    savedProviderConfigured: UsenetProviderStore.isConfigured,
                    addonServersAvailable: !usenetServers.isEmpty),
                  let nzb = usenetURLs.first, let parsed = URL(string: nzb) else { return nil }
            return parsed
        }
        if let ytId, !ytId.isEmpty {
            return URL(string: "\(StremioServer.trailerResolverBase)/yt/\(ytId)")
        }
        guard !PlaybackSettings.torrentsDisabled else { return nil }
        guard let hash = infoHash?.lowercased() else { return nil }
        guard let selectedFileIndex = EpisodePlaybackIdentity.playableTorrentFileIndex(
            fileIdx: fileIdx, isEpisode: isEpisode
        ) else { return nil }
        return URL(string: "\(StremioServer.base)/\(hash)/\(selectedFileIndex)")
    }

    /// The bare YouTube id of an `isYouTubeTrailer` source-list stream (a trailer add-on's `{ "ytId": "…" }`
    /// row), or nil for any other stream. Lets the trailer-tap paths resolve such a row the SAME reliable
    /// way as the built-in Trailer chip (device-direct InnerTube first, worker `/yt` fallback) instead of
    /// only the plain worker URL in `playableURL`.
    var youTubeTrailerID: String? {
        guard isYouTubeTrailer, let ytId, !ytId.isEmpty else { return nil }
        return ytId
    }

    /// Language-aware worker fallback URL for an `isYouTubeTrailer` stream: `trailer.vortx.tv/yt/{id}` with a
    /// `?lang=` hint so the worker's own fallback chain (user-lang -> en -> original) returns the user's dub
    /// (e.g. Italian). This differs from `playableURL`, which appends no language. Used only after the
    /// device-direct resolver misses; nil for any non-trailer stream. Mirrors `TrailerRequest`'s worker shape.
    func youTubeTrailerWorkerURL(languageCode: String?) -> URL? {
        guard let yt = youTubeTrailerID else { return nil }
        var c = URLComponents(string: "\(StremioServer.trailerResolverBase)/yt/\(yt)")
        if let lang = languageCode, !lang.isEmpty { c?.queryItems = [URLQueryItem(name: "lang", value: lang)] }
        return c?.url
    }

    /// HTTP request headers the add-on declares this stream NEEDS (behaviorHints.proxyHeaders):
    /// some add-ons front CDNs that reject requests without a specific Referer or browser
    /// User-Agent. Official clients apply these; the player must too or the stream 403s.
    var requestHeaders: [String: String]? {
        guard let headers = behaviorHints?.proxyHeaders?.request, !headers.isEmpty else { return nil }
        return headers
    }
}

extension CoreStream {
    private enum CodingKeys: String, CodingKey {
        case url, ytId, infoHash, fileIdx, sources, externalUrl, name, description, title, behaviorHints
        case type, live, isLive, is_live, scheduled, isScheduled, is_scheduled, hasScheduledVideos, has_scheduled_videos
        case nzbUrl, nzbUrls, servers, fileMustInclude, vortxProvider, vortx
        case rarUrls, zipUrls, sevenZipUrls = "7zipUrls", tgzUrls, tarUrls
        case subtitles, headers, requestHeaders, proxyHeaders, drm, drmInfo, license, licenseUrl
        case licenseURL, drmLicenseUrl, keySystem, protectedContent, encrypted, requiresAuth, auth, token
        case authorization, cookie, cookies, authorizationHeader = "Authorization", cookieHeader = "Cookie"
    }

    private static let archiveKeys: [(CodingKeys, String)] = [
        (.rarUrls, "RAR"), (.zipUrls, "ZIP"), (.sevenZipUrls, "7z"), (.tgzUrls, "TGZ"), (.tarUrls, "TAR")
    ]

    /// Home previews read only these two fields. Unrelated release metadata may be malformed.
    struct Trailer: Decodable, Sendable {
        let ytId: String?
        let url: String?

        init(from decoder: Decoder) throws {
            let row = try decoder.container(keyedBy: CodingKeys.self)
            let blocked = archiveKeys.contains { row.contains($0.0) }
            ytId = blocked ? nil : try? row.decode(String.self, forKey: .ytId)
            url = blocked ? nil : try? row.decode(String.self, forKey: .url)
        }
    }

    static func declaresArchive<Value>(_ raw: [String: Value]) -> Bool {
        archiveKeys.contains { raw[$0.0.rawValue] != nil }
    }

    private static func volumeLengths(_ row: KeyedDecodingContainer<CodingKeys>, key: CodingKeys) throws -> [Int64?]? {
        var parts = try row.nestedUnkeyedContainer(forKey: key)
        guard !parts.isAtEnd else { return nil }
        var budget = 65536, total: Int64 = 0
        var seen = Set<Data>(), lengths = [Int64?]()
        while !parts.isAtEnd {
            guard lengths.count < 128 else { return nil }
            var part = try parts.nestedUnkeyedContainer()
            let handle = try part.decode(String.self)
            guard !handle.isEmpty, handle.utf8.count <= min(8192, budget),
                  handle == handle.trimmingCharacters(in: .whitespacesAndNewlines),
                  handle.rangeOfCharacter(from: .controlCharacters) == nil,
                  seen.insert(Data(handle.utf8)).inserted else { return nil }
            budget -= handle.utf8.count
            let length = part.isAtEnd ? nil : try part.decodeIfPresent(Int64.self)
            guard part.isAtEnd else { return nil }
            if let length {
                guard length > 0, total <= Int64.max - length else { return nil }
                total += length
            }
            lengths.append(length)
        }
        return lengths
    }

    private static func archiveNotice(_ row: KeyedDecodingContainer<CodingKeys>, ordinal: Int) -> Archive? {
        // Key presence, including null or malformed values, takes priority over all other routes.
        let kinds = archiveKeys.filter { row.contains($0.0) }
        guard let (key, format) = kinds.first else { return nil }
        func present(_ key: CodingKeys) -> Bool { row.contains(key) && (try? row.decodeNil(forKey: key)) != true }
        let lengths = try? volumeLengths(row, key: key)
        let member = (try? row.decode(UInt16.self, forKey: .fileIdx)).map(Int.init)
        let hints = try? row.nestedContainer(keyedBy: CodingKeys.self, forKey: .behaviorHints)
        let provider = try? hints?.nestedContainer(keyedBy: CodingKeys.self, forKey: .vortx)
        let conflictingIndex = provider?.contains(.fileIdx) == true && (try? provider?.decodeNil(forKey: .fileIdx)) != true &&
            (member == nil || (try? provider?.decode(Int.self, forKey: .fileIdx)) != member)
        let routes: [CodingKeys] = [.url, .ytId, .infoHash, .externalUrl, .nzbUrl, .nzbUrls]
        let reason: String
        if kinds.count > 1 || routes.contains(where: present) || conflictingIndex {
            reason = "The source gives conflicting archive details."
        } else if lengths == nil {
            reason = "The archive parts are missing or invalid."
        } else if (present(.fileIdx) && member == nil) || (present(.fileMustInclude) &&
            (try? row.nestedUnkeyedContainer(forKey: .fileMustInclude).isAtEnd) != true) {
            reason = "The requested archive filter or file number is unsupported."
        } else {
            reason = key == .rarUrls || key == .sevenZipUrls
                ? "This player cannot open archive members." : "This archive format is unsupported."
        }
        return Archive(ordinal: ordinal, name: "\(format) archive", description: "Unavailable · \(reason)",
                       member: member, lengths: lengths ?? [])
    }

    /// Many add-ons (Debridio, Torrentio-style debrid add-ons) still put the file name, size and seeders
    /// in the older `title` field instead of `description`. Stremio reads them as one field. The native
    /// engine passes both through unchanged, so `description` falls back to `title`; without it the
    /// source list showed only the add-on's short name, like "Debridio 1080p".
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let flags = try? container.nestedContainer(keyedBy: CodingKeys.self, forKey: .behaviorHints)
        declaredType = try? container.decode(String.self, forKey: .type)
        indicatesLive = [CodingKeys.live, .isLive, .is_live, .scheduled, .isScheduled, .is_scheduled, .hasScheduledVideos, .has_scheduled_videos]
            .contains { (try? container.decode(Bool.self, forKey: $0)) == true || (try? flags?.decode(Bool.self, forKey: $0)) == true }
        if let notice = Self.archiveNotice(container, ordinal: decoder.codingPath.last?.intValue ?? 0) {
            archive = notice
            name = notice.name
            description = notice.description
            url = nil
            ytId = nil
            infoHash = nil
            fileIdx = nil
            sources = nil
            externalUrl = nil
            behaviorHints = nil
            nzbUrl = nil
            nzbUrls = nil
            servers = nil
            fileMustInclude = nil
            vortxProvider = nil
            return
        }
        url = try container.decodeIfPresent(String.self, forKey: .url)
        ytId = try container.decodeIfPresent(String.self, forKey: .ytId)
        infoHash = try container.decodeIfPresent(String.self, forKey: .infoHash)
        fileIdx = try container.decodeIfPresent(Int.self, forKey: .fileIdx)
        sources = try container.decodeIfPresent([String].self, forKey: .sources)
        externalUrl = try container.decodeIfPresent(String.self, forKey: .externalUrl)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        let detail = try container.decodeIfPresent(String.self, forKey: .description)
        let legacyDetail = try? container.decodeIfPresent(String.self, forKey: .title)
        description = detail.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? legacyDetail ?? detail
        behaviorHints = try container.decodeIfPresent(CoreStreamBehaviorHints.self, forKey: .behaviorHints)
        nzbUrl = try container.decodeIfPresent(String.self, forKey: .nzbUrl)
        nzbUrls = try container.decodeIfPresent([String].self, forKey: .nzbUrls)
        servers = try container.decodeIfPresent([String].self, forKey: .servers)
        fileMustInclude = try container.decodeIfPresent(String.self, forKey: .fileMustInclude)
        vortxProvider = try container.decodeIfPresent(String.self, forKey: .vortxProvider)
        let hints = try? container.nestedContainer(keyedBy: CodingKeys.self, forKey: .behaviorHints)
        let provider = try? hints?.nestedContainer(keyedBy: CodingKeys.self, forKey: .vortx)
        let restricted: [CodingKeys] = [.headers, .requestHeaders, .proxyHeaders, .drm, .drmInfo, .license,
            .licenseUrl, .licenseURL, .drmLicenseUrl, .keySystem, .protectedContent, .encrypted, .requiresAuth,
            .auth, .token, .authorization, .cookie, .cookies, .authorizationHeader, .cookieHeader]
        hasNonProxyPlaybackRestrictions = restricted.contains {
            container.contains($0) || ($0 != .proxyHeaders && hints?.contains($0) == true) || provider?.contains($0) == true
        }
        blocksOfflineCopy = hasNonProxyPlaybackRestrictions || hints?.contains(.proxyHeaders) == true
        // The regular decoder ignores unknown keys. Only an actually empty
        // object may count as no instructions for an episode continuation.
        if let hints, hints.contains(.proxyHeaders) {
            hasEmptyProxyHeaders = (try? hints.decode([String: Bool].self, forKey: .proxyHeaders))?.isEmpty == true
        }
        if container.contains(.subtitles), let url, ytId == nil, externalUrl == nil, vortxProvider == nil,
           infoHash == nil, nzbUrl == nil, nzbUrls == nil, servers == nil,
           let rows = try? container.superDecoder(forKey: .subtitles) {
            let hints = try? container.nestedContainer(keyedBy: CodingKeys.self, forKey: .behaviorHints)
            let unsupported: [CodingKeys] = [.headers, .requestHeaders, .proxyHeaders, .drm, .drmInfo, .license, .licenseUrl]
            if !unsupported.contains(where: { container.contains($0) || hints?.contains($0) == true }) {
                streamSubtitles = StreamSubtitle.read(from: rows, stream: url)
            }
        }
    }
}

struct CoreStreamBehaviorHints: Decodable, Equatable, Sendable {
    let notWebReady: Bool?
    let bingeGroup: String?
    let filename: String?
    let proxyHeaders: CoreProxyHeaders?
    let videoHash: String?
    let videoSize: Int64?

    enum CodingKeys: String, CodingKey {
        case notWebReady, bingeGroup, filename, proxyHeaders, videoHash, videoSize
    }

    init(notWebReady: Bool? = nil, bingeGroup: String? = nil, filename: String? = nil,
         proxyHeaders: CoreProxyHeaders? = nil, videoHash: String? = nil, videoSize: Int64? = nil) {
        self.notWebReady = notWebReady
        self.bingeGroup = bingeGroup
        self.filename = filename
        self.proxyHeaders = proxyHeaders
        self.videoHash = videoHash
        self.videoSize = videoSize
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        notWebReady = try values.decodeIfPresent(Bool.self, forKey: .notWebReady)
        bingeGroup = try values.decodeIfPresent(String.self, forKey: .bingeGroup)
        filename = try values.decodeIfPresent(String.self, forKey: .filename)
        proxyHeaders = try values.decodeIfPresent(CoreProxyHeaders.self, forKey: .proxyHeaders)
        videoHash = try? values.decode(String.self, forKey: .videoHash)
        // Some add-ons serialize byte counts as strings. A bad optional hint must not hide the stream.
        videoSize = (try? values.decode(Int64.self, forKey: .videoSize))
            ?? (try? values.decode(String.self, forKey: .videoSize)).flatMap(Int64.init)
    }

}

/// `behaviorHints.proxyHeaders`: per-stream HTTP headers, `request` applied on the way out.
struct CoreProxyHeaders: Decodable, Equatable, Sendable {
    let request: [String: String]?
}

/// Streams grouped by source addon, for the per-addon filter + source labels.
struct CoreStreamSourceGroup: Identifiable, Equatable, Sendable {
    let id: String
    let addon: String
    let streams: [CoreStream]

    func appendingDistinct(_ incoming: [CoreStream]) -> Self {
        // Preserve duplicates already in the first response. This index narrows the candidates.
        // Full equality preserves different grants and hints even on a collision.
        func bucket(_ row: CoreStream) -> Int {
            var hasher = Hasher()
            hasher.combine(row.url)
            hasher.combine(row.infoHash)
            hasher.combine(row.fileIdx)
            hasher.combine(row.nzbUrl)
            hasher.combine(row.name)
            hasher.combine(row.description)
            hasher.combine(row.behaviorHints?.proxyHeaders?.request)
            return hasher.finalize()
        }
        var merged = streams
        var indices = Dictionary(grouping: streams.indices) { bucket(streams[$0]) }
        for row in incoming {
            let key = bucket(row)
            if indices[key]?.contains(where: { merged[$0] == row }) == true { continue }
            indices[key, default: []].append(merged.count)
            merged.append(row)
        }
        return Self(id: id, addon: addon, streams: merged)
    }
}

/// A source instance's configured identity plus its human label. Labels remain the pin/sticky contract;
/// only `id` identifies the exact configured transport. Never display or log the potentially private id.
struct SourceOrigin: Equatable, Sendable {
    let id: String
    let addon: String

    /// A valid local/synthetic origin remains selectable without pretending to be a network add-on.
    var engineBase: String? {
        guard let url = URLComponents(string: id), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = url.host, !host.isEmpty else { return nil }
        return id
    }

    /// Explicit choices never infer a different instance. The exact complete stream must still belong
    /// to the current group, and duplicate group IDs fail closed. Legacy callers without an origin may
    /// infer only a unique full-record match. Revalidate after every asynchronous playback preparation.
    static func current(for stream: CoreStream, clicked: SourceOrigin?,
                        groups: [CoreStreamSourceGroup]) -> SourceOrigin? {
        let candidates = groups.filter { group in
            if let clicked { return group.id == clicked.id }
            return group.streams.contains(stream)
        }
        guard candidates.count == 1, let group = candidates.first, !group.id.isEmpty,
              group.streams.contains(stream), clicked == nil || clicked?.addon == group.addon else { return nil }
        return SourceOrigin(id: group.id, addon: group.addon)
    }
}

// MARK: discover (catalog_with_filters)

struct CoreDiscover: Decodable {
    var pageGeneration: String? { catalog.last?.pageGeneration }

    /// The first settled page survives an append. A fresh selection, including A to B to A,
    /// receives a new root receipt even when it contains a title with the same id.
    struct ReturnTarget: Hashable {
        let root: String
        let type: String
        let id: String
    }

    func returnTarget(for item: CoreMeta) -> ReturnTarget? {
        guard let root = catalog.first?.pageGeneration else { return nil }
        return ReturnTarget(root: root, type: item.type, id: item.id)
    }

    func restoredTitle(_ target: ReturnTarget?) -> CoreMeta? {
        guard let target, target.root == catalog.first?.pageGeneration else { return nil }
        return items.first { $0.type == target.type && $0.id == target.id }
    }

    /// A very selective filter can hide every incoming page. Limit speculative reads and
    /// leave a manual continuation available even when no visible card can trigger one.
    struct FilteredFill {
        private var remaining = 4

        mutating func claim(visibleCount: Int) -> Bool {
            guard visibleCount < 18 else {
                self = Self()
                return false
            }
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
    }
    let selectable: CoreDiscoverSelectable
    let catalog: [CoreCatalogPage]          // Vec<ResourceLoadable<Vec<MetaItemPreview>>> (pages)
    /// Native failed-page request, preserved verbatim so retry retains catalog, genre and offset.
    /// Optional for compatibility with older projections.
    let retryRequest: CoreRequest?
    var hasFailedPage: Bool { catalog.contains { if case .err = $0.content { return true }; return false } }
    var items: [CoreMeta] { catalog.compactMap { $0.content?.ready }.flatMap { $0 } }
    /// A pending page must settle before the next cursor is used.
    var isLoadingPage: Bool { catalog.contains { $0.content?.isLoading == true } }
}

struct CoreDiscoverSelectable: Decodable {
    let types: [CoreSelectableType]
    let catalogs: [CoreSelectableCatalog]
    let extra: [CoreSelectableExtra]
    /// Present when the current catalog has another page (the engine's skip-based pagination); nil at
    /// the end. Drives Discover's infinite scroll via `CoreBridge.loadDiscoverNextPage()`.
    let nextPage: CoreSelectablePage?

    enum CodingKeys: String, CodingKey {
        case types, catalogs, extra
        case nextPage = "next_page"
    }
}

/// The engine's `SelectablePage` (catalog_with_filters): carries the request for the next page.
struct CoreSelectablePage: Decodable {
    let request: CoreRequest
}

struct CoreSelectableType: Decodable, Identifiable {
    let type: String
    let selected: Bool
    let request: CoreRequest
    var id: String { type }
}

struct CoreSelectableCatalog: Decodable, Identifiable {
    let catalog: String
    let selected: Bool
    let request: CoreRequest
    var id: String { "\(catalog)|\(request.path.id)|\(request.path.type)" }
}

struct CoreSelectableExtra: Decodable {
    let name: String
    let options: [CoreSelectableExtraOption]
}

struct CoreSelectableExtraOption: Decodable, Identifiable {
    let value: String?
    let selected: Bool
    let request: CoreRequest
    var id: String { value ?? "·all·" }
    var label: String { value ?? "All" }
}

// MARK: library (library_with_filters)

struct CoreLibrary: Decodable {
    let selectable: CoreLibrarySelectable
    let catalog: [CoreCWItem]               // Vec<LibraryItem> (already sorted/filtered/paginated)
}

struct CoreLibrarySelectable: Decodable {
    let types: [CoreLibType]
    let sorts: [CoreLibSort]
}

struct CoreLibType: Decodable, Identifiable {
    let type: String?
    let selected: Bool
    let request: CoreLibraryRequest
    var id: String { type ?? "·all·" }
    var label: String { type?.capitalized ?? "All" }
}

struct CoreLibSort: Decodable, Identifiable {
    let sort: String
    let selected: Bool
    let request: CoreLibraryRequest
    var id: String { sort }
    var label: String {
        switch sort {
        case "lastwatched": return "Recent"
        case "name": return "Name A-Z"
        case "namereverse": return "Name Z-A"
        case "timeswatched": return "Most watched"
        case "watched": return "Watched"
        case "notwatched": return "Unwatched"
        default: return sort.capitalized
        }
    }
}

// MARK: round-trippable requests, decoded from `selectable`, re-encoded to dispatch a selection

struct CoreRequest: Codable, Hashable {
    let base: String
    let path: CoreRequestPath
}

struct CoreRequestPath: Codable, Hashable {
    let resource: String
    let type: String
    let id: String
    let extra: [[String]]   // [["genre","Action"], …], array of pairs, not objects
}

struct CoreLibraryRequest: Codable, Hashable {
    let type: String?
    let sort: String
    let page: Int
}

// MARK: - VortX account-owned add-on (sync doc)

/// A full add-on descriptor the VortX account OWNS, stored plaintext in `doc.vortx.addons` so the
/// engine can be re-hydrated network-free when a Stremio session is absent/degraded (the "0 sources /
/// 0 add-ons" fix). The shape mirrors the engine's `InstallAddon` descriptor (`{transportUrl, manifest,
/// flags}`) so a re-dispatch is byte-shape-exact, plus `name` for the dashboard. `manifest`/`flags`
/// are kept as opaque JSON passthrough so the descriptor round-trips into the engine unchanged without
/// this layer needing to model the whole Stremio manifest schema. Only descriptors enter the doc (the
/// Stremio token stays Keychain-only); these already ride `doc.addons` + `apiKeys` E2E today.
struct VortXOwnedAddon {
    let transportUrl: String
    let name: String
    let manifest: [String: Any]   // opaque passthrough, re-dispatched verbatim to the engine
    let flags: [String: Any]?

    /// Build from one `doc.vortx.addons` (or `doc.addons`) entry. Tolerates the legacy
    /// `{transportUrl,name}`-only shape (manifest absent) by skipping it: without a manifest the engine
    /// cannot InstallAddon, so it is not hydratable and is dropped rather than dispatched as a no-op.
    init?(json: [String: Any]) {
        guard let url = json["transportUrl"] as? String, !url.isEmpty,
              let manifest = json["manifest"] as? [String: Any] else { return nil }
        self.transportUrl = url
        self.manifest = manifest
        self.flags = json["flags"] as? [String: Any]
        self.name = (json["name"] as? String) ?? (manifest["name"] as? String) ?? url
    }

    /// The exact `InstallAddon` descriptor the engine expects (`installAddon` sends the same shape).
    /// Keys are camelCase to match the engine's serde contract; a lowercase-key mismatch silently
    /// no-ops in the engine, so this MUST stay aligned with CoreBridge.installAddon.
    var installDescriptor: [String: Any] {
        var d: [String: Any] = ["transportUrl": transportUrl, "manifest": manifest]
        d["flags"] = flags ?? ["official": false, "protected": false]
        return d
    }
}

// MARK: - Complete decoded metadata value equivalence

// Same-file synthesis keeps decoder/extraction declarations unchanged. These
// are value comparisons only: no Sendable or executor claim is introduced.
extension CoreCWItem: Equatable {}
extension CoreLibState: Equatable {}
extension CoreResourcePath: Equatable {}
extension CoreResourceRequest: Equatable {}
extension CoreLoadable: Equatable where T: Equatable {}
extension CoreMetaSelection: Equatable {}
extension CoreMetaEntry: Equatable {}
extension CoreMetaItem: Equatable {}
extension CoreStreamGroup: Equatable {}

extension CoreMetaDetails: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selected == rhs.selected
            && lhs.metaItems == rhs.metaItems
            && lhs.streams == rhs.streams
            && (lhs.metaStreams ?? []) == (rhs.metaStreams ?? [])
            && lhs.libraryItem == rhs.libraryItem
            // Watched IDs are membership, not presentation order. Preserve
            // nil/empty, order and duplicate equivalence used by the old gate.
            && lhs.watchedIds == rhs.watchedIds
    }
}

// MARK: - Stremio mirror settings (owner-requested per-category control)

/// Per-category control of whether VortX mirrors a live Stremio account.
///
/// DEFAULT OFF for every category = the FLOOR: VortX owns the category. Snapshot-on-import seeds it
/// once, hydrate-from-doc keeps it alive, and a Stremio removal NEVER removes it from VortX.
///
/// ON = EXACT MIRROR for that category: on a SUCCESSFUL Stremio reconcile the VortX-owned set for the
/// category is replaced to match the live Stremio set (adds AND removes tracked).
///
/// The never-zero guard is independent of these toggles: a failed/absent/empty Stremio pull is ignored
/// and never zeroes a category. Hydrate-from-doc is also NOT gated by the toggles. The toggles only
/// control the snapshot/mirror DIRECTION (Stremio -> VortX) and whether Stremio removals propagate.
///
/// Stored in UserDefaults so the flags ride the SettingsBackup blob (doc.settings) and sync across
/// devices.
enum MirrorSettings {
    static let addonsKey = "stremiox.sync.mirror.addons"
    static let libraryKey = "stremiox.sync.mirror.library"
    static let continueWatchingKey = "stremiox.sync.mirror.cw"

    /// Mirror add-ons from Stremio (default OFF = VortX keeps its own add-on set).
    static var mirrorAddons: Bool { UserDefaults.standard.bool(forKey: addonsKey) }
    /// Mirror library from Stremio (default OFF = VortX keeps its own library).
    static var mirrorLibrary: Bool { UserDefaults.standard.bool(forKey: libraryKey) }
    /// Mirror Continue Watching from Stremio (default OFF = VortX keeps its own CW).
    static var mirrorContinueWatching: Bool { UserDefaults.standard.bool(forKey: continueWatchingKey) }
}
