import Foundation

/// The display title stays in this in-memory guide. A saved rule only needs an opaque
/// station-bound identifier. A provider episode ID can identify a rerun on a new date.
struct LiveRecordingShow: Identifiable, Sendable {
    let programme: LiveGuideProgramme
    let station: String
    let event: String
    let series: String
    let episode: String
    let rerun: Bool
    let hasSeriesID: Bool

    var id: String { event }

    static func normalise(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_GB"))
    }

    var keywords: [String] {
        guard !LiveAgendaCaption.protected(programme.title, event: true) else { return [] }
        var seen = Set<String>()
        return Self.normalise(programme.title).split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init).filter { $0.utf8.count <= 64 && seen.insert($0).inserted }
    }

    func wordID(_ word: String) -> String {
        LiveGuideChannel.digest(station + ".word." + Self.normalise(word))
    }

    private struct Guide: Decodable {
        struct Hints: Decodable { let hasScheduledVideos: Bool? }
        struct Metadata: Decodable {
            let id, type: String
            let hasScheduledVideos: Bool?
            let behaviorHints: Hints?
            let videos: [Entry]?
        }
        struct Tags: Decodable {
            let seriesId, episodeId: String?
            let isRerun, isRepeat, previouslyShown: Bool?
        }
        struct Entry: Decodable {
            let video: LiveGuidePolicy.VideoInput
            let tags: Tags
            init(from decoder: Decoder) throws {
                video = try LiveGuidePolicy.VideoInput(from: decoder)
                tags = try Tags(from: decoder)
            }
        }
        let meta: Metadata
    }

    struct Schedule: Sendable {
        let shows: [LiveRecordingShow]
        let denied: [Range<Date>]

        /// A guide with a refusal needs a dated segment. Check both the time of the
        /// programme carried by these bytes and the current channel, including padding.
        func permits(_ segment: LiveRecordingPlaylist.Segment, now: Date) -> Bool {
            guard !denied.isEmpty else { return true }
            guard let start = segment.date else { return false }
            let media = start..<start.addingTimeInterval(segment.seconds)
            return !denied.contains { $0.contains(now) || $0.overlaps(media) }
        }
    }

    private static func allowed(_ object: ThemeFileJSON.Object) -> Bool {
        for field in ["behaviorHints", "rights", "permissions"] {
            if let nested = object[field] {
                guard case let .object(level) = nested, allowed(level) else { return false }
            }
        }
        for key in object.keys {
            if let required = LiveResponsePermissions.recording.requiredValue(key), object[key] != .bool(required) {
                return false
            }
        }
        return true
    }

    static func guide(_ data: Data, channel: LiveGuideChannel) throws -> [Self] {
        try schedule(data, channel: channel).shows
    }

    static func schedule(_ data: Data, channel: LiveGuideChannel) throws -> Schedule {
        guard let text = String(data: data, encoding: .utf8), case let .object(root) = ThemeFileJSON.read(text, maxDepth: 16),
              allowed(root), case let .object(metadata) = root["meta"], allowed(metadata) else {
            throw LiveRecordingFailure.restricted
        }
        let meta = try JSONDecoder().decode(Guide.self, from: data).meta
        let videos = meta.videos ?? []
        guard channel.isLinearStation, meta.id == channel.id, meta.type == channel.type,
              videos.count <= 4096 else { throw LiveRecordingFailure.restricted }
        let rows = LiveGuidePolicy.programmes(from: videos.map(\.video), station: channel)
        guard rows.count == videos.count else { throw LiveRecordingFailure.changed }
        let tags = Dictionary(grouping: videos, by: { $0.video.id })
        var denied: [Range<Date>] = []
        if case let .array(entries) = metadata["videos"] {
            guard entries.count == videos.count else { throw LiveRecordingFailure.changed }
            let byID = Dictionary(grouping: rows, by: \.id)
            for (index, entry) in entries.enumerated() {
                guard case let .object(fields) = entry else { throw LiveRecordingFailure.restricted }
                if allowed(fields) { continue }
                guard let id = videos[index].video.id, let matches = byID[id], matches.count == 1,
                      let row = matches.first, row.validRange, row.occurrence != nil else { throw LiveRecordingFailure.restricted }
                denied.append(row.start..<(row.estimatedEnd ? Date.distantFuture : row.end))
            }
        }
        guard meta.hasScheduledVideos != false, meta.behaviorHints?.hasScheduledVideos != false else {
            return Schedule(shows: [], denied: denied)
        }
        let starts = Dictionary(grouping: rows, by: \.start)
        let station = channel.stationKey
        let shows: [Self] = rows.compactMap { row in
            guard row.validRange, !row.estimatedEnd, (1...86_400).contains(row.end.timeIntervalSince(row.start)),
                  row.attribution == .station(station), let occurrence = row.occurrence, occurrence.stationKey == station,
                  starts[row.end]?.count == 1, row.title.utf8.count <= 512,
                  let entries = tags[row.id], entries.count == 1, let tag = entries.first?.tags,
                  !denied.contains(where: { $0.contains(row.start) }) else { return nil }
            let identity = tag.seriesId.flatMap { $0.isEmpty ? nil : $0 }
            let series = LiveGuideChannel.digest(station + (identity.map { ".series." + $0 } ?? ".title." + normalise(row.title)))
            let episode = tag.episodeId.flatMap { $0.isEmpty ? nil : LiveGuideChannel.digest(series + ".episode." + $0) }
            return Self(programme: row, station: station, event: occurrence.event, series: series,
                        episode: episode ?? occurrence.event,
                        rerun: tag.isRerun == true || tag.isRepeat == true || tag.previouslyShown == true,
                        hasSeriesID: identity != nil)
        }
        return Schedule(shows: shows, denied: denied)
    }
}

struct LiveRecordingRule: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable { case once, series, daily, weekly, keyword }
    let id: UUID
    let station: String
    let kind: Kind
    let identity: String
    let anchor: Date
    let before: Int
    let after: Int
    let skipReruns: Bool

    static let padding = [0, 2, 5, 10]
    static let limit = 64

    init(show: LiveRecordingShow, kind: Kind, keyword: String = "", before: Int, after: Int, skipReruns: Bool) {
        id = UUID()
        station = show.station
        self.kind = kind
        anchor = show.programme.start
        self.before = before
        self.after = after
        self.skipReruns = skipReruns
        switch kind {
        case .once, .daily, .weekly: identity = show.event
        case .series: identity = show.series
        case .keyword: identity = show.wordID(keyword)
        }
    }

    var valid: Bool {
        Self.padding.contains(before) && Self.padding.contains(after) && anchor.timeIntervalSince1970.isFinite &&
            station.range(of: #"^station\.[0-9a-f]{64}\z"#, options: .regularExpression) != nil &&
            identity.range(of: #"^[0-9a-f]{64}\z"#, options: .regularExpression) != nil
    }

    func matches(_ show: LiveRecordingShow, calendar: Calendar = .current) -> Bool {
        guard station == show.station, show.programme.start >= anchor else { return false }
        switch kind {
        case .once: return identity == show.event && anchor == show.programme.start
        case .series: return identity == show.series
        case .keyword: return show.keywords.contains { show.wordID($0) == identity }
        case .daily, .weekly:
            let fields: Set<Calendar.Component> = kind == .daily ? [.hour, .minute] : [.weekday, .hour, .minute]
            return calendar.dateComponents(fields, from: anchor) == calendar.dateComponents(fields, from: show.programme.start)
        }
    }
}

struct LiveRecordingPlan: Equatable, Sendable {
    let rule: UUID
    let event: String
    let episode: String
    let start: Date
    let end: Date

    /// The first matching rule for a slot owns it. A recording already in progress always
    /// keeps the single connection. A different programme may still start late if time remains.
    static func due(rules: [LiveRecordingRule], shows: [LiveRecordingShow], at now: Date,
                    completed: Set<String>) -> [Self] {
        var seen = Set<String>()
        var due: [Self] = []
        for show in shows where !completed.contains(show.event) &&
            show.programme.start.timeIntervalSince(now) <= 600 && show.programme.end.timeIntervalSince(now) > -600 {
            for rule in rules where rule.matches(show) && (!rule.skipReruns || (!show.rerun && !completed.contains(show.episode))) {
                let start = show.programme.start.addingTimeInterval(-Double(rule.before * 60))
                let end = show.programme.end.addingTimeInterval(Double(rule.after * 60))
                guard start <= now, now < end, seen.insert(show.event).inserted else { continue }
                due.append(Self(rule: rule.id, event: show.event, episode: show.episode, start: start, end: end))
                break
            }
        }
        return due.sorted { $0.start == $1.start ? $0.event < $1.event : $0.start < $1.start }
    }
}
