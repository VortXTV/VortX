import Foundation

@main
enum SourceQuickFilterTests {
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        if !value() { fatalError(message) }
    }
    static func stream(_ fields: [String: Any]) -> CoreStream {
        try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: fields))
    }
    static func main() {
        sourceResultWindows()
        compareIndexedRoutes()
        waitingFilters()
        let unlabelled = stream(["url": "https://example.invalid/plain", "name": "Unknown"])
        let advertisedCache = stream(["url": "https://example.invalid/cached", "name": "Cached ⚡"])
        let first = stream(["infoHash": "ABC", "name": "same", "behaviorHints": ["filename": "DV HEVC"]])
        let second = stream(["infoHash": "ABC", "name": "same", "behaviorHints": ["filename": "HDR10 H.264"]])
        let usenet = stream(["nzbUrl": "https://example.invalid/a.nzb", "name": "USENET",
                             "behaviorHints": ["filename": "HDR10+ AV1"]])
        let invalid = stream(["nzbUrl": "https://user:secret@example.invalid/a.nzb", "name": "Invalid descriptor"])
        let rows = [unlabelled, advertisedCache, first, second, usenet, invalid]
        let groups = [CoreStreamSourceGroup(id: "one", addon: "One", streams: rows),
                      CoreStreamSourceGroup(id: "two", addon: "Two", streams: [first])]
        let original = groups
        // The existing parser is source-contracted, not mirrored here. These are explicit reported-tag
        // inputs to the actual new index/mapping/projection implementation.
        var tagCalls = 0
        let index = SourceQuickFilterPolicy.Index(groups: groups) { stream in
            tagCalls += 1
            return stream.behaviorHints?.filename?.components(separatedBy: " ") ?? []
        }
        expect(tagCalls == 7, "tag facts built once per input occurrence")
        let all = index.project(.init(), cachedHashes: [], cachedUsenetURLs: [])
        expect(all.map(\.group) == original, "inactive filter preserves complete groups and order")
        expect(all[0].rows.allSatisfy { $0.groupID == "one" } && all[1].rows.allSatisfy { $0.groupID == "two" },
               "flattenable production rows retain the exact configured group identity")
        let sameName = SourceQuickFilterPolicy.Index(groups: [
            .init(id: "configured-a", addon: "AIOStreams", streams: [first]),
            .init(id: "configured-b", addon: "AIOStreams", streams: [first])
        ], reportedTags: { _ in [] })
        expect(sameName.groups.map { $0.rows[0].groupID } == ["configured-a", "configured-b"]
                   && sameName.groups[0].rows[0].id != sameName.groups[1].rows[0].id,
               "identical rows and names in two configurations retain distinct origins and row identities")
        expect(Set(all.flatMap(\.rows).map(\.id)).count == 7, "duplicate IDs are unique across occurrences and add-ons")
        expect(first.id == second.id, "fixture exercises actual duplicate stream identity")
        let secondID = all[0].rows[3].id
        let hdr = index.project(.init(range: .hdr10), cachedHashes: [], cachedUsenetURLs: [])
        expect(hdr.count == 1 && hdr[0].rows.count == 1 && hdr[0].rows[0].stream == second, "range selects exact original record")
        expect(hdr[0].rows[0].id == secondID, "filtering earlier duplicate does not retarget the retained row")
        let reversed = SourceQuickFilterPolicy.Index(groups: [
            .init(id: "one", addon: "One", streams: [second, first, unlabelled, advertisedCache, usenet, invalid]), groups[1]
        ], previous: index, reportedTags: { $0.behaviorHints?.filename?.components(separatedBy: " ") ?? [] })
        expect(reversed.groups[0].rows[0].id == secondID && reversed.groups[0].rows[1].id == all[0].rows[2].id,
               "rank reversal preserves full-record identities despite identical legacy IDs")
        expect(reversed.groups[1].rows[0].id == all[1].rows[0].id,
               "same stream in another add-on keeps its own row identity")
        let fileOne = stream(["infoHash": "ABC", "name": "same", "fileIdx": 1,
                              "behaviorHints": ["proxyHeaders": ["request": ["X-Test": "one"]]]])
        let fileTwo = stream(["infoHash": "ABC", "name": "same", "fileIdx": 2,
                              "behaviorHints": ["proxyHeaders": ["request": ["X-Test": "two"]]]])
        expect(fileOne.id == fileTwo.id, "fixture covers transport-distinct legacy duplicate IDs")
        let transports = SourceQuickFilterPolicy.Index(groups: [.init(id: "files", addon: "Files", streams: [fileOne, fileTwo, fileOne])], reportedTags: { _ in [] })
        let swapped = SourceQuickFilterPolicy.Index(groups: [.init(id: "files", addon: "Files", streams: [fileTwo, fileOne, fileOne])], previous: transports, reportedTags: { _ in [] })
        expect(swapped.groups[0].rows[0].id == transports.groups[0].rows[1].id &&
               swapped.groups[0].rows[1].id == transports.groups[0].rows[0].id &&
               swapped.groups[0].rows[2].id == transports.groups[0].rows[2].id,
               "file/header variants and truly identical occurrences preserve distinct stable IDs")
        let duplicateCount = 2_048
        let identicalGroup = CoreStreamSourceGroup(id: "identical", addon: "Identical", streams: Array(repeating: first, count: duplicateCount))
        var duplicateTagCalls = 0
        let identical = SourceQuickFilterPolicy.Index(groups: [identicalGroup]) { _ in duplicateTagCalls += 1; return [] }
        let identicalRebuild = SourceQuickFilterPolicy.Index(groups: [identicalGroup], previous: identical) { _ in duplicateTagCalls += 1; return [] }
        expect(duplicateTagCalls == duplicateCount * 2 && identicalRebuild.groups[0].rows.map(\.id) == identical.groups[0].rows.map(\.id),
               "large identical bucket reuses every ID with one fact extraction per row per rebuild")
        expect(Set(identicalRebuild.groups[0].rows.map(\.id)).count == duplicateCount, "identical records still have distinct row IDs")
        let unknown = index.project(.init(range: .unknown, codec: .unknown), cachedHashes: [], cachedUsenetURLs: [])
        expect(unknown[0].group.streams == [unlabelled, advertisedCache, invalid], "unknown remains explicitly reachable")
        expect(index.project(.init(confirmedCacheOnly: true), cachedHashes: [], cachedUsenetURLs: []).isEmpty,
               "addon cache text and direct URL are not confirmation")
        let confirmed = index.project(.init(confirmedCacheOnly: true), cachedHashes: ["abc"],
                                      cachedUsenetURLs: ["https://example.invalid/a.nzb"])
        expect(confirmed[0].group.streams == [first, second, usenet] && confirmed[1].group.streams == [first],
               "confirmed normalized hash and validated NZB matches preserve order and groups")
        expect(index.project(.init(confirmedCacheOnly: true), cachedHashes: [],
                             cachedUsenetURLs: ["https://user:secret@example.invalid/a.nzb"]).isEmpty,
               "unsafe NZB descriptor is never cache proof")
        let intersection = index.project(.init(confirmedCacheOnly: true, range: .hdr10Plus, codec: .av1),
                                         cachedHashes: [], cachedUsenetURLs: ["https://example.invalid/a.nzb"])
        expect(intersection.first?.group.streams == [usenet], "facets intersect")
        expect(index.project(.init(range: .dv, codec: .av1), cachedHashes: [], cachedUsenetURLs: []).isEmpty,
               "incompatible facets yield an explicit empty projection")
        expect(index.project(.init(), cachedHashes: [], cachedUsenetURLs: []).map(\.group) == original,
               "reset restores every source without changing saved fields or rank")
        expect(groups == original && tagCalls == 7, "projection does not mutate inputs or reparse reported tags")
        let layered = SourceQuickFilterPolicy.Index(groups: [groups[1]], reportedTags: { _ in ["DV", "HDR10", "HEVC"] })
        expect(!layered.project(.init(range: .dv), cachedHashes: [], cachedUsenetURLs: []).isEmpty &&
               !layered.project(.init(range: .hdr10), cachedHashes: [], cachedUsenetURLs: []).isEmpty,
               "layered reported formats remain additive")
        // Exercise the SAME Session used by SourceListModel. No fabricated bridge/registry exists:
        // a registry-only rebind leaves output identity/signature unchanged and runs no install.
        var session = SourceQuickFilterPolicy.Session()
        session.install(index, resetSelection: true, cachedHashes: ["abc"], cachedUsenetURLs: [])
        expect(session.displayed(scopeIsCurrent: true, cacheIsCurrent: false) == all,
               "All remains available without any navigation receipt or current cache evidence")
        expect(session.displayed(scopeIsCurrent: true, cacheIsCurrent: false) == all,
               "unchanged-signature registry-only rebind requires no rebuild or recapture for All")
        session.select(.init(confirmedCacheOnly: true), cachedHashes: ["abc"], cachedUsenetURLs: [])
        expect(!session.displayed(scopeIsCurrent: true, cacheIsCurrent: true).isEmpty,
               "current successful cache facts populate Confirmed")
        expect(session.displayed(scopeIsCurrent: true, cacheIsCurrent: false).isEmpty,
               "credential change without publication or rebuild immediately hides old Confirmed proof")
        session.refresh(cachedHashes: [], cachedUsenetURLs: [])
        expect(session.displayed(scopeIsCurrent: true, cacheIsCurrent: true).isEmpty,
               "queued old cache publication read with current empty snapshot cannot restore proof")
        session.select(.init(), cachedHashes: [], cachedUsenetURLs: [])
        expect(session.displayed(scopeIsCurrent: true, cacheIsCurrent: false) == all,
               "Reset after credential invalidation restores All, not a blank list")
        expect(session.displayed(scopeIsCurrent: false, cacheIsCurrent: true).isEmpty,
               "changed source output identity cannot expose the old projection")
        session.select(.init(range: .dv), cachedHashes: [], cachedUsenetURLs: [])
        session.install(reversed, resetSelection: false, cachedHashes: [], cachedUsenetURLs: [])
        expect(session.selection.range == .dv && session.groups[0].rows[0].id == all[0].rows[2].id,
               "same-scope rank rebuild preserves selection and logical row identity")
        session.install(index, resetSelection: true, cachedHashes: [], cachedUsenetURLs: [])
        expect(!session.selection.isActive && session.groups == all, "new source/profile/cache scope resets filters")
        session.manualBest = true
        session.invalidate(preservingOrder: true)
        expect(session.manualBest && session.groups.isEmpty && session.index.groups.isEmpty,
               "same-title retirement keeps only the requested Best sort")
        session.install(index, resetSelection: true, cachedHashes: [], cachedUsenetURLs: [])
        expect(session.manualBest && session.groups == all,
               "the next admitted snapshot still honors a same-title explicit sort")
        session.invalidate()
        expect(!session.manualBest, "a different title starts in add-on order")
        session.refresh(cachedHashes: ["abc"], cachedUsenetURLs: [])
        expect(session.displayed(scopeIsCurrent: true, cacheIsCurrent: true).isEmpty,
               "late cache event after source retirement cannot resurrect rows")
        // Search is one more list filter over the same rows: exact records, ids and order, no reparse.
        let searched = index.project(.init(search: .init("HDR10")), cachedHashes: [], cachedUsenetURLs: [])
        expect(searched.count == 1 && searched[0].rows.map(\.id) == [all[0].rows[3].id, all[0].rows[4].id]
                   && searched[0].group.streams == [second, usenet],
               "search keeps the exact retained records, their row identities and their order")
        let byAddon = index.project(.init(search: .init("two")), cachedHashes: [], cachedUsenetURLs: [])
        expect(byAddon.map(\.id) == ["two"] && byAddon[0].rows[0].id == all[1].rows[0].id, "add-on name is searchable")
        let combined = index.project(.init(range: .dv, search: .init("SAME")), cachedHashes: [], cachedUsenetURLs: [])
        expect(combined.map(\.id) == ["one", "two"] && combined.allSatisfy { $0.group.streams == [first] },
               "search intersects the chips")
        expect(index.project(.init(search: .init("same")), cachedHashes: [], cachedUsenetURLs: [])[0].group.streams == [first, second],
               "search preserves ranked order")
        expect(index.project(.init(search: .init("  -  ")), cachedHashes: [], cachedUsenetURLs: []).map(\.group) == original,
               "punctuation alone is no search")
        expect(index.project(.init(search: .init("hevc av1")), cachedHashes: [], cachedUsenetURLs: []).isEmpty,
               "every term must match one row")
        expect(tagCalls == 7, "searching never reparses reported tags")
        var searchSession = SourceQuickFilterPolicy.Session()
        searchSession.install(index, resetSelection: true, cachedHashes: [], cachedUsenetURLs: [])
        searchSession.select(.init(codec: .hevc, search: .init("same")), cachedHashes: [], cachedUsenetURLs: [])
        searchSession.install(reversed, resetSelection: false, cachedHashes: [], cachedUsenetURLs: [])
        expect(searchSession.selection.search == .init("same"), "a same-title rebuild keeps the typed search")
        searchSession.install(index, resetSelection: true, restoring: searchSession.selection, cachedHashes: [], cachedUsenetURLs: [])
        expect(searchSession.selection == .init(codec: .hevc), "a new title restores remembered chips but never the search")
        searchWordsAreBuiltOnlyOnceASearchIsTyped(groups: groups, extra: unlabelled)
        expect(!TVDetailSourceColumnFocusPolicy.filterBarOwnsUpEscape(groupsCount: 1), "legacy single-group focus unchanged")
        expect(TVDetailSourceColumnFocusPolicy.filterBarOwnsUpEscape(groupsCount: 1, hasQuickFilters: true),
               "quick filters own the single-group top boundary")
        expect(!TVDetailSourceColumnFocusPolicy.sourceRowOwnsUpEscape(at: 0, groupsCount: 1, hasQuickFilters: true),
               "first source row reaches its filter bar with native Up")
        expect(!TVDetailSourceColumnFocusPolicy.sourceRowOwnsUpEscape(at: 3, groupsCount: 2, hasQuickFilters: true),
               "deeper source rows retain native Up")
        print("Source quick-filter production policy and focus tests PASS")
    }

    private static func waitingFilters() {
        let hash = String(repeating: "a1", count: 20)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var measured = stream(["infoHash": hash])
        let unmeasured = measured
        measured.waitingObservedAt = now
        measured.waitingSeeders = 2
        measured.waitingAgeSeconds = 7 * 86_400
        let group = CoreStreamSourceGroup(id: "one", addon: "One", streams: [measured, unmeasured])
        let index = SourceQuickFilterPolicy.Index(groups: [group]) { _ in [] }
        var filter = SourceQuickFilterPolicy.Selection()
        filter.swarm.minSeeds = 5
        expect(index.nextWaitingExpiry(now: now) == now.addingTimeInterval(120),
               "a response batch shares an expiry without refreshing the provider")
        expect(index.nextWaitingExpiry(now: now.addingTimeInterval(120)) == nil,
               "past measurements cannot keep an expiry timer alive")
        func visible(_ seconds: TimeInterval, cache: Set<String> = []) -> [CoreStream] {
            index.project(filter, cachedHashes: cache, cachedUsenetURLs: [], now: now.addingTimeInterval(seconds))
                .flatMap(\.group.streams)
        }
        expect(visible(119) == [unmeasured], "same hash does not lend another row a reading")
        expect(visible(120) == group.streams && visible(-1) == group.streams, "stale and future readings never exclude")
        expect(visible(0, cache: [hash]) == group.streams, "an account hit retires the waiting filter")
        expect(filter.pills == .init(), "age and seed limits are list-only")
        filter.swarm.minSeeds = 2
        filter.swarm.maxDays = 7
        expect(visible(0) == group.streams, "both limits include the exact boundary")
        filter.swarm.maxDays = 1
        expect(visible(0) == [unmeasured], "age narrows only measured waiting torrents")
    }

    private static func compareIndexedRoutes() {
        let hash = String(repeating: "ab", count: 20)
        func row(_ extra: [String: Any] = [:]) -> CoreStream {
            stream((["infoHash": hash, "fileIdx": 0, "name": "1080p", "description": "AV1"] as [String: Any])
                .merging(extra) { _, replacement in replacement })
        }
        let a = row(), b = row(["infoHash": hash.uppercased()])
        let conflicts = [row(["fileIdx": 1]), row(["name": "720p"]), row(["description": "French"]),
                         row(["url": "https://example.invalid/a"]), row(["infoHash": String(repeating: "0", count: 40)])]
        let groups = [CoreStreamSourceGroup(id: "one", addon: "One", streams: [a]),
                      CoreStreamSourceGroup(id: "two", addon: "Two", streams: conflicts + [b])]
        let index = SourceQuickFilterPolicy.Index(groups: groups) { _ in [] }
        let choices = SourceQuickFilterPolicy.comparisons(in: index.groups)
        expect(choices.count == 1 && choices[0].ids.count == 2, "same hash and declared index across two installations")
        let many = (0..<1_000).map { row(["fileIdx": $0]) }
        let indexed = SourceQuickFilterPolicy.Index(groups: [
            CoreStreamSourceGroup(id: "one", addon: "One", streams: many),
            CoreStreamSourceGroup(id: "two", addon: "Two", streams: many)
        ]) { _ in [] }
        let chooser = SourceQuickFilterPolicy.ComparisonPages(groups: indexed.groups)
        let pages = (0...chooser.lastPage).map { chooser.page($0) }
        expect(pages.allSatisfy { !$0.isEmpty && $0.count <= 12 }, "no eager menu with a thousand choices")
        expect(pages.flatMap { $0 }.map(\.first) == indexed.groups[0].rows.map(\.id), "every file remains reachable in order")
        expect(chooser.page(-1).isEmpty && chooser.page(Int.max).isEmpty, "bad page cannot select a file")
        let selection = SourceQuickFilterPolicy.Selection(comparison: choices[0])
        let result = index.project(selection, cachedHashes: [], cachedUsenetURLs: [])
        expect(result.map(\.group.streams) == [[a], [b]], "compare preserves exact row facts and routes")
        expect(index.project(selection.searching("two"), cachedHashes: [], cachedUsenetURLs: []).map(\.id) == ["two"],
               "comparison never bypasses the search")
        expect(selection.pills == .init(), "a comparison is transient")
        expect(SourceQuickFilterPolicy.comparisons(in: [index.groups[0], index.groups[0]]).isEmpty,
               "one installation alone does not imply another route")
        expect(index.project(.init(), cachedHashes: [], cachedUsenetURLs: []).map(\.group) == groups, "all routes return unchanged")
    }

    private static func sourceResultWindows() {
        var window = SourceResultWindow()
        let mixed: [(id: String, count: Int?)] = [("a", 112), ("b", 1_600), ("c", 2), ("d", nil)]
        expect(window.takes(mixed, limit: 100) == [65, 33, 2, nil], "small and collapsed groups share the initial page")
        window.showMore(id: "a", shown: 65, total: 112, step: 100)
        expect(window.takes(mixed, limit: 100) == [112, 33, 2, nil], "all 112 results without moving a sibling")
        window.showMore(id: "b", shown: 33, total: 1_600, step: 100)
        expect(window.takes(mixed, limit: 100) == [112, 133, 2, nil], "only the tapped add-on gains another page")
        expect(window.takes([("b", 1_600), ("a", 112), ("late", 500)], limit: 100) == [133, 112, 33],
               "late arrivals and reorder retain each expanded floor")
        expect(window.takes([("b", 6), ("a", nil)], limit: 100) == [6, nil], "respect filtered and collapsed counts")
        expect(window.takes([("b", 1_600)], limit: 100) == [133], "one add-on never loses a requested page")
        expect(SourceResultWindow().takes([("a", 112), ("b", 112)], limit: 100) == [50, 50], "a new window starts fresh")
        let many = (0..<105).map { (String($0), Optional(400)) }
        expect(window.takes(many, limit: 100).compactMap { $0 }.reduce(0, +) == 100, "initial row cap with more groups than rows")
        window.showMore(id: "104", shown: 0, total: 400, step: 100)
        expect(window.takes(many, limit: 100)[104] == 100, "a header beyond the first page can be opened")
        window.showAcross([("a", 112, 112), ("b", 133, 1_600), ("late", 33, 500)], step: 100)
        expect(window.takes([("a", 112), ("b", 1_600), ("late", 500)], limit: 100) == [112, 183, 83],
               "shared button adds exactly one page of unshown results after targeted expansion")
        struct SortedRow { let id: String; let rank: Int }
        let mixedSort = ["a", "b", "c", "c", "a", "c", "b", "a"].enumerated().map {
            SortedRow(id: $0.element, rank: $0.offset)
        }
        var sorted = SourceResultWindow()
        sorted.showMore(id: "a", shown: 1, total: 3, step: 100)
        let extra = sorted.sortedRows(mixedSort, limit: 2, id: \.id)
        expect(extra.rows.map(\.rank) == [0, 1, 4, 7] && extra.counts == ["a": 3, "b": 1],
               "TV preserves global order without expanding other add-ons")
        sorted.showMore(id: "c", shown: 0, total: 3, step: 100)
        expect(sorted.sortedRows(mixedSort, limit: 2, id: \.id).rows.map(\.rank) == [0, 1, 2, 3, 4, 5, 7],
               "TV makes fully hidden groups reachable in global order")
        print("PASS source windows for 112 results, late arrivals, filtering, targeted expansion and TV sorting")
    }

    /// Counts the search label reads, which happen only while a row's search words are built.
    final class LabelReads: @unchecked Sendable {
        private let lock = NSLock()
        private var reads = 0
        var count: Int { lock.withLock { reads } }
        func label(_ stream: CoreStream) -> String {
            lock.withLock { reads += 1 }
            return stream.behaviorHints?.filename?.contains("DV") == true ? "4K" : "Other"
        }
    }

    /// The rank rebuild runs on every source that arrives, so it builds no search words while nobody searches.
    /// The words are built once per list, the first time a search is typed, and a rebuild keeps the words of
    /// every row it keeps (the same Android case: "search words are built once per snapshot and only once a
    /// search is typed").
    static func searchWordsAreBuiltOnlyOnceASearchIsTyped(groups: [CoreStreamSourceGroup], extra: CoreStream) {
        let reads = LabelReads()
        let rowCount = groups.reduce(0) { $0 + $1.streams.count }
        let tags: (CoreStream) -> [String] = { $0.behaviorHints?.filename?.components(separatedBy: " ") ?? [] }
        let index = SourceQuickFilterPolicy.Index(groups: groups, reportedTags: tags,
                                                  searchLabel: { reads.label($0) })
        expect(reads.count == 0, "a rank rebuild builds no search words while nobody searches")
        _ = index.project(.init(confirmedCacheOnly: true, range: .dv, codec: .hevc), cachedHashes: ["abc"], cachedUsenetURLs: [])
        _ = index.project(.init(), cachedHashes: [], cachedUsenetURLs: [])
        expect(reads.count == 0, "the chips and Reset never build search words")
        let fourK = index.project(.init(search: .init("4k")), cachedHashes: [], cachedUsenetURLs: [])
        expect(reads.count == rowCount, "the first typed search builds each row's words once")
        expect(fourK.map(\.id) == ["one", "two"] && fourK.allSatisfy { $0.rows.allSatisfy { $0.stream.behaviorHints?.filename == "DV HEVC" } },
               "words built late still hold the quality label and the reported tags")
        _ = index.project(.init(search: .init("hevc")), cachedHashes: [], cachedUsenetURLs: [])
        _ = index.project(.init(range: .hdr10, search: .init("same")), cachedHashes: [], cachedUsenetURLs: [])
        expect(reads.count == rowCount, "every later keystroke reads the words already built")

        // Sources keep arriving while a search is typed: a rebuild keeps the words of every row it keeps and
        // builds only the new row's words, also when the list in between was never searched.
        let grown = groups.map { group in
            group.id == "two" ? CoreStreamSourceGroup(id: "two", addon: "Two", streams: group.streams + [extra]) : group
        }
        let rebuilt = SourceQuickFilterPolicy.Index(groups: grown, previous: index, reportedTags: tags,
                                                    searchLabel: { reads.label($0) })
        let unsearched = SourceQuickFilterPolicy.Index(groups: grown, previous: rebuilt, reportedTags: tags,
                                                       searchLabel: { reads.label($0) })
        let searchedAgain = SourceQuickFilterPolicy.Index(groups: grown, previous: unsearched, reportedTags: tags,
                                                          searchLabel: { reads.label($0) })
        expect(reads.count == rowCount, "a rebuild builds no words of its own")
        let plain = searchedAgain.project(.init(search: .init("unknown")), cachedHashes: [], cachedUsenetURLs: [])
        expect(reads.count == rowCount + 1, "a rebuild during a search builds only the new row's words")
        expect(plain.map(\.id) == ["one", "two"] && plain.allSatisfy { $0.group.streams == [extra] },
               "the new row is searchable and the kept rows still match")
        let freshAfterTitle = SourceQuickFilterPolicy.Index(groups: grown, reportedTags: tags, searchLabel: { reads.label($0) })
        _ = freshAfterTitle.project(.init(search: .init("same")), cachedHashes: [], cachedUsenetURLs: [])
        expect(reads.count == rowCount * 2 + 2, "a new title or profile starts its words afresh")

        // While a search is typed the rank rebuild builds the words off the main actor, ahead of the projection.
        let prepared = SourceQuickFilterPolicy.Index(groups: groups, reportedTags: tags, searchLabel: { reads.label($0) })
        prepared.prepareSearch()
        let before = reads.count
        expect(before == rowCount * 3 + 2, "prepareSearch builds every row's words once")
        prepared.prepareSearch()
        var session = SourceQuickFilterPolicy.Session()
        session.install(prepared, resetSelection: true, cachedHashes: [], cachedUsenetURLs: [])
        session.select(.init(search: .init("dolby vision")), cachedHashes: [], cachedUsenetURLs: [])
        expect(reads.count == before && session.groups.map(\.id) == ["one", "two"],
               "a prepared list answers the search without building again")
    }
}
