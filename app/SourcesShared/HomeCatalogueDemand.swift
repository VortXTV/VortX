import Foundation

/// Root rows and the open folder page independently. A terminal empty response still
/// consumes its place in this window, so it cannot silently trigger another batch.
struct HomeCatalogueWindow: Equatable, Sendable {
    static let batch = 30
    private(set) var roots = Self.batch
    private(set) var children = Self.batch
    private(set) var expanded: String?

    mutating func open(_ folder: String?) {
        expanded = folder
        children = Self.batch
    }

    mutating func advance(folder: String?) {
        if folder == nil { roots += Self.batch }
        else if expanded == folder { children += Self.batch }
    }
}

struct HomeCatalogueDemand {
    let window: HomeCatalogueWindow
    let groups: [HomeCatalogueLayout.Group]
    let range: ClosedRange<Int>?
    let busy: Bool
    let hasMore: Bool
    let hasMoreChildren: Bool
    let autoAdvance: Bool
    let autoAdvanceChildren: Bool
    let expandedCount: Int
}

/// Index the original board requests, including the null entries outside the loaded
/// range. The compact rendered row array cannot identify a distant, unopened catalogue.
struct HomeCatalogueIndex: Sendable {
    private struct Slot: Sendable {
        let index: Int
        let key: String
        let id: String
        let pending: Bool
        let empty: Bool
    }
    private let slots: [Slot]
    let loading: Bool
    let count: Int

    init(board: CoreBoardState, planning: Bool = false, disabled: Set<String>) {
        // Immediately after Load, all entries are synthetic Loading placeholders. Only a
        // later range receipt can carry real in-flight work, including horizontal pages.
        count = board.catalogs.count
        loading = !planning && board.catalogs.joined().contains { $0.content?.isLoading == true }
        var seen = Set<String>()
        slots = board.catalogs.enumerated().compactMap { index, pages in
            guard let first = pages.first, first.request.path.resource == "catalog",
                  !disabled.contains(ProfileAddonPreferencesPolicy.identity(first.request.base)) else { return nil }
            let path = first.request.path
            let key = CatalogLayoutKey.make(base: first.request.base, type: path.type, id: path.id)
            guard seen.insert(key).inserted else { return nil }
            let empty: Bool
            if case .err = first.content {
                empty = first.pageGeneration == nil
            } else {
                empty = first.content?.ready?.isEmpty == true && pages.count == 1
            }
            return Slot(index: index, key: key, id: HomeCatalogueLayout.catalogue(key),
                        pending: planning || first.content == nil, empty: empty)
        }
    }

    func demand(layout: HomeCatalogueLayout, window: HomeCatalogueWindow, hidden: Set<String>,
                order: [String]) -> HomeCatalogueDemand {
        let ranks = CatalogOrderSnapshot(order)
        var active = slots.filter { !hidden.contains($0.key) }
        if !order.isEmpty { active.sort { ranks.rank($0.key) < ranks.rank($1.key) } }
        let entries = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0) })
        let roots = layout.groups(active.map(\.id))
        // The ordinary board has no genre extra. Its pending, empty and failed states
        // are unrelated to the filtered row, including a result from before the edit.
        let filtered = layout.genres
        var requested: [Int] = []
        var groups: [HomeCatalogueLayout.Group] = []
        var lastRoots = 0, lastChildren = 0, childCount = 0
        for (position, group) in roots.prefix(window.roots).enumerated() {
            if let slot = entries[group.id] {
                if slot.pending && filtered[group.id] == nil { requested.append(slot.index) }
                guard !slot.empty || filtered[group.id] != nil else { continue }
                groups.append(group)
            } else {
                let opened = group.id == window.expanded
                let limit = opened ? window.children : group.children.count
                if opened { childCount = group.children.count }
                var children: [String] = []
                for (childPosition, id) in group.children.prefix(limit).enumerated() {
                    guard let slot = entries[id] else { continue }
                    if opened && slot.pending && filtered[id] == nil { requested.append(slot.index) }
                    guard !slot.empty || filtered[id] != nil else { continue }
                    children.append(id)
                    if opened && childPosition >= limit - HomeCatalogueWindow.batch { lastChildren += 1 }
                }
                guard !children.isEmpty || group.children.count > limit else { continue }
                groups.append(.init(id: group.id, children: children))
            }
            if position >= window.roots - HomeCatalogueWindow.batch { lastRoots += 1 }
        }
        // LoadRange is inclusive. Never span an intervening hidden, collapsed or
        // out-of-window request. A distant first pin can be a one-element range.
        var range: ClosedRange<Int>?
        if !loading, let start = requested.first {
            let needed = Set(requested)
            var lower = start, upper = start
            while upper - lower + 1 < HomeCatalogueWindow.batch && needed.contains(upper + 1) { upper += 1 }
            while upper - lower + 1 < HomeCatalogueWindow.batch && needed.contains(lower - 1) { lower -= 1 }
            range = lower...upper
        }
        return HomeCatalogueDemand(window: window, groups: groups, range: range,
            busy: loading || range != nil, hasMore: roots.count > window.roots,
            hasMoreChildren: childCount > window.children,
            autoAdvance: lastRoots >= 8, autoAdvanceChildren: lastChildren >= 8, expandedCount: childCount)
    }
}
