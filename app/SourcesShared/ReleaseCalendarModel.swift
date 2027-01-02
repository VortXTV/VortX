import SwiftUI
import Combine
#if !os(tvOS)
import UniformTypeIdentifiers
import os
#endif

/// One series' full meta, fetched directly over the add-on protocol from the first meta add-on that
/// answers. Never touches the engine, so the open detail page's engine meta slot is untouched. nil if
/// none decode. The calendar shares its verified results with local reminders on every platform.
enum SeriesMetaFetcher {
    static func fetch(id: String, bases: [String]) async -> (CoreMetaItem, Data, String?)? {
        struct Wrap: Decodable { let meta: CoreMetaItem? }
        guard let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/%?#"))) else { return nil }
        for base in bases {
            guard !Task.isCancelled else { return nil }
            guard let url = URL(string: "\(base)/meta/series/\(escaped).json") else { continue }
            var req = URLRequest(url: url); req.timeoutInterval = 12
            if let (data, response) = try? await URLSession.shared.data(for: req),
               let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let wrap = try? JSONDecoder().decode(Wrap.self, from: data), let meta = wrap.meta, meta.type == "series", meta.id == id {
                let origin = http.url == url ? LiveGuideChannel.digest(base + "/manifest.json") : nil
                return (meta, data, origin)
            }
        }
        return nil
    }
}

/// Only the absence of a matching successful response is a fetch failure. A matching
/// movie with no usable release date must also supersede any previous prediction.
enum MovieMetaFetcher {
    struct MovieMeta: Decodable {
        let id: String
        let type: String
        let name: String?
        let poster: String?
        let released: String?
        let releaseInfo: String?
    }

    static func fetch(id: String, bases: [String]) async -> (MovieMeta, Data, String?)? {
        struct Wrap: Decodable { let meta: MovieMeta? }
        guard let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/%?#"))) else { return nil }
        for base in bases {
            guard !Task.isCancelled else { return nil }
            guard let url = URL(string: "\(base)/meta/movie/\(escaped).json") else { continue }
            var req = URLRequest(url: url); req.timeoutInterval = 12
            guard let (data, response) = try? await URLSession.shared.data(for: req),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let wrap = try? JSONDecoder().decode(Wrap.self, from: data), let m = wrap.meta else { continue }
            guard m.id == id, m.type == "movie" else { continue }
            let origin = http.url == url ? LiveGuideChannel.digest(base + "/manifest.json") : nil
            return (m, data, origin)
        }
        return nil
    }
}

/// "Upcoming Episodes": a Home rail of the next-airing episode of each SERIES in the user's library that
/// drops within the next 45 days, soonest first. A show you follow surfaces its next episode
/// here whether or not you ever reopen its page; no engine call, the meta comes straight off the
/// installed meta add-ons (never `CoreBridge`, so the open detail page's meta slot is untouched).
///
/// Everything fails soft: an empty library, no meta add-ons, or a flaky network all leave `upcoming`
/// empty, and the Home views hide the rail entirely when it's empty (the default no-content path renders
/// nothing). Movie and episode rails stay separate from Continue Watching.
@MainActor
final class ReleaseCalendarModel: ObservableObject {
    /// Ambient observes the raw episode publisher and intentionally includes earlier releases today.
    @Published private(set) var upcoming: [UpcomingEpisode] = []
    // Home keeps its original next-unreleased card. Upcoming can also show
    // today's releases and subsequent episodes already in the same response.
    @Published private(set) var calendarEpisodes: [UpcomingEpisode] = []
    @Published private(set) var calendarMovies: [UpcomingMovie] = []
    // Only matching saved titles survive the existing calendar publication. Nothing is persisted.
    private(set) var continueWatchingInventories: [String: CWAirInventory] = [:]

    /// One soonest-not-yet-aired episode of one library series, ready for a `PosterCard`. Carries the
    /// series id (so the card's poster resolves through `PosterArtwork`, exactly like every other rail)
    /// and routes to the series' `DetailView`.
    struct UpcomingEpisode: Identifiable {
        /// One card per series. Distinct providers may reuse the same episode identifier.
        let id: String
        let seriesId: String
        let seriesName: String
        let video: CoreVideo
        let airDate: Date
        let stamp: ReleaseAgenda.Stamp
        /// "S2E5" style label, or "E5" when the add-on omits the season.
        let episodeLabel: String
        /// Localised short air date ("Jun 30"), precomputed so the caption is a plain string.
        let airDateLabel: String
        var coverage = ReleaseGrid.Coverage(kind: .episode)
        var verifiedIdentity = false
    }

    /// Exact current inputs, including same-count library replacements and profile retirement.
    struct Scope: Equatable {
        let target: PlaybackMutationTarget
        let account: UInt64
        let registry: UUID?
        let library: [[String]]
        let bases: [String]
        let zone: String
        let profileKey: String
        var cacheKey: String { ReleaseAgenda.digest([profileKey] + bases) }
    }

    private static func savedLibrary(_ core: CoreBridge) -> [CoreCWItem] {
        (core.library?.catalog ?? []).excludingUnboundLive(LiveStationPrivacy.membership, always: true).filter { item in
            (item.type == "series" || item.type == "movie") && !item.id.isEmpty
                && ReleaseAgenda.isSaved(removed: item.removed, temp: item.temp, previouslyWatched: item.previouslyWatched)
        }
    }

    static func scope(_ core: CoreBridge, _ account: StremioAccount, _ profiles: ProfileStore) -> Scope? {
        let target = PlaybackMutationTarget.capture(core: core)
        guard !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil,
              let profile = profiles.active, !profile.isKids, !ProfileStore.activeIsKids(),
              case let .native(binding?) = target, binding.profileID == profile.id,
              target.stillOwnsCurrentContext(core: core) else { return nil }
        let disabled = ProfileStore.activeDisabledAddons()
        let bases = account.addons.filter {
            $0.providesMeta && !disabled.contains(ProfileAddonPreferencesPolicy.identity($0.baseUrl))
        }.map(\.baseUrl)
        let key = ReleaseAgenda.digest([binding.credential.namespace, profile.id.uuidString])
        let library = savedLibrary(core).map { [$0.type, $0.id] }
        return Scope(target: target, account: account.credentialBoundaryGeneration, registry: core.nativeRegistryBinding?.generation, library: library,
                     bases: bases, zone: TimeZone.current.identifier, profileKey: key)
    }

    @Published private(set) var owner: Scope?
    private var current: (() -> Bool)?
    var isCurrent: Bool {
        current?() == true && (simklSeeds.isEmpty || simklSeedSessionID == SIMKLAuth.storedSessionID)
    }

    // Home and Settings may own different model instances. Share only the preference change,
    // never a title pool or a library snapshot, and leave authorised lookups and caches alone.
    private static let filterChanged = Notification.Name("vortx.releaseLibrary.changed")
    private var filterObserver: AnyCancellable?
    @Published private var libraryFilter = ReleaseAgenda.LibraryFilter()
    var libraryOnly: Bool { libraryFilter.enabled }

    var visibleEpisodes: [UpcomingEpisode] {
        libraryFilter.visible(upcoming, type: "series", by: \.airDate)
    }
    var visibleMovies: [UpcomingMovie] {
        libraryFilter.visible(upcomingMovies, type: "movie", by: \.releaseDate)
    }

    private func restoreFilter(for scope: Scope) {
        let enabled = UserDefaults.standard.bool(forKey: ReleaseAgenda.libraryKey(scope.profileKey))
        libraryFilter = ReleaseAgenda.LibraryFilter(library: scope.library, enabled: enabled)
    }

    func setLibraryOnly(_ enabled: Bool, for scope: Scope) {
        guard scope == owner, isCurrent, enabled != libraryOnly else { return }
        UserDefaults.standard.set(enabled, forKey: ReleaseAgenda.libraryKey(scope.profileKey))
        NotificationCenter.default.post(name: Self.filterChanged, object: scope.profileKey)
    }

    // Only hashed membership and dates survive an offline launch. Rehydrate titles and
    // artwork from the current library, never from a previous account or a removed entry.
    private struct Cached: Codable {
        let stamp: ReleaseAgenda.Stamp
        let season: Int?
        let episode: Int?
    }

    private func restoreCalendar(_ catalog: [CoreCWItem], owner: Scope, now: Date) {
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: "vortx.releaseDates." + owner.cacheKey), data.count < 100_000,
              let saved = try? JSONDecoder().decode([String: Cached].self, from: data), saved.count <= 120 else { return }
        let horizon = ReleaseAgenda.horizon(from: now, calendar: .current)
        var seen = Set<String>()
        for item in catalog {
            let key = ReleaseAgenda.digest([item.type, item.id])
            guard let record = saved[key], seen.insert(key).inserted else { continue }
            let date = record.stamp.date(in: .current)
            guard date > now && date < horizon else { continue }
            if item.type == "series", let season = record.season, let episode = record.episode {
                let video = CoreVideo(id: key, title: nil, released: nil, overview: nil, thumbnail: nil,
                                      season: season, episode: episode)
                upcoming.append(.init(id: item.id, seriesId: item.id, seriesName: item.name, video: video,
                    airDate: date, stamp: record.stamp, episodeLabel: Self.episodeLabel(for: video), airDateLabel: Self.dateLabel(for: date)))
            } else if item.type == "movie" {
                upcomingMovies.append(.init(id: item.id, name: item.name, poster: item.poster, releaseDate: date,
                    stamp: record.stamp, releaseDateLabel: Self.dateLabel(for: date)))
            }
        }
        upcoming.sort { $0.airDate < $1.airDate }
        upcomingMovies.sort { $0.releaseDate < $1.releaseDate }
        scheduleExpiry()
    }

    private func saveCalendar() {
        guard let owner, isCurrent else { return }
        var entries = [String: Cached]()
        let members = Set(owner.library)
        for row in upcoming where members.contains(["series", row.seriesId]) {
            entries[ReleaseAgenda.digest(["series", row.seriesId])] = Cached(stamp: row.stamp,
                season: row.video.season, episode: row.video.episode)
        }
        for row in upcomingMovies where members.contains(["movie", row.id]) {
            entries[ReleaseAgenda.digest(["movie", row.id])] = Cached(stamp: row.stamp, season: nil, episode: nil)
        }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: "vortx.releaseDates." + owner.cacheKey)
        }
    }

    func refreshUpcoming(core: CoreBridge, account: StremioAccount, profiles: ProfileStore) {
        guard let scope = Self.scope(core, account, profiles) else { clear(); return }
        let catalog = Self.savedLibrary(core)
        if owner != scope {
            clear()
            owner = scope
            restoreFilter(for: scope)
            current = { [weak core, weak account, weak profiles] in
                guard let core, let account, let profiles else { return false }
                return Self.scope(core, account, profiles) == scope
            }
            restoreCalendar(catalog, owner: scope, now: Date())
        }
        let series = catalog.filter { $0.type == "series" }
        let movies = catalog.filter { $0.type == "movie" }
        refreshUpcoming(librarySeriesIDs: series.map(\.id),
            librarySeriesNames: Dictionary(series.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }),
            libraryMovieIDs: movies.map(\.id),
            libraryMovieNames: Dictionary(movies.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }),
            libraryMoviePosters: Dictionary(movies.compactMap { m in m.poster.map { (m.id, $0) } }, uniquingKeysWith: { a, _ in a }),
            metaBases: scope.bases)
    }

    private var expiryTask: Task<Void, Never>?
    private func scheduleExpiry() {
        expiryTask?.cancel()
        let dates = upcoming.map(\.airDate) + upcomingMovies.map(\.releaseDate)
        guard let next = dates.min() else { return }
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow))) } catch { return }
            guard let self, self.isCurrent else { return }
            let now = Date()
            self.upcoming.removeAll { $0.airDate <= now }
            self.upcomingMovies.removeAll { $0.releaseDate <= now }
            self.scheduleExpiry()
        }
    }

    /// The same bounded set supplies the calendar and episode alerts.
    private static let seriesPrefix = 60

    /// The signature of the last successful build (ordered series ids + horizon day), so a routine re-emit
    /// with the same library doesn't refetch every series' meta over the network.
    private struct Signature: Equatable { let day: Date; let ids: [String] }
    private var lastSignature: Signature?
    private var loadTask: Task<Void, Never>?
    private let simklBoundaryObserverKey = "release-calendar-model-\(UUID().uuidString)"

    init() {
        filterObserver = NotificationCenter.default.publisher(for: Self.filterChanged).sink { [weak self] note in
            guard let self, let owner = self.owner, note.object as? String == owner.profileKey else { return }
            self.restoreFilter(for: owner)
        }
        simklSeedSessionID = SIMKLAuth.storedSessionID
        SIMKLAuthBoundary.observe(key: simklBoundaryObserverKey) { [weak self] sessionID in
            Task { @MainActor [weak self] in
                self?.handleSIMKLBoundary(sessionID)
            }
        }
    }

    /// Cancel any in-flight sweep when the owning Home view is torn down, so a slow fetch can't keep the
    /// model (and its captured state) alive for up to the per-series timeout after the view disappears.
    deinit {
        expiryTask?.cancel()
        loadTask?.cancel()
        movieLoadTask?.cancel()
        simklSeedTask?.cancel()
        SIMKLAuthBoundary.removeObserver(key: simklBoundaryObserverKey)
    }

    /// Build the rail from the series library and installed meta add-on bases.
    /// `reference` is injectable for deterministic unit tests, mirroring
    /// the `EPGSchedule` injected-reference-Date pattern; production passes the default `Date()`.
    ///
    /// No-ops when the series set is unchanged. Empty inputs clear the rail.
    func refresh(seriesIDs: [String], seriesNames: [String: String], metaBases: [String], reference: Date = Date()) {
        let ids = ReleaseAgenda.boundedIDs(seriesIDs, maximum: Self.seriesPrefix)
        let signature = Signature(day: Calendar.current.startOfDay(for: reference), ids: ids)
        if owner == nil && metaBases.isEmpty { loadTask?.cancel(); lastSignature = nil; upcoming = []; return }
        if signature == lastSignature && (owner != nil || !upcoming.isEmpty) { return }
        loadTask?.cancel()
        lastSignature = signature
        continueWatchingInventories = [:]
        upcoming.removeAll { !ids.contains($0.seriesId) || $0.airDate <= reference }
        calendarEpisodes.removeAll { !ids.contains($0.seriesId) || $0.airDate < signature.day }
        guard !ids.isEmpty, !metaBases.isEmpty else { return }
        let savedSeries = Set(owner?.library.compactMap { $0.first == "series" ? $0.last : nil } ?? [])
        loadTask = Task { [weak self] in
            let built = await Self.build(seriesIDs: ids, seriesNames: seriesNames, savedSeries: savedSeries,
                                               metaBases: metaBases, reference: reference)
            guard !Task.isCancelled, let self, self.lastSignature == signature, self.owner == nil || self.isCurrent else { return }
            // Ambient has its own model and intentionally includes earlier releases from today.
            if self.owner == nil { self.upcoming = built.rows.sorted { $0.airDate < $1.airDate }; return }
            if let owner = self.owner {
                self.calendarEpisodes = built.calendar
                self.continueWatchingInventories = built.inventories
                EpisodeReminderCenter.shared.replaceCalendar(built.rows, checked: Set(ids).subtracting(built.unavailable), for: owner)
            }
            if !built.unavailable.isEmpty { self.lastSignature = nil }
            var merged = ReleaseAgenda.merged(built.rows, cached: self.upcoming,
                unavailable: built.unavailable, by: \.airDate, now: Date())
            for index in merged.indices where built.unavailable.contains(merged[index].id) {
                merged[index].coverage = merged[index].coverage.cached
                merged[index].verifiedIdentity = false
            }
            self.upcoming = merged
            self.scheduleExpiry()
            self.saveCalendar()
        }
    }

    /// Clear when the library empties or the meta add-ons go away.
    func clear() {
        expiryTask?.cancel()
        current = nil; owner = nil
        libraryFilter = ReleaseAgenda.LibraryFilter()
        loadTask?.cancel(); movieLoadTask?.cancel(); simklSeedTask?.cancel()
        simklSeedTask = nil
        continueWatchingInventories = [:]
        upcoming = []; upcomingMovies = []
        calendarEpisodes = []; calendarMovies = []
        lastSignature = nil; lastMovieSignature = nil
        simklSeedGeneration &+= 1
        simklSeeds = []; simklSeedSessionID = SIMKLAuth.storedSessionID
        lastSIMKLSeedRefresh = nil; lastUpcomingInputs = nil
    }

    /// Walk each series' meta off the main thread, take the soonest future episode, and return them
    /// sorted by air date. Pure transform + network, no main-actor state, runs entirely off the caller's actor.
    private static func build(seriesIDs: [String], seriesNames: [String: String], savedSeries: Set<String>,
                              metaBases: [String], reference: Date) async ->
        (rows: [UpcomingEpisode], calendar: [UpcomingEpisode], unavailable: Set<String>, inventories: [String: CWAirInventory]) {
        var calendar = [UpcomingEpisode]()
        var inventories: [String: CWAirInventory] = [:]
        var unavailable = Set<String>()
        let window = ReleaseGrid.window(now: reference, calendar: .current)
        var out: [UpcomingEpisode] = []
        for id in seriesIDs {
            guard !Task.isCancelled else { break }
            guard let (meta, data, origin) = await SeriesMetaFetcher.fetch(id: id, bases: metaBases) else {
                unavailable.insert(id)
                continue
            }
            let fields = ReleaseGrid.Metadata(data: data, provider: origin)
            guard meta.permitsRelease, !meta.indicatesLive, !fields.blocked, !fields.live,
                  !LiveStationPrivacy.membership.withholds(id, provider: origin) else { continue }
            if savedSeries.contains(id) {
                inventories[id] = CWAirInventory(meta: meta)
            }
            // Keep the original precision for local calendar days and exports.
            let videos = meta.videos ?? []
            let verified = ReleaseGrid.verified(meta)
            let membership = LiveStationPrivacy.membership
            let dated = videos.enumerated().compactMap { index, video -> (Int, CoreVideo, Date, ReleaseAgenda.Stamp)? in
                guard let stamp = ReleaseAgenda.Stamp.parse(video.released), video.permitsRelease,
                      !membership.withholds(video.id, provider: origin) else { return nil }
                let date = stamp.date(in: .current)
                guard window.contains(date) else { return nil }
                return (index, video, date, stamp)
            }.sorted { ($0.2, $0.0) < ($1.2, $1.0) }
            guard !dated.isEmpty, !Task.isCancelled else { continue }
            let name = meta.name.isEmpty ? (seriesNames[id] ?? meta.name) : meta.name
            func make(_ entry: (Int, CoreVideo, Date, ReleaseAgenda.Stamp)) -> UpcomingEpisode {
                let (index, video, air, stamp) = entry
                return UpcomingEpisode(id: id, seriesId: id, seriesName: name, video: video,
                    airDate: air, stamp: stamp, episodeLabel: Self.episodeLabel(for: video),
                    airDateLabel: Self.dateLabel(for: air), coverage: fields.coverage(episode: index),
                    verifiedIdentity: origin != nil && verified.contains(index))
            }
            if let next = dated.first(where: { $0.2 > reference }) { out.append(make(next)) }
            calendar.append(contentsOf: dated.prefix(60).map(make))
        }
        return (out, calendar, unavailable, inventories)
    }

    /// "S{season}E{episode}" when the season is known, else "E{episode}"; when the add-on omits the episode
    /// number entirely (some calendar/EPG add-ons), fall back to the episode title rather than a bare "E0".
    private static func episodeLabel(for video: CoreVideo) -> String {
        guard let episode = video.episode else { return video.title ?? "New episode" }
        if let season = video.season { return "S\(season)E\(episode)" }
        return "E\(episode)"
    }

    /// Short, locale-aware air date for the card caption ("Jun 30"). A fresh DateFormatter per call
    /// (<=60 per sweep, negligible) keeps `build` free of shared mutable state: it runs OFF the main actor,
    /// and DateFormatter is not thread-safe, so a shared static instance would be a latent data race.
    private static func dateLabel(for date: Date) -> String {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMd")
        return f.string(from: date)
    }

    // MARK: - Upcoming movies (library movies with a future release date inside the same 45-day window)

    /// The upcoming library movies to render, soonest first. Empty hides the rail.
    @Published private(set) var upcomingMovies: [UpcomingMovie] = []

    /// One soon-to-release library MOVIE, ready for a `PosterCard` that routes to the movie `DetailView`.
    struct UpcomingMovie: Identifiable {
        let id: String
        let name: String
        let poster: String?
        let releaseDate: Date
        let stamp: ReleaseAgenda.Stamp
        let releaseDateLabel: String
        var coverage = ReleaseGrid.Coverage(kind: .movie)
    }

    private var lastMovieSignature: Signature?
    private var movieLoadTask: Task<Void, Never>?

    /// Build the Upcoming-Movies rail from the library's MOVIE ids (+ names/posters as fallbacks) and the same
    /// meta add-on bases. Mirrors `refresh(...)`: its OWN signature + task, so a routine re-emit never refetches
    /// and tearing down one rail never cancels the other. Empty inputs clear the movie rail; fail-soft like the
    /// episode rail (a flaky empty fetch keeps a populated rail, an honest empty publishes empty so it disappears).
    func refreshMovies(movieIDs: [String], movieNames: [String: String] = [:], moviePosters: [String: String] = [:], metaBases: [String], reference: Date = Date()) {
        let ids = ReleaseAgenda.boundedIDs(movieIDs, maximum: Self.seriesPrefix)
        let signature = Signature(day: Calendar.current.startOfDay(for: reference), ids: ids)
        if signature == lastMovieSignature { return }
        movieLoadTask?.cancel()
        lastMovieSignature = signature
        upcomingMovies.removeAll { !ids.contains($0.id) || $0.releaseDate <= reference }
        calendarMovies.removeAll { !ids.contains($0.id) || $0.releaseDate < signature.day }
        guard !ids.isEmpty, !metaBases.isEmpty else { return }
        movieLoadTask = Task { [weak self] in
            let built = await Self.buildMovies(movieIDs: ids, movieNames: movieNames, moviePosters: moviePosters,
                                               metaBases: metaBases, reference: reference)
            guard !Task.isCancelled, let self, self.isCurrent, self.lastMovieSignature == signature else { return }
            if !built.unavailable.isEmpty { self.lastMovieSignature = nil }
            self.calendarMovies = built.rows
            if let owner = self.owner {
                EpisodeReminderCenter.shared.replaceMovies(built.rows, checked: Set(ids).subtracting(built.unavailable), for: owner)
            }
            var merged = ReleaseAgenda.merged(built.rows, cached: self.upcomingMovies,
                unavailable: built.unavailable, by: \.releaseDate, now: Date())
            for index in merged.indices where built.unavailable.contains(merged[index].id) {
                merged[index].coverage = merged[index].coverage.cached
            }
            self.upcomingMovies = merged
            self.scheduleExpiry()
            self.saveCalendar()
        }
    }

    private static func buildMovies(movieIDs: [String], movieNames: [String: String], moviePosters: [String: String], metaBases: [String], reference: Date) async -> (rows: [UpcomingMovie], unavailable: Set<String>) {
        var unavailable = Set<String>()
        let window = ReleaseGrid.window(now: reference, calendar: .current)
        var out: [UpcomingMovie] = []
        for id in movieIDs {
            guard !Task.isCancelled else { break }
            guard let (found, data, origin) = await MovieMetaFetcher.fetch(id: id, bases: metaBases) else {
                unavailable.insert(id)
                continue
            }
            guard let stamp = ReleaseAgenda.Stamp.parse(found.released) ?? ReleaseAgenda.Stamp.parse(found.releaseInfo) else { continue }
            let date = stamp.date(in: .current)
            guard window.contains(date) else { continue }
            let fields = ReleaseGrid.Metadata(data: data, provider: origin)
            guard !fields.blocked, !fields.live, !LiveStationPrivacy.membership.withholds(id, provider: origin) else { continue }
            let name = found.name ?? ""
            out.append(UpcomingMovie(id: id, name: name.isEmpty ? (movieNames[id] ?? "") : name,
                poster: found.poster ?? moviePosters[id], releaseDate: date,
                stamp: stamp, releaseDateLabel: Self.dateLabel(for: date),
                coverage: fields.coverage(episode: nil)))
        }
        return (out, unavailable)
    }

    // MARK: - Combined watchlist + library entry point

    /// One call that populates BOTH rails from the user's library AND their local watchlist
    /// (`LibraryAutoAdd.watchlist`), so the Upcoming surface shows the next air / release date of a followed
    /// title whether it is in the account library or only bookmarked to watch later. Library ids come first and
    /// win on name / poster (they carry the fresher engine meta); a watchlisted title not already in the library
    /// is appended, using its stored name / poster snapshot as the only fallback. Pure fan-in over the existing
    /// `refresh` / `refreshMovies`: no new network path, same 45-day horizon, same fail-soft behaviour, and each
    /// rail keeps its own signature so a routine re-emit still never refetches. A host calls this instead of the
    /// two library-only methods when it wants the watchlist folded in; the watchlist-only ids drop back out the
    /// moment the user un-bookmarks (the id set changes, the signature changes, the rail rebuilds).
    func refreshUpcoming(librarySeriesIDs: [String], librarySeriesNames: [String: String],
                         libraryMovieIDs: [String], libraryMovieNames: [String: String] = [:],
                         libraryMoviePosters: [String: String] = [:],
                         metaBases: [String], reference: Date = Date()) {
        let watch = LibraryAutoAdd.watchlist()

        var seriesIDs = librarySeriesIDs
        var seriesNames = librarySeriesNames
        let librarySeriesSet = Set(librarySeriesIDs)
        for entry in watch where entry.type == "series" && !librarySeriesSet.contains(entry.id) {
            seriesIDs.append(entry.id)
            if seriesNames[entry.id] == nil, let n = entry.name, !n.isEmpty { seriesNames[entry.id] = n }
        }

        var movieIDs = libraryMovieIDs
        var movieNames = libraryMovieNames
        var moviePosters = libraryMoviePosters
        let libraryMovieSet = Set(libraryMovieIDs)
        for entry in watch where entry.type == "movie" && !libraryMovieSet.contains(entry.id) {
            movieIDs.append(entry.id)
            if movieNames[entry.id] == nil, let n = entry.name, !n.isEmpty { movieNames[entry.id] = n }
            if moviePosters[entry.id] == nil, let p = entry.poster, !p.isEmpty { moviePosters[entry.id] = p }
        }

        // Remember the base (library + local watchlist) seeds so a later SIMKL plan-to-watch resolve can re-fold
        // and rebuild without the host re-deriving anything, then kick that throttled SIMKL fetch.
        lastUpcomingInputs = UpcomingInputs(seriesIDs: seriesIDs, seriesNames: seriesNames, movieIDs: movieIDs,
                                            movieNames: movieNames, moviePosters: moviePosters,
                                            metaBases: metaBases, reference: reference)
        buildUpcoming(from: lastUpcomingInputs!)
        refreshSIMKLSeeds()
    }

    // MARK: - SIMKL plan-to-watch fold (air dates for the shows a SIMKL user follows)

    /// The base seeds of the last `refreshUpcoming`, so a SIMKL resolve that lands later can re-fold + rebuild.
    private struct UpcomingInputs {
        let seriesIDs: [String]
        let seriesNames: [String: String]
        let movieIDs: [String]
        let movieNames: [String: String]
        let moviePosters: [String: String]
        let metaBases: [String]
        let reference: Date
    }

    private var lastUpcomingInputs: UpcomingInputs?
    /// SIMKL plan-to-watch titles resolved to catalog tt ids, cached between refreshes. Folded into every build.
    private var simklSeeds: [SIMKLUpcomingSeeds.Seed] = []
    /// Exact credential session that owns `simklSeeds` and its throttle. A mismatch fails closed even before
    /// the main-actor observer gets its turn to clear the published rails.
    private var simklSeedSessionID: SIMKLSessionID?
    private var simklSeedGeneration: UInt64 = 0
    private var lastSIMKLSeedRefresh: Date?
    private var simklSeedTask: Task<Void, Never>?
    /// Matches the plan-to-watch rail's own interval, so a connected user does at most a few SIMKL GETs per
    /// interval across the rail, the watched shadow, and this fold combined.
    private static let simklRefreshInterval: TimeInterval = 5 * 60

    /// Build both rails from the base seeds folded with whatever SIMKL seeds are currently cached.
    private func buildUpcoming(from inputs: UpcomingInputs) {
        let currentSession = SIMKLAuth.storedSessionID
        let readableSIMKLSeeds = currentSession != nil && simklSeedSessionID == currentSession
            ? simklSeeds
            : []
        let folded = SIMKLUpcomingSeeds.fold(baseSeriesIDs: inputs.seriesIDs, baseSeriesNames: inputs.seriesNames,
                                             baseMovieIDs: inputs.movieIDs, baseMovieNames: inputs.movieNames,
                                             simkl: readableSIMKLSeeds)
        refresh(seriesIDs: folded.seriesIDs, seriesNames: folded.seriesNames,
                metaBases: inputs.metaBases, reference: inputs.reference)
        refreshMovies(movieIDs: folded.movieIDs, movieNames: folded.movieNames, moviePosters: inputs.moviePosters,
                      metaBases: inputs.metaBases, reference: inputs.reference)
    }

    /// Pull the SIMKL plan-to-watch list, resolve each entry to a tt id (reusing the proven, persistently cached
    /// `CommunityTrickplay.resolveIMDbID`, exactly as `SIMKLRailsModel` does), and if the seed set changed,
    /// re-fold + rebuild. Throttled to `simklRefreshInterval`. Fully fail-soft: unconfigured / not-signed-in /
    /// flaky network clears the seeds (dropping SIMKL titles from Upcoming) or leaves the last set, never errors.
    private func refreshSIMKLSeeds() {
        guard SIMKLAuth.isConfigured, let sessionID = SIMKLAuth.storedSessionID else {
            handleSIMKLBoundary(nil)
            return
        }
        if simklSeedSessionID != sessionID {
            handleSIMKLBoundary(sessionID)
        }
        if let last = lastSIMKLSeedRefresh, Date().timeIntervalSince(last) < Self.simklRefreshInterval { return }
        guard simklSeedTask == nil else { return }
        lastSIMKLSeedRefresh = Date()
        simklSeedGeneration &+= 1
        let generation = simklSeedGeneration
        simklSeedTask = Task { [weak self] in
            defer { if self?.simklSeedGeneration == generation { self?.simklSeedTask = nil } }
            let resolved: [SIMKLUpcomingSeeds.Seed]
            do {
                resolved = try await Self.resolveSIMKLSeeds(expectedSession: sessionID)
            } catch {
                guard let self,
                      self.simklSeedGeneration == generation,
                      self.simklSeedSessionID == sessionID else { return }
                self.lastSIMKLSeedRefresh = nil
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.simklSeedGeneration == generation,
                  self.simklSeedSessionID == sessionID,
                  SIMKLAuth.storedSessionID == sessionID else { return }
            guard resolved != self.simklSeeds else { return }
            self.simklSeeds = resolved
            self.rebuildAfterSIMKLChange()
        }
    }

    /// Invalidate the old session's seeds, throttle, and resolver generation as soon as the auth boundary
    /// reaches the main actor. Every read also checks the Keychain session synchronously, so the short actor
    /// handoff window is fail closed rather than exposing old-account seeds.
    private func handleSIMKLBoundary(_ sessionID: SIMKLSessionID?) {
        let hadSeeds = !simklSeeds.isEmpty
        simklSeedTask?.cancel()
        simklSeedTask = nil
        simklSeedGeneration &+= 1
        simklSeeds = []
        simklSeedSessionID = sessionID
        lastSIMKLSeedRefresh = nil
        if hadSeeds { rebuildAfterSIMKLChange() }
    }

    /// Re-run the last build with the updated SIMKL seeds (a no-op when no `refreshUpcoming` has run yet).
    private func rebuildAfterSIMKLChange() {
        guard isCurrent, let inputs = lastUpcomingInputs else { return }
        buildUpcoming(from: inputs)
    }

    /// Off-main: fetch the plan-to-watch list and resolve every entry to a tt id. A signed-out account yields an
    /// empty set (so SIMKL titles drop out of Upcoming on disconnect). Mirrors `SIMKLRailsModel.fetch`'s resolve.
    private static func resolveSIMKLSeeds(
        expectedSession sessionID: SIMKLSessionID
    ) async throws -> [SIMKLUpcomingSeeds.Seed] {
        guard SIMKLAuth.storedSessionID == sessionID else {
            throw SIMKLError.sessionChanged
        }
        let entries = try await SIMKLService.shared.planToWatch(expectedSession: sessionID)
        let resolved: [(Int, SIMKLUpcomingSeeds.Seed)] = await withTaskGroup(of: (Int, SIMKLUpcomingSeeds.Seed?).self) { group in
            for (index, entry) in entries.enumerated() {
                group.addTask {
                    if let imdb = entry.imdb, !imdb.isEmpty {
                        return (index, SIMKLUpcomingSeeds.Seed(id: imdb, type: entry.type, name: entry.title))
                    }
                    guard let tmdb = entry.tmdb,
                          let tt = await CommunityTrickplay.resolveIMDbID(rawId: "tmdb:\(tmdb)",
                                                                          seriesHint: entry.type == "series")
                    else { return (index, nil) }
                    return (index, SIMKLUpcomingSeeds.Seed(id: tt, type: entry.type, name: entry.title))
                }
            }
            var out: [(Int, SIMKLUpcomingSeeds.Seed)] = []
            for await (i, seed) in group { if let seed { out.append((i, seed)) } }
            return out
        }
        // Restore list order and de-duplicate on the resolved tt (two entries can resolve to one title).
        guard SIMKLAuth.storedSessionID == sessionID else {
            throw SIMKLError.sessionChanged
        }
        var seen = Set<String>()
        return resolved.sorted { $0.0 < $1.0 }.compactMap { seen.insert($0.1.id).inserted ? $0.1 : nil }
    }
}

// MARK: - UpcomingView (self-contained calendar-style list)

/// The Home shortcut uses the same model as the rail, including the current in-flight sweep.
struct UpcomingCalendarLink: View {
    let model: ReleaseCalendarModel

    var body: some View {
        NavigationLink {
            UpcomingView(model: model, opensMonth: true)
        } label: {
            Label("Calendar", systemImage: "calendar").font(Theme.Typography.label)
                #if os(tvOS)
                .frame(minHeight: 44)
                #endif
        }
        .buttonStyle(ChipButtonStyle())
    }
}

#if !os(tvOS)
/// The system saves a one-off document. There is no Calendar permission, account feed or subscription.
private struct UpcomingFile: FileDocument {
    static let contentType = UTType(filenameExtension: "ics") ?? UTType(exportedAs: "org.vortx.upcoming", conformingTo: .plainText)
    static var readableContentTypes: [UTType] { [contentType] }
    private let data: Data
    private let permitted: @Sendable () -> Bool
    private let valid = OSAllocatedUnfairLock(initialState: true)

    init(data: Data, permitted: @escaping @Sendable () -> Bool) {
        self.data = data
        self.permitted = permitted
    }

    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func revoke() { valid.withLock { $0 = false } }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard permitted(), valid.withLock({ $0 }) else { throw CocoaError(.userCancelled) }
        return FileWrapper(regularFileWithContents: data)
    }
}
#endif

struct UpcomingView: View {
    @ObservedObject var model: ReleaseCalendarModel
    var opensMonth = false
    @EnvironmentObject private var core: CoreBridge
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var profiles: ProfileStore
    @Environment(\.calendar) private var calendar
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var center = EpisodeReminderCenter.shared
    @ObservedObject private var privacy = LiveStationPrivacy.shared
    @State private var span = ReleaseGrid.Span.agenda
    @State private var filter = ReleaseGrid.Filter()
    @State private var showFilters = false
    @State private var day = Date()
    @State private var detail: UpcomingCalendarRow?
    #if !os(tvOS)
    @State private var selected = Set<ReleaseAgenda.Event>()
    @State private var document: UpcomingFile?
    @State private var exporting = false
    @State private var saveFailed = false
    #endif

    private var scope: ReleaseCalendarModel.Scope? { ReleaseCalendarModel.scope(core, account, profiles) }

    private var providerNames: [String: String] {
        guard model.isCurrent, let owner = model.owner, owner == scope else { return [:] }
        let sources = account.addons.filter { $0.providesMeta && owner.bases.contains($0.baseUrl) }
        var names = [String: String]()
        for (index, source) in sources.enumerated() {
            let id = LiveGuideChannel.digest(source.transportUrl)
            let label = ReleaseGrid.caption(source.manifest.name, limit: 64)?.addonDisplayText ?? String(localized: "Add-on")
            names[id] = "\(index + 1) · \(label)"
        }
        return names
    }

    private var pool: [UpcomingCalendarRow] {
        guard model.isCurrent, let owner = model.owner, owner == scope else { return [] }
        let now = Date(), saved = Set(owner.library)
        let membership = LiveStationPrivacy.membership
        var seen = Set<String>()
        let fresh = model.calendarEpisodes.map(UpcomingCalendarRow.init(episode:))
            + model.calendarMovies.map(UpcomingCalendarRow.init(movie:))
        let next = model.visibleEpisodes.map(UpcomingCalendarRow.init(episode:))
            + model.visibleMovies.map(UpcomingCalendarRow.init(movie:))
        return (fresh + next).filter { row in
            (!model.libraryOnly || saved.contains([row.type, row.metaId])) &&
                !membership.withholds(row.metaId, provider: row.coverage.provider) &&
                row.media.episodeID.map { !membership.withholds($0, provider: row.coverage.provider) } != false &&
                row.date >= calendar.startOfDay(for: now) && seen.insert(row.id).inserted
        }.sorted { ($0.date, $0.id) < ($1.date, $1.id) }
    }

    private var rows: [UpcomingCalendarRow] { pool.filter { filter.includes($0.coverage) } }

    var body: some View {
        let all = pool
        let providers = providerNames
        let releases = all.filter { filter.includes($0.coverage) }
        let sections = Dictionary(grouping: releases) { calendar.startOfDay(for: $0.date) }
        let dates = sections.keys.sorted()
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                if scope == nil {
                    Text("Upcoming is unavailable for this profile.")
                } else {
                    controls(all, providers: providers)
                    #if os(tvOS)
                    if let scope { UpcomingEpisodeReminder(scope: scope) }
                    #endif
                    if span != .agenda { grid(days: Set(dates)) }
                    #if !os(tvOS)
                    if releases.contains(where: { $0.date > Date() }) { exportControls }
                    #endif
                    if dates.isEmpty && !all.isEmpty {
                        Text("No releases match these filters.")
                    } else if dates.isEmpty && scope?.bases.isEmpty == true {
                        Text("Install a metadata add-on to see release dates.")
                    } else if dates.isEmpty {
                        Text("Nothing upcoming").font(Theme.Typography.sectionTitle)
                        Text("Add a series or movie to your library to see its next release in the coming 45 days.")
                    } else if span != .agenda && sections[calendar.startOfDay(for: day)] == nil {
                        Text("No releases on this day.")
                    }
                    ForEach(dates.filter { span == .agenda || calendar.isDate($0, inSameDayAs: day) }, id: \.self) { date in
                        Text(date, format: .dateTime.weekday(.wide).month(.wide).day())
                            .font(.headline)
                        ForEach(sections[date] ?? []) { row in calendarRow(row, providers: providers) }
                    }
                }
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.md)
        }
        .navigationTitle("Upcoming")
        #if os(macOS)
        .macBackAffordance(reservingSpace: true)
        #endif
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onAppear { reload() }
        .onValueChange(of: scope) { _ in reload() }
        .onValueChange(of: phase) { if $0 == .active { refresh() } }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            retireSelection()
            day = max(day, calendar.startOfDay(for: Date()))
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: LibraryAutoAdd.watchlistChangedNote)) { _ in
            retireSelection()
            refresh()
        }
        .onValueChange(of: all.map(\.coverage)) { filter.reconcile($0) }
        .onValueChange(of: filter) { _ in
            retireSelection()
            if let first = rows.first, !rows.contains(where: { calendar.isDate($0.date, inSameDayAs: day) }) {
                day = first.date
            }
        }
        .onValueChange(of: releases) { before, after in
            if before.isEmpty, let first = after.first { day = first.date }
            if let detail, !after.contains(detail) { self.detail = nil }
            #if !os(tvOS)
            if before.filter({ selected.contains($0.event) }) != after.filter({ selected.contains($0.event) }) {
                retireSelection()
            }
            #endif
        }
        .sheet(item: $detail) { row in
            if model.isCurrent, rows.contains(row) {
                NavigationStack {
                    #if os(tvOS)
                    DetailView(type: row.type, id: row.metaId)
                    #else
                    iOSDetailView(id: row.metaId, type: row.type, title: row.title)
                    #endif
                }
            }
        }
        #if !os(tvOS)
        .fileExporter(isPresented: $exporting, document: document, contentType: UpcomingFile.contentType,
                      defaultFilename: "VortX Upcoming.ics") { result in
            if case .failure = result { saveFailed = true }
            retireSelection()
        }
        .alert("Could not save the calendar", isPresented: $saveFailed) { Button("OK") {} }
        .onDisappear { retireSelection() }
        #endif
    }

    private func refresh() {
        model.refreshUpcoming(core: core, account: account, profiles: profiles)
    }

    private func reload() {
        retireSelection()
        detail = nil
        refresh()
        guard let owner = model.owner else { return }
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: "vortx.episodeReminders.grid." + owner.profileKey)
            .flatMap(ReleaseGrid.Span.init(rawValue:))
        let legacy: ReleaseGrid.Span = defaults.bool(forKey: "vortx.releaseMonth." + owner.profileKey) ? .month : .agenda
        span = opensMonth && previous != .week ? .month : (previous ?? legacy)
        filter = .init()
        showFilters = false
        day = pool.first?.date ?? Date()
    }

    private func retireSelection() {
        #if !os(tvOS)
        document?.revoke()
        document = nil
        exporting = false
        selected.removeAll()
        #endif
    }

    private func controls(_ pool: [UpcomingCalendarRow], providers: [String: String]) -> some View {
        let coverage = pool.map(\.coverage)
        let kinds = ReleaseGrid.Kind.allCases.filter { kind in coverage.contains { $0.matches(kind) } }
        let sources = Set(coverage.compactMap(\.provider)).sorted { (providers[$0] ?? "") < (providers[$1] ?? "") }
        let regions = Set(coverage.compactMap(\.region)).sorted()
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.xs) {
                    pageButton(.week, title: "Week", symbol: "calendar.day.timeline.left")
                    pageButton(.month, title: "Month", symbol: "calendar")
                    pageButton(.agenda, title: "Agenda", symbol: "list.bullet")
                    Button { showFilters.toggle() } label: {
                        Label("Filters", systemImage: "line.3.horizontal.decrease.circle")
                    }
                    .buttonStyle(ChipButtonStyle(selected: showFilters || filter != .init() || model.libraryOnly))
                    .accessibilityValue(showFilters ? Text("Expanded") : Text("Collapsed"))
                }
                .padding(.vertical, Theme.Space.xs)
            }
            #if !os(iOS)
            .focusSection()
            #endif
            if showFilters, let owner = model.owner, owner == scope {
                choices("Release type", values: kinds, selection: $filter.kind) { $0.label }
                choices("Metadata provider", values: sources, selection: $filter.provider) { providers[$0] ?? "" }
                choices("Release region", values: regions, selection: $filter.region) {
                    Locale.current.localizedString(forRegionCode: $0) ?? $0
                }
                Toggle("Library only", isOn: Binding(get: { model.libraryOnly }, set: { value in
                    guard model.isCurrent, owner == model.owner else { return }
                    retireSelection()
                    model.setLibraryOnly(value, for: owner)
                }))
                .tint(Theme.Palette.accent)
                #if os(tvOS)
                .toggleStyle(.switch)
                #endif
                if center.owns(owner), owner.registry != nil {
                    Toggle("Show verified HD and 4K", isOn: Binding(get: { center.qualityConsent != nil }, set: { value in
                        guard model.isCurrent, owner == model.owner else { return }
                        center.setQuality(value, for: owner)
                    }))
                    .tint(Theme.Palette.accent)
                    #if os(tvOS)
                    .toggleStyle(.switch)
                    #endif
                    Text("Show a badge when playback on this device confirms the resolution. No searches or notifications.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                }
            }
            if filter != .init() {
                Button { filter = .init() } label: { Label("Clear release filters", systemImage: "xmark") }
                    .buttonStyle(ChipButtonStyle())
            }
        }
    }

    private func pageButton(_ value: ReleaseGrid.Span, title: LocalizedStringKey, symbol: String) -> some View {
        Button {
            guard model.isCurrent, let owner = model.owner, owner == scope else { return }
            span = value
            UserDefaults.standard.set(value.rawValue, forKey: "vortx.episodeReminders.grid." + owner.profileKey)
        } label: { Label(title, systemImage: symbol) }
        .buttonStyle(ChipButtonStyle(selected: span == value))
        .accessibilityAddTraits(span == value ? .isSelected : [])
    }

    @ViewBuilder private func choices<Item: Hashable>(_ title: LocalizedStringKey, values: [Item],
                                                       selection: Binding<Item?>, label: @escaping (Item) -> String) -> some View {
        if !values.isEmpty {
            Text(title).font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.xs) {
                    Button("All") { selection.wrappedValue = nil }
                        .buttonStyle(ChipButtonStyle(selected: selection.wrappedValue == nil))
                        .accessibilityHint(Text(title))
                        .accessibilityAddTraits(selection.wrappedValue == nil ? .isSelected : [])
                    ForEach(values, id: \.self) { value in
                        Button { selection.wrappedValue = value } label: { Text(verbatim: label(value)) }
                            .buttonStyle(ChipButtonStyle(selected: selection.wrappedValue == value))
                            .accessibilityHint(Text(title))
                            .accessibilityAddTraits(selection.wrappedValue == value ? .isSelected : [])
                    }
                }.padding(.vertical, Theme.Space.xs)
            }
            #if !os(iOS)
            .focusSection()
            #endif
        }
    }

    private func grid(days: Set<Date>) -> some View {
        let weekly = span == .week
        let week = ReleaseGrid.week(containing: day, calendar: calendar)
        let cells: [Date?] = weekly ? week.map(Optional.some) : ReleaseAgenda.month(containing: day, calendar: calendar)
        let weekdays = calendar.veryShortStandaloneWeekdaySymbols
        let start = shift(0)
        let next = shift(1)
        let now = Date()
        let end = ReleaseAgenda.horizon(from: now, calendar: calendar)
        return VStack(spacing: Theme.Space.xs) {
            HStack {
                Button { changePage(-1, days: days) } label: {
                    Image(systemName: "chevron.backward").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(weekly ? Text("Previous week") : Text("Previous month"))
                .disabled(start <= now)
                Spacer()
                if weekly, let first = week.first, let last = week.last {
                    Text(first..<last, format: .interval.month(.abbreviated).day().year())
                        .font(Theme.Typography.cardTitle)
                } else {
                    Text(day, format: .dateTime.month(.wide).year()).font(Theme.Typography.sectionTitle)
                }
                Spacer()
                Button { changePage(1, days: days) } label: {
                    Image(systemName: "chevron.forward").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(weekly ? Text("Next week") : Text("Next month"))
                .disabled(next >= end)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 7), spacing: Theme.Space.xs) {
                ForEach(0..<7, id: \.self) { index in
                    Text(weekdays[(calendar.firstWeekday - 1 + index) % 7])
                        .foregroundStyle(Theme.Palette.textSecondary).accessibilityHidden(true)
                }
                ForEach(cells.indices, id: \.self) { index in
                    if let date = cells[index] {
                        let chosen = calendar.isDate(date, inSameDayAs: day)
                        Button { day = date } label: {
                            VStack(spacing: 2) {
                                Text(date, format: .dateTime.day()).lineLimit(1)
                                    .foregroundStyle(chosen ? Theme.Palette.onAccent : Theme.Palette.textPrimary)
                                Circle().fill(chosen ? Theme.Palette.onAccent : Theme.Palette.accent).frame(width: 6, height: 6)
                                    .opacity(days.contains(date) ? 1 : 0)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .vortxGlassActive(chosen, in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
                            .contentShape(Rectangle())
                        }
                        #if os(tvOS)
                        .vortxCardButton(radius: Theme.Radius.chip)
                        #else
                        .buttonStyle(.plain)
                        #endif
                        .disabled(date < calendar.startOfDay(for: now) || date >= end)
                        .accessibilityLabel(Text(date, format: .dateTime.weekday(.wide).month(.wide).day()))
                        .accessibilityValue(days.contains(date) ? Text("Releases") : Text("No releases"))
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                    } else { Color.clear.frame(height: 1) }
                }
            }
            #if !os(iOS)
            .focusSection()
            #endif
            Button("Today") { day = now }
                .buttonStyle(ChipButtonStyle(selected: calendar.isDate(day, inSameDayAs: now)))
        }
    }

    private func shift(_ count: Int) -> Date {
        span == .week ? ReleaseGrid.shift(day, weeks: count, calendar: calendar)
            : ReleaseAgenda.shift(day, months: count, calendar: calendar)
    }

    private func changePage(_ offset: Int, days: Set<Date>) {
        let first = max(shift(offset), calendar.startOfDay(for: Date()))
        let end = shift(offset + 1)
        day = days.filter { $0 >= first && $0 < end }.min() ?? first
    }

    @ViewBuilder private func calendarRow(_ row: UpcomingCalendarRow, providers: [String: String]) -> some View {
        if let owner = model.owner {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                HStack {
                    UpcomingCalendarRowView(row: row, provider: row.coverage.provider.flatMap { providers[$0] }) { _, _ in
                        guard current(row, owner) else { return }
                        detail = row
                    }
                    .posterTitleMenu(type: row.type, id: row.metaId, title: row.title)
                    .posterTrailerWhile { detail == nil && current(row, owner) }
                    #if !os(tvOS)
                    if row.date > Date() {
                        Button {
                            guard row.date > Date(), current(row, owner) else { return }
                            if !selected.insert(row.event).inserted { selected.remove(row.event) }
                        } label: {
                            Image(systemName: selected.contains(row.event) ? "checkmark.circle.fill" : "circle")
                                .font(.title2).frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Select \(row.title.addonDisplayText) for export")
                        .accessibilityAddTraits(selected.contains(row.event) ? .isSelected : [])
                    }
                    #endif
                }
                if row.verifiedIdentity, let provider = row.coverage.provider, providers[provider] != nil {
                    if center.owns(owner) {
                        releaseReminder(row, owner)
                        if row.media.global { ReleaseQualityBadge(media: row.media, owner: owner) }
                    }
                    ReleaseProgrammeLinks(media: row.media, provider: provider, date: row.date) {
                        current(row, owner)
                    }
                }
            }
        }
    }

    private func current(_ row: UpcomingCalendarRow, _ owner: ReleaseCalendarModel.Scope) -> Bool {
        model.owner == owner && model.isCurrent && rows.contains(row)
    }

    @ViewBuilder private func releaseReminder(_ row: UpcomingCalendarRow, _ owner: ReleaseCalendarModel.Scope) -> some View {
        if let plan = center.plan, let slot = row.slot(owner: owner), slot.fire > Date(),
           slot.movie == true ? center.eligibleMovies.contains(slot.series) : model.visibleEpisodes.contains(where: {
               $0.seriesId == row.metaId && $0.video.id == row.media.episodeID && $0.stamp == row.event.stamp
           }) {
            let on = plan.follows(slot.series, saved: center.saved.contains(slot.series))
            if plan.enabled && (center.permitsScheduling || on) {
                Button {
                    guard current(row, owner), center.owns(owner), center.plan == plan, slot.fire > Date() else { return }
                    center.setRelease(slot, following: !on, for: owner)
                } label: {
                    if slot.movie == true {
                        if on { Label("Cancel movie reminder", systemImage: "bell.slash") }
                        else { Label("Remind me", systemImage: "bell") }
                    } else {
                        if on { Label("Mute series", systemImage: "bell.slash") }
                        else { Label("Follow series", systemImage: "bell") }
                    }
                }
                .buttonStyle(ChipButtonStyle(selected: on))
                .accessibilityHint(Text(verbatim: row.title.addonDisplayText))
                .accessibilityValue(on ? Text("On") : Text("Off"))
                if on && plan.isQuiet(slot.fire, calendar: calendar) {
                    Text("Skipped during quiet hours.").font(Theme.Typography.label)
                } else if on && !center.permitsScheduling {
                    Text("Check new episode alerts in Settings").font(Theme.Typography.label)
                } else if on && !plan.admitted(saved: center.saved, now: Date(), calendar: calendar).contains(slot) {
                    Text("Outside your current reminder limit.").font(Theme.Typography.label)
                } else if on && center.failed {
                    Text("Some reminders couldn’t be scheduled. Check notification settings and try again.")
                        .font(Theme.Typography.label)
                }
            } else {
                Text("Check new episode alerts in Settings").font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
        }
    }

    #if !os(tvOS)
    private var exportControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { saveSelection() } label: {
                Label("Export selected (\(selected.count))", systemImage: "square.and.arrow.up")
            }
            .disabled(selected.isEmpty)
            Text("Select releases to save a one-time .ics file. Imported dates won’t update automatically.")
                .font(.footnote).foregroundStyle(Theme.Palette.textSecondary)
        }
    }

    private func saveSelection() {
        guard let owner = model.owner, owner == scope,
              let capability = core.captureNativePlaybackReadCapability(owner.target) else { retireSelection(); return }
        let events = rows.map(\.event)
        let now = Date()
        guard selected.isSubset(of: Set(events)),
              let data = ReleaseAgenda.export(events, selected: Set(selected.map(\.id)), authorised: model.isCurrent,
                                              now: now, calendar: calendar),
              let first = events.filter({ selected.contains($0) }).map({ $0.stamp.date(in: calendar) }).min()
        else { retireSelection(); return }
        let session = SIMKLAuth.storedSessionID
        let libraryOnly = model.libraryOnly
        let filterKey = ReleaseAgenda.libraryKey(owner.profileKey)
        document = UpcomingFile(data: data) {
            UserDefaults.standard.bool(forKey: filterKey) == libraryOnly
                && capability.isCurrent() && !ProfileStore.activeIsKids() && SIMKLAuth.storedSessionID == session
                && Date() < first && TimeZone.current.identifier == owner.zone
        }
        exporting = true
    }
    #endif
}

/// One flattened calendar row (an episode air date or a movie release date), carrying everything a row needs
/// pre-derived so the list body stays a pure render. `posterFallback` is the add-on art (episode still / movie
/// poster) the `PosterArtwork`-by-id resolution falls back to.
private struct UpcomingCalendarRow: Identifiable, Equatable {
    let coverage: ReleaseGrid.Coverage
    let verifiedIdentity: Bool
    let media: LiveReleaseReference

    func slot(owner: ReleaseCalendarModel.Scope) -> EpisodeReminders.Slot? {
        guard case .instant(let date) = event.stamp, !metaId.isEmpty else { return nil }
        if let episodeID = media.episodeID {
            guard !episodeID.isEmpty else { return nil }
            return .init(owner: owner.profileKey, seriesID: metaId, episodeID: episodeID, fire: date)
        }
        return .init(owner: owner.profileKey, movieID: metaId, fire: date)
    }

    var id: String { event.id }
    let event: ReleaseAgenda.Event
    let metaId: String
    let type: String        // "series" | "movie", passed straight to onSelect / DetailView routing
    let title: String
    let subtitle: String
    let date: Date
    let posterFallback: String?

    init(episode e: ReleaseCalendarModel.UpcomingEpisode) {
        coverage = e.coverage
        verifiedIdentity = e.verifiedIdentity
        media = LiveReleaseReference(titleID: e.seriesId, episodeID: e.video.id)
        let coordinates = e.video.episode.map { "S" + (e.video.season.map(String.init) ?? "?") + "E" + String($0) }
        event = .init(kind: "series", titleID: e.seriesId, episodeID: coordinates ?? e.video.id,
                      title: e.seriesName, stamp: e.stamp, episodeLabel: coordinates)
        metaId = e.seriesId
        type = "series"
        title = e.seriesName.isEmpty ? "Untitled" : e.seriesName
        subtitle = e.episodeLabel
        date = e.airDate
        posterFallback = e.video.thumbnail
    }

    init(movie m: ReleaseCalendarModel.UpcomingMovie) {
        coverage = m.coverage
        verifiedIdentity = m.coverage.provider != nil
        media = LiveReleaseReference(titleID: m.id, episodeID: nil)
        event = .init(kind: "movie", titleID: m.id, episodeID: nil, title: m.name, stamp: m.stamp)
        metaId = m.id
        type = "movie"
        title = m.name.isEmpty ? "Untitled" : m.name
        subtitle = String(localized: "Movie")
        date = m.releaseDate
        posterFallback = m.poster
    }
}

/// One calendar row: a small poster, the title + what/when caption, and the date. The whole row is a button
/// that hands (id, type) back to the host so it can push the right `DetailView`. `.plain` so the shared row
/// keeps no per-platform focus/press chrome; a wiring pass adds any tvOS focus polish where it places the view.
private struct UpcomingCalendarRowView: View {
    let row: UpcomingCalendarRow
    let provider: String?
    let onSelect: (String, String) -> Void
    @AppStorage("vortx.detail.spoilerSafe") private var spoilerSafe = true

    private var metadata: String {
        let region = row.coverage.region.map { Locale.current.localizedString(forRegionCode: $0) ?? $0 }
        let kind = row.coverage.kind == .movie || row.coverage.kind == .episode ? nil : row.coverage.kind.label
        return [kind, provider, region].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        Button { onSelect(row.metaId, row.type) } label: {
            HStack(spacing: Theme.Space.md) {
                UpcomingPosterThumb(id: row.metaId, fallback: row.posterFallback)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: row.title.addonDisplayText)
                        .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Text(verbatim: row.subtitle.addonDisplayText).lineLimit(1)
                        if case .day = row.event.stamp { Text("All day") }
                        else { Text(verbatim: LiveGuideTimeline.label(row.date)) }
                    }
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    if !metadata.isEmpty {
                        Text(verbatim: metadata).font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.accent).lineLimit(2)
                    }
                    if let description = row.coverage.description, row.type == "movie" || !spoilerSafe {
                        Text(verbatim: description.addonDisplayParagraph).font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textSecondary).lineLimit(3)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, Theme.Space.xs)
            .contentShape(Rectangle())
        }
        // tvOS: `.plain` left the system focus platter on over this calendar row.
        .vortxCardButton()
    }
}

/// A small 2:3 poster for a calendar row, resolved by id through the shared `PosterArtwork` / `PosterImageLoader`
/// path (same art source + cache as every rail), with a warm-cache peek and a `.task(id:)` load so a revisit
/// never flashes blank, and a film-glyph placeholder while it loads / when no art resolves. Cross-platform image
/// bridge mirrors `AddonLogoIcon`.
private struct UpcomingPosterThumb: View {
    let id: String
    let fallback: String?
    @State private var image: VXPosterImage?

    private static let width: CGFloat = 44
    private static let height: CGFloat = 66

    private var url: String? { PosterArtwork.poster(id: id, fallback: fallback) }
    private var warmCache: VXPosterImage? {
        guard let url, let parsed = URL(string: url) else { return nil }
        return PosterImageLoader.cached(parsed, maxPixel: 132)
    }

    var body: some View {
        Group {
            if let img = image ?? warmCache {
                imageView(img).resizable().scaledToFill()
            } else {
                Rectangle().fill(Theme.Palette.surface2)
                    .overlay(Image(systemName: "film").foregroundStyle(Theme.Palette.textTertiary))
            }
        }
        .frame(width: Self.width, height: Self.height)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
        .task(id: url) {
            guard image == nil, let url, !url.isEmpty else { return }
            // 132px = 44pt @3x: only the on-card size ever sits in memory, never a full-res poster.
            if let img = await PosterImageLoader.load(url, maxPixel: 132) { image = img }
        }
    }

    private func imageView(_ img: VXPosterImage) -> Image {
        #if canImport(UIKit)
        Image(uiImage: img)
        #else
        Image(nsImage: img)
        #endif
    }
}
