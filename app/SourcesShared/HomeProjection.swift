import CoreFoundation
import Foundation

/// Row and item slots are local to one call. Only a host-verified match gets a nonzero identity.
enum HomeProjection {
    struct Item: Equatable {
        let identity: UInt32
        let taste: UInt16
        let allowed: Bool

        init(_ identity: UInt32, _ taste: UInt16 = 0, _ allowed: Bool = true) {
            self.identity = identity
            self.taste = taste
            self.allowed = allowed
        }
    }

    struct Row: Equatable {
        let personalised: Bool
        let cap: UInt16
        let items: [Item]
        let allowed: Bool

        init(_ personalised: Bool, _ cap: UInt16, _ items: [Item], allowed: Bool = true) {
            self.personalised = personalised
            self.cap = cap
            self.items = items
            self.allowed = allowed
        }
    }

    struct Selection: Equatable {
        let slot: Int
        let items: [Int]

        init(_ slot: Int, _ items: [Int]) {
            self.slot = slot
            self.items = items
        }
    }

    static func providerID(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let id = Int(number.stringValue), id > 0 else { return nil }
        return id
    }

    /// The recommendation source resolves titles to IMDb. Other namespaces need their own proof.
    static func identity(type: String, id: String) -> String? {
        guard type == "movie" || type == "series", id.hasPrefix("tt"), (9...12).contains(id.utf8.count),
              id.utf8.dropFirst(2).allSatisfy({ (48...57).contains($0) }),
              id.utf8.dropFirst(2).contains(where: { $0 != 48 }) else { return nil }
        return type + ":" + id
    }

    struct Suggestions: Equatable {
        let rows: [Row]
        let excluded: Set<UInt32>
    }

    static func suggestions(top: [String?], watched: [String?], watchedFirst: Bool,
                            favourites: Set<String> = [], pinned: Set<String> = []) -> Suggestions {
        var numbers: [String: UInt32] = [:]
        let rows = (watchedFirst ? [watched, top] : [top, watched]).map { list in
            Row(true, 20, list.map { key in
                guard let key else { return Item(0) }
                let number = numbers[key] ?? UInt32(numbers.count + 1)
                numbers[key] = number
                return Item(number, favourites.contains(key) ? 1 : 0)
            })
        }
        // Only overlapping pins get an ordinal. Unrelated changes leave the projection cache valid.
        return Suggestions(rows: rows, excluded: Set(pinned.compactMap { numbers[$0] }))
    }

    /// The host supplies pinned row order. Exclusions and ranking apply only to suggestions.
    static func project(viewerEligible: Bool, tasteEnabled: Bool, excluded: Set<UInt32>, rows: [Row],
                        trial: Bool, query: ([String: Any]) -> [Selection]?) -> [Selection] {
        guard viewerEligible, !rows.isEmpty else { return [] }
        var seen = excluded.subtracting([0])
        var result: [Selection] = []
        for (slot, row) in rows.enumerated() where row.allowed && row.cap > 0 && (!row.personalised || tasteEnabled) {
            var order = row.items.indices.filter { row.items[$0].allowed }
            if row.personalised { order.sort { row.items[$0].taste > row.items[$1].taste } }
            var picked: [Int] = []
            for i in order {
                let identity = row.items[i].identity
                if row.personalised && identity != 0 && !seen.insert(identity).inserted { continue }
                picked.append(i)
                if picked.count == row.cap { break }
            }
            if !picked.isEmpty { result.append(Selection(slot, picked)) }
        }
        guard trial, tasteEnabled, !result.isEmpty, rows.count <= 4096, excluded.count <= 4096,
              rows.reduce(0, { $0 + $1.items.count }) <= 4096 else { return result }
        let encoded: [[String: Any]] = rows.enumerated().map { slot, row in
            let items: [[String: Any]] = row.items.enumerated().map { index, item in
                ["slot": index, "identity": item.identity, "allowed": item.allowed, "taste": item.taste]
            }
            return ["slot": slot, "personalised": row.personalised, "allowed": row.allowed, "cap": row.cap, "items": items]
        }
        guard let projected = query(["viewerEligible": viewerEligible, "tasteEnabled": tasteEnabled,
                                     "excluded": excluded.subtracting([0]).sorted(), "rows": encoded]),
              projected == result else { return result }
        return projected
    }
}
