import Foundation

/// Device-local choices for the viewer who started playback. Hiding the counter never
/// affects the automatic skip timer, the preparation policy or the natural EOF.
struct EpisodeEndPreferences: Equatable {
    enum Field: String, CaseIterable {
        case autoplay, title, overview, artwork, countdown, compact

        var initial: Bool { self != .compact }
        func key(_ profile: UUID) -> String { "vortx.local.episodeEnd.v1." + profile.uuidString + "." + rawValue }
    }

    var autoplay = true
    var title = true
    var overview = true
    var artwork = true
    var countdown = true
    var compact = false

    static func read(profile: UUID?, in defaults: UserDefaults = .standard) -> Self {
        guard let profile else { return Self(title: false, overview: false, artwork: false) }
        func value(_ field: Field) -> Bool {
            guard let stored = defaults.object(forKey: field.key(profile)) else { return field.initial }
            return stored as? Bool ?? false
        }
        return Self(autoplay: value(.autoplay), title: value(.title), overview: value(.overview),
                    artwork: value(.artwork), countdown: value(.countdown), compact: value(.compact))
    }
}

enum EpisodeEndAction {
    case play, source, credits

    func moved(right: Bool, hasSource: Bool) -> Self {
        switch self {
        case .play: right ? (hasSource ? .source : .credits) : .play
        case .source: right ? .credits : .play
        case .credits: right ? .credits : (hasSource ? .source : .play)
        }
    }
}

/// The touch and TV players hold different forms of the same catalogue rows.
protocol EpisodeEndRow {
    var id: String { get }
    var season: Int? { get }
    var episode: Int? { get }
    var endTitle: String? { get }
    var overview: String? { get }
    var thumbnail: String? { get }
    func permitsEndDetails(_ seriesID: String) -> Bool
}

/// A refresh can reuse the ID and row count while changing the parent, coordinates
/// or availability. Keep the original order, but remove disputed automatic actions.
enum EpisodeHandoffEvidence {
    static func denied<Row: EpisodeEndRow>(series: String, ordered: [Row], launch: [Row],
                                            refreshed: [Row]?) -> Set<String> {
        var denied = Set<String>()
        var byID: [String: (Int?, Int?)] = [:]
        var bySlot: [String: String] = [:]
        func merge(_ rows: [Row]) -> Set<String> {
            var seen = Set<String>()
            for row in rows {
                let key = row.id
                if !seen.insert(key).inserted || !row.permitsEndDetails(series) { denied.insert(key) }
                let coordinates = (row.season, row.episode)
                if let previous = byID.updateValue(coordinates, forKey: key), previous != coordinates {
                    denied.insert(key)
                }
                if let s = row.season, let e = row.episode,
                   let previous = bySlot.updateValue(key, forKey: "\(s)/\(e)"), previous != key {
                    denied.insert(previous)
                    denied.insert(key)
                }
            }
            return seen
        }
        let visible = merge(ordered)
        _ = merge(launch)
        if let refreshed {
            let kept = merge(refreshed)
            denied.formUnion(visible.subtracting(kept))
        }
        return denied
    }
}

/// Capture the exact rendered successor, including its physical timeline. A press on an
/// old control must not choose a replacement episode with the same ordinal or URL.
struct EpisodeEndTicket<Load: Equatable>: Equatable {
    let series: String
    let current: String
    let video: FailedEpisodeSourceTarget.Row
    let episode: Int
    let source: Int
    let epoch: UInt64
    let load: Load

    private func permits(_ origin: FailedEpisodeSourceTarget.Row) -> Bool {
        origin.id == current && SourceIndexIdentity.permitsHandoff(series: series,
            from: (origin.id, origin.season, origin.episode), to: (video.id, video.season, video.episode))
    }

    /// A saved link can lack release evidence. Find the requested episode by ID
    /// after a reorder, keeping the launch catalog's restrictions on both rows.
    func manualSourceIndex<Row: EpisodeEndRow>(playing: FailedEpisodeSourceTarget.Row,
                                               rows: [Row], launch: [Row]) -> Int? {
        guard playing.id == current, let origin = rows.first(where: { $0.id == current }),
              playing.season == nil || playing.season == origin.season,
              playing.episode == nil || playing.episode == origin.episode,
              let index = rows.firstIndex(where: { $0.id == video.id }),
              rows[index].season == video.season, rows[index].episode == video.episode else { return nil }
        let denied = EpisodeHandoffEvidence.denied(series: series, ordered: rows, launch: launch, refreshed: nil)
        return denied.contains(current) || denied.contains(video.id) ? nil : index
    }

    /// A provider may replace a row without changing the length of its inventory.
    /// A refresh for another title or an ambiguous episode may never supply details.
    func metadata<Row: EpisodeEndRow>(in rows: [Row], index: Int?,
                                     refreshed: (id: String, type: String, rows: [Row])?) -> Row? {
        func match(_ entries: [Row], at index: Int?) -> Row? {
            guard let index, entries.indices.contains(index) else { return nil }
            let selected = entries[index]
            guard selected.id == video.id, selected.season == video.season,
                  selected.episode == video.episode, selected.permitsEndDetails(series) else { return nil }
            var found = false
            for (offset, row) in entries.enumerated() where offset != index {
                if row.id == current {
                    guard !found, row.permitsEndDetails(series), permits(.init(id: row.id, season: row.season, episode: row.episode)) else { return nil }
                    found = true
                }
                if row.id == video.id { return nil }
                if let season = video.season, let episode = video.episode,
                   row.season == season, row.episode == episode { return nil }
            }
            return found ? selected : nil
        }
        guard let original = match(rows, at: index) else { return nil }
        guard let refreshed else { return original }
        guard refreshed.id == series, refreshed.type == "series" else { return nil }
        return match(refreshed.rows, at: refreshed.rows.firstIndex { $0.id == video.id })
    }

    func sourceTarget(rows: [FailedEpisodeSourceTarget.Row],
                      refreshed: [FailedEpisodeSourceTarget.Row]?) -> FailedEpisodeSourceTarget? {
        guard let origin = rows.first(where: { $0.id == current }), permits(origin),
              let from = FailedEpisodeSourceTarget(titleID: series, videoID: current, rows: rows),
              let season = video.season, season >= 0, let episode = video.episode, episode > 0,
              let target = FailedEpisodeSourceTarget(titleID: series, videoID: video.id, rows: rows, attempted: [video]),
              target.index(in: rows) != nil else { return nil }
        if let refreshed, from.index(in: refreshed) == nil || target.index(in: refreshed) == nil { return nil }
        return target
    }
}

/// Only projected content may reach on-screen text, accessibility or image lookup.
struct EpisodeEndPreview: Equatable {
    enum Status { case automatic, manual, confirmation }
    let label: String
    let overview: String?
    let artwork: URL?
    let compact: Bool
    let status: Status
    let paused: Bool
    let skipping: Bool
    let seconds: Int?
    let sourceUnavailable: Bool

    init(season: Int?, episode: Int?, title: String?, overview: String?, artwork: String?,
         choices: EpisodeEndPreferences, concealed: Bool, remaining: Int?, skipping: Int?, paused: Bool, confirm: Bool,
         sourceUnavailable: Bool = false) {
        self.sourceUnavailable = sourceUnavailable
        let coordinate: String
        if let season, season >= 0, let episode, episode >= 0 {
            coordinate = "S\(season) E\(episode)"
        } else {
            coordinate = String(localized: "Next episode")
        }
        var name = !concealed && choices.title ? Self.text(title, limit: 512) : nil
        if let season, let episode, let raw = name {
            // The touch player receives a formatted launch label. TV receives the bare title.
            for prefix in ["S\(season)E\(episode)", coordinate, "E\(episode)", "Episode \(episode)"] {
                if raw == prefix { name = nil; break }
                if raw.hasPrefix(prefix + " · ") { name = String(raw.dropFirst(prefix.count + 3)); break }
            }
        }
        label = name.flatMap { $0.isEmpty ? nil : coordinate + " · " + $0 } ?? coordinate
        self.overview = !concealed && choices.overview ? Self.text(overview, limit: 4096) : nil
        if !concealed, choices.artwork, let artwork, artwork.utf8.count <= 2048,
           let url = URL(string: artwork), url.scheme == "https", url.host?.isEmpty == false,
           url.user == nil, url.password == nil, url.query == nil, url.fragment == nil {
            self.artwork = url
        } else {
            self.artwork = nil
        }
        compact = choices.compact
        status = !choices.autoplay ? .manual : confirm ? .confirmation : .automatic
        self.paused = paused
        let skip = skipping.flatMap { $0 > 0 && $0 < (remaining ?? Int.max) ? $0 : nil }
        self.skipping = skip != nil
        let visible = skip ?? (status == .automatic ? remaining : nil)
        seconds = choices.countdown && !paused ? visible.flatMap { $0 > 0 ? $0 : nil } : nil
    }

    private static func text(_ value: String?, limit: Int) -> String? {
        guard let value, value.utf8.count <= limit, !value.contains("://"),
              !value.unicodeScalars.contains(where: { $0.properties.isBidiControl || $0.properties.generalCategory == .control })
        else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var message: String {
        var parts = [String]()
        if sourceUnavailable { parts.append(String(localized: "Could not open sources. Try again.")) }
        if paused { parts.append(String(localized: "Playback paused")) }
        if skipping {
            if let seconds {
                parts.append(String(localized: "Skipping credits in \(seconds)s"))
            } else {
                parts.append(String(localized: "Auto-skip credits on"))
            }
        }
        switch status {
        case .manual: parts.append(String(localized: "Autoplay off"))
        case .confirmation: parts.append(String(localized: "Confirmation required to continue"))
        case .automatic:
            if !skipping, let seconds {
                parts.append(String(localized: "Playing in \(String(seconds))s"))
            } else {
                parts.append(String(localized: "Autoplay on"))
            }
        }
        return parts.joined(separator: " · ")
    }

    var spoken: String {
        [label, message, overview].compactMap { $0 }.joined(separator: ". ")
    }
}
