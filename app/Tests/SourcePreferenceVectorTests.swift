import Foundation

// Runs the shared source list words and audio language vectors (test/fixtures/source-preferences-v1.json),
// which the Android and web runners also read, against the real StreamRanking filters and score.
// scripts/test-source-row-facts.sh compiles this with the row facts runner, which calls `run` and reports.

private struct PreferenceVectors: Decodable {
    struct Settings: Decodable {
        let excludeKeywords: String?
        let includeKeywords: String?
        let keywordsAreRegex: Bool?
        let preferKeywords: String?
        let preferredAudioOnly: Bool?
        let audioLanguages: [String]?
        let maxResolution: Int?
        let minResolution: Int?
        let hideUnknownResolution: Bool?
    }
    struct Entry: Decodable {
        let id: String
        let stream: CoreStream
    }
    struct Expect: Decodable {
        let kept: [String]
        let order: [String]?
    }
    struct Case: Decodable {
        let id: String
        let platforms: [String]
        let settings: Settings
        let streams: [Entry]
        let expect: Expect
    }
    let schemaVersion: Int
    let cases: [Case]
}

enum SourcePreferenceVectors {
    /// Every Apple case's mismatches, as "FAIL id field: got ... want ..." lines, and how many cases ran.
    static func run(_ fixture: URL) throws -> (cases: Int, failures: [String]) {
        let vectors = try JSONDecoder().decode(PreferenceVectors.self, from: Data(contentsOf: fixture))
        var failures: [String] = []
        if vectors.schemaVersion != 1 {
            failures.append("FAIL vectors schemaVersion: got \(vectors.schemaVersion) want 1")
        }
        let cases = vectors.cases.filter { $0.platforms.contains("apple") }
        for item in cases {
            failures += check(item)
        }
        return (cases.count, failures)
    }

    private static func check(_ item: PreferenceVectors.Case) -> [String] {
        SourcePreferences.readingOverride.withValue(snapshot(item.settings)) {
            TrackPreferences.$audioLanguagesOverride.withValue(item.settings.audioLanguages ?? []) {
                var lines: [String] = []
                let kept = item.streams.filter { StreamRanking.passesUserFilters($0.stream) }
                let keptIDs = kept.map(\.id)
                if keptIDs != item.expect.kept {
                    lines.append("FAIL \(item.id) kept: got \(keptIDs) want \(item.expect.kept)")
                }
                if let want = item.expect.order {
                    let order = ranked(kept)
                    if order != want { lines.append("FAIL \(item.id) order: got \(order) want \(want)") }
                }
                return lines
            }
        }
    }

    private struct Scored {
        let index: Int
        let id: String
        let score: Int
    }

    /// The kept ids best first; equal scores keep the given order, as the ranker's stable sort does.
    private static func ranked(_ kept: [PreferenceVectors.Entry]) -> [String] {
        var scored: [Scored] = []
        for (index, entry) in kept.enumerated() {
            scored.append(Scored(index: index, id: entry.id, score: StreamRanking.score(entry.stream)))
        }
        let sorted = scored.sorted { (a: Scored, b: Scored) -> Bool in
            a.score != b.score ? a.score > b.score : a.index < b.index
        }
        return sorted.map { (item: Scored) -> String in item.id }
    }

    /// The ranking snapshot the case's settings give, built with SourcePreferences' own word and pattern
    /// parsers. Every setting the case leaves out is off, as on a fresh profile.
    private static func snapshot(_ settings: PreferenceVectors.Settings) -> SourcePreferences.Snapshot {
        let regex = settings.keywordsAreRegex ?? false
        let exclude = settings.excludeKeywords ?? "", include = settings.includeKeywords ?? ""
        let excludeRegex = SourcePreferenceParsers.compilePattern(exclude, enabled: regex)
        let includeRegex = SourcePreferenceParsers.compilePattern(include, enabled: regex)
        let excludeTerms = SourcePreferenceParsers.terms(exclude)
        let includeTerms = SourcePreferenceParsers.terms(include)
        let preferTerms = SourcePreferenceParsers.terms(settings.preferKeywords ?? "")
        let audioOnly = settings.preferredAudioOnly ?? false
        let maxResolution = settings.maxResolution ?? 0, minResolution = settings.minResolution ?? 0
        let hideUnknownResolution = settings.hideUnknownResolution ?? false
        // The same reading as SourcePreferences.noFiltersActive with every other filter off.
        let keywordFilterActive = regex ? (excludeRegex != nil || includeRegex != nil)
            : (!excludeTerms.isEmpty || !includeTerms.isEmpty)
        let resolutionFilterActive = maxResolution != 0 || minResolution != 0 || hideUnknownResolution
        return SourcePreferences.Snapshot(useAddonOrder: false, typeOrder: SourceType.allCases,
            noFiltersActive: !keywordFilterActive && preferTerms.isEmpty && !audioOnly && !resolutionFilterActive,
            keywordsAreRegex: regex, excludeRegex: excludeRegex, includeRegex: includeRegex,
            excludeTerms: excludeTerms, includeTerms: includeTerms, preferTerms: preferTerms,
            avoidBehavior: "hide", autoPickBest: false, safetyMode: "off", instantOnly: false,
            hideDeadTorrents: false, excludeAV1: false, hdrOnly: false, maxResolution: maxResolution,
            minResolution: minResolution, hideUnknownResolution: hideUnknownResolution,
            preferredAudioOnly: audioOnly, maxFileSizeGB: 0)
    }
}
