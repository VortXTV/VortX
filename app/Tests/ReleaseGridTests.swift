// Run with scripts/test-release-agenda.sh. All guide and calendar inputs are synthetic.
import Foundation

enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }

@main @MainActor enum ReleaseGridTests {
    static func main() async throws {
        var checks = 0
        func check(_ result: Bool, _ label: String) {
            precondition(result, label)
            checks += 1
        }
        var local = Calendar(identifier: .gregorian)
        local.timeZone = TimeZone(identifier: "America/New_York")!
        local.firstWeekday = 2
        func date(_ raw: String) -> Date { ISO8601DateFormatter().date(from: raw)! }
        let now = date("2027-03-14T06:00:00Z")
        let week = ReleaseGrid.week(containing: now, calendar: local)
        check(week.count == 7 && week.first == date("2027-03-08T05:00:00Z") &&
              week.last == date("2027-03-14T05:00:00Z"), "locale week across spring change")
        check(ReleaseGrid.shift(now, weeks: 1, calendar: local) == date("2027-03-15T04:00:00Z"),
              "move by calendar weeks")
        local.firstWeekday = 1
        let fall = date("2027-11-07T06:15:00Z")
        check(ReleaseGrid.shift(fall, weeks: 1, calendar: local) == date("2027-11-14T05:00:00Z"), "25-hour Sunday")
        check(ReleaseGrid.shift(date("2026-12-31T12:00:00Z"), weeks: 1, calendar: local) ==
              date("2027-01-03T05:00:00Z"), "year crossing")
        let day = ReleaseAgenda.Stamp.day("2027-03-14")
        let window = ReleaseGrid.window(now: now, calendar: local)
        check(window.contains(day.date(in: local)), "keep all-day releases through local day")
        check(!ReleaseGrid.window(now: date("2027-03-15T04:00:00Z"), calendar: local).contains(day.date(in: local)),
              "local midnight retires the row")
        check(window.contains(now) && !window.contains(ReleaseAgenda.horizon(from: now, calendar: local)),
              "include today's timed releases, exclude upper boundary")
        let provider = LiveGuideChannel.digest("https://one.invalid/manifest.json")
        let other = LiveGuideChannel.digest("https://two.invalid/manifest.json")
        func coverage(_ json: String, _ index: Int? = nil, _ origin: String? = provider) -> ReleaseGrid.Coverage {
            ReleaseGrid.Metadata(data: Data(json.utf8), provider: origin).coverage(episode: index)
        }
        let film = coverage(#"{"meta":{"releaseKind":"digital","releaseCountry":"gb","description":"A feature."}}"#)
        let show = coverage(#"{"meta":{"releaseRegion":"CA","videos":[{"releaseRegion":"NZ","releaseDescription":"A special"}]}}"#, 0)
        check(film.kind == .digital && film.region == "GB" && film.description == "A feature." && film.provider == provider,
              "provider and explicit movie release fields")
        check(film.cached == .init(kind: .movie) && show.cached == .init(kind: .episode),
              "a failed refresh preserves the date but retires provider authority and captions")
        check(show.kind == .episode && show.region == "NZ" && show.description == "A special",
              "episode-level coverage and description")
        check(coverage(#"{"meta":{"country":"US","language":"en","releaseInfo":"2027"}}"#).region == nil,
              "production country and language do not imply release region")
        check(coverage(#"{"meta":{"releaseRegion":"US","releaseCountry":"CA"}}"#).region == nil &&
              coverage(#"{"meta":{"releaseRegion":"ZZ"}}"#).region == nil, "ambiguous and invalid coverage")
        check(coverage(#"{"meta":{"releaseRegion":"CA","videos":[{}]}}"#, 0).region == nil,
              "series-level territory does not authorize an episode")
        check(coverage(#"{"meta":{"releaseRegion":"CA"}}"#, nil, nil).region == nil &&
              coverage(#"{"meta":{"description":"https://private.invalid/a"}}"#).description == nil,
              "unverified origins and private addresses cannot label a release")
        let contact = "From viewer&commat;example&#46;invalid"
        check(ReleaseGrid.caption(contact) == nil && ReleaseGrid.caption(contact, limit: 4) == nil &&
              ReleaseGrid.caption("From viewer@example.invalid", limit: 4) == nil,
              "reject raw and visible contacts before shortening a caption")
        check(ReleaseGrid.caption("site.uk1", limit: 7) == nil &&
              ReleaseGrid.caption("site&#46;uk1", limit: 11) == nil,
              "shortened raw and visible captions cannot introduce a domain")
        let benign = "Part &amp;amp;amp; Two"
        check(ReleaseGrid.caption(benign) == benign && ReleaseGrid.liveCaption(benign) == "Part &amp; Two",
              "keep the original caption and render only once")
        func station(_ name: String, _ type: String = "tv") -> LiveGuideChannel {
            LiveGuideChannel(id: "test", type: type, name: name, logo: nil, addonBase: "fixture")
        }
        let hidden = LiveAgendaCaption.safe("Cinema 2-1")
        check(ReleaseGrid.stationName(station("Cinema 2&#45;1")) == hidden &&
              ReleaseGrid.stationName(station("Cinema 2-1")) == hidden &&
              ReleaseGrid.stationName(station("Final wo&#110;", "event")) == hidden &&
              ReleaseGrid.liveCaption("Cinema 2&#45;1", limit: 6) == nil &&
              ReleaseGrid.liveCaption("Cinema 2&#45;1v", limit: 14) == nil,
              "visible and spoken station names and details mask scores and event outcomes")
        var numbered = station("News")
        numbered.localName = "Cinema 2&#45;1"
        numbered.localNumber = 7
        check(numbered.displayedTileName == "7 · " + hidden && numbered.tileName == "7 · Cinema 2&#45;1",
              "numbered Live details hide rendered scores without changing station identity")
        let rtl = station("قناة &amp; One")
        check(ReleaseGrid.stationName(rtl) == rtl.name.addonDisplayText &&
              ReleaseGrid.stationName(rtl).withoutDisplayIsolates == "قناة & One" && rtl.guideName == rtl.name,
              "render safe station labels with isolates and keep guide matching raw")
        check(ReleaseGrid.Filter(kind: .movie).includes(film) &&
              !ReleaseGrid.Filter(kind: .episode).includes(film), "movie facet also covers digital movies")
        check(ReleaseGrid.Metadata(data: Data(#"{"meta":{"behaviorHints":{"hasScheduledVideos":true}}}"#.utf8),
                                   provider: provider).live, "live schedules stay out of movie releases")
        check(ReleaseGrid.Metadata(data: Data(#"{"meta":{"videos":[{"isLive":true}]}}"#.utf8), provider: nil).live,
              "a redirected movie cannot hide a nested live programme")
        check(ReleaseGrid.Metadata(data: Data(#"{"meta":{"trailerStreams":[{"behavior_hints":{"live":true}}]}}"#.utf8),
                                   provider: provider).live, "nested trailer hint")
        typealias Episode = ReleaseGrid.Episode
        let normal = Episode(id: "tt1234567:1:1", season: 1, episode: 1, parentAllowed: true)
        let alias = Episode(id: "other", season: 1, episode: 1, parentAllowed: true)
        let wrong = Episode(id: normal.id, season: 1, episode: 2, parentAllowed: true)
        let conflict = Episode(id: normal.id, season: 1, episode: 1, parentAllowed: false)
        func admitted(_ episodes: [Episode]) -> Set<Int> {
            ReleaseGrid.verified(episodes, series: "tt1234567")
        }
        check(admitted([normal]) == [0] && admitted([alias]) == [0], "one exact local or canonical episode")
        check(admitted([wrong]).isEmpty && admitted([conflict]).isEmpty, "mismatched coordinates and parent vetoes")
        check(admitted([normal, wrong]).isEmpty && admitted([normal, alias]).isEmpty,
              "even an undated duplicate ID or coordinate blocks actions")
        check(ReleaseGrid.verified([normal], series: "tt7654321").isEmpty, "canonical child belongs to its parent")
        var filter = ReleaseGrid.Filter(kind: .digital, provider: provider, region: "GB")
        check(filter.includes(film) && !filter.includes(show), "intersection of real facets")
        filter.provider = other
        check(!filter.includes(film), "same labels from different providers stay separate")
        filter.reconcile([show])
        check(filter == ReleaseGrid.Filter(), "removed metadata cannot strand a stale selection")
        try privacy(check)
        try guide(check, now: now, calendar: local)
        await guideEnvelope(check, now: now)
        try reminders(check, now: now, calendar: local)
        print("Release grid passed \(checks) checks")
    }

    static func privacy(_ check: (Bool, String) -> Void) throws {
        func title(_ outer: String = "", _ video: String = "") throws -> CoreMetaItem {
            let raw = #"{"type":"series","name":"Series","id":"tt1234567"\#(outer),"videos":[{"id":"tt1234567:1:1","season":1,"episode":1,"released":"2029-12-01T12:00:00Z"\#(video)}]}"#
            return try JSONDecoder().decode(CoreMetaItem.self, from: Data(raw.utf8))
        }
        let future = try title(#","isReleased":false"#, #","isReleased":false"#)
        let episode = future.videos![0]
        check(future.permitsRelease && episode.permitsRelease && episode.releaseScope.allows(future.id),
              "a future forecast is independent of current availability")
        check(!future.permitsAirInventory && !episode.permitsAirInventory && !episode.labelScope.allows(future.id),
              "forecast eligibility does not grant inventory or historical labels")
        for marker in [#","private":true"#, #","behaviorHints":{"is_hidden":true}"#, #","behavior_hints":{"blocked":true}"#,
                       #","withdrawn":true"#, #","removed":true"#, #","isBlocked":"unknown""#] {
            let outer = try title(marker)
            let child = try title("", marker)
            check(!outer.permitsRelease && !child.videos![0].permitsRelease,
                  "title and video privacy vetoes apply to calendar and Detail")
            let film = #"{"meta":{"name":"Movie"\#(marker)}}"#
            check(ReleaseGrid.Metadata(data: Data(film.utf8), provider: "test").blocked,
                  "movie privacy is checked before publishing")
        }
        for response in [#"{"withdrawn":true,"meta":{"type":"movie"}}"#,
                         #"{"behaviorHints":{"blocked":true},"meta":{"type":"series"}}"#] {
            check(ReleaseGrid.Metadata(data: Data(response.utf8), provider: "test").blocked,
                  "a restriction on the response withholds its entire release")
        }
        let mismatched = try title("", #","seriesId":"tt7654321","isReleased":false"#)
        check(!mismatched.videos![0].releaseScope.allows(mismatched.id), "unreleased is no exception to parent identity")
    }

    static func guide(_ check: (Bool, String) -> Void, now: Date, calendar: Calendar) throws {
        let station = LiveGuideChannel(id: "news", type: "tv", name: "Channel", logo: nil,
                                       addonBase: "https://one.invalid/manifest.json")
        let other = LiveGuideChannel(id: "news", type: "tv", name: "Channel", logo: nil,
                                     addonBase: "https://two.invalid/manifest.json")
        let base = LiveGuideChannel.digest(station.addonBase)
        let external = LiveGuideChannel.digest(other.addonBase)
        func programmes(_ fields: String, id: String = "event") throws -> [LiveGuideProgramme] {
            let raw = #"[{"id":"\#(id)","title":"Same","released":"2027-03-14T06:00:00Z"\#(fields)},{"id":"next","title":"Next","released":"2027-03-14T07:00:00Z"}]"#
            return LiveGuidePolicy.programmes(from: try JSONDecoder().decode([LiveGuidePolicy.VideoInput].self,
                from: Data(raw.utf8)), station: station)
        }
        typealias Media = LiveReleaseReference
        let film = Media(titleID: "tt1234567", episodeID: nil)
        let episode = Media(titleID: "tt1234567", episodeID: "tt1234567:1:2")
        let local = Media(titleID: "movie-1", episodeID: nil)
        for marker in [#","private":true"#, #","behaviorHints":{"is_hidden":true}"#, #","behavior_hints":{"blocked":true}"#,
                       #","withdrawn":true"#, #","removed":true"#, #","blocked":true"#,
                       #","movie_id":"tt7654321""#, #","metaId":"tt7654321""#, #","titleId":"tt7654321""#] {
            let rejected = try programmes(#","movieId":"tt1234567""# + marker)
            check(rejected.first?.release == nil, "refused or contradictory guide metadata cannot authorise a title link")
        }
        let rows = try programmes(#","movieId":"tt1234567""#)
        check(rows.first?.release == film, "retain explicit movie identifier")
        check(try programmes("").first?.release == nil, "title alone cannot link a programme")
        check(try programmes(#","movieId":"tt1234567","seriesId":"tt1234567""#).first?.release == nil,
              "mixed identifiers stay ambiguous")
        check(try programmes(#","imdbId":"tt7654321","movieId":"tt1234567""#).first?.release == nil,
              "conflicting movie identifiers")
        check(try programmes(#","movieId":123,"imdbId":"tt1234567""#).first?.release == nil,
              "a malformed identity cannot authorise another field")
        check(try programmes(#","seriesId":"tt1234567","episodeId":"tt1234567:1:2""#).first?.release == episode,
              "series needs an exact episode")
        check(try programmes(#","seriesId":"tt1234567""#).first?.release == nil, "series alone refused")
        check(try programmes("", id: "tt1234567:1:2").first?.release == episode, "canonical episode ID")
        check(try programmes(#","episodeId":"tt7654321:1:2","seriesId":"tt1234567""#).first?.release == nil,
              "wrong series refused")
        check(film.stationPreference(provider: base) != episode.stationPreference(provider: base)
            && episode.stationPreference(provider: base) ==
                Media(titleID: "tt1234567", episodeID: "tt1234567:2:3").stationPreference(provider: base),
              "station preferences distinguish movies from series and follow the series")
        let ledger = LiveReleaseListings()
        var allowed = true
        let first = UUID(), second = UUID()
        func matches(_ item: Media, _ source: String = base, at date: Date = now,
                     time: Date = now, channel: LiveGuideChannel = station) -> [LiveReleaseListings.Match] {
            ledger.matches(item, provider: source, day: date, calendar: calendar, now: time,
                           allowed: { $0 == channel && allowed })
        }
        ledger.begin(station, id: first)
        ledger.finish(station, id: first, rows: rows, at: now, current: { true })
        check(matches(film, external).count == 1 && matches(film).first?.canWatch(at: now) == true,
              "an exact currently airing title can open its station")
        check(matches(film).first?.canWatch(at: now.addingTimeInterval(-1)) == false &&
              matches(film).first?.canWatch(at: now.addingTimeInterval(3600)) == false, "no early or late Watch")
        check(matches(episode).isEmpty && matches(film, channel: other).isEmpty, "wrong media or station rejected")
        check(matches(film, at: now.addingTimeInterval(86400)).isEmpty, "different release day rejected")
        check(matches(film, time: now.addingTimeInterval(900)).isEmpty &&
              matches(film, time: now.addingTimeInterval(-1)).isEmpty, "expired and reversed clocks fail closed")
        allowed = false
        check(matches(film).isEmpty, "revoked visibility hides cached occurrence")
        allowed = true
        ledger.begin(station, id: second)
        ledger.finish(station, id: first, rows: rows, at: now, current: { true })
        check(matches(film).isEmpty, "superseded guide requests cannot restore an occurrence")
        let privateRows = try programmes(#","movieId":"movie-1""#)
        ledger.finish(station, id: second, rows: privateRows, at: now, current: { true })
        check(matches(local).count == 1 && matches(local, external).isEmpty, "opaque IDs are provider-specific")
        for bad in [rows.map(\.displayOnly), [rows[0], rows[0], rows[1]], [rows[0]], [rows[1]]] {
            let id = UUID()
            ledger.begin(station, id: id)
            ledger.finish(station, id: id, rows: bad, at: now, current: { true })
            check(matches(film).isEmpty, "retained, ambiguous, missing-boundary and unrelated listings refused")
        }
        let last = UUID()
        ledger.begin(station, id: last)
        ledger.finish(station, id: last, rows: rows, at: now, current: { false })
        check(matches(film).isEmpty, "retired guide owner")
    }

    static func guideEnvelope(_ check: (Bool, String) -> Void, now: Date) async {
        let station = LiveGuideChannel(id: "news", type: "tv", name: "Channel", logo: nil,
                                       addonBase: "https://one.invalid/manifest.json")
        let film = LiveReleaseReference(titleID: "tt1234567", episodeID: nil)
        for (outer, meta, expected) in [
            ("", "", true),
            ("", #","private":true"#, false),
            (#""withdrawn":true,"#, "", false),
            (#""behaviorHints":{"blocked":true},"#, "", false),
            ("", #","behavior_hints":{"is_hidden":true}"#, false)
        ] {
            let ledger = LiveReleaseListings()
            let model = LiveGuideModel(current: { true }, clock: { now }, releaseListings: ledger, read: { request in
                let response = """
                {\(outer)"meta":{"id":"news","type":"tv"\(meta),"videos":[
                  {"id":"show","title":"Same","movieId":"tt1234567","released":"2027-03-14T06:00:00Z"},
                  {"id":"next","title":"Next","released":"2027-03-14T07:00:00Z"}]}}
                """
                return (Data(response.utf8), HTTPURLResponse(url: request.url!, statusCode: 200,
                                                            httpVersion: nil, headerFields: nil)!)
            })
            model.request(station)
            for _ in 0..<40 { await Task.yield() }
            guard case let .loaded(rows) = model.schedules[station] else { preconditionFailure("missing Guide rows") }
            check(rows.count == 2 && rows.first?.title == "Same", "keep the ordinary guide")
            check(ledger.contains(film) == expected, "title and response restrictions deny release links")
        }
    }

    static func reminders(_ check: (Bool, String) -> Void, now: Date, calendar: Calendar) throws {
        typealias Plan = EpisodeReminders
        let owner = ReleaseAgenda.digest(["owner"])
        let fire = now.addingTimeInterval(3600)
        let movie = Plan.Slot(owner: owner, movieID: "title", fire: fire)
        let series = Plan.Slot(owner: owner, seriesID: "title", episodeID: "episode", fire: fire)
        let saved: Set<String> = [series.series]
        var plan = Plan()
        plan.source = owner
        plan.candidates = [movie, series]
        check(movie.series != series.series && movie.movie == true && plan.admitted(saved: saved, now: now, calendar: calendar) == [series],
              "saved series or ID collisions cannot enable movie alerts")
        plan.setRelease(movie, following: true, saved: false)
        check(plan.admitted(saved: saved, now: now, calendar: calendar).count == 2, "explicit movie opt-in")
        plan.limit = 1
        check(plan.admitted(saved: saved, now: now, calendar: calendar).count == 1, "shared daily cap")
        plan.quiet = true
        check(plan.admitted(saved: saved, now: now, calendar: calendar).isEmpty, "shared quiet hours")
        plan.quiet = false
        plan.limit = 0
        plan.setRelease(series, following: false, saved: true)
        check(plan.admitted(saved: saved, now: now, calendar: calendar) == [movie], "mute only this series")
        let data = try JSONEncoder().encode(plan)
        check(Plan.restore(data, legacy: nil) == plan && !String(decoding: data, as: UTF8.self).contains("title"),
              "only opaque reminder identities persist")
        var removed = plan
        removed.trim(source: owner, saved: saved, now: now, eligibleMovies: [])
        check(removed.movies == nil && removed.admitted(saved: saved, now: now, calendar: calendar).isEmpty,
              "a removed movie loses its one-time reminder")
        removed = plan
        removed.trim(source: nil, saved: [], now: now)
        check(removed.movies == nil && removed.candidates.isEmpty, "movie grants retire with the account")
        removed = plan
        removed.enabled = false
        removed.trim(source: owner, saved: saved, now: now)
        removed.enabled = true
        check(removed.movies == nil && removed.admitted(saved: saved, now: now, calendar: calendar).isEmpty,
              "disabling alerts cannot resurrect movie choices")
        plan.setRelease(movie, following: false, saved: false)
        check(plan.admitted(saved: saved, now: now, calendar: calendar).isEmpty, "cancel movie")
        plan.enabled = false
        plan.setRelease(movie, following: true, saved: false)
        check(!plan.follows(movie.series, saved: false), "no permission escalation")
    }
}
