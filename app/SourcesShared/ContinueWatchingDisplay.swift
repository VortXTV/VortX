import Foundation

/// Local presentation only. The input has already passed the viewer's history, source and range gates.
struct CWDisplayOptions: Codable, Equatable, Sendable {
    enum Mode: String, Codable, CaseIterable, Sendable {
        case all, minutes30, minutes60, minutes120, idle, lastAir

        var limit: Int? {
            switch self {
            case .minutes30: 30
            case .minutes60: 60
            case .minutes120: 120
            default: nil
            }
        }
    }
    enum Art: String, Codable, CaseIterable, Sendable { case inherit, poster, title }
    enum Labels: String, Codable, CaseIterable, Sendable { case inherit, show, hide }
    enum Activation: String, Codable, CaseIterable, Sendable { case play, details, sources }

    var mode = Mode.all
    var art = Art.inherit
    var labels = Labels.inherit
    var badges = true
    var activation = Activation.play

    func action(local: Bool, knownType: Bool, permitted: Bool) -> Activation? {
        guard permitted else { return nil }
        if activation == .sources && !(local && knownType) { return .details }
        return activation
    }
}

struct CWDisplayPoint: Sendable {
    let offset: Double
    let duration: Double
    let activity: String?
    let upNext: Bool

    /// Private services can project a percentage onto a catalogue runtime. Keep the activity
    /// timestamp and the original card's progress, but never use that estimate as a clock.
    func forDisplay(local: Bool) -> Self {
        local ? self : .init(offset: 0, duration: 0, activity: activity, upNext: upNext)
    }

    /// The input values are milliseconds from one playhead. Zero may mean a missing offset or a
    /// completed episode. Never subtract an estimate or a percentage from a catalogue runtime.
    var remainingMinutes: Int? {
        guard !upNext, offset.isFinite, duration.isFinite, offset > 0, offset < duration,
              duration <= 86_400_000 else { return nil }
        return Int(ceil((duration - offset) / 60_000))
    }
}

struct CWDisplayGroups<Row> {
    let items: [Row]
    let unknown: [Row]

    init(_ input: [Row], mode: CWDisplayOptions.Mode, now: Date,
         point: (Row) -> CWDisplayPoint, lastAir: (Row) -> Date?) {
        guard mode != .all else { items = input; unknown = []; return }
        var matches: [Row] = []
        var missing: [Row] = []
        var dates: [(Row, Date)] = []
        let idleCutoff = now.addingTimeInterval(-30 * 86_400)
        for row in input {
            if let limit = mode.limit {
                guard let minutes = point(row).remainingMinutes else { missing.append(row); continue }
                if minutes <= limit { matches.append(row) }
            } else if mode == .idle {
                guard case .instant(let date) = ReleaseAgenda.Stamp.parse(point(row).activity),
                      date <= now else { missing.append(row); continue }
                if date <= idleCutoff { matches.append(row) }
            } else {
                guard let date = lastAir(row), date <= now else { missing.append(row); continue }
                dates.append((row, date))
            }
        }
        // Swift's stable sort retains the original queue order for equal dates.
        items = mode == .lastAir ? dates.sorted { $0.1 > $1.1 }.map(\.0) : matches
        unknown = missing
    }
}

/// A small in-memory projection of one exact response. No assumptions about season lengths,
/// release cadence or series finality. An incomplete, ambiguous or undated list stays unknown.
struct CWAirInventory: Sendable {
    struct Episode {
        let id: String
        let season: Int?
        let number: Int?
        let released: String?
        let admitted: Bool
    }

    struct Air: Equatable, Sendable {
        let date: Date
        let dayOnly: Bool

        func days(from now: Date) -> Int? {
            guard date > now else { return nil }
            var utc = Calendar(identifier: .iso8601)
            utc.timeZone = TimeZone(secondsFromGMT: 0)!
            return utc.dateComponents([.day], from: utc.startOfDay(for: now), to: utc.startOfDay(for: date)).day
        }
    }

    struct Summary: Equatable, Sendable {
        var latest: Date?
        var next: Air?
        var unwatched: Int?
    }

    private let dated: [String: Air]
    private let special: Set<String>
    private let last: Date

    func hasFuture(after now: Date) -> Bool { last > now }

    init?(titleID: String, episodes: [Episode]) {
        guard !titleID.isEmpty, !episodes.isEmpty, episodes.count <= 10_000 else { return nil }
        var dates: [String: Air] = [:]
        var specials = Set<String>()
        var coordinates: [Int: Set<Int>] = [:]
        for row in episodes {
            guard let season = row.season, season >= 0, !row.id.isEmpty, row.id != titleID,
                  dates[row.id] == nil, !specials.contains(row.id) else { return nil }
            if season == 0 { specials.insert(row.id); continue }
            guard row.admitted, let number = row.number, number > 0,
                  coordinates[season, default: []].insert(number).inserted,
                  let stamp = ReleaseAgenda.Stamp.parse(row.released) else { return nil }
            let parts = row.id.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count >= 3, let s = Int(parts[parts.count - 2]), let e = Int(parts[parts.count - 1]) {
                if row.id.hasPrefix("kitsu:"), parts.count == 3 {
                    guard parts.dropLast().joined(separator: ":") == titleID, e == number else { return nil }
                } else {
                    guard parts.dropLast(2).joined(separator: ":") == titleID, s == season, e == number else { return nil }
                }
            }
            switch stamp {
            case .day(let day):
                guard let date = try? ReleaseAgenda.Stamp.utcDay.parse(day) else { return nil }
                dates[row.id] = Air(date: date, dayOnly: true)
            case .instant(let date): dates[row.id] = Air(date: date, dayOnly: false)
            }
        }
        guard !dates.isEmpty, coordinates.keys.max() == coordinates.count,
              coordinates.values.allSatisfy({ $0.max() == $0.count }) else { return nil }
        dated = dates
        special = specials
        last = dates.values.map(\.date).max() ?? .distantPast
    }

    func summary(videoID: String?, upNext: Bool, watched: Set<String>?, now: Date) -> Summary {
        guard let videoID, let active = dated[videoID], active.date <= now else { return .init() }
        var result = Summary()
        // An unknown watched ID can indicate that the response omitted a season, or changed providers.
        if let watched, watched.allSatisfy({ dated[$0] != nil || special.contains($0) }) {
            result.unwatched = 0
        }
        for (id, air) in dated {
            if air.date <= now {
                if air.date > (result.latest ?? .distantPast) { result.latest = air.date }
                let complete = id == videoID ? upNext : watched?.contains(id) == true
                if !complete { result.unwatched? += 1 }
            } else if air.date < (result.next?.date ?? .distantFuture)
                        || (air.date == result.next?.date && air.dayOnly) {
                result.next = air
            }
        }
        return result
    }
}
