// Local fixtures only. Run with scripts/test-live-guide.sh.
import Foundation

enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }

@MainActor private final class GuideMemory: LiveTVStorage {
    var values: [String: Data] = [:]
    var ignoreWrites = false
    func data(forKey key: String) -> Data? { values[key] }
    func setData(_ data: Data?, forKey key: String) { if !ignoreWrites { values[key] = data } }
}

@main @MainActor enum LiveGuideEditingTests {
    static var failures = 0
    static func check(_ result: Bool, _ message: String) {
        if !result { failures += 1 }
        print(result ? "PASS" : "FAIL", message)
    }

    static func main() async throws {
        let a = LiveGuideChannel(id: "same", type: "tv", name: "Coast", logo: nil, addonBase: "https://a.invalid/manifest.json")
        let b = LiveGuideChannel(id: "same", type: "tv", name: "Coast", logo: "https://b.invalid/logo",
                                 addonBase: "https://b.invalid/manifest.json")
        let c = LiveGuideChannel(id: "third", type: "tv", name: "Port", logo: nil, addonBase: b.addonBase)
        let admitted = [a.key: a, b.key: b, c.key: c]
        let base = ISO8601DateFormatter().date(from: "2027-11-07T05:30:00Z")!
        let row = LiveGuideProgramme(id: "story", title: "Early News", start: base, end: base.addingTimeInterval(3600),
                                     overview: "Report", occurrence: .init(stationKey: b.key, event: "event"),
                                     attribution: .station(b.key), repeatedCell: "exact-cell")
        var edits = LiveGuideEdits()
        edits.listings[a.key] = b.key
        edits.listings[b.key] = c.key
        edits.artwork[a.key] = b.key
        edits.sourceMinutes[LiveGuideChannel.digest(b.addonBase)] = -45
        edits.stationMinutes[a.key] = 15
        edits.stationMinutes[b.key] = 180
        let schedules: [LiveGuideChannel: LiveGuideModel.Schedule] = [b: .loaded([row, row])]
        func view(_ available: [String: LiveGuideChannel], _ excluded: Set<String> = []) -> LiveGuideProjection {
            .init(edits: edits, admitted: available, disabled: excluded)
        }
        let projection = view(admitted)
        check(projection.provider(for: a) == b && projection.logo(for: a) == b.logo &&
              projection.minutes(for: a) == -30, "mapping follows the exact source once and combines only its source and target shifts")
        guard case .loaded(let mapped) = projection.schedule(for: a, in: schedules) else { fatalError("missing mapped rows") }
        check(mapped.count == 1 && mapped[0].id == row.id && mapped[0].start == base.addingTimeInterval(-1800) &&
              mapped[0].end == row.end.addingTimeInterval(-1800) && mapped[0].attribution == .displayOnly &&
              mapped[0].occurrence == nil && row.occurrence != nil && row.start == base,
              "only exact duplicates disappear and neither the raw occurrence nor its replay time is rewritten")
        check(!mapped[0].canChooseLive(on: a, in: mapped, now: base) &&
              LiveGuidePolicy.restartOffset(for: mapped[0], from: base.addingTimeInterval(-3600), to: base, now: base) == nil,
              "a corrected listing grants neither restart nor a live action")
        check(view([a.key:a]).logo(for: a) == nil && view([a.key:a]).schedule(for: a, in: schedules) == .unavailable &&
              view(admitted, [b.key]).schedule(for: a, in: schedules) == .unavailable &&
              view(admitted, [a.key]).schedule(for: a, in: schedules) == .disabled &&
              view(admitted).schedule(for: a, in: [b: .disabled]) == .unavailable,
              "a rejected or hidden donor cannot supply art or listings and a disabled target wins")
        let sports = LiveGuideChannel(id: "sport", type: "tv", name: "Local Sports", logo: nil, addonBase: b.addonBase)
        var sportsEdits = LiveGuideEdits()
        sportsEdits.listings[a.key] = sports.key
        let result = LiveGuideProgramme(id: "event", title: "Blue won", start: base, end: row.end, overview: "Champions")
        let sporting = LiveGuideProjection(edits: sportsEdits, admitted: [a.key:a, sports.key:sports], disabled: [])
        if case .loaded(let matches) = sporting.schedule(for: a, in: [sports: .loaded([result])]) {
            check(matches.first?.isGuideEvent(on: a, category: nil) == true &&
                  matches.first?.guideTitle(on: a, category: nil) != result.title,
                  "a general channel cannot expose an outcome borrowed from a sports station")
        } else { check(false, "missing sports fixture") }
        var rail = projection
        rail.events = [b.key: .event]
        if case .loaded(let matches) = rail.schedule(for: a, in: [b: .loaded([result])]) {
            check(matches.first?.guideTitle(on: a, category: nil) != result.title,
                  "a donor classified only by its visible sports rail retains spoiler protection")
        } else { check(false, "missing sports rail fixture") }
        edits.listings = [:]
        let disagreement = LiveGuideProgramme(id: row.id, title: row.title, start: row.start, end: row.end,
                                              overview: "Different", attribution: .station(b.key))
        let unknown = LiveGuideProgramme(id: "", title: row.title, start: row.start, end: row.end, overview: nil)
        let rows = [row, row, disagreement, unknown, unknown]
        guard case .loaded(let tied) = view(admitted).schedule(for: b, in: [b: .loaded(rows)]) else { fatalError() }
        check(tied.count == 4 && tied[1].overview == "Different" && tied.allSatisfy { $0.attribution == .displayOnly },
              "shared slots and missing IDs remain ambiguous, even on a shifted direct channel")
        edits = .init()
        check(view(admitted).schedule(for: b, in: [b: .loaded([row])]) == .loaded([row]),
              "unedited provider listing retains its original actions")
        let first = """
        <programme channel="news.secret" start="20271107013000 -0400" stop="20271107013000 -0500">
        <title lang="fr">Journal</title><title lang="en-GB">News</title><title lang="en-US">Roundup</title>
        <desc lang="en">Local &amp; national</desc><icon src="https://blocked.invalid/icon"/>
        </programme>
        """
        let second = first.replacingOccurrences(of: "Roundup", with: "Other")
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <tv><channel id="news.secret"><display-name>Local</display-name></channel>\(first)\(first)\(second)</tv>
        """
        let document = try LiveXMLGuide.parse(Data(xml.utf8))
        let scratch = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let fixture = scratch.appendingPathComponent(UUID().uuidString + ".xml")
        let alias = scratch.appendingPathComponent(UUID().uuidString + ".xml")
        try Data(xml.utf8).write(to: fixture, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: fixture) }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture)
        defer { try? FileManager.default.removeItem(at: alias) }
        check((try? LiveXMLGuide.read(fixture)) == document && (try? LiveXMLGuide.read(alias)) == nil &&
              (try? LiveXMLGuide.read(URL(string: "https://blocked.invalid/guide.xml")!)) == nil,
              "a selected local regular file is accepted while symbolic links and network locations are rejected")
        let matchXML = xml.replacingOccurrences(of: "Journal", with: "Blue won")
            .replacingOccurrences(of: "<desc", with: "<category>Sport</category><desc")
        let match = try LiveXMLGuide.parse(Data(matchXML.utf8)).channels[0].rows[0].programme(language: "fr")
        check(match.guideTitle(on: a, category: nil) != "Blue won" && match.isGuideEvent(on: a, category: nil),
              "XMLTV sport categories keep result text private even when the receiving channel is general")
        let listing = document.channels[0]
        check(document.channels.count == 1 && listing.rows.count == 2 && listing.rows[0].start == base &&
              listing.rows[0].end == base.addingTimeInterval(3600), "XMLTV keeps distinct parallel shows and honours both repeated clock hours")
        check(listing.rows[0].programme(language: "en-us").title == "Roundup" &&
              listing.rows[0].programme(language: "en-AU").title == "News" &&
              listing.rows[0].programme(language: "it").title == "Journal" &&
              listing.rows[0].programme(language: "en-GB").overview == "Local & national",
              "independent title and description choice uses exact language, base language, then publisher order")
        edits.replaceSupplement(document)
        edits.listings[a.key] = listing.id
        edits.sourceMinutes[LiveXMLGuide.source] = 60
        edits.language = "fr"
        edits.populatedOnly = true
        edits.openingGroup = "rail." + LiveGuideChannel.digest("group")
        let imported = view(admitted)
        guard case .loaded(let local) = imported.schedule(for: a, in: [:]) else { fatalError() }
        check(imported.provider(for: a) == nil && local.count == 2 && local[0].start == base.addingTimeInterval(3600) &&
              local.allSatisfy { $0.attribution == .displayOnly && $0.occurrence == nil },
              "XML listings need no provider lookup and are always informational")
        check(imported.filter([a,b,c], members: [a.key, c.key], in: schedules) == [a] &&
              imported.filter([a,b,c], members: nil, in: schedules) == [a,b],
              "opening group intersects the populated guide and a vanished group falls back to visible stations")
        var fanout = edits
        fanout.listings[b.key] = listing.id
        fanout.listings[c.key] = listing.id
        let bounded = LiveGuideProjection(edits: fanout, admitted: admitted, disabled: [])
            .discoverySchedules([a,b,c], in: [:], limit: 3)
        check(bounded.limited && bounded.schedules.count <= 2 &&
              bounded.schedules.values.reduce(0, { n, schedule in
                  if case .loaded(let rows) = schedule { return n + rows.count }
                  return n
              }) <= 3, "mapping fan-out is bounded before constructing search results")
        let discovery = LiveGuideDiscovery(channels: [a], events: [:], schedules: [a: .loaded(local)],
                                           sportsOnly: false, query: "Journal", now: base.addingTimeInterval(8000),
                                           includePast: true)
        check(LiveGuidePolicy.overlapping(local[0], in: local).map(\.id) == local.map(\.id) &&
              LiveGuidePolicy.overlapping(local[0], in: local + [row]).count == 2,
              "an overlapping cell can choose each tied programme and excludes a touching neighbour")
        check(imported.schedule(for: a, in: [a: .unavailable]) == .loaded(local) &&
              imported.schedule(for: a, in: [a: .disabled]) == .disabled,
              "a local guide can fill an unavailable listing but never bypass an explicit veto")
        check(discovery.past.count == 2 && !discovery.isEmpty && discovery.current.isEmpty, "past programme search preserves ambiguous cells")
        func rejected(_ input: String) -> Bool { (try? LiveXMLGuide.parse(Data(input.utf8))) == nil }
        check(rejected("<!DOCTYPE tv SYSTEM 'file:///nonexistent'><tv>\(first)</tv>") &&
              rejected("<!DOCTYPE tv [<!ENTITY x SYSTEM 'https://blocked.invalid/'>]><tv>\(first)</tv>") &&
              rejected(xml.replacingOccurrences(of: "UTF-8", with: "UTF-16")) &&
              rejected(xml.replacingOccurrences(of: "news.secret\"><display", with: "other\"><display")) &&
              rejected(xml.replacingOccurrences(of: "20271107", with: "20270230")) &&
              rejected(xml.replacingOccurrences(of: " -0400", with: "")) &&
              rejected(xml.replacingOccurrences(of: "-0400", with: "-2500")) &&
              rejected(xml.replacingOccurrences(of: "-0400", with: "-0500")),
              "declarations, unknown IDs, impossible dates, missing offsets and nonpositive ranges fail closed")
        check(rejected("<tv>" + String(repeating: "<level>", count: 32) + String(repeating: "</level>", count: 32) + "</tv>") &&
              rejected(xml.replacingOccurrences(of: "Roundup", with: String(repeating: "x", count: 4097))) &&
              (try? LiveXMLGuide.parse(Data(repeating: 65, count: LiveXMLGuide.byteLimit + 1))) == nil &&
              (try? LiveXMLGuide.parse(Data(xml.utf8), cancelled: { true })) == nil,
              "depth, field, byte and cancellation bounds reject the whole replacement")
        let memory = GuideMemory()
        let profile = UUID()
        let live = LiveTVPreferences(storage: memory, profileID: profile.uuidString)
        let scope = LiveTVPreferences.GuideScope(
            layout: .init(binding: live.binding, viewer: profile, owner: "owner", playlist: LiveGuideEdits.partition),
            stamp: Data(repeating: 1, count: 32).base64EncodedString())
        let other = LiveTVPreferences.GuideScope(
            layout: .init(binding: live.binding, viewer: profile, owner: "replacement", playlist: LiveGuideEdits.partition),
            stamp: Data(repeating: 2, count: 32).base64EncodedString())
        check(live.saveGuide(edits, replacing: .init(), scope: scope, current: { true }) &&
              live.guide(for: scope, current: { true }) == edits && live.guide(for: other, current: { true }) == .init(),
              "edits, import and opening group survive only in this viewer and account partition")
        let encoded = String(decoding: memory.values.values.first!, as: UTF8.self)
        check(!encoded.contains("news.secret") && !encoded.contains("https://") &&
              memory.values.keys.first?.hasPrefix(LiveTVPreferences.layoutKey + "." + profile.uuidString + ".") == true,
              "local purge covers the entire record without source URLs or raw listing identifiers")
        let previous = edits
        edits.replaceSupplement(nil)
        check(edits.listings[a.key] == nil && edits.sourceMinutes[LiveXMLGuide.source] == nil &&
              edits.openingGroup == previous.openingGroup, "removing an import clears its links and shift without losing the group")
        check(!live.saveGuide(edits, replacing: .init(), scope: scope, current: { true }) &&
              !live.saveGuide(edits, replacing: previous, scope: scope, current: { false }),
              "stale drafts, private or locked sessions cannot publish")
        var invalid = edits
        invalid.stationMinutes[a.key] = 721
        check(!live.saveGuide(invalid, replacing: previous, scope: scope, current: { true }), "oversized shifts cannot be persisted")
        memory.ignoreWrites = true
        check(!live.saveGuide(edits, replacing: previous, scope: scope, current: { true }), "a failed write never reports success")
        memory.ignoreWrites = false
        live.bind(profileID: UUID().uuidString)
        check(live.guide(for: scope, current: { true }) == nil &&
              !live.saveGuide(edits, replacing: previous, scope: scope, current: { true }), "profile change retires saved and in-flight choices")
        let repeated = LiveGuideModel(current: { true }, clock: { base }, read: { request in
            let raw = #"{"id":"game","title":"League","released":"2027-11-07T05:30:00Z","episode":"One"}"#
            let other = raw.replacingOccurrences(of: "One", with: "Two")
            let json = #"{"meta":{"id":"same","type":"tv","videos":[\#(raw),\#(raw),\#(other)]}}"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        repeated.request(a)
        for _ in 0..<100 where repeated.schedules[a] == .loading { await Task.yield() }
        let original = LiveGuideProjection(edits: .init(), admitted: admitted, disabled: [])
        if case .loaded(let raw) = repeated.schedules[a],
           case .loaded(let shown) = original.schedule(for: a, in: repeated.schedules) {
            check(raw.count == 3 && shown.count == 2 && shown.allSatisfy { $0.occurrence == nil },
                  "duplicate proof includes provider fields omitted by the guide and never resolves a disputed ID")
        } else { check(false, "missing repeated fixture") }
        let localZone = TimeZone(identifier: "America/New_York")!
        let clock = LiveGuideTimeline(now: base, hours: 2)
        let repeatedHour = base.addingTimeInterval(3600)
        check(clock.marker(at: base, timeZone: localZone)?.label != clock.marker(at: repeatedHour, timeZone: localZone)?.label,
              "the two repeated hours have distinct guide labels")
        let history = LiveGuideModel(current: { true }, clock: { base }, read: { request in
            let json = #"{"meta":{"id":"same","type":"tv","videos":[{"id":"past","title":"Overnight","released":"2027-11-06T03:00:00Z"}]}}"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        history.request(a)
        for _ in 0..<100 where history.schedules[a] == .loading { await Task.yield() }
        check(history.schedules[a] == .unavailable && history.pastListings[a]?.first?.title == "Overnight" &&
              history.pastListings[a]?.first?.attribution == .displayOnly, "past-only responses never replace the live schedule or grant playback")
        history.suppressSchedules([a.key])
        check(history.pastListings.isEmpty, "suppression retires past rows immediately")
        if failures > 0 { exit(1) }
    }
}
