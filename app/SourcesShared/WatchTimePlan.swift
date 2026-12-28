import Foundation

enum FinishWithin: Int, CaseIterable, Sendable {
    case off = 0, halfHour = 30, hour = 60, twoHours = 120

    func includes(_ milliseconds: UInt64) -> Bool {
        self == .off || milliseconds <= UInt64(rawValue) * 60_000
    }
}

/// Disposable index of one acknowledged viewer's playback and already resident movie metadata.
/// A title is never evidence of a particular episode, and a download is never evidence of progress.
struct WatchTimePlan {
    private struct Title: Hashable {
        let id, type: String
    }
    private struct Unit: Hashable {
        let title: Title
        let video: String

        init?(_ id: String, _ type: String, _ videoID: String?) {
            let video = videoID ?? id
            guard id.first?.isWhitespace == false, id.last?.isWhitespace == false,
                  video.first?.isWhitespace == false, video.last?.isWhitespace == false else { return nil }
            switch type {
            case "series":
                guard video != id else { return nil }
            case "movie":
                guard !EpisodePlaybackIdentity.isEpisodicContext(
                    type: type, season: nil, episode: nil, videoID: video
                ) else { return nil }
            default: return nil
            }
            self.title = Title(id: id, type: type)
            self.video = video
        }

        /// A canonical episode key identifies its parent. An opaque one needs the
        /// matching saved context. Reject disagreement even for a canonical key.
        init?(key: String, context: VortxJSON?) {
            let parts = key.split(separator: ":", omittingEmptySubsequences: false)
            let canonical = parts.count >= 3 && EpisodePlaybackIdentity.provenEpisodeNumbers(
                season: Int(parts[parts.count - 2]), episode: Int(parts[parts.count - 1])
            ) != nil
            let id = canonical ? parts.dropLast(2).joined(separator: ":") : context?["metaId"]?.stringValue ?? key
            self.init(id, id == key ? "movie" : "series", key)
            if let context {
                guard context["metaId"] == .string(id), (context["videoId"]?.stringValue ?? id) == key,
                      context["type"] == nil || context["type"] == .string(title.type) else { return nil }
            }
        }

        init?(_ row: DownloadRecord) {
            self.init(row.contentId, row.type, row.videoId)
            if row.type == "movie" {
                guard row.season == nil, row.episode == nil else { return nil }
            } else {
                guard let numbers = EpisodePlaybackIdentity.provenEpisodeNumbers(
                    season: row.season, episode: row.episode
                ) else { return nil }
                let prefix = row.contentId + ":"
                if video.hasPrefix(prefix) {
                    let parts = video.dropFirst(prefix.count).split(separator: ":", omittingEmptySubsequences: false)
                    if parts.count == 2, let season = Int(parts[0]), let episode = Int(parts[1]),
                       season != numbers.season || episode != numbers.episode { return nil }
                }
            }
        }
    }

    private var remaining: [Unit: UInt64] = [:]
    // A measured playhead can shorten the trip without shortening the offline runtime.
    private var runtimes: [Unit: UInt64] = [:]
    // A local duration alone cannot establish that an ambiguous playhead was cleared.
    private var playheadKeys: Set<String>?
    private var selected: [Title: Unit] = [:]
    private var unfinished = Set<Unit>()

    init(playback: VortxJSON?, library: VortxJSON? = .object([:]),
         previews: [CoreMeta] = [], detail: CoreMetaItem? = nil) {
        guard let playback, let history = playback["history"]?.array,
              let current = playback["continueWatching"]?.array,
              case .object(let points) = playback["resumeById"] else { return }

        playheadKeys = Set(points.keys)
        // Skip expensive parsing for movies already carrying a measured duration.
        var measured: [String: Bool] = [:]
        if !previews.isEmpty {
            for rows in [current, history] {
                for row in rows where row["type"] == .string("movie") {
                    guard let id = row["metaId"]?.stringValue, measured[id] == nil,
                          (row["videoId"]?.stringValue ?? id) == id else { continue }
                    measured[id] = (row["durationMs"]?.projectedUInt64 ?? 0) > 0
                }
            }
        }

        // The Discover parser accepts free-form numbers. Bound the fields and units first so
        // a malformed link (negative, enormous, seconds or a range) cannot create a short film.
        for preview in previews where preview.type == "movie" && measured[preview.id] != true {
            guard let raw = preview.links?.first(where: { ["runtime", "duration"].contains($0.category.lowercased()) })?.name,
                  let unit = Unit(preview.id, preview.type, nil), remaining[unit] == nil,
                  Self.validRuntime(raw), let minutes = preview.previewRuntimeMinutes,
                  (1...1_440).contains(minutes) else { continue }
            remaining[unit] = UInt64(minutes) * 60_000
        }
        if let detail, detail.type == "movie", let unit = Unit(detail.id, detail.type, nil),
           let raw = detail.runtime, Self.validRuntime(raw, clock: true), let seconds = detail.runtimeSeconds {
            remaining[unit] = UInt64(seconds * 1000)
        }

        // Continue Watching selects the first current unit for a series. A history entry
        // can time an exact downloaded episode, but it cannot choose the next episode.
        let log = library?["watchLog"] ?? .object([:])
        func counter(_ value: VortxJSON?) -> UInt64? {
            value == nil || value == .null ? 0 : value?.projectedUInt64
        }
        func retired(_ id: String) -> UInt64? {
            guard let signal = log[id] else { return 0 }
            guard case .object = signal, let reset = counter(signal["reset_at"]),
                  let removed = counter(signal["removed_at"]) else { return nil }
            return max(reset, removed)
        }
        var seen = Set<Unit>()
        var projected = Set<String>()
        var ambiguousMovies = Set<String>()
        for (isCurrent, rows) in [(true, current), (false, history)] {
            for row in rows {
                guard let id = row["metaId"]?.stringValue, let type = row["type"]?.stringValue,
                      row["videoId"] == nil || row["videoId"] == .null || row["videoId"]?.stringValue != nil,
                      let unit = Unit(id, type, row["videoId"]?.stringValue), seen.insert(unit).inserted else { continue }
                let key = type == "series" ? unit.video : id
                playheadKeys?.insert(key)
                if points[key] != nil { projected.insert(key) }
                if type == "series", points[id] != nil { ambiguousMovies.insert(id) }
                if isCurrent, selected[unit.title] == nil { selected[unit.title] = unit }
                let duration = row["durationMs"]?.projectedUInt64 ?? 0
                let runtime = duration > 0 ? duration : remaining[unit]
                guard let runtime, (1...31_536_000_000).contains(runtime),
                      let offset = row["offsetMs"]?.projectedUInt64, offset <= runtime,
                      let titleRetired = retired(id), let unitRetired = retired(key) else {
                    remaining[unit] = nil
                    continue
                }
                let point = points[key]
                // An explicit reset or completed unit starts a replay at the beginning. A
                // live rewatch in Continue Watching supersedes any older completion.
                let cleared = max(titleRetired, unitRetired)
                let reset = point == .null || row["watched"] == .bool(true) || offset * 10 >= runtime * 9 ||
                    (cleared > 0 && cleared >= (row["updatedAt"]?.projectedUInt64 ?? point?["updatedAt"]?.projectedUInt64 ?? 0))
                if !reset, let point, point["offsetMs"]?.projectedUInt64 != offset ||
                    (point["durationMs"] != nil && point["durationMs"]?.projectedUInt64 != runtime) {
                    remaining[unit] = nil
                    continue
                }
                runtimes[unit] = runtime
                remaining[unit] = reset ? runtime : runtime - offset
                if isCurrent, !reset, offset > 0 { unfinished.insert(unit) }
            }
        }

        // Only one episode is current. Other retained playheads can time an exact
        // download or admitted movie, but cannot choose a series episode for Library.
        guard !points.isEmpty else { return }
        var savedMovies = Set<String>()
        for item in library?["items"]?.array ?? [] where item["kind"] == .string("standard") {
            guard let id = item["id"]?.stringValue, points[id] != nil else { continue }
            if item["type"] != .string("movie") || !savedMovies.insert(id).inserted { ambiguousMovies.insert(id) }
        }
        let contexts = library?["watchContexts"] ?? .object([:])
        let latest = UInt64(Date().timeIntervalSince1970 + 86_400)
        for (key, point) in points where point != .null && !projected.contains(key) {
            // Never report the full movie length when a positive position is ambiguous.
            let movie = Unit(key, "movie", nil).flatMap { remaining.removeValue(forKey: $0) }
            let context = contexts[key], signal = log[key]
            guard case .object = library, case .object = contexts, case .object = log,
                  let unit = Unit(key: key, context: context),
                  unit.title.type != "movie" || !ambiguousMovies.contains(key),
                  point["metaId"] == nil || point["metaId"] == .string(unit.title.id),
                  point["videoId"] == nil || point["videoId"] == .string(key),
                  point["type"] == nil || point["type"] == .string(unit.title.type),
                  let offset = point["offsetMs"]?.projectedUInt64,
                  let stamp = counter(point["updatedAt"]), let contextAt = counter(context?["updatedAt"]),
                  let titleRetired = retired(unit.title.id), let unitRetired = retired(key),
                  let resumeAt = counter(signal?["resume_at"]), let watchedAt = counter(signal?["watched_at"])
            else { continue }
            let base = unit.title.type == "movie" ? movie : nil
            let position = signal?["resume_ms"]?.projectedUInt64
            let updated = stamp == 0 && position == offset ? resumeAt : stamp
            if offset == 0 || point["watched"] == .bool(true) ||
                (updated > 0 && updated <= max(titleRetired, unitRetired, watchedAt)) {
                remaining[unit] = base
                continue
            }
            guard (1...latest).contains(updated), updated >= resumeAt, updated >= contextAt,
                  updated != resumeAt || signal?["resume_ms"] == nil || position == offset,
                  let measured = counter(point["durationMs"]), let saved = counter(context?["durationMs"]),
                  let runtime = measured > 0 ? measured : (saved > 0 ? saved : base),
                  (1...31_536_000_000).contains(runtime), offset <= runtime else { continue }
            runtimes[unit] = runtime
            remaining[unit] = offset * 10 >= runtime * 9 ? runtime : runtime - offset
        }
    }

    private static func validRuntime(_ value: String, clock: Bool = false) -> Bool {
        guard value.utf8.count <= 40 else { return false }
        if clock, value.contains(":") {
            return value.range(of: #"^\s*(?:[0-9]{1,2}:)?[0-5]?[0-9]:[0-5][0-9]\s*$"#,
                               options: .regularExpression) != nil
        }
        return value.lowercased().range(
            of: #"^\s*(?:[0-9]{1,2}\s*h(?:ours?|rs?)?\s*)?(?:[0-9]{1,4}\s*(?:m(?:in(?:ute)?s?)?)?)?\s*$"#,
            options: .regularExpression
        ) != nil
    }

    func library<Item>(_ items: [Item], limit: FinishWithin, key: (Item) -> (String, String))
        -> (matches: [Item], unknown: [Item]) {
        guard limit != .off else { return (items, []) }
        var matches: [Item] = [], unknown: [Item] = []
        for item in items {
            let (id, type) = key(item)
            guard let unit = selected[Title(id: id, type: type)] ?? Unit(id, type, nil),
                  type == "movie" || unfinished.contains(unit), let ms = remaining[unit] else {
                unknown.append(item)
                continue
            }
            if limit.includes(ms) { matches.append(item) }
        }
        return (matches, unknown)
    }

    func times(for row: DownloadRecord, measured: UInt64? = nil) -> (runtime: UInt64, left: UInt64)? {
        guard let unit = Unit(row), let keys = playheadKeys else { return nil }
        guard let measured, (1...31_536_000_000).contains(measured) else {
            guard let left = remaining[unit], left > 0 else { return nil }
            return (runtimes[unit] ?? left, left)
        }
        guard let left = remaining[unit], let runtime = runtimes[unit] else {
            guard !keys.contains(unit.video), !keys.contains(unit.title.id) else { return nil }
            return (measured, measured)
        }
        let offset = runtime - left
        guard offset == 0 || max(runtime, measured) - min(runtime, measured) <= 1_000,
              offset < measured else { return nil }
        return (measured, measured - offset)
    }

    struct Offline {
        let checked: Bool
        fileprivate(set) var readyIDs = Set<UUID>()
        fileprivate(set) var remaining: [UUID: UInt64] = [:]
        fileprivate(set) var knownMS: UInt64 = 0
        fileprivate(set) var playableMS: UInt64 = 0
        fileprivate(set) var unknownCount = 0

        /// Preserve live transfer controls, folder order and the exact row instances.
        func groups(_ groups: [DownloadGroup], limit: FinishWithin) -> [DownloadGroup] {
            guard limit != .off else { return groups }
            return groups.compactMap { group in
                let rows = group.records.filter { remaining[$0.id].map(limit.includes) ?? true }
                guard !rows.isEmpty else { return nil }
                return DownloadGroup(id: group.id, title: group.title, poster: group.poster,
                                     type: group.type, records: rows)
            }
        }
    }

    func offline(ready: [DownloadGroup], serverCount: Int, checked: Bool = true) -> Offline {
        guard checked else { return Offline(checked: false) }
        // An alternate server edition has no durable runtime in its receipt. Never borrow
        // the time of another cut of that movie, even if it has the same catalogue ID.
        var result = Offline(checked: true, unknownCount: serverCount)
        var counted = Set<Unit>()
        for group in ready {
            for row in group.records where row.state == .completed && result.readyIDs.insert(row.id).inserted {
                guard let unit = Unit(row) else { result.unknownCount += 1; continue }
                let firstCopy = counted.insert(unit).inserted
                if let ms = remaining[unit] {
                    result.remaining[row.id] = ms
                    if firstCopy {
                        result.knownMS += ms
                        result.playableMS += runtimes[unit] ?? ms
                    }
                } else if firstCopy {
                    result.unknownCount += 1
                }
            }
        }
        return result
    }
}
