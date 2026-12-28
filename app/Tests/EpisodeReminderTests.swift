import Foundation

@MainActor
private final class TestQueue: EpisodeReminderQueue {
    var allowed = true
    var pending: Set<String> = ["foreign", "stremiox.nextep.legacy"]
    var adds = 0
    var onAdd: (() -> Void)?
    var rejects = false

    func inspect() async -> (Bool, Set<String>) { (allowed, pending) }
    func remove(_ ids: Set<String>) { pending.subtract(ids) }
    func add(_ slot: EpisodeReminders.Slot) async -> Bool {
        adds += 1
        onAdd?()
        if rejects { return false }
        pending.insert(slot.identifier)
        return true
    }
}

@main
enum EpisodeReminderTests {
    @MainActor static func main() async throws {
        var checks = 0
        func check(_ condition: Bool, _ explanation: String) {
            precondition(condition, explanation)
            checks += 1
        }
        typealias Plan = EpisodeReminders
        let owner = ReleaseAgenda.digest(["viewer"])
        let other = ReleaseAgenda.digest(["another"])
        var local = Calendar(identifier: .gregorian)
        local.timeZone = TimeZone(identifier: "America/New_York")!
        func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
        func slot(_ id: String, _ text: String, _ episode: String = "1") -> Plan.Slot {
            Plan.Slot(owner: owner, seriesID: id, episodeID: episode, fire: at(text))
        }
        let now = at("2026-03-07T22:00:00Z")
        let a = slot("first", "2026-03-07T23:00:00Z")
        let b = slot("second", "2026-03-08T02:59:59Z")
        let c = slot("third", "2026-03-08T03:00:00Z")
        let d = slot("fourth", "2026-03-08T05:00:00Z")
        let e = slot("fifth", "2026-03-08T10:59:59Z")
        let f = slot("sixth", "2026-03-08T11:00:00Z")
        let g = slot("seventh", "2026-03-09T04:00:00Z")
        let all = [a, b, c, d, e, f, g]
        let saved = Set(all.map(\.series))
        var plan = Plan()
        func next(_ time: Date = now) -> [Plan.Slot] {
            plan.admitted(saved: saved, now: time, calendar: local)
        }
        check(plan.enabled && !plan.quiet && plan.limit == 0, "existing defaults")
        check(Plan.restore(nil, legacy: false)?.enabled == false && Plan.restore(nil, legacy: 1) == nil,
              "respect a prior opt-out and reject an invalid legacy type")
        check(Plan.restore(Data("{}".utf8), legacy: true) == nil, "corruption cannot silently turn alerts back on")
        check(Plan.Slot(owner: other, seriesID: "first", episodeID: "1", fire: a.fire).identifier != a.identifier,
              "requests cannot migrate between profiles")
        check(!a.identifier.contains("first") && !a.identifier.contains("viewer"), "opaque local identifier")
        let horizon = ReleaseAgenda.horizon(from: now, calendar: local)
        plan.candidates = all.reversed() + [a, slot("first", "2026-03-09T08:00:00Z", "2"),
            .init(owner: owner, seriesID: "other", episodeID: "1", fire: horizon)]
        check(next() == all, "one next reminder per saved series, soonest first")
        plan.quiet = true
        check(next() == [a, b, f], "22 inclusive, 07 exclusive, local midnight and DST")
        plan.start = 7; plan.end = 22
        check(next() == [c, d, e, g], "same-day quiet interval")
        plan.start = 7; plan.end = 7
        check(try next().isEmpty && Plan.restore(JSONEncoder().encode(plan), legacy: true) == nil,
              "ambiguous equal endpoints fail closed")
        plan.quiet = false; plan.end = 21; plan.limit = 2
        check(next().isEmpty, "unsupported cap cannot bypass admission")
        plan.limit = 1
        check(next() == [a, d, g], "local day, including a 23-hour spring date")
        plan.reservations = next()
        check(next() == [a, d, g], "same-day refresh is idempotent")
        check(next(a.fire) == [d, g], "a spent slot cannot admit another series later that day")
        let stored = try JSONEncoder().encode(plan)
        check(!String(decoding: stored, as: UTF8.self).contains("first"), "no raw series identity stored")
        plan = Plan.restore(stored, legacy: nil)!
        check(next(b.fire) == [d, g], "a process restart preserves today's cap")
        check(next(d.fire) == [g], "do not replay expired dates on resume")
        plan.limit = 3
        check(next() == all, "three per local date")
        plan.limit = 5
        check(next() == all, "five per local date")
        plan.setFollowing(false, series: a.series, saved: true)
        check(!next().contains(a), "per-series opt-out")
        plan.setFollowing(true, series: a.series, saved: true)
        plan.candidates = all
        check(next().contains(a), "opt back in")
        check(plan.admitted(saved: [], now: now, calendar: local).isEmpty, "library removal retires reservations")
        plan.setFollowing(true, series: a.series, saved: false)
        check(plan.admitted(saved: [], now: now, calendar: local) == [a], "explicitly followed unsaved title")
        plan.setFollowing(false, series: a.series, saved: false)
        check(plan.admitted(saved: [], now: now, calendar: local).isEmpty, "cancel an unsaved follow")
        plan.enabled = false
        check(next().isEmpty, "master switch")
        plan.enabled = true
        plan.setFollowing(true, series: a.series, saved: true)
        plan.candidates = [a, b, c]
        plan.limit = 1
        plan.reservations = []
        let queue = TestQueue()
        var current = true
        func apply(_ desired: [Plan.Slot]) async -> [Plan.Slot]? {
            await EpisodeReminders.reconcile(desired, queue: queue, now: { now }, current: { current })
        }
        check(await apply(next()) == [a] && queue.pending == ["foreign", a.identifier],
              "clear legacy requests, retain unrelated app notifications")
        check(await apply(next()) == [a] && queue.adds == 1, "equal snapshots do not submit twice")
        queue.allowed = false
        check(await apply(next()) == [] && queue.pending == ["foreign"], "revoked permission retires alerts")
        queue.allowed = true; queue.rejects = true
        check(await apply(next()) == [] && queue.pending == ["foreign"], "a failed add consumes no slot")
        queue.rejects = false; queue.onAdd = { current = false }
        check(await apply(next()) == nil && queue.pending == ["foreign"], "retire an add that crosses an ownership boundary")
        plan.reservations = [a, b, c]
        plan.source = owner
        plan.trim(source: owner, saved: saved, now: a.fire)
        check(plan.recent(saved: saved, now: a.fire, calendar: local) == a,
              "an in-app reminder is visible at its scheduled instant")
        check(plan.recent(saved: saved, now: a.fire.addingTimeInterval(600), calendar: local) == nil,
              "no catch-up storm on a later launch")
        plan.trim(source: other, saved: saved, now: a.fire)
        check(plan.candidates.isEmpty && plan.reservations == [a], "changed sources retire forecasts but keep the spent cap")
        plan.trim(source: other, saved: [], now: a.fire)
        check(plan.recent(saved: [], now: a.fire, calendar: local) == nil, "removed rows cannot produce reminders")
        plan.enabled = false
        check(plan.recent(saved: saved, now: a.fire, calendar: local) == nil, "disable retires the in-app notice")
        let six = (1...6).map {
            Plan.Slot(owner: owner, seriesID: "cap\($0)", episodeID: "same", fire: now.addingTimeInterval(Double($0) * 60))
        }
        let sixSaved = Set(six.map(\.series))
        plan = Plan()
        plan.candidates = six.reversed()
        for cap in [0, 1, 3, 5] {
            plan.limit = cap
            check(plan.admitted(saved: sixSaved, now: now, calendar: local) == Array(six.prefix(cap == 0 ? 6 : cap)),
                  "earliest episodes win independently of metadata order")
        }
        plan.limit = 1
        plan.reservations = [a]
        let shifted = slot("first", "2026-03-08T11:00:00Z")
        plan.candidates = [shifted]
        check(next(a.fire).isEmpty, "a metadata change cannot replay an already spent episode")
        plan.candidates = [
            .init(owner: owner, seriesID: "first", episodeID: "at", fire: now),
            .init(owner: owner, seriesID: "second", episodeID: "end", fire: horizon)
        ]
        check(next().isEmpty, "neither now nor the 45-day boundary is future admission")
        let fractional = Plan.Slot(owner: owner, seriesID: "second", episodeID: "fraction", fire: now.addingTimeInterval(0.2))
        check(fractional.fire == now.addingTimeInterval(1), "round up instead of alerting prematurely")
        plan.quiet = true; plan.start = 1; plan.end = 2
        check(plan.isQuiet(at("2026-11-01T05:30:00Z"), calendar: local)
              && plan.isQuiet(at("2026-11-01T06:30:00Z"), calendar: local), "both repeated fall hours are quiet")
        plan.start = -1
        let malformed = try JSONEncoder().encode(plan)
        check(Plan.restore(malformed, legacy: false) == nil, "out-of-range hours refuse restoration")
        current = true
        let retireAt = queue.adds + 2
        queue.onAdd = { if queue.adds == retireAt { current = false } }
        let interrupted = await apply([a,b,c])
        check(interrupted == nil && queue.pending == ["foreign"], "a late retirement removes every in-flight addition")
        queue.onAdd = nil
        var corrected = Plan()
        corrected.source = owner
        corrected.reservations = [a]
        corrected.limit = 1
        corrected.setFollowing(false, series: a.series, saved: true)
        corrected.trim(source: owner, saved: saved, now: a.fire)
        corrected.setFollowing(true, series: a.series, saved: true)
        corrected.trim(source: owner, saved: saved, now: a.fire)
        check(corrected.recent(saved: saved, now: a.fire, calendar: local) == nil,
              "muting and following again must not resurrect a current TV notice")
        corrected.candidates = [b]
        check(corrected.admitted(saved: saved, now: a.fire, calendar: local).isEmpty,
              "hiding a spent notice must not refund the daily limit")
        let threeDaysLater = a.fire.addingTimeInterval(3 * 86_400)
        corrected.trim(source: owner, saved: saved, now: threeDaysLater)
        corrected = try Plan.restore(JSONEncoder().encode(corrected), legacy: nil)!
        let retimed = Plan.Slot(owner: owner, seriesID: "first", episodeID: "1",
                               fire: threeDaysLater.addingTimeInterval(3600))
        let following = Plan.Slot(owner: owner, seriesID: "first", episodeID: "2",
                                 fire: threeDaysLater.addingTimeInterval(7200))
        corrected.candidates = [retimed]
        check(corrected.admitted(saved: saved, now: threeDaysLater, calendar: local).isEmpty,
              "a date correction after the cap history expires cannot replay the episode")
        corrected.candidates = [following]
        check(corrected.admitted(saved: saved, now: threeDaysLater, calendar: local) == [following],
              "the next distinct episode remains eligible")
        corrected.withdraw(following.series)
        check(corrected.admitted(saved: saved, now: threeDaysLater, calendar: local).isEmpty,
              "withdraw the prior forecast when a title becomes live")
        print("Episode reminder checks passed (\(checks))")
    }
}
