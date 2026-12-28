import Foundation

/// Only a manual gesture on a released, unique series episode can describe a prefix.
/// Never infer missing episodes or use a visible season, filtered rail or playback order.
struct EpisodeWatchPrefix: Equatable, Sendable {
    let ids: [String]
    let season: Int
    let episode: Int
    let hasGaps: Bool
    let preserved: Int

    /// Resolve the exact provider chosen for the detail. Engine arrival order can differ
    /// from display order, even when two providers report identical episode coordinates.
    static func inventory(_ items: [VortxJSON], title: String, provider: String) -> [VortxJSON]? {
        let matches = items.filter { $0["request"]?["base"] == .string(provider) }
        guard !provider.isEmpty, matches.count == 1, let entry = matches.first,
              let path = entry["request"]?["path"], path["id"] == .string(title),
              path["resource"] == .string("meta"), path["type"] == .string("series"),
              let content = entry["content"], content["type"] == .string("Ready"),
              let ready = content["content"], ready["type"] == .string("series"),
              ready["id"] == .string(title), !isScheduled(ready) else { return nil }
        return ready["videos"]?.array
    }

    static func review(title: String, through anchor: CoreVideo, videos: [CoreVideo],
                       inventory: [VortxJSON], playback: VortxJSON, library: VortxJSON, now: Date) throws -> Self? {
        try Task.checkCancellation()
        guard validHistoryID(title), videos.count <= 50_000,
              let season = anchor.season, season > 0, let episode = anchor.episode, episode > 0,
              videos.contains(anchor), matches(videos, inventory: inventory),
              case .object(let aliases) = library["resumeVault"]?["aliases"] ?? .object([:]),
              let keys = HistoryKeys(aliases) else { return nil }
        let titleKey = keys.key(title)
        guard !titleKey.isEmpty else { return nil }
        var units = [String: String](), excluded = Set<String>()
        for (video, raw) in zip(videos, inventory) {
            try Task.checkCancellation()
            guard let id = raw["id"]?.stringValue else { return nil }
            let key = keys.key(id)
            if let previous = units.updateValue(id, forKey: key) {
                excluded.insert(previous)
                excluded.insert(id)
            }
            if key.isEmpty || key == titleKey || !video.labelScope.allows(title) || !isRegularEpisode(raw, title: title) {
                excluded.insert(id)
            }
        }
        // The chart checks duplicate IDs across *all* rows (even rows with no coordinates),
        // coordinate conflicts, catalogue ID disagreements and strictly parsed release dates.
        let seasons = try EpisodeChart.rows(.init(title: title, videos: videos, watched: nil,
                                                  spoilerSafe: true, ratings: [:]), now: now)
        var ids: [String] = []
        var previousSeason = 0
        var gaps = false
        for group in seasons where group.id > 0 && group.id <= season {
            if group.id - previousSeason != 1 { gaps = true }
            previousSeason = group.id
            var previousEpisode = 0
            for cell in group.cells where cell.number > 0 {
                try Task.checkCancellation()
                if group.id == season && cell.number > episode { break }
                guard let target = cell.target, !cell.undated, !excluded.contains(target.videoID),
                      eligibleID(target.videoID, title: title) else { gaps = true; continue }
                if cell.number - previousEpisode != 1 { gaps = true }
                previousEpisode = cell.number
                ids.append(target.videoID)
            }
            if previousEpisode == 0 { gaps = true }
        }
        guard ids.last == anchor.id,
              let untouched = try untouchedIDs(ids, titleKey: titleKey, keys: keys,
                                                playback: playback, library: library) else { return nil }
        return Self(ids: ids.filter(untouched.contains), season: season, episode: episode,
                    hasGaps: gaps, preserved: ids.count - untouched.count)
    }

    /// The display can briefly trail a new provider response for the same series.
    /// Match the fields that can change eligibility against the accepted inventory.
    static func matches(_ videos: [CoreVideo], inventory: [VortxJSON]) -> Bool {
        guard videos.count == inventory.count else { return false }
        func number(_ value: VortxJSON?) -> Int? {
            if case .integer(let n) = value { return Int(exactly: n) }
            return value?.projectedUInt64.flatMap(Int.init(exactly:))
        }
        return zip(videos, inventory).allSatisfy { video, raw in
            raw["id"] == .string(video.id) && number(raw["season"]) == video.season
                && number(raw["episode"]) == video.episode && raw["released"]?.stringValue == video.released
        }
    }

    /// A provider may put its schedule flags on the item or in its behaviour hints.
    static func isScheduled(_ raw: VortxJSON) -> Bool {
        for item in [raw, raw["behaviorHints"]].compactMap({ $0 }) {
            for key in ["live", "isLive", "scheduled", "isScheduled", "hasScheduledVideos"] {
                if let value = item[key], value != .null && value != .bool(false) { return true }
            }
        }
        return raw["type"] == .string("live")
    }

    private static func isRegularEpisode(_ raw: VortxJSON, title: String) -> Bool {
        guard !isScheduled(raw) else { return false }
        if let type = raw["type"], type != .null, type.stringValue?.lowercased() != "episode" { return false }
        for item in [raw, raw["behaviorHints"]].compactMap({ $0 }) {
            for key in ["metaId", "seriesId", "parentId"] {
                if let id = item[key], id != .null, id != .string(title) { return false }
            }
            if let id = item["videoId"], id != .null, id != raw["id"] { return false }
            if let released = item["isReleased"], released != .null, released != .bool(true) { return false }
            for key in ["isSpecial", "special", "isTrailer", "partId", "partNumber"] {
                if let value = item[key], value != .null && value != .bool(false) { return false }
            }
        }
        return true
    }

    private static func validHistoryID(_ id: String) -> Bool {
        guard PortableWatchHistory.validID(id) else { return false }
        let key = id.lowercased()
        guard !["null", "undefined", "nil", "unknown", "none"].contains(key) else { return false }
        // A part label is not an episode. Never strip a suffix to invent another ID.
        return key.range(of: #"(?:^|[:._-])(?:part|pt|disc|disk|cd)[:._-]*[0-9]+(?:$|[:._-])"#,
                         options: .regularExpression) == nil
    }

    private static func eligibleID(_ id: String, title: String) -> Bool {
        guard validHistoryID(id) else { return false }
        if id.hasPrefix(title + ":"), !title.lowercased().hasPrefix("kitsu:") {
            let parts = id.dropFirst(title.count + 1).split(separator: ":", omittingEmptySubsequences: false)
            if parts.first?.first?.isNumber == true {
                return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
            }
        }
        return true
    }

    /// Comparison only. An alias can veto a mark but can never supply a new video ID.
    /// Keep the episode suffix when the active profile recorded only a title alias.
    private struct HistoryKeys {
        var aliases = [String: String]()

        init?(_ table: [String: VortxJSON]) {
            for (raw, target) in table {
                guard let target = target.stringValue, !target.isEmpty else { return nil }
                let from = Self.spelling(raw), to = Self.spelling(target)
                if from != to, let previous = aliases.updateValue(to, forKey: from), previous != to { return nil }
            }
        }

        private static func spelling(_ id: String) -> String {
            let lower = id.lowercased()
            if lower.hasPrefix("imdb:tt") { return String(lower.dropFirst(5)) }
            if lower.hasPrefix("tt"), lower.dropFirst(2).first?.isNumber == true { return lower }
            if lower.hasPrefix("tmdb:") {
                for prefix in ["tmdb:tv:", "tmdb:series:", "tmdb:show:"] where lower.hasPrefix(prefix) {
                    return "tmdb:" + lower.dropFirst(prefix.count)
                }
                return lower
            }
            return id
        }

        func key(_ id: String) -> String {
            var current = Self.spelling(id)
            guard !aliases.isEmpty else { return current }
            for _ in 0..<16 {
                if let next = aliases[current] { current = next; continue }
                guard let last = current.lastIndex(of: ":"),
                      let first = current[..<last].lastIndex(of: ":"),
                      let next = aliases[String(current[..<first])],
                      Int(current[current.index(after: first)..<last]) != nil,
                      Int(current[current.index(after: last)...]) != nil else { return current }
                current = next + current[first...]
            }
            return "" // A cycle or an unusually long chain is not proof of identity.
        }
    }

    /// The visible tick set alone misses hidden resets, older resume positions and IDs
    /// already owned by another title. Only subtract from the reviewed inventory.
    private static func untouchedIDs(_ ids: [String], titleKey: String, keys: HistoryKeys,
                                     playback: VortxJSON, library: VortxJSON) throws -> Set<String>? {
        guard case .object = library, case .object(let titles) = playback["watchedTitles"],
              case .object(let watched) = playback["watchedVideoIdsByTitle"],
              case .object(let points) = playback["resumeById"], let history = playback["history"]?.array,
              let current = playback["continueWatching"]?.array,
              case .object(let log) = library["watchLog"] ?? .object([:]),
              case .object(let contexts) = library["watchContexts"] ?? .object([:]),
              case .object(let entries) = library["resumeVault"]?["entries"] ?? .object([:]) else { return nil }
        var candidates = [String: String]()
        for id in ids {
            try Task.checkCancellation()
            candidates[keys.key(id)] = id
        }
        // An unresolved title playhead or a title-wide retirement applies to every unit.
        for group in [points, entries, log, contexts, watched, titles] {
            for raw in group.keys {
                try Task.checkCancellation()
                let key = keys.key(raw)
                if key == titleKey {
                    if points[raw] != nil || entries[raw] != nil { return [] }
                    if let signal = log[raw] {
                        guard case .object = signal else { return nil }
                        for field in ["reset_at", "removed_at", "resume_at", "watched_at"] {
                            if let value = signal[field], value != .null, value.projectedUInt64 != 0 { return [] }
                        }
                    }
                }
                candidates.removeValue(forKey: key)
            }
        }
        for group in watched.values {
            guard let videos = group.array else { return nil }
            for video in videos {
                try Task.checkCancellation()
                guard let id = video.stringValue else { return nil }
                candidates.removeValue(forKey: keys.key(id))
            }
        }
        func protect(_ row: VortxJSON) throws -> Bool {
            try Task.checkCancellation()
            let owner = row["metaId"]?.stringValue ?? row["id"]?.stringValue
            if let owner {
                let key = keys.key(owner)
                if key == titleKey, let type = row["type"]?.stringValue, type != "series" { return false }
                candidates.removeValue(forKey: key)
            }
            if let id = row["videoId"]?.stringValue { candidates.removeValue(forKey: keys.key(id)) }
            if let id = row["state"]?["videoId"]?.stringValue { candidates.removeValue(forKey: keys.key(id)) }
            return true
        }
        for row in contexts.values where try !protect(row) { return nil }
        for rows in [history, current, library["items"]?.array ?? []] {
            for row in rows where try !protect(row) { return nil }
        }
        return Set(candidates.values)
    }
}
