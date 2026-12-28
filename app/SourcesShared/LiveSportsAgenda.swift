import Foundation

/// A nil selection follows the viewer's local day. A deliberate page stays put at midnight.
struct LiveAgendaDay: Equatable, Sendable {
    let start: Date
    let previous: Date
    let next: Date

    init(selected: Date?, now: Date, calendar: Calendar) {
        start = calendar.startOfDay(for: selected ?? now)
        previous = calendar.startOfDay(for: start.addingTimeInterval(-1))
        next = calendar.dateInterval(of: .day, for: start)?.end ?? start
    }
}

struct LiveAgendaFacet: Identifiable, Equatable, Sendable {
    let id: String
    let name: String

    init?(_ raw: String?, league: Bool = false) {
        guard let raw, raw.utf8.count <= 192 else { return nil }
        name = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard name.contains(where: \.isLetter), !name.contains("://"), !name.contains("@"),
              name.rangeOfCharacter(from: .controlCharacters) == nil, !LiveAgendaCaption.protected(name, event: true) else { return nil }
        let key = name.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        guard !["team", "home", "away", "tbc", "tbd", "null", "unknown", "n/a", "league", "live"].contains(key) else { return nil }
        id = LiveGuideChannel.digest((league ? "league." : "team.") + key)
    }
}

struct LiveAgendaBroadcast: Equatable, Sendable, Identifiable {
    let channel: LiveGuideChannel
    let programme: LiveGuideProgramme
    var id: String { channel.stationKey }

    @MainActor func canCorrect(using model: LiveGuideModel) -> Bool {
        programme.validRange && !programme.estimatedEnd && programme.occurrence?.stationKey == channel.stationKey &&
            model.admitsReminder(programme, for: channel)
    }

    func canOpen(in rows: [LiveGuideProgramme], now: Date) -> Bool {
        programme.canChooseLive(on: channel, in: rows, now: now)
    }
}

struct LiveAgendaEvent: Sendable, Identifiable, Equatable {
    let id: String
    let title: String
    let teams: [LiveAgendaFacet]
    let league: LiveAgendaFacet?
    let fromTitle: Bool
    var broadcasts: [LiveAgendaBroadcast]

    var facets: [LiveAgendaFacet] { teams + [league].compactMap { $0 } }

    func representative(at date: Date) -> LiveAgendaBroadcast {
        broadcasts.first { !$0.programme.estimatedEnd && $0.programme.isOn(at: date) } ?? broadcasts[0]
    }

    func followed(by keys: Set<String>) -> Bool {
        facets.contains { keys.contains($0.id) }
    }

    /// Accept explicit versus syntax only. These names are labelled as guide text in
    /// the UI. A dash, shared words, a description or a result is never a matchup.
    private static let versus = try! NSRegularExpression(pattern: #"(?i)\s+(?:vs?\.?|versus)\s+"#)
    private static func labels(_ text: String) -> (teams: [LiveAgendaFacet], league: LiveAgendaFacet?)? {
        guard text.utf8.count <= 384, !LiveAgendaCaption.protected(text, event: true) else { return nil }
        let matches = versus.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard matches.count == 1, let match = matches.first, let split = Range(match.range, in: text) else { return nil }
        let prefix = text[..<split.lowerBound].split(separator: ":", omittingEmptySubsequences: false)
        let tail = String(text[split.upperBound...])
        guard (1...2).contains(prefix.count), let first = prefix.last, !tail.contains(":"),
              let a = LiveAgendaFacet(String(first)), let b = LiveAgendaFacet(tail), a.id != b.id else { return nil }
        let league = prefix.count == 2 ? LiveAgendaFacet(String(prefix[0]), league: true) : nil
        guard prefix.count == 1 || league != nil else { return nil }
        return ([a,b], league)
    }

    init(_ broadcast: LiveAgendaBroadcast, row: Int, isolate: Bool = false) {
        let programme = broadcast.programme
        broadcasts = [broadcast]
        let parsed = programme.teams == nil ? Self.labels(programme.title) : nil
        let names = (programme.teams ?? []).compactMap { LiveAgendaFacet($0) }
        teams = names.count == 2 && names[0].id != names[1].id ? names : parsed?.teams ?? []
        league = LiveAgendaFacet(programme.league, league: true) ?? parsed?.league
        fromTitle = parsed != nil
        if LiveAgendaCaption.protected(programme.title, event: true), teams.count == 2 {
            title = teams.map(\.name).joined(separator: " · ")
        } else { title = LiveAgendaCaption.safe(programme.title, event: true) }
        let slot = String(programme.start.timeIntervalSinceReferenceDate.bitPattern)
        if teams.count == 2 && !isolate {
            // Exact clock, both complete ordered labels and the competition must agree.
            id = LiveGuideChannel.digest(slot + "." + (league?.id ?? "") + "." + teams[0].id + teams[1].id)
        } else {
            // A provider can reuse its programme ID at the same slot for a replacement.
            let identity = programme.occurrence?.event ?? LiveGuideChannel.digest(programme.id)
            let titleKey = LiveGuideChannel.digest(programme.title)
            id = LiveGuideChannel.digest(broadcast.id + "." + slot + "." + identity + titleKey + (isolate ? ".\(row)" : ""))
        }
    }
}

struct LiveAgendaIndex: Sendable {
    static let maximumEntries = 2048
    private(set) var events: [LiveAgendaEvent] = []
    private(set) var teams: [LiveAgendaFacet] = []
    private(set) var leagues: [LiveAgendaFacet] = []
    private(set) var truncated = false

    init(channels: [LiveGuideChannel], events kinds: [String: LiveGuideDiscovery.Kind],
         schedules: [LiveGuideChannel: LiveGuideModel.Schedule], disabled: Set<String>,
         day: LiveAgendaDay, cancelled: () -> Bool = { false }) {
        var entries: [(event: LiveAgendaEvent, row: Int)] = []
        var seen: [String: Set<String>] = [:]
        var disputed = Set<String>()
        var budget = 8192
        // Schedules are sorted by start. All rows tied at a start share the next
        // boundary. Jump over preceding days without ever walking the entire feed.
        scan: for channel in channels where channel.isLinearStation || channel.isEventListing {
            if cancelled() { return }
            guard !disabled.contains(channel.stationKey), case let .loaded(rows) = schedules[channel] else { continue }
            let kind = (kinds[channel.stationKey] ?? .other).combining(LiveGuideDiscovery.kind(channel.name, category: true))
            let eventChannel = kind != .bulletin && (kind == .event || channel.isEventListing)
            var start = 0, end = rows.count
            while start < end {
                let mid = start + (end - start) / 2
                if rows[mid].end <= day.start { start = mid + 1 } else { end = mid }
            }
            for index in start..<rows.count {
                let row = rows[index]
                if row.start >= day.next { break }
                if cancelled() { return }
                guard budget > 0, entries.count < Self.maximumEntries else { truncated = true; break scan }
                budget -= 1
                guard row.validRange, row.start < row.end, row.end > day.start, !row.estimatedEnd || row.start >= day.start,
                      row.kind != .bulletin, row.kind != .untitled, row.title.utf8.count <= 1024,
                      row.title.contains(where: { !$0.isWhitespace }) else { continue }
                let event = LiveAgendaEvent(.init(channel: channel, programme: row), row: index)
                guard eventChannel || row.kind == .event || !event.teams.isEmpty else { continue }
                if !seen[event.id, default: []].insert(channel.stationKey).inserted { disputed.insert(event.id) }
                entries.append((event, index))
            }
        }
        if cancelled() { return }
        var positions: [String: Int] = [:]
        var teamsByKey: [String: LiveAgendaFacet] = [:], leaguesByKey: [String: LiveAgendaFacet] = [:]
        for item in entries {
            if cancelled() { events.removeAll(); return }
            let original = item.event
            let event = disputed.contains(original.id)
                ? LiveAgendaEvent(original.broadcasts[0], row: item.row, isolate: true) : original
            if let position = positions[event.id] {
                events[position].broadcasts.append(event.broadcasts[0])
            } else {
                positions[event.id] = events.count
                events.append(event)
                for team in event.teams where teamsByKey[team.id] == nil { teamsByKey[team.id] = team }
                if let league = event.league, leaguesByKey[league.id] == nil { leaguesByKey[league.id] = league }
            }
        }
        events.sort { $0.broadcasts[0].programme.start < $1.broadcasts[0].programme.start }
        teams = teamsByKey.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        leagues = leaguesByKey.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func matches(team: String?, league: String?, query: String, followed: Set<String>,
                 onlyFollowing: Bool) -> [LiveAgendaEvent] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var pinned: [LiveAgendaEvent] = [], rest: [LiveAgendaEvent] = []
        for event in events {
            guard team == nil || event.teams.contains(where: { $0.id == team }),
                  league == nil || event.league?.id == league,
                  text.isEmpty || event.title.localizedStandardContains(text) ||
                    event.facets.contains(where: { $0.name.localizedStandardContains(text) }) ||
                    event.broadcasts.contains(where: { $0.channel.guideName.localizedStandardContains(text) })
            else { continue }
            if event.followed(by: followed) { pinned.append(event) }
            else if !onlyFollowing { rest.append(event) }
        }
        return pinned + rest
    }
}
