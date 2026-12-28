import Foundation

/// Wall time selects a UTC day only. Credit is bounded by both monotonic elapsed
/// time and observed media advancement. Never bridge a pause, seek or replacement.
struct LiveWatchSpan {
    let end: Double
    let milliseconds: Int
}

struct LiveWatchClock<Owner: Equatable> {
    private struct Sample {
        let owner: Owner
        let uptime, wall, position, rate: Double
    }
    private var previous: Sample?

    mutating func reset() { previous = nil }

    mutating func observe(owner: Owner, uptime: Double, wall: Double, position: Double,
                          rate: Double, eligible: Bool) -> LiveWatchSpan? {
        guard eligible, uptime.isFinite, uptime >= 0, wall.isFinite, position.isFinite, position >= 0,
              rate.isFinite, rate > 0 else { reset(); return nil }
        defer { previous = Sample(owner: owner, uptime: uptime, wall: wall, position: position, rate: rate) }
        guard let previous, previous.owner == owner, previous.rate == rate else { return nil }
        let elapsed = uptime - previous.uptime
        let advanced = (position - previous.position) / rate
        guard elapsed > 0, elapsed <= 2, advanced > 0, advanced <= elapsed * 1.5 + 0.25,
              wall >= previous.wall, abs(wall - previous.wall - elapsed) < 0.25 else { return nil }
        let milliseconds = Int(min(elapsed, advanced) * 1000)
        return milliseconds > 0 ? LiveWatchSpan(end: wall, milliseconds: milliseconds) : nil
    }
}

struct LiveWatchLedger: Codable {
    enum Period: Int, CaseIterable { case today = 1, week = 7, month = 30, all = 366 }
    struct Rank: Identifiable {
        let station: String
        let rank, milliseconds: Int
        var id: String { station }
    }
    struct Summary {
        let milliseconds: Int
        let top: [Rank]
    }
    private struct Bucket: Codable {
        let day: Int
        let station: String
        var milliseconds: Int
    }

    static let capacity = 512
    private static let dayLength = 86_400_000
    private var buckets: [Bucket] = []
    private(set) var consent = UUID()

    private static func valid(_ station: String) -> Bool {
        station.utf8.count == 72 && station.hasPrefix("station.") && station.utf8.dropFirst(8).allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    /// Validate even local input. Duplicate buckets and impossible daily totals
    /// must not turn corrupt storage into an inflated measurement or an opt-in.
    var valid: Bool {
        guard buckets.count <= Self.capacity else { return false }
        var totals: [Int: Int] = [:], seen = Set<String>()
        for bucket in buckets {
            guard (0...3_000_000).contains(bucket.day), Self.valid(bucket.station),
                  (1...Self.dayLength).contains(bucket.milliseconds),
                  seen.insert(String(bucket.day) + bucket.station).inserted else { return false }
            totals[bucket.day, default: 0] += bucket.milliseconds
            if totals[bucket.day, default: 0] > Self.dayLength { return false }
        }
        return true
    }

    mutating func append(_ spans: [LiveWatchSpan], station: String) -> Bool {
        guard Self.valid(station), (1...128).contains(spans.count) else { return false }
        var days: [Int: Int] = [:]
        for span in spans {
            guard (1...2000).contains(span.milliseconds),
                  let end = Int(exactly: (span.end * 1000).rounded(.down)),
                  end >= span.milliseconds, end / Self.dayLength <= 3_000_000 else { return false }
            let day = end / Self.dayLength
            let today = min(span.milliseconds, end % Self.dayLength)
            if today > 0 { days[day, default: 0] += today }
            if today < span.milliseconds { days[day - 1, default: 0] += span.milliseconds - today }
        }
        guard let latest = days.keys.max() else { return false }
        var updated = buckets.filter { $0.day > latest - Period.all.rawValue }
        for (day, value) in days.sorted(by: { $0.key < $1.key }) {
            var milliseconds = value
            if let index = updated.firstIndex(where: { $0.day == day && $0.station == station }) {
                milliseconds += updated.remove(at: index).milliseconds
            }
            let total = updated.lazy.filter { $0.day == day }.reduce(milliseconds) { $0 + $1.milliseconds }
            guard total <= Self.dayLength else { return false }
            updated.append(Bucket(day: day, station: station, milliseconds: milliseconds))
        }
        buckets = Array(updated.suffix(Self.capacity))
        return true
    }

    func summary(_ period: Period, today: Int, visible: Set<String>) -> Summary {
        var totals: [String: Int] = [:]
        for row in buckets where row.day <= today && today - row.day < period.rawValue && visible.contains(row.station) {
            totals[row.station, default: 0] += row.milliseconds
        }
        let top = totals.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.prefix(8).enumerated().map { Rank(station: $1.key, rank: $0 + 1, milliseconds: $1.value) }
        return Summary(milliseconds: totals.values.reduce(0, +), top: top)
    }
}

/// Same account purge, backup exclusions and binding replacement as the guide.
/// The entire opt-in is one local document. A missing slot always means off.
@MainActor struct LiveWatchTimeStore {
    private let storage: LiveTVStorage
    private let key: String
    private static let limit = 80 * 1024

    init(storage: LiveTVStorage, profile: UUID, stamp: String) {
        self.storage = storage
        key = LiveTVPreferences.layoutKey + "." + profile.uuidString + "." + stamp + ".viewing"
    }

    var hasData: Bool { storage.containsValue(forKey: key) }

    func read() -> LiveWatchLedger? {
        guard let data = storage.data(forKey: key), data.count <= Self.limit,
              let book = try? JSONDecoder().decode(LiveWatchLedger.self, from: data), book.valid else { return nil }
        return book
    }

    private func save(_ book: LiveWatchLedger) -> Bool {
        guard let data = try? JSONEncoder().encode(book), data.count <= Self.limit else { return false }
        storage.setData(data, forKey: key)
        return storage.data(forKey: key) == data
    }

    func enable() -> Bool { !hasData && save(LiveWatchLedger()) }

    func erase(consent: UUID) -> Bool { read()?.consent == consent && save(LiveWatchLedger()) }

    func disable() -> Bool {
        storage.setData(nil, forKey: key)
        return !hasData
    }

    func append(_ spans: [LiveWatchSpan], station: String, consent: UUID) -> Bool {
        guard var book = read(), book.consent == consent, book.append(spans, station: station) else { return false }
        return save(book)
    }
}

/// One screen, one viewer epoch and one opt-in. Pending samples contain only
/// measured intervals. A revoked grant can never be renewed by player callbacks.
@MainActor final class LiveWatchSession<Owner: Equatable> {
    private let store: LiveWatchTimeStore
    private let station: String
    private let consent: UUID
    private let current: () -> Bool
    private var clock = LiveWatchClock<Owner>()
    private var pending: [LiveWatchSpan] = []
    private var pendingTime = 0
    private var closed = false

    init?(store: LiveWatchTimeStore, station: String, current: @escaping () -> Bool) {
        guard let consent = store.read()?.consent, current() else { return nil }
        self.store = store
        self.consent = consent
        self.station = station
        self.current = current
    }

    func sample(owner: Owner, uptime: Double, wall: Double, position: Double, rate: Double, eligible: Bool) {
        guard !closed else { return }
        guard eligible else { suspend(); return }
        guard current() else { retire(); return }
        guard let span = clock.observe(owner: owner, uptime: uptime, wall: wall, position: position,
                                       rate: rate, eligible: true) else { return }
        pending.append(span)
        pendingTime += span.milliseconds
        if pendingTime >= 5000 || pending.count == 128 { flush() }
    }

    func suspend() {
        clock.reset()
        flush()
    }

    private func flush() {
        guard !pending.isEmpty else { return }
        guard current(), store.append(pending, station: station, consent: consent) else { retire(); return }
        pending.removeAll(keepingCapacity: true)
        pendingTime = 0
    }

    private func retire() {
        closed = true
        pending.removeAll()
        pendingTime = 0
        clock.reset()
    }
}
