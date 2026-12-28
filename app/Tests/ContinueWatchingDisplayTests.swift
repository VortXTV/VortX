import Foundation

@main
private enum ContinueWatchingDisplayTests {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1_774_742_400) // 2026-03-29 00:00 UTC
        func stamp(_ seconds: Double) -> String {
            now.addingTimeInterval(seconds).ISO8601Format()
        }
        func point(_ remaining: Double?, last: String? = nil, next: Bool = false) -> CWDisplayPoint {
            CWDisplayPoint(offset: 120_000, duration: remaining.map { $0 + 120_000 } ?? 0,
                           activity: last, upNext: next)
        }
        let values = [point(1_800_000), point(3_600_000), point(7_200_000), point(1_800_001),
                      point(7_200_001), point(nil), point(1, next: true), point(.infinity), point(.nan),
                      point(0), point(-5), point(0.5)]
        func groups(_ mode: CWDisplayOptions.Mode) -> CWDisplayGroups<Int> {
            CWDisplayGroups(Array(values.indices), mode: mode, now: now, point: { values[$0] }, lastAir: { _ in nil })
        }
        precondition(groups(.all).items == Array(values.indices) && groups(.all).unknown.isEmpty)
        precondition(groups(.minutes30).items == [0, 11])
        precondition(groups(.minutes60).items == [0, 1, 3, 11])
        precondition(groups(.minutes120).items == [0, 1, 2, 3, 11])
        precondition(groups(.minutes30).unknown == Array(5...10))
        precondition(values[3].remainingMinutes == 31 && values[11].remainingMinutes == 1)
        for bad in [0.0, -1, .infinity, .nan] {
            precondition(CWDisplayPoint(offset: bad, duration: 1_800_000, activity: nil, upNext: false).remainingMinutes == nil)
        }
        precondition(point(90_000_000).remainingMinutes == nil)
        let estimate = point(5_000, last: stamp(-31 * 86_400)).forDisplay(local: false)
        precondition(estimate.remainingMinutes == nil && estimate.activity == stamp(-31 * 86_400))
        print("PASS exact limits, invalid time, private percentages, up next and original order")

        let cutoff = -30.0 * 86_400
        let dates = [stamp(cutoff), stamp(cutoff - 1), stamp(cutoff + 1), stamp(1),
                     "2026-02-27T01:00:00+01:00", "2026-02-30T00:00:00Z", "2026-01-01", "bad", ""]
        let idle = CWDisplayGroups(Array(dates.indices), mode: .idle, now: now,
            point: { point(nil, last: dates[$0]) }, lastAir: { _ in nil })
        precondition(idle.items == [0, 1, 4] && idle.unknown == [3, 5, 6, 7, 8])
        let aired = CWDisplayGroups([0, 1, 2, 3, 4, 5], mode: .lastAir, now: now,
            point: { _ in point(nil) }, lastAir: { [nil, now, now.addingTimeInterval(-1), now, now.addingTimeInterval(1), nil][$0] })
        precondition(aired.items == [1, 3, 2] && aired.unknown == [0, 4, 5])
        print("PASS idle elapsed cutoff, unknown dates, stable last-air order")

        typealias Episode = CWAirInventory.Episode
        func episode(_ n: Int, _ date: String?, season: Int = 1, id: String? = nil, admitted: Bool = true) -> Episode {
            Episode(id: id ?? "t:\(season):\(n)", season: season, number: n, released: date, admitted: admitted)
        }
        let first = episode(1, "2026-03-27")
        let second = episode(2, stamp(-1))
        let third = episode(3, stamp(0))
        let future = episode(4, "2026-03-30")
        let later = episode(1, "2026-03-31T01:30:00+02:00", season: 2)
        let rows = [second, first, third, later, future, episode(1, nil, season: 0)]
        let inventory = CWAirInventory(titleID: "t", episodes: rows)!
        let statuses = inventory.summary(videoID: second.id, upNext: false, watched: [first.id, second.id], now: now)
        precondition(statuses.latest == now && statuses.unwatched == 2)
        precondition(statuses.next?.date == now.addingTimeInterval(86_400) && statuses.next?.dayOnly == true)
        precondition(statuses.next?.days(from: now) == 1)
        precondition(statuses.next?.days(from: now.addingTimeInterval(86_399)) == 1)
        precondition(statuses.next?.days(from: now.addingTimeInterval(86_400)) == nil)
        precondition(inventory.summary(videoID: second.id, upNext: true, watched: [first.id], now: now).unwatched == 1)
        precondition(inventory.summary(videoID: second.id, upNext: false, watched: nil, now: now).unwatched == nil)
        precondition(inventory.summary(videoID: "missing", upNext: false, watched: [], now: now) == .init())
        precondition(inventory.summary(videoID: future.id, upNext: true, watched: [], now: now) == .init())
        precondition(inventory.summary(videoID: second.id, upNext: false, watched: ["other"], now: now).unwatched == nil)
        let after = inventory.summary(videoID: first.id, upNext: true, watched: [second.id, third.id, future.id],
                                      now: now.addingTimeInterval(86_400))
        precondition(after.unwatched == 0 && after.latest == now.addingTimeInterval(86_400))
        precondition(after.next?.dayOnly == false && after.next?.date == now.addingTimeInterval(2 * 86_400 - 1800))
        let fallBack = CWAirInventory(titleID: "t", episodes: [first, episode(2, "2026-10-25T01:30:00+01:00"),
                                                                episode(3, "2026-10-25T01:30:00+00:00")])!
        let autumn = Date.ISO8601FormatStyle()
        let firstHour = try autumn.parse("2026-10-25T00:30:00Z")
        let dst = fallBack.summary(videoID: first.id, upNext: false, watched: [], now: firstHour)
        precondition(dst.latest == firstHour && dst.next?.date == firstHour.addingTimeInterval(3600))
        let rejected: [[Episode]] = [[], [second], [first, third], [first, first], [first, episode(2, nil)],
            [first, episode(2, "2026-02-30")], [first, episode(2, "2026-03-30", id: first.id)],
            [first, episode(2, "2026-03-30", admitted: false)], [first, episode(2, "2026-03-30", id: "x:1:2")],
            [first, episode(2, "2026-03-30", id: "t:2:2")], [first, episode(1, "2026-03-30", season: 3)]]
        for bad in rejected { precondition(CWAirInventory(titleID: "t", episodes: bad) == nil) }
        print("PASS verified regular episodes, exact watched sets, override for active rewatch, UTC and both DST changes")

        let options = CWDisplayOptions()
        precondition(options.activation == .play && options.art == .inherit && options.labels == .inherit && options.badges)
        precondition(options.action(local: true, knownType: true, permitted: true) == .play)
        var changed = options
        changed.activation = .sources
        changed.labels = .hide
        changed.art = .poster
        changed.badges = false
        precondition(changed.action(local: true, knownType: true, permitted: true) == .sources)
        precondition(changed.action(local: false, knownType: true, permitted: true) == .details)
        precondition(changed.action(local: true, knownType: false, permitted: true) == .details)
        precondition(changed.action(local: true, knownType: true, permitted: false) == nil)
        let data = try JSONEncoder().encode(changed)
        let loaded = try JSONDecoder().decode(CWDisplayOptions.self, from: data)
        precondition(loaded == changed && options != changed)
        changed.activation = .details
        precondition(changed.action(local: true, knownType: true, permitted: true) == .details)
        print("PASS profile-local options, primary activation and unavailable choices")

        let big = Array(0..<10_000)
        var reads = 0
        let finish = CWDisplayGroups(big, mode: .minutes30, now: now, point: { n in
            reads += 1
            return point(n.isMultiple(of: 2) ? nil : 1_800_000)
        }, lastAir: { _ in fatalError("no calendar query for Finish") })
        precondition(reads == big.count && finish.items == big.filter { !$0.isMultiple(of: 2) })
        precondition(finish.unknown == big.filter { $0.isMultiple(of: 2) })
        reads = 0
        let sort = CWDisplayGroups(big, mode: .lastAir, now: now, point: { _ in fatalError() }, lastAir: { n in
            reads += 1
            return n.isMultiple(of: 2) ? nil : now.addingTimeInterval(Double(n - 10_000))
        })
        precondition(reads == big.count && sort.items == finish.items.reversed() && sort.unknown == finish.unknown)
        print("PASS 10,000 rows, single read per lookup, original cards retained")
    }
}
