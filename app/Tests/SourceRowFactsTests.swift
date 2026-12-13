import Foundation

// Host runner for the shared source row facts fixture (test/fixtures/source-row-facts-v1.json), which the
// Android and web runners also read. scripts/test-source-row-facts.sh compiles the real StreamRanking.swift
// and SourceQuickFilterPolicy.swift with the extracted value types and runs this against the fixture.

// Peripheral URL routing and profile policy are not this runner's scope (same shape as
// RankingCacheConcurrencyTests.swift).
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

private struct RowFactsFixture: Decodable {
    struct Conventions: Decodable { let viewerAudioLanguages: [String] }
    struct Detail: Decodable { let tags: String; let size: String? }
    struct Facets: Decodable { let ranges: [String]; let codecs: [String] }
    struct Filters: Decodable { let apple: Facets }
    struct Expect: Decodable {
        let qualityLabel: String
        let qualityPill: String?
        let trailingPills: [String]
        let showsCached: Bool
        let facts: [String]
        let factsLine: String
        let displaySeeders: Int?
        let languageCodes: [String]
        let flavorTags: [String]
        let sourceDetail: Detail
        let watchLabel: String
        let rankingSeeders: Int?
        let cacheReason: String?
        let filters: Filters
    }
    struct Case: Decodable {
        let id: String
        let addon: String
        let platforms: [String]
        /// The case's own viewer languages, in the viewer's order; the conventions' list when absent.
        let viewerAudioLanguages: [String]?
        let stream: CoreStream
        let expect: Expect
    }
    struct DolbyVisionText: Decodable { let text: String; let display: Bool; let routing: Bool }
    let schemaVersion: Int
    let conventions: Conventions
    let cases: [Case]
    let displayDolbyVision: [DolbyVisionText]
}

private struct Failures {
    private(set) var lines: [String] = []
    mutating func check<T: Equatable>(_ id: String, _ field: String, _ got: T, _ want: T) {
        guard got != want else { return }
        lines.append("FAIL \(id) \(field): got \(String(describing: got)) want \(String(describing: want))")
    }
}

/// The cache part of the pick reason: its first piece when that piece is an instant reason.
private func cacheReason(_ reason: String?) -> String? {
    guard let first = reason?.components(separatedBy: " · ").first, first.hasPrefix("instant from") else { return nil }
    return first
}

/// Which quick filter chips keep this row, read through the real policy's projection.
private func appleFacets(_ stream: CoreStream, addon: String) -> (ranges: [String], codecs: [String]) {
    let group = CoreStreamSourceGroup(id: "fixture", addon: addon, streams: [stream])
    let index = SourceQuickFilterPolicy.Index(groups: [group], reportedTags: StreamRanking.flavorTags)
    func kept(_ selection: SourceQuickFilterPolicy.Selection) -> Bool {
        !index.project(selection, cachedHashes: [], cachedUsenetURLs: []).isEmpty
    }
    let ranges = SourceQuickFilterPolicy.Range.allCases
        .filter { kept(SourceQuickFilterPolicy.Selection(range: $0)) }.map(\.rawValue)
    let codecs = SourceQuickFilterPolicy.Codec.allCases
        .filter { kept(SourceQuickFilterPolicy.Selection(codec: $0)) }.map(\.rawValue)
    return (ranges, codecs)
}

private func plainPreferences() -> SourcePreferences.Snapshot {
    // No preferred source type, so the pick reason holds only the cache part this runner checks.
    SourcePreferences.Snapshot(useAddonOrder: false, typeOrder: [], noFiltersActive: true,
        keywordsAreRegex: false, excludeRegex: nil, includeRegex: nil, excludeTerms: [], includeTerms: [],
        preferTerms: [], avoidBehavior: "hide", autoPickBest: false, safetyMode: "off", instantOnly: false,
        hideDeadTorrents: false, excludeAV1: false, hdrOnly: false, maxResolution: 0, minResolution: 0,
        hideUnknownResolution: false, preferredAudioOnly: false, maxFileSizeGB: 0)
}

private func checkCase(_ item: RowFactsFixture.Case, _ failures: inout Failures) {
    let s = item.stream, want = item.expect, id = item.id
    failures.check(id, "qualityLabel", StreamRanking.qualityLabel(s), want.qualityLabel)
    failures.check(id, "flavorTags", StreamRanking.flavorTags(s), want.flavorTags)
    let detail = StreamRanking.sourceDetail(s)
    failures.check(id, "sourceDetail.tags", detail.tags, want.sourceDetail.tags)
    failures.check(id, "sourceDetail.size", detail.size, want.sourceDetail.size)
    failures.check(id, "watchLabel", StreamRanking.watchLabel(s), want.watchLabel)
    failures.check(id, "rankingSeeders", StreamRanking.seederCount(StreamRanking.signature(s)), want.rankingSeeders)
    failures.check(id, "cacheReason", cacheReason(StreamRanking.pickReason(s)), want.cacheReason)
    let facts = StreamRanking.rowFacts(s)
    failures.check(id, "qualityPill", facts.quality, want.qualityPill)
    failures.check(id, "trailingPills", facts.pills, want.trailingPills)
    failures.check(id, "showsCached", facts.showsCached, want.showsCached)
    failures.check(id, "facts", facts.facts, want.facts)
    failures.check(id, "factsLine", facts.factsLine, want.factsLine)
    failures.check(id, "languageCodes", facts.languageCodes, want.languageCodes)
    // The Compact labels line reads these from the row's parse.
    failures.check(id, "rowFacts.flavorTags", facts.flavorTags, want.flavorTags)
    failures.check(id, "rowFacts.size", facts.size, want.sourceDetail.size)
    failures.check(id, "displaySeeders", StreamRanking.displaySeeders(s), want.displaySeeders)
    // The coordinator's cache proof lights CACHED on any source except the viewer's own media server.
    failures.check(id, "showsCached(debridCached)", StreamRanking.rowFacts(s, debridCached: true).showsCached,
                   s.vortxProvider == nil)
    let facets = appleFacets(s, addon: item.addon)
    failures.check(id, "filters.apple.ranges", facets.ranges, want.filters.apple.ranges)
    failures.check(id, "filters.apple.codecs", facets.codecs, want.filters.apple.codecs)
}

/// What a screen reader says for the row's new pills and facts line, in the order the row draws them: each
/// range, audio or junk pill's spoken label, then the facts line's.
private func spokenRowFacts(_ f: SourceRowFacts) -> String {
    (f.pills.map(StreamRanking.spokenPill) + [StreamRanking.spokenFacts(f)].filter { !$0.isEmpty })
        .joined(separator: ", ")
}

/// Literal checks that are not fixture data: seeder wording and the spoken row text.
private func checkLiterals(_ failures: inout Failures) {
    for (n, text) in [(0, "0 seeders"), (1, "1 seeder"), (2, "2 seeders"), (999, "999 seeders"),
                      (1_000, "1,000 seeders"), (1_402, "1,402 seeders"), (12_804, "12,804 seeders"),
                      (1_000_000, "1,000,000 seeders")] {
        failures.check("seedersText \(n)", "text", StreamRanking.seedersText(n), text)
    }
    let spoken: [(String, SourceRowFacts, String)] = [
        ("sample-09", SourceRowFacts(quality: "4K", pills: ["DV", "HDR10+", "ATMOS 5.1"],
            facts: ["WEB", "HEVC", "18.4 GB", "212 seeders", "EN ES"], showsCached: false, languageCodes: ["en", "es"], flavorTags: [], size: nil),
         "Dolby Vision, HDR10 plus, Dolby Atmos 5.1, web, HEVC, 18.4 gigabytes, 212 seeders, English, Spanish"),
        ("sample-11", SourceRowFacts(quality: "4K", pills: ["HDR10", "DTS-HD MA 7.1"],
            facts: ["BluRay", "HEVC", "31.9 GB", "87 seeders", "ES"], showsCached: false, languageCodes: ["es"], flavorTags: [], size: nil),
         "HDR10, DTS-HD Master Audio 7.1, Blu-ray, HEVC, 31.9 gigabytes, 87 seeders, Spanish"),
        ("sample-13", SourceRowFacts(quality: nil, pills: ["CAM"],
            facts: ["H.264", "1.4 GB", "320 seeders"], showsCached: false, languageCodes: [], flavorTags: [], size: nil),
         "cam, H.264, 1.4 gigabytes, 320 seeders"),
    ]
    for (id, facts, text) in spoken {
        failures.check(id, "spokenRowFacts", spokenRowFacts(facts), text)
    }
    // sizeText keeps the add-on's spacing, so a size written with no space is spoken the same way.
    for (size, text) in [("5.1GB", "5.1 gigabytes"), ("850MB", "850 megabytes"), ("18.4 GB", "18.4 gigabytes")] {
        let facts = SourceRowFacts(quality: "1080p", pills: [], facts: ["WEB", size], showsCached: false,
                                   languageCodes: [], flavorTags: [], size: size)
        failures.check("spokenFacts \(size)", "text", StreamRanking.spokenFacts(facts), "web, " + text)
    }
    for (pill, text) in [("DD+ 5.1", "Dolby Digital Plus 5.1"), ("DD 5.1", "Dolby Digital 5.1"),
                         ("TRUEHD 7.1", "Dolby TrueHD 7.1"), ("DTS-HD 5.1", "DTS-HD 5.1"), ("AAC", "AAC"),
                         ("TELESYNC", "telesync"), ("R5", "R5"), ("HDR", "HDR")] {
        failures.check("spokenPill \(pill)", "text", StreamRanking.spokenPill(pill), text)
    }
}

private func stream(_ fields: [String: String]) -> CoreStream {
    // Test input built from literals; a decode failure is a broken test, not a runtime condition.
    try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: fields))
}

/// The row parse may be reused across calls, but never across what it does not depend on: the viewer's
/// languages, the coordinator's cache proof, or two streams that share their text but not their kind.
private func checkReuse(_ failures: inout Failures) {
    let languages = stream(["infoHash": "00000000000000000000000000000000000000f1",
                            "name": "Saltwater.Meridian.2026.1080p.WEB-DL.German.English.AAC.x264"])
    for viewer in [["en"], ["de"], ["en"]] {
        TrackPreferences.$audioLanguagesOverride.withValue(viewer) {
            let want = viewer == ["de"] ? ["de", "en"] : ["en", "de"]
            failures.check("reuse viewer \(viewer)", "languageCodes", StreamRanking.rowFacts(languages).languageCodes, want)
            failures.check("reuse viewer \(viewer)", "factsLine", StreamRanking.rowFacts(languages).factsLine,
                           "WEB · H.264 · " + want.map { $0.uppercased() }.joined(separator: " "))
        }
    }
    let torrent = stream(["infoHash": "00000000000000000000000000000000000000f2",
                          "name": "Saltwater.Meridian.2026.1080p.WEB-DL.x264 Seeders: 12"])
    failures.check("reuse proof", "showsCached", StreamRanking.rowFacts(torrent).showsCached, false)
    failures.check("reuse proof", "showsCached(debridCached)",
                   StreamRanking.rowFacts(torrent, debridCached: true).showsCached, true)
    failures.check("reuse proof", "showsCached again", StreamRanking.rowFacts(torrent).showsCached, false)
    // The same text as a torrent, a direct link and the viewer's media server.
    let text = ["name": "Saltwater.Meridian.2026.1080p.WEB-DL.x264 Seeders: 12"]
    let direct = stream(text.merging(["url": "https://fixture.invalid/reuse"]) { $1 })
    let server = stream(text.merging(["url": "https://fixture.invalid/reuse", "vortxProvider": "fixture"]) { $1 })
    for (id, s, facts, cached) in [("torrent", torrent, ["WEB", "H.264", "12 seeders"], false),
                                   ("direct", direct, ["WEB", "H.264"], true),
                                   ("server", server, ["WEB", "H.264", "Direct"], false),
                                   ("torrent again", torrent, ["WEB", "H.264", "12 seeders"], false)] {
        failures.check("reuse kind \(id)", "facts", StreamRanking.rowFacts(s).facts, facts)
        failures.check("reuse kind \(id)", "showsCached", StreamRanking.rowFacts(s).showsCached, cached)
    }
}

@main enum SourceRowFactsTests {
    static func main() throws {
        guard CommandLine.arguments.count == 3 else {
            print("usage: source-row-facts <source-row-facts-v1.json> <source-preferences-v1.json>")
            exit(2)
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let fixture = try JSONDecoder().decode(RowFactsFixture.self, from: data)
        var failures = Failures()
        failures.check("fixture", "schemaVersion", fixture.schemaVersion, 1)
        let cases = fixture.cases.filter { $0.platforms.contains("apple") }
        SourcePreferences.readingOverride.withValue(plainPreferences()) {
            for item in cases {
                TrackPreferences.$audioLanguagesOverride.withValue(
                    item.viewerAudioLanguages ?? fixture.conventions.viewerAudioLanguages) {
                    checkCase(item, &failures)
                }
            }
            checkReuse(&failures)
        }
        for item in fixture.displayDolbyVision {
            failures.check("dv \"\(item.text)\"", "routing", StreamRanking.isDolbyVision(item.text), item.routing)
            failures.check("dv \"\(item.text)\"", "display", StreamRanking.isDolbyVisionDisplay(item.text), item.display)
        }
        checkLiterals(&failures)
        // The shared Hide, Require and Prefer words and audio language vectors, through the same ranker.
        let vectors = try SourcePreferenceVectors.run(URL(fileURLWithPath: CommandLine.arguments[2]))
        let lines = failures.lines + vectors.failures
        guard lines.isEmpty else {
            lines.forEach { print($0) }
            print("FAILED \(lines.count) checks over \(cases.count) cases and \(vectors.cases) preference vectors")
            exit(1)
        }
        print("PASS \(cases.count) cases, \(fixture.displayDolbyVision.count) Dolby Vision texts, \(vectors.cases) preference vectors")
    }
}
