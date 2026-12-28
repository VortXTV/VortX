// Remembered usenet releases in the actual ranker: a known-dead release is sorted last and labelled
// "Unavailable", never hidden; a release that played is labelled "Opened"; a release the local engine only
// hints about, and every other row, ranks exactly as before. Compiled with the actual StreamRanking and value types (see scripts/test-usenet-release-memory.sh);
// no app, store, network or saved data.

import Foundation

// Peripheral routing and profile policy are not this test's scope. A usenet row is playable through its NZB
// link here, as it is in the app once a provider is configured.
extension CoreStream {
    var playableURL: URL? { (url ?? usenetURLs.first).flatMap(URL.init(string:)) }
    var isYouTubeTrailer: Bool { url == nil && infoHash == nil && ytId != nil }
}
enum ProfileStore { static func activeIsKids() -> Bool { false } }
struct RankingAudioSnapshot { let audioLanguages: [String] }
enum TrackPreferences {
    @TaskLocal static var audioLanguagesOverride: [String]?
    static var current: RankingAudioSnapshot { RankingAudioSnapshot(audioLanguages: audioLanguagesOverride ?? []) }
}

private func prefs(addonOrder: Bool = false) -> SourcePreferences.Snapshot {
    SourcePreferences.Snapshot(useAddonOrder: addonOrder, typeOrder: SourceType.allCases, noFiltersActive: true,
        keywordsAreRegex: false, excludeRegex: nil, includeRegex: nil,
        excludeTerms: [], includeTerms: [], preferTerms: [], avoidBehavior: "hide",
        autoPickBest: false, safetyMode: "off", instantOnly: false, hideDeadTorrents: false,
        excludeAV1: false, hdrOnly: false, maxResolution: 0, minResolution: 0,
        hideUnknownResolution: false, preferredAudioOnly: false, maxFileSizeGB: 0)
}
private func usenet(_ name: String, _ link: String) throws -> CoreStream {
    try JSONDecoder().decode(CoreStream.self, from: Data(#"{"nzbUrl":"\#(link)","name":"\#(name)"}"#.utf8))
}
private func direct(_ name: String, _ link: String) throws -> CoreStream {
    try JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: ["url": link, "name": name]))
}

@main @MainActor enum UsenetReleaseRankingTests {
    static var failures = 0
    static func check(_ condition: Bool, _ name: String) {
        if condition { print("PASS: \(name)") } else { failures += 1; print("FAIL: \(name)") }
    }

    private static func watchInAddonOrder() throws {
        let link = "https://indexer.example/item.nzb"
        let pending = try usenet("Film 1080p English", link)
        let unavailable = try direct("Film 2160p English [RD download]", "https://cdn.example/not-yet")
        let lower = try direct("Film 720p English", "https://cdn.example/small")
        let wrongAudio = try direct("Film 2160p French", "https://cdn.example/french")
        let immediate = try direct("Film 1080p English [RD+]", "https://cdn.example/current")
        let later = try direct("Film 2160p English", "https://cdn.example/later")
        let current = StreamRanking.WorkerPreferences(source: prefs(addonOrder: true),
                                                      audioLanguages: ["en"], isKids: false)
        let supplied = CoreStreamSourceGroup(id: "demo", addon: "Demo", streams: [lower, later])
        let (unchanged, winner, _, _) = StreamRanking.capturedPresentation([supplied], preferences: current,
            continuity: nil, pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: [])
        let manual = StreamRanking.manualBestScore(preferences: current, pin: nil, debridCachedHashes: [])
        check(unchanged == [supplied] && winner == lower && (manual?(supplied, later) ?? 0) > (manual?(supplied, lower) ?? 0),
              "an explicit manual Best scores the stronger file while add-on Watch keeps its first row")
        check(StreamRanking.manualBestScore(preferences: .init(source: prefs(), audioLanguages: [], isKids: false),
                                           pin: nil, debridCachedHashes: []) == nil,
              "already ranked publications need no extra scoring pass")
        let index = "https://index.example/manifest.json"
        let profile = UUID()
        let access = InstalledDebridAccess(read: { _ in nil }, write: { _, _ in })
        let slot = InstalledDebridAccess.slot(namespace: "viewer", profile: profile, transport: index)
        let choice = access.bind(slot: slot, current: { true })
        var installed = pending
        installed.installedServiceID = choice.id
        func offer(_ links: [CoreStream], first: CoreStream? = nil,
                   continuity: String? = nil, sticky: String? = nil, pin: ResolvedPin? = nil,
                   manual: Bool = false, unhealthy: Bool = false, audio: String = "en",
                   origin: String? = nil, permissions: InstalledDebridAccess? = nil) -> CoreStream? {
            let current = StreamRanking.WorkerPreferences(source: prefs(addonOrder: true),
                                                          audioLanguages: [audio], isKids: false)
            let groups = [CoreStreamSourceGroup(id: origin ?? index, addon: "Index", streams: [first ?? pending]),
                          CoreStreamSourceGroup(id: "files", addon: "Files", streams: links)]
            let excluded: Set<String> = manual ? ["files"] : []
            let (rows, pick, _, _) = StreamRanking.capturedPresentation(groups, preferences: current,
                continuity: continuity, pin: pin, sticky: sticky.map { ($0, nil) },
                providerPenalty: { unhealthy && $0 == "Files" }, debridCachedHashes: [],
                manualOnlyGroups: excluded)
            precondition(rows.map(\.streams) == groups.map(\.streams) && pick == (first ?? pending))
            let slots = (permissions ?? access).unrestrictedWatchSlots
            let ready = StreamRanking.orderedWatchLink(in: rows, insteadOf: pick, preferences: current,
                continuity: continuity, pin: pin, sticky: sticky.map { ($0, nil) },
                manualOnlyGroups: excluded, providerPenalty: { unhealthy && $0 == "Files" },
                allowsInstalled: {
                    SourceListModel.allowsInstalledWatch($0, in: rows, raw: groups, slots: slots,
                                                         profile: profile, namespace: "viewer")
                })
            return ready ?? pick
        }
        check(offer([unavailable, lower, wrongAudio, immediate, later]) == immediate,
              "fresh Watch offers the first ready match without changing manual order or unattended choices")
        check(offer([lower, wrongAudio, immediate, later], first: installed) == immediate,
              "an unrestricted installed NZB can offer a comparable link without changing its ranked choice")
        var unresolved = pending
        unresolved.installedServiceID = InstalledDebridAccess.unresolved
        var restricted = pending
        let limited = InstalledDebridAccess(read: { _ in ["torBox"] }, write: { _, _ in })
        restricted.installedServiceID = limited.bind(slot: slot, current: { true }).id
        check(offer([immediate], first: unresolved) == unresolved &&
              offer([immediate], first: restricted, permissions: limited) == restricted &&
              offer([immediate], first: installed, origin: index + "?second") == installed,
              "an unresolved, restricted or mismatched installation keeps the original")
        let bound = CoreStreamSourceGroup(id: index, addon: "Index", streams: [installed])
        let other = CoreStreamSourceGroup(id: index + "?second", addon: "Index", streams: [installed])
        func allowed(_ rows: [CoreStreamSourceGroup], raw: [CoreStreamSourceGroup],
                     owner: UUID? = nil, viewer: String = "viewer") -> Bool {
            SourceListModel.allowsInstalledWatch(installed, in: rows, raw: raw,
                slots: access.unrestrictedWatchSlots, profile: owner ?? profile, namespace: viewer)
        }
        check(!allowed([bound, other], raw: [bound]) && !allowed([bound], raw: [other]) &&
              !allowed([bound], raw: [bound, bound]) && !allowed([bound], raw: []) &&
              !allowed([bound], raw: [bound], owner: UUID()) &&
              !allowed([bound], raw: [bound], viewer: "another"),
              "the installed descriptor must match one raw and ranked provider under the captured owner")
        var claimed = immediate
        claimed.installedServiceID = choice.id
        check(offer([claimed], first: installed) == installed &&
              offer([lower, wrongAudio], first: installed) == installed,
              "an installed original never authorizes an installed or incompatible substitute")
        let labelled = try direct("Film 1080p [RD+] Audio: fr+eng", "https://cdn.example/dual")
        let subtitle = try direct("Film 1080p [RD+] Audio: fr Subtitles: eng", "https://cdn.example/subs")
        check(offer([immediate], audio: "en-GB") == immediate && offer([immediate], audio: "eng") == immediate,
              "a regional or three-letter preference still matches a full language name")
        check(offer([subtitle, labelled]) == labelled && offer([labelled], audio: "ja") == pending,
              "short codes require an audio field and the preferred track")
        check(offer([subtitle, immediate], audio: "fr") == pending && offer([labelled], audio: "fra") == labelled,
              "the replacement preserves both the original audio and a different preferred language")
        for separator in ["\nSubtitles: ", " | Subs: ", " CC=", " • SDH："] {
            let french = try direct("Film 1080p [RD+] French\(separator)English", "https://cdn.example/fr")
            let english = try direct("Film 1080p [RD+] English\(separator)French", "https://cdn.example/en")
            check(offer([french, english], audio: "en-GB") == english &&
                  offer([french], audio: "eng") == pending && offer([english], audio: "fra") == pending,
                  "a following subtitle field cannot supply missing audio or hide the spoken language")
        }
        let translated = try direct("Film 1080p [RD+] Audio: fr Subtitles: English", "https://cdn.example/translated")
        check(offer([translated]) == pending, "a French audio code and English subtitles cannot replace English")
        for captions in ["Dutch, English", "pt-BR, English", "Dutch | English", "NL\nEnglish"] {
            let foreign = try direct("Film 1080p [RD+] French | Subs: \(captions)", "https://cdn.example/foreign")
            check(offer([foreign], audio: "en-GB") == pending && offer([foreign]) == pending,
                  "unknown or regional subtitle names cannot expose English as spoken audio")
        }
        let original = try direct("Film 1080p [RD+] English | Subs: Dutch, French", "https://cdn.example/original")
        let laterAudio = try direct("Film 1080p [RD+] CC: Dutch, French | Audio: eng", "https://cdn.example/later-audio")
        check(offer([original], audio: "en-GB") == original && offer([laterAudio]) == laterAudio &&
              offer([laterAudio], audio: "fr") == pending, "explicit audio survives before and after a subtitle list")
        for row in ["Audio: fr | English Subtitles: Yes", "French | Subs [English]",
                    "French\nSubtitles English", "French | CC English", "Audio: FRA English Subs = on"] {
            let captionOnly = try direct("Film 1080p [RD+] \(row)", "https://cdn.example/captions")
            check(offer([captionOnly]) == pending && offer([captionOnly], audio: "en-GB") == pending,
                  "a status or unmarked caption list is not English audio")
        }
        for field in ["Audio ENG + FRA", "Audio_ENG/FRA", "Audio-ENG,FRE", "Audio.ENG & FR", "Audio: EN | FR"] {
            let dual = try usenet("Film 1080p Subs: ita | \(field)", link)
            let dualFile = try direct("Film 1080p [RD+] Subs: ita | \(field)", "https://cdn.example/after")
            check(offer([immediate], first: dual) == dual && offer([dualFile], first: dual) == dualFile &&
                  offer([dualFile], audio: "fr") == dualFile && offer([dualFile], audio: "it") == pending,
                  "audio codes following subtitles remain required on both releases")
        }
        let cached = try usenet("Film 1080p English [RD+]", link)
        check(offer([lower, wrongAudio, unavailable]) == pending && offer([later], first: cached) == cached,
              "Watch respects a positive cache marker and never silently downgrades")
        check(offer([later], manual: true) == pending && offer([later], unhealthy: true) == pending,
              "manual-only and failing providers never replace a choice for Watch")
        let pin = ResolvedPin(pin: SourcePin(addon: "Index", quality: "1080p", flavor: "", bingeGroup: nil), scope: .entry)
        var confirmed = cached
        confirmed.installedServiceID = choice.id
        check(offer([immediate], first: confirmed) == confirmed &&
              offer([immediate], first: installed, pin: pin) == installed &&
              offer([immediate], first: installed, sticky: "Index") == installed &&
              offer([immediate], first: installed, continuity: "1080p") == installed,
              "an unrestricted install still honors cache, pin, series memory and continuity")
        check(offer([later], pin: pin) == pending && offer([later], sticky: "Index") == pending &&
              offer([later], continuity: "1080p") == pending && offer([later], first: immediate) == immediate,
              "pins, series memory, continuity and the first linked release stay authoritative")
        let rich = try usenet("Film 2160p REMUX DV HDR10 Atmos 7.1 English 44 GB", link)
        for label in ["2160p WEB-DL SDR English 200 MB", "2160p REMUX DV HDR10 Atmos 7.1 English 200 MB",
                      "2160p WEB-DL DV HDR10 Atmos 7.1 English", "2160p REMUX HDR10 Atmos 7.1 English",
                      "2160p REMUX DV Atmos 7.1 English", "2160p REMUX DV HDR10 AAC 7.1 English",
                      "2160p REMUX DV HDR10 Atmos 5.1 English", "2160p 720p REMUX DV HDR10 Atmos 7.1 English",
                      "4K 1080p REMUX DV HDR10 Atmos 7.1 English"] {
            let downgraded = try direct("Film " + label, "https://cdn.example/wrong")
            check(offer([downgraded], first: rich) == rich, "keep known quality over " + label)
        }
        for (title, filename) in [("1080p", "360p"), ("240p", "1080p"), ("1080p", "640x360"),
                                  ("320x240", "1080p"), ("1080p", "240p"), ("360p", "1080p")] {
            let conflict = try JSONDecoder().decode(CoreStream.self, from: Data(
                #"{"url":"https://cdn.example/file","name":"Film \#(title) English","behaviorHints":{"filename":"Film.\#(filename).English.mp4"}}"#.utf8))
            check(offer([conflict]) == pending, "a conflicting \(title) and \(filename) pair cannot replace Watch")
        }
        let equal = try direct("Film 4K REMUX DV HDR10 Atmos 7.1 English 43 GB", "https://cdn.example/movie.mkv")
        check(offer([equal], first: rich) == equal, "comparable release can skip archive preparation")
        let unknown = try usenet("Film", link)
        let archive = try direct("Film 1080p English", link)
        let dual = try usenet("Film 1080p English French", link)
        check(offer([immediate], first: unknown) == unknown && offer([archive]) == pending &&
              offer([immediate], first: dual) == dual, "unknown height, descriptor and missing language are not comparable")
        check(!StreamRanking.canWatchWhileLoading(immediate, preferences: current, debridCachedHashes: []),
              "direct results alone do not bypass add-on order during collection")
    }

    static func main() throws {
        try watchInAddonOrder()
        let suite = "usenet-release-memory-tests"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        // The digest identifies the exact bytes submitted, even if Swift considers two paths equal.
        for reverse in [false, true] {
            let path = "https://indexer.example/\(reverse)/"
            let unavailable = path + "\u{E9}.nzb", otherPath = path + "e\u{301}.nzb"
            let missing = try usenet("Film 2160p", unavailable)
            let available = try usenet("Film 1080p", otherPath)
            let filler = try usenet("Film 480p", path + "spare.nzb")
            let local = UsenetReleaseMemory(defaults: defaults)
            local.recordDead(nzbURLs: [unavailable], postHash: nil)
            let snapshot = local.snapshot()
            var mixed = [CoreStream](repeating: filler, count: 128)
            mixed[reverse ? 64 : 0] = missing
            mixed[reverse ? 0 : 64] = available
            let worker = StreamRanking.WorkerPreferences(source: prefs(), audioLanguages: [], isKids: false,
                                                         releases: snapshot)
            let (listed, picked, _, _) = StreamRanking.capturedPresentation(
                [.init(id: "index", addon: "Test", streams: mixed)], preferences: worker, continuity: nil, pin: nil,
                sticky: nil, providerPenalty: nil, debridCachedHashes: [])
            check(StreamRanking.releaseVerdict(missing, in: snapshot) == .dead &&
                  StreamRanking.releaseVerdict(available, in: snapshot) == nil &&
                  listed.first?.streams.last == missing && picked == available,
                  "a missing NZB does not demote a byte-distinct path in either half of a large group")
        }

        let deadLink = "https://indexer.example/api?t=get&id=dead&apikey=KEY"
        let playedLink = "https://indexer.example/api?t=get&id=played&apikey=KEY"
        let dead = try usenet("Film 2026 2160p REMUX DV Atmos", deadLink)
        let played = try usenet("Film 2026 1080p WEB-DL", playedLink)
        let other = try usenet("Film 2026 720p WEB-DL", "https://indexer.example/api?t=get&id=other&apikey=KEY")
        let web = try direct("Film 2026 1080p WEB", "https://cdn.example/film.mkv")
        let groups = [CoreStreamSourceGroup(id: "nzb", addon: "Indexer", streams: [dead, played, other]),
                      CoreStreamSourceGroup(id: "web", addon: "Direct", streams: [web])]

        let memory = UsenetReleaseMemory(defaults: defaults)
        let empty = memory.snapshot()
        memory.recordDead(nzbURLs: [deadLink], postHash: nil)
        memory.recordPlayed(nzbURLs: [playedLink], postHash: nil)
        let remembered = memory.snapshot()
        let observed = Date().timeIntervalSince1970
        memory.applyEngineAnswers([.init(nzbURL: playedLink, postHash: nil, verdict: .dead,
                                         at: observed, expires: observed + 3600)])
        let laterAbsence = memory.snapshot()

        func live<T>(_ snapshot: UsenetReleaseMemory.Snapshot, addonOrder: Bool = false, _ body: () -> T) -> T {
            UsenetReleaseMemory.readingOverride.withValue(snapshot) {
                SourcePreferences.readingOverride.withValue(prefs(addonOrder: addonOrder)) { body() }
            }
        }

        for hint in ["invalid", "nntps://u:p@news.example:563/3"] {
            func row(_ link: String) throws -> CoreStream {
                try JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject:
                    ["nzbUrl": link, "servers": [hint]]))
            }
            let own = try row(deadLink), known = try row(playedLink)
            check(StreamRanking.releaseVerdict(own, in: remembered) == nil,
                  "a saved-only absence cannot label an add-on release, even for a rejected hint")
            let pinnedID = "https://saved.example/manifest.json"
            let pin = ResolvedPin(pin: SourcePin(
                installation: PlaybackInstallation.pinToken(for: pinnedID, profile: "viewer"),
                addon: "Saved", quality: "4K", flavor: "", bingeGroup: nil), scope: .global, profile: "viewer")
            let shared = [CoreStreamSourceGroup(id: pinnedID, addon: "Saved", streams: [dead]),
                          CoreStreamSourceGroup(id: "alternate", addon: "Alternate", streams: [own])]
            for order in [shared, Array(shared.reversed())] {
                check(live(remembered) { StreamRanking.best(order) } == own &&
                      live(remembered) { StreamRanking.best(order, pin: pin) } == dead &&
                      live(remembered) { StreamRanking.rankedGroups(order).flatMap(\.streams).count } == 2,
                      "shared links preserve add-on eligibility, explicit pin priority and both rows")
            }
            check(live(remembered) { StreamRanking.releaseLabel(known) } == "Opened"
                  && StreamRanking.releaseVerdict(known, in: laterAbsence) == .played
                  && StreamRanking.releaseVerdict(played, in: laterAbsence) == .dead,
                  "a later saved-only absence cannot hide an add-on's confirmed play")
        }

        let before = live(empty) { StreamRanking.rankedGroups(groups) }
        check(before[0].streams.first == dead, "with nothing remembered the 4K release still ranks first")
        check(live(empty) { StreamRanking.releaseLabel(dead) } == nil, "with nothing remembered no row is labelled")

        let ranked = live(remembered) { StreamRanking.rankedGroups(groups) }
        check(ranked[0].streams.last == dead && ranked[0].streams.count == 3,
              "a known-dead release is sorted last and still listed")
        check(live(remembered) { StreamRanking.best(groups) } != dead,
              "the one-press pick never starts on a known-dead release")
        check(live(remembered) { StreamRanking.best(groups, continuity: "2160p remux") } != dead,
              "a quality hint cannot lift a known-dead release above the others")
        check(live(remembered) { StreamRanking.rankedCandidates(groups, continuity: nil).last } == dead,
              "failover tries a known-dead release last")
        check(live(remembered) { StreamRanking.releaseLabel(dead) } == "Unavailable", "a known-dead release reads Unavailable")
        check(live(remembered) { StreamRanking.releaseLabel(played) } == "Opened", "a release that played reads Opened")
        check(live(remembered) { StreamRanking.releaseLabel(other) } == nil && live(remembered) { StreamRanking.releaseLabel(web) } == nil,
              "other rows carry no release label")
        check(live(remembered) { !StreamRanking.sourceDetail(dead).tags.contains("Unavailable")
                                 && !StreamRanking.sourceDetail(played).tags.contains("Opened") },
              "the Watch button and the download picker never carry a release label")
        check(live(remembered) { StreamRanking.sourceRowDetail(dead).tags.hasPrefix("Unavailable · ")
                                 && !StreamRanking.sourceRowDetail(played, showsRelease: false).tags.contains("Opened") },
              "a compact source row leads with the label, unless the row already says it played")

        let addonOrder = live(remembered, addonOrder: true) { StreamRanking.rankedGroups(groups) }
        check(addonOrder[0].streams == [played, other, dead],
              "add-on order keeps the add-on's order and moves only the known-dead release last")
        check(live(remembered, addonOrder: true) { StreamRanking.best(groups) } == played,
              "add-on order picks the first release not known dead")
        check(live(remembered, addonOrder: true) { StreamRanking.best(groups, continuity: nil, sticky: (addon: "Indexer", bingeGroup: nil)) } == played,
              "add-on order with a hint also skips the known-dead release")

        let allDead = [CoreStreamSourceGroup(id: "nzb", addon: "Indexer", streams: [dead])]
        check(live(remembered) { StreamRanking.best(allDead) } == dead,
              "when every release is known dead the list still offers one to try")

        let worker = StreamRanking.WorkerPreferences(source: prefs(), audioLanguages: [], isKids: false,
                                                     releases: remembered)
        let (presented, best, _, _) = StreamRanking.capturedPresentation(groups, preferences: worker,
            continuity: nil, pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: [])
        check(presented[0].streams.last == dead && best != dead,
              "the source list worker sorts the known-dead release last from its captured memory")
        let unchanged = StreamRanking.WorkerPreferences(source: prefs(), audioLanguages: [], isKids: false)
        let (plain, _, _, _) = StreamRanking.capturedPresentation(groups, preferences: unchanged,
            continuity: nil, pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: [])
        check(plain[0].streams.first == dead, "a worker without captured memory ranks exactly as before")
        let addonWorker = StreamRanking.WorkerPreferences(source: prefs(addonOrder: true), audioLanguages: [],
                                                          isKids: false, releases: remembered)
        let (addonPresented, addonBest, _, _) = StreamRanking.capturedPresentation(groups, preferences: addonWorker,
            continuity: nil, pin: nil, sticky: nil, providerPenalty: nil, debridCachedHashes: [])
        check(addonPresented[0].streams == [played, other, dead] && addonBest == played,
              "the add-on order worker moves only the known-dead release last")

        // The local engine's answers (POST /nzb/outcomes): a dead verdict for the link itself sinks and labels the
        // row; a dead hint (another NZB of the same post was dead) reaches the memory without a verdict and
        // changes nothing.
        let engineMemory = UsenetReleaseMemory(defaults: defaults)
        engineMemory.forgetAll()
        let now = Date().timeIntervalSince1970
        let postHash = String(repeating: "c3", count: 32)
        engineMemory.applyEngineAnswers([
            .init(nzbURL: deadLink, postHash: postHash, verdict: .dead, at: now, expires: now + 86_400),
            .init(nzbURL: playedLink, postHash: postHash, verdict: nil, at: 0, expires: 0),
        ])
        let answered = engineMemory.snapshot()
        let engineRanked = live(answered) { StreamRanking.rankedGroups(groups) }
        check(engineRanked[0].streams.last == dead && live(answered) { StreamRanking.releaseLabel(dead) } == "Unavailable",
              "the engine's dead verdict sinks its row and reads Unavailable")
        check(live(answered) { StreamRanking.releaseLabel(played) } == nil,
              "a row the engine only hints about carries no label")
        let hintOnly = UsenetReleaseMemory(defaults: defaults)
        hintOnly.forgetAll()
        hintOnly.applyEngineAnswers([.init(nzbURL: deadLink, postHash: postHash, verdict: nil, at: 0, expires: 0)])
        check(live(hintOnly.snapshot()) { StreamRanking.rankedGroups(groups) } == before,
              "a dead hint never moves a row")
        let scoped = UsenetReleaseMemory(defaults: defaults)
        scoped.forgetAll()
        scoped.setReleaseOutcomes(true)
        let indexed = try JSONDecoder().decode(CoreStream.self,
            from: Data(#"{"nzbUrl":"\#(playedLink)","name":"selected","fileIdx":2}"#.utf8))
        scoped.applyEngineAnswers([.init(nzbURL: playedLink, postHash: postHash, verdict: .played,
                                          at: now, expires: now + 3600)])
        check(StreamRanking.releaseLabel(indexed, in: scoped.snapshot()) == "Opened",
              "the engine's legacy played wire means opened")
        scoped.admitFirstFrame(playbackURL: "local mount", nzbURLs: [playedLink], fileIdx: 2, generation: scoped.engineGeneration)
        scoped.recordFirstFrame(playbackURL: "local mount", nzbURLs: [playedLink], fileIdx: 2)
        check(StreamRanking.releaseLabel(indexed, in: scoped.snapshot()) == "Playback started"
              && StreamRanking.releaseLabel(played, in: scoped.snapshot()) == "Opened",
              "only the exact file with local proof is labelled playback started")
        scoped.setReleaseOutcomes(false)
        check(StreamRanking.releaseLabel(indexed, in: scoped.snapshot()) != "Playback started",
              "disabling scoped evidence retires the stronger label")

        let expired = UsenetReleaseMemory(defaults: defaults)
        expired.forgetAll()
        expired.applyEngineAnswers([.init(nzbURL: deadLink, postHash: postHash, verdict: .dead, at: now - 100, expires: now - 1)])
        check(live(expired.snapshot()) { StreamRanking.releaseLabel(dead) } == nil, "an expired engine verdict is gone")

        if failures > 0 {
            print("\(failures) usenet release ranking check(s) failed")
            exit(1)
        }
        print("Usenet release ranking checks passed")
    }
}
