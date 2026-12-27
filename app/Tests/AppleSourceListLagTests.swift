import Foundation

// The runner inserts the actual production display methods and all three consumer
// expressions. Only state, source values and parsing counters are fixture collaborators.
// Transport hints distinguish records that deliberately share CoreStream.id.
private extension CoreStream {
    var token: String { behaviorHints!.filename! }
    var size: Double { Double(fileIdx! % 7) }
    var seeders: Int { fileIdx! % 9 - 1 }
}
@MainActor private enum StreamRanking {
    static var sizeReads: [String: Int] = [:]
    static var seederReads: [String: Int] = [:]
    static func sizeForSort(_ stream: CoreStream) -> Double {
        sizeReads[stream.token, default: 0] += 1
        return stream.size
    }
    static func seedersForSort(_ stream: CoreStream) -> Int {
        seederReads[stream.token, default: 0] += 1
        return stream.seeders
    }
    static func reset() { sizeReads = [:]; seederReads = [:] }
}

// PRODUCTION_ROWS
@MainActor private struct ProductionSourceList {
    #if PINNED_BASELINE
    var groups: [CoreStreamSourceGroup]
    var renderLimit = 100
    #else
    // Vary the initial page size to exercise the unchanged production planner at 0 and 2.
    static var sourceWindowInitial = 100
    var sourceWindow = SourceResultWindow()
    var sourceRows: [SourceQuickFilterPolicy.Group]
    var libraryOrder: CloudSourceOrder?
    var sourceSort = SourceSortPolicy.Mode.best
    let showAllSources = true
    private struct Session { let activeOrder: CloudSourceOrder? }
    private var cloudSession: Session { Session(activeOrder: libraryOrder) }
    // PRODUCTION_TV_DISPLAY
    func tvIDs() -> [UUID] { sourceDisplay(sourceRows).rows.map(\.id) }
    var renderLimit: Int {
        get { Self.sourceWindowInitial }
        set { Self.sourceWindowInitial = newValue }
    }
    #endif
    var sourceFilter: String?
    var collapsed: Set<String> = []
    var sortMode: SourceSort = .best
    // PRODUCTION_METHODS
    func plan() -> (groups: [WindowedGroup], shown: Int, expandable: Int) { windowedPlan }
}

private final class CoreBridge {
    struct StreamAddonState: Equatable {
        let name: String
        let ready: Int
        let loading: Bool
        let error: String?
    }
    var reads = 0
    var requestedIDs: [String?] = []
    let states: [StreamAddonState] = [
        .init(name: "ready", ready: 140, loading: false, error: nil),
        .init(name: "empty", ready: 0, loading: false, error: nil),
        .init(name: "failed", ready: 0, loading: false, error: "controlled failure"),
    ]
    func streamAddonStates(forStreamId id: String? = nil) -> [StreamAddonState] {
        reads += 1
        requestedIDs.append(id)
        return states
    }
}
private struct FixtureSettlement { var isSettled = false }
private struct FixtureVideo { let id: String }
private final class ProductionDiagnosticConsumers {
    let core = CoreBridge()
    var sourceList = FixtureSettlement()
    let shownVideo = FixtureVideo(id: "synthetic-episode")
    // PRODUCTION_CONSUMERS
}

@main @MainActor private enum AppleSourceListLagTests {
    static var checks = 0
    static var failures = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !condition() { failures += 1; print("FAIL \(message)") }
    }
    static func streams(_ prefix: String, count: Int) -> [CoreStream] {
        (0..<count).map { index in
            let data = Data(#"{"url":"https://example.invalid/row-\#(index / 2)","fileIdx":\#(index),"behaviorHints":{"filename":"\#(prefix)-\#(index)"}}"#.utf8)
            return try! JSONDecoder().decode(CoreStream.self, from: data)
        }
    }
    static func expected(_ streams: [CoreStream], mode: ProductionSourceList.SourceSort) -> [String] {
        switch mode {
        #if !PINNED_BASELINE
        case .addon: return streams.map(\.token)
        #endif
        case .best: return streams.map(\.token)
        case .size:
            return streams.enumerated().sorted {
                $0.element.size == $1.element.size ? $0.offset < $1.offset : $0.element.size > $1.element.size
            }.map { $0.element.token }
        case .seeders:
            return streams.enumerated().sorted {
                $0.element.seeders == $1.element.seeders ? $0.offset < $1.offset : $0.element.seeders > $1.element.seeders
            }.map { $0.element.token }
        }
    }
    static func diagnosticChecks() {
        let consumers = ProductionDiagnosticConsumers()
        let paths: [(String, (Bool) -> [CoreBridge.StreamAddonState], String?)] = [
            ("movie", consumers.movieStates, nil),
            ("live", consumers.liveStates, nil),
            ("episode", consumers.episodeStates, "synthetic-episode"),
        ]
        for (name, read, expectedID) in paths {
            for suspended in [false, true] {
                for settled in [false, true] {
                    consumers.sourceList.isSettled = settled
                    consumers.core.reads = 0
                    consumers.core.requestedIDs = []
                    let states = read(suspended)
                    let allowed = !suspended && settled
                    check(consumers.core.reads == (allowed ? 1 : 0), "\(name) diagnostic acquisition gate suspended=\(suspended) settled=\(settled)")
                    check(states == (allowed ? consumers.core.states : []), "\(name) preserves settled ready/empty/error diagnostics")
                    if allowed { check(consumers.core.requestedIDs == [expectedID], "\(name) preserves exact source request scope") }
                }
            }
        }
    }
    static func displayChecks() {
        let first = streams("first", count: 140)
        let later = streams("later", count: 1_600)
        let groups = [
            CoreStreamSourceGroup(id: "base-one", addon: "One", streams: first),
            CoreStreamSourceGroup(id: "base-two", addon: "Two", streams: later),
            CoreStreamSourceGroup(id: "base-three", addon: "Three", streams: streams("third", count: 300)),
        ]
        check(first[0].id == first[1].id && first[0] != first[1], "fixture has repeated IDs with distinct records")
        #if PINNED_BASELINE
        let identities = groups.map(\.addon)
        #else
        let identities = groups.map(\.id)
        // Distinct installs can have the same display name.
        let displays = [groups[0], groups[1], CoreStreamSourceGroup(id: identities[2], addon: groups[0].addon, streams: groups[2].streams)]
        let index = SourceQuickFilterPolicy.Index(groups: displays, reportedTags: { _ in [] })
        #endif
        for mode in ProductionSourceList.SourceSort.allCases {
            #if PINNED_BASELINE
            var list = ProductionSourceList(groups: groups, sortMode: mode)
            #else
            var list = ProductionSourceList(sourceRows: index.groups, sortMode: mode)
            let expectedRows = list.plan().groups[0].rows
            let promotedID = expectedRows.last!.id
            list.libraryOrder = CloudSourceOrder(ids: [promotedID])
            check(list.plan().groups[0].rows.map(\.id) == [promotedID] + expectedRows.dropLast().map(\.id),
                  "\(mode) library first preserves the existing order of all other rows")
            list.libraryOrder = nil
            list.sourceSort = SourceSortPolicy.Mode(key: String(describing: mode))
            let original = list.tvIDs()
            let selected = original[10]
            list.libraryOrder = CloudSourceOrder(ids: [selected])
            check(original.count == 100 && list.tvIDs() == [selected] + original.filter { $0 != selected },
                  "\(mode) TV promotion preserves paging and the remaining order")
            list.libraryOrder = nil
            #endif
            StreamRanking.reset()
            let plan = list.plan()
            check(plan.shown == 100 && plan.expandable == 2_040, "\(mode) row and expandable budgets")
            check(plan.groups.map(\.id) == identities, "\(mode) keeps budget-exhausted headers")
            check(plan.groups.map { $0.group.id } == groups.map(\.id), "\(mode) preserves transport identities")
            // Under All every add-on shows its top rows: an equal share each, the remainder to the first.
            check(plan.groups.map(\.rows.count) == [34, 33, 33], "\(mode) shares the window across add-ons")
            check(zip(plan.groups, [first, later, streams("third", count: 300)]).allSatisfy { group, source in
                group.rows.map { $0.stream.token } == Array(expected(source, mode: mode).prefix(group.rows.count))
            }, "\(mode) descending order and stable ties")
            check(plan.groups.allSatisfy { Set($0.rows.map(\.id)).count == $0.rows.count }, "\(mode) repeated content IDs retain distinct row identities")
            let reads = mode == .size ? StreamRanking.sizeReads : StreamRanking.seederReads
            check(mode != .size && mode != .seeders ? reads.isEmpty : reads.count == 2_040 && reads.values.allSatisfy { $0 == 1 }, "\(mode) comparator keys parsed once per stream")

            list.renderLimit = 2
            StreamRanking.reset()
            let tight = list.plan()
            let tightReads = mode == .size ? StreamRanking.sizeReads : StreamRanking.seederReads
            check(tight.groups.map(\.rows.count) == [1, 1, 0] && tightReads.keys.allSatisfy { !$0.hasPrefix("third-") },
                  "\(mode) no parsing after exhausted budget")

            list.renderLimit = 0
            StreamRanking.reset()
            let zero = list.plan()
            check(zero.shown == 0 && zero.groups.count == 3 && zero.expandable == 2_040, "\(mode) zero budget keeps headers and total")
            check(StreamRanking.sizeReads.isEmpty && StreamRanking.seederReads.isEmpty, "\(mode) zero budget performs no parsing")

            list.renderLimit = 100
            list.collapsed = [identities[0]]
            StreamRanking.reset()
            let collapsed = list.plan()
            check(collapsed.groups[0].rows.isEmpty && collapsed.shown == 100 && collapsed.expandable == 1_900, "\(mode) collapsed header spends no rows")
            check(collapsed.groups[1].rows.map { $0.stream.token } == Array(expected(later, mode: mode).prefix(50))
                  && collapsed.groups[2].rows.count == 50, "\(mode) expanded groups share the window")

            list.sourceFilter = identities[2]
            let filtered = list.plan()
            check(filtered.groups.map(\.id) == [identities[2]] && filtered.shown == 100 && filtered.expandable == 300, "\(mode) addon filter preserves counts")
            #if PINNED_BASELINE
            list.renderLimit = 200
            #else
            list.sourceWindow.showMore(id: identities[2], shown: filtered.shown, total: filtered.expandable, step: 100)
            #endif
            check(list.plan().shown == 200, "\(mode) show-more grows the same group window")
            #if !PINNED_BASELINE
            list.sourceFilter = nil
            list.collapsed = []
            let expanded = list.plan()
            check(expanded.groups.map(\.rows.count) == [34, 33, 200], "\(mode) one group grows without taking siblings' rows")
            check(zip(plan.groups, expanded.groups).allSatisfy { before, after in
                before.rows == Array(after.rows.prefix(before.rows.count))
            }, "\(mode) growth preserves sorted row identities")
            list.sourceWindow.showAcross(expanded.groups.map { ($0.id, $0.rows.count, $0.group.streams.count) }, step: 100)
            let shared = list.plan()
            check(shared.groups.map(\.rows.count) == [68, 66, 233], "\(mode) shared growth spends one page on unseen rows")
            list.collapsed = [identities[2]]
            StreamRanking.reset()
            let folded = list.plan()
            check(folded.groups.map(\.rows.count) == [68, 66, 0] && folded.expandable == 1_740,
                  "\(mode) collapse suppresses a previously expanded group")
            check(!StreamRanking.sizeReads.keys.contains { $0.hasPrefix("third-") }
                  && !StreamRanking.seederReads.keys.contains { $0.hasPrefix("third-") },
                  "\(mode) collapsed group performs no parsing")
            list.collapsed = []
            let rebuilt = SourceQuickFilterPolicy.Index(groups: displays.reversed(), previous: index, reportedTags: { _ in [] })
            list.sourceRows = rebuilt.groups
            let reordered = list.plan()
            check(reordered.groups.count == shared.groups.count && zip(shared.groups.reversed(), reordered.groups)
                .allSatisfy { $0.id == $1.id && $0.rows == $1.rows },
                  "\(mode) order changes preserve exact row IDs and expansion by group")
            #endif
        }
    }
    static func main() {
        diagnosticChecks()
        displayChecks()
        print("Apple source-list lag checks=\(checks) failures=\(failures); operation counts only, no frame-time claim")
        exit(failures == 0 ? 0 : 1)
    }
}
