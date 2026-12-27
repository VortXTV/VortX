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

private struct ReleaseExamples: Decodable {
    struct Row: Decodable {
        let text, quality, source: String
        let tier: Int
        let dv, hevc: Bool
    }
    struct Pair: Decodable {
        enum Filter: String, Decodable { case all, known, min1080, hdrOnly }
        let id: String
        let a, b: Row
        let filter: Filter
        let eligible, order, reverseOrder: [String]
        let best, reverseBest: String?
    }
    let schemaVersion: Int
    let cases: [Pair]
}

private func checkRelease(_ pair: ReleaseExamples.Pair, _ failures: inout Failures) {
    let prefs = plainPreferences(filter: pair.filter)
    let worker = StreamRanking.WorkerPreferences(source: prefs, audioLanguages: [], isKids: false)
    SourcePreferences.readingOverride.withValue(prefs) {
        let rows = [("a", pair.a), ("b", pair.b)].map { id, evidence in
            let row = stream(["name": evidence.text, "url": "https://media.invalid/\(id).mp4"])
            let key = "\(pair.id).\(id)"
            let facts = StreamRanking.rowFacts(row)
            let tags = StreamRanking.flavorTags(row)
            let tier = StreamRanking.resolutionTierStep(StreamRanking.resolutionRank(row))
            failures.check(key, "quality", StreamRanking.qualityLabel(row), evidence.quality)
            failures.check(key, "quality pill", facts.quality ?? "Other", evidence.quality)
            failures.check(key, "tier", tier, evidence.tier)
            failures.check(key, "class", StreamRanking.releaseFlavor(row), evidence.source)
            failures.check(key, "DV", facts.pills.contains("DV"), evidence.dv)
            failures.check(key, "HEVC", facts.facts.contains("HEVC"), evidence.hevc)
            let watch = StreamRanking.watchLabel(row).components(separatedBy: " · ")
            for (label, values) in [("flavour", tags), ("facts", facts.facts), ("watch", watch)] {
                failures.check(key, label, values.filter { ["Remux", "BluRay", "WEB"].contains($0) },
                               evidence.source.isEmpty ? [] : [evidence.source])
            }
            return row
        }
        func id(_ row: CoreStream) -> String {
            if row == rows[0] { return "a" }
            if row == rows[1] { return "b" }
            return "unexpected"
        }
        for reversed in [false, true] {
            let key = pair.id + (reversed ? ".reverse" : ".forward")
            let expected = reversed ? pair.reverseOrder : pair.order
            let winner = reversed ? pair.reverseBest : pair.best
            let streams = reversed ? Array(rows.reversed()) : rows
            let groups = [CoreStreamSourceGroup(id: "fixture", addon: "fixture", streams: streams)]
            let visible = StreamRanking.capturedPresentation(groups, preferences: worker, continuity: nil, pin: nil,
                sticky: nil, providerPenalty: nil, debridCachedHashes: [])
            let eligible = streams.filter { StreamRanking.passesUserFilters($0) }.map(id)
            failures.check(key, "eligible", eligible.sorted(), pair.eligible.sorted())
            failures.check(key, "visible order", visible.0.flatMap(\.streams).map(id), expected)
            failures.check(key, "Watch Now", visible.1.map(id), winner)
            failures.check(key, "ranked groups", StreamRanking.rankedGroups(groups).flatMap(\.streams).map(id), expected)
            failures.check(key, "best", StreamRanking.best(groups).map(id), winner)
        }
    }
}

private func plainPreferences(filter: ReleaseExamples.Pair.Filter = .all) -> SourcePreferences.Snapshot {
    // No preferred source type, so the pick reason holds only the cache part this runner checks.
    SourcePreferences.Snapshot(useAddonOrder: false, typeOrder: [], noFiltersActive: filter == .all,
        keywordsAreRegex: false, excludeRegex: nil, includeRegex: nil, excludeTerms: [], includeTerms: [],
        preferTerms: [], avoidBehavior: "hide", autoPickBest: false, safetyMode: "off", instantOnly: false,
        hideDeadTorrents: false, excludeAV1: false, hdrOnly: filter == .hdrOnly, maxResolution: 0,
        minResolution: filter == .min1080 ? 1080 : 0, hideUnknownResolution: filter == .known, preferredAudioOnly: false, maxFileSizeGB: 0)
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

private func checkResolutionMeasurements(_ failures: inout Failures) {
    let hash = String(repeating: "a", count: 40)
    func pooled(_ facts: String) -> CoreStream {
        stream(["name": "Singularity", "infoHash": hash, "description": facts + " Singularity source"])
    }
    for (facts, label, height) in [
        ("720p 2.50 GB 👤 2160", "720p", 720),
        ("4K 2.50 GB 👤 720", "4K", 4000),
        ("720 MB", "Other", 100),
        ("1.720 GB", "Other", 100),
        ("1080.00 GB", "Other", 100),
        ("480p 200 MB 👤 1080", "480p", 480),
        ("720p 200 MB 👤 12160", "720p", 720),
        ("720p 200 MB 👤 121607", "720p", 720)
    ] {
        let row = pooled(facts)
        failures.check(facts, "quality", StreamRanking.qualityLabel(row), label)
        failures.check(facts, "rank", StreamRanking.resolutionRank(row), height)
        failures.check(facts, "small-file penalty", StreamRanking.implausibleForResolution(StreamRanking.signature(row)), false)
    }
    let measured = pooled("720p 2.50 GB 👤 2160")
    failures.check("measured", "size", StreamRanking.sizeForSort(measured), 2.5)
    failures.check("measured", "seeders", StreamRanking.seedersForSort(measured), 2160)
    failures.check("measured", "swarm bonus", StreamRanking.score(measured) - StreamRanking.score(pooled("720p 2.50 GB")),
                   StreamRanking.seederTiebreakCap)
    failures.check("measured", "size bonus", StreamRanking.score(pooled("720p 80.00 GB")) - StreamRanking.score(pooled("720p")), 12)
    failures.check("measured", "continuity", StreamRanking.continuityBonus(measured, hint: "2160p"), 0)
    failures.check("measured", "prior continuity", StreamRanking.continuityBonus(pooled("720p"), hint: StreamRanking.signature(measured)), 800)
    failures.check("add-on", "bare resolution", StreamRanking.knownResolution("film.1080.bluray 720 mib"), 1080)
    failures.check("add-on", "disc label", StreamRanking.knownResolution("uhd.bluray.1080p.remux"), 1080)
    failures.check("add-on", "explicit resolution after a count", StreamRanking.knownResolution("seeders: 2160 720p"), 720)
    failures.check("add-on", "count at end", StreamRanking.knownResolution("720p 👤 1080"), 720)
    failures.check("count", "continuity", StreamRanking.continuityBonus(pooled("720p 2160 seeders"), hint: "2160p"), 0)
    failures.check("dimensions", "continuity", StreamRanking.continuityBonus(pooled("1920×1080"), hint: "1080p"), 800)
    failures.check("disc label", "AV1 penalty", StreamRanking.score(pooled("UHD 1080p AV1")), StreamRanking.score(pooled("1080p AV1")))
    failures.check("disc label", "size penalty", StreamRanking.implausibleForResolution("uhd 1080p 720 mb"), false)
    failures.check("compact", "bare ranking", StreamRanking.knownResolution("4k 2560x1440"), 1440)
    failures.check("compact", "leading width", StreamRanking.knownResolution("1440 x 1080"), 1080)
    failures.check("title", "source grade", StreamRanking.episodeFile(pooled("The Web 1080p HDTV")).grade, .hdtv)
    failures.check("title", "source bonus", StreamRanking.score(pooled("The Web 1080p HDTV")), StreamRanking.score(pooled("1080p HDTV")))
    failures.check("compound", "remux", StreamRanking.releaseFlavor(pooled("BDRemux")), "Remux")
    failures.check("boundaries", "compound", StreamRanking.releaseFlavor(pooled("notremux filmbluray")), "")
    failures.check("boundaries", "HEVC", StreamRanking.flavorTags(pooled("archivehevc")).contains("HEVC"), false)
    failures.check("plain DV", "underscores", StreamRanking.flavorTags(pooled("Film_DV_1080p")).contains("DV"), true)
    failures.check("columns", "count then size", StreamRanking.knownResolution("720p 2160 seeders 960 mb"), 720)
    failures.check("columns", "count then decimal size", StreamRanking.knownResolution("1080 2160 peers 1.5 gb"), 1080)
    failures.check("columns", "count then dimensions", StreamRanking.knownResolution("720p 2160 seeders 1280 x 720"), 720)
    let profile = stream(["name": "1080p x264 p5", "url": "https://media.invalid/profile.mp4"])
    let choice = [CoreStreamSourceGroup(id: "picker", addon: "fixture", streams: [profile])]
    failures.check("picker", "profile by itself", StreamRanking.qualityOptions(choice).first?.label, "1080p")
    failures.check("picker", "profile variant", StreamRanking.variantOptions(choice, tier: "1080p").first?.label, "Standard")
    let largeCount = String(repeating: "9", count: 80) + "21607"
    failures.check("add-on", "long count", StreamRanking.implausibleForResolution("720p 200 mb 👤 " + largeCount), false)
    failures.check("add-on", "AV1 penalty", StreamRanking.score(pooled("720p AV1 👤 2160")), StreamRanking.score(pooled("720p AV1 👤 2159")))
    failures.check("add-on", "tiny 4k file", StreamRanking.implausibleForResolution("2160p 200 mb"), true)
}

private func checkReleaseBoundaries(_ failures: inout Failures) throws {
    func direct(_ name: String, _ id: String = "row") -> CoreStream {
        stream(["name": name, "url": "https://media.invalid/\(id).mp4"])
    }
    let plain = direct("1080p")
    let broadcast = direct("The.Web.1080p.HDTV")
    failures.check("HDTV", "only the resolution matches", StreamRanking.continuityBonus(broadcast, hint: "1080p.amzn.web"), 800)
    for title in ["The Web 2024 1080p", "Web.2024.1080p", "1080p The Web", "1080p Web of Lies", "The Web 1.8 GiB", "1080p WEB 2 GB/s", "1080p GB Web"] {
        failures.check(title, "not a release class", StreamRanking.releaseFlavor(direct(title)), "")
    }
    for label in ["WEB", "1080p WEB", "Film.1080p.AMZN.WEB.x264", "1080p.web",
                  "1080p WEB 1.8 GiB", "Film.1080p.WEB 760MB", "720p WEB · 2 GB",
                  "Film.1080p.WEB.mkv", "720p.WEB.AAC-ÉCLAT\n1.9 GB",
                  "1080p WEB 4 GB English", "1080 GB WEB", "1080 2.50 GiB WEB",
                  "1080p 760MB WEB.mkv", "1080p.WEB.DDP5.1.H.264-NIMBUS.mkv",
                  "720p.WEB.AAC2.0.x264-GROUP.mkv", "1080p.WEB.H.264", "Film.1080p.WEB.mkv\n💾 1.9 GB"] {
        failures.check(label, "web release", StreamRanking.releaseFlavor(direct(label)), "WEB")
    }
    for label in ["720 × 404", "720 x 404", "720×404", "720x404"] {
        failures.check(label, "width is not a height", StreamRanking.qualityLabel(direct(label)), "Other")
    }
    let split = try JSONDecoder().decode(CoreStream.self, from: Data(
        #"{"name":"Seeders:","behaviorHints":{"filename":"2160.mkv"},"url":"https://media.invalid/s.mp4"}"#.utf8))
    failures.check("fields", "filename keeps its own height", StreamRanking.qualityLabel(split), "4K")
    failures.check("fields", "rank", StreamRanking.resolutionRank(split), 4000)
    let interlaced = try JSONDecoder().decode(CoreStream.self, from: Data(
        #"{"name":"4K","behaviorHints":{"filename":"Show.S01E02.1080i.mkv"},"url":"https://media.invalid/i.mkv"}"#.utf8))
    let episodes = [CoreStreamSourceGroup(id: "i", addon: "i", streams: [interlaced])]
    failures.check("interlaced", "file evidence", StreamRanking.episodeFile(interlaced).height, 1080)
    failures.check("interlaced", "explicit over marketing", StreamRanking.resolutionRank(interlaced), 1080)
    failures.check("interlaced", "display tier", StreamRanking.qualityLabel(interlaced), "1080p")
    failures.check("interlaced", "refuse 4K floor", StreamRanking.automaticEpisodeGroups(
        episodes, qualityFloor: 2160, keepInstantSource: false).isEmpty, true)
    failures.check("interlaced", "keep HD floor", StreamRanking.automaticEpisodeGroups(
        episodes, qualityFloor: 1080, keepInstantSource: false).first?.streams, [interlaced])
    let conflicting = try JSONDecoder().decode(CoreStream.self, from: Data(
        #"{"name":"2160p","behaviorHints":{"filename":"Folder.2160p/Show.S01E02.1080i.mkv"},"url":"https://media.invalid/c.mkv"}"#.utf8))
    let direct4K = direct("2160p", "4k")
    let alternatives = [CoreStreamSourceGroup(id: "c", addon: "c", streams: [conflicting, direct4K])]
    for floor in [2160, 4000] {
        failures.check("interlaced", "filename below actual floor", StreamRanking.automaticEpisodeGroups(
            alternatives, qualityFloor: floor, keepInstantSource: false).first?.streams, [direct4K])
    }
    failures.check("interlaced", "no minimum preserves both rows", StreamRanking.automaticEpisodeGroups(
        alternatives, qualityFloor: nil, keepInstantSource: false).first?.streams, [conflicting, direct4K])
    for (file, height) in [("uhd.1920 × 1080i", 1080), ("hd.576i", 576), ("720 x 480i", 480)] {
        failures.check(file, "width discarded", StreamRanking.resolutionRank(direct(file)), height)
        failures.check(file, "minimum episode height", StreamRanking.minimumEpisodeHeight(file), height)
    }
    failures.check("interlaced", "no inner token", StreamRanking.knownResolution("1080items"), nil)
    failures.check("interlaced", "no bare episode", StreamRanking.minimumEpisodeHeight("episode 1080"), nil)
    let namedNo = try JSONDecoder().decode(CoreStream.self, from: Data(
        #"{"name":"No","behaviorHints":{"filename":"DV.1080p.mkv"},"url":"https://media.invalid/d.mp4"}"#.utf8))
    failures.check("fields", "unrelated name does not negate filename", StreamRanking.flavorTags(namedNo).contains("DV"), true)
    failures.check("fields", "filename DV score", StreamRanking.score(namedNo) - StreamRanking.score(plain), 45)
    let counted = direct("1080p 👤️: 480")
    let auto = StreamRanking.automaticEpisodeGroups([.init(id: "a", addon: "a", streams: [counted])],
                                                   qualityFloor: 1080, keepInstantSource: false)
    failures.check("variation selector", "auto quality", StreamRanking.resolutionRank(counted), 1080)
    failures.check("variation selector", "auto admission", auto.first?.streams, [counted])
    let denied = ["DV", "HDR", "HDR10", "HDR10+", "HDR10Plus", "HDR10P", "HLG", "DVHDR", "DoViHDR", "Dolby.Vision"]
    for label in ["Atmospheric 1080p", "SomeHDRTitle 1080p"] + denied.map({ "Film.1080p.SDR.No." + $0 }) {
        let row = direct(label)
        failures.check(label, "tag", StreamRanking.flavorTags(row), StreamRanking.flavorTags(plain))
        failures.check(label, "score", StreamRanking.score(row), StreamRanking.score(plain))
        failures.check(label, "no HDR continuity", StreamRanking.continuityBonus(row, hint: "1080p hdr"), 800)
        SourcePreferences.readingOverride.withValue(plainPreferences(filter: .hdrOnly)) {
            failures.check(label, "HDR only", StreamRanking.passesUserFilters(row), false)
        }
    }
    for (negative, positive, tag, bonus) in [
        ("No.DV", "DV", "DV", 45), ("No.HDR", "HDR", "HDR", 18),
        ("No.HDR10+", "HDR10+", "HDR10+", 24), ("No.DVHDR", "DoViHDR", "DV", 45)
    ] {
        for (a, b) in [(negative, positive), (positive, negative)] {
            let row = stream(["name": "1080p " + a, "description": b, "url": "https://media.invalid/range.mp4"])
            failures.check(a, "independent " + b, StreamRanking.flavorTags(row).contains(tag), true)
            failures.check(a, "score only affirmed evidence", StreamRanking.score(row) - StreamRanking.score(plain), bonus)
            SourcePreferences.readingOverride.withValue(plainPreferences(filter: .hdrOnly)) {
                failures.check(a, "independent HDR", StreamRanking.passesUserFilters(row), true)
            }
        }
    }
    let hdrWithoutDV = direct("1080p.HDR10.No.DV")
    failures.check("No.DV", "preserve HDR10", StreamRanking.flavorTags(hdrWithoutDV).contains("HDR10"), true)
    failures.check("No.DV", "only HDR score", StreamRanking.score(hdrWithoutDV) - StreamRanking.score(plain), 18)
    failures.check("HLG", "preserve score", StreamRanking.score(direct("1080p HLG")) - StreamRanking.score(plain), 18)
    for label in ["Dolby.Atmos", "DolbyAtmos", "Atmos7.1", "TrueHD.Atmos", "Atmos"] {
        let row = direct("1080p " + label)
        failures.check(label, "audio", StreamRanking.flavorTags(row).contains("Atmos"), true)
        failures.check(label, "audio bonus", StreamRanking.score(row) - StreamRanking.score(plain), 26)
    }
    for label in ["HDR10+", "HDR10Plus", "HDR10P"] {
        failures.check(label, "range", StreamRanking.flavorTags(direct("1080p " + label)).contains("HDR10+"), true)
    }
    let waiting = direct("2160p {uncached}", "waiting")
    failures.check("uncached", "no instant claim", StreamRanking.isCachedSource(waiting), false)
    failures.check("uncached", "no cache badge", StreamRanking.rowFacts(waiting).showsCached, false)
    let conditional = direct("1080p {if(uncached,2160p,720p)}")
    failures.check("template", "ignore branch text", StreamRanking.isCachedSource(conditional), true)
    let dv = direct("Film_DV_1080p", "dv")
    let hdr = direct("Film_1080p_HDR10", "hdr")
    for (winner, other) in [(plain, waiting), (dv, hdr)] {
        for rows in [[winner, other], [other, winner]] {
            let group = CoreStreamSourceGroup(id: "a", addon: "a", streams: rows)
            failures.check(winner.name ?? "", "first", StreamRanking.rankedGroups([group]).first?.streams.first, winner)
            failures.check(winner.name ?? "", "best", StreamRanking.best([group]), winner)
        }
    }
}

private func checkServerEditions(_ failures: inout Failures) {
    let neutral = plainPreferences()
    for type in SourceType.allCases {
        failures.check("empty source order", type.rawValue, neutral.tierWeight(for: type), 0)
    }
    let server = UUID().uuidString
    let versions = (1...10).map { number -> CoreStream in
        var row = stream(["url": "vortx-media://\(server)/copy-\(number)", "vortxProvider": server,
                          "name": "Library · Version \(number) · Cinema", "description": "1080p"])
        row.mediaServerSelectionID = UUID()
        row.mediaServerPlaybackURL = URL(string: "http://127.0.0.1:18181/jellyfin/ticket-\(number)")
        return row
    }
    let ordinary = stream(["url": "https://fixture.invalid/ordinary.mp4", "name": "1080p"])
    let group = CoreStreamSourceGroup(id: "mediaserver:\(server)", addon: "Library", streams: versions)
    let addOn = CoreStreamSourceGroup(id: "regular", addon: "Regular", streams: [ordinary, ordinary])
    let choices = StreamRanking.variantOptions([group, addOn], tier: "1080p")
    failures.check("server picker", "all distinct cuts, one generic variant", choices.count, 11)
    failures.check("server picker", "quality options preserve all cuts", StreamRanking.qualityOptions([group]).count, 10)
    failures.check("server picker", "actual selected copy", choices.first { $0.stream.id == versions[2].id }?.stream.mediaServerPlaybackURL,
                   versions[2].mediaServerPlaybackURL)
    failures.check("server picker", "explicit cut on Watch", StreamRanking.watchLabel(versions[2]).contains("Version 3"), true)
    failures.check("server picker", "no routing token in labels", choices.contains { $0.label.contains("ticket-") }, false)
}

private func checkPlayerReuse(_ failures: inout Failures) {
    let rows = (0..<243).map { index in
        stream(["url": "https://fixture.invalid/route/\(index)", "name": "Group \(index / 81) row \(index) 1080p WEB HDR10"])
    }
    // An optional read can miss, even when the producer is still working.
    let memo = RankingMemo<Int, Int>(capacity: 2)
    let started = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0), settled = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        _ = memo.value(for: 1) {
            started.signal()
            _ = finish.wait(timeout: .now() + 5)
            return 7
        }
        settled.signal()
    }
    precondition(started.wait(timeout: .now() + 5) == .success)
    failures.check("pending", "no partial result", memo.existingValue(for: 1), nil)
    memo.invalidate()
    finish.signal()
    precondition(settled.wait(timeout: .now() + 5) == .success)
    failures.check("retired producer", "late result discarded", memo.existingValue(for: 1), nil)
    let groups = (0..<3).map { i in
        CoreStreamSourceGroup(id: "group-\(i)", addon: "Example \(i)", streams: Array(rows[(i * 81)..<((i + 1) * 81)]))
    }
    let ids = rows.map(\.id)
    for pass in 0..<20 {
        let selected = (pass * 53) % rows.count
        var hits = 0
        var inferredCache = false
        for row in rows {
            if let shown = StreamRanking.displayedRowFacts(row, debridCached: false) {
                hits += 1
                inferredCache = inferredCache || shown.showsCached
            }
        }
        failures.check("direct", "no unsupported cache claim", inferredCache, false)
        failures.check("three providers", "first playable", StreamRanking.firstPlayable(groups)?.id, ids.first)
        failures.check("panel pack \(pass)", "memo hits", hits, pass == 0 ? 0 : rows.count)
        failures.check("panel pack \(pass)", "unchanged pick", groups[selected / 81].streams[selected % 81].id, ids[selected])
        if pass == 0 {
            for row in rows {
                failures.check("optional read", "does not populate an unseen row",
                               StreamRanking.displayedRowFacts(row, debridCached: false), nil)
                _ = StreamRanking.rowFacts(row)
            }
        }
    }
    let cold = stream(["url": "https://fixture.invalid/new", "name": "2160p WEB-DL DV Atmos 7.1 HEVC"])
    failures.check("custom player", "cold lookup", StreamRanking.displayedRowFacts(cold, debridCached: nil), nil)
    let custom = StreamRanking.customBadgeFacts(cold)
    failures.check("custom player", "cold quality", custom.quality, "4K")
    failures.check("custom player", "no inferred cache from a URL", custom.showsCached, false)
    failures.check("custom player", "admitted audio", custom.pills.contains("ATMOS 7.1"), true)
    let coldSwarm = stream(["infoHash": String(repeating: "e", count: 40), "name": "720p WEB Seeders: 63"])
    let unseen = StreamRanking.customBadgeFacts(coldSwarm)
    failures.check("custom player", "no unsupported swarm", unseen.facts.contains("63 seeders") || unseen.isSwarm, false)
    let explicit = stream(["url": "https://fixture.invalid/media", "name": "4K ⚡"])
    _ = StreamRanking.rowFacts(explicit)
    failures.check("marker", "reported cache", StreamRanking.displayedRowFacts(explicit, debridCached: false)?.showsCached, true)
    let swarm = stream(["infoHash": String(repeating: "b", count: 40), "name": "1080p English German Seeders: 33"])
    let disabled = StreamRanking.rowFacts(swarm).admitted(showSwarm: false)
    failures.check("disabled row", "no spoken count", disabled.swarmDescription, nil)
    failures.check("disabled row", "no visible count", disabled.facts.contains("33 seeders"), false)
    let preview = StreamRanking.displayedRowFacts(swarm, debridCached: nil)
    failures.check("disabled preview", "retains quality", preview?.quality, disabled.quality)
    failures.check("disabled preview", "does not restore a count", preview?.facts, disabled.facts)
    failures.check("disabled preview", "no spoken swarm", preview?.swarmDescription, nil)
    _ = StreamRanking.rowFacts(swarm, debridCached: true)
    let independent = StreamRanking.displayedRowFacts(swarm, debridCached: nil)
    failures.check("unknown viewer", "retains quality", independent?.quality, "1080p")
    failures.check("unknown viewer", "no stale hit", independent?.showsCached, false)
    failures.check("unknown viewer", "no inferred swarm", independent?.isSwarm, false)
    failures.check("unknown viewer", "no spoken count", independent?.facts.contains("33 seeders"), false)
    for german in [false, true, false] {
        TrackPreferences.$audioLanguagesOverride.withValue(german ? ["de"] : ["en"]) {
            let reused = StreamRanking.displayedRowFacts(swarm, debridCached: german)
            failures.check("viewer", "current language first", reused?.languageCodes.first, german ? "de" : "en")
            failures.check("viewer", "current cache evidence", reused?.swarmDescription, nil)
        }
    }
    print("Checked 243 rows across three groups in 20 cold and warm presentation passes")
}

private func checkSwarmPresentation(_ failures: inout Failures) {
    let hash = String(repeating: "a", count: 40)
    let plain = ["name": "1080p WEB", "infoHash": hash]
    for (label, suffix, cached) in [
        ("one", "Seeders: 1", false), ("worded", "Seeds 17 Peers 3", false),
        ("emoji", "👤 1000", false), ("zero", "Seeds: 0", false),
        ("peers", "Seeders 28 | Leechers 91", false),
        ("inline", "👤 42 💾 7.4GB", false),
        ("mixed fields", "Seeders: 63\n👤 63", false),
        ("cut off", "Seeders:\n2025 Film", false),
        ("fraction", "Seeders: 2.3", false), ("suffix", "👤 34kb", false),
        ("exponent", "Seeders: 1e3", false), ("prefix", "Seeders: +7", false),
        ("over limit", "Seeders: 1000001", false), ("separate", "Seeders: 12,345", false),
        ("ambiguous", "👤 52 Seeders: 28", false), ("marker", "⚡ Seeders: 14", false),
        ("thin space", "Seeders: 1 402", false), ("range", "Seeders: 3 - 5", false),
        ("en dash", "Seeders: 3–7", false), ("ratio", "Seeders: 3/4", false),
        ("at least", "Seeders: 21+", false), ("percent", "👤 9%", false),
        ("usenet", "NZB 720p Seeders: 42", false), ("provider", "TorBox Seeders: 42", false),
        ("conflicting", "⚡ uncached Seeders: 3", false), ("cache words", "cached uncached 👤 21", false),
        ("confirmed", "Seeders: 44", true), ("unknown", "Peers 20", false)
    ] {
        var input = plain
        input["description"] = suffix
        let facts = StreamRanking.rowFacts(stream(input), debridCached: cached).admitted()
        failures.check("swarm " + label, "announced", facts.facts.first { $0.contains("seeder") }, nil)
    }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let proof = [hash: 1402]
    var measured = stream(["name": "1080p WEB", "infoHash": hash, "description": "TorBox Search · 👤 1402"])
    measured.waitingObservedAt = now
    measured.waitingSeeders = 1402
    let verified = StreamRanking.rowFacts(measured, checkedSwarms: proof, now: now).admitted()
    failures.check("checked", "exact visual", verified.seeders, "1,402 seeders")
    failures.check("checked", "spoken once", StreamRanking.spokenFacts(verified).components(separatedBy: "1,402 seeders").count, 2)
    failures.check("checked", "disabled", verified.admitted(showSwarm: false).seeders, nil)
    failures.check("checked", "current hit", StreamRanking.rowFacts(measured, debridCached: true,
                   checkedSwarms: proof, now: now).admitted().seeders, nil)
    failures.check("checked", "different hash", StreamRanking.rowFacts(measured, checkedSwarms:
                   [String(repeating: "b", count: 40): 1402], now: now).admitted().seeders, nil)
    failures.check("checked", "wrong count", StreamRanking.rowFacts(measured, checkedSwarms: [hash: 12], now: now).admitted().seeders, nil)
    failures.check("checked", "withdrawn", StreamRanking.rowFacts(measured, now: now).admitted().seeders, nil)
    for age: TimeInterval in [-1, 119, 120, 300] {
        let facts = StreamRanking.rowFacts(measured, checkedSwarms: proof, now: now.addingTimeInterval(age)).admitted()
        failures.check("expiry", String(age), facts.seeders, age == 119 ? "1,402 seeders" : nil)
    }
    failures.check("authored", "preserves title", StreamRanking.spokenSourceText("The Bad Seed 2018 👤 1402"), "The Bad Seed 2018")
    let plural = StreamRanking.spokenSourceText("The Bad Seeds 2018 | 1.2k seeders | 3e2 seeds | Seeds 212 Peers 9")
    failures.check("authored", "plural title", plural.contains("The Bad Seeds 2018"), true)
    for claim in ["1.2k", "3e2", "212"] {
        failures.check("authored", "count " + claim, plural.contains(claim), false)
    }
    failures.check("authored", "no repeated claim", StreamRanking.spokenSourceText("4K • Seeders: 47").contains("47"), false)
    for claim in ["14 seeds", "Seeders:\u{a0}14", "14\u{a0}seeders", "👤\u{a0}14"] {
        failures.check("authored", claim, StreamRanking.spokenSourceText(claim).contains("14"), false)
    }
    let split = stream(["infoHash": hash, "name": "Seeders:", "description": "2025 Film"])
    failures.check("cross-field", "title year cannot become seeders", StreamRanking.rowFacts(split).admitted().seeders, nil)
    for (label, field, value) in [
        ("http", "url", "https://example.invalid/video"), ("external", "externalUrl", "https://example.invalid"),
        ("video", "ytId", "clip"), ("invalid", "infoHash", "invalid"), ("media", "vortxProvider", "server"),
        ("nzb", "nzbUrl", "https://example.invalid/media.nzb")
    ] {
        var input = plain
        input["description"] = "Seeders: 52"
        input[field] = value
        var mixed = stream(input)
        mixed.waitingObservedAt = now
        mixed.waitingSeeders = 52
        let facts = StreamRanking.rowFacts(mixed, checkedSwarms: [hash: 52], now: now).admitted()
        failures.check("non-swarm " + label, "no count", facts.facts.contains("52 seeders"), false)
    }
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
        guard CommandLine.arguments.count == 4 else {
            print("usage: source-row-facts <source-row-facts-v1.json> <source-preferences-v1.json> <source-release-evidence-v1.json>")
            exit(2)
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let fixture = try JSONDecoder().decode(RowFactsFixture.self, from: data)
        var failures = Failures()
        failures.check("fixture", "schemaVersion", fixture.schemaVersion, 1)
        let cases = fixture.cases.filter { $0.platforms.contains("apple") }
        try SourcePreferences.readingOverride.withValue(plainPreferences()) {
            for item in cases {
                TrackPreferences.$audioLanguagesOverride.withValue(
                    item.viewerAudioLanguages ?? fixture.conventions.viewerAudioLanguages) {
                    checkCase(item, &failures)
                }
            }
            checkReuse(&failures)
            checkSwarmPresentation(&failures)
            checkResolutionMeasurements(&failures)
            try checkReleaseBoundaries(&failures)
            checkServerEditions(&failures)
            checkPlayerReuse(&failures)
        }
        for item in fixture.displayDolbyVision {
            failures.check("dv \"\(item.text)\"", "routing", StreamRanking.isDolbyVision(item.text), item.routing)
            failures.check("dv \"\(item.text)\"", "display", StreamRanking.isDolbyVisionDisplay(item.text), item.display)
        }
        checkLiterals(&failures)
        let releases = try JSONDecoder().decode(ReleaseExamples.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3])))
        failures.check("releases", "schema", releases.schemaVersion, 1)
        failures.check("releases", "nonempty", releases.cases.isEmpty, false)
        for pair in releases.cases { checkRelease(pair, &failures) }
        // The shared Hide, Require and Prefer words and audio language vectors, through the same ranker.
        let vectors = try SourcePreferenceVectors.run(URL(fileURLWithPath: CommandLine.arguments[2]))
        let lines = failures.lines + vectors.failures
        guard lines.isEmpty else {
            lines.forEach { print($0) }
            print("FAILED \(lines.count) checks over \(cases.count) cases and \(vectors.cases) preference vectors")
            exit(1)
        }
        print("PASS \(releases.cases.count) release pairs both ways, \(cases.count) cases, \(fixture.displayDolbyVision.count) Dolby Vision texts, \(vectors.cases) preference vectors")
    }
}
