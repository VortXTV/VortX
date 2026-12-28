// Run via scripts/test-apple-source-choice.sh. The runner inserts both actual page planners and the
// production index construction. Timing begins after ranking, before filtering, and ends at the first
// page with a playable direct URL and its real visible facts. No attempted playback or network access.
private extension ProductionSourceList {
    func tvRows() -> [SourceRow] { sourceDisplay(sourceRows).rows }
}

private final class TagProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let hold = DispatchSemaphore(value: 0)
    private var calls = 0
    var count: Int { lock.withLock { calls } }
    func release() { hold.signal() }
    func tags(_ stream: CoreStream) -> [String] {
        let first = lock.withLock { calls += 1; return calls == 1 }
        // A regression delays one pass by at most 80 ms. No elapsed-time threshold decides pass/fail.
        if first { _ = hold.wait(timeout: .now() + .milliseconds(80)) }
        return StreamRanking.flavorTags(stream)
    }
}

// The runner inserts SourceListModel's actual install, select, task and completion methods.
// Only title, profile, persisted chips and the cache producer are controlled.
import Combine
@MainActor private final class FixtureViewer { var activeID: UUID? = UUID() }
@MainActor private extension ProfileStore { static let shared = FixtureViewer() }
@MainActor private final class CredentialScopeRegistry {
    typealias Capture = UUID
    static let shared = CredentialScopeRegistry()
    var current = UUID()
    func isCurrent(_ capture: Capture) -> Bool { capture == current }
}
@MainActor private final class FixtureCache {
    var hashes: Set<String> = []
    var confirmedCacheSnapshot: (capture: UUID, hashes: Set<String>, usenetURLs: Set<String>) {
        (CredentialScopeRegistry.shared.current, hashes, [])
    }
}
@MainActor private enum SourceQuickFilterMemory {
    static var saved = SourceQuickFilterPolicy.Selection()
    static func remember(_ selection: SourceQuickFilterPolicy.Selection, profile: UUID?) {}
    static func restored(profile: UUID?) -> SourceQuickFilterPolicy.Selection { saved }
}
@MainActor private final class Lifecycle {
    typealias OutputIdentity = Int
    var debridCache: FixtureCache? = FixtureCache()
    var context = 1
    var publishedIdentity: OutputIdentity? = 1
    func outputIdentity(for context: Int) -> OutputIdentity { context }
    func pageIdentity(for context: Int) -> Int { context }
    enum Settlement { case waiting }
    var publishedSettlement = Settlement.waiting
    var pendingSignature: Int?
    var publishedSignature: Int? = 1
    private(set) var publishedTiers: [String] = []
    private(set) var publishedResolutionOptions: [(label: String, stream: CoreStream)] = []
    func scoreMenu(_ stream: CoreStream) -> Task<Void, Never> {
        let page = context
        let capture = CredentialScopeRegistry.shared.current
        prepareQualityMenu(tiers: ["4K"], options: {
            precondition(!Thread.isMainThread)
            return [("4K", stream)]
        }, current: { [weak self] in
            self?.context == page && CredentialScopeRegistry.shared.isCurrent(capture)
        })
        return qualityWork!
    }
    let trigger = PassthroughSubject<Void, Never>()
    func resetSettlementDeadline(for identity: Int) {}
    // This timing fixture exercises the default, unchanged display order.
    func applyingIndexerOrder(to groups: [SourceQuickFilterPolicy.Group]) -> [SourceQuickFilterPolicy.Group] { groups }
    // PRODUCTION_LIFECYCLE
    func capture(for ctx: Int) -> (SourceQuickFilterPolicy.Index, Bool, Bool) {
        // PRODUCTION_CAPTURE
        return (previousQuickFilterIndex, quickFilterSearchTyped, includeReportedTags)
    }
    func install(_ input: SourceQuickFilterPolicy.Index) { installQuickFilterIndex(input) }
    func lateProof(_ hash: String) {
        debridCache?.hashes = [hash]
        projectQuickFilters()
    }
    func drain() async {
        for _ in 0..<3 {
            guard let work = quickFilterWork else { break }
            await work.value
        }
    }
}

@main @MainActor private enum FirstSourceChoice {
    typealias Policy = SourceQuickFilterPolicy
    static var checks = 0
    static var failures = 0
    static func check(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition { failures += 1; print("FAIL \(message)") }
    }
    static func testQualityMenu(_ stream: CoreStream) async {
        let current = Lifecycle()
        let work = current.scoreMenu(stream)
        check(current.publishedTiers.isEmpty, "Quality stays hidden while choices are being scored")
        await work.value
        check(current.publishedTiers == ["4K"] && current.publishedResolutionOptions.first?.stream == stream,
              "ready menu uses this page's choices")

        let refreshed = Lifecycle()
        let retired = refreshed.scoreMenu(stream)
        refreshed.beginRefresh()
        await retired.value
        check(retired.isCancelled && refreshed.publishedTiers.isEmpty && refreshed.publishedResolutionOptions.isEmpty,
              "same-page re-find retires delayed choices")
        let newer = Lifecycle()
        let outdated = newer.scoreMenu(stream)
        newer.publishedSignature = 2
        await outdated.value
        check(newer.publishedSignature == 2 && newer.publishedTiers.isEmpty && newer.publishedResolutionOptions.isEmpty,
              "old menu cannot replace a newer source list")

        let changed = Lifecycle()
        var retries = 0
        let observation = changed.trigger.sink { retries += 1 }
        let stale = changed.scoreMenu(stream)
        changed.context += 1
        await stale.value
        changed.context -= 1
        withExtendedLifetime(observation) {
            check(retries == 1 && changed.publishedSignature == nil && changed.publishedTiers.isEmpty,
                  "a reverted change cannot suppress the retry of an incomplete menu")
        }
        let revoked = Lifecycle()
        let denied = revoked.scoreMenu(stream)
        CredentialScopeRegistry.shared.current = UUID()
        await denied.value
        check(revoked.publishedResolutionOptions.isEmpty && revoked.publishedTiers.isEmpty,
              "viewer changes discard delayed choices")
    }

    static func testManualBest(_ group: CoreStreamSourceGroup) async {
        let model = Lifecycle()
        let first = group.streams[0], wanted = group.streams[2]
        let subset = CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: [first, first, wanted])
        let index = Policy.Index(groups: [subset], includeReportedTags: false, reportedTags: { _ in [] },
                                  bestScore: { _, row in row == wanted ? 10 : 0 })
        let ids = index.groups[0].rows.map(\.id)
        model.install(index)
        check(!model.preparingQuickFilters && model.quickFilterGroups[0].rows.map(\.id) == ids,
              "Add-on does not schedule or apply a manual Best ranking")
        model.setManualBest(true)
        check(model.preparingQuickFilters, "explicit Best prepares off-main")
        await model.drain()
        let ordered = [ids[2], ids[0], ids[1]]
        check(model.quickFilterGroups.first?.rows.map(\.id) == ordered,
              "Best preserves tied duplicate occurrences")
        model.setQuickFilters(.init(search: .init("Title")))
        await model.drain()
        check(model.quickFilterGroups.first?.rows.map(\.id) == ordered,
              "preparing search does not lose an explicit Best choice")
        model.setManualBest(false)
        check(model.quickFilterGroups.first?.addonRows.map(\.id) == ids,
              "Add-on restores exact supplied rows without another request")
        model.setManualBest(true)
        check(!model.preparingQuickFilters, "the same publication reuses prepared scores")
        model.install(Policy.Index(groups: [], reportedTags: { _ in [] }))
        check(model.quickFilterGroups.isEmpty, "an earlier ranking cannot revive a removed provider")
    }

    static func testLifecycle(_ index: Policy.Index, hash: String) async {
        let model = Lifecycle()
        model.install(index)
        let first = model.quickFilterGroups[0].rows[0]
        model.setQuickFilters(.init(range: .unknown))
        check(model.preparingQuickFilters && model.quickFilterGroups.isEmpty, "pending tags cannot count as Unknown")
        model.setQuickFilters(.init(confirmedCacheOnly: true, range: .dv, search: .init("HEVC")))
        model.lateProof(hash)
        await model.drain()
        check(!model.preparingQuickFilters && model.quickFilterGroups.flatMap(\.rows).map(\.id) == index.groups.map { $0.rows[2].id },
              "search arriving during chip preparation uses most recent cache proof")
        model.setQuickFilters(.init(search: .init("Title")))
        check(!model.preparingQuickFilters && model.quickFilterGroups.first?.rows.first?.id == first.id, "subsequent search reuses exact IDs")

        let (previous, typed, parse) = model.capture(for: model.context + 1)
        check(previous.groups.isEmpty && !typed && !parse, "next episode retains no work for a retired search")
        let (same, sameTyped, sameParse) = model.capture(for: model.context)
        check(!same.groups.isEmpty && sameTyped && sameParse, "same episode keeps an active search off-main")
        model.install(index)
        model.setQuickFilters(.init(codec: .hevc))
        model.setQuickFilters(.init())
        await model.drain()
        check(model.quickFilterGroups == index.groups && !model.preparingQuickFilters, "clear cancels a scan and restores all immediately")
        model.setQuickFilters(.init(range: .dv))
        let replacement = Policy.Index(groups: [index.groups[1].group], includeReportedTags: false, reportedTags: { _ in [] })
        model.install(replacement)
        await model.drain()
        check(model.quickFilterGroups.count == 1 && model.quickFilterGroups.first?.rows.first?.id == replacement.groups[0].rows[0].id,
              "same-title replacement supersedes the old scan and retains selected range")

        model.install(index)
        model.setQuickFilters(.init(range: .dv, search: .init("HEVC")))
        model.beginRefresh()
        model.lateProof(hash)
        await model.drain()
        check(model.quickFilterGroups.isEmpty && model.preparingQuickFilters, "Re-find blocks a late scan and cache re-projection until fresh rows publish")
        let (oldIndex, stillTyped, needsTags) = model.capture(for: model.context)
        check(stillTyped && needsTags && oldIndex.matches(index), "Re-find keeps query and previously assigned IDs")
        model.install(replacement)
        await model.drain()
        check(!model.preparingQuickFilters && model.quickFilterGroups.flatMap(\.rows).first?.id == replacement.groups[0].rows[0].id,
              "fresh Re-find result uses current rows and selected search")

        for boundary in 0..<4 {
            model.install(index)
            model.setQuickFilters(.init(range: .dv))
            switch boundary {
            case 0: model.context += 1
            case 1: ProfileStore.shared.activeID = UUID()
            default:
                CredentialScopeRegistry.shared.current = UUID()
                if boundary == 3 { model.lateProof(hash) }
            }
            await model.drain()
            check(model.quickFilterGroups.isEmpty, "stale detached work cannot populate another context \(boundary)")
            check(!model.preparingQuickFilters, "retiring an old context leaves no orphaned spinner")
            model.publishedIdentity = model.context
        }
        SourceQuickFilterMemory.saved = .init(range: .dv, search: .init("never restored"))
        model.context += 1
        model.publishedIdentity = model.context
        model.install(index)
        await model.drain()
        check(!model.preparingQuickFilters && model.quickFilters == .init(range: .dv)
                && model.quickFilterGroups.first?.rows.first?.id == first.id, "remembered chips prepare real tags off-main")
        SourceQuickFilterMemory.saved = .init()
    }

    static func main() async {
        let ranked = await Task.detached {
            (0..<3).map { g -> CoreStreamSourceGroup in
                let rows: [CoreStream] = (0..<1075).map { i in
                    let tag = i.isMultiple(of: 2) ? "DV.HDR10" : "SDR"
                    let label = "Title.\(g).S01E\(i).2160p.\(tag).WEB-DL.AAC.5.1.HEVC"
                    let link = i == 2 ? #""infoHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa""# : #""url":"https://example.invalid/\#(i / 2)""#
                    let data = Data(#"{\#(link),"fileIdx":\#(i),"behaviorHints":{"filename":"\#(label).mkv"}}"#.utf8)
                    return try! JSONDecoder().decode(CoreStream.self, from: data)
                }
                return .init(id: "slot-\(g)", addon: "Source", streams: rows)
            }
        }.value
        await testQualityMenu(ranked[0].streams[0])
        await testManualBest(ranked[0])
        for iteration in 1...3 {
            let probe = TagProbe()
            let start = DispatchTime.now().uptimeNanoseconds
            let (previousQuickFilterIndex, quickFilterSearchTyped, includeReportedTags) = Lifecycle().capture(for: 1)
            let initial = await Task.detached {
                let assembled = ranked
                let addonOrder = ranked.map(\.id)
                let manualBestScore: Policy.Index.BestScore? = nil
                // PRODUCTION_INDEX
                return quickFilterIndex
            }.value
            var session = Policy.Session()
            session.install(initial, resetSelection: true, cachedHashes: [], cachedUsenetURLs: [])
            let groups = session.displayed(scopeIsCurrent: true, cacheIsCurrent: false)
            let list = ProductionSourceList(sourceRows: groups)
            let phone = list.plan().groups.flatMap(\.rows)
            let tv = list.tvRows()
            guard let first = phone.first, let other = tv.first else {
                check(false, "both initial pages present"); continue
            }
            let facts = StreamRanking.rowFacts(first.stream)
            let phoneURL = first.stream.playableURL(isEpisode: true)
            let tvURL = other.stream.playableURL(isEpisode: true)
            let end = DispatchTime.now().uptimeNanoseconds
            probe.release()
            print("trial=\(iteration) rows=3225 bulkTags=\(probe.count) readyMs=\(Double(end - start) / 1e6)")
            check(probe.count == 0, "optional full-list badge parse held up first choice")
            check(phoneURL != nil && phoneURL == tvURL && first.id == other.id, "both hosts resolve the exact first row")
            check(first.groupID == ranked[0].id && first.stream == ranked[0].streams[0], "first origin and transport")
            check(phone[1].id != first.id && phone[1].stream.fileIdx == 1 && phone[1].stream.id == first.stream.id, "duplicate transport IDs stay distinct")
            check(phone.count == 100 && tv.map(\.id) == phone.map(\.id), "equal bounded pages with stable focus IDs")
            check(groups.map(\.group) == ranked, "entire ranked result retained")
            check(facts.quality != nil && facts.pills.contains("DV") && facts.flavorTags.contains("HEVC"), "visible badge facts immediately available")
            let hash = ranked[0].streams[2].infoHash!
            let confirmed: Set<String> = [hash]
            session.refresh(cachedHashes: confirmed, cachedUsenetURLs: [])
            check(session.groups == groups, "late cache reply keeps all IDs and order")
            check(StreamRanking.rowFacts(phone[2].stream, debridCached: true).showsCached, "late cache badge displayed")
            session.select(.init(confirmedCacheOnly: true), cachedHashes: confirmed, cachedUsenetURLs: [])
            check(session.groups.map(\.rows).flatMap { $0 }.map(\.id) == groups.map { $0.rows[2].id }, "cache-only state has exact proof rows")
            check(session.displayed(scopeIsCurrent: true, cacheIsCurrent: false).isEmpty, "revoked cache evidence hidden")
            if iteration == 1 { await testLifecycle(initial, hash: hash) }
        }
        print("first choice checks=\(checks) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
