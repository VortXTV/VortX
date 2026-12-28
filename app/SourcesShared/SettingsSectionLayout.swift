import Foundation

/// Each platform supplies its existing top-level routes. Titles and row content never enter storage.
protocol SettingsSectionItem: RawRepresentable, CaseIterable, Hashable where RawValue == String {
    var title: String { get }
    var mayHide: Bool { get }
}

/// Pins have their own order. Unpinning or showing a section restores its place in the ordinary list.
struct SettingsSectionLayout<Item: SettingsSectionItem>: RawRepresentable, Equatable {
    static var key: String { "vortx.settings.sectionOrder" }

    enum Edit: Hashable { case up, down, pin, visibility }

    private var order = Array(Item.allCases)
    private(set) var pinned: [Item] = []
    private(set) var hidden: Set<Item> = []

    init(rawValue: String = "") {
        guard !rawValue.isEmpty, rawValue.utf8.count <= 2048 else { return }
        let parts = rawValue.split(separator: ";", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "v1" else { return }
        func items(_ part: Substring) -> [Item] {
            var remaining = Set(Item.allCases)
            return part.split(separator: ",").compactMap { key in
                guard let item = Item(rawValue: String(key)), remaining.remove(item) != nil else { return nil }
                return item
            }
        }
        let restored = items(parts[1])
        order = restored + order.filter { !restored.contains($0) }
        pinned = items(parts[2])
        hidden = Set(items(parts[3]).filter { $0.mayHide && !pinned.contains($0) })
    }

    var rawValue: String {
        guard !pinned.isEmpty || !hidden.isEmpty || order != Array(Item.allCases) else { return "" }
        let groups = [order, pinned, order.filter(hidden.contains)]
        return "v1;" + groups.map { $0.map(\.rawValue).joined(separator: ",") }.joined(separator: ";")
    }

    private var ordinary: [Item] {
        order.filter { !pinned.contains($0) && !hidden.contains($0) }
    }

    /// Apply capabilities last. Show all only reverses hiding, never a platform or permission filter.
    func sections(showingAll: Bool = false, available: Set<Item>? = nil) -> [Item] {
        let result = pinned + ordinary + (showingAll ? order.filter(hidden.contains) : [])
        guard let available else { return result }
        return result.filter(available.contains)
    }

    func selection(_ current: Item, showingAll: Bool = false) -> Item {
        let visible = sections(showingAll: showingAll)
        return visible.contains(current) ? current : visible.first ?? current
    }

    func canEdit(_ item: Item, _ edit: Edit) -> Bool {
        switch edit {
        case .pin: return !hidden.contains(item)
        case .visibility: return item.mayHide
        case .up, .down: return neighbor(of: item, moving: edit) != nil
        }
    }

    private func neighbor(of item: Item, moving edit: Edit) -> Item? {
        let group = pinned.contains(item) ? pinned : ordinary
        guard let index = group.firstIndex(of: item) else { return nil }
        let destination = index + (edit == .up ? -1 : 1)
        return group.indices.contains(destination) ? group[destination] : nil
    }

    mutating func edit(_ item: Item, _ edit: Edit) {
        guard canEdit(item, edit) else { return }
        switch edit {
        case .pin:
            if let index = pinned.firstIndex(of: item) { pinned.remove(at: index) }
            else { pinned.append(item) }
        case .visibility:
            if hidden.remove(item) == nil {
                pinned.removeAll { $0 == item }
                hidden.insert(item)
            }
        case .up, .down:
            guard let other = neighbor(of: item, moving: edit) else { return }
            if let i = pinned.firstIndex(of: item), let j = pinned.firstIndex(of: other) {
                pinned.swapAt(i, j)
            } else if let i = order.firstIndex(of: item), let j = order.firstIndex(of: other) {
                order.swapAt(i, j)
            }
        }
    }

    mutating func reset() { self = Self() }
}

/// A transient editor belongs to the viewer who opened it. No viewer identifier is persisted.
struct SettingsLayoutViewer: Equatable {
    private let profileID: UUID
    private let account, sync: UInt64

    init?(profileID: UUID?, unlocked: Bool, kids: Bool, account: UInt64, sync: UInt64) {
        guard let profileID, unlocked, !kids else { return nil }
        self.profileID = profileID
        self.account = account
        self.sync = sync
    }
}
