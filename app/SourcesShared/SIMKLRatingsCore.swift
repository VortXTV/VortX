import Foundation

/// Local rating rules shared by the two independent, session-bound shadows.
/// A missing remote row never clears a rating. Pending edits are immutable until
/// exact acknowledgement. Only a newer remote edit can replace a settled score.
struct SIMKLRatingsCore: Equatable, Sendable {
    /// Valid SIMKL rating range. A value outside this is refused rather than clamped.
    static let validRange = 1...10
    /// Bound the file. Only PUSHED TOMBSTONES are ever pruned (oldest first): a real rating is the user's own
    /// data and is never auto-dropped, and an unpushed entry still owes SIMKL a write.
    static let entryCap = 5_000

    /// One rated title. `rating == nil` is a tombstone (the user explicitly cleared their rating).
    struct RatingEntry: Codable, Sendable, Equatable {
        var imdb: String?
        var tmdb: Int?
        var isSeries: Bool
        /// 1...10, or nil for "explicitly unrated" (tombstone).
        var rating: Int?
        /// When the user set (or cleared) this, in whichever client. The merge's newer-wins comparison key.
        var ratedAt: Date
        /// False while this edit still owes SIMKL a write. An unpushed entry is immune to read-back.
        var pushed: Bool
        // Missing on older protected snapshots. Those rows never authorise a write.
        var profileID: UUID?
        var editID: UUID?
        var season: Int?
        var episode: Int?
        var dropped: Bool?
        var unsent: Bool?
        var sentIMDb: Bool?
    }

    /// Entries by an opaque, stable primary key (never re-keyed once assigned; a later read-back may enrich an
    /// entry's ids). All lookup goes through `aliases`.
    private(set) var entries: [String: RatingEntry]
    /// Every id form an entry can be found by ("tt123…", "tmdb:456") -> its primary key. Rebuilt on any mutation.
    private var aliases: [String: String] = [:]

    init(entries: [String: RatingEntry] = [:]) {
        self.entries = entries
        rebuildAliases()
    }

    /// Only an exact namespace can own an edit. In particular, show 42 and movie 42 are unrelated.
    private static func prefix(series: Bool, season: Int?, episode: Int?, drop: Bool) -> String {
        if drop { return "drop:" }
        if let season, let episode { return "episode:\(season):\(episode):" }
        return series ? "series:" : "movie:"
    }

    func entry(imdb: String?, tmdb: Int?, isSeries: Bool,
               season: Int? = nil, episode: Int? = nil, drop: Bool = false) -> RatingEntry? {
        let prefix = Self.prefix(series: isSeries, season: season, episode: episode, drop: drop)
        guard let key = primaryKey(imdb: imdb, tmdb: tmdb, prefix: prefix),
              !key.isEmpty, let row = entries[key], row.isSeries == isSeries, row.season == season, row.episode == episode,
              (row.dropped == true) == drop, compatible(row, imdb: imdb, tmdb: tmdb) else { return nil }
        return row
    }

    func rating(imdb: String?, tmdb: Int?, isSeries: Bool = false) -> Int? {
        entry(imdb: imdb, tmdb: tmdb, isSeries: isSeries)?.rating
    }

    private func compatible(_ row: RatingEntry, imdb: String?, tmdb: Int?) -> Bool {
        if let imdb, let other = row.imdb, imdb != other { return false }
        if let tmdb, let other = row.tmdb, tmdb != other { return false }
        return true
    }

    private static func validIDs(_ imdb: String?, _ tmdb: Int?) -> Bool {
        if let imdb {
            guard (3...12).contains(imdb.utf8.count), imdb.hasPrefix("tt"),
                  imdb.utf8.dropFirst(2).allSatisfy({ (48...57).contains($0) }),
                  imdb.utf8.dropFirst(2).contains(where: { $0 != 48 }) else { return false }
        }
        if let tmdb, tmdb <= 0 || tmdb > Int32.max { return false }
        return imdb != nil || tmdb != nil
    }

    mutating func write(rating: Int?, imdb: String?, tmdb: Int?, isSeries: Bool,
                        season: Int? = nil, episode: Int? = nil, profileID: UUID? = nil, drop: Bool = false) -> RatingEntry? {
        guard Self.validIDs(imdb, tmdb), rating.map(Self.validRange.contains) != false,
              !drop || (isSeries && rating == nil && season == nil && episode == nil) else { return nil }
        if season != nil || episode != nil {
            guard isSeries, let season, let episode, (0...9999).contains(season),
                  (1...99999).contains(episode), rating != nil else { return nil }
        }
        let prefix = Self.prefix(series: isSeries, season: season, episode: episode, drop: drop)
        guard let key = primaryKey(imdb: imdb, tmdb: tmdb, prefix: prefix)
                ?? Self.makeKey(imdb: imdb, tmdb: tmdb, prefix: prefix) else { return nil }
        guard !key.isEmpty else { return nil }
        let known = entries[key]
        if let known {
            guard compatible(known, imdb: imdb, tmdb: tmdb), known.pushed,
                  known.profileID == nil || known.profileID == profileID else { return nil }
        }
        let row = RatingEntry(imdb: imdb ?? known?.imdb, tmdb: tmdb ?? known?.tmdb,
                              isSeries: isSeries, rating: rating, ratedAt: Date(), pushed: false,
                              profileID: profileID, editID: UUID(), season: season, episode: episode,
                              dropped: drop ? true : nil, sentIMDb: imdb != nil)
        entries[key] = row
        rebuildAliases()
        prune()
        return row
    }

    /// The original id, full-precision timestamp, score, viewer and unique edit token must still match.
    @discardableResult
    mutating func markPushed(_ pushed: RatingEntry) -> Bool {
        replace(pushed, pushed: true, unsent: nil) != nil
    }

    mutating func replace(_ original: RatingEntry, pushed: Bool, unsent: Bool?) -> RatingEntry? {
        guard !original.pushed, let id = original.editID,
              let key = entries.first(where: { $0.value.editID == id && $0.value == original })?.key else { return nil }
        var next = original
        next.pushed = pushed
        next.unsent = unsent
        if pushed { next.editID = nil }
        else if unsent == true { next.editID = UUID() } // A second tap on the same review cannot send again.
        entries[key] = next
        return next
    }

    // MARK: - Read-back (convergence, NOT authority)

    /// A neutral read-back row, flattened out of `SIMKLRatingsResponse` so `merge` stays independent of the wire
    /// envelope. `ratedAt` is nil when SIMKL's `user_rated_at` failed to parse, so such a row can fill an unseen
    /// title but can never win rule 4 against a known local entry.
    struct RemoteRating: Equatable {
        var imdb: String?
        var tmdb: Int?
        var isSeries: Bool
        var rating: Int
        var ratedAt: Date?
    }

    /// Flatten a decoded ratings response into neutral rows. Movies fold as movies; shows AND anime fold as
    /// series (anime is series to the detail page, exactly as `SIMKLWatchedCore` treats it). Rows with no
    /// usable id, or a rating outside 1...10, are dropped.
    static func remoteRatings(from response: SIMKLRatingsResponse) -> [RemoteRating] {
        var out: [RemoteRating] = []
        func fold(_ rows: [SIMKLRatingEntry]?, isSeries: Bool) {
            for row in rows ?? [] {
                let ids = isSeries ? row.show?.ids : row.movie?.ids
                guard let ids, isSeries ? row.movie == nil : row.show == nil else { continue }
                let imdb = (ids.imdb?.isEmpty == false) ? ids.imdb : nil
                let tmdb = ids.tmdb
                guard imdb != nil || tmdb != nil else { continue }
                guard validRange.contains(row.userRating) else { continue }
                out.append(RemoteRating(imdb: imdb, tmdb: tmdb, isSeries: isSeries,
                                        rating: row.userRating,
                                        ratedAt: row.userRatedAt.flatMap(SIMKLRatedAt.date(from:))))
            }
        }
        fold(response.movies, isSeries: false)
        fold(response.shows, isSeries: true)
        fold(response.anime, isSeries: true)
        return out
    }

    /// Fold SIMKL's rows into the shadow under the four rules. Returns `(valueChanged, dirty)`: `valueChanged`
    /// is what the user would see (a rating appeared or moved) and drives a repaint; `dirty` is anything that
    /// must reach the alias index + disk, INCLUDING a pure id enrichment that changes no value.
    @discardableResult
    mutating func merge(_ rows: [RemoteRating]) -> (valueChanged: Bool, dirty: Bool) {
        guard !rows.isEmpty else { return (false, false) }
        var valueChanged = false
        var dirty = false
        for row in rows {
            let imdb = (row.imdb?.isEmpty == false) ? row.imdb : nil
            let tmdb = row.tmdb
            guard Self.validIDs(imdb, tmdb), Self.validRange.contains(row.rating) else { continue }
            let prefix = Self.prefix(series: row.isSeries, season: nil, episode: nil, drop: false)
            guard let key = primaryKey(imdb: imdb, tmdb: tmdb, prefix: prefix) else {
                // Rule 4 (fill): a title the shadow has never heard of. Insert already-pushed; it came FROM
                // SIMKL, so it owes SIMKL nothing.
                guard let newKey = Self.makeKey(imdb: imdb, tmdb: tmdb, prefix: prefix),
                      entries[newKey] == nil else { continue }
                entries[newKey] = RatingEntry(imdb: imdb, tmdb: tmdb, isSeries: row.isSeries,
                                              rating: row.rating, ratedAt: row.ratedAt ?? Date(), pushed: true)
                valueChanged = true
                dirty = true
                continue
            }
            guard !key.isEmpty, var local = entries[key], local.pushed, compatible(local, imdb: imdb, tmdb: tmdb) else { continue }
            // Enrich ids either way (learning a tt id from SIMKL is not a value change, just makes the entry
            // findable from a tt-keyed page later).
            if local.imdb == nil, let imdb { local.imdb = imdb; entries[key] = local; dirty = true }
            if local.tmdb == nil, let tmdb { local.tmdb = tmdb; entries[key] = local; dirty = true }

            // Rule 4: adopt ONLY on a strictly newer remote stamp.
            guard let remoteAt = row.ratedAt, remoteAt > local.ratedAt else { continue }
            guard local.rating != row.rating else { continue }
            local.rating = row.rating
            local.ratedAt = remoteAt
            local.pushed = true
            entries[key] = local
            valueChanged = true
            dirty = true
        }
        // Rule 1 is enforced by absence of code: nothing above removes an entry for not being in `rows`.
        guard dirty else { return (false, false) }
        rebuildAliases()
        prune()
        return (valueChanged, true)
    }

    // MARK: - Disconnect

    /// Wipe the shadow on disconnect / sign-out so ratings do not leak into the next account on this device.
    mutating func wipe() {
        entries = [:]
        aliases = [:]
    }

    // MARK: - Keys + aliases (ported from TraktRatingsStore)

    private func primaryKey(imdb: String?, tmdb: Int?, prefix: String) -> String? {
        let first = imdb.flatMap { aliases[prefix + $0] }
        let second = tmdb.flatMap { aliases[prefix + "tmdb:\($0)"] }
        if let first, let second, first != second { return "" }
        return first ?? second
    }

    private static func makeKey(imdb: String?, tmdb: Int?, prefix: String) -> String? {
        if let imdb, !imdb.isEmpty { return prefix + imdb }
        if let tmdb { return prefix + "tmdb:\(tmdb)" }
        return nil
    }

    private mutating func rebuildAliases() {
        var next: [String: String] = [:]
        // More than one candidate means the alias is ambiguous. Preserve both rows, but never
        // infer ownership from their timestamps. Empty keys cannot own an edit.
        func claim(_ alias: String, _ key: String) {
            guard let held = next[alias] else { next[alias] = key; return }
            if held != key { next[alias] = "" }
        }
        for (key, entry) in entries {
            let prefix = Self.prefix(series: entry.isSeries, season: entry.season, episode: entry.episode,
                                     drop: entry.dropped == true)
            if let imdb = entry.imdb, !imdb.isEmpty { claim(prefix + imdb, key) }
            if let tmdb = entry.tmdb { claim(prefix + "tmdb:\(tmdb)", key) }
        }
        aliases = next
    }

    /// Keep the file bounded by dropping the OLDEST PUSHED TOMBSTONES only. A real rating is never auto-dropped;
    /// an unpushed entry still owes SIMKL a write.
    private mutating func prune() {
        guard entries.count > Self.entryCap else { return }
        let droppable = entries
            .filter { $0.value.rating == nil && $0.value.pushed && $0.value.dropped != true }
            .sorted { $0.value.ratedAt < $1.value.ratedAt }
        for (key, _) in droppable.prefix(entries.count - Self.entryCap) { entries.removeValue(forKey: key) }
        rebuildAliases()
    }
}
