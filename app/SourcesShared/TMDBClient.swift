import CryptoKit
import Foundation

/// TMDB v3 metadata and public catalogs. Recommendations use IMDb ids to match the engine's metas.
/// Public catalog requests can recover through the VortX edge when a custom TMDB key is configured.
enum TMDBClient {
    private static let host = "https://api.themoviedb.org/3"

    /// Verified previews recommended for the given IMDb id. `type` is the stremio type ("movie" or "series").
    /// Recommendations whose ORIGIN/language matches the source are surfaced first, so a Korean drama
    /// suggests Korean, a Bollywood film suggests Bollywood, not just same-genre Hollywood.
    static func recommendations(imdbID: String, type: String,
                                current: @escaping @MainActor @Sendable () -> Bool,
                                preview: @escaping @Sendable (String) async -> MetaPreview?) async -> [MetaPreview] {
        guard HomeProjection.identity(type: type, id: imdbID) != nil, !Task.isCancelled,
              await current() else { return [] }
        let key = ApiKeys.effectiveTMDBKey()
        let media = (type == "series") ? "tv" : "movie"
        guard let found = await get("/find/\(imdbID)?external_source=imdb_id&api_key=\(key)", current: current),
              let matches = found[media == "tv" ? "tv_results" : "movie_results"] as? [[String: Any]],
              matches.count == 1, let first = matches.first,
              first["media_type"] == nil || first["media_type"] as? String == media,
              let tmdbID = HomeProjection.providerID(first["id"]), !Task.isCancelled, await current()
        else { return [] }
        let srcLang = first["original_language"] as? String
        guard let recs = await get("/\(media)/\(tmdbID)/recommendations?api_key=\(key)", current: current),
              let results = recs["results"] as? [[String: Any]] else { return [] }
        // Stable sort: same-original-language first, otherwise keep TMDB's popularity order.
        let ranked = results.enumerated().sorted { a, b in
            let am = ((a.element["original_language"] as? String) == srcLang) ? 0 : 1
            let bm = ((b.element["original_language"] as? String) == srcLang) ? 0 : 1
            return am != bm ? am < bm : a.offset < b.offset
        }.map { $0.element }
        var seen = Set<Int>()
        let ids = ranked.filter {
            $0["adult"] as? Bool != true && ($0["media_type"] == nil || $0["media_type"] as? String == media)
        }.compactMap { HomeProjection.providerID($0["id"]) }.prefix(12)
            .filter { seen.insert($0).inserted }
        // Each verified ID can start its preview immediately. A later result may be an
        // earlier-ranked alias of the same IMDb title, so retain its best slot.
        enum Step: Sendable {
            case resolved(Int, String)
            case ready(MetaPreview)
        }
        return await withTaskGroup(of: Step?.self) { group in
            for (slot, id) in ids.enumerated() {
                group.addTask {
                    guard !Task.isCancelled, await current(),
                          let ext = await get("/\(media)/\(id)/external_ids?api_key=\(key)", current: current),
                          HomeProjection.providerID(ext["id"]) == id,
                          let imdb = ext["imdb_id"] as? String,
                          HomeProjection.identity(type: type, id: imdb) != nil else { return nil }
                    return .resolved(slot, imdb)
                }
            }
            var slots: [String: Int] = [:]
            var cards: [String: MetaPreview] = [:]
            while let result = await group.next() {
                guard !Task.isCancelled, await current() else { group.cancelAll(); return [] }
                guard let result else { continue }
                switch result {
                case let .resolved(slot, imdb):
                    if let earlier = slots[imdb] {
                        slots[imdb] = min(earlier, slot)
                        continue
                    }
                    slots[imdb] = slot
                    group.addTask {
                        guard !Task.isCancelled, await current(), let card = await preview(imdb),
                              card.id == imdb, card.type == type else { return nil }
                        return .ready(card)
                    }
                case .ready(let card):
                    cards[card.id] = card
                }
            }
            guard !Task.isCancelled, await current() else { return [] }
            return slots.sorted { $0.value < $1.value }.compactMap { cards[$0.key] }
        }
    }

    /// Resolve an IMDb `tt...` id to its numeric TMDB id, via TMDB `/find`. `type` is the stremio type
    /// ("movie" or "series"). Requires the effective TMDB key; nil on no result / any transient error. Used by
    /// the community JS provider runtime, which keys on a numeric TMDB id (VortX keys everything else on IMDb).
    static func tmdbNumericID(imdbID: String, type: String) async -> Int? {
        await numericCatalogMatch(imdbID: imdbID, type: type)?.id
    }

    private static func numericCatalogMatch(imdbID: String, type: String) async -> (id: Int, verified: Bool)? {
        guard imdbID.hasPrefix("tt") else { return nil }
        let key = ApiKeys.effectiveTMDBKey()
        let media = (type == "series") ? "tv" : "movie"
        guard let found = await get("/find/\(imdbID)?external_source=imdb_id&api_key=\(key)") else { return nil }
        // Prefer the requested media bucket; fall back to the other so a mis-typed page still resolves.
        let buckets = media == "tv" ? ["tv_results", "movie_results"] : ["movie_results", "tv_results"]
        for bucket in buckets {
            if let matches = found[bucket] as? [[String: Any]], let first = matches.first, let id = first["id"] as? Int {
                // An ambiguous match or cross-media fallback is suitable only for the existing artwork path.
                let verified = bucket == buckets[0] && matches.count == 1 && HomeProjection.providerID(first["id"]) == id
                    && (first["media_type"] == nil || first["media_type"] as? String == media)
                return (id, verified)
            }
        }
        return nil
    }

    /// A streaming/rent/buy provider a title is available on, for the "Where to watch" row.
    struct WatchProvider: Identifiable, Hashable {
        let name: String
        let logoURL: String?
        var id: String { name }
    }

    /// Legal streaming availability for a title in the viewer's region, from TMDB's watch/providers
    /// (JustWatch data). `link` is the JustWatch page for the title. Nil when there's no TMDB key, the
    /// id is not an IMDb id, or nothing is listed for the region. Streaming (flatrate) is listed first.
    struct WatchAvailability {
        let link: String?
        let providers: [WatchProvider]
    }

    /// The region used for all TMDB region-scoped calls (watch providers, discover watch_region, release
    /// dates). Honors the user's Discover region OVERRIDE first (Settings), else the device region, else US.
    /// Reading the override here means every hub content path picks up the preference with no signature churn.
    static var deviceRegion: String {
        CatalogPrefsStore.regionOverride() ?? (Locale.current.region?.identifier ?? "US")
    }

    static func watchProviders(imdbID: String, type: String, region: String = TMDBClient.deviceRegion) async -> WatchAvailability? {
        guard imdbID.hasPrefix("tt") else { return nil }
        let key = ApiKeys.effectiveTMDBKey()
        let media = (type == "series") ? "tv" : "movie"
        guard let found = await get("/find/\(imdbID)?external_source=imdb_id&api_key=\(key)"),
              let first = (found[media == "tv" ? "tv_results" : "movie_results"] as? [[String: Any]])?.first,
              let tmdbID = first["id"] as? Int,
              let prov = await get("/\(media)/\(tmdbID)/watch/providers?api_key=\(key)"),
              let results = prov["results"] as? [String: Any],
              let here = results[region] as? [String: Any] else { return nil }
        let link = here["link"] as? String
        func read(_ bucket: String) -> [WatchProvider] {
            ((here[bucket] as? [[String: Any]]) ?? [])
                .sorted { ($0["display_priority"] as? Int ?? 99) < ($1["display_priority"] as? Int ?? 99) }
                .compactMap { p in
                    guard let name = p["provider_name"] as? String else { return nil }
                    let logo = (p["logo_path"] as? String).map { "https://image.tmdb.org/t/p/w92\($0)" }
                    return WatchProvider(name: name, logoURL: logo)
                }
        }
        // Streaming first, then rent, then buy; dedupe by provider name.
        var seen = Set<String>()
        let merged = (read("flatrate") + read("rent") + read("buy")).filter { seen.insert($0.name).inserted }
        guard !merged.isEmpty else { return nil }
        return WatchAvailability(link: link, providers: merged)
    }

    /// The official YouTube trailer id for a title from TMDB's /videos (the source Stremio trailer add-ons
    /// use). Accepts an IMDb id (tt...) via /find or a `tmdb:[type:]id`. Requires a TMDB key; nil on no key,
    /// no match, or no trailer.
    ///
    /// LANGUAGE PICK (`preferredLanguages`, ISO-639-1 codes in priority order, e.g. ["pt", "en"]): TMDB tags
    /// each video with an `iso_639_1` language. For the WITH-SOUND "watch trailer" action we prefer a trailer
    /// whose language matches the user's preferred language, then the title's ORIGINAL language, then English,
    /// then the first/most-popular official Trailer. Within each language band an official Trailer beats a
    /// non-official one, which beats a Teaser/Clip. Pass `[]` (the default) to keep the old
    /// language-agnostic pick; the AMBIENT muted hero clip does not use this, so its behavior is unchanged.
    static func trailerYouTubeID(metaID: String, type: String, preferredLanguages: [String] = []) async -> String? {
        let key = ApiKeys.effectiveTMDBKey()
        let media = (type == "series") ? "tv" : "movie"
        var tmdbID: Int?
        var originalLanguage: String?
        if metaID.hasPrefix("tt") {
            guard let found = await get("/find/\(metaID)?external_source=imdb_id&api_key=\(key)"),
                  let first = (found[media == "tv" ? "tv_results" : "movie_results"] as? [[String: Any]])?.first else { return nil }
            tmdbID = first["id"] as? Int
            originalLanguage = (first["original_language"] as? String)?.lowercased()
        } else if metaID.hasPrefix("tmdb:") {
            tmdbID = metaID.split(separator: ":").last.flatMap { Int($0) }
        }
        guard let id = tmdbID,
              let vids = await get("/\(media)/\(id)/videos?api_key=\(key)"),
              let results = vids["results"] as? [[String: Any]] else { return nil }
        let youtube = results.filter { ($0["site"] as? String)?.lowercased() == "youtube" && $0["key"] is String }
        return pickTrailerKey(from: youtube, preferredLanguages: preferredLanguages, originalLanguage: originalLanguage).key
    }

    /// A picked trailer id plus whether it matched one of the caller's PREFERRED languages (vs. falling back to
    /// original-language / English / first). Callers that only want to OVERRIDE a default trailer when the pick
    /// is a genuine localized hit key on `matchedPreferred`.
    struct TrailerPick { let key: String?; let matchedPreferred: Bool }

    /// Language-preferred trailer id from TMDB /videos, returning whether the match was a real preferred-language
    /// hit. Same resolution as `trailerYouTubeID` but surfaces `matchedPreferred` so the WITH-SOUND action can
    /// decide whether the localized pick is worth preferring over the default (/clip mp4) path.
    static func preferredTrailerPick(metaID: String, type: String, preferredLanguages: [String]) async -> TrailerPick {
        let key = ApiKeys.effectiveTMDBKey()
        let media = (type == "series") ? "tv" : "movie"
        var tmdbID: Int?
        var originalLanguage: String?
        if metaID.hasPrefix("tt") {
            guard let found = await get("/find/\(metaID)?external_source=imdb_id&api_key=\(key)"),
                  let first = (found[media == "tv" ? "tv_results" : "movie_results"] as? [[String: Any]])?.first else { return TrailerPick(key: nil, matchedPreferred: false) }
            tmdbID = first["id"] as? Int
            originalLanguage = (first["original_language"] as? String)?.lowercased()
        } else if metaID.hasPrefix("tmdb:") {
            tmdbID = metaID.split(separator: ":").last.flatMap { Int($0) }
        }
        guard let id = tmdbID,
              let vids = await get("/\(media)/\(id)/videos?api_key=\(key)"),
              let results = vids["results"] as? [[String: Any]] else { return TrailerPick(key: nil, matchedPreferred: false) }
        let youtube = results.filter { ($0["site"] as? String)?.lowercased() == "youtube" && $0["key"] is String }
        return pickTrailerKey(from: youtube, preferredLanguages: preferredLanguages, originalLanguage: originalLanguage)
    }

    /// Choose a YouTube video `key` from TMDB /videos results by LANGUAGE then KIND. Language bands, in order:
    /// each of `preferredLanguages` (ISO-639-1), the title's `originalLanguage`, English, then any language.
    /// Within a band: an official Trailer, then any Trailer, then a Teaser/Clip, HD before smaller.
    /// This is the single place the "prefer the localized trailer" policy lives, so every caller (the language
    /// pick + the language-agnostic default when `preferredLanguages` is empty) gets a consistent, fail-soft
    /// result. `key` is nil when the
    /// list has no usable YouTube video; `matchedPreferred` is true only when the chosen video was in one of
    /// `preferredLanguages` (not an original-language / English / any fallback), so a caller can decide whether
    /// the pick is a genuine localized hit worth overriding a default trailer.
    static func pickTrailerKey(from youtube: [[String: Any]], preferredLanguages: [String], originalLanguage: String?) -> TrailerPick {
        func lang(_ v: [String: Any]) -> String { ((v["iso_639_1"] as? String) ?? "").lowercased() }
        func kindRank(_ v: [String: Any]) -> Int {
            let t = (v["type"] as? String) ?? ""
            let official = (v["official"] as? Bool) == true
            if t == "Trailer", official { return 0 }
            if t == "Trailer" { return 1 }
            if t == "Teaser" || t == "Clip" { return 2 }
            return 3
        }
        // Within one kind, a video TMDB lists below HD comes second. An unlisted size is not held against it.
        func rank(_ v: [String: Any]) -> (Int, Int) { (kindRank(v), (v["size"] as? Int ?? 720) < 720 ? 1 : 0) }
        // Best (lowest-kind-rank) YouTube video whose language is in `codes`; nil if none match.
        func best(in codes: [String]) -> String? {
            let set = Set(codes.filter { !$0.isEmpty })
            guard !set.isEmpty else { return nil }
            return youtube.filter { set.contains(lang($0)) }
                .min { rank($0) < rank($1) }
                .flatMap { $0["key"] as? String }
        }
        // Preferred language(s) first (a genuine localized hit), then the title's original language, then English.
        for code in preferredLanguages where !code.isEmpty {
            if let k = best(in: [code]) { return TrailerPick(key: k, matchedPreferred: true) }
        }
        if let orig = originalLanguage, let k = best(in: [orig]) { return TrailerPick(key: k, matchedPreferred: false) }
        if let k = best(in: ["en"]) { return TrailerPick(key: k, matchedPreferred: false) }
        // No language matched: fall back to the best video regardless of language (old behavior).
        let k = youtube.min { rank($0) < rank($1) }.flatMap { $0["key"] as? String }
        return TrailerPick(key: k, matchedPreferred: false)
    }

    /// The `stremiox.trailerLanguage` explicit picker value (D11), if the user set one in Settings. Empty /
    /// absent means "follow the app UI language" (the default), which `preferredTrailerLanguages` already
    /// applies via `AppLanguage.current`. When set, it is the HIGHEST-priority trailer language so the pick
    /// honors the user's explicit choice over the UI language / audio / device order. Shared with the trailer
    /// URL builders so the `/yt?lang=` hint matches the id the app selected.
    static var trailerLanguageOverride: String? {
        let v = UserDefaults.standard.string(forKey: "stremiox.trailerLanguage")
        return (v?.isEmpty ?? true) ? nil : v
    }

    /// The user's preferred trailer languages as ISO-639-1 codes, in priority order: the explicit
    /// `stremiox.trailerLanguage` picker first (D11) when set, then the pinned app UI language (reduced to its
    /// base language code, so "pt-BR" -> "pt", "zh-Hans" -> "zh"), then the preferred AUDIO languages, then the
    /// device languages. Deduped, lowercased. Empty only when nothing resolves (then the trailer pick falls
    /// back to original-language/English/first). Shared by the iOS/Mac "watch trailer" callers so the language
    /// pick is consistent, and by the D11 fallback chain user-lang -> English -> original/any.
    static var preferredTrailerLanguages: [String] {
        var out: [String] = []
        var seen = Set<String>()
        func add(_ raw: String?) {
            guard let raw, !raw.isEmpty else { return }
            let base = Locale(identifier: raw).language.languageCode?.identifier ?? String(raw.prefix(2))
            let code = base.lowercased()
            guard !code.isEmpty, seen.insert(code).inserted else { return }
            out.append(code)
        }
        add(trailerLanguageOverride)   // D11: explicit picker wins when set (else UI language, below, is the default)
        add(AppLanguage.current)
        for c in TrackPreferences.current.audioLanguages { add(c) }
        for c in TrackPreferences.deviceLanguages { add(c) }
        return out
    }

    /// The single base trailer-language code (ISO-639-1) to hint the `/yt` resolver with (`?lang=`), matching
    /// the language the app used to pick the YouTube id: the explicit `stremiox.trailerLanguage` picker when
    /// set (D11), else the resolved app UI language base code. Never empty. Shared by iOS/Mac + tvOS so the
    /// resolver hint is consistent with the client-side pick (fallback chain user-lang -> en -> original/any is
    /// enforced resolver-side).
    static var trailerLanguageBaseCode: String {
        if let override = trailerLanguageOverride {
            let base = Locale(identifier: override).language.languageCode?.identifier ?? String(override.prefix(2))
            if !base.isEmpty { return base.lowercased() }
        }
        return LocalizedMetadataLanguage.baseCode
    }

    /// CLEAN landscape artwork for the cinematic cards: a textless 16:9 backdrop + a PNG clearlogo from
    /// TMDB, with NO rating/quality overlay (distinct from the ERDB rating-bake path, which stays opt-in for
    /// posters). Accepts an IMDb id (tt..., via /find) or a `tmdb:[type:]id`. The public catalog route
    /// also works without a custom key. The card layer caches resolved URLs.
    static func landscapeImages(metaID: String, type: String) async -> (backdrop: String?, logo: String?) {
        let key = ApiKeys.bundledTMDBKey
        let media = (type == "series") ? "tv" : "movie"
        var tmdbID: Int?
        if metaID.hasPrefix("tt") {
            guard let found = await get("/find/\(metaID)?external_source=imdb_id&api_key=\(key)", publicCatalog: true),
                  let first = (found[media == "tv" ? "tv_results" : "movie_results"] as? [[String: Any]])?.first else { return (nil, nil) }
            tmdbID = first["id"] as? Int
        } else if metaID.hasPrefix("tmdb:") {
            tmdbID = metaID.split(separator: ":").last.flatMap { Int($0) }
        }
        guard let id = tmdbID,
              let imgs = await get("/\(media)/\(id)/images?api_key=\(key)&include_image_language=en,null", publicCatalog: true) else { return (nil, nil) }
        // Prefer a TEXTLESS backdrop (iso_639_1 == null) for a clean card, else the first available.
        let backdrops = (imgs["backdrops"] as? [[String: Any]]) ?? []
        let bd = ((backdrops.first { ($0["iso_639_1"] as? String) == nil }) ?? backdrops.first)?["file_path"] as? String
        // Prefer a PNG clearlogo (transparent), else the first.
        let logos = (imgs["logos"] as? [[String: Any]]) ?? []
        let lg = ((logos.first { ($0["file_path"] as? String)?.lowercased().hasSuffix(".png") == true }) ?? logos.first)?["file_path"] as? String
        return (bd.map { "https://image.tmdb.org/t/p/w780\($0)" }, lg.map { "https://image.tmdb.org/t/p/w500\($0)" })
    }

    /// A streaming service for a "what's on {service}" Home rail (TMDB watch-provider id + display label).
    struct StreamingService: Identifiable, Hashable {
        let providerID: Int
        let name: String
        var id: Int { providerID }
    }

    /// The major flatrate streaming services, by TMDB watch-provider id (JustWatch). A service with nothing
    /// available in the viewer's region resolves to an empty rail and is dropped, so users outside the US
    /// simply see fewer rails rather than blank rows. Order here is the on-screen order.
    static let majorStreamingServices: [StreamingService] = [
        .init(providerID: 8, name: "Netflix"),
        .init(providerID: 337, name: "Disney+"),
        .init(providerID: 9, name: "Prime Video"),
        .init(providerID: 1899, name: "Max"),
        .init(providerID: 350, name: "Apple TV+"),
        .init(providerID: 531, name: "Paramount+"),
        .init(providerID: 15, name: "Hulu"),
        .init(providerID: 386, name: "Peacock"),
        .init(providerID: 283, name: "Crunchyroll"),
    ]

    /// Titles available on a streaming service in the region (TMDB /discover with_watch_providers, streaming
    /// tiers, most-popular first), resolved to engine-playable Cinemeta (tt) previews so a tapped card plays through
    /// the engine like any other card. Movie + TV are merged. Returns [] when no TMDB key is set or nothing
    /// is available in-region; titles with no IMDb id are dropped (they would dead-tap without a TMDB meta
    /// add-on). Name + poster come from the discover row itself, so this is one discover call + one
    /// external_ids call per title (capped), not a full meta fetch per card.
    static func streamingProviderTitles(providerID: Int, region: String = deviceRegion, limit: Int = 18) async -> [MetaPreview] {
        let key = ApiKeys.bundledTMDBKey
        async let movieRows = discoverProviderPage(media: "movie", providerID: providerID, region: region, key: key)
        async let tvRows = discoverProviderPage(media: "tv", providerID: providerID, region: region, key: key)
        let movies = await movieRows, series = await tvRows
        // Interleave movie + tv (each already popularity-ordered) so a rail blends both.
        var rows: [DiscoverRow] = []
        for i in 0..<max(movies.count, series.count) {
            if i < movies.count { rows.append(movies[i]) }
            if i < series.count { rows.append(series[i]) }
        }
        // PROVIDER rail: keep a tt-less India-regional title as `tmdb:<id>` when a tmdb: meta add-on makes it
        // openable (else drop it, never a dead tile), retrying transient external-id lookups rather than
        // downgrading. This is the exact shared resolve path the hub provider grids use (typed gate + retry).
        return await resolveRowsDetailed(rows, key: key, limit: limit, providerFallback: true).items
    }

    // MARK: - Nested-collection Home rails (genres, Top New, Just New)

    /// A TMDB genre for a "Genres" Home rail: a stable movie-genre id, an optional matching TV-genre id
    /// (nil = movies-only for this rail), and a display label. A genre rail blends its movie + TV buckets.
    /// Order in `homeGenres` is the on-screen order.
    struct Genre: Identifiable, Hashable {
        let movieGenreID: Int
        let tvGenreID: Int?
        let name: String
        var id: Int { movieGenreID }
    }

    /// A handful of broad, populated genres for the "Genres" group, in display order. TMDB splits a few
    /// genres between movie and TV (Action vs Action & Adventure, Sci-Fi vs Sci-Fi & Fantasy), so each
    /// carries the matching TV id where it differs; a nil TV id means "movies only for this rail".
    static let homeGenres: [Genre] = [
        .init(movieGenreID: 28, tvGenreID: 10759, name: "Action"),       // TV: Action & Adventure
        .init(movieGenreID: 35, tvGenreID: 35, name: "Comedy"),
        .init(movieGenreID: 18, tvGenreID: 18, name: "Drama"),
        .init(movieGenreID: 53, tvGenreID: nil, name: "Thriller"),       // no direct TV genre
        .init(movieGenreID: 878, tvGenreID: 10765, name: "Sci-Fi"),      // TV: Sci-Fi & Fantasy
        .init(movieGenreID: 27, tvGenreID: nil, name: "Horror"),
        .init(movieGenreID: 16, tvGenreID: 16, name: "Animation"),
        .init(movieGenreID: 10749, tvGenreID: nil, name: "Romance"),
    ]

    /// "How recent counts as new" for the Top New / Just New groups: titles released within this many
    /// months back from today. Keeps both groups to genuinely-current releases, not the all-time catalog.
    static let newWindowMonths = 6

    /// Titles for one genre rail (TMDB /discover by genre, popularity-desc), movie + TV merged, resolved to
    /// engine-playable Cinemeta (tt) previews. [] with no TMDB key or nothing found; the caller then falls
    /// back to Cinemeta genre catalogs (which need no key) so the Genres group still fills.
    static func genreTitles(_ genre: Genre, region: String = deviceRegion, limit: Int = 18) async -> [MetaPreview] {
        let key = ApiKeys.bundledTMDBKey
        async let movieRows = discoverGenrePage(media: "movie", genreID: genre.movieGenreID, key: key)
        // Only fetch a TV bucket for genres that map to a TMDB TV genre (Thriller / Horror / Romance are
        // movie-only here); otherwise the rail is movies-only.
        async let tvRows = tvGenrePageIfAvailable(genre.tvGenreID, key: key)
        return await resolveRows(interleave(await movieRows, await tvRows), key: key, limit: limit)
    }

    /// The TV discover-by-genre page when a TV genre id exists, else []. Keeps `genreTitles`' `async let`
    /// clean (a `.map` closure over an async call won't type-check).
    private static func tvGenrePageIfAvailable(_ tvGenreID: Int?, key: String) async -> [DiscoverRow] {
        guard let tvGenreID else { return [] }
        return await discoverGenrePage(media: "tv", genreID: tvGenreID, key: key)
    }

    /// A For You or smart collection row: one /discover page per media from `ForYouQuery` (the parameters
    /// after `api_key`; nil skips that media), interleaved and resolved to playable tt previews exactly
    /// like the genre rails. Fail-soft: [].
    static func ruleTitles(movieQuery: String?, tvQuery: String?, limit: Int = 20) async -> [MetaPreview] {
        let key = ApiKeys.bundledTMDBKey
        async let movieRows = rulePage(media: "movie", query: movieQuery, key: key)
        async let tvRows = rulePage(media: "tv", query: tvQuery, key: key)
        return await resolveRows(interleave(await movieRows, await tvRows), key: key, limit: limit, remembersWideArt: true)
    }

    private static func rulePage(media: String, query: String?, key: String) async -> [DiscoverRow] {
        guard let query else { return [] }
        return parseDiscover(await get("/discover/\(media)?api_key=\(key)&\(query)&language=en-US&page=1", publicCatalog: true), media: media)
    }

    /// A followed person's best-known work for a For You row: acting plus directing and writing credits,
    /// most-voted first, resolved to tt previews. Self appearances and talk, news and reality shows are
    /// left out (they list every guest spot, not the person's work). Fail-soft: [].
    static func personTopTitles(id: Int, limit: Int = 20) async -> [MetaPreview] {
        guard id > 0 else { return [] }
        let key = ApiKeys.bundledTMDBKey
        guard let obj = await get("/person/\(id)/combined_credits?api_key=\(key)", publicCatalog: true) else { return [] }
        let cast = (obj["cast"] as? [[String: Any]]) ?? []
        let crew = ((obj["crew"] as? [[String: Any]]) ?? []).filter {
            ["Directing", "Writing"].contains($0["department"] as? String ?? "")
        }
        let appearanceGenres: Set<Int> = [10763, 10764, 10767]
        var seen = Set<String>()
        var ranked: [(row: DiscoverRow, votes: Int)] = []
        for entry in cast + crew {
            guard let tmdbID = entry["id"] as? Int, let media = entry["media_type"] as? String,
                  media == "movie" || media == "tv", seen.insert("\(media):\(tmdbID)").inserted else { continue }
            let character = (entry["character"] as? String ?? "").lowercased()
            if ["self", "himself", "herself"].contains(where: { character.hasPrefix($0) }) { continue }
            if !Set((entry["genre_ids"] as? [Int]) ?? []).isDisjoint(with: appearanceGenres) { continue }
            let name = (entry["title"] as? String) ?? (entry["name"] as? String) ?? ""
            let poster = (entry["poster_path"] as? String).map { "https://image.tmdb.org/t/p/w342\($0)" }
            ranked.append(((tmdbID, media, name, poster, backdropAddress(entry["backdrop_path"])),
                           (entry["vote_count"] as? Int) ?? 0))
        }
        let rows = ranked.sorted { $0.votes > $1.votes }.map(\.row)
        return await resolveRows(rows, key: key, limit: limit, remembersWideArt: true)
    }

    /// "Top New": the most popular movies + shows released in the last `newWindowMonths`, merged and
    /// resolved to tt previews. Sorted by popularity (what's hot right now among recent releases).
    static func topNewTitles(region: String = deviceRegion, limit: Int = 24) async -> [MetaPreview] {
        let key = ApiKeys.bundledTMDBKey
        let (from, to) = newWindow()
        async let movieRows = discoverRecentPage(media: "movie", sort: "popularity.desc", from: from, to: to, region: region, key: key)
        async let tvRows = discoverRecentPage(media: "tv", sort: "popularity.desc", from: from, to: to, region: region, key: key)
        return await resolveRows(interleave(await movieRows, await tvRows), key: key, limit: limit)
    }

    /// "New": the freshest movies + shows by release / air date (newest first) within the last
    /// `newWindowMonths`, merged and resolved to tt previews. This is the "just landed" rail.
    static func justNewTitles(region: String = deviceRegion, limit: Int = 24) async -> [MetaPreview] {
        let key = ApiKeys.bundledTMDBKey
        let (from, to) = newWindow()
        async let movieRows = discoverRecentPage(media: "movie", sort: "primary_release_date.desc", from: from, to: to, region: region, key: key)
        async let tvRows = discoverRecentPage(media: "tv", sort: "first_air_date.desc", from: from, to: to, region: region, key: key)
        return await resolveRows(interleave(await movieRows, await tvRows), key: key, limit: limit)
    }

    /// The (from, to) ISO date strings bounding the "new" window: `newWindowMonths` ago through today, so a
    /// "release date desc" sort can't surface far-future scheduled titles with no real release yet.
    private static func newWindow() -> (from: String, to: String) {
        let now = Date()
        let from = Calendar.current.date(byAdding: .month, value: -newWindowMonths, to: now) ?? now
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .iso8601)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        return (fmt.string(from: from), fmt.string(from: now))
    }

    /// Interleave two already-ordered row lists (movie + tv) so a rail blends both, movie-first per pair.
    private static func interleave(_ a: [DiscoverRow], _ b: [DiscoverRow]) -> [DiscoverRow] {
        var rows: [DiscoverRow] = []
        for i in 0..<max(a.count, b.count) {
            if i < a.count { rows.append(a[i]) }
            if i < b.count { rows.append(b[i]) }
        }
        return rows
    }

    /// Resolve discover rows to engine-playable previews: over-fetch (some drop for a missing IMDb id),
    /// resolve each tmdb id in CAPPED chunks (~6 in flight) so several rails don't burst hundreds of
    /// concurrent requests at TMDB (429s silently thin rails), preserve order, de-dup, and cap at `limit`.
    /// Thin wrapper over `resolveRowsDetailed` for the callers that only need the items.
    private static func resolveRows(_ rows: [DiscoverRow], key: String, limit: Int, providerFallback: Bool = false,
                                    remembersWideArt: Bool = false) async -> [MetaPreview] {
        await resolveRowsDetailed(rows, key: key, limit: limit, providerFallback: providerFallback,
                                  remembersWideArt: remembersWideArt).items
    }

    /// The resolved items PLUS why some rows dropped, so the honest empty-state can tell region-empty from a
    /// 429 / offline / add-on-gated drop. Same batching and ordering as before; the difference is the per-row
    /// id decision now goes through the TYPED resolver: a real IMDb id wins, a confirmed-none row keeps a
    /// `tmdb:` id ONLY on a provider path with a `tmdb:` meta add-on installed (else it is dropped as add-on
    /// gated so it never becomes a dead tile), and a row whose external-id lookup stays transient is dropped
    /// rather than downgraded to a weaker `tmdb:` identity.
    struct ResolveOutcome {
        let items: [MetaPreview]
        let rowsSeen: Int            // discover rows handed in (0 => discover returned nothing for this bucket)
        let droppedAddonGated: Int   // tt-less provider rows dropped for want of a tmdb: meta add-on
        let droppedTransient: Int    // rows dropped because external_ids stayed transient after the retry
    }

    /// The fate of one row inside `resolveRowsDetailed`, so the batch can tally WHY rows dropped.
    private enum RowResult {
        case kept(MetaPreview)
        case droppedPosterless
        case droppedFiltered      // confirmed no IMDb id on a non-provider (tt-only) grid
        case droppedAddonGated    // confirmed no IMDb id, provider path, but no tmdb: meta add-on installed
        case droppedTransient     // external-id lookup never resolved (still throttled/offline)
    }

    /// `remembersWideArt` is set by the For You routes only: each preview returned then leaves the backdrop
    /// address its own row carried as `wideArtHint(for:)`, with no further request.
    private static func resolveRowsDetailed(_ rows: [DiscoverRow], key: String, limit: Int, providerFallback: Bool,
                                            remembersWideArt: Bool = false) async -> ResolveOutcome {
        // Read the tmdb:-meta gate ONCE for the whole page (a nonisolated UserDefaults read; see AddonMetaGate).
        let tmdbMetaAddon = AddonMetaGate.tmdbMetaInstalled()
        let slice = Array(rows.prefix(limit * 2))
        var resolved: [(Int, MetaPreview)] = []
        var addonGated = 0
        var transientDropped = 0
        let clock = ContinuousClock()
        let externalIDDeadline = clock.now + .seconds(15)
        for start in stride(from: 0, to: slice.count, by: 6) {
            if resolved.count >= limit || Task.isCancelled { break }
            if clock.now >= externalIDDeadline {
                transientDropped += slice.count - start
                break
            }
            let batch = Array(slice[start..<min(start + 6, slice.count)])
            let part: [(Int, RowResult)] = await withTaskGroup(of: (Int, RowResult)?.self) { group in
                // Share one deadline across the page and cancel outstanding URLSession work when it fires.
                group.addTask {
                    try? await clock.sleep(until: externalIDDeadline, tolerance: .zero)
                    return nil
                }
                defer { group.cancelAll() }
                for (offset, row) in batch.enumerated() {
                    let i = start + offset
                    group.addTask {
                        guard row.poster?.isEmpty == false else { return (i, .droppedPosterless) }
                        let resolution = await resolveExternalID(media: row.media, tmdbID: row.tmdbID, key: key)
                        if let id = CatalogRowResolution.resolvedRowID(resolution, tmdbID: row.tmdbID,
                                                                       providerFallback: providerFallback,
                                                                       tmdbMetaAddonInstalled: tmdbMetaAddon) {
                            let type = row.media == "tv" ? "series" : "movie"
                            return (i, .kept(MetaPreview(id: id, type: type, name: row.name, poster: row.poster, posterShape: nil, popularity: nil)))
                        }
                        switch resolution {
                        case .none:        return (i, providerFallback ? .droppedAddonGated : .droppedFiltered)
                        case .unresolved:  return (i, .droppedTransient)
                        case .imdb:        return (i, .droppedFiltered)   // unreachable: an .imdb always yields an id
                        }
                    }
                }
                var out: [(Int, RowResult)] = []
                for await result in group {
                    guard let result else { break }
                    out.append(result)
                    if out.count == batch.count { break }
                }
                return out
            }
            transientDropped += batch.count - part.count
            for (i, result) in part {
                switch result {
                case .kept(let meta):    resolved.append((i, meta))
                case .droppedAddonGated: addonGated += 1
                case .droppedTransient:  transientDropped += 1
                case .droppedPosterless, .droppedFiltered: break
                }
            }
        }
        var seen = Set<String>()
        let ordered = resolved.sorted { $0.0 < $1.0 }.filter { seen.insert($0.1.id).inserted }.prefix(limit)
        if remembersWideArt {
            for (index, preview) in ordered { rememberWideArtHint(slice[index].backdrop, for: preview.id) }
        }
        return ResolveOutcome(items: ordered.map(\.1), rowsSeen: rows.count,
                              droppedAddonGated: addonGated, droppedTransient: transientDropped)
    }

    /// Resolve one discover row's TMDB id to a TYPED external-id outcome, retrying a transient failure ONCE
    /// (short backoff) so a 429 / transport blip never masquerades as "no IMDb id" and downgrades a real tt
    /// title to a weaker `tmdb:` identity. `.imdb` on a confirmed tt, `.none` when TMDB confirms there is
    /// none, `.unresolved` when it stays transient after the retry (unknown; the caller must NOT fall back).
    private static func resolveExternalID(media: String, tmdbID: Int, key: String) async -> CatalogRowResolution.ExternalIDResolution {
        let path = "/\(media)/\(tmdbID)/external_ids?api_key=\(key)"
        for attempt in 0..<2 {
            guard !Task.isCancelled else { return .unresolved }
            switch await getResult(path, publicCatalog: true) {
            case .ok(let obj):
                if let imdb = obj["imdb_id"] as? String, imdb.hasPrefix("tt") { return .imdb(imdb) }
                return .none
            case .failure:
                if attempt == 0 { try? await Task.sleep(nanoseconds: 250_000_000) }
            }
        }
        return .unresolved
    }

    /// Map a typed fetch failure to the browse grid's empty-state cause.
    private static func fetchCause(_ error: FetchError) -> CatalogRowResolution.CatalogEmptyCause {
        switch error {
        case .transport, .http: return .network
        case .rateLimited:      return .rateLimited
        case .parse:            return .parseFailure
        }
    }

    /// A discover-result row, shared by the genre / recent / provider pages: (tmdb id, media, title, poster, and
    /// the backdrop address the same result carried, if any).
    private typealias DiscoverRow = (tmdbID: Int, media: String, name: String, poster: String?, backdrop: String?)

    /// One TMDB discover-by-genre page, popularity-desc, US-English titles.
    private static func discoverGenrePage(media: String, genreID: Int, key: String) async -> [DiscoverRow] {
        let path = "/discover/\(media)?api_key=\(key)&with_genres=\(genreID)"
            + "&sort_by=popularity.desc&vote_count.gte=50&language=en-US&page=1"
        return parseDiscover(await get(path, publicCatalog: true), media: media)
    }

    /// One TMDB discover page bounded by a release/air-date window, with the given sort (popularity for Top
    /// New, release-date for Just New). The date field differs by media (`primary_release_date` vs
    /// `first_air_date`), so bound on the matching `.gte`/`.lte` for each.
    private static func discoverRecentPage(media: String, sort: String, from: String, to: String, region: String, key: String) async -> [DiscoverRow] {
        let dateField = media == "tv" ? "first_air_date" : "primary_release_date"
        let path = "/discover/\(media)?api_key=\(key)&sort_by=\(sort)&\(dateField).gte=\(from)&\(dateField).lte=\(to)"
            + "&vote_count.gte=20&watch_region=\(region)&language=en-US&page=1"
        return parseDiscover(await get(path, publicCatalog: true), media: media)
    }

    /// Decode a TMDB discover/results payload into `DiscoverRow`s (id + title/name + poster + backdrop).
    private static func parseDiscover(_ obj: [String: Any]?, media: String) -> [DiscoverRow] {
        guard let obj, let results = obj["results"] as? [[String: Any]] else { return [] }
        return results.compactMap { r in
            guard let id = r["id"] as? Int else { return nil }
            let name = (r["title"] as? String) ?? (r["name"] as? String) ?? ""
            let poster = (r["poster_path"] as? String).map { "https://image.tmdb.org/t/p/w342\($0)" }
            return (id, media, name, poster, backdropAddress(r["backdrop_path"]))
        }
    }

    /// The 16:9 backdrop of a result as an address on the image host that serves its poster, at the width the
    /// Top Shelf asks for, or nil when the result carries no usable path. Builds a string and asks nothing.
    private static func backdropAddress(_ path: Any?) -> String? {
        guard let path = path as? String, path.hasPrefix("/"), path.count > 1 else { return nil }
        return "https://image.tmdb.org/t/p/w1280\(path)"
    }

    // MARK: - Wide art hints

    /// The most titles whose backdrop address is remembered at once. Past it the address remembered longest ago
    /// is forgotten first.
    static let maxWideArtHints = 256

    /// The backdrop address that arrived with title `id` on a For You row, on the image host that served its
    /// poster, or nil. Reading it asks nothing: the map is filled only from responses the For You rows were
    /// already resolved from, and lives in memory for this launch.
    static func wideArtHint(for id: String) -> String? {
        wideArtHints.address(for: id)
    }

    /// Remembers `address` for `id`. A title whose newer row carries no backdrop keeps the address it had.
    private static func rememberWideArtHint(_ address: String?, for id: String) {
        guard let address, !id.isEmpty else { return }
        wideArtHints.remember(address, for: id)
    }

    private static let wideArtHints = WideArtHints()

    /// The hint map behind one lock, because rows are resolved from any task. Holds at most `maxWideArtHints`
    /// entries, forgetting the least recently remembered first.
    private final class WideArtHints: @unchecked Sendable {
        private let lock = NSLock()
        private var addresses: [String: String] = [:]
        private var order: [String] = []

        func address(for id: String) -> String? {
            lock.lock()
            defer { lock.unlock() }
            return addresses[id]
        }

        func remember(_ address: String, for id: String) {
            lock.lock()
            defer { lock.unlock() }
            if addresses.updateValue(address, forKey: id) != nil {
                order.removeAll { (known: String) -> Bool in known == id }
            }
            order.append(id)
            while order.count > TMDBClient.maxWideArtHints {
                addresses.removeValue(forKey: order.removeFirst())
            }
        }
    }

    /// Monetization tiers that count as "streaming" for the Streaming Services hub tiles and Home rails:
    /// subscription (flatrate) PLUS ad-supported and free catalogs, since TMDB/JustWatch tags some regions'
    /// entries for a brand under `ads` or `free` (US Paramount+ with the ads tier, Tubi, Pluto TV) and a
    /// flatrate-only query returns nothing there, which drops the whole rail (#114). Rent/buy stay excluded
    /// so purchase-only storefront listings never pollute a service's catalog. Joined with a percent-encoded
    /// pipe ONLY, for the same reason as the provider families below: a raw `|` nils URL(string:) on iOS 16.
    /// ONE constant, shared by every streaming-scoped discover query, so a policy change is a one-line edit.
    static let streamingMonetizationTypes = "flatrate%7Cads%7Cfree"

    /// One TMDB discover-by-provider page: (tmdb id, media, title, poster URL, backdrop URL) rows, streaming tiers
    /// (`streamingMonetizationTypes`) + most popular.
    private static func discoverProviderPage(media: String, providerID: Int, region: String, key: String)
        async -> [DiscoverRow] {
        // Query the whole brand FAMILY (canonical + region aliases), exactly like the hub's providerScope, so the
        // Home rail matches the hub (Paramount+ US = 531%7C2303%7C2304%7C2616, not the retired single 531). Joined
        // with a percent-encoded pipe ONLY: a raw `|` nils URL(string:) on iOS 16 (our deployment floor) and
        // bypasses the edge cache on 17+. Family ids come back canonical-first then ascending, so the query is
        // stable and the edge never fragments on ordering. An alias-less id yields just its own id (unchanged).
        let family = providerFamilyMembers(canonicalProviderID(providerID)).map(String.init).joined(separator: "%7C")
        let path = "/discover/\(media)?api_key=\(key)&watch_region=\(region)&with_watch_providers=\(family)"
            + "&with_watch_monetization_types=\(streamingMonetizationTypes)&sort_by=popularity.desc&language=en-US&page=1"
        guard let obj = await get(path, publicCatalog: true), let results = obj["results"] as? [[String: Any]] else { return [] }
        return results.compactMap { r in
            guard let id = r["id"] as? Int else { return nil }
            let name = (r["title"] as? String) ?? (r["name"] as? String) ?? ""
            let poster = (r["poster_path"] as? String).map { "https://image.tmdb.org/t/p/w342\($0)" }
            return (id, media, name, poster, backdropAddress(r["backdrop_path"]))
        }
    }

    // MARK: - Collections hub (Discover cards, streaming-service tiles, sub-catalog grids)

    /// A streaming/SVOD provider available in the viewer's region, for the Streaming-Services tile row.
    /// `providerID` is the TMDB/JustWatch watch-provider id; `logoURL` is TMDB's OFFICIAL logo (so we ship
    /// no copyrighted brand art). Built from /watch/providers, region-filtered, majors boosted to the front.
    struct ProviderTile: Identifiable, Hashable {
        let providerID: Int
        let name: String
        let logoPath: String?
        var id: Int { providerID }
        var logoURL: String? { logoPath.map { "https://image.tmdb.org/t/p/w300\($0)" } }
    }

    /// Curated front-of-row ordering for well-known SVOD services (lower = earlier). Anything not listed
    /// keeps TMDB's region `display_priority` (appended after). Includes anime + K-drama services so they
    /// surface high where the region carries them (Crunchyroll, Rakuten Viki, HiDive, Disney+ Hotstar, ...).
    private static let featuredProviderRank: [Int: Int] = [
        8: 0,                 // Netflix
        9: 1, 119: 1,         // Amazon Prime Video
        337: 2,               // Disney+
        1899: 3, 384: 3,      // Max / HBO Max
        15: 4,                // Hulu
        350: 5, 2: 5,         // Apple TV+
        531: 6,               // Paramount+
        386: 7,               // Peacock
        283: 8,               // Crunchyroll (anime)
        344: 9,               // Rakuten Viki (K-drama / Asian)
        430: 10,              // HiDive (anime)
        2336: 11,             // JioHotstar (was Disney+ Hotstar 122 + JioCinema 970, both dead brands now)
        43: 12,               // Starz
        526: 14,              // AMC+
        520: 15, 524: 15,     // Discovery+
        38: 16,               // BBC iPlayer
        73: 17,               // Tubi
        300: 18,              // Pluto TV
        11: 19,               // MUBI
        // Full streaming-service set (owner: show EVERY service from the shared list,
        // github.com/rleroi/Stremio-Streaming-Catalogs-Addon). A rank here only ORDERS a provider TMDB already
        // lists in-region; an id that matches no real in-region provider is just an unused entry (harmless), so
        // this list is intentionally generous. The `limit` below is raised to fit them.
        151: 20,              // BritBox
        87: 21,               // Acorn TV
        99: 22,               // Shudder
        258: 23,              // Criterion Channel
        190: 24,              // Curiosity Stream
        41: 25,               // ITVX
        103: 26,              // Channel 4
        1773: 27,             // SkyShowtime
        39: 28,               // Now
        29: 29,               // Sky Go
        223: 30,              // Hayu
        381: 31,              // Canal+
        72: 32,               // Videoland (real id; 74 was a dead entry)
        472: 33,              // NLZIET (real id; 155 was actually History)
        232: 34,              // Zee5
        237: 35,              // SonyLIV
        195: 37,              // Shahid VIP
        330: 38,              // iQIYI
        307: 39,              // Globoplay
        167: 40,              // Clarovideo
        149: 41,              // Movistar+
        188: 42, 192: 42,     // YouTube (Premium)
        175: 43,              // Netflix Kids
        34: 44,               // MGM+
        207: 45,              // The Roku Channel
        21: 46,               // Stan
        385: 47,              // Binge
        230: 48,              // Crave
    ]

    /// The streaming-service tiles for the region: every provider TMDB lists in-region, the majors boosted
    /// to the front by `featuredProviderRank`, the rest by TMDB's region display_priority, capped. Merges
    /// the movie + TV provider lists (some services are TV-only or movie-only). [] with no TMDB key.
    static func regionProviders(region: String = deviceRegion, limit: Int = 50) async -> [ProviderTile] {
        // No user-key guard: the keyless edge serves providers too, so the hub populates for everyone.
        async let movieList = providerPage(media: "movie", region: region)
        async let tvList = providerPage(media: "tv", region: region)
        // TMDB ships some brands under TWO provider ids (Apple TV+ = 2 and 350, Prime = 9 and 119, Max = 384
        // and 1899, Discovery+ = 520 and 524). Deduping by the raw providerID left DOUBLE tiles (the "2x Apple
        // TV+" report) which ALSO pushed legitimate services past the `limit` cap (the "missing services"
        // report). Collapse aliases to a canonical id and dedupe on that, preferring the entry that already
        // carries the canonical id (its logo/name are the right ones) and otherwise the smaller display_priority.
        var byID: [Int: (tile: ProviderTile, priority: Int)] = [:]
        for entry in (await movieList) + (await tvList) {
            let canonical = Self.canonicalProviderID(entry.tile.providerID)
            if let existing = byID[canonical] {
                let existingIsCanonical = existing.tile.providerID == canonical
                let entryIsCanonical = entry.tile.providerID == canonical
                if existingIsCanonical && !entryIsCanonical { continue }
                if existingIsCanonical == entryIsCanonical && existing.priority <= entry.priority { continue }
            }
            byID[canonical] = entry
        }
        let ranked = byID.values.sorted { a, b in
            let ra = featuredProviderRank[Self.canonicalProviderID(a.tile.providerID)] ?? (1000 + a.priority)
            let rb = featuredProviderRank[Self.canonicalProviderID(b.tile.providerID)] ?? (1000 + b.priority)
            return ra != rb ? ra < rb : a.tile.name < b.tile.name
        }
        // Rewrite each winning tile to its CANONICAL identity so a brand tiles once under one id: gives tvOS the
        // brand dedupe it lacked, kills the GB Paramount+ duplicate, and keys the saved reorder off the canonical
        // id. The display name is corrected where TMDB's post-merge name is stale (Paramount+, JioHotstar).
        return ranked.prefix(limit).map { entry in
            let canonical = Self.canonicalProviderID(entry.tile.providerID)
            return ProviderTile(providerID: canonical,
                                name: Self.canonicalDisplayName[canonical] ?? entry.tile.name,
                                logoPath: entry.tile.logoPath)
        }
    }

    /// Some brands appear under several TMDB provider ids; map every alias to the canonical (kept) id so each
    /// brand tiles once: Apple TV+ (2 -> 350), Prime Video (119 -> 9), Max (384 -> 1899), Discovery+ (524 -> 520),
    /// Paramount+ (the 2303/2616/2304 tier ids that replaced the retired US 531 entry), JioHotstar (the dead
    /// Disney+ Hotstar 122 and JioCinema 970 ids folded into the merged brand 2336).
    private static let providerAlias: [Int: Int] = [
        2: 350, 119: 9, 384: 1899, 524: 520,
        2303: 531, 2616: 531, 2304: 531,   // Paramount+ Premium / Essential / legacy tier -> Paramount+
        122: 2336, 970: 2336,              // Disney+ Hotstar + JioCinema -> JioHotstar
    ]
    static func canonicalProviderID(_ id: Int) -> Int { providerAlias[id] ?? id }

    /// A brand's full family (the canonical id plus every alias id) derived by INVERTING `providerAlias`, so a
    /// family is never hand-listed. Hand-listing silently breaks a brand wherever TMDB lists it under a region
    /// alias rather than the canonical: Prime is 119 (not 9) in NL/IN, Discovery+ is 524 (not 520) in GB, and a
    /// scope query built from the wrong id returns nothing there. Inverting the map keeps every alias paired
    /// with its canonical automatically.
    private static let providerFamilyByCanonical: [Int: [Int]] = {
        var inverse: [Int: Set<Int>] = [:]
        for (alias, canonical) in providerAlias {
            inverse[canonical, default: [canonical]].insert(alias)
        }
        return inverse.reduce(into: [Int: [Int]]()) { out, pair in
            out[pair.key] = [pair.key] + pair.value.subtracting([pair.key]).sorted()
        }
    }()

    /// The member ids for a brand: canonical first, then aliases ascending, so the joined scope query is stable
    /// and the edge cache never fragments on ordering. An id with no aliases yields just `[id]`.
    static func providerFamilyMembers(_ canonical: Int) -> [Int] {
        providerFamilyByCanonical[canonical] ?? [canonical]
    }

    /// The corrected display name for a canonical brand whose TMDB entry name is stale after a merge (Paramount+
    /// absorbed Showtime; JioHotstar merged Disney+ Hotstar and JioCinema). Absent -> keep TMDB's own name.
    private static let canonicalDisplayName: [Int: String] = [531: "Paramount+", 2336: "JioHotstar"]

    private static func providerPage(media: String, region: String?) async -> [(tile: ProviderTile, priority: Int)] {
        let key = ApiKeys.bundledTMDBKey
        let regionParam = region.map { "&watch_region=\($0)" } ?? ""   // nil => the GLOBAL list (no region filter)
        guard let obj = await get("/watch/providers/\(media)?api_key=\(key)\(regionParam)", publicCatalog: true),
              let results = obj["results"] as? [[String: Any]] else { return [] }
        return results.compactMap { p in
            guard let id = p["provider_id"] as? Int, let name = p["provider_name"] as? String else { return nil }
            let priority = (p["display_priority"] as? Int) ?? 999
            return (ProviderTile(providerID: id, name: name, logoPath: p["logo_path"] as? String), priority)
        }
    }

    /// The GLOBAL provider list (no `watch_region`), for the user-selectable services picker and to resolve a
    /// SELECTED service that is not in the viewer's region to a real name + logo tile. Deduped + rewritten to
    /// canonical identity exactly like `regionProviders`, featured brands first then the long tail by name, but
    /// UNCAPPED (the caller selects the ids it wants). The keyless edge already caches /watch/providers, so this
    /// costs nothing extra for signed-out users.
    static func allProviders() async -> [ProviderTile] {
        async let movieList = providerPage(media: "movie", region: nil)
        async let tvList = providerPage(media: "tv", region: nil)
        var byID: [Int: (tile: ProviderTile, priority: Int)] = [:]
        for entry in (await movieList) + (await tvList) {
            let canonical = Self.canonicalProviderID(entry.tile.providerID)
            if let existing = byID[canonical] {
                let existingIsCanonical = existing.tile.providerID == canonical
                let entryIsCanonical = entry.tile.providerID == canonical
                if existingIsCanonical && !entryIsCanonical { continue }
                if existingIsCanonical == entryIsCanonical && existing.priority <= entry.priority { continue }
            }
            byID[canonical] = entry
        }
        let ranked = byID.values.sorted { a, b in
            let ra = featuredProviderRank[Self.canonicalProviderID(a.tile.providerID)] ?? (10_000 + a.priority)
            let rb = featuredProviderRank[Self.canonicalProviderID(b.tile.providerID)] ?? (10_000 + b.priority)
            return ra != rb ? ra < rb : a.tile.name < b.tile.name
        }
        return ranked.map { entry in
            let canonical = Self.canonicalProviderID(entry.tile.providerID)
            return ProviderTile(providerID: canonical,
                                name: Self.canonicalDisplayName[canonical] ?? entry.tile.name,
                                logoPath: entry.tile.logoPath)
        }
    }

    /// The regions a SELECTED streaming provider is actually carried in, MOST-prominent first, for the service
    /// grid's automatic region resolution. Read from TMDB's GLOBAL /watch/providers/{movie,tv} listing: each
    /// provider entry carries a `display_priorities` map of region -> priority whose KEYS are exactly the regions
    /// the provider is listed in. Queries the whole brand FAMILY (canonical + region aliases) so a region-alias
    /// id resolves the same regions as its canonical, and UNIONS movie + TV (a provider can be carried in a
    /// region for only one medium). Ordered by the BEST (lowest) display priority a region reaches across the
    /// family and both media, so the provider's home markets come first and the pure `serviceRegions` cap keeps
    /// the most relevant ones. The listing is the global one (no watch_region), which the keyless edge already
    /// caches and which changes rarely, so this is one warm round-trip per medium; `ProviderRegionsCache` then
    /// memoizes the POSITIVE result per canonical id for the session (a transient failure is NOT latched, so a
    /// later load retries). `.failed` (typed transient cause) only when BOTH media listings fail to fetch, so a
    /// real outage is surfaced honestly instead of read as an empty carried-region list.
    static func providerRegions(providerID: Int) async -> CatalogRowResolution.ProviderRegionLookup {
        await ProviderRegionsCache.shared.regions(for: canonicalProviderID(providerID))
    }

    /// Uncached family-wide provider-region resolve (the actor cache calls this on a miss). Movie + TV unioned;
    /// a region's rank is the best (lowest) `display_priorities` value it reaches across the family and both
    /// media. `.failed` only when BOTH listing fetches fail (a real transient outage).
    fileprivate static func fetchProviderRegions(canonicalID: Int) async -> CatalogRowResolution.ProviderRegionLookup {
        let key = ApiKeys.bundledTMDBKey
        let family = Set(providerFamilyMembers(canonicalID))
        async let movieFetch = getResult("/watch/providers/movie?api_key=\(key)", publicCatalog: true)
        async let tvFetch = getResult("/watch/providers/tv?api_key=\(key)", publicCatalog: true)
        let movieResult = await movieFetch, tvResult = await tvFetch
        var bestPriority: [String: Int] = [:]
        var anyOK = false
        for result in [movieResult, tvResult] {
            guard case .ok(let obj) = result, let providers = obj["results"] as? [[String: Any]] else { continue }
            anyOK = true
            for p in providers {
                guard let id = p["provider_id"] as? Int, family.contains(id) else { continue }
                let priorities = (p["display_priorities"] as? [String: Any]) ?? [:]
                for (region, value) in priorities {
                    guard let priority = value as? Int else { continue }
                    if let existing = bestPriority[region], existing <= priority { continue }
                    bestPriority[region] = priority
                }
            }
        }
        guard anyOK else {
            // Both listings failed: report the real transient cause (429 / offline / HTTP) from the movie leg.
            if case .failure(let e) = movieResult { return .failed(fetchCause(e)) }
            if case .failure(let e) = tvResult { return .failed(fetchCause(e)) }
            return .failed(.network)
        }
        let ordered = bestPriority
            .sorted { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }
            .map(\.key)
        return .resolved(ordered)
    }

    /// One TMDB LIST endpoint (trending / popular / now_playing / upcoming) resolved to engine-playable tt
    /// previews. `path` is the endpoint without query, e.g. "/trending/movie/week", "/movie/popular",
    /// "/movie/now_playing", "/movie/upcoming". Paginated. Fails soft to [] with no key / nothing found.
    static func listTitles(path: String, region: String = deviceRegion, page: Int = 1, limit: Int = 40) async -> [MetaPreview] {
        await listPage(path: path, region: region, page: page, limit: limit).items
    }

    /// `listTitles` with the typed empty-state cause alongside (region / network / 429 / parse / filtered),
    /// for the hub grids that render an honest empty message. Native list endpoints are IMDb-keyed, so no
    /// provider `tmdb:` fallback applies here.
    static func listPage(path: String, region: String = deviceRegion, page: Int = 1, limit: Int = 40) async -> (items: [MetaPreview], cause: CatalogRowResolution.CatalogEmptyCause?) {
        let key = ApiKeys.bundledTMDBKey
        guard !key.isEmpty else { return ([], .missingKey) }
        let media = path.contains("/tv") ? "tv" : "movie"
        let full = "\(path)?api_key=\(key)&language=en-US&page=\(page)&region=\(region)"
        return await resolveDiscoverResult(await getResult(full, publicCatalog: true), media: media, key: key,
                                           limit: limit, providerFallback: false)
    }

    /// One TMDB /discover page with arbitrary extra params (with_watch_providers / with_genres / sort_by /
    /// date windows), resolved to previews. `extra` is a pre-built query fragment (no leading `&`). The
    /// sub-catalog grids (Movies / Shows / New / Top week-month-year / Trending) are built from this.
    static func discoverTitles(media: String, extra: String, region: String = deviceRegion, page: Int = 1, limit: Int = 40, providerFallback: Bool = false) async -> [MetaPreview] {
        await discoverPage(media: media, extra: extra, region: region, page: page, limit: limit, providerFallback: providerFallback).items
    }

    /// `discoverTitles` with the typed empty-state cause alongside, so a service grid can say WHY it is empty
    /// (region-empty vs a 429 / offline / parse failure vs rows that were all filtered / add-on gated) rather
    /// than always blaming the region.
    static func discoverPage(media: String, extra: String, region: String = deviceRegion, page: Int = 1, limit: Int = 40, providerFallback: Bool = false) async -> (items: [MetaPreview], cause: CatalogRowResolution.CatalogEmptyCause?) {
        let key = ApiKeys.bundledTMDBKey
        guard !key.isEmpty else { return ([], .missingKey) }
        let full = "/discover/\(media)?api_key=\(key)&language=en-US&watch_region=\(region)&page=\(page)&\(extra)"
        return await resolveDiscoverResult(await getResult(full, publicCatalog: true), media: media, key: key,
                                           limit: limit, providerFallback: providerFallback)
    }

    /// Turn a typed fetch result into (items, cause): a fetch failure maps straight to its cause; a 200 is
    /// parsed and resolved, and its cause (nil when items survive) comes from the resolve tally.
    private static func resolveDiscoverResult(_ result: FetchResult, media: String, key: String, limit: Int, providerFallback: Bool) async -> (items: [MetaPreview], cause: CatalogRowResolution.CatalogEmptyCause?) {
        switch result {
        case .failure(let error):
            return ([], CatalogRowResolution.bucketEmptyCause(noUsableKey: false, fetchFailure: fetchCause(error),
                                                              rowsSeen: 0, survivors: 0, droppedAddonGated: 0, droppedTransient: 0))
        case .ok(let obj):
            let outcome = await resolveRowsDetailed(parseDiscover(obj, media: media), key: key, limit: limit,
                                                    providerFallback: providerFallback)
            let cause = CatalogRowResolution.bucketEmptyCause(noUsableKey: false, fetchFailure: nil,
                                                              rowsSeen: outcome.rowsSeen, survivors: outcome.items.count,
                                                              droppedAddonGated: outcome.droppedAddonGated, droppedTransient: outcome.droppedTransient)
            return (outcome.items, cause)
        }
    }

    /// A representative 16:9 backdrop for a genre tile: the most popular in-region title in that genre's
    /// bucket (movie bucket preferred; TV when the genre is movies-only), as a w780 URL. One discover call,
    /// fail-soft to nil. Lets the Collections-hub genre tiles show real artwork instead of a flat gradient.
    static func genreBackdrop(movieGenre: Int?, tvGenre: Int?, keyword: Int?, lang: String?, region: String = deviceRegion) async -> String? {
        let key = ApiKeys.bundledTMDBKey
        let media = movieGenre != nil ? "movie" : "tv"
        let genreID = movieGenre ?? tvGenre
        var parts = ["api_key=\(key)", "sort_by=popularity.desc", "watch_region=\(region)",
                     "language=en-US", "page=1", "include_adult=false", "vote_count.gte=150"]
        if let genreID { parts.append("with_genres=\(genreID)") }
        if let keyword { parts.append("with_keywords=\(keyword)") }
        if let lang { parts.append("with_original_language=\(lang)") }
        guard let obj = await get("/discover/\(media)?" + parts.joined(separator: "&"), publicCatalog: true),
              let results = obj["results"] as? [[String: Any]] else { return nil }
        // First result that actually carries a backdrop; the scrim in the tile keeps the label legible.
        let bd = results.compactMap { $0["backdrop_path"] as? String }.first
        return bd.map { "https://image.tmdb.org/t/p/w780\($0)" }
    }

    /// A representative 16:9 backdrop for a Discover card, from the most popular title in its primary movie
    /// list (a TMDB list path like `/trending/movie/week` or `/movie/popular`), as a w780 URL. One list call,
    /// fail-soft to nil. The direct mirror of `genreBackdrop` for the Discover tiles. The scrim in the tile
    /// keeps the label legible.
    static func listBackdrop(path: String, region: String = deviceRegion) async -> String? {
        let key = ApiKeys.bundledTMDBKey
        let full = "\(path)?api_key=\(key)&language=en-US&page=1&region=\(region)"
        guard let obj = await get(full, publicCatalog: true), let results = obj["results"] as? [[String: Any]] else { return nil }
        let bd = results.compactMap { $0["backdrop_path"] as? String }.first
        return bd.map { "https://image.tmdb.org/t/p/w780\($0)" }
    }

    /// A representative POSTER for a decade tile from the VortX catalogs edge: `catalogs.vortx.tv/cover?list=
    /// <encoded TMDB discover path>&kind=poster`. The edge returns a bare TMDB poster path (its own shuffle /
    /// caching applies); we prepend the w500 image base. Signed (our gated edge host), fail-soft to nil. The
    /// decade poster counterpart of `listBackdrop`. Built off the same edge host RemoteConfig points at.
    static func listCover(listPath: String) async -> String? {
        guard let base = URL(string: edgeBase), let scheme = base.scheme, let host = base.host else { return nil }
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = host
        if let port = base.port { comps.port = port }
        comps.path = "/cover"
        comps.queryItems = [URLQueryItem(name: "list", value: listPath), URLQueryItem(name: "kind", value: "poster")]
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url)
        VortXEdgeAuth.sign(&req)
        guard let (data, resp) = try? await catalogSession.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        // The edge returns the poster PATH: a JSON object carrying it (path / poster_path / cover), or the bare
        // path as the response body. Prepend the w500 image base unless it is already an absolute URL.
        var path: String?
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            path = (obj["path"] as? String) ?? (obj["poster_path"] as? String) ?? (obj["cover"] as? String)
        } else if let text = String(data: data, encoding: .utf8) {
            path = text.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        guard let p = path, !p.isEmpty else { return nil }
        return p.hasPrefix("http") ? p : "https://image.tmdb.org/t/p/w500\(p)"
    }

    /// ISO `yyyy-MM-dd` for `daysAgo` days before now (0 = today). Bounds the Top-This-Week/Month/Year and
    /// "new"/"upcoming" date windows for the sub-catalog discover queries.
    static func isoDate(daysAgo: Int) -> String {
        let date = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date()) ?? Date()
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .iso8601)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: date)
    }

    // MARK: - Movie financials (budget + box office)

    struct Financials: Hashable { let budget: Int; let revenue: Int }

    /// Movie budget + box-office (revenue) from TMDB /movie/{id}, resolved from an IMDb id. Movies only
    /// (TMDB carries no TV financials). nil with no key / a series / nothing found / both values zero.
    static func details(imdbID: String, type: String) async -> Financials? {
        guard type == "movie", HomeProjection.identity(type: type, id: imdbID) != nil, !Task.isCancelled,
              let match = await numericCatalogMatch(imdbID: imdbID, type: type), match.verified,
              !Task.isCancelled else { return nil }
        let key = ApiKeys.effectiveTMDBKey()
        guard let movie = await get("/movie/\(match.id)?api_key=\(key)"), !Task.isCancelled,
              HomeProjection.providerID(movie["id"]) == match.id,
              movie["imdb_id"] == nil || movie["imdb_id"] as? String == imdbID,
              movie["media_type"] == nil || movie["media_type"] as? String == "movie" else { return nil }
        let budget = HomeProjection.providerID(movie["budget"]) ?? 0
        let revenue = HomeProjection.providerID(movie["revenue"]) ?? 0
        guard budget > 0 || revenue > 0 else { return nil }
        return Financials(budget: budget, revenue: revenue)
    }

    /// Compact USD for the detail facts row: "$1.5K" / "$200M" / "$2.4B". nil for a non-positive amount.
    static func shortMoney(_ value: Int) -> String? {
        guard value > 0 else { return nil }
        let v = Double(value)
        if v >= 1_000_000_000 { return String(format: "$%.1fB", v / 1_000_000_000) }
        if v >= 1_000_000 { return String(format: "$%.0fM", v / 1_000_000) }
        if v >= 1_000 { return String(format: "$%.0fK", v / 1_000) }
        return "$\(value)"
    }

    // MARK: - Spoken languages (audio-claim verification)

    /// The ISO-639-1 language codes TMDB lists as SPOKEN in a title (movie or TV), lowercased. This is the
    /// authoritative "which languages does this film's audio actually contain" signal used to VERIFY a
    /// release-name audio claim before it is shown as a confident language chip: a K-drama whose release name
    /// says "English" but whose real audio is Korean-only has `spoken_languages` == [ko], so the false EN
    /// claim can be dropped.
    ///
    /// Resolved from an IMDb id through the SAME keyless, cached edge path every other TMDB call uses
    /// (`get` -> `catalogs.vortx.tv/3` when the user has no key, TMDB direct when they do), so it needs no user
    /// key. Fail-soft: returns nil (NOT an empty set) on no id / no match / no data / any error, so the caller
    /// can distinguish "TMDB says the spoken set is X" from "TMDB was unreachable" and only DROP a claim on the
    /// former. Codes only; no user data.
    static func spokenLanguages(imdbID: String, type: String) async -> Set<String>? {
        guard imdbID.hasPrefix("tt") else { return nil }
        let key = ApiKeys.effectiveTMDBKey()
        let media = (type == "series") ? "tv" : "movie"
        guard let found = await get("/find/\(imdbID)?external_source=imdb_id&api_key=\(key)"),
              let first = (found[media == "tv" ? "tv_results" : "movie_results"] as? [[String: Any]])?.first,
              let tmdbID = first["id"] as? Int,
              let details = await get("/\(media)/\(tmdbID)?api_key=\(key)") else { return nil }
        // `spoken_languages` is [{ iso_639_1, english_name, name }, ...]. Missing/empty -> nil (no signal, do
        // not treat as "contradicts everything"), never [] (which would falsely contradict every audio claim).
        guard let langs = details["spoken_languages"] as? [[String: Any]] else { return nil }
        let codes = langs.compactMap { ($0["iso_639_1"] as? String)?.lowercased() }
            .filter { !$0.isEmpty && $0 != "xx" }   // TMDB uses "xx" for "no linguistic content"
        // Fold in original_language too: some titles carry a bare original_language but an empty
        // spoken_languages, and the original language is genuinely spoken.
        var set = Set(codes)
        if let orig = (first["original_language"] as? String)?.lowercased(), !orig.isEmpty, orig != "xx" {
            set.insert(orig)
        }
        guard !set.isEmpty else { return nil }
        return set
    }

    /// Optional-id convenience so a caller can `async let` the spoken-languages fetch without wrapping the
    /// optional in a non-async `.map` (which won't type-check around an async call). nil id -> nil result.
    static func spokenLanguages(imdbID: String?, type: String) async -> Set<String>? {
        guard let imdbID else { return nil }
        return await spokenLanguages(imdbID: imdbID, type: type)
    }

    // MARK: - Movie release dates (theatrical + digital)

    struct ReleaseDates: Hashable { let theatrical: String?; let digital: String? }

    /// Theatrical (TMDB release type 3) + digital (type 4) dates from /movie/{id}/release_dates, resolved
    /// from an IMDb id. Movies only (TMDB carries no TV release dates). Region-aware: the device region
    /// first, then a US fallback per field. nil with no key / a series / neither date found. Dates come back
    /// pretty-printed ("Mar 1, 2024") so the views render them verbatim.
    static func releaseDates(imdbID: String, type: String) async -> ReleaseDates? {
        guard type != "series", imdbID.hasPrefix("tt") else { return nil }
        let key = ApiKeys.effectiveTMDBKey()
        guard let found = await get("/find/\(imdbID)?external_source=imdb_id&api_key=\(key)"),
              let first = (found["movie_results"] as? [[String: Any]])?.first,
              let tmdbID = first["id"] as? Int,
              let payload = await get("/movie/\(tmdbID)/release_dates?api_key=\(key)"),
              let results = payload["results"] as? [[String: Any]] else { return nil }

        func date(ofType t: Int, in entries: [[String: Any]]) -> String? {
            entries.first { ($0["type"] as? Int) == t }?["release_date"] as? String
        }
        func entries(forRegion code: String) -> [[String: Any]]? {
            results.first { ($0["iso_3166_1"] as? String) == code }?["release_dates"] as? [[String: Any]]
        }

        var theatrical: String?, digital: String?
        if let local = entries(forRegion: deviceRegion) {
            theatrical = date(ofType: 3, in: local); digital = date(ofType: 4, in: local)
        }
        if theatrical == nil || digital == nil, let us = entries(forRegion: "US") {
            theatrical = theatrical ?? date(ofType: 3, in: us)
            digital = digital ?? date(ofType: 4, in: us)
        }
        guard theatrical != nil || digital != nil else { return nil }
        return ReleaseDates(theatrical: prettyDate(theatrical), digital: prettyDate(digital))
    }

    /// TMDB sends "2024-03-01T00:00:00.000Z" (or "2024-03-01"); render the date part as "Mar 1, 2024".
    private static func prettyDate(_ iso: String?) -> String? {
        guard let iso, iso.count >= 10 else { return nil }
        let inFmt = DateFormatter()
        inFmt.locale = Locale(identifier: "en_US_POSIX")
        inFmt.dateFormat = "yyyy-MM-dd"
        guard let date = inFmt.date(from: String(iso.prefix(10))) else { return nil }
        let out = DateFormatter()
        out.dateStyle = .medium; out.timeStyle = .none
        return out.string(from: date)
    }

    // MARK: - Cast & crew credits (full cast, who-played-who)

    /// One cast entry for the detail page's full-cast rail: the person, the character they played, and a
    /// w185 headshot URL when TMDB has one. Identifiable by the TMDB person id.
    struct CastMember: Identifiable, Hashable {
        let id: Int
        let name: String
        let character: String?
        let profileURL: String?
        var additionalRoles: [String] = []
        var roleNames: [String] { [character].compactMap { $0 } + additionalRoles }

        /// Only this validated provider response owns a navigable ID. Keep separate, non-navigable
        /// rows for everyone else, including namesakes and cast without an ID.
        static func read(_ entries: [[String: Any]]) -> [Self] {
            var result: [Self] = []
            var indices: [Int: Int] = [:]
            for (index, entry) in entries.enumerated() {
                guard LocalizedMeta.allowsDetail(entry),
                      let name = CoreMetaItem.Credit.text(entry["name"] as? String),
                      entry["job"] == nil || ["actor", "acting"].contains((entry["job"] as? String)?.lowercased() ?? ""),
                      entry["department"] == nil || (entry["department"] as? String)?.lowercased() == "acting"
                else { continue }
                let id = HomeProjection.providerID(entry["id"]) ?? -1 - index
                let profile = (entry["profile_path"] as? String).flatMap { path -> String? in
                    guard id > 0, path.range(of: #"^/[a-zA-Z0-9_-]{1,96}\.(jpg|png)\z"#, options: .regularExpression) != nil
                    else { return nil }
                    return "https://image.tmdb.org/t/p/w185" + path
                }
                let prior = indices[id].map { result[$0] }
                var names = prior?.roleNames ?? []
                var seen = Set(names)
                let nested = (entry["roles"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
                for role in [entry] + nested {
                    guard LocalizedMeta.allowsDetail(role),
                          role["job"] == nil || ["actor", "acting"].contains((role["job"] as? String)?.lowercased() ?? ""),
                          role["department"] == nil || (role["department"] as? String)?.lowercased() == "acting"
                    else { continue }
                    if let label = CoreMetaItem.Credit.text(role["character"] as? String), seen.insert(label).inserted {
                        names.append(label)
                    }
                }
                let member = Self(id: id, name: prior?.name ?? name, character: names.first,
                                  profileURL: prior?.profileURL ?? profile, additionalRoles: Array(names.dropFirst()))
                if let slot = indices[id] { result[slot] = member }
                else { indices[id] = result.count; result.append(member) }
            }
            return result
        }
    }

    struct CreditsResult: Hashable { let cast: [CastMember]; let overview: String?; let tmdbID: Int }

    /// Full cast with character names + headshots, resolved from an IMDb id through the SAME keyless
    /// edge path every other call uses (no user key required). Series use aggregate_credits so recurring
    /// roles across seasons resolve; movies use /credits. The /find result's overview rides along as a
    /// description fallback for titles Cinemeta doesn't know yet. Fail-soft: nil on no match / no data /
    /// any error; an overview with no cast still returns (the fallback synopsis is useful on its own).
    static func credits(imdbID: String, type: String) async -> CreditsResult? {
        guard imdbID.hasPrefix("tt") else { return nil }
        let key = ApiKeys.effectiveTMDBKey()
        let media = (type == "series") ? "tv" : "movie"
        guard let found = await get("/find/\(imdbID)?external_source=imdb_id&api_key=\(key)"),
              LocalizedMeta.allowsDetail(found),
              let candidates = found[media == "tv" ? "tv_results" : "movie_results"] as? [[String: Any]],
              candidates.count == 1, let first = candidates.first, LocalizedMeta.allowsDetail(first),
              first["media_type"] == nil || first["media_type"] as? String == media,
              let tmdbID = HomeProjection.providerID(first["id"]) else { return nil }
        let overview = (first["overview"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let path = media == "tv" ? "/tv/\(tmdbID)/aggregate_credits?api_key=\(key)"
                                 : "/movie/\(tmdbID)/credits?api_key=\(key)"
        guard let payload = await get(path), let cast = payload["cast"] as? [[String: Any]] else {
            return overview == nil ? nil : CreditsResult(cast: [], overview: overview, tmdbID: tmdbID)
        }
        guard LocalizedMeta.allowsDetail(payload),
              payload["id"] == nil || HomeProjection.providerID(payload["id"]) == tmdbID,
              payload["media_type"] == nil || payload["media_type"] as? String == media else { return nil }
        guard !Task.isCancelled else { return nil }
        let members = CastMember.read(cast)
        return CreditsResult(cast: members, overview: overview, tmdbID: tmdbID)
    }

    // MARK: - Franchise / collection (belongs_to_collection -> collection parts)

    /// A movie's franchise/collection: the collection's display name plus every entry as an engine-playable
    /// card, in RELEASE ORDER. Identifiable by the TMDB collection id so a view can key the fetch.
    struct CollectionResult: Hashable {
        let id: Int
        let name: String
        let parts: [MetaPreview]
    }

    /// A movie's collection PLUS the TMDB id of the movie itself, so a caller can derive its
    /// RELEASE-order previous/next neighbors inside the collection (see MediaRelations
    /// .releaseNeighbors — release chronology ONLY, never narrative order).
    struct CollectionChronology {
        let collection: CollectionResult
        let currentTMDBID: Int
        let datedParts: [MetaPreview]
        let releasedParts: [MetaPreview]
        let libraryFranchise: LibraryFranchise?
    }

    /// The TMDB collection a MOVIE belongs to (the `belongs_to_collection` on /movie/{id}), with every entry
    /// resolved to a card in RELEASE ORDER, from the SAME keyless edge path every other call here uses (no
    /// user key required). Movies only (TMDB tags no franchise on TV). Fail-soft: nil on a series / a
    /// standalone film with no collection / no data / any error, matching this file's fail-soft contract.
    /// Parts carry `tmdb:` ids (name + poster ride along from the collection payload), so a tapped card opens
    /// through the detail view's existing tmdb-id resolution exactly like the person filmography, without a
    /// per-entry external_ids round-trip. Entries with no poster are KEPT (the card shows a placeholder) so a
    /// franchise row lists the WHOLE set rather than silently dropping a poster-less entry.
    static func movieCollection(imdbID: String, type: String) async -> CollectionResult? {
        await collectionWithPosition(imdbID: imdbID, type: type)?.collection
    }

    /// The SAME single fetch as `movieCollection`, additionally reporting the current movie's own
    /// TMDB id (already resolved by the /find step, so no extra request). This powers the movie
    /// "previous / next in the collection, by release order" navigation: the caller pairs it with
    /// `MediaRelations.releaseNeighbors` and labels it RELEASE order. Same fail-soft contract.
    static func movieCollectionChronology(imdbID: String, type: String) async -> CollectionChronology? {
        guard let found = await collectionWithPosition(imdbID: imdbID, type: type),
              let currentTMDBID = found.currentTMDBID else { return nil }
        return CollectionChronology(collection: found.collection, currentTMDBID: currentTMDBID,
                                    datedParts: found.collection.parts.filter { found.datedIDs.contains($0.id) },
                                    releasedParts: found.collection.parts.filter { found.releasedIDs.contains($0.id) },
                                    libraryFranchise: found.libraryFranchise)
    }

    /// Shared loader for the two public collection calls: the collection in release order plus
    /// the matched movie's TMDB id (nil when /find missed, which leaves only the rail).
    private static func collectionWithPosition(
        imdbID: String, type: String
    ) async -> (collection: CollectionResult, currentTMDBID: Int?, datedIDs: Set<String>,
                releasedIDs: Set<String>, libraryFranchise: LibraryFranchise?)? {
        guard type != "series", imdbID.hasPrefix("tt") else { return nil }
        let key = ApiKeys.effectiveTMDBKey()
        guard let found = await get("/find/\(imdbID)?external_source=imdb_id&api_key=\(key)"),
              let first = (found["movie_results"] as? [[String: Any]])?.first,
              let tmdbID = first["id"] as? Int,
              let movie = await get("/movie/\(tmdbID)?api_key=\(key)"),
              let collection = movie["belongs_to_collection"] as? [String: Any],
              let collectionID = collection["id"] as? Int else { return nil }
        guard let payload = await get("/collection/\(collectionID)?api_key=\(key)"),
              let parts = payload["parts"] as? [[String: Any]] else { return nil }
        let name = (payload["name"] as? String) ?? (collection["name"] as? String) ?? ""
        // Release order: ISO `release_date` sorts lexicographically == chronologically; a dated entry sorts
        // before an undated (unreleased / TBA) one, which lands at the end.
        let ordered = parts.sorted { a, b in
            let da = (a["release_date"] as? String) ?? "", db = (b["release_date"] as? String) ?? ""
            if da.isEmpty != db.isEmpty { return !da.isEmpty }
            return da < db
        }
        var seen = Set<String>()
        let previews: [MetaPreview] = ordered.compactMap { entry in
            guard let tid = entry["id"] as? Int,
                  let title = ((entry["title"] as? String) ?? (entry["name"] as? String)), !title.isEmpty else { return nil }
            let cid = "tmdb:\(tid)"
            guard seen.insert(cid).inserted else { return nil }
            let poster = (entry["poster_path"] as? String).map { "https://image.tmdb.org/t/p/w342\($0)" }
            return MetaPreview(id: cid, type: "movie", name: title, poster: poster,
                               posterShape: "poster", popularity: entry["popularity"] as? Double)
        }
        guard !previews.isEmpty else { return nil }
        // TBA entries remain in the full collection, but cannot establish a release-order neighbor.
        let datedIDs = Set(parts.compactMap { entry -> String? in
            guard let tid = entry["id"] as? Int, let date = entry["release_date"] as? String,
                  date.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
            return "tmdb:\(tid)"
        })
        let franchise = LibraryFranchise.verified(imdb: imdbID, find: found, movie: movie, payload: payload)
        // A scheduled or undated part can appear on Detail, but cannot be offered as the next film.
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        let today = day.string(from: Date())
        let released = Set(parts.compactMap { part -> String? in
            guard let id = HomeProjection.providerID(part["id"]), franchise?.contains(movie: id) == true,
                  part["adult"] as? Bool != true, let date = part["release_date"] as? String,
                  date <= today, let parsed = day.date(from: date), day.string(from: parsed) == date else { return nil }
            return "tmdb:\(id)"
        })
        return (CollectionResult(id: collectionID, name: name, parts: previews), tmdbID, datedIDs, released, franchise)
    }

    /// The framed "Part of the <X> Collection" header from a TMDB collection name. TMDB names already end in
    /// "Collection" and usually start with "The" (e.g. "The Dark Knight Collection"), so strip both before
    /// re-framing: "Part of the Dark Knight Collection", NOT "Part of the The Dark Knight Collection Collection".
    /// Shared by both detail surfaces so the header reads the same on iOS/Mac and tvOS.
    static func collectionRowTitle(_ name: String) -> String {
        var base = name.trimmingCharacters(in: .whitespaces)
        if base.lowercased().hasSuffix(" collection") {
            base = String(base.dropLast(" collection".count)).trimmingCharacters(in: .whitespaces)
        }
        if base.lowercased().hasPrefix("the ") { base = String(base.dropFirst(4)) }
        return base.isEmpty ? "Part of the Collection" : "Part of the \(base) Collection"
    }

    // MARK: - Person (bio + filmography for the cast/person page)

    /// A cast member's biographical detail for the Person page header: name, a biography paragraph, birthday
    /// and birthplace, a larger headshot, and the department TMDB best-knows them for ("Acting", "Directing").
    /// Resolved from a TMDB person id through the SAME keyless edge path every other call here uses (no user
    /// key required). Fail-soft: nil on a non-positive id, no match, no data, or any error.
    struct PersonDetail: Hashable {
        let name: String
        let biography: String?
        let birthday: String?          // already prettified by `prettyDate` ("Mar 1, 1970")
        let placeOfBirth: String?
        let profileURL: String?        // w342 headshot, nil when TMDB has none
        let knownForDepartment: String?
        var imdbID: String? = nil      // "nm…", for the IMDb link
        var birthdayISO: String? = nil // "yyyy-MM-dd", for the age
        var deathdayISO: String? = nil
    }

    /// One filmography entry: the card preview plus its release or first-air date ("yyyy-MM-dd", may be empty).
    struct PersonCredit: Hashable, Identifiable {
        let preview: MetaPreview
        let date: String
        var id: String { "\(preview.type):\(preview.id)" }
        var year: String? { date.count >= 4 ? String(date.prefix(4)) : nil }
    }

    /// Full person record via /3/person/{id}. `id` is a TMDB person id (the one `CastMember` carries). Nil on
    /// a non-positive id (the detail page's synthetic fallback cast has no TMDB person to look up), no match,
    /// or any error. Routes through the keyless, edge-cached `get()` choke point, so keyless users still get it.
    static func person(id: Int) async -> PersonDetail? {
        guard id > 0 else { return nil }
        let key = ApiKeys.effectiveTMDBKey()
        guard let obj = await get("/person/\(id)?api_key=\(key)"),
              let name = obj["name"] as? String, !name.isEmpty else { return nil }
        let bio = (obj["biography"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let profile = (obj["profile_path"] as? String).map { "https://image.tmdb.org/t/p/w342\($0)" }
        let dept = (obj["known_for_department"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let place = (obj["place_of_birth"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let isoDate: (String) -> String? = { key in (obj[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        return PersonDetail(name: name, biography: bio,
                            birthday: prettyDate(obj["birthday"] as? String),
                            placeOfBirth: place, profileURL: profile, knownForDepartment: dept,
                            imdbID: isoDate("imdb_id"), birthdayISO: isoDate("birthday"), deathdayISO: isoDate("deathday"))
    }

    /// A person matched by name in Search: enough to paint the result tile and open the Person page.
    struct PersonResult: Hashable, Identifiable, Sendable {
        let id: Int
        let name: String
        let profileURL: String?
        let department: String?
    }

    /// People whose name matches `query`, via /3/search/person through the keyless edge, most popular first.
    /// Only people with a photo or a known-for credit are kept (bare name collisions are noise). Fail-soft: [].
    static func searchPeople(query: String, limit: Int = 20) async -> [PersonResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2,
              let encoded = trimmed.addingPercentEncoding(
                withAllowedCharacters: CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+=?#"))
              ) else { return [] }
        let key = ApiKeys.effectiveTMDBKey()
        guard let obj = await get("/search/person?query=\(encoded)&include_adult=false&api_key=\(key)"),
              let results = obj["results"] as? [[String: Any]] else { return [] }
        let ranked: [(PersonResult, Double)] = results.compactMap { entry in
            guard let id = entry["id"] as? Int, id > 0,
                  let name = entry["name"] as? String, !name.isEmpty else { return nil }
            let profile = (entry["profile_path"] as? String).flatMap { $0.isEmpty ? nil : "https://image.tmdb.org/t/p/w185\($0)" }
            let knownFor = (entry["known_for"] as? [[String: Any]]) ?? []
            guard profile != nil || !knownFor.isEmpty else { return nil }
            let department = (entry["known_for_department"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return (PersonResult(id: id, name: name, profileURL: profile, department: department),
                    (entry["popularity"] as? Double) ?? 0)
        }
        return ranked.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }

    private struct DownloadSeasonIMDbMatch: Decodable {
        struct Show: Decodable { let id: Int }
        let tvResults: [Show]
    }

    private static func decodeDownloadSeasonResponse<T: Decodable>(_ payload: [String: Any]) -> T? {
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(T.self, from: data)
    }

    private static func downloadSeasonEpisodes(seriesID: Int, season: DownloadSeasonSeries.Season?,
                                               key: String) async -> [DownloadSeasonDetails.Episode]? {
        guard let season,
              let raw = await get("/tv/\(seriesID)/season/\(season.seasonNumber)?api_key=\(key)"),
              let details: DownloadSeasonDetails = decodeDownloadSeasonResponse(raw) else { return nil }
        return details.completeEpisodes(seriesID: seriesID, season: season)
    }

    /// Uses the existing TMDB transport. Run only from download enqueue or an explicit local entry.
    static func downloadSeasonBoundary(
        libraryID: String, season: Int, episode: Int, replacing saved: DownloadSeasonBoundary?,
        stillCurrent: @MainActor @Sendable () -> Bool
    ) async -> DownloadSeasonBoundary.Refresh {
        guard season > 0, season < Int.max, episode > 0,
              let title = DownloadSeasonBoundary.SeriesID(libraryID), await stillCurrent() else { return .unavailable }
        let key = ApiKeys.effectiveTMDBKey()
        let tvID: Int
        let tvQuery: String
        switch title {
        case let .tmdb(id):
            tvID = id
            tvQuery = ""
        case let .imdb(id):
            guard let found = await get("/find/\(id)?external_source=imdb_id&api_key=\(key)"),
                  let match: DownloadSeasonIMDbMatch = decodeDownloadSeasonResponse(found),
                  match.tvResults.count == 1, let show = match.tvResults.first,
                  show.id > 0, show.id <= Int(Int32.max) else { return .unavailable }
            tvID = show.id
            tvQuery = "&append_to_response=external_ids"
        }
        guard await stillCurrent() else { return .unavailable }
        var observations = DownloadSeasonBoundary.RefreshObservations(saved: saved)
        observations.observe(seriesID: tvID)
        let response = await get("/tv/\(tvID)?api_key=\(key)\(tvQuery)")
        guard await stillCurrent() else { return .unavailable }
        guard let response, let series: DownloadSeasonSeries = decodeDownloadSeasonResponse(response),
              series.matches(title, requestedID: tvID) else { return observations.incompleteResult }
        let from = series.season(season)
        observations.observe(finaleEpisode: from?.episodeCount)
        if let from, from.episodeCount != episode { return observations.incompleteResult }

        let current = await downloadSeasonEpisodes(seriesID: tvID, season: from, key: key)?.last
        guard await stillCurrent() else { return .unavailable }
        observations.observe(finaleID: current?.id)
        // The successor response can disprove a saved binding even without an outgoing season response.
        guard current != nil || saved != nil else { return observations.incompleteResult }
        let next = await downloadSeasonEpisodes(seriesID: tvID, season: series.season(season + 1), key: key)?.first
        guard await stillCurrent() else { return .unavailable }
        observations.observe(successorID: next?.id)
        guard let current, current.episodeNumber == episode, let next, next.episodeNumber == 1,
              current.id != next.id else { return observations.incompleteResult }
        return .verified(DownloadSeasonBoundary(libraryID: libraryID,
            finaleVideoID: "\(libraryID):\(season):\(episode)", successorVideoID: "\(libraryID):\(season + 1):1",
            season: season, finaleEpisode: episode, tmdbSeriesID: tvID,
            tmdbFinaleID: current.id, tmdbSuccessorID: next.id))
    }

    /// Season poster art for a series, keyed by season number (0 = Specials), from /3/tv/{id}. Accepts the
    /// catalog id forms the detail page carries (`tt…` resolved through /find, or `tmdb:<id>`); any other id,
    /// a miss or an error returns [:] and the season selector falls back to the series poster.
    static func seasonPosters(metaID: String, postPlay: PostPlayCatalog? = nil) async -> [Int: String] {
        let tvID: Int?
        let verified: Bool
        if metaID.hasPrefix("tmdb:") {
            tvID = Int(metaID.dropFirst("tmdb:".count))
            verified = true
        } else {
            let match = await numericCatalogMatch(imdbID: metaID, type: "series")
            tvID = match?.id
            verified = match?.verified == true
        }
        guard let tvID, tvID > 0 else { return [:] }
        let key = ApiKeys.effectiveTMDBKey()
        guard let show = await get("/tv/\(tvID)?api_key=\(key)"),
              let seasons = show["seasons"] as? [[String: Any]] else { return [:] }
        if let postPlay, verified, !Task.isCancelled, let data = try? JSONSerialization.data(withJSONObject: show) {
            let day = ISO8601DateFormatter()
            day.formatOptions = [.withFullDate]
            let evidence = PostPlayPolicy.Finale(data: data, requestedID: tvID, today: day.string(from: Date()))
            await postPlay.setFinale(evidence)
        }
        var posters: [Int: String] = [:]
        for season in seasons {
            guard let number = season["season_number"] as? Int,
                  let path = season["poster_path"] as? String, !path.isEmpty else { continue }
            posters[number] = "https://image.tmdb.org/t/p/w342\(path)"
        }
        return posters
    }

    /// One of a title's videos for the Trailers & Extras row. YouTube only: the site the trailer player plays.
    struct TitleVideo: Identifiable, Hashable, Sendable {
        let key: String
        let name: String
        /// TMDB's type: Trailer, Teaser, Featurette, Behind the Scenes, Clip, Bloopers.
        let kind: String
        let official: Bool
        let language: String
        let published: String?
        /// The tallest picture TMDB lists for it: 480, 720, 1080 and so on.
        var size: Int?
        var isBelowHD: Bool { (size ?? 720) < 720 }
        var id: String { key }
        var thumbnail: URL? { URL(string: "https://i.ytimg.com/vi/\(key)/hqdefault.jpg") }
    }

    private static let videoKindRank: [String: Int] = [
        "trailer": 0, "teaser": 1, "featurette": 2, "behind the scenes": 3, "clip": 4, "bloopers": 5,
    ]

    /// A title's trailers, teasers, featurettes, clips and behind-the-scenes videos from /3/{tv|movie}/{id}/videos,
    /// in the viewer's trailer languages first, then English, then everything else; within that, by kind
    /// (trailers lead), official before unofficial, HD before smaller, newest first. Fail-soft: [] on any miss.
    static func titleVideos(metaID: String, type: String, limit: Int = 16) async -> [TitleVideo] {
        let media = type == "series" ? "tv" : "movie"
        let tmdbID: Int?
        if metaID.hasPrefix("tmdb:") {
            tmdbID = metaID.split(separator: ":").last.flatMap { Int($0) }
        } else {
            tmdbID = await tmdbNumericID(imdbID: metaID, type: type)
        }
        guard let tmdbID, tmdbID > 0 else { return [] }
        let preferred = preferredTrailerLanguages
        let languages = (preferred + ["en", "null"]).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let key = ApiKeys.effectiveTMDBKey()
        guard let obj = await get("/\(media)/\(tmdbID)/videos?api_key=\(key)&include_video_language=\(languages.joined(separator: ","))"),
              let results = obj["results"] as? [[String: Any]] else { return [] }
        return rankTitleVideos(results, preferredLanguages: preferred, limit: limit)
    }

    /// Pure ordering for `titleVideos`, kept separate so it is testable without the network.
    static func rankTitleVideos(_ results: [[String: Any]], preferredLanguages: [String], limit: Int) -> [TitleVideo] {
        var seen = Set<String>()
        let videos: [TitleVideo] = results.compactMap { v in
            guard (v["site"] as? String)?.lowercased() == "youtube",
                  let key = v["key"] as? String, !key.isEmpty, seen.insert(key).inserted,
                  let kind = v["type"] as? String, videoKindRank[kind.lowercased()] != nil else { return nil }
            let name = (v["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return TitleVideo(key: key, name: (name?.isEmpty == false ? name! : kind), kind: kind,
                              official: v["official"] as? Bool ?? false,
                              language: ((v["iso_639_1"] as? String) ?? "").lowercased(),
                              published: v["published_at"] as? String, size: v["size"] as? Int)
        }
        func languageRank(_ video: TitleVideo) -> Int {
            if let index = preferredLanguages.firstIndex(of: video.language) { return index }
            return video.language == "en" ? preferredLanguages.count : preferredLanguages.count + 1
        }
        return videos.sorted { a, b in
            let la = languageRank(a), lb = languageRank(b)
            if la != lb { return la < lb }
            let ka = videoKindRank[a.kind.lowercased()] ?? 9, kb = videoKindRank[b.kind.lowercased()] ?? 9
            if ka != kb { return ka < kb }
            if a.official != b.official { return a.official }
            if a.isBelowHD != b.isBelowHD { return b.isBelowHD }
            return (a.published ?? "") > (b.published ?? "")
        }
        .prefix(limit).map { $0 }
    }

    /// Reuse guest credits from the existing fallback season response. A scores hit never
    /// starts another request. A cross-media fallback cannot establish an episode identity.
    static func detailSeason(metaID: String, season: Int) async -> DetailSeason {
        guard (0...999).contains(season), !Task.isCancelled,
              metaID.hasPrefix("tmdb:") || HomeProjection.identity(type: "series", id: metaID) != nil else { return .init() }
        if let scores = await VortXRatingsClient.episodes(seriesID: metaID, season: season), !scores.isEmpty {
            guard !Task.isCancelled else { return .init() }
            var result = DetailSeason()
            for (number, score) in scores where number > 0 {
                let valid = EpisodeScores(imdb: EpisodeNavigator.rating(score.imdb),
                    tmdb: score.tmdb.flatMap { (1...100).contains($0) ? $0 : nil },
                    trakt: score.trakt.flatMap { (1...100).contains($0) ? $0 : nil })
                if valid.headline != nil { result.scores[number] = valid }
            }
            return result
        }
        guard !Task.isCancelled else { return .init() }
        let id: Int
        if metaID.hasPrefix("tmdb:"), let numeric = Int(metaID.dropFirst(5)),
           numeric > 0, metaID == "tmdb:\(numeric)" {
            id = numeric
        } else if let match = await numericCatalogMatch(imdbID: metaID, type: "series"), match.verified {
            id = match.id
        } else { return .init() }
        let key = ApiKeys.effectiveTMDBKey()
        guard !Task.isCancelled, let response = await get("/tv/\(id)/season/\(season)?api_key=\(key)"),
              !Task.isCancelled else { return .init() }
        return DetailSeason.parse(response, series: id, season: season)
    }

    /// Per-episode TMDB ratings for one season (episode number to vote average) from /3/tv/{id}/season/{n}.
    /// Episodes with fewer than five votes are left out, so a chip never shows a two-vote 10.0. Fail-soft: [:].
    static func seasonEpisodeRatings(metaID: String, season: Int) async -> [Int: Double] {
        let tvID: Int?
        if metaID.hasPrefix("tmdb:") {
            tvID = Int(metaID.dropFirst("tmdb:".count))
        } else {
            tvID = await tmdbNumericID(imdbID: metaID, type: "series")
        }
        guard let tvID, tvID > 0, season >= 0 else { return [:] }
        let key = ApiKeys.effectiveTMDBKey()
        guard let obj = await get("/tv/\(tvID)/season/\(season)?api_key=\(key)"),
              let episodes = obj["episodes"] as? [[String: Any]] else { return [:] }
        var ratings: [Int: Double] = [:]
        for episode in episodes {
            guard let number = episode["episode_number"] as? Int,
                  let average = (episode["vote_average"] as? NSNumber)?.doubleValue, average > 0,
                  (episode["vote_count"] as? Int ?? 0) >= 5 else { continue }
            ratings[number] = average
        }
        return ratings
    }

    /// Per-episode scores for one season: the VortX ratings service (IMDb, TMDB, Trakt) first, then TMDB
    /// directly, so a service outage or a `tmdb:` id still shows the TMDB score. Fail-soft: [:].
    static func seasonEpisodeScores(metaID: String, season: Int) async -> [Int: EpisodeScores] {
        if let scores = await VortXRatingsClient.episodes(seriesID: metaID, season: season), !scores.isEmpty {
            return scores
        }
        return await seasonEpisodeRatings(metaID: metaID, season: season)
            .mapValues { EpisodeScores(imdb: nil, tmdb: Int(($0 * 10).rounded()), trakt: nil) }
    }

    /// A season's standout episodes: the best-rated one(s), when at least three episodes are rated and the best
    /// reaches 8.0. Ties all count.
    static func topRatedEpisodes(_ ratings: [Int: Double]) -> Set<Int> {
        guard ratings.count >= 3, let best = ratings.values.max(), best >= 8.0 else { return [] }
        return Set(ratings.filter { $0.value >= best - 0.0001 }.keys)
    }

    /// A person's filmography via /3/person/{id}/combined_credits, mapped onto the same `MetaPreview` cards the
    /// hub rails use: id = "tmdb:<id>", type from `media_type`, name from title/name, poster from poster_path.
    /// Deduped by id; entries with no poster or no title are dropped; sorted newest first (undated last), then by
    /// popularity. Fail-soft: [] on a non-positive id or any error, matching this file's fail-soft contract.
    static func personCredits(id: Int) async -> [PersonCredit] {
        guard id > 0 else { return [] }
        let key = ApiKeys.effectiveTMDBKey()
        guard let obj = await get("/person/\(id)/combined_credits?api_key=\(key)"),
              HomeProjection.providerID(obj["id"]) == id,
              let cast = obj["cast"] as? [[String: Any]] else { return [] }
        var seen = Set<String>()
        let ranked: [(preview: MetaPreview, popularity: Double, date: String)] = cast.compactMap { entry in
            guard let tid = HomeProjection.providerID(entry["id"]) else { return nil }
            guard let media = entry["media_type"] as? String, media == "movie" || media == "tv" else { return nil }
            guard let name = ((entry["title"] as? String) ?? (entry["name"] as? String)), !name.isEmpty,
                  let posterPath = entry["poster_path"] as? String, !posterPath.isEmpty else { return nil }
            let cid = "tmdb:\(tid)"
            guard seen.insert("\(media):\(cid)").inserted else { return nil }
            let popularity = (entry["popularity"] as? Double) ?? 0
            let date = ((entry["release_date"] as? String) ?? (entry["first_air_date"] as? String)) ?? ""
            let preview = MetaPreview(id: cid, type: media == "tv" ? "series" : "movie", name: name,
                                      poster: "https://image.tmdb.org/t/p/w342\(posterPath)",
                                      posterShape: "poster", popularity: popularity)
            return (preview, popularity, date)
        }
        return ranked.sorted { a, b in
            if a.date.isEmpty != b.date.isEmpty { return !a.date.isEmpty }
            return a.date != b.date ? a.date > b.date : a.popularity > b.popularity
        }.map { PersonCredit(preview: $0.preview, date: $0.date) }
    }

    /// VortX's keyless catalog edge: a cached, app-gated TMDB proxy that injects OUR key server-side, so
    /// users with no TMDB key still get the hub. Path here mirrors TMDB's /3 namespace. Sourced from the
    /// RemoteConfig `endpoints.catalogs` dial (validated https + *.vortx.tv host, else baked default), so the
    /// owner can repoint the catalog edge with no app update. Baked default `https://catalogs.vortx.tv/3` ==
    /// the shipping value; a null/invalid remote endpoint keeps that default.
    private static var edgeBase: String { RemoteConfig.snapshot.catalogsEndpoint.absoluteString }

    /// Single fetch choke point. ROUTE by whether the user supplied their OWN TMDB key:
    ///   - user key present -> talk to TMDB directly, with a bounded edge fallback for public metadata;
    ///   - no user key      -> route through the keyless edge (it injects its own key + caches), signed so
    ///                          the gate attributes the call to VortX. The bundled key is stripped from the
    ///                          path on this route; if the edge is unreachable we fall back to TMDB direct
    ///                          with the bundled key (the path still carries it) so the hub degrades, never
    ///                          dies. `path` is "/...?api_key=<effective>&...".
    private static func get(_ path: String, publicCatalog: Bool = false,
                            current: (@MainActor @Sendable () -> Bool)? = nil) async -> [String: Any]? {
        if case .ok(let obj) = await getResult(path, publicCatalog: publicCatalog, current: current) { return obj }
        return nil
    }

    /// A single TMDB GET's TYPED outcome. `get` collapses everything to nil, which makes a 429/offline blip
    /// indistinguishable from a genuine 200-with-nothing; callers that must tell those apart (the honest
    /// empty-state, and the external-id resolve that must NOT downgrade a real tt title on a transient error)
    /// use this instead.
    enum FetchError: Equatable { case transport, rateLimited, http(Int), parse }
    enum FetchResult { case ok([String: Any]); case failure(FetchError) }

    // A slow direct connection should not make every card and external-ID batch pay the same timeout.
    // Back off briefly after a successful public-edge fallback and retry direct on a later request.
    private actor CatalogDirectBackoff {
        private var recovery: (key: SHA256.Digest, retryAfter: ContinuousClock.Instant)?

        func prefersEdge(for key: SHA256.Digest) -> Bool {
            guard let recovery, recovery.key == key else { return false }
            return ContinuousClock.now < recovery.retryAfter
        }

        func recordEdgeRecovery(for key: SHA256.Digest) {
            recovery = (key, ContinuousClock.now.advanced(by: .seconds(60)))
        }

        func recordDirectRecovery(for key: SHA256.Digest) {
            if recovery?.key == key { recovery = nil }
        }
    }

    private static let catalogDirectBackoff = CatalogDirectBackoff()
    private static let catalogSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        return URLSession(configuration: config)
    }()

    /// For public metadata, try the custom key directly, then try the keyless VortX catalog edge
    /// on failure. A successful empty result is still authoritative. Other paths keep direct routing.
    static func getResult(_ path: String, publicCatalog: Bool = false,
                          current: (@MainActor @Sendable () -> Bool)? = nil) async -> FetchResult {
        let session = publicCatalog ? catalogSession : URLSession.shared
        let customKey = ApiKeys.tmdbKey()
        let directURL = publicCatalog ? catalogDirectURL(forPath: path, customKey: customKey) : URL(string: host + path)
        if let customKey {
            guard publicCatalog, let edge = edgeURL(forPath: path) else {
                return await fetchResult(directURL, sign: false, session: session, current: current)
            }
            let key = SHA256.hash(data: Data(customKey.utf8))
            if await catalogDirectBackoff.prefersEdge(for: key) {
                let alternate = await fetchResult(edge, sign: true, session: session, current: current)
                if case .ok = alternate { return alternate }
                let direct = await fetchResult(directURL, sign: false, session: session, current: current)
                if case .ok = direct { await catalogDirectBackoff.recordDirectRecovery(for: key) }
                return direct
            }
            let direct = await fetchResult(directURL, sign: false, session: session, current: current)
            guard !Task.isCancelled else { return direct }
            guard case .failure(let error) = direct else {
                await catalogDirectBackoff.recordDirectRecovery(for: key)
                return direct
            }
            let alternate = await fetchResult(edge, sign: true, session: session, current: current)
            if case .ok = alternate {
                if shouldBackOffCatalogDirect(after: error) { await catalogDirectBackoff.recordEdgeRecovery(for: key) }
                return alternate
            }
            return direct
        }
        if let edgeURL = edgeURL(forPath: path) {
            let edge = await fetchResult(edgeURL, sign: true, session: session, current: current)
            if case .ok = edge { return edge }
            if Task.isCancelled { return edge }
        }
        return await fetchResult(directURL, sign: false, session: session, current: current)
    }

    private static func shouldBackOffCatalogDirect(after error: FetchError) -> Bool {
        switch error {
        case .transport, .rateLimited: return true
        case .http(let status): return status == 401 || status == 403 || (500..<600).contains(status)
        case .parse: return false
        }
    }

    /// Public paths contain only the bundled key and catalog filters. Inject the custom key only after
    /// choosing the official direct host, using a query item so its bytes cannot create extra parameters.
    private static func catalogDirectURL(forPath path: String, customKey: String?) -> URL? {
        guard let customKey else { return URL(string: host + path) }
        guard var comps = URLComponents(string: host + path) else { return nil }
        var query = (comps.queryItems ?? []).filter { $0.name.caseInsensitiveCompare("api_key") != .orderedSame }
        query.append(URLQueryItem(name: "api_key", value: customKey))
        comps.queryItems = query
        return comps.url
    }

    /// Build the edge URL for a TMDB path: prefix /3 (already in `host` for direct calls) and DROP the
    /// `api_key` param, since the worker injects its own key server-side.
    private static func edgeURL(forPath path: String) -> URL? {
        guard var comps = URLComponents(string: edgeBase + path) else { return nil }
        comps.queryItems = (comps.queryItems ?? []).filter { $0.name.caseInsensitiveCompare("api_key") != .orderedSame }
        if comps.queryItems?.isEmpty == true { comps.queryItems = nil }
        return comps.url
    }

    /// GET + decode JSON. Signs the request via `VortXEdgeAuth` when `sign` (only our edge host is gated;
    /// the helper no-ops for any other host), so the same call is safe whether it targets TMDB or the edge.
    private static func fetchJSON(_ url: URL?, sign: Bool) async -> [String: Any]? {
        if case .ok(let obj) = await fetchResult(url, sign: sign) { return obj }
        return nil
    }

    /// GET + decode JSON to a TYPED result: `.ok` on a 200 with a JSON object, else `.failure` classifying
    /// WHY (a thrown request -> transport, HTTP 429 -> rateLimited, other non-200 -> http, a 200 whose body
    /// is not a JSON object -> parse). Signs the edge host exactly like `fetchJSON`.
    private static func fetchResult(_ url: URL?, sign: Bool, session: URLSession = .shared,
                                    current: (@MainActor @Sendable () -> Bool)? = nil) async -> FetchResult {
        guard !Task.isCancelled, let url else { return .failure(.transport) }
        var req = URLRequest(url: url)
        if sign { VortXEdgeAuth.sign(&req) }
        // A slow edge failure may outlive a key or profile. Recheck before every direct retry too.
        guard !Task.isCancelled, await current?() != false else { return .failure(.transport) }
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { return .failure(code == 429 ? .rateLimited : .http(code)) }
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return .failure(.parse)
            }
            return .ok(obj)
        } catch { return .failure(.transport) }
    }

    /// Resolve a supported catalog ID shape to an IMDb `tt` ID through the same keyless edge path as the
    /// rest of TMDBClient. Typed TMDB IDs honor their explicit media kind. Untyped TMDB IDs try the
    /// caller's media guess and then the other kind. TVDB IDs first map through TMDB `/find`, then use
    /// the returned TMDB media and ID for `/external_ids`.
    static func imdbID(forCatalogID cid: String, type: String,
                       recommendation: (@MainActor @Sendable () -> Bool)? = nil) async -> String? {
        // A detail can recover a mistyped route. A history suggestion must never use another namespace.
        let strict = recommendation != nil
        guard !Task.isCancelled, await recommendation?() != false else { return nil }
        let key = ApiKeys.effectiveTMDBKey()

        let guessedPrimary: DetailMetaRecoveryPolicy.TMDBMedia = type == "series" ? .tv : .movie
        let guessedSecondary: DetailMetaRecoveryPolicy.TMDBMedia = guessedPrimary == .tv ? .movie : .tv
        var mediaOrder = strict ? [guessedPrimary] : [guessedPrimary, guessedSecondary]
        let tmdbID: Int

        // A Kitsu id names nothing TMDB can look up, so map it to a shape that does FIRST and resolve that
        // shape below unchanged. Verified end to end on kitsu:460: mappings -> thetvdb/series 252696 ->
        // /find -> tv 57911 -> external_ids -> tt0069576.
        var shape = DetailMetaRecoveryPolicy.catalogIDShape(cid)
        if case .kitsu(let kitsuID) = shape {
            guard let mapped = await kitsuMappedShape(forKitsuID: kitsuID, current: recommendation) else { return nil }
            guard !Task.isCancelled, await recommendation?() != false else { return nil }
            shape = mapped
        }

        switch shape {
        case .imdb(let imdb):
            return imdb
        case .tmdb(let id, let explicitMedia):
            tmdbID = id
            if let explicitMedia {
                guard !strict || explicitMedia == guessedPrimary else { return nil }
                if !strict { mediaOrder = [explicitMedia, explicitMedia == .tv ? .movie : .tv] }
            }
        case .tvdb(let tvdbID):
            guard let match = await tmdbMatch(
                forTVDBID: tvdbID,
                mediaOrder: mediaOrder,
                key: key, current: recommendation
            ) else { return nil }
            tmdbID = match.id
            if !strict { mediaOrder = [match.media, match.media == .tv ? .movie : .tv] }
        case .kitsu:
            return nil   // unreachable: mapped to a TMDB-answerable shape above, or already bailed
        case .unsupported:
            return nil
        }

        for media in mediaOrder {
            guard !Task.isCancelled, await recommendation?() != false else { return nil }
            if let ext = await get("/\(media.rawValue)/\(tmdbID)/external_ids?api_key=\(key)", current: recommendation),
               !strict || HomeProjection.providerID(ext["id"]) == tmdbID,
               let imdb = ext["imdb_id"] as? String, imdb.hasPrefix("tt") {
                return imdb
            }
        }
        return nil
    }

    /// Kitsu's own mappings endpoint (`kitsu.io`, keyless, the same public API `AniSkipService` already uses
    /// to turn a `kitsu:` id into a MAL id) rewritten as a catalog-ID shape TMDB can answer. Preference order
    /// is most-direct-first: a straight IMDb mapping when one exists, then TMDB, then TheTVDB (which then
    /// takes the identical `/find` hop a native `tvdb:` catalog id takes).
    ///
    /// Fail-soft in every branch: an unmapped anime, a 404, or a network error yields nil and recovery ends
    /// exactly where it does today, so this can only ever add resolutions.
    private static func kitsuMappedShape(
        forKitsuID kitsuID: Int, current: (@MainActor @Sendable () -> Bool)?
    ) async -> DetailMetaRecoveryPolicy.CatalogIDShape? {
        // JSON:API paginates, and its DEFAULT page size is 10. A popular title carries more mapping rows than
        // that (every tracker site plus per-season entries), and the imdb/tmdb/thetvdb rows are not guaranteed
        // to be on the first page, so an unpaginated request could truthfully answer 200 with the mapping we
        // need missing. 20 covers the observed row counts in one request; anything past it stays unresolved
        // exactly as it does today (fail-soft, so this can still only ever add resolutions).
        // The brackets are written PRE-ENCODED: `page[limit]` is the JSON:API spelling, but a bare `[` is not a
        // legal query character, and how leniently `URL(string:)` treats one has changed across OS versions.
        // `%5B`/`%5D` parses identically everywhere and reaches Kitsu as the same parameter, so the request can
        // never turn into a nil url (which would silently disable this whole recovery hop).
        guard let url = URL(string: "https://kitsu.io/api/edge/anime/\(kitsuID)/mappings?page%5Blimit%5D=20")
        else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("application/vnd.api+json", forHTTPHeaderField: "Accept")
        guard !Task.isCancelled, await current?() != false,
              let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = obj["data"] as? [[String: Any]] else { return nil }

        var sites: [String: String] = [:]
        for row in rows {
            guard let attrs = row["attributes"] as? [String: Any],
                  let site = (attrs["externalSite"] as? String)?.lowercased(),
                  let external = attrs["externalId"] as? String,
                  !external.isEmpty,
                  sites[site] == nil else { continue }   // first mapping per site wins
            sites[site] = external
        }

        if let imdb = sites["imdb"],
           case .imdb(let value) = DetailMetaRecoveryPolicy.catalogIDShape(imdb) {
            return .imdb(value)
        }
        if let movie = sites["themoviedb/movie"], let id = Int(movie) { return .tmdb(id, media: .movie) }
        if let tv = sites["themoviedb/tv"], let id = Int(tv) { return .tmdb(id, media: .tv) }
        // Kitsu publishes BOTH "thetvdb/series" (a bare series id) and "thetvdb" (a "series/season" pair);
        // take the leading component so either form resolves to the series id.
        if let tvdb = sites["thetvdb/series"] ?? sites["thetvdb"],
           let leading = tvdb.split(separator: "/").first,
           let id = Int(leading) {
            return .tvdb(id)
        }
        return nil
    }

    private static func tmdbMatch(
        forTVDBID tvdbID: Int,
        mediaOrder: [DetailMetaRecoveryPolicy.TMDBMedia],
        key: String, current: (@MainActor @Sendable () -> Bool)?
    ) async -> (id: Int, media: DetailMetaRecoveryPolicy.TMDBMedia)? {
        let strict = current != nil
        guard let result = await get(
            "/find/\(tvdbID)?external_source=tvdb_id&api_key=\(key)", current: current
        ) else { return nil }

        for media in mediaOrder {
            let resultKey = media == .tv ? "tv_results" : "movie_results"
            guard let matches = result[resultKey] as? [[String: Any]], let first = matches.first,
                  !strict || (matches.count == 1 && (first["media_type"] == nil || first["media_type"] as? String == media.rawValue)),
                  let id = HomeProjection.providerID(first["id"]) else { continue }
            return (id, media)
        }
        return nil
    }

}

/// Session cache for `TMDBClient.providerRegions`: a selected provider's carried regions change rarely, yet a
/// service grid resolves them on EVERY sub-catalog pill load, so memoize the POSITIVE result per canonical
/// provider id (with in-flight de-dup so N pills issue ONE listing fetch, not N). Mirrors LandscapeBackdropCache:
/// a transient `.failed` is deliberately NOT cached, so a throttled / offline lookup retries on the next load
/// instead of latching the grid to the user region alone for the whole session.
private actor ProviderRegionsCache {
    static let shared = ProviderRegionsCache()

    private var cache: [Int: CatalogRowResolution.ProviderRegionLookup] = [:]
    private var inflight: [Int: Task<CatalogRowResolution.ProviderRegionLookup, Never>] = [:]

    func regions(for canonicalID: Int) async -> CatalogRowResolution.ProviderRegionLookup {
        if let hit = cache[canonicalID] { return hit }
        if let task = inflight[canonicalID] { return await task.value }
        let task = Task { await TMDBClient.fetchProviderRegions(canonicalID: canonicalID) }
        inflight[canonicalID] = task
        let result = await task.value
        if case .resolved = result { cache[canonicalID] = result }   // never latch a transient failure
        inflight[canonicalID] = nil
        return result
    }
}
