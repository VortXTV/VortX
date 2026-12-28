import Foundation

@main
enum ReleaseAgendaTests {
    static func main() throws {
        var checks = 0
        func check(_ condition: Bool, _ explanation: String) {
            precondition(condition, explanation)
            checks += 1
        }
        func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
        typealias Stamp = ReleaseAgenda.Stamp
        let midnightUTC = at("2027-02-03T00:00:00Z")
        check(ReleaseAgenda.automaticEpisodeDate(nil) == nil &&
              ReleaseAgenda.automaticEpisodeDate("  ") == nil, "missing release metadata stays eligible")
        check(ReleaseAgenda.automaticEpisodeDate("2027-02-03") == midnightUTC &&
              ReleaseAgenda.automaticEpisodeDate("2027-02-02T19:00:00-05:00") == midnightUTC &&
              ReleaseAgenda.automaticEpisodeDate("2027-02-03T05:30:00.500+05:30") == midnightUTC.addingTimeInterval(0.5),
              "a bare date is UTC midnight, timestamps include their offset and fractions")
        for raw in ["TBA", "2026-02-29", "2027-02-03T00:00:00", "2027-02-03T00:00:00Z trailing"] {
            check(ReleaseAgenda.automaticEpisodeDate(raw) == .distantFuture,
                  "uncertain dates cannot become undated through persistence")
        }
        var local = Calendar(identifier: .gregorian)
        local.timeZone = TimeZone(identifier: "America/New_York")!
        local.firstWeekday = 2
        let now = at("2026-03-07T16:00:00Z")
        let spring = at("2026-03-08T05:00:00Z"), autumn = at("2026-11-01T04:00:00Z")
        check(ReleaseAgenda.horizon(from: spring, calendar: local) == at("2026-04-22T04:00:00Z"), "45 days include the 23-hour day")
        check(ReleaseAgenda.horizon(from: autumn, calendar: local) == at("2026-12-16T05:00:00Z"), "45 days include the 25-hour day")
        check(ReleaseAgenda.boundedIDs(["", "A", "A", "B", "C"], maximum: 2) == ["A", "B"], "first unique IDs retained before applying the fetch bound")
        let month = ReleaseAgenda.month(containing: spring, calendar: local)
        check(month.count == 37 && month.prefix(6).allSatisfy { $0 == nil }, "Monday-first March grid has leading blanks")
        check(month.compactMap { $0 }[8] == at("2026-03-09T04:00:00Z"), "DST midnight in grid")
        let yearEnd = at("2026-12-31T18:00:00Z")
        check(ReleaseAgenda.shift(yearEnd, months: 1, calendar: local) == at("2027-01-01T05:00:00Z"), "December to January")
        let leap = ReleaseAgenda.month(containing: at("2028-02-27T15:00:00Z"), calendar: local)
        check(leap.compactMap { $0 }.count == 29, "leap month")
        check(["2026", "2026-02-29", "2026-13-01", "2026-03-08bad", "2026-03-08T11:00:00"].allSatisfy { Stamp.parse($0) == nil }, "no guessed date")
        check(["2026-03-08T25:00:00Z", "2026-03-08T13:00:00Zjunk", "2026-03-08T12:00:00Z\n",
               "2026-03-08T12:60:00Z"].allSatisfy { Stamp.parse($0) == nil }, "reject normalised and partial timestamps")
        check(ReleaseAgenda.isSaved(removed: nil, temp: nil, previouslyWatched: nil)
            && !ReleaseAgenda.isSaved(removed: true, temp: nil, previouslyWatched: nil)
            && !ReleaseAgenda.isSaved(removed: false, temp: true, previouslyWatched: nil)
            && !ReleaseAgenda.isSaved(removed: false, temp: false, previouslyWatched: true), "only saved rows supply library dates")
        struct Row: Identifiable, Equatable { let id: String; let date: Date }
        let old = Row(id: "one", date: spring)
        let changed = Row(id: "one", date: spring.addingTimeInterval(3600))
        let second = Row(id: "two", date: spring.addingTimeInterval(60))
        let expired = Row(id: "three", date: now)
        let released = [old, second, expired]
        let members = [["series", "one"], ["movie", "two"], ["movie", "three"]]
        let off = ReleaseAgenda.LibraryFilter()
        let on = ReleaseAgenda.LibraryFilter(library: members, enabled: true)
        check(!off.enabled && on.enabled, "saved-only releases are opt-in")
        check(off.visible(released, type: "series", by: \.date, now: now) == [old, second],
              "watchlist and SIMKL results remain available by default")
        check(on.visible(released, type: "series", by: \.date, now: now) == [old],
              "episode cards use saved series identities and exclude colliding movie identifiers")
        check(on.visible(released, type: "movie", by: \.date, now: now) == [second],
              "saved movies exclude both external titles and expired dates")
        let empty = ReleaseAgenda.LibraryFilter(library: [], enabled: true)
        check(empty.visible(released, type: "series", by: \.date, now: now).isEmpty,
              "a new empty profile cannot reuse another profile's matches")
        let changedLibrary = ReleaseAgenda.LibraryFilter(
            library: [["series", "two"], ["movie", "one"], ["movie", "three"]], enabled: true)
        check(changedLibrary.visible(released, type: "series", by: \.date, now: now) == [second],
              "replacing the active membership updates the rail even at the same count")
        check(off.visible(released, type: "movie", by: \.date, now: now) == [old, second],
              "removing the filter restores the original pool in order without refetching")
        check(ReleaseAgenda.libraryKey("one") == "vortx.releaseLibrary.one"
              && ReleaseAgenda.libraryKey("one") != ReleaseAgenda.libraryKey("two"),
              "the existing account and profile key remains isolated")
        func merge(_ fresh: [Row], unavailable: Set<String>) -> [Row] {
            ReleaseAgenda.merged(fresh, cached: [old, second, expired], unavailable: unavailable, by: \.date, now: now)
        }
        check(merge([], unavailable: []).isEmpty, "an authoritative empty schedule retires every old date")
        check(merge([], unavailable: ["two", "three"]) == [second], "only unavailable, unexpired titles survive")
        check(merge([changed], unavailable: ["two"]) == [second, changed], "mixed refresh moves a changed date and keeps the offline title once")
        let day = Stamp.parse("2026-03-08")!
        let instant = Stamp.parse("2026-03-08T05:45:00.000+01:00")!
        var east = local
        east.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        check(instant.date(in: local) == at("2026-03-08T04:45:00Z") && instant.date(in: east) == instant.date(in: local), "an instant stays fixed across zones")
        check(day.date(in: local) == spring && day.date(in: east) == at("2026-03-07T18:30:00Z"), "civil day stays local")
        typealias Event = ReleaseAgenda.Event
        let movie = Event(kind: "movie", titleID: "secret-account", episodeID: nil, title: "Cinema, snow; 道路", stamp: day)
        let revised = Event(kind: "movie", titleID: "secret-account", episodeID: nil, title: "Translated", stamp: instant)
        let episode = Event(kind: "series", titleID: "secret-account", episodeID: "hidden-id", title: "Drama", stamp: instant)
        let other = Event(kind: "series", titleID: "other-show", episodeID: "hidden-id", title: "Drama", stamp: instant)
        check(movie.id == revised.id && episode.id != movie.id && episode.id != other.id, "UID survives rescheduling, distinguishes colliding episode IDs")
        check(!Set([movie]).isSubset(of: Set([revised])), "rescheduling requires a new selection despite a stable UID")
        let all = [movie, movie, episode]
        let list = ReleaseAgenda.future(all, at: now, calendar: local)
        check(list.map(\.id) == [episode.id, movie.id], "one chronological occurrence")
        check(ReleaseAgenda.future(all, at: spring, calendar: local).isEmpty, "retire at release, including local midnight")
        check(ReleaseAgenda.future([], at: now, calendar: local).isEmpty, "empty library")
        let selected = Set([movie.id, episode.id])
        func export(_ events: [Event], _ ids: Set<String>, _ eligible: Bool = true) -> String? {
            ReleaseAgenda.export(events, selected: ids, authorised: eligible, now: now, calendar: local).map { String(decoding: $0, as: UTF8.self) }
        }
        check(export(all, []) == nil && export(all, selected, false) == nil && export([movie], selected) == nil, "no empty, revoked or removed selection")
        let bad = Event(kind: "movie", titleID: "malformed", episodeID: nil, title: "Title",
                        stamp: .day("2026-03-08\r\nATTENDEE:bad"))
        check(export([bad], [bad.id]) == nil, "a forged cached date cannot become calendar properties")
        let text = export(all, selected)!
        check(text.components(separatedBy: "BEGIN:VEVENT").count == 3 && text.hasSuffix("END:VCALENDAR\r\n"), "one event per selected release")
        check(text.contains("DTSTART;VALUE=DATE:20260308\r\n") && text.contains("DTSTART:20260308T044500Z\r\n"), "civil and UTC exports")
        check(text.contains("SUMMARY:Cinema\\, snow\\; 道路") && !text.contains("hidden-id") && !text.contains("secret-account"), "escaped text and no raw identifiers")
        check(!export(all, [movie.id])!.contains("Drama"), "no implicit neighbours")
        for name in ["Inject\r\nATTENDEE:bad", "watch https://private.invalid/p", "foo\\bar\nURL:fake", "secret-account"] {
            let attack = Event(kind: "movie", titleID: "secret-account", episodeID: nil, title: name, stamp: day)
            let safe = export([attack], [attack.id])!
            check(safe.contains("SUMMARY:Release\r\n") && !safe.contains("ATTENDEE:") && !safe.contains("URL:") && !safe.contains("private.invalid") && !safe.contains("secret-account"), "unsafe field suppressed")
        }
        let long = Event(kind: "movie", titleID: "title-id", episodeID: nil, title: String(repeating: "東京🍎", count: 30), stamp: day)
        let folded = export([long], [long.id])!
        check(folded.components(separatedBy: "\r\n").allSatisfy { $0.utf8.count <= 75 } && folded.replacingOccurrences(of: "\r\n ", with: "").contains(long.title), "line folding never splits a scalar")
        print("Release agenda passed \(checks) checks")
    }
}
