import Foundation

/// An in-memory index of the current profile's latest dated records. A history
/// mark can be manual or imported. A position is evidence of saved progress only.
struct WatchHistoryCalendar: Sendable {
    struct Title: Hashable, Sendable {
        let type, id: String
    }

    struct Entry: Equatable, Sendable {
        let title: Title
        let video, name: String
        let stamp: UInt64
        let marked: Bool
        fileprivate let direct: Bool
        var day: Int { Int(stamp / 86_400) }

        /// Only the exact parent's numeric suffix identifies episode coordinates.
        /// Preserve specials. Never reinterpret an opaque ID or a title-wide mark.
        fileprivate var numbers: (season: Int?, episode: Int)? {
            guard title.type == "series" else { return nil }
            return Self.coordinates(video, parent: title.id)
        }

        fileprivate static func coordinates(_ video: String, parent: String) -> (season: Int?, episode: Int)? {
            guard video.hasPrefix(parent + ":") else { return nil }
            let parts = video.dropFirst(parent.utf8.count + 1).split(separator: ":", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count), parts.allSatisfy({ $0.first != "-" }), let last = parts.last,
                  let episode = Int(last), episode > 0 else { return nil }
            if parts.count == 1 { return (nil, episode) }
            guard let season = Int(parts[0]), season >= 0 else { return nil }
            return (season, episode)
        }

        /// An absolute episode and a season episode are different coordinates.
        /// Strip padding only after an exact parent match, never from the parent ID.
        fileprivate static func normalized(_ video: String, parent: String) -> String {
            guard let pair = coordinates(video, parent: parent) else { return video }
            let season = pair.season.map { String($0) + ":" } ?? ""
            return parent + ":" + season + String(pair.episode)
        }

        var season: Int? { numbers?.season }
        var episode: Int? { numbers?.episode }
    }

    /// Match numeric coordinates exactly, including padded queries. Searching for
    /// E1 should not surface episode 10, and S1 should not surface season 10.
    private struct Search {
        var season: Int?
        var episode: Int?
        var words: [String] = []

        init(_ text: String, locale: Locale) {
            let tokens = text.prefix(128).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
                .split(whereSeparator: \.isWhitespace)
            for token in tokens {
                if token.first == "e", let value = Int(token.dropFirst()) {
                    episode = value
                } else if token.first == "s" {
                    let parts = token.dropFirst().split(separator: "e", omittingEmptySubsequences: false)
                    if parts.count == 1, let value = Int(parts[0]) {
                        season = value
                    } else if parts.count == 2, let s = Int(parts[0]), let e = Int(parts[1]) {
                        season = s
                        episode = e
                    } else { words.append(String(token)) }
                } else { words.append(String(token)) }
            }
        }

        func matches(_ row: Entry, locale: Locale) -> Bool {
            if season != nil || episode != nil {
                guard let numbers = row.numbers, season == nil || season == numbers.season,
                      episode == nil || episode == numbers.episode else { return false }
            }
            guard !words.isEmpty else { return true }
            let text = row.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
            return words.allSatisfy { text.contains($0) }
        }
    }

    struct Summary: Sendable {
        var marks = 0, progress = 0, movies = 0, series = 0, episodes = 0
        var titles: Int { movies + series }
        var records: Int { marks + progress }
        var mostRecorded: [(row: Int, count: Int)] = []
        var genres: [(name: String, count: Int)] = []
        var genreCoverage = 0
    }

    /// Days since the Unix epoch in the same UTC calendar as the year summary.
    /// Derive boundaries from dates to handle leap years and December rollovers.
    struct Month: Equatable, Sendable {
        let year: Int
        let days: Range<Int>

        init(day: Int) {
            let calendar = WatchStats.calendar
            let interval = calendar.dateInterval(of: .month, for: Self.date(day))!
            year = calendar.component(.year, from: interval.start)
            days = Int(interval.start.timeIntervalSince1970 / 86_400)..<Int(interval.end.timeIntervalSince1970 / 86_400)
        }

        static func date(_ day: Int) -> Date { Date(timeIntervalSince1970: Double(day) * 86_400) }

        func offset(_ months: Int) -> Self {
            let date = WatchStats.calendar.date(byAdding: .month, value: months, to: Self.date(days.lowerBound))!
            return Self(day: Int(date.timeIntervalSince1970 / 86_400))
        }

        func leadingSpaces(firstWeekday: Int) -> Int {
            let weekday = WatchStats.calendar.component(.weekday, from: Self.date(days.lowerBound))
            return (weekday - firstWeekday + 7) % 7
        }
    }

    let rows: [Entry]
    let titles: [Int]
    let years: [Int]
    let overall: Summary
    let annual: [Int: Summary]
    let latestDay: [Int: Int]
    private struct Day: Sendable {
        let range: Range<Int>
        let marks: Int
    }
    private let days: [Int: Day]

    func range(on day: Int) -> Range<Int> { days[day]?.range ?? 0..<0 }

    func breakdown(on day: Int) -> (marks: Int, progress: Int) {
        guard let details = days[day] else { return (0, 0) }
        return (details.marks, details.range.count - details.marks)
    }

    func search(_ query: String, title: Title? = nil, locale: Locale = .current) throws -> [Int] {
        try Task.checkCancellation()
        let filter = Search(query, locale: locale)
        if filter.words.isEmpty && filter.episode == nil && filter.season == nil && title == nil { return titles }
        var results: [Int] = []
        for index in rows.indices {
            try Task.checkCancellation()
            guard title == nil || rows[index].title == title, filter.matches(rows[index], locale: locale) else { continue }
            results.append(index)
        }
        return results
    }

    init(playback: VortxJSON, library: VortxJSON, now: UInt64) throws {
        try Task.checkCancellation()
        guard case .object = library, let history = playback["history"]?.array,
              let current = playback["continueWatching"]?.array,
              case .object(let points) = playback["resumeById"],
              case .object(let contexts) = library["watchContexts"] ?? .object([:]),
              case .object(let log) = library["watchLog"] ?? .object([:]),
              case .object(let vault) = library["resumeVault"] ?? .object([:]),
              case .object(let aliases) = vault["aliases"] ?? .object([:]),
              let keys = EpisodeWatchPrefix.HistoryKeys(aliases) else { throw PortableWatchHistory.Failure.unavailable }

        // A recorded alias for a parent also owns its absolute episode IDs.
        // Resolve direct aliases first, then the one-number suffix on either
        // side of a retirement. Never manufacture a playback or catalogue ID.
        func unitKey(_ raw: String) -> String {
            let direct = keys.key(raw)
            guard !keys.aliases.isEmpty, let split = direct.lastIndex(of: ":"),
                  Int(direct[direct.index(after: split)...]) != nil else { return direct }
            let parent = String(direct[..<split])
            guard keys.aliases[parent] != nil else { return direct }
            let resolved = keys.key(parent)
            return resolved.isEmpty ? "" : keys.key(resolved + direct[split...])
        }

        // A deletion under any known spelling vetoes the same unit, including a
        // title-level retirement. Malformed clocks cannot certify an older record.
        var retired: [String: UInt64] = [:]
        for (key, signal) in log {
            try Task.checkCancellation()
            let canonical = unitKey(key)
            guard case .object = signal else { retired[canonical] = .max; continue }
            for field in ["removed_at", "reset_at"] {
                guard let clock = signal[field], clock != .null else { continue }
                let stamp = clock.projectedUInt64 ?? .max
                if stamp > 0 { retired[canonical] = max(stamp, retired[canonical] ?? 0) }
            }
        }

        // One or two numeric suffixes may identify an episode. Match either
        // spelling only under the exact parent supplied by an accepted row.
        struct Coordinate: Hashable {
            let parent, video: String
        }
        func coordinates(_ unit: String) -> [Coordinate] {
            var prefix = unit[...], results: [Coordinate] = []
            for _ in 0..<2 {
                guard let split = prefix.lastIndex(of: ":") else { break }
                prefix = prefix[..<split]
                let parent = String(prefix)
                guard Entry.coordinates(unit, parent: parent) != nil else { break }
                results.append(Coordinate(parent: parent, video: Entry.normalized(unit, parent: parent)))
            }
            return results
        }
        var links: [Coordinate: String] = [:]
        for (source, destination) in keys.aliases {
            try Task.checkCancellation()
            let target = unitKey(destination)
            for coordinate in coordinates(source) + coordinates(target) {
                // Never guess between inconsistent explicit alias destinations.
                links[coordinate] = (links[coordinate] ?? target) == target ? target : ""
            }
        }
        var episodeRetirements: [Coordinate: UInt64] = [:], linkedRetirements: [String: UInt64] = [:]
        for (unit, stamp) in retired {
            try Task.checkCancellation()
            for coordinate in coordinates(unit) {
                if coordinate.video != unit {
                    episodeRetirements[coordinate] = max(stamp, episodeRetirements[coordinate] ?? 0)
                }
                if let link = links[coordinate], !link.isEmpty {
                    linkedRetirements[link] = max(stamp, linkedRetirements[link] ?? 0)
                }
            }
        }

        var saved: [Title: VortxJSON] = [:]
        for item in library["items"]?.array ?? [] where item["kind"] == .string("standard") {
            try Task.checkCancellation()
            guard let id = item["id"]?.stringValue, let type = item["type"]?.stringValue,
                  WatchStats.isVODType(type), PortableWatchHistory.validID(id) else { continue }
            saved[Title(type: type, id: keys.key(id))] = item
        }

        // A direct alias may join two episodes whose parents have no alias.
        // Opaque IDs outside that map remain local to their exact series.
        let linked = Set(keys.aliases.values.map(unitKey))
        enum Unit: Hashable {
            case local(Title, String)
            case linkedEpisode(String)
        }
        var newest: [Unit: Entry] = [:]
        newest.reserveCapacity(history.count)
        func accept(_ row: VortxJSON, marked: Bool?, point: String? = nil) {
            let raw = point ?? row["videoId"]?.stringValue ?? row["metaId"]?.stringValue
            guard let raw, PortableWatchHistory.validID(raw) else { return }
            let context = contexts[raw]
            guard let id = row["metaId"]?.stringValue ?? context?["metaId"]?.stringValue,
                  PortableWatchHistory.validID(id),
                  row["videoId"] == nil || row["videoId"] == .null || row["videoId"] == .string(raw),
                  context == nil || (context?["metaId"] == .string(id)
                      && (context?["videoId"] == nil || context?["videoId"] == .null || context?["videoId"] == .string(raw)))
            else { return }
            let canonical = keys.key(id)
            guard !canonical.isEmpty else { return }
            // Older saved positions can omit the media type. Require a single
            // matching saved title and explicit parent before supplementing it.
            let type: String
            if let known = row["type"]?.stringValue ?? context?["type"]?.stringValue {
                type = known
            } else {
                type = raw == id ? "movie" : "series"
                let other = type == "movie" ? "series" : "movie"
                guard context != nil, saved[Title(type: type, id: canonical)] != nil,
                      saved[Title(type: other, id: canonical)] == nil else { return }
            }
            let title = Title(type: type, id: canonical)
            let unit = raw == id ? title.id : unitKey(raw)
            let video = type == "series" && unit != title.id ? Entry.normalized(unit, parent: title.id) : unit
            guard WatchStats.isVODType(type), !video.isEmpty,
                  row["type"] == nil || row["type"] == .string(type),
                  context?["type"] == nil || context?["type"] == .string(type),
                  title.type == "series" || video == title.id else { return }
            // Only an explicit series owner can transfer its clock to a linked
            // episode. The other spelling might have been processed first.
            let coordinate = Coordinate(parent: title.id, video: video)
            let link = linked.contains(unit) ? unit : links[coordinate]
            if type == "series", video != title.id, let clock = retired[title.id], let link, !link.isEmpty {
                linkedRetirements[link] = max(clock, linkedRetirements[link] ?? 0)
                let key = Unit.linkedEpisode(link)
                if let earlier = newest[key], earlier.stamp <= clock { newest.removeValue(forKey: key) }
            }
            guard let marked else { return } // Context alone establishes ownership, never a viewing.
            var stamp = row["updatedAt"]?.projectedUInt64 ?? 0
            if !marked {
                guard points[raw] != .null, type != "series" || video != title.id,
                      let offset = row["offsetMs"]?.projectedUInt64, (1...31_536_000_000).contains(offset),
                      let duration = (row["durationMs"] ?? .integer(0)).projectedUInt64,
                      duration == 0 || (offset <= duration && duration <= 31_536_000_000) else { return }
                if point != nil {
                    guard context != nil, row["watched"] == nil || row["watched"] == .bool(false) else { return }
                    let signal = log[raw]
                    let resumeAt = signal?["resume_at"]?.projectedUInt64 ?? 0
                    let matches = signal?["resume_ms"]?.projectedUInt64 == offset
                    if stamp == 0 && matches { stamp = resumeAt }
                    guard stamp >= resumeAt, stamp > (signal?["watched_at"]?.projectedUInt64 ?? 0),
                          stamp >= (context?["updatedAt"]?.projectedUInt64 ?? 0),
                          stamp != resumeAt || signal?["resume_ms"] == nil || matches else { return }
                }
            }
            let key: Unit
            if type == "series" && video != title.id {
                guard stamp > (episodeRetirements[coordinate] ?? 0) else { return }
                if let link, !link.isEmpty {
                    guard stamp > max(linkedRetirements[link] ?? 0, retired[link] ?? 0) else { return }
                    key = .linkedEpisode(link)
                } else { key = .local(title, video) }
            } else { key = .local(title, video) }
            guard stamp > max(retired[title.id] ?? 0, retired[video] ?? 0, retired[unit] ?? 0),
                  stamp <= now else { return }
            let direct = raw == video
            if let previous = newest[key] {
                if previous.stamp > stamp { return }
                if previous.stamp == stamp {
                    if previous.marked && !marked { return }
                    if previous.marked == marked && previous.direct && !direct { return }
                }
            }
            let names = [row["name"], context?["name"], saved[title]?["name"]]
            guard let name = names.compactMap({ $0?.stringValue }).first(where: {
                $0 != id && PortableWatchHistory.validTitle($0) && $0.rangeOfCharacter(from: .controlCharacters) == nil
            }) else { return }
            if let previous = newest[key], previous.stamp == stamp, previous.marked == marked,
               previous.direct == direct, (previous.title.id, previous.name) <= (title.id, name) { return }
            let displayVideo = raw.hasPrefix(id + ":") && !video.hasPrefix(title.id + ":")
                ? title.id + raw.dropFirst(id.utf8.count) : video
            newest[key] = Entry(title: title, video: displayVideo, name: name, stamp: stamp, marked: marked, direct: direct)
        }
        if !linked.isEmpty && !retired.isEmpty {
            for (key, context) in contexts {
                try Task.checkCancellation()
                accept(context, marked: nil, point: key)
            }
        }
        for row in history {
            try Task.checkCancellation()
            if case .bool(let marked) = row["watched"] { accept(row, marked: marked) }
        }
        for row in current {
            try Task.checkCancellation()
            if row["watched"] == .bool(false) { accept(row, marked: false) }
        }
        // The current queue can contain only one episode per title. Other
        // positions need a matching parent and a dated, active playback clock.
        for (unit, point) in points {
            try Task.checkCancellation()
            if case .object = point { accept(point, marked: false, point: unit) }
        }

        let rows = newest.values.sorted {
            if $0.stamp != $1.stamp { return $0.stamp > $1.stamp }
            return ($0.title.type, $0.title.id, $0.video) < ($1.title.type, $1.title.id, $1.video)
        }
        newest.removeAll()
        var days: [Int: Day] = [:], latestDay: [Int: Int] = [:]
        var annual: [Int: Summary] = [:], titles: [Int] = []
        var start = 0, yearStart = 0, year: Int?
        func summarize(_ range: Range<Int>, list: Bool) throws -> Summary {
            var result = Summary()
            var counts: [Title: (row: Int, count: Int)] = [:]
            var genres: [String: (name: String, count: Int)] = [:]
            for index in range {
                try Task.checkCancellation()
                let entry = rows[index]
                if entry.marked { result.marks += 1 } else { result.progress += 1 }
                if entry.episode != nil { result.episodes += 1 }
                if counts[entry.title] == nil {
                    if list { titles.append(index) }
                    if entry.title.type == "movie" { result.movies += 1 } else { result.series += 1 }
                    if let values = saved[entry.title]?["genres"]?.array {
                        var tags = Set<String>()
                        for value in values.prefix(32) {
                            guard let raw = value.stringValue, PortableWatchHistory.validTitle(raw) else { continue }
                            let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                            let key = tag.folding(options: .caseInsensitive, locale: nil)
                            var genre = genres[key] ?? (name: tag, count: 0)
                            // Prefer an existing title-case label without rewriting acronyms.
                            if tag != genre.name, (tag == tag.capitalized ? 0 : 1, tag)
                                < (genre.name == genre.name.capitalized ? 0 : 1, genre.name) { genre.name = tag }
                            if tags.insert(key).inserted { genre.count += 1 }
                            genres[key] = genre
                        }
                        if !tags.isEmpty { result.genreCoverage += 1 }
                    }
                }
                counts[entry.title, default: (index, 0)].count += 1
            }
            result.mostRecorded = Array(counts.values.sorted {
                $0.count != $1.count ? $0.count > $1.count : $0.row < $1.row
            }.prefix(WatchStats.topTitlesLimit))
            result.genres = Array(genres.values.sorted {
                $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name
            }.prefix(WatchStats.topGenresLimit))
            return result
        }
        while start < rows.count {
            try Task.checkCancellation()
            let day = rows[start].day
            let currentYear = WatchStats.calendar.component(.year, from: Month.date(day))
            if currentYear != year {
                if let year { annual[year] = try summarize(yearStart..<start, list: false) }
                latestDay[currentYear] = day
                yearStart = start
                year = currentYear
            }
            var end = start, marks = 0
            while end < rows.count && rows[end].day == day {
                if rows[end].marked { marks += 1 }
                end += 1
            }
            days[day] = Day(range: start..<end, marks: marks)
            start = end
        }
        if let year { annual[year] = try summarize(yearStart..<rows.count, list: false) }
        self.overall = try summarize(rows.indices, list: true)
        self.rows = rows
        self.titles = titles
        self.annual = annual
        self.latestDay = latestDay
        self.years = annual.keys.sorted(by: >)
        self.days = days
    }
}
