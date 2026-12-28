// Synthetic guide data only. Run with scripts/test-live-guide.sh.
import Foundation

enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }

@MainActor private final class AgendaStorage: LiveTVStorage {
    var values: [String: Data] = [:]
    var ignoreWrites = false
    func data(forKey key: String) -> Data? { values[key] }
    func setData(_ data: Data?, forKey key: String) { if !ignoreWrites { values[key] = data } }
}

@main @MainActor enum LiveSportsAgendaTests {
    static var failures = 0
    static func check(_ condition: Bool, _ name: String) {
        if !condition { failures += 1 }
        print(condition ? "PASS" : "FAIL", name)
    }

    static func main() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let formatter = ISO8601DateFormatter()
        func date(_ raw: String) -> Date { formatter.date(from: raw)! }
        let today = date("2027-03-14T05:10:00Z")
        let day = LiveAgendaDay(selected: nil, now: today, calendar: calendar)
        let next = LiveAgendaDay(selected: day.next, now: today, calendar: calendar)
        let previous = LiveAgendaDay(selected: day.previous, now: today, calendar: calendar)
        check(day.start == date("2027-03-14T05:00:00Z") && day.next == date("2027-03-15T04:00:00Z")
              && next.previous == day.start && previous.next == day.start, "local day includes spring clock change")
        let autumn = LiveAgendaDay(selected: nil, now: date("2027-11-07T12:00:00Z"), calendar: calendar)
        check(autumn.next.timeIntervalSince(autumn.start) == 25 * 3600, "both autumn repeated hours")
        check(LiveAgendaDay(selected: nil, now: day.next, calendar: calendar).start == day.next &&
              LiveAgendaDay(selected: day.start, now: day.next, calendar: calendar).start == day.start,
              "today rolls at local midnight while a deliberate page stays put")

        func station(_ id: String, _ type: String = "tv", _ name: String = "Local Sports") -> LiveGuideChannel {
            .init(id: id, type: type, name: name, logo: nil, addonBase: "https://\(id).invalid/manifest.json")
        }
        let a = station("a"), b = station("b"), c = station("c", "event"), d = station("d", "movie")
        let e = station("e", "tv", "Other"), f = station("f")
        let raw = #"""
            [
              {"id":"p","title":"Earlier","released":"2027-03-14T04:00:00Z"},
              {"id":"q","title":"Final score 27–19","released":"2027-03-14T04:45:00Z","homeTeam":{"name":"North"},"awayTeam":"South","league":"River Cup","overview":"North defeated South"},
              {"id":"r","title":"Football news","released":"2027-03-14T06:00:00Z","league":"Cup"},
              {"id":"s","title":"Sport","released":"2027-03-15T04:00:00Z","league":42,"teams":false}
            ]
            """#
        func decoded(_ json: String, _ channel: LiveGuideChannel) throws -> [LiveGuideProgramme] {
            LiveGuidePolicy.programmes(from: try JSONDecoder().decode([LiveGuidePolicy.VideoInput].self, from: Data(json.utf8)),
                                        station: channel)
        }
        let rows = try decoded(raw, a)
        let second = try decoded(raw.replacingOccurrences(of: "Final score 27–19", with: "Other commentary")
            .replacingOccurrences(of: "North", with: "  NORTH "), b)
        let third = try decoded(raw.replacingOccurrences(of: "River Cup", with: "Winter Cup"), c)
        let schedules: [LiveGuideChannel: LiveGuideModel.Schedule] = [
            a: .loaded(rows), b: .loaded(second), c: .loaded(third), d: .loaded(rows), e: .unavailable, f: .disabled
        ]
        func index(_ channels: [LiveGuideChannel], _ day: LiveAgendaDay, _ disabled: Set<String> = []) -> LiveAgendaIndex {
            .init(channels: channels, events: [:], schedules: schedules, disabled: disabled, day: day)
        }
        func replacement(_ title: String, _ extra: String = "") throws -> LiveAgendaEvent {
            let json = #"[{"id":"reused","title":"\#(title)","released":"2027-03-14T05:00:00Z"\#(extra)},{"id":"end","title":"News","released":"2027-03-14T06:00:00Z"}]"#
            return LiveAgendaEvent(.init(channel: a, programme: try decoded(json, a)[0]), row: 0)
        }
        check(try replacement("North 2–0 South").id != replacement("East 3–1 West").id,
              "a reused slot with a changed hidden title cannot inherit a correction")
        check(try replacement("North vs South", #","homeTeam":"East""#).teams.isEmpty,
              "conflicting partial metadata prevents title label inference")
        check(try replacement("North vs South", #","homeTeam":"North","awayTeam":"South","teams":["West","East"]"#).teams.isEmpty,
              "conflicting structured metadata stays ungrouped")
        let onlyCompetition = try decoded(#"[{"id":"session","title":"Evening session","released":"2027-03-14T18:00:00Z","competition":{"name":"River Cup"}}]"#, e)
        let calendarEvent = LiveAgendaIndex(channels: [e], events: [:], schedules: [e:.loaded(onlyCompetition)],
                                            disabled: [], day: day)
        check(calendarEvent.events.first?.league?.name == "River Cup" && calendarEvent.events.first?.teams.isEmpty == true,
              "a named competition identifies a session without inventing teams on a general station")
        let all = index([a,b,c,d,e,f], day)
        check(all.events.count == 2 && all.events.first?.broadcasts.map(\.channel) == [a,b] &&
              all.events.last?.broadcasts.map(\.channel) == [c], "same matchup and time, distinct feeds, league separation")
        let fixture = all.events[0]
        check(fixture.teams.map(\.name) == ["North","South"] && fixture.league?.name == "River Cup" &&
              !fixture.title.contains("27") && !fixture.title.contains("defeated"), "explicit labels, spoiler-safe card")
        check(index([a], previous).events.count == 2 && index([a], day).events.count == 1 &&
              index([a], next).events.first?.broadcasts.first?.programme.id == "s",
              "overlap on both days, bulletin excluded and exact midnight bounded")
        check(index([a,b,c], day, [b.key,c.key]).events.first?.broadcasts.map(\.channel) == [a] &&
              index([b,c], day, [b.key,c.key]).events.isEmpty && index([], day).events.isEmpty,
              "hidden, absent, unavailable, opted out and non-live rows cannot leak")
        let team = fixture.teams[0], league = fixture.league!
        check(all.matches(team: team.id, league: league.id, query: "souTH", followed: [], onlyFollowing: false)
            .map(\.id) == [fixture.id], "exact combined filters with local search")
        check(all.matches(team: nil, league: nil, query: "", followed: [all.events[1].league!.id], onlyFollowing: false)
            .map(\.id) == [all.events[1].id,fixture.id] &&
              all.matches(team: nil, league: nil, query: "", followed: [league.id], onlyFollowing: true)
            .map(\.id) == [fixture.id], "followed first and following-only filter")
        let shorter = try decoded(raw.replacingOccurrences(of: "06:00:00Z", with: "05:05:00Z"), a)
        let varied = LiveAgendaIndex(channels: [a,b], events: [:], schedules: [a:.loaded(shorter), b:.loaded(second)],
                                     disabled: [], day: day)
        check(varied.events[0].representative(at: today).channel == b,
              "an ended feed cannot hide a still-running competing broadcast")
        let general = ["8 Out of 10 Cats", "Law & Order S1 E2", "Lost", "Series 3 Episode 2"]
        for name in general {
            let show = LiveGuideProgramme(id: "series", title: name, start: today, end: day.next, overview: nil)
            let results = LiveGuideDiscovery(channels: [e], events: [:], schedules: [e:.loaded([show])],
                                             sportsOnly: false, query: name, now: today)
            check(results.current.count == 1 && LiveAgendaCaption.safe(name) == name, "preserve ordinary programme: " + name)
        }
        let words = ["North 2-1 South", "North 2 : 0 South", "North ２：１ South", "North 3 South 2",
                     "North ١–٠ South", "North wins on penalties", "South defeated North", "North 121/7",
                     "North 1 — 0 South", "North 2−1 South", "North 2 nil South", "North three–one South", "North 2 : one South",
                     "North prevailed over South", "North 2½ South 1½", "Team A ⚽⚽ Team B ⚽"]
        check(words.allSatisfy { LiveAgendaCaption.safe($0, event: true) != $0 } &&
              LiveAgendaCaption.safe("Formula 1") == "Formula 1" &&
              LiveAgendaCaption.safe("Sports 2 UHD 4K") == "Sports 2 UHD 4K" &&
              LiveAgendaCaption.safe("Series 3 Episode 2") == "Series 3 Episode 2", "score variants and result words do not reach labels")
        func titled(_ name: String, _ start: Date = today, _ estimated: Bool = false) -> LiveGuideProgramme {
            .init(id: name, title: name, start: start, end: start.addingTimeInterval(3600),
                  overview: "irrelevant", estimatedEnd: estimated, kind: .event)
        }
        func sample(_ aRows: [LiveGuideProgramme], _ bRows: [LiveGuideProgramme] = []) -> LiveAgendaIndex {
            .init(channels: [a,b], events: [:], schedules: [a:.loaded(aRows), b:.loaded(bRows)], disabled: [], day: day)
        }
        let disputed = sample([titled("North vs South"), titled("North vs South")], [titled("North vs South")])
        check(disputed.events.count == 3 && Set(disputed.events.map(\.id)).count == 3,
              "duplicate slots isolate every station in a disputed matchup")
        let labels = sample([titled("River Cup: North vs South")], [titled("river cup: NORTH v. SOUTH")])
        check(labels.events.count == 1 && labels.events.first?.teams.map(\.name) == ["North","South"] &&
              labels.events.first?.league?.name == "River Cup" && labels.events.first?.fromTitle == true,
              "only explicit matchup syntax contributes title labels")
        for title in ["Sports", "North - South", "North beat South", "North vs South vs East", "North 5:0 South"] {
            let ambiguous = sample([titled(title)], [titled(title)])
            check(ambiguous.events.count == 2 && ambiguous.events.allSatisfy { $0.teams.isEmpty },
                  "unclassified text is never a shared team or fixture")
        }
        check(sample([titled("North vs South")], [titled("North United vs South")]).events.count == 2 &&
              sample([titled("North vs South")], [titled("North vs South", today.addingTimeInterval(3600))]).events.count == 2,
              "substring and later rematch stay separate")
        check(sample([titled("North vs South", day.start.addingTimeInterval(-1800), true)]).events.isEmpty &&
              sample([titled("North vs South", day.start.addingTimeInterval(-3600))]).events.isEmpty,
              "unknown end never invents overnight coverage, half-open boundaries")
        check(fixture.broadcasts[0].canOpen(in: rows, now: today) &&
              !fixture.broadcasts[0].canOpen(in: rows, now: previous.start) &&
              !fixture.broadcasts[0].canOpen(in: rows + [rows[1]], now: today) &&
              !fixture.broadcasts[0].canOpen(in: rows.map(\.displayOnly), now: today) &&
              !fixture.broadcasts[0].canOpen(in: rows, now: rows[1].end),
              "source selection requires the exact live occurrence and a dated boundary")
        var clock = today, reads = 0, enabled = true
        let model = LiveGuideModel(current: { true }, clock: { clock }, enabled: { _ in enabled }, read: { request in
            reads += 1
            let body = #"{"meta":{"id":"a","type":"tv","videos":\#(raw)}}"#
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        model.request(a)
        for _ in 0..<30 { await Task.yield() }
        let anchor = fixture.broadcasts[0]
        let stale = LiveAgendaBroadcast(channel: a, programme: rows[1].displayOnly)
        check(anchor.canCorrect(using: model) && !stale.canCorrect(using: model), "only fresh station evidence can anchor corrections")
        enabled = false
        check(!anchor.canCorrect(using: model), "opt-out revokes active channel and correction choices")
        enabled = true
        clock = today.addingTimeInterval(901)
        check(!anchor.canCorrect(using: model), "expired schedule cannot authorize a source or channel edit")
        model.request(a)
        check(!anchor.canCorrect(using: model) && reads == 1, "pending refresh cannot authorize or initiate another read")
        model.suspendReads()
        let large = sample(Array(repeating: titled("North vs South"), count: 100_000))
        check(large.truncated && large.events.count <= LiveAgendaIndex.maximumEntries, "bounded dense agenda")
        var checks = 0
        let cancelledLate = LiveAgendaIndex(channels: [a], events: [:], schedules: [a:.loaded([titled("Football")])],
            disabled: [], day: day, cancelled: { checks += 1; return checks >= 3 })
        check(cancelledLate.events.isEmpty, "cancellation between indexing and grouping")
        let cancelled = LiveAgendaIndex(channels: [a], events: [:], schedules: schedules, disabled: [], day: day,
                                        cancelled: { true })
        check(cancelled.events.isEmpty, "cancelled scans publish no events")

        let viewer = UUID(), store = AgendaStorage()
        let live = LiveTVPreferences(storage: store, profileID: viewer.uuidString)
        func scope(_ owner: String) -> LiveChannelLayout.Scope {
            .init(binding: live.binding, viewer: viewer, owner: owner, playlist: LiveAgendaPreferences.partition)
        }
        let first = scope("owner-one"), other = scope("owner-two"), blank = LiveAgendaPreferences()
        var edit = blank
        edit.toggle(team.id)
        edit.toggle(league.id)
        edit.correct(fixture.id, channel: b.key)
        check(live.saveAgenda(edit, replacing: blank, scope: first, current: { true }) &&
              live.agenda(for: first, current: { true }) == edit &&
              live.agenda(for: other, current: { true }) == blank, "account and profile scoped follows and override")
        let slot = store.values.keys.first!, originalData = store.values[slot]!
        store.values[slot] = Data("{malformed}".utf8)
        check(live.agenda(for: first, current: { true }) == nil &&
              !live.saveAgenda(blank, replacing: blank, scope: first, current: { true }),
              "invalid storage is never treated as an empty writable record")
        store.values[slot] = originalData
        let stored = String(decoding: store.values.values.first!, as: UTF8.self)
        check(!["North","River Cup","invalid","owner-one","Final score"].contains(where: stored.contains) &&
              store.values.keys.first!.hasPrefix(LiveTVPreferences.layoutKey + "." + viewer.uuidString + "."),
              "purgeable device-only digests")
        check(!live.saveAgenda(blank, replacing: blank, scope: first, current: { true }) &&
              !live.saveAgenda(blank, replacing: edit, scope: first, current: { false }),
              "stale and locked edits cannot overwrite another screen")
        check(edit.channel(for: fixture.id, visible: [a.key:a,b.key:b]) == b &&
              edit.channel(for: fixture.id, visible: [a.key:a]) == nil, "hidden corrections dormant, never auto substituted")
        var clear = edit
        clear.toggle(team.id)
        clear.toggle(league.id)
        clear.correct(fixture.id, channel: nil)
        store.ignoreWrites = true
        check(!live.saveAgenda(clear, replacing: edit, scope: first, current: { true }), "failed device write is reported")
        store.ignoreWrites = false
        check(clear == blank && live.saveAgenda(clear, replacing: edit, scope: first, current: { true }) &&
              store.values.isEmpty, "unfollow and clear remove empty device record")
        var bad = blank
        bad.correct("forged", channel: "unknown")
        check(!live.saveAgenda(bad, replacing: blank, scope: first, current: { true }), "bad keys rejected")
        live.bind(profileID: UUID().uuidString)
        check(live.agenda(for: first, current: { true }) == nil &&
              !live.saveAgenda(edit, replacing: blank, scope: first, current: { true }), "retired viewer rejected")
        if failures > 0 { exit(1) }
    }
}
