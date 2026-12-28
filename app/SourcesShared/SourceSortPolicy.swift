import Foundation

/// The display order for one visit to a title. Add-on uses the pre-score provider rows,
/// Best the ranked rows. Neither mode feeds Watch, Quality or automatic playback.
enum SourceSortPolicy {
    enum Mode: String, CaseIterable, Sendable {
        case addon, best, size, seeders

        /// A stored key this build does not know reads as Best.
        init(key: String) { self = Mode(rawValue: key) ?? .best }

        var label: String {
            switch self {
            case .addon: return "Add-on"
            case .best: return "Best"
            case .size: return "Size"
            case .seeders: return "Seeders"
            }
        }
    }

    /// Stable: equal values keep the order they came in, so rows never swap places between renders. Each
    /// key is read once per item. Size 0 and seeders -1 mean unknown and are the smallest values.
    static func sorted<Item>(_ items: [Item], by mode: Mode,
                             size: (Item) -> Double, seeders: (Item) -> Int) -> [Item] {
        let keys: [Double]
        switch mode {
        case .addon, .best: return items
        case .size: keys = items.map(size)
        case .seeders: keys = items.map { Double(seeders($0)) }
        }
        return items.indices
            .sorted { keys[$0] != keys[$1] ? keys[$0] > keys[$1] : $0 < $1 }
            .map { items[$0] }
    }
}
