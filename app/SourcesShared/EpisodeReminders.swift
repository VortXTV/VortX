import Foundation

/// Only opaque identities and exact air times belong in the local reminder store.
struct EpisodeReminders: Codable, Equatable {
    static let legacyKey = "stremiox.notifyNewEpisodes"
    static let prefix = "stremiox.nextep."
    static let limits = [1, 3, 5, 0]
    static func key(_ owner: String) -> String { "vortx.episodeReminders." + owner }
    static func series(_ id: String) -> String { ReleaseAgenda.digest(["series", id]) }
    static func movie(_ id: String) -> String { ReleaseAgenda.digest(["movie", id]) }

    struct Slot: Codable, Equatable {
        let series: String
        let episode: String
        let fire: Date
        var withdrawn: Bool?
        var movie: Bool?
        var identifier: String { prefix + ReleaseAgenda.digest([episode, String(fire.timeIntervalSince1970)]) }

        init(owner: String, movieID: String, fire: Date) {
            movie = true
            series = EpisodeReminders.movie(movieID)
            episode = ReleaseAgenda.digest([owner, series, "release"])
            self.fire = Date(timeIntervalSince1970: fire.timeIntervalSince1970.rounded(.up))
        }

        init(owner: String, seriesID: String, episodeID: String, fire: Date) {
            series = EpisodeReminders.series(seriesID)
            episode = ReleaseAgenda.digest([owner, series, episodeID])
            // Never truncate an air time to the previous minute or second.
            self.fire = Date(timeIntervalSince1970: fire.timeIntervalSince1970.rounded(.up))
        }
    }

    private(set) var movies: Set<String>?
    var enabled = true
    var limit = 0
    var quiet = false
    var start = 22
    var end = 7
    private(set) var muted = Set<String>()
    private(set) var followed = Set<String>()
    var source: String?
    var candidates = [Slot]()
    var reservations = [Slot]()
    private(set) var retiredThrough: Date?
    // Older receipts need only the opaque episode identity, never a title or an air date.
    private(set) var previousEpisodes: [String]?
    private static let historyLimit = 4096
    private static let pendingLimit = 60
    private static let receiptLimit = 512

    private var valid: Bool {
        Self.limits.contains(limit) && (0..<24).contains(start) && (0..<24).contains(end) && start != end
            && muted.isDisjoint(with: followed) && muted.count + followed.count <= 4096
            && (movies?.count ?? 0) <= 60 && candidates.count <= 128 && reservations.count <= Self.receiptLimit
            && (previousEpisodes?.count ?? 0) <= Self.historyLimit
    }

    static func restore(_ stored: Any?, legacy: Any?) -> Self? {
        guard let stored else {
            guard let legacy else { return Self() }
            guard let value = legacy as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
            return Self(enabled: value.boolValue)
        }
        func digest(_ key: String) -> Bool {
            key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard let data = stored as? Data, data.count <= 768_000,
              let plan = try? JSONDecoder().decode(Self.self, from: data), plan.valid,
              plan.previousEpisodes?.allSatisfy(digest) != false,
              plan.movies?.allSatisfy(digest) != false,
              plan.source.map(digest) != false, plan.muted.allSatisfy(digest), plan.followed.allSatisfy(digest),
              (plan.candidates + plan.reservations).allSatisfy({ digest($0.series) && digest($0.episode) }) else { return nil }
        return plan
    }

    func follows(_ series: String, saved: Bool) -> Bool {
        !muted.contains(series) && (saved || followed.contains(series) || movies?.contains(series) == true)
    }

    mutating func setFollowing(_ on: Bool, series: String, saved: Bool) {
        muted.remove(series)
        followed.remove(series)
        if on && !saved { followed.insert(series) }
        if !on {
            muted.insert(series)
            withdraw(series)
        }
    }

    /// Movies require a deliberate one-off choice. A saved series already
    /// participates, so its bell edits the existing per-series preference.
    mutating func setRelease(_ slot: Slot, following: Bool, saved: Bool) {
        guard !following || enabled else { return }
        if slot.movie == true {
            if !following {
                movies?.remove(slot.series)
                withdraw(slot.series)
                return
            }
            var next = movies ?? []
            next.insert(slot.series)
            guard next.count <= 60 else { return }
            movies = next
        } else {
            setFollowing(following, series: slot.series, saved: saved)
            guard following else { return }
        }
        candidates.removeAll { $0.series == slot.series }
        candidates.append(slot)
    }

    mutating func withdraw(_ series: String) {
        candidates.removeAll { $0.series == series }
        // Keep a spent receipt for accounting, but never display its notice again.
        for index in reservations.indices where reservations[index].series == series {
            reservations[index].withdrawn = true
        }
    }

    func isQuiet(_ date: Date, calendar: Calendar) -> Bool {
        let hour = calendar.component(.hour, from: date)
        return quiet && (start < end ? (start..<end).contains(hour) : hour >= start || hour < end)
    }

    /// Keep only the current library and explicit follows. A changed account or
    /// catalogue source must re-establish its air dates from current metadata.
    mutating func trim(source: String?, saved: Set<String>, now: Date, eligibleMovies: Set<String>? = nil) {
        if self.source != source || source == nil {
            candidates.removeAll()
            movies = nil
            self.source = source
            retiredThrough = now
        }
        if !enabled { retiredThrough = now; movies = nil }
        if var subscribed = movies {
            if let eligibleMovies { subscribed.formIntersection(eligibleMovies) }
            let active = (candidates + reservations).filter { $0.movie == true && now.timeIntervalSince($0.fire) < 600 }
            subscribed.formIntersection(active.map(\.series))
            movies = subscribed.isEmpty ? nil : subscribed
        }
        // Once an explicit follow enters the library, later removal ends the subscription.
        followed.subtract(saved)
        let horizon = ReleaseAgenda.horizon(from: now, calendar: .current)
        candidates = Array(candidates.filter {
            $0.fire > now && $0.fire < horizon && follows($0.series, saved: saved.contains($0.series))
        }.sorted { $0.fire < $1.fire }.prefix(128))
        let live = Set(candidates.map(\.identifier))
        let spent = reservations.filter { $0.fire <= now }.sorted { $0.fire < $1.fire }
        // Leave room for 60 future requests. Older episodes still suppress duplicate
        // alerts after the local-day accounting window, including after a relaunch.
        let recentCount = spent.reversed().prefix { now.timeIntervalSince($0.fire) <= 172_800 }.count
        let keep = min(Self.receiptLimit - Self.pendingLimit, recentCount)
        if spent.count > keep {
            let expired = spent.dropLast(keep).map(\.episode)
            previousEpisodes = Array(((previousEpisodes ?? []) + expired).suffix(Self.historyLimit))
        }
        let pending = reservations.filter { $0.fire > now && enabled && live.contains($0.identifier) }
        reservations = spent.suffix(keep).map { slot in
            if follows(slot.series, saved: saved.contains(slot.series)) { return slot }
            var retired = slot
            retired.withdrawn = true
            return retired
        } + pending
    }

    func recent(saved: Set<String>, now: Date, calendar: Calendar) -> Slot? {
        guard enabled, valid, !isQuiet(now, calendar: calendar) else { return nil }
        return reservations.last { slot in
            slot.withdrawn != true && slot.fire <= now && slot.fire > (retiredThrough ?? .distantPast) && now.timeIntervalSince(slot.fire) < 600
                && calendar.isDate(slot.fire, inSameDayAs: now) && !isQuiet(slot.fire, calendar: calendar)
                && follows(slot.series, saved: saved.contains(slot.series))
        }
    }

    /// A future reservation is replaceable. Once its time passes it spends a slot on
    /// that local day, even if the system notification has since been dismissed.
    func admitted(saved: Set<String>, now: Date, calendar: Calendar) -> [Slot] {
        guard enabled, valid else { return [] }
        let horizon = ReleaseAgenda.horizon(from: now, calendar: calendar)
        let spent = reservations.filter { $0.fire <= now }
        var counts = Dictionary(grouping: spent) { calendar.startOfDay(for: $0.fire) }.mapValues(\.count)
        var episodes = Set(previousEpisodes ?? [])
        episodes.formUnion(spent.map(\.episode))
        var seen = Set<String>()
        var pending = [Slot]()
        for slot in candidates.sorted(by: { ($0.fire, $0.episode) < ($1.fire, $1.episode) }) {
            guard slot.fire > now, slot.fire < horizon, follows(slot.series, saved: saved.contains(slot.series)),
                  seen.insert(slot.series).inserted, episodes.insert(slot.episode).inserted,
                  !isQuiet(slot.fire, calendar: calendar) else { continue }
            let day = calendar.startOfDay(for: slot.fire)
            guard limit == 0 || counts[day, default: 0] < limit else { continue }
            counts[day, default: 0] += 1
            pending.append(slot)
            if pending.count == Self.pendingLimit { break }
        }
        return pending
    }

    /// The caller serializes reconciliations. Recheck the owner and preferences
    /// after each system call, including when cancellation races an in-flight add.
    @MainActor static func reconcile(_ desired: [Slot], queue: any EpisodeReminderQueue,
                                     now: () -> Date, current: () -> Bool) async -> [Slot]? {
        let (allowed, pending) = await queue.inspect()
        var owned = pending.filter { $0.hasPrefix(prefix) }
        guard current() else { queue.remove(owned); return nil }
        let upcoming = allowed ? desired.filter { $0.fire > now() } : []
        let keep = Set(upcoming.map(\.identifier))
        queue.remove(owned.subtracting(keep))
        var booked = [Slot]()
        for slot in upcoming {
            guard current() else { queue.remove(owned); return nil }
            if pending.contains(slot.identifier) { booked.append(slot); continue }
            guard slot.fire > now() else { continue }
            let added = await queue.add(slot)
            if added { owned.insert(slot.identifier) }
            guard current() else { queue.remove(owned); return nil }
            guard added else { continue }
            booked.append(slot)
        }
        return booked
    }
}

@MainActor
protocol EpisodeReminderQueue {
    func inspect() async -> (Bool, Set<String>)
    func remove(_ ids: Set<String>)
    func add(_ slot: EpisodeReminders.Slot) async -> Bool
}
