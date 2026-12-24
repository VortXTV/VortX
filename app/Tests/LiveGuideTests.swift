// TV guide: schedules from channel metas, the time window and the cell layout.
// Run: scripts/test-live-guide.sh

import Foundation

enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }

@MainActor private var failures = 0
@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { print("PASS  \(name)") } else { failures += 1; print("FAIL  \(name)") }
}

@main
@MainActor
enum LiveGuideTests {
    static func main() async {
        let base = Date(timeIntervalSince1970: 1_800_000_000)   // 2027-01-15T08:00:00Z
        func iso(_ offsetMinutes: Double) -> String {
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f.string(from: base.addingTimeInterval(offsetMinutes * 60))
        }
        let videos: [LiveGuidePolicy.VideoInput] = [
            .init(id: "ev2", title: "Evening News", name: nil, released: iso(90), overview: "Headlines"),
            .init(id: "ev0", title: "Morning Show", name: nil, released: iso(0), overview: nil),
            .init(id: "ev1", title: "  ", name: nil, released: iso(60), overview: nil),
            .init(id: "bad", title: "No time", name: nil, released: "not a date", overview: nil),
            .init(id: "plain", title: "Late Film", name: nil, released: "2027-01-15T11:00:00Z", overview: nil),
        ]
        let programmes = LiveGuidePolicy.programmes(from: videos)
        check("programmes sort by start and undated entries are dropped", programmes.map(\.id) == ["ev0", "ev1", "ev2", "plain"])
        check("each programme ends where the next begins",
              programmes[0].end == base.addingTimeInterval(3600) && programmes[1].end == base.addingTimeInterval(5400))
        check("the last programme runs an hour", programmes[3].end == programmes[3].start.addingTimeInterval(3600))
        check("a blank title reads as Programme", programmes[1].title == "Programme")
        check("timestamps without fractions parse", programmes[3].start == base.addingTimeInterval(3 * 3600))
        check("on-air is start-inclusive, end-exclusive",
              programmes[0].isOn(at: base) && !programmes[0].isOn(at: base.addingTimeInterval(3600)))

        let tiedCount = 2048
        var tiedInputs: [LiveGuidePolicy.VideoInput] = []
        for i in 0..<tiedCount {
            tiedInputs.append(.init(id: "end\(i)", title: "End", name: nil,
                                    released: "2027-01-15T08:45:00Z", overview: nil))
            let raw = i.isMultiple(of: 2) ? "2027-01-15T08:00:00Z" : "2027-01-15T13:30:00+05:30"
            tiedInputs.append(.init(id: "start\(i)", title: "Start", name: nil, released: raw, overview: nil))
        }
        let tied = LiveGuidePolicy.programmes(from: tiedInputs)
        let boundary = base.addingTimeInterval(45 * 60)
        let closing = boundary.addingTimeInterval(LiveGuidePolicy.defaultLength)
        check("large tied listings share the next distinct start in stable provider order",
              tied.count == 2 * tiedCount && tied.enumerated().allSatisfy { index, row in
                  if index < tiedCount { return row.id == "start\(index)" && row.start == base && row.end == boundary }
                  return row.id == "end\(index - tiedCount)" && row.start == boundary && row.end == closing
              })
        check("a tied start or estimated last slot cannot grant restart",
              LiveGuidePolicy.restartProgramme(in: tied, channelID: "station", at: base) == nil &&
              LiveGuidePolicy.restartProgramme(in: tied, channelID: "station", at: boundary) == nil)
        check("a guide without dated slots is empty", LiveGuidePolicy.programmes(from: []).isEmpty &&
              LiveGuidePolicy.programmes(from: [.init(id: "bad", title: nil, name: nil, released: nil, overview: nil)]).isEmpty)

        let showing = programmes[0]
        let now = base.addingTimeInterval(600)
        let from = base.addingTimeInterval(-60)
        let edge = now.addingTimeInterval(-9)
        func restart(_ rows: [LiveGuideProgramme], at time: Date = now) -> LiveGuideProgramme? {
            LiveGuidePolicy.restartProgramme(in: rows, channelID: "ch", at: time)
        }
        let offsetSlots = LiveGuidePolicy.programmes(from: [
            .init(id: "east", title: "News", name: nil, released: "2027-01-15T13:30:00+05:30", overview: nil),
            .init(id: "next", title: "Sport", name: nil, released: "2027-01-15T09:00:00Z", overview: nil),
        ])
        check("an offset change keeps the provider clock", restart(offsetSlots)?.start == base)
        check("a fractional timestamp cannot round into a restart boundary",
              LiveGuidePolicy.exactProgrammeTime("2027-01-15T13:30:00.000+05:30") &&
              !LiveGuidePolicy.exactProgrammeTime("2027-01-15T13:30:00.0001Z") &&
              !LiveGuidePolicy.exactProgrammeTime("2027-01-15"))
        check("only a unique bounded event can restart", restart(programmes) == showing &&
              restart([showing]) == nil && restart(programmes + [showing]) == nil)
        check("the programme changes at the exact boundary", restart(programmes, at: showing.end) == programmes[1])
        func target(_ first: Date, _ last: Date, _ time: Date = now) -> Double? {
            LiveGuidePolicy.restartOffset(for: showing, from: first, to: last, now: time)
        }
        check("seek the programme, not the start of the buffer", target(from, edge) == 60 && target(base, edge) == 0)
        check("no restart beyond the time window or with an old clock",
              target(base.addingTimeInterval(1), edge) == nil && target(from, now.addingTimeInterval(1)) == nil &&
              target(from, now.addingTimeInterval(-31)) == nil && target(from, base) == nil &&
              target(from, showing.end, showing.end) == nil && target(from, now.addingTimeInterval(-30)) == 60)
        func dvr(start: Double = 50, position: Double = 700, end: Double = 701, delay: Double = 9)
        -> LiveGuidePolicy.SeekWindow? {
            LiveGuidePolicy.SeekWindow(start: start, position: position, end: end, date: now.addingTimeInterval(-10),
                                       recommendedDelay: delay, now: now)
        }
        check("map the programme clock from the current media time, including a nonzero window start",
              dvr()?.first == from && dvr()?.edge == edge && dvr()?.live == now.addingTimeInterval(-18))
        check("a default live latency stays inside the window", dvr(delay: .nan)?.live == now.addingTimeInterval(-12))
        check("unusable, rolling or impossible media times do not authorise a seek",
              dvr(position: 702) == nil && dvr(end: .infinity) == nil && dvr(start: .nan) == nil &&
              dvr(end: 711) == nil && dvr(start: 700, end: 700) == nil)
        let preview = LiveGuidePolicy.nowAndNext(programmes, at: base.addingTimeInterval(3600))
        check("the preview follows the programme boundary even when viewing another time",
              preview.current == programmes[1] && preview.next == programmes[2])
        let early = LiveGuidePolicy.nowAndNext(programmes, at: base.addingTimeInterval(-1))
        let late = LiveGuidePolicy.nowAndNext(programmes, at: programmes[3].end)
        check("the preview never fills an empty slot with a programme already over",
              early.current == nil && early.next == programmes[0] && late.current == nil && late.next == nil)

        let window = LiveGuidePolicy.window(now: base.addingTimeInterval(17 * 60), hours: 3)
        check("the window starts at the current half hour", window.lowerBound == base && window.upperBound == base.addingTimeInterval(3 * 3600))
        let later = LiveGuidePolicy.shifted(window, halfHours: 3)
        check("paging moves by half hours", later.lowerBound == base.addingTimeInterval(5400))
        check("the ruler marks every half hour", LiveGuidePolicy.marks(window).count == 6)

        let cells = LiveGuidePolicy.cells(programmes, window: later.lowerBound...base.addingTimeInterval(12600), pointsPerMinute: 10)
        check("programmes before the window are left out, overlapping ones clipped",
              cells.map(\.id) == ["ev2", "plain"] && cells[0].x == 0 && cells[0].width == 900)
        check("a programme past the window's end is clipped to it", cells[1].x == 900 && cells[1].width == 300)
        let sliver = LiveGuidePolicy.cells(programmes, window: base.addingTimeInterval(3599)...base.addingTimeInterval(7200), pointsPerMinute: 1)
        check("slivers too narrow to show are dropped", !sliver.contains { $0.id == "ev0" })

        let laid = LiveGuidePolicy.segments([
            LiveGuideCell(programme: programmes[2], x: 100, width: 200),
            LiveGuideCell(programme: programmes[0], x: 0, width: 50),
            LiveGuideCell(programme: programmes[1], x: 250, width: 100),
        ])
        check("segments run left to right with gaps as spacers and overlaps trimmed",
              laid == [.cell(LiveGuideCell(programme: programmes[0], x: 0, width: 50)), .gap(50),
                       .cell(LiveGuideCell(programme: programmes[2], x: 100, width: 200)),
                       .cell(LiveGuideCell(programme: programmes[1], x: 300, width: 50))])

        let channel = LiveGuideChannel(id: "vortx-iptv:ab/c d", type: "tv", name: "One", logo: nil,
                                       addonBase: "https://iptv.vortx.tv/c/slug/manifest.json")
        check("channel descriptions and preview keys omit the converter link",
              !String(reflecting: channel).contains("/c/slug") && !String(describing: channel).contains("/c/slug")
              && !channel.presentationID.contains("slug"))
        let relabelled = LiveGuideChannel(id: channel.id, type: channel.type, name: "Updated", logo: nil, addonBase: channel.addonBase)
        let newLogo = LiveGuideChannel(id: channel.id, type: channel.type, name: channel.name, logo: "logo", addonBase: channel.addonBase)
        let newProvider = LiveGuideChannel(id: channel.id, type: channel.type, name: channel.name, logo: nil,
                                           addonBase: "https://iptv.vortx.tv/c/other/manifest.json")
        check("a change to the provider, label or logo retires old preview actions without moving favourites",
              channel.stationKey == relabelled.stationKey && channel.stationKey == newLogo.stationKey &&
              Set([channel.presentationID, relabelled.presentationID, newLogo.presentationID, newProvider.presentationID]).count == 4)
        check("the meta URL sits beside the manifest with the id escaped",
              LiveGuidePolicy.metaURL(for: channel)?.absoluteString == "https://iptv.vortx.tv/c/slug/meta/tv/vortx-iptv:ab%2Fc%20d.json")
        check("a non-manifest add-on address has no guide",
              LiveGuidePolicy.metaURL(for: LiveGuideChannel(id: "x", type: "tv", name: "x", logo: nil, addonBase: "https://a.example/")) == nil)
        check("a single station can offer restart without a fictional neighbour",
              LiveGuidePolicy.channelSteps(in: [channel], type: "tv", id: channel.id) == nil &&
              LiveGuidePolicy.channelSteps(in: [channel], type: "tv", id: channel.id, includingSingle: true)?.current == channel)
        let channels = LiveGuidePolicy.channels(from: [
            (base: "https://a/manifest.json", items: [(id: "1", type: "tv", name: "One", logo: nil), (id: "2", type: "tv", name: "Two", logo: nil)]),
            (base: "https://a/manifest.json", items: [(id: "1", type: "tv", name: "Same provider", logo: nil)]),
            (base: "https://b/manifest.json", items: [(id: "1", type: "tv", name: "One again", logo: nil), (id: "1", type: "channel", name: "Other type", logo: nil)]),
        ])
        check("each provider keeps its own station and its first listing wins",
              channels.map(\.name) == ["One", "Two", "One again", "Other type"] && channels[0].addonBase == "https://a/manifest.json")

        let singleProvider = LiveGuideChannel(id: "1", type: "tv", name: "One", logo: nil, addonBase: "https://a/manifest.json")
        check("a newly ambiguous legacy match retires the preview of the same station",
              singleProvider.stationKey == channels[0].stationKey && singleProvider.presentationID != channels[0].presentationID)
        let unchanged = LiveGuideChannel(id: "2", type: "tv", name: "Two", logo: nil, addonBase: "https://a/manifest.json")
        check("an unchanged listing keeps its preview", unchanged.presentationID == channels[1].presentationID)
        let third = LiveGuideChannel(id: "3", type: "channel", name: "Three", logo: nil, addonBase: "provider")
        check("a station id reused under another type is not a safe launch or destination",
              LiveGuidePolicy.channelSteps(in: channels, type: "tv", id: "1") == nil &&
              LiveGuidePolicy.channelSteps(in: channels, type: "channel", id: "1") == nil &&
              LiveGuidePolicy.channelSteps(in: channels, type: "tv", id: "2") == nil)
        let ambiguous = LiveGuidePolicy.channelSteps(in: channels + [third], type: "tv", id: "2")
        check("an ambiguous adjacent station does not skip ahead to a different station", ambiguous == nil)
        let oneSided = LiveGuidePolicy.channelSteps(in: [third, channels[1], channels[0], channels.last!],
                                                     type: "tv", id: "2")
        check("a safe neighbour remains available when the other side is ambiguous",
              oneSided?.previous == third && oneSided?.next == nil)
        let mixed = [channels[0],
                     LiveGuideChannel(id: "clip", type: "movie", name: "Clip", logo: nil, addonBase: ""),
                     LiveGuideChannel(id: "match", type: "event", name: "Match", logo: nil, addonBase: ""),
                     LiveGuideChannel(id: "", type: "tv", name: "Empty", logo: nil, addonBase: ""),
                     channels[1], third]
        let steps = LiveGuidePolicy.channelSteps(in: mixed, type: "tv", id: "2")
        check("the adjacent eligible stations keep the guide order and exact type",
              steps?.previous == channels[0] && steps?.next == third)
        check("the first and last stations never wrap",
              LiveGuidePolicy.channelSteps(in: mixed, type: "tv", id: "1")?.previous == nil &&
              LiveGuidePolicy.channelSteps(in: mixed, type: "channel", id: "3")?.next == nil)
        check("a film, event, lone station or retired station cannot change channel",
              LiveGuidePolicy.channelSteps(in: mixed, type: "movie", id: "clip") == nil &&
              LiveGuidePolicy.channelSteps(in: mixed, type: "event", id: "match") == nil &&
              LiveGuidePolicy.channelSteps(in: [channels[0]], type: "tv", id: "1") == nil &&
              LiveGuidePolicy.channelSteps(in: mixed, type: "tv", id: "gone") == nil)
        check("an invalidated or reordered line-up must not silently pick a different station",
              steps?.permits(channels[0], in: [third, channels[1], channels[0]]) == false &&
              steps?.permits(third, in: Array(mixed.dropLast())) == false &&
              steps?.permits(channels[0], in: mixed + [channels[2]]) == false &&
              steps?.permits(channels[0], in: mixed) == true)
        let replaced = LiveGuideChannel(id: "2", type: "tv", name: "Two", logo: nil, addonBase: "other")
        check("replacing the current provider invalidates an existing channel action",
              steps?.permits(channels[0], in: [channels[0], replaced, third]) == false)

        let origin = URL(string: "https://one.invalid/meta/tv/news.json")!
        let next = URL(string: "https://two.invalid/listing.json")!
        let terminal = HTTPURLResponse(url: origin, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let chain = LiveGuideRedirects(), separate = LiveGuideRedirects()
        var proposed = URLRequest(url: next)
        proposed.setValue("fixture", forHTTPHeaderField: "X-VX-Sig")
        proposed.setValue("fixture", forHTTPHeaderField: "Authorization")
        let forwarded = chain.follow(proposed)
        check("a redirected guide remains readable without forwarding the provider's signed request",
              forwarded?.url == next && forwarded?.httpMethod == "GET" &&
              forwarded?.value(forHTTPHeaderField: "X-VX-Sig") == nil &&
              forwarded?.value(forHTTPHeaderField: "Authorization") == nil)
        proposed.url = origin
        check("returning to the requested URL remains display-only for that read alone",
              chain.follow(proposed)?.url == origin && !chain.matches(terminal, original: origin) &&
              separate.matches(terminal, original: origin) && !separate.matches(terminal, original: next))
        check("a redirect cannot change the guide GET to a local file read",
              chain.follow(URLRequest(url: URL(fileURLWithPath: "/fixture"))) == nil)

        await exerciseLoader(base: base, channels: channels)
        if failures > 0 { print("\n\(failures) check(s) failed"); exit(1) }
        print("\nAll TV guide checks passed")
    }

    private static func exerciseLoader(base: Date, channels: [LiveGuideChannel]) async {
        // Every response is in memory. Give the main actor's queued loader tasks a bounded turn.
        func drain() async { for _ in 0..<20 { await Task.yield() } }
        let a = channels[0], b = channels[2]
        let partial = LiveGuideModel(current: { true }, clock: { base }, read: { request in
            let json = """
                {"meta":{"id":"\(a.id)","type":"\(a.type)","videos":[
                    {"id":"next","title":"Later","released":"2027-01-15T08:45:00Z"},
                    null, 4, {"id":"invalid","released":"not a date"}, {"released":false},
                    {"id":"first","title":"Earlier","released":"2027-01-15T08:00:00Z"}]}}
                """
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        partial.request(a)
        await drain()
        if case let .loaded(rows) = partial.schedules[a] {
            check("one malformed guide entry does not discard other listings",
                  rows.map(\.id) == ["first", "next"] && rows.first?.end == base.addingTimeInterval(45 * 60))
        } else { check("one malformed guide entry does not discard other listings", false) }

        var accepted: [String] = []
        var now = base, active = true, requests: [String] = []
        var reject = Set(["a"]), id = "1"
        var listed: Set<LiveGuideChannel>?, year = "2027"
        var wait = false, held: [CheckedContinuation<Void, Never>] = []
        func model() -> LiveGuideModel {
            LiveGuideModel(current: { active }, listed: { listed?.contains($0) ?? true }, clock: { now },
                           onLoaded: { channel, rows, _ in
                if rows.last?.occurrence?.stationKey == channel.stationKey { accepted.append(channel.stationKey) }
            }) { request in
                let url = request.url!, host = url.host!
                requests.append(host)
                if wait { await withCheckedContinuation { held.append($0) } }
                guard !reject.contains(host) else { throw URLError(.timedOut) }
                let json = """
                    {"meta":{"id":"\(id)","type":"tv","videos":[
                        {"id":"early","title":"Earlier","released":"\(year)-01-15T08:00:00Z"},
                        {"id":"current","title":"\(host)","released":"\(year)-01-15T08:10:00Z"}]}}
                    """
                return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        let guide = model()
        func titles(_ channel: LiveGuideChannel) -> [String] {
            if case let .loaded(rows) = guide.schedules[channel] { return rows.map(\.title) }
            return []
        }
        for _ in 0..<10 { guide.request(a); guide.request(b) }
        await drain()
        check("same station id on two providers loads independently, duplicate presses coalesce",
              requests.sorted() == ["a", "b"] && guide.schedules[a] == .unavailable && titles(b) == ["Earlier", "b"])
        check("only a successful attributed guide publishes event identities", accepted == [b.stationKey])
        now = base.addingTimeInterval(29)
        reject = []
        guide.request(a)
        await drain()
        check("a failed read has a short quiet period", requests.count == 2)
        now = base.addingTimeInterval(30)
        for _ in 0..<10 { guide.request(a); guide.request(b) }
        await drain()
        check("the failed provider can recover while the successful provider stays cached",
              requests.count == 3 && requests.last == "a" && titles(a) == ["Earlier", "a"])
        now = base.addingTimeInterval(900)
        reject = ["b"]
        for _ in 0..<10 { guide.request(b) }
        check("a refresh keeps the current programme on screen", titles(b).last == "b")
        await drain()
        check("a failed refresh keeps only unexpired programmes and never fans out",
              titles(b) == ["b"] && requests.filter { $0 == "b" }.count == 2)
        now = now.addingTimeInterval(30)
        reject = []
        year = "2026"
        guide.request(b)
        await drain()
        check("kept rows do not make the failed refresh count as fresh",
              requests.filter { $0 == "b" }.count == 3 && titles(b) == ["b"])
        check("retained and expired listings never move a reminder", accepted == [b.stationKey, a.stationKey])
        now = now.addingTimeInterval(30)
        year = "2027"
        guide.request(b)
        await drain()
        check("an entirely expired HTTP 200 does not replace the on-air row or delay recovery",
              requests.filter { $0 == "b" }.count == 4 && titles(b).last == "b")
        now = base.addingTimeInterval(4_200)
        id = "another-channel"
        guide.request(b)
        await drain()
        check("a different channel cannot replace expired guide data", guide.schedules[b] == .unavailable)
        now = base
        id = "1"
        guide.request(b)
        await drain()
        check("moving the clock backward cannot suppress a new lookup", titles(b).last == "b")
        let before = requests.count
        let renamed = LiveGuideChannel(id: "1", type: "tv", name: "Renamed", logo: nil, addonBase: a.addonBase)
        let unique = LiveGuideChannel(id: "1", type: "tv", name: b.name, logo: nil, addonBase: b.addonBase)
        listed = [renamed, unique]
        guide.request(a)
        guide.request(b)
        await drain()
        check("renamed listings and changed legacy ambiguity retire even fresh rows without a read",
              requests.count == before && guide.schedules[a] == nil && guide.schedules[b] == nil)
        listed = nil

        let retiring = model()
        wait = true
        requests = []
        let six = (0..<6).map { i in
            LiveGuideChannel(id: "1", type: "tv", name: "\(i)", logo: nil, addonBase: "https://host\(i)/manifest.json")
        }
        six.forEach { retiring.request($0) }
        await drain()
        check("the guide permits four concurrent reads", held.count == 4 && requests.count == 4)
        active = false
        wait = false
        held.forEach { $0.resume() }
        await drain()
        retiring.request(a)
        await drain()
        check("a retired viewer cannot publish, drain old queued URLs or start another read",
              requests.count == 4 && retiring.schedules.isEmpty)
        let next = model()
        active = true
        next.request(a)
        await drain()
        check("a new viewer has an independent retry budget", requests.count == 5 && next.schedules[a] != nil)

        held = []
        requests = []
        wait = true
        let mounted = model()
        six.forEach { mounted.request($0) }
        await drain()
        mounted.suspendReads()
        wait = false
        held.forEach { $0.resume() }
        await drain()
        check("popping the guide discards late responses and leaves queued stations untouched",
              requests.count == 4 && mounted.schedules.isEmpty)
        mounted.request(six[0])
        await drain()
        check("reopening the guide can read a previously cancelled station",
              requests.count == 5 && mounted.schedules[six[0]] != nil)

        now = base.addingTimeInterval(4_199)
        requests = []
        let ending = model()
        ending.request(a)
        await drain()
        now = base.addingTimeInterval(4_200)
        for _ in 0..<10 { ending.request(a) }
        await drain()
        check("the last programme ending reopens a recent success before the normal cache interval",
              requests.count == 2 && ending.schedules[a] == .unavailable)
        now = now.addingTimeInterval(29)
        ending.request(a)
        await drain()
        check("an empty replacement keeps the failure quiet period", requests.count == 2)
    }
}
