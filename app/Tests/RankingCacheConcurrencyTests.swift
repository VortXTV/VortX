import Foundation
import os

// Peripheral URL routing and profile policy are not this test's scope. The whole actual ranker, actual
// CoreStream stored fields/NZB classification, actual SourcePreferences.Snapshot and real OS lock compile.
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

private func prefs(order: [SourceType] = SourceType.allCases, prefer: [String] = [],
                   avoid: [String] = [], behavior: String = "hide", regex: NSRegularExpression? = nil,
                   regexMode: Bool = false, addonOrder: Bool = false) -> SourcePreferences.Snapshot {
    SourcePreferences.Snapshot(useAddonOrder: addonOrder, typeOrder: order, noFiltersActive: false,
        keywordsAreRegex: regexMode, excludeRegex: regex, includeRegex: nil,
        excludeTerms: avoid, includeTerms: [], preferTerms: prefer, avoidBehavior: behavior,
        autoPickBest: false, safetyMode: "off", instantOnly: false, hideDeadTorrents: false,
        excludeAV1: false, hdrOnly: false, maxResolution: 0, minResolution: 0,
        hideUnknownResolution: false, preferredAudioOnly: false, maxFileSizeGB: 0)
}
private func stream(_ json: String) throws -> CoreStream {
    try JSONDecoder().decode(CoreStream.self, from: Data(json.utf8))
}
private func score(_ stream: CoreStream, _ prefs: SourcePreferences.Snapshot,
                   language: [String] = [], cached: Set<String> = []) -> Int {
    SourcePreferences.readingOverride.withValue(prefs) {
        TrackPreferences.$audioLanguagesOverride.withValue(language) {
            StreamRanking.score(stream, debridCachedHashes: cached)
        }
    }
}
private func require(_ condition: @autoclosure () -> Bool, _ name: String) {
    precondition(condition(), "FAIL: " + name)
    print("PASS: " + name)
}

@main enum RankingCacheConcurrencyTests {
    private static func rankedLanguageBoundaries() throws {
        // Canonically equivalent text, different literal ASCII boundaries for the language matcher.
        let first = "1080p 中文\u{E9}", second = "1080p 中文e\u{301}"
        let rows = try (0..<128).map { index in
            let description = index == 0 ? first : (index == 64 ? second : "480p \(index)")
            let fields = ["name": "2024", "description": description, "url": "https://fixture.invalid/\(index)"]
            return try JSONDecoder().decode(CoreStream.self, from: JSONEncoder().encode(fields))
        }
        let policy = prefs()
        let worker = StreamRanking.WorkerPreferences(source: policy, audioLanguages: ["en"], isKids: false)
        let group = CoreStreamSourceGroup(id: "labels", addon: "Test", streams: rows)
        var batch: [Int] = []
        let result = StreamRanking.capturedPresentation([group], preferences: worker, continuity: nil,
            pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: [], orderRows: { scores, counts in
                precondition(counts == [rows.count])
                batch = scores
                return nil
            })
        require(batch.count == rows.count && batch[0] < batch[64] &&
                batch == rows.map { score($0, policy, language: ["en"]) },
                "a large score batch keeps original order, distinct language boundaries and captured preferences")
        require(result.0.first?.streams.first?.url == rows[64].url && result.1?.url == rows[64].url,
                "the sorted list and automatic pick agree after large-batch scoring")
    }

    static func main() async throws {
        try rankedLanguageBoundaries()
        let base = try stream(#"{"url":"https://fixture.invalid/movie","name":"Film 2026 1080p WEB English"}"#)
        let plain = prefs(), preferred = prefs(prefer: ["web"])
        func immediate(_ row: CoreStream, _ snapshot: SourcePreferences.Snapshot, language: [String] = ["en"]) -> Bool {
            StreamRanking.canWatchWhileLoading(row,
                preferences: .init(source: snapshot, audioLanguages: language, isKids: false), debridCachedHashes: [])
        }
        let instant = try stream(#"{"url":"https://fixture.invalid/instant","name":"[RD+] Film 2160p WEB English"}"#)
        let waiting = try stream(#"{"url":"https://fixture.invalid/waiting","name":"[RD] Uncached Film 2160p WEB English"}"#)
        let raw = try stream(#"{"infoHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"[RD+] Film 2160p WEB English"}"#)
        require(immediate(instant, plain) && immediate(instant, preferred),
                "explicit Watch accepts a cached direct link with positive quality and language evidence")
        require(!immediate(waiting, plain) && !immediate(raw, plain) && !immediate(instant, plain, language: ["fr"]),
                "uncached, resolver-only and wrong-language picks stay gated")
        require(!immediate(instant, prefs(prefer: ["remux"])) &&
                !immediate(instant, prefs(avoid: ["web"], behavior: "rank")),
                "preferred and avoided release terms cannot become an early fallback")
        require(immediate(base, plain) && !immediate(instant, prefs(order: [.usenet, .debrid, .direct, .torrent, .mediaServer])),
                "a lower-priority provider type waits while a matching first choice is usable")
        var shared = prefs(behavior: "rank", regexMode: true)
        shared.patternTerms = ["web"]
        require(score(base, shared) == score(base, plain) - 20_000, "shared literals survive manual regex mode")
        var overlapping = prefs(avoid: ["web"], behavior: "rank")
        overlapping.patternTerms = ["web"]
        require(score(base, overlapping) == score(base, shared), "one demotion for overlapping Avoid rules")
        var removed = shared
        removed.patternTerms = []
        require(score(base, removed) == score(base, plain), "removing a shared rule retires the warm score")
        var hide = prefs(regexMode: true)
        hide.patternTerms = ["h.265"]
        let literal = try stream(#"{"name":"Movie H.265"}"#)
        let near = try stream(#"{"name":"Movie HX265"}"#)
        SourcePreferences.readingOverride.withValue(hide) {
            require(!StreamRanking.passesUserFilters(literal) && StreamRanking.passesUserFilters(near),
                    "shared literal punctuation stays literal with regex enabled")
        }
        let matchingDenied = try stream(#"{"url":"https://fixture.invalid/denied","name":"The.Bear.S02E03.2160p.mkv"}"#)
        let mismatchAllowed = try stream(#"{"url":"https://fixture.invalid/allowed","name":"Severance.S02E03.1080p.mkv"}"#)
        let unnamedAllowed = try stream(#"{"url":"https://fixture.invalid/unnamed","name":"Debridio 1080p"}"#)
        let titleTarget = SourceTitleMatch.Target(title: "The Bear", season: 2, episode: 3)
        let admission = StreamRanking.WorkerPreferences(source: prefs(avoid: ["2160p"]), audioLanguages: [], isKids: false)
        func presented(_ streams: [CoreStream], threshold: Int = 70) -> [CoreStream] {
            let groups = [CoreStreamSourceGroup(id: "fixture", addon: "Fixture", streams: streams)]
            return StreamRanking.capturedPresentation(groups, preferences: admission,
                continuity: nil, pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: [],
                titleMatch: titleTarget, titleMatchThreshold: threshold).0.flatMap(\.streams)
        }
        require(presented([matchingDenied, mismatchAllowed]).map(\.url) == [mismatchAllowed.url],
                "actual captured ranker restores the ordinarily admitted mismatch when only matching rows are denied")
        require(presented([matchingDenied]).isEmpty,
                "title fallback never restores a row excluded by ordinary admission")
        require(presented([matchingDenied, mismatchAllowed, unnamedAllowed]).map(\.url) == [unnamedAllowed.url],
                "unknown release remains while denied matching and judged mismatching rows stay excluded")
        require(presented([matchingDenied, mismatchAllowed], threshold: 0).map(\.url) == [mismatchAllowed.url],
                "off preserves ordinary source admission")
        let french = try stream(#"{"url":"https://fixture.invalid/fr","name":"Film 2026 1080p WEB French"}"#)
        let frenchCopy = try stream(#"{"url":"https://fixture.invalid/second","name":"Film 2026 1080p WEB French"}"#)
        let trailer = try stream(#"{"ytId":"demo"}"#)
        let group = CoreStreamSourceGroup(id: "mixed", addon: "Test", streams: [base, french, frenchCopy])
        let trailerGroup = CoreStreamSourceGroup(id: "separate", addon: "Trailer", streams: [trailer])
        require(!StreamRanking.hasResolutionOption([]) && !StreamRanking.hasResolutionOption([trailerGroup])
                && StreamRanking.hasResolutionOption([trailerGroup, group]),
                "player shows Quality for a single playable tier, excluding trailer-only results")
        let ordered = StreamRanking.WorkerPreferences(source: prefs(addonOrder: true), audioLanguages: ["fr"], isKids: false)
        let result = StreamRanking.capturedPresentation([group], preferences: ordered, continuity: nil,
            pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: [])
        require(result.0 == [group] && result.1 == base && result.2 == ["1080p"],
                "add-on order and Watch do not depend on preparing a Quality choice")
        let menu = result.3
        let delayed = await Task.detached {
            SourcePreferences.readingOverride.withValue(prefs(prefer: ["english"])) {
                TrackPreferences.$audioLanguagesOverride.withValue(["en"]) { menu() }
            }
        }.value
        require(delayed.count == 1 && delayed.first?.stream == french,
                "deferred menu uses captured audio and the first equally ranked file despite another active preference")
        let freshMenu = SourcePreferences.readingOverride.withValue(plain) {
            TrackPreferences.$audioLanguagesOverride.withValue(["en"]) { StreamRanking.resolutionOptions([group]) }
        }
        require(freshMenu.first?.stream == base, "player uses its own audio choice after the file-score memo is warm")

        func row(_ name: String) throws -> CoreStream {
            let data = try JSONEncoder().encode(["name": name, "url": "https://fixture.invalid/tag"])
            return try JSONDecoder().decode(CoreStream.self, from: data)
        }
        let ordinary = try row("🎬 Film 1080p")
        let combining = try row("🎬 Film 1080p dts\u{0301}")
        let repeated = try row("🎬 Film 1080p dts\u{0301} dts")
        let diagnostic = try row("⚡ No results found")
        let decorated = try row("⚡ No results found\u{0301}")
        require(score(combining, plain) == score(ordinary, plain) && score(repeated, plain) == score(ordinary, plain) + 6,
                "literal prefilter preserves Character boundaries and later valid release tags")
        require(StreamRanking.isNonVideo(diagnostic) && !StreamRanking.isNonVideo(decorated),
                "diagnostic prefilter preserves Character boundaries")

        let baseline = score(base, plain)
        // Task.detached does not inherit the caller's task locals. Install the captured
        // snapshot inside its synchronous scope, then verify nested and final restoration.
        let detached = SourcePreferences.readingOverride.withValue(plain) {
            Task.detached {
                let startedEmpty = SourcePreferences.readingOverride.get() == nil
                let scores = SourcePreferences.readingOverride.withValue(preferred) {
                    let first = StreamRanking.score(base)
                    let nested = SourcePreferences.readingOverride.withValue(plain) {
                        StreamRanking.score(base)
                    }
                    return (first, nested, StreamRanking.score(base))
                }
                return (startedEmpty, scores, SourcePreferences.readingOverride.get() == nil)
            }
        }
        let detachedResult = await detached.value
        require(detachedResult.0 && detachedResult.1.0 == baseline + 2500 &&
                detachedResult.1.1 == baseline && detachedResult.1.2 == baseline + 2500 &&
                detachedResult.2 && SourcePreferences.readingOverride.get() == nil,
                "detached snapshot scopes isolate, nest and restore the actual TaskLocal key")
        let sameNameA = CoreStreamSourceGroup(id: "https://a.invalid/config", addon: "AIOStreams", streams: [base])
        let sameNameB = CoreStreamSourceGroup(id: "https://b.invalid/config", addon: "AIOStreams", streams: [base])
        let legacyPin = SourcePin(addon: sameNameB.addon, quality: "1080p", flavor: "", bingeGroup: nil)
        let ambiguous = ResolvedPin(pin: legacyPin, scope: .entry)
        let wrong = SourcePreferences.readingOverride.withValue(plain) {
            StreamRanking.pinBonus(base, addon: sameNameA.addon, groupID: sameNameA.id, pin: ambiguous)
        }
        require(wrong == 0, "a display name alone must never authorise a pin across identical installs")
        var exactPin = legacyPin
        exactPin.installation = PlaybackInstallation.pinToken(for: sameNameB.id, profile: "owner")
        let bound = ResolvedPin(pin: exactPin, scope: .entry, profile: "owner")
        let preferredBonus = SourcePreferences.readingOverride.withValue(plain) {
            [sameNameA, sameNameB].map { StreamRanking.pinBonus(base, addon: $0.addon, groupID: $0.id, pin: bound) }
        }
        require(preferredBonus == [0, 1_000_000], "only the selected installation receives a pin bonus")
        for localID in ["mediaserver:743FBC44-2640-480A-99BD-86505747E9E6", "jsplugin:fixture",
                        "vortx.torbox.search", "vortx.singularity.sources"] {
            let localToken = PlaybackInstallation.pinToken(for: localID, profile: "owner")
            require(PlaybackInstallation.token(for: localID, profile: "owner") == nil
                    && PlaybackInstallation.pinToken(for: localID, profile: "peer") != localToken,
                    "local pins stay profile scoped and cannot confer automatic ownership")
            var localPin = legacyPin
            localPin.installation = localToken
            let local = ResolvedPin(pin: localPin, scope: .entry, profile: "owner")
            require(SourcePinStore.matches(base, addon: localID, groupID: localID, pin: local)
                    && !SourcePinStore.matches(base, addon: localID, groupID: sameNameB.id, pin: local),
                    "local pin bonus follows its exact source only")
            require(localToken != nil && localToken != exactPin.installation,
                    "a supported local source can be pinned without retaining its transport")
        }
        let encodedPin = try JSONEncoder().encode(exactPin)
        require(!String(decoding: encodedPin, as: UTF8.self).contains("invalid"), "no configured transport in a saved pin")
        let variantsA = SourcePreferences.readingOverride.withValue(plain) {
            StreamRanking.variantOptions([sameNameA, sameNameB], tier: "1080p")
        }
        let variantsB = SourcePreferences.readingOverride.withValue(plain) {
            StreamRanking.variantOptions([sameNameB, sameNameA], tier: "1080p")
        }
        require(variantsA.first?.groupID == sameNameA.id && variantsB.first?.groupID == sameNameB.id
                    && variantsA.first?.addon == "AIOStreams" && variantsB.first?.addon == "AIOStreams",
                "actual quality picker retains the selected configured identity when names and full streams are equal")
        require(score(base, preferred) == baseline + 2500 && score(base, plain) == baseline,
                "alternating captured prefer snapshots never share a score")

        let avoided = prefs(avoid: ["web"], behavior: "rank")
        require(score(base, avoided) == baseline - 20_000 && score(base, plain) == baseline,
                "Avoid edits apply immediately without an invalidate callback")
        let insensitive = try NSRegularExpression(pattern: "WEB", options: .caseInsensitive)
        let sensitive = try NSRegularExpression(pattern: "WEB")
        require(score(base, prefs(behavior: "rank", regex: insensitive, regexMode: true)) == baseline - 20_000 &&
                score(base, prefs(behavior: "rank", regex: sensitive, regexMode: true)) == baseline,
                "identical regex text with different options has distinct memo identity")
        require(score(base, prefs(avoid: ["web"], behavior: "hide")) == baseline &&
                score(base, prefs(behavior: "rank", regexMode: true)) == baseline,
                "hide mode and invalid/absent regex preserve the original score")

        let reordered = prefs(order: [.direct, .torrent, .usenet, .debrid, .mediaServer])
        let directOrderBaseline = score(base, reordered)
        require(directOrderBaseline != baseline && score(base, plain) == baseline,
                "source priority snapshots are isolated in both directions")
        let server = try stream(#"{"url":"https://fixture.invalid/movie","name":"Film 2026 1080p WEB English","vortxProvider":"fixture-server"}"#)
        require(score(server, plain) != baseline && score(base, plain) == baseline,
                "media-server provenance cannot reuse an otherwise identical stream score")

        let torrent = try stream(#"{"infoHash":"ABCDEF","name":"Film 2026 1080p WEB"}"#)
        let nzb = try stream(#"{"infoHash":"ABCDEF","name":"Film 2026 1080p WEB","nzbUrl":"https://fixture.invalid/a.nzb"}"#)
        require(score(torrent, plain) != score(nzb, plain), "NZB-aware torrent classification belongs to score identity")
        let torrentBaseline = score(torrent, plain)
        require(score(torrent, plain, cached: ["abcdef"]) == torrentBaseline + 8000 &&
                score(torrent, plain, cached: ["unrelated"]) == torrentBaseline,
                "confirmed cache membership belongs to this exact torrent")
        require(score(base, plain, language: ["fr"]) == baseline - 5000 &&
                score(base, plain, language: ["en", " EN ", ""]) == baseline,
                "canonical session audio remains part of score identity")

        let filename = try stream(#"{"url":"https://fixture.invalid/movie","behaviorHints":{"filename":"Film.2160p.Remux.mkv"}}"#)
        require(StreamRanking.qualityLabel(filename) == "4K" && StreamRanking.qualityLabel(base) == "1080p",
                "text and label memo use all exact parsing fields")
        require(StreamRanking.matches("a", "[") == false && StreamRanking.matches("a", "[") == false,
                "invalid fixed regex remains a harmless cached miss")

        let failures = OSAllocatedUnfairLock(initialState: 0)
        // One test process, two bounded workers: this exercises real cross-thread memo/TaskLocal access.
        DispatchQueue.concurrentPerform(iterations: 2) { worker in
            for iteration in 0..<400 {
                let wantPreferred = (worker + iteration) % 2 == 0
                let actual = score(base, wantPreferred ? preferred : plain)
                if actual != baseline + (wantPreferred ? 2500 : 0) { failures.withLock { $0 += 1 } }
                if iteration % 20 == 0 { StreamRanking.invalidateCaches() }
            }
        }
        require(failures.withLock { $0 } == 0, "concurrent profile snapshots and invalidations keep all 800 scores correct")

        let memo = RankingMemo<String, Int>(capacity: 2)
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            let value = memo.value(for: "key") { entered.signal(); resume.wait(); return 1 }
            precondition(value == 1)
            done.signal()
        }
        require(entered.wait(timeout: .now() + 5) == .success, "in-flight miss reaches deterministic barrier")
        memo.invalidate()
        resume.signal()
        require(done.wait(timeout: .now() + 5) == .success, "invalidation never holds lock across computation")
        require(memo.value(for: "key") { 2 } == 2, "retired miss cannot repopulate a cleared cache")
        let optional = RankingMemo<String, Int?>(capacity: 2)
        require(optional.value(for: "nil") { nil } == nil && optional.value(for: "nil") { 5 } == nil,
                "optional nil is cached as a value, not mistaken for absence")
        _ = memo.value(for: "second") { 3 }
        _ = memo.value(for: "third") { 4 }
        require(memo.value(for: "key") { 9 } == 9, "bounded capacity retires old entries without changing computation")
        print("All ranking/cache groups passed; live stores, UI/native routing and full app Swift 6 remain separate gates.")
    }
}
