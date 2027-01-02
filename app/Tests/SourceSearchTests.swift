import Foundation

// Host runner for the shared source search vectors (test/fixtures/source-search-v1.json), which the Android
// and web runners also read. scripts/test-source-search.sh compiles the real StreamRanking.swift,
// SourceSearch.swift, SourceSortPolicy.swift, SourceQuickFilterPolicy.swift and SourceQuickFilterMemory.swift
// with the extracted value types and runs this against the fixture.

// Peripheral URL routing and profile policy are not this runner's scope (same shape as SourceRowFactsTests).
extension CoreStream {
    var playableURL: URL? { url.flatMap(URL.init(string:)) }
    var isYouTubeTrailer: Bool { url == nil && infoHash == nil && ytId != nil }
}
enum ProfileStore { static func activeIsKids() -> Bool { false } }
struct RankingAudioSnapshot { let audioLanguages: [String] }
enum TrackPreferences {
    @TaskLocal static var audioLanguagesOverride: [String]?
    static var current: RankingAudioSnapshot { RankingAudioSnapshot(audioLanguages: audioLanguagesOverride ?? []) }
}

private struct SearchFixture: Decodable {
    struct Row: Decodable {
        let id: String
        let addon: String
        let platforms: [String]
        let stream: CoreStream
    }
    struct Query: Decodable {
        let query: String
        let terms: [String]
        let expect: [String]
    }
    struct Sort: Decodable {
        let key: String
        let readsAs: String?
        let expect: [String]
        let platforms: [String]
    }
    let schemaVersion: Int
    let rows: [Row]
    let queries: [Query]
    let sorts: [Sort]
}

private struct Failures {
    private(set) var lines: [String] = []
    mutating func check<T: Equatable>(_ id: String, _ field: String, _ got: T, _ want: T) {
        guard got != want else { return }
        lines.append("FAIL \(id) \(field): got \(String(describing: got)) want \(String(describing: want))")
    }
}

private typealias Selection = SourceQuickFilterPolicy.Selection

/// One group per row keeps every row's id visible through the real projection.
private func index(_ rows: [SearchFixture.Row]) -> SourceQuickFilterPolicy.Index {
    SourceQuickFilterPolicy.Index(
        groups: rows.map { CoreStreamSourceGroup(id: $0.id, addon: $0.addon, streams: [$0.stream]) },
        reportedTags: StreamRanking.flavorTags, searchLabel: StreamRanking.qualityLabel)
}

private func checkQueries(_ fixture: SearchFixture, _ rows: [SearchFixture.Row], _ failures: inout Failures) {
    let index = index(rows)
    for (text, summary) in [
        (" --- ", ""),
        ("Dölby Vision 2160p Kes kes", "(dv or dovi or dolbyvision) and (4k or 2160 or 2160p) and kes…"),
        ("HDR10", "(hdr10 or hdr10plus)"), ("hdr10+", "hdr10plus…"),
        ("a b c d e", "a… and b… and c… +2"),
        (String(repeating: "a", count: 200), String(repeating: "a", count: 24) + "…"),
    ] {
        failures.check(text, "explanation", SourceSearch.Query(text).explanation, summary)
    }
    let documents = rows.map { row in
        SourceSearch.document(addon: row.addon, stream: row.stream,
                              qualityLabel: StreamRanking.qualityLabel(row.stream),
                              tags: StreamRanking.flavorTags(row.stream))
    }
    let ids = Set(rows.map(\.id))
    for vector in fixture.queries {
        let query = SourceSearch.Query(vector.query)
        let want = vector.expect.filter(ids.contains)
        failures.check(vector.query, "terms", query.terms, vector.terms)
        failures.check(vector.query, "isActive", query.isActive, !vector.terms.isEmpty)
        failures.check(vector.query, "text", query.text, vector.query)
        let projected = index.project(Selection(search: query), cachedHashes: [], cachedUsenetURLs: [])
        failures.check(vector.query, "projection", projected.map(\.id), want)
        let direct = zip(rows, documents).filter { !query.isActive || SourceSearch.matches(query, $0.1) }.map(\.0.id)
        failures.check(vector.query, "matches", direct, want)
    }
}

private func checkSorts(_ fixture: SearchFixture, _ rows: [SearchFixture.Row], _ failures: inout Failures) {
    let ids = Set(rows.map(\.id))
    for vector in fixture.sorts where vector.platforms.contains("apple") {
        let mode = SourceSortPolicy.Mode(key: vector.key)
        failures.check(vector.key, "mode", mode.rawValue, vector.readsAs ?? vector.key)
        let sorted = SourceSortPolicy.sorted(rows, by: mode,
            size: { (row: SearchFixture.Row) -> Double in StreamRanking.sizeForSort(row.stream) },
            seeders: { (row: SearchFixture.Row) -> Int in StreamRanking.seedersForSort(row.stream) })
        failures.check(vector.key, "order", sorted.map(\.id), vector.expect.filter(ids.contains))
    }
    failures.check("modes", "keys", SourceSortPolicy.Mode.allCases.map(\.rawValue), ["addon", "best", "size", "seeders"])
    failures.check("modes", "labels", SourceSortPolicy.Mode.allCases.map(\.label), ["Add-on", "Best", "Size", "Seeders"])
    failures.check("modes", "empty key", SourceSortPolicy.Mode(key: "").rawValue, "best")
    failures.check("modes", "case", SourceSortPolicy.Mode(key: "Size").rawValue, "best")
    failures.check("sort", "empty", SourceSortPolicy.sorted([Int](), by: .size, size: { Double($0) }, seeders: { $0 }), [])
    // The fastest provider, the largest file and the highest score are all different.
    // Preserve repeated transports and their real identities, never republish a filtered-out row.
    let a = rows[0].stream, b = rows[1].stream, denied = rows[2].stream
    let late = CoreStreamSourceGroup(id: "A", addon: "Same", streams: [a, denied, b, a])
    let fast = CoreStreamSourceGroup(id: "a", addon: "Same", streams: [b])
    let ranked = CoreStreamSourceGroup(id: "A", addon: "Same", streams: [b, a, a])
    let early = SourceQuickFilterPolicy.Index(groups: [fast], supplied: [fast],
        addonOrder: ["A", "a"], reportedTags: { _ in [] })
    let done = SourceQuickFilterPolicy.Index(groups: [fast, ranked], previous: early,
        supplied: [fast, late], addonOrder: ["A", "a"], includeReportedTags: false, reportedTags: { _ in [] })
    failures.check("addon", "configured order after late reply", done.groups.map(\.id), ["A", "a"])
    failures.check("addon", "early row retains identity", done.groups.last?.rows.first?.id, early.groups.first?.rows.first?.id)
    let first = done.groups[0]
    failures.check("addon", "provider order of admitted occurrences", first.addonRows.map(\.stream), [a, b, a])
    failures.check("addon", "ranked order is independent", first.rows.map(\.stream), [b, a, a])
    failures.check("addon", "occurrence IDs survive reordering",
                   first.addonRows.map(\.id), [first.rows[1].id, first.rows[0].id, first.rows[2].id])
    let query = Selection(search: SourceSearch.Query("same"))
    let ready = done.prepared(for: query, reportedTags: { _ in [] })
    let searched = ready?.project(query, cachedHashes: [], cachedUsenetURLs: [])
    failures.check("addon", "lazy search keeps order and identity",
                   searched?.first?.addonRows.map(\.id), first.addonRows.map(\.id))
    // Ties keep the given order in both directions, so equal rows never swap places between renders.
    let tied = [(1, 5.0), (2, 9.0), (3, 5.0), (4, 9.0), (5, 0.0)]
    failures.check("sort", "stable ties", SourceSortPolicy.sorted(tied, by: .size, size: { $0.1 }, seeders: { _ in 0 }).map(\.0),
                   [2, 4, 1, 3, 5])
    failures.check("sort", "seeders unknown last",
                   SourceSortPolicy.sorted([(1, -1), (2, 0), (3, 7), (4, -1)], by: .seeders, size: { _ in 0 },
                                           seeders: { $0.1 }).map(\.0), [3, 2, 1, 4])
}

/// Search sits in the quick filter selection: it makes the list filtered, Reset clears it, a new title
/// clears it, and a restored selection never carries it.
private func checkSelection(_ rows: [SearchFixture.Row], _ failures: inout Failures) {
    let dv = SourceSearch.Query("dv")
    let pills = Selection(confirmedCacheOnly: true, range: .dv, codec: .hevc)
    let typed = pills.searching("dolby vision 4k")
    failures.check("field", "preserves pills", typed.pills, pills)
    failures.check("field", "all typed terms", typed.search.terms, ["dolbyvision", "4k"])
    failures.check("field", "clear keeps pills", typed.searching(""), pills)
    failures.check("field", "bounded value", typed.searching(String(repeating: "a", count: 500)).search.text.count,
                   SourceSearch.queryLimit)
    failures.check("selection", "search active", Selection(search: dv).isActive, true)
    failures.check("selection", "blank inactive", Selection(search: .init("  ")).isActive, false)
    failures.check("selection", "default inactive", Selection().isActive, false)
    failures.check("selection", "pills keep no search",
                   Selection(confirmedCacheOnly: true, range: .dv, codec: .hevc, search: dv).pills,
                   Selection(confirmedCacheOnly: true, range: .dv, codec: .hevc))
    let index = index(rows)
    var session = SourceQuickFilterPolicy.Session()
    session.install(index, resetSelection: true, cachedHashes: [], cachedUsenetURLs: [])
    session.select(Selection(range: .dv, search: .init("atmos")), cachedHashes: [], cachedUsenetURLs: [])
    failures.check("session", "first query defers missing documents", session.isPreparing, true)
    let searched = index.prepared(for: session.selection, reportedTags: { _ in
        preconditionFailure("an indexed chip result must not reparse reported tags")
    })!
    session.install(searched, resetSelection: false, cachedHashes: [], cachedUsenetURLs: [])
    failures.check("session", "prepared query", session.isPreparing, false)
    failures.check("session", "search and range", session.groups.map(\.id),
                   ["r01-lantern-4k-remux", "r07-home-server-dolby-vision", "r08-lantern-dovi-eac3"].filter { id in rows.contains { $0.id == id } })
    session.install(index, resetSelection: false, cachedHashes: [], cachedUsenetURLs: [])
    failures.check("session", "same title keeps search", session.selection.search, .init("atmos"))
    session.install(index, resetSelection: true, restoring: Selection(codec: .hevc, search: .init("kestrel")),
                    cachedHashes: [], cachedUsenetURLs: [])
    failures.check("session", "new title restores pills only", session.selection, Selection(codec: .hevc))
    session.install(index, resetSelection: true, cachedHashes: [], cachedUsenetURLs: [])
    failures.check("session", "new title without memory", session.selection, Selection())
    failures.check("session", "unfiltered", session.groups.count, rows.count)
}

/// Remember filters keeps the last pills per profile on this device, only while the setting is on. Each profile's
/// chips are their own saved value, so the account boundary forgets them by prefix (`DevicePlaybackMemory`)
/// and an entry this build cannot read costs only that profile's chips.
private func checkMemory(_ failures: inout Failures) {
    let suite = "vortx.source-search-tests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else {
        failures.check("memory", "suite", false, true); return
    }
    defer { defaults.removePersistentDomain(forName: suite) }
    let saved: () -> [String: String] = {
        var found: [String: String] = [:]
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(SourceQuickFilterMemory.keyPrefix) {
            found[key] = value as? String ?? "<not text>"
        }
        return found
    }
    let alice = UUID(), bob = UUID(), carol = UUID()
    let pills = Selection(confirmedCacheOnly: true, range: .hdr10Plus, codec: .av1, search: .init("kestrel"))
    failures.check("memory", "keys", [SourceQuickFilterMemory.enabledKey, SourceQuickFilterMemory.keyPrefix],
                   ["vortx.streams.rememberQuickFilters", "vortx.streams.savedQuickFilters."])
    failures.check("memory", "per profile key", SourceQuickFilterMemory.storageKey(alice),
                   "vortx.streams.savedQuickFilters." + alice.uuidString)
    failures.check("memory", "no profile key", SourceQuickFilterMemory.storageKey(nil), "vortx.streams.savedQuickFilters.default")
    failures.check("memory", "on by default", SourceQuickFilterMemory.isEnabled(defaults: defaults), true)
    SourceQuickFilterMemory.remember(pills, profile: alice, defaults: defaults)
    failures.check("memory", "fresh profile remembers only chips", SourceQuickFilterMemory.restored(profile: alice, defaults: defaults), pills.pills)
    SourceQuickFilterMemory.forgetAll(defaults: defaults)
    defaults.set(false, forKey: SourceQuickFilterMemory.enabledKey)
    failures.check("memory", "explicit off", SourceQuickFilterMemory.isEnabled(defaults: defaults), false)
    SourceQuickFilterMemory.remember(pills, profile: alice, defaults: defaults)
    failures.check("memory", "off writes nothing", saved().isEmpty, true)
    failures.check("memory", "off restores nothing", SourceQuickFilterMemory.restored(profile: alice, defaults: defaults), Selection())

    defaults.set(true, forKey: SourceQuickFilterMemory.enabledKey)
    SourceQuickFilterMemory.remember(pills, profile: alice, defaults: defaults)
    SourceQuickFilterMemory.remember(Selection(codec: .h264), profile: bob, defaults: defaults)
    SourceQuickFilterMemory.remember(Selection(range: .unknown), profile: nil, defaults: defaults)
    failures.check("memory", "alice", SourceQuickFilterMemory.restored(profile: alice, defaults: defaults),
                   Selection(confirmedCacheOnly: true, range: .hdr10Plus, codec: .av1))
    failures.check("memory", "bob", SourceQuickFilterMemory.restored(profile: bob, defaults: defaults), Selection(codec: .h264))
    failures.check("memory", "no profile", SourceQuickFilterMemory.restored(profile: nil, defaults: defaults), Selection(range: .unknown))
    failures.check("memory", "one saved value per profile", Set(saved().keys),
                   Set([alice, bob].map(SourceQuickFilterMemory.storageKey) + [SourceQuickFilterMemory.storageKey(nil)]))
    failures.check("memory", "search never stored", saved().values.contains { $0.contains("kestrel") }, false)

    SourceQuickFilterMemory.remember(Selection(), profile: bob, defaults: defaults)
    failures.check("memory", "reset forgets", SourceQuickFilterMemory.restored(profile: bob, defaults: defaults), Selection())
    failures.check("memory", "reset removes the saved value", saved()[SourceQuickFilterMemory.storageKey(bob)] == nil, true)
    failures.check("memory", "reset keeps others", SourceQuickFilterMemory.restored(profile: alice, defaults: defaults).range, .hdr10Plus)

    defaults.set(false, forKey: SourceQuickFilterMemory.enabledKey)
    failures.check("memory", "turned off restores nothing", SourceQuickFilterMemory.restored(profile: alice, defaults: defaults), Selection())
    defaults.set("kept", forKey: "vortx.streams.savedQuickFiltersOther")
    SourceQuickFilterMemory.forgetAll(defaults: defaults)
    failures.check("memory", "forget all", saved().isEmpty, true)
    failures.check("memory", "forget all keeps other keys", defaults.string(forKey: "vortx.streams.savedQuickFiltersOther"), "kept")

    defaults.set(true, forKey: SourceQuickFilterMemory.enabledKey)
    for broken in ["not json", "[]", #"{"cache":"yes","range":"Purple","codec":7}"#] {
        defaults.set(broken, forKey: SourceQuickFilterMemory.storageKey(alice))
        failures.check("memory", "unreadable \(broken)", SourceQuickFilterMemory.restored(profile: alice, defaults: defaults), Selection())
    }
    defaults.set(#"{"range":"Purple","codec":"HEVC"}"#, forKey: SourceQuickFilterMemory.storageKey(alice))
    failures.check("memory", "unknown value dropped", SourceQuickFilterMemory.restored(profile: alice, defaults: defaults), Selection(codec: .hevc))

    // One profile's entry in a shape this build cannot read, such as one a later build wrote, never costs another
    // profile its chips, neither now nor after the next profile's chips are saved.
    defaults.set(#"{"cache":"confirmed","range":["DV"]}"#, forKey: SourceQuickFilterMemory.storageKey(alice))
    SourceQuickFilterMemory.remember(Selection(range: .dv), profile: bob, defaults: defaults)
    SourceQuickFilterMemory.remember(Selection(codec: .av1), profile: carol, defaults: defaults)
    failures.check("memory", "malformed entry restores nothing", SourceQuickFilterMemory.restored(profile: alice, defaults: defaults), Selection())
    failures.check("memory", "valid entry beside a malformed one", SourceQuickFilterMemory.restored(profile: bob, defaults: defaults), Selection(range: .dv))
    failures.check("memory", "new entry beside a malformed one", SourceQuickFilterMemory.restored(profile: carol, defaults: defaults), Selection(codec: .av1))
    SourceQuickFilterMemory.remember(Selection(confirmedCacheOnly: true), profile: alice, defaults: defaults)
    failures.check("memory", "a new choice replaces the malformed entry",
                   SourceQuickFilterMemory.restored(profile: alice, defaults: defaults), Selection(confirmedCacheOnly: true))
}

@main enum SourceSearchTests {
    static func main() throws {
        guard CommandLine.arguments.count > 1 else { fatalError("usage: source-search <fixture.json>") }
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let fixture = try JSONDecoder().decode(SearchFixture.self, from: data)
        guard fixture.schemaVersion == 1 else { fatalError("unknown schema \(fixture.schemaVersion)") }
        let rows = fixture.rows.filter { $0.platforms.contains("apple") }
        var failures = Failures()
        checkQueries(fixture, rows, &failures)
        checkSorts(fixture, rows, &failures)
        checkSelection(rows, &failures)
        checkMemory(&failures)
        if !failures.lines.isEmpty {
            FileHandle.standardError.write(Data((failures.lines.joined(separator: "\n") + "\n").utf8))
            fatalError("\(failures.lines.count) source search mismatches")
        }
        print("Source search PASS: \(rows.count) rows, \(fixture.queries.count) queries, \(fixture.sorts.count) sorts")
    }
}
