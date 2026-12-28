import Foundation

/// Model the real inclusive range contract. A nonterminal row inside a requested range
/// costs a fresh first-page request, even if the row was already loading.
enum HomeCatalogueDemandTests {
    private static func key(_ n: Int) -> String { "https://example.invalid/manifest.json|movie|row\(n)" }
    private static func id(_ n: Int) -> String { HomeCatalogueLayout.catalogue(key(n)) }

    private static func board(ready: Set<Int> = [], loading: Set<Int> = [], empty: Set<Int> = [],
                              failed: Set<Int> = [], retry: Int? = nil, hasReceipt: Bool = true) -> CoreBoardState {
        let rows: [[CoreCatalogPage]] = (0..<120).map { n in
            let request = CoreResourceRequest(base: "https://example.invalid/manifest.json",
                path: .init(resource: "catalog", type: "movie", id: "row\(n)"))
            let content: CoreLoadable<[CoreMeta]>?
            if loading.contains(n) { content = .loading }
            else if empty.contains(n) { content = .ready([]) }
            else if failed.contains(n) { content = .err }
            else if ready.contains(n) { content = .ready([CoreMeta()]) }
            else { content = nil }
            var pages = [CoreCatalogPage(pageGeneration: hasReceipt ? "generation-\(n)" : nil, request: request, content: content)]
            if retry == n { pages.append(.init(pageGeneration: nil, request: request, content: .loading)) }
            return pages
        }
        return .init(selected: nil, catalogs: rows)
    }

    @MainActor static func run() throws {
        var layout = HomeCatalogueLayout()
        var window = HomeCatalogueWindow()
        var ready = Set<Int>()
        func page(_ state: CoreBoardState? = nil, planning: Bool = false,
                  hidden: Set<String> = [], disabled: Set<String> = [], order: [String] = []) -> HomeCatalogueDemand {
            HomeCatalogueIndex(board: state ?? board(ready: ready), planning: planning, disabled: disabled)
                .demand(layout: layout, window: window, hidden: hidden, order: order)
        }
        func settle() -> [Int] {
            var paid = [Int]()
            while let run = page().range {
                precondition(!run.isEmpty && run.count <= 30 && run.lowerBound >= 0 && run.upperBound < 120)
                let unresolved = run.filter { !ready.contains($0) }
                precondition(!unresolved.isEmpty, "Do not reissue a fully settled range")
                ready.formUnion(unresolved)
                paid += unresolved
                precondition(paid.count <= 30, "One demand must not drain later pages into this page")
            }
            return paid
        }
        layout.visibility[id(0)] = false
        let initial = page(board(loading: Set(0..<120)), planning: true)
        precondition(initial.range == 1...30, "Hiding one row cannot ask for the full 120-row board")
        precondition(page(board(ready: [1], loading: [2])).range == nil)
        precondition(page(board(ready: [1], retry: 1)).range == nil)
        precondition(settle() == Array(1...30) && page().hasMore && settle().isEmpty)
        let first = page()
        window.advance(folder: nil)
        precondition(settle() == Array(31...60) && first.window != window)
        window.advance(folder: nil)
        precondition(settle() == Array(61...90))
        window.advance(folder: nil)
        precondition(settle() == Array(91..<120) && !page().hasMore)
        window = .init()
        ready = []
        for n in 0..<119 { layout.visibility[id(n)] = false }
        precondition(settle() == [119] && !page().hasMore)
        ready = []
        layout.visibility[id(119)] = false
        precondition(settle().isEmpty && page().groups.isEmpty && !page().hasMore)
        layout = .init()
        layout.pins[id(119)] = true
        precondition(page().range == 119...119)
        let firstPin = settle()
        precondition(firstPin.first == 119 && Set(firstPin) == Set(0..<29).union([119]))
        precondition(page().range == nil)
        layout = .init()
        ready = []
        let ids = (0..<120).map(id)
        var positions = ids
        for index in stride(from: 119, through: 1, by: -1) {
            layout.move(id(119), by: -1, among: positions)
            positions.swapAt(index, index - 1)
        }
        precondition(page().range == 119...119 && settle().first == 119)
        precondition(page().groups.first?.id == id(119))
        layout = .init()
        ready = []
        let folder = layout.createFolder("Long weekends")!
        for item in ids { layout.place(item, in: folder) }
        layout.pins[id(117)] = true
        precondition(page().groups.first?.id == folder && settle().isEmpty)
        window.open(folder)
        let children = settle()
        precondition(children.count == 30 && children.first == 117 && page().hasMoreChildren)
        window.advance(folder: folder)
        precondition(settle().count == 30)
        window.open(nil)
        precondition(settle().isEmpty && !page().hasMoreChildren)
        window.open(folder)
        layout.visibility[folder] = false
        precondition(page().groups.isEmpty && page().range == nil)
        layout = .init()
        window = .init()
        ready = []
        let blocked = Set((0..<100).map(key))
        precondition(page(hidden: blocked).range == 100...119)
        precondition(page(disabled: ["https://example.invalid/manifest.json"]).range == nil)
        precondition(page(order: [key(98)]).range == 98...98)
        let backwards = page(order: (0..<120).reversed().map(key))
        precondition(backwards.range == 90...119, "A reversed page must not serialize 30 single-catalogue calls")
        let noRetry = page(board(failed: Set(0..<30), hasReceipt: false))
        precondition(noRetry.groups.isEmpty && noRetry.hasMore && !noRetry.autoAdvance)
        let empty = page(board(empty: Set(0..<29), failed: [29]))
        precondition(empty.range == nil && empty.hasMore && !empty.autoAdvance && empty.groups.map(\.id) == [id(29)])
        let blank = page(board(empty: Set(0..<30)))
        precondition(blank.range == nil && blank.hasMore && !blank.autoAdvance && blank.groups.isEmpty)
        layout.setGenre(.init(value: "None", source: HomeCatalogueLayout.catalogue("source")), for: id(0))
        precondition(page().range == 1...29, "Filtered catalogue must not be read as unfiltered")
        precondition(page(board(empty: [0])).groups.first?.id == id(0), "A previous empty board result cannot hide a genre row")
        let group = layout.createFolder("Genre rows")!
        layout.place(id(0), in: group)
        window.open(group)
        for item in 1..<120 { layout.visibility[id(item)] = false }
        precondition(page().range == nil && page().groups.first?.children == [id(0)])
        let stale = CoreBoardRow(id: key(0), title: "All", type: "movie", items: [CoreMeta()], engineIndex: 0)
        let filtered = HomeCataloguePresentation(board: [stale], layout: layout, hidden: [], demand: page())
        precondition(filtered.rows[id(0)] == nil && filtered.visibleRows(expanded: group).isEmpty)
        precondition(filtered.genres[id(0)]?.value == "None")
        window.open(nil)
        precondition(page().range == nil && page().groups.first?.id == group)
        layout.visibility[group] = false
        precondition(page().groups.isEmpty && page().range == nil)
        exerciseBridge()
        print("PASS 120-row cold board, bounded scroll, hidden/empty windows, collapsed folders, distant pins and reorder, settled ranges and retry fences")
    }

    @MainActor private static func exerciseBridge() {
        let store = HomeCatalogueStore.shared
        let bridge = HomeRangeBridge(initial: board(loading: Set(0..<120)))
        store.layout.visibility[id(0)] = false
        bridge.loadBoard()
        precondition(bridge.sent == [1...30])
        if !bridge.homeCatalogueAdmitted { bridge.loadBoard() }
        precondition(bridge.loads == 1, "Reappearing before the first receipt must not cancel active workers")
        bridge.publish(board(ready: [1], loading: [2]))
        bridge.loadBoardNextPage()
        precondition(bridge.sent.count == 1)
        bridge.publish(board(ready: Set(1...30)))
        precondition(bridge.sent.count == 1)
        store.window.advance(folder: nil)
        bridge.refreshHomeCatalogueDemand()
        bridge.refreshHomeCatalogueDemand()
        precondition(bridge.sent == [1...30, 31...60])
        bridge.publish(board(ready: Set(1...60)))
        store.window.advance(folder: nil)
        store.owner = UUID()
        bridge.refreshHomeCatalogueDemand()
        precondition(bridge.sent.count == 2 && bridge.homeCatalogueDemand == nil)
        store.window = .init()
        store.layout = .init()
        store.layout.pins[id(119)] = true
        bridge.loadBoard()
        precondition(bridge.sent == [119...119])
        bridge.publish(board(ready: [119], retry: 119))
        precondition(bridge.sent.count == 1)
        bridge.publish(board(ready: [119]))
        precondition(bridge.sent == [119...119, 0...28])
        bridge.publish(board(ready: Set(0..<29).union([119])))
        precondition(bridge.sent.count == 2)
        store.layout = .init()
        let folder = store.layout.createFolder("Later")!
        for n in 0..<120 { store.layout.place(id(n), in: folder) }
        bridge.loadBoard()
        precondition(bridge.sent == [120...120])
        bridge.publish(board())
        precondition(bridge.sent.count == 1 && bridge.homeCatalogueDemand?.groups.first?.id == folder)
        store.window.open(folder)
        bridge.refreshHomeCatalogueDemand()
        precondition(bridge.sent.last == 0...29)
        store.layout.visibility[folder] = false
        bridge.loadBoard()
        bridge.publish(board())
        precondition(bridge.sent == [120...120] && bridge.homeCatalogueDemand?.groups.isEmpty == true)
        store.picker = true
        bridge.loadBoard()
        precondition(!bridge.homeCatalogueAdmitted && bridge.homeCatalogueDemand == nil)
        precondition(bridge.sent == [120...120], "Picker must not start a broad board")
        bridge.publish(board())
        store.picker = false
        store.layout.visibility[folder] = true
        bridge.refreshHomeCatalogueDemand()
        precondition(bridge.sent.last == 0...29, "The acknowledged picker owner must retain its demand")
        bridge.publish(board(ready: Set(0..<30)))
        store.layout = .init()
        bridge.refreshHomeCatalogueDemand()
        precondition(bridge.sent.last == 0...30)
        print("PASS production bridge limits cold ranges, disjoint receipts and retries, rechecks viewer, resets ordinary paging")
    }
}

@MainActor final class HomeCatalogueStore {
    static let shared = HomeCatalogueStore()
    var picker = false
    var planningOwner: UUID? = UUID()
    var owner: UUID? {
        get { picker ? nil : planningOwner }
        set { planningOwner = newValue }
    }
    var layout = HomeCatalogueLayout()
    var window = HomeCatalogueWindow()
}
enum CatalogPrefsStore {
    static func hidden() -> Set<String> { [] }
    static func order() -> [String] { [] }
}
enum ProfileStore {
    static func activeDisabledAddons() -> Set<String> { [] }
}
struct HomeRailPreferences {
    static let shared = Self()
    enum Rail { case addonCatalogs }
    func isHidden(_ rail: Rail) -> Bool { false }
}

@MainActor final class HomeRangeBridge {
    let initial: CoreBoardState
    init(initial: CoreBoardState) { self.initial = initial }

    private(set) var loads = 0
    private(set) var sent: [ClosedRange<Int>] = []
    private let enginePublicationBlocked = false
    private let boardHasNextPage = true
    private let boardCatalogTotal = 120
    private var boardRowsLoaded = 30
    private var boardPageInFlight = false
    private var boardRowPageInFlight: [Int: Int] = [:]
    private var boardRowExhausted: Set<Int> = []
    private var deferredBoardRowPages: [Int: String] = [:]
    private var deferredBoardRangeDepth: Int?
    private var homeCatalogueIndex: HomeCatalogueIndex?
    private var homeCatalogueOwner: UUID?
    private var homeCatalogueWindowActive = false

    func publish(_ state: CoreBoardState) {
        homeCatalogueIndex = .init(board: state, disabled: [])
        homeCatalogueOwner = HomeCatalogueStore.shared.planningOwner
        boardPageInFlight = false
        refreshHomeCatalogueDemand()
    }
    private func installedCatalogs(includeTombstoned: Bool, includeDisabled: Bool) -> [Int] { Array(0..<120) }
    private func decode(_ type: CoreBoardState.Type, field: String) -> CoreBoardState? { initial }

    @discardableResult private func dispatch(action: [String: Any], field: String) -> Bool {
        precondition(field == "board")
        if action["action"] as? String == "Load" { loads += 1; sent = []; return true }
        let request = action["args"] as! [String: Any]
        precondition(request["action"] as? String == "LoadRange")
        let range = request["args"] as! [String: Int]
        sent.append(range["start"]!...range["end"]!)
        return true
    }
}
