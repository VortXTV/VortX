import Foundation
import os

enum PanelProbe {
    struct Counts { var mainScores = 0, workerScores = 0, workerURLs = 0 }
    private static let counts = OSAllocatedUnfairLock(initialState: Counts())
    static func score() {
        counts.withLock {
            if Thread.isMainThread { $0.mainScores += 1 } else { $0.workerScores += 1 }
        }
    }
    static func eligibility() {
        if !Thread.isMainThread { counts.withLock { $0.workerURLs += 1 } }
    }
    static var current: Counts { counts.withLock { $0 } }
}

@MainActor struct EpisodeSourceOwner {
    static var generation = 0
    static var available = true
    private let epoch = generation
    init(core: Int, account: Int) {}
    var isCurrent: Bool { Self.available && epoch == Self.generation }
    let installed: [(base: String, name: String)] = []
}

@MainActor final class PanelHost {
    var sourcePanelGroups: [CoreStreamSourceGroup]
    var sourcePanelTarget: TVSourcePanelPolicy.Target? = .init(titleID: "show", videoID: "episode",
                                                                sourceGeneration: 1, episodeGeneration: 2)
    var keyRevision: UInt64 = 0
    var leftPlayback = false
    let core = 1, account = 2
    var playbackMutationTarget: PanelHost { self }
    var current = true
    func stillOwnsCurrentContext(core: Int) -> Bool { current }
    var isEpisodePlaybackContext = true
    var curURL: URL?
    var exhaustedURLs: Set<URL> = []
    var canChooseAlternative: Bool { hasManualAlternative(in: sourcePanelGroups) }
    struct Target { let type: String }
    var sourceTargetMeta: Target? { Target(type: isEpisodePlaybackContext ? "series" : "movie") }
    var sessionAudioLanguages: [String]?
    var sourcePanelOrder: [String] = []
    var manualCachedHashes: Set<String> = []
    enum Control { case quality, sources, playback, scrub }
    var selected: Control = .playback
    var lastButton: Control = .playback
    var canOpenSources = true
    var altSourceCount = 0
    var hasQualityOptions = false
    let sourceRanking = TVPlayerSourceRanking()
    var deliveries = 0
    var clearedPanels = 0
    var firstDisplayed: String?
    func refreshOpenSourcePanel() {
        guard prepared != nil else { clearedPanels += 1; return }
        deliveries += 1
        if firstDisplayed == nil { firstDisplayed = prepared?.sources.first?.id }
    }
    init(_ groups: [CoreStreamSourceGroup]) { sourcePanelGroups = groups }
    var prepared: TVPlayerSourceRanking.Prepared? {
        sourceRanking.prepared(for: sourcePanelGroups, target: sourcePanelTarget, revision: keyRevision)
    }
    @discardableResult func refresh() -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        refreshSourceOptionCounts()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    }
    func drain() async { await sourceRanking.pendingWorker?.value }
    // PLAYER_METHODS
}

@main @MainActor enum TVPlayerSourceRankingTests {
    static var checks = 0, failures = 0
    static func check(_ value: Bool, _ why: String) {
        checks += 1
        if !value { failures += 1; print("FAIL \(why)") }
    }

    static func stream(_ text: String, fields: String) -> CoreStream {
        let data = Data(#"{\#(fields),"behaviorHints":{"filename":"\#(text).mkv"}}"#.utf8)
        return try! JSONDecoder().decode(CoreStream.self, from: data)
    }

    static func listing(_ count: Int, _ groupCount: Int = 3, late: Bool = false) -> [CoreStreamSourceGroup] {
        (0..<groupCount).map { g -> CoreStreamSourceGroup in
            let rows: [CoreStream] = (0..<count).map { i in
                let tag = i.isMultiple(of: 2) ? "DV.HDR10" : "SDR"
                let low = late ? g == groupCount - 1 && i == count - 1 : !i.isMultiple(of: 2)
                let text = "Title.\(g).S01E\(i).\(low ? "1080p" : "2160p").\(tag).WEB-DL.AAC.5.1.HEVC"
                return stream(text, fields: #""url":"https://example.invalid/\#(g)/\#(i / 2)","fileIdx":\#(i)"#)
            }
            return .init(id: "slot-\(g)", addon: "Source", streams: rows)
        }
    }

    /// Compute the manual window independently of the worker. Quality retains its original ranker.
    static func compare(_ host: PanelHost) {
        let groups = host.sourcePanelGroups
        guard let prepared = host.prepared else { check(false, "expected a current projection"); return }
        var sources: [CoreStreamSourceGroup] = []
        let ordered = groups.sorted {
            (host.sourcePanelOrder.firstIndex(of: $0.id) ?? Int.max) <
                (host.sourcePanelOrder.firstIndex(of: $1.id) ?? Int.max)
        }
        let eligible = ordered.map { group in
            group.streams.filter {
                EpisodePlaybackIdentity.resolvedEpisodeMediaURL(isUsenet: $0.isUsenet, resolvedURL: nil,
                    fallbackURL: $0.playableURL(isEpisode: host.isEpisodePlaybackContext)) != nil ||
                (!host.isEpisodePlaybackContext && $0.needsMovieFile)
            }
        }
        let playable = eligible.reduce(0) { $0 + $1.count }
        let share = max(1, 60 / max(1, eligible.filter { !$0.isEmpty }.count))
        var extra = max(0, 60 - eligible.reduce(0) { $0 + min(share, $1.count) })
        var left = 60
        for (group, raw) in zip(ordered, eligible) where !raw.isEmpty && left > 0 {
            let bonus = min(extra, max(0, raw.count - share))
            extra -= bonus
            let rows: [CoreStream]
            if let language = host.sessionAudioLanguages?.first {
                let matches = raw.filter { StreamRanking.advertisesAudio($0, language: language) }
                rows = matches + raw.filter { !matches.contains($0) }
            } else { rows = raw }
            let picks = Array(rows.prefix(min(share + bonus, left)))
            sources.append(.init(id: group.id, addon: group.addon, streams: picks))
            left -= picks.count
        }
        // A hash-only movie can ask for a file. The episode panel cannot offer this as a quality switch.
        let quality = StreamRanking.resolutionOptions(groups.map { group in
            .init(id: group.id, addon: group.addon, streams: group.streams.filter {
                !host.isEpisodePlaybackContext || !$0.needsMovieFile
            })
        })
        check(host.altSourceCount == playable, "exact playable count")
        check(host.hasQualityOptions == (quality.count > 1), "quality button matches eligibility")
        check(prepared.sources == sources, "complete origin, order, file identity and stable ties")
        check(prepared.quality.count == quality.count
                && zip(prepared.quality, quality).allSatisfy { $0.label == $1.label && $0.stream == $1.stream },
              "quality winners match independent of temporary language")
    }

    static func replay() async {
        let host = PanelHost(listing(1075))
        let first = host.refresh()
        let before = host.prepared
        let start = DispatchTime.now().uptimeNanoseconds
        let opening = host.refresh()
        check(before == nil && host.prepared == nil, "navigation interleaves before a cold delivery")
        check(host.hasQualityOptions && host.altSourceCount == 3225, "fast gate for early mixed qualities")
        await host.drain()
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        let warm = (0..<7).map { _ in host.refresh() }.sorted()
        let probe = PanelProbe.current
        print("3,225 sources. Main refresh \(first) ms, cold open \(opening) ms, warm median \(warm[3]) ms.")
        print("Delivery \(elapsed) ms. Synchronous scores \(probe.mainScores), worker \(probe.workerScores), worker URLs \(probe.workerURLs).")
        check(probe.mainScores == 0 && probe.workerScores == 3225 && probe.workerURLs == 0,
              "one detached score per eligible direct row, no worker URL admission")
        check(host.deliveries == 1 && host.sourceRanking.pendingWorker == nil, "one worker shared by repeated refreshes")
        compare(host)
        let late = PanelHost(listing(40, late: true))
        late.refresh()
        await late.drain()
        check(late.hasQualityOptions, "different label in final group is discovered")
        compare(late)
        late.sessionAudioLanguages = ["fr"]
        late.refresh()
        check(late.hasQualityOptions, "session language change cannot hide an unchanged Quality button")
        await late.drain()
        compare(late)
        late.selected = .quality
        late.lastButton = .quality
        for id in ["partial-1", "partial-2"] {
            late.sourcePanelGroups.append(.init(id: id, addon: "Another", streams: late.sourcePanelGroups[0].streams))
            late.refresh()
            check(late.hasQualityOptions && late.selected == .quality && late.lastButton == .quality,
                  "a late provider cannot remove a proven Quality button before \(id) drains")
        }
        await late.drain()
        compare(late)
        late.sourcePanelGroups = [.init(id: "slot-0", addon: "Source", streams: late.sourcePanelGroups[0].streams)]
        late.refresh()
        check(!late.hasQualityOptions, "removing the second label cannot retain a stale Quality button")
        check(late.selected == .sources && late.lastButton == .sources, "a retired Quality selection falls back to Sources")
        await late.drain()
        compare(late)
        late.sourcePanelGroups = listing(26, late: true)
        late.refresh()
        await late.drain()
        late.selected = .scrub
        late.lastButton = .quality
        late.keyRevision += 1
        late.canOpenSources = false
        late.refresh()
        check(!late.hasQualityOptions && late.lastButton == .playback && late.selected == .scrub,
              "new credentials retire witnesses and repair only the unavailable button")
        await late.drain()
        compare(late)
        let many = PanelHost(listing(12, 18))
        many.refresh()
        await many.drain()
        check(many.prepared?.sources.count == 18 && many.prepared?.sources.flatMap(\.streams).count == 60,
              "all eighteen providers share the sixty visible rows")
        compare(many)
        let single = PanelHost(listing(93, 1))
        single.refresh()
        await single.drain()
        check(single.prepared?.sources.first?.streams == Array(single.sourcePanelGroups[0].streams.prefix(60)),
              "a single provider can use all sixty slots in supplied order")
        let delayed = PanelHost(Array(listing(2, 2).reversed()))
        delayed.sourcePanelOrder = ["slot-0", "slot-1"]
        delayed.refresh()
        await delayed.drain()
        check(delayed.prepared?.sources.map(\.id) == delayed.sourcePanelOrder,
              "a delayed configured provider precedes an earlier reply")
        compare(delayed)
    }

    static func instantOnly() async {
        let cached = stream("Season.1080p", fields: #""infoHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","fileIdx":4"#)
        let cold = stream("Season.1080p", fields: #""infoHash":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","fileIdx":5"#)
        var preferences = StubPrefs()
        preferences.noFiltersActive = false
        preferences.instantOnly = true
        SourcePreferences.storage.withLock { [preferences] in $0 = preferences }
        do {
            defer { SourcePreferences.storage.withLock { $0 = StubPrefs() } }
            let panel = PanelHost([.init(id: "base", addon: "Provider", streams: [cold, cached])])
            panel.manualCachedHashes = [String(repeating: "a", count: 40)]
            panel.refresh()
            await panel.drain()
            check(panel.altSourceCount == 1 && panel.prepared?.sources.first?.streams == [cached],
                  "instant-only keeps the account-confirmed row in the player without a text cache tag")
            panel.manualCachedHashes = []
            panel.refresh()
            await panel.drain()
            check(panel.altSourceCount == 0 && !panel.canChooseAlternative, "withdrawn cache evidence hides the row and its action")
        }
    }

    static func edges() async {
        let warning = stream("No streams found", fields: #""url":"https://example.invalid/warning""#)
        let diagnostic = PanelHost([.init(id: "warning", addon: "Provider", streams: [warning])])
        diagnostic.refresh()
        await diagnostic.drain()
        check(diagnostic.prepared?.sources.isEmpty == true && diagnostic.altSourceCount == 0
              && !diagnostic.canChooseAlternative, "a diagnostic URL cannot lead or count as a manual source")
        let trailer = stream("Trailer.720p", fields: #""ytId":"sample""#)
        let torrent = stream("Episode.1080p", fields: #""infoHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa""#)
        let unusable = stream("Text.2160p", fields: #""externalUrl":"https://example.invalid/unusable""#)
        let pack = stream("Season.1080p", fields: #""infoHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","fileIdx":4"#)
        let nzb = stream("Archive.720p", fields: #""nzbUrl":"https://example.invalid/x.nzb""#)
        let sources = (0..<7).map { i in
            stream("Title.2160p.\(i == 6 ? "Japanese" : "English").WEB-DL",
                   fields: #""url":"https://example.invalid/repeated","fileIdx":\#(i)"#)
        }
        let host = PanelHost([.init(id: "base1", addon: "Same", streams: [trailer, torrent, unusable, pack, nzb]),
                              .init(id: "base2", addon: "Same", streams: sources)])
        host.refresh()
        await host.drain()
        compare(host)
        check(host.prepared?.sources.first?.streams == [trailer, pack], "no episode fallback to torrent file zero")
        check(host.prepared?.quality.contains(where: { $0.stream == torrent }) == false, "no unindexed episode quality switch")
        check(host.prepared?.sources.last?.streams == sources, "duplicate URLs keep every exact occurrence and file index")
        let oldQuality = host.prepared?.quality.map(\.stream)
        host.sessionAudioLanguages = ["ja"]
        host.refresh()
        await host.drain()
        compare(host)
        check(host.prepared?.sources.last?.streams.first?.fileIdx == 6 && host.prepared?.quality.map(\.stream) == oldQuality,
              "temporary language applies to Sources only")
        host.isEpisodePlaybackContext = false
        host.refresh()
        await host.drain()
        compare(host)
        check(host.prepared?.sources.first?.streams.contains(torrent) == true && torrent.playableURL == nil,
              "movie source can ask for a file without a speculative URL")
        host.sourcePanelGroups = [.init(id: "base1", addon: "Same", streams: [unusable, nzb])]
        host.refresh()
        await host.drain()
        compare(host)
        host.sourcePanelGroups = []
        host.refresh()
        check(host.prepared == nil && !host.hasQualityOptions && host.altSourceCount == 0, "empty list retires work")
    }

    static func lifecycle() async {
        let list = listing(30)
        let host = PanelHost(list)
        EpisodeSourceOwner.available = false
        host.refresh()
        check(host.sourceRanking.pendingWorker == nil && host.altSourceCount == 0 && !host.hasQualityOptions,
              "missing source authority does not offer a permanent loading state")
        EpisodeSourceOwner.available = true
        host.refresh()
        let stale = host.sourceRanking.pendingWorker
        host.keyRevision += 1
        host.refresh()
        await stale?.value
        await host.drain()
        check(host.deliveries == 1 && host.prepared != nil, "superseded key revision cannot publish")
        host.sourcePanelGroups = list.reversed()
        check(host.prepared == nil, "same label changed order rejected immediately")
        host.refresh()
        await host.drain()
        compare(host)
        host.sourcePanelTarget = .init(titleID: "show", videoID: "episode", sourceGeneration: 2, episodeGeneration: 3)
        check(host.prepared == nil, "same episode and replacement mount require new evidence")
        host.refresh()
        EpisodeSourceOwner.generation += 1
        await host.drain()
        check(host.prepared == nil && host.deliveries == 2, "changed profile or account drops delayed results")
        check(host.clearedPanels == 1 && host.altSourceCount == 0 && !host.hasQualityOptions,
              "owner loss clears the open panel and both gates without waiting for an engine revision")
        check(host.sourceRanking.pendingWorker == nil && !host.sourceRanking.isPreparing,
              "retired completion cannot rebind the old source list to a new viewer")
        host.refresh()
        let cancelled = host.sourceRanking.pendingWorker
        let clearedBeforeLeave = host.clearedPanels
        host.sourceRanking.retire()
        await cancelled?.value
        check(host.prepared == nil && host.deliveries == 2 && host.clearedPanels == clearedBeforeLeave,
              "leave or disappearance cancels without a late UI callback")
        host.refresh()
        host.current = false
        await host.drain()
        check(host.prepared == nil, "loss of player authority before completion invalidates the result")
        let replaced = PanelHost(list)
        replaced.refresh()
        let earlier = replaced.sourceRanking.pendingWorker
        replaced.sourcePanelGroups = list.reversed()
        await earlier?.value
        await replaced.drain()
        check(replaced.firstDisplayed == list.last?.id, "intervening group replacement never binds an earlier result")
        compare(replaced)
        EpisodeSourceOwner.generation += 1
        check(replaced.sourceRanking.ownerExpired && replaced.prepared == nil,
              "the open panel can detect an expired completed result without an engine revision")
    }

    static func focus() {
        var short = TVSourcePanelPolicy.Reading(id: "short", index: 4, height: 160, viewport: 800)
        check(short.anchor == 0.5 && !short.advance(1, for: "short"),
              "a short card centers and leaves Up and Down to the source list")
        var tall = TVSourcePanelPolicy.Reading(id: "long", index: 5, height: 2300, viewport: 800)
        check(tall.anchor == 0 && !tall.advance(-1, for: "long") && !tall.advance(1, for: "other"),
              "open at the title, allow preceding choices, never page a stale source")
        var pages = 0
        while pages < 10 {
            let before = tall.anchor
            guard tall.advance(1, for: "long") else { break }
            check(tall.anchor > before && (tall.anchor - before) * 1500 < 800,
                  "each page overlaps the last so every line is readable")
            pages += 1
        }
        check(pages == 3 && tall.anchor == 1 && !tall.advance(1, for: "long"),
              "the last line is reachable and the next Down leaves the card")
        for _ in 0..<pages { _ = tall.advance(-1, for: "long") }
        check(tall.anchor == 0 && !tall.advance(-1, for: "long"), "Up reaches the title and exits the card")
        var f = TVPlayerSourceRanking.Focus()
        f.open(preparing: true, preferredID: nil)
        check(f.refresh(previousID: "quality.close", preparing: false, wasPreparing: true, selectedID: "4K") == "4K",
              "cold opening seeds the selected option")
        f.open(preparing: true, preferredID: nil)
        check(f.refresh(previousID: "audio", preparing: false, wasPreparing: true, selectedID: nil) == nil,
              "unmatched current stream uses the first available choice when quality arrived late")
        f.open(preparing: true, preferredID: "audio")
        check(f.refresh(previousID: "audio", preparing: false, wasPreparing: true, selectedID: "4K") == "audio",
              "session language restores Audio")
        _ = f.refresh(previousID: "source3", preparing: true, wasPreparing: false, selectedID: nil)
        check(f.refresh(previousID: "audio", preparing: false, wasPreparing: true, selectedID: "4K") == "source3",
              "preserve focus through partial refresh")
        f.open(preparing: true, preferredID: nil)
        f.clear()
        check(f.refresh(previousID: "audio", preparing: false, wasPreparing: true, selectedID: "4K") == "audio",
              "explicit D-pad or VoiceOver move wins")
    }

    static func recovery() async {
        let dead = stream("Show.S02E02", fields: #""url":"https://example.invalid/dead""#)
        let other = stream("Show.S02E02", fields: #""url":"https://example.invalid/other""#)
        let host = PanelHost([.init(id: "slot", addon: "Source", streams: [dead])])
        host.curURL = URL(string: "https://example.invalid/dead")
        check(!host.canChooseAlternative, "the dead current URL alone is not another source")
        host.sourcePanelGroups = [.init(id: "slot", addon: "Source", streams: [dead, other])]
        check(host.canChooseAlternative, "a distinct playable row is an alternative")
        host.exhaustedURLs = [URL(string: "https://example.invalid/other")!]
        check(!host.canChooseAlternative, "exhausted rows do not block a fresh lookup for this episode")

        typealias Action = TVSourcePanelPolicy.FailureAction
        check(Action.primary(failedEpisode: true, exhausted: true, hasGroups: true).options == [.leave, .retry],
              "a failed episode without an exact destination permits exit or retry")
        check(Action.episodeSources.options == [.episodeSources, .retry, .back]
              && Action.episodeSources.id != Action.sources.id,
              "TV Select and accessibility can open the incoming episode without sharing the old picker identity")
        check(Action.primary(failedEpisode: false, exhausted: true, hasGroups: true).options == [.refind, .retry, .back],
              "an exhausted list offers a new search")
        check(Action.primary(failedEpisode: false, exhausted: false, hasGroups: true).options == [.sources, .retry, .back],
              "a selectable replacement exposes the same choices to VoiceOver and the remote")
        check(Action.primary(failedEpisode: false, exhausted: false, hasGroups: false).options == [.retry, .back],
              "an empty list without re-find does not advertise a picker")
        check(Action.back.options == [.back] && Action.sources.id != Action.refind.id,
              "a search exposes only Back and an old source action cannot activate a new search")

        // Simulate a resolver which finishes despite cancellation. Retire its exact task even
        // when the user immediately reopens the same panel for the same title.
        var mounted = [Int]()
        let (starts, signal) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let first = Task { @MainActor in
            await withCheckedContinuation { _ = signal.yield($0) }
            if !Task.isCancelled { mounted.append(1) }
        }
        var iterator = starts.makeAsyncIterator()
        guard let resolve = await iterator.next() else { check(false, "missing pending choice"); return }
        signal.finish()
        let episode = Task { @MainActor in await Task.yield() }
        var pending: Task<Void, Never>? = first
        check(!TVSourcePanelPolicy.cancelSelection(&pending, episode: episode)
              && pending == nil && first.isCancelled && !episode.isCancelled,
              "closing a choice leaves unrelated episode work alone")
        pending = episode
        check(TVSourcePanelPolicy.cancelSelection(&pending, episode: episode) && episode.isCancelled,
              "cancelling the replacement that took over an episode must settle that exact pending advance")
        check(!TVSourcePanelPolicy.cancelSelection(&pending, episode: episode),
              "a repeated close cannot settle an episode twice")
        let second = Task { @MainActor in mounted.append(2) }
        resolve.resume()
        await first.value
        await second.value
        check(mounted == [2], "only the successor can mount after a cancelled request returns")
    }

    static func main() async {
        await recovery()
        await replay()
        await edges()
        await instantOnly()
        await lifecycle()
        focus()
        print("TV source panel tests \(checks - failures) passed, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
