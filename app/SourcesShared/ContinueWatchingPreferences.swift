import Foundation
import os

enum ContinueWatchingService: String, Codable, CaseIterable, Sendable {
    case local, trakt, simkl
    var label: String { switch self { case .local: "Local / VortX"; case .trakt: "Trakt"; case .simkl: "SIMKL" } }
    var isPrivate: Bool { self != .local }
}

enum ContinueWatchingWindow: String, Codable, CaseIterable, Sendable {
    case last90Days, twenty = "20", forty = "40", sixty = "60", eighty = "80", hundred = "100"
    var label: String { self == .last90Days ? "Last 90 days" : "Last \(rawValue) items" }
    var cap: Int? { Int(rawValue) }
}

/// These flat keys are only the active profile projection, never a separate account setting.
enum ContinueWatchingPreferences {
    static let sourceKey = "vortx.home.continueWatching.source"
    static let windowKey = "vortx.home.continueWatching.window"
    static let changedNote = Notification.Name("vortx.home.continueWatching.preferenceChanged")
    private static let epoch = OSAllocatedUnfairLock(initialState: UInt64(0))
    static var selectionEpoch: UInt64 { epoch.withLock { $0 } }
    static func retireSelection() { epoch.withLock { $0 &+= 1 } }
    /// The Picker setter retires old work before its one projection write, even if SwiftUI
    /// coalesces A → B → A into no onChange callback. A same-value setter is a no-op.
    @discardableResult
    static func writeUserChoice(_ value: String, forKey key: String, defaults: UserDefaults = .standard,
                                write: () -> Void) -> Bool {
        guard key == sourceKey || key == windowKey else { return false }
        let fallback = key == sourceKey ? "local" : "20"
        guard (defaults.string(forKey: key) ?? fallback) != value else { return false }
        retireSelection()
        write()
        return true
    }
    struct Value: Hashable, Sendable {
        let source: ContinueWatchingService
        let window: ContinueWatchingWindow
        var isSupported = true
    }
    static func current(_ defaults: UserDefaults = .standard) -> Value {
        value(source: defaults.string(forKey: sourceKey), window: defaults.string(forKey: windowKey))
    }
    static func value(source: String?, window: String?) -> Value {
        Value(source: ContinueWatchingService(rawValue: source ?? "") ?? .local,
              window: ContinueWatchingWindow(rawValue: window ?? "") ?? .twenty,
              isSupported: source == nil || ContinueWatchingService(rawValue: source!) != nil)
    }
    static func activity(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }
    /// Unknown activity sorts last for a cap and is excluded from a dated window. Never stamp "now".
    /// Key closures must be stable and side-effect-free for this call; each row is decorated once.
    static func bounded<T>(_ items: [T], window: ContinueWatchingWindow, now: Date,
                           activity: (T) -> String?, identity: (T) -> String) -> [T] {
        let ordered = ContinueWatchingRows.ordered(items, activity: activity, identity: identity)
        if let cap = window.cap { return ordered.prefix(cap).map(\.element) }
        let cutoff = now.addingTimeInterval(-90 * 24 * 60 * 60)
        return ordered.filter { $0.date.map { $0 >= cutoff && $0 <= now } ?? false }.map(\.element)
    }
}

/// Shared by the two optional tracker rows. All indices live for one snapshot.
enum ContinueWatchingRows {
    private struct ActivityParser {
        private let seconds = Date.ISO8601FormatStyle()
        private let precise: ISO8601DateFormatter = {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return parser
        }()
        private let fallback = ISO8601DateFormatter()

        // Parse the two common UTC forms without building formatters per comparison.
        // Preserve millisecond precision and the existing acceptance of offsets.
        func date(_ raw: String?) -> Date? {
            guard let raw else { return nil }
            let length = raw.utf8.count
            if (length == 20 || length == 24), raw.hasSuffix("Z"), raw.hasPrefix("20") || raw.hasPrefix("19") {
                let whole = length == 20 ? raw : String(raw.prefix(19)) + "Z"
                if let date = try? seconds.parse(whole), seconds.format(date) == whole {
                    if length == 20 { return date }
                    let fraction = raw.dropFirst(19).dropLast()
                    if fraction.first == ".", fraction.dropFirst().utf8.allSatisfy({ (48...57).contains($0) }),
                       let ms = Int(fraction.dropFirst()) {
                        return Date(timeIntervalSince1970: date.timeIntervalSince1970 + Double(ms) / 1000)
                    }
                }
            }
            return precise.date(from: raw) ?? fallback.date(from: raw)
        }
    }

    static func ordered<Row>(_ rows: [Row], activity: (Row) -> String?, identity: (Row) -> String)
        -> [(offset: Int, element: Row, date: Date?, key: String)] {
        let parser = ActivityParser()
        let decorated = rows.enumerated().map { entry in
            (offset: entry.offset, element: entry.element,
             date: parser.date(activity(entry.element)), key: identity(entry.element))
        }
        return decorated.sorted { a, b in
            if a.date != b.date { return (a.date ?? .distantPast) > (b.date ?? .distantPast) }
            return a.key == b.key ? a.offset < b.offset : a.key < b.key
        }
    }

    private struct Identity: Hashable {
        let type: String
        let id: String
    }

    /// The input is already in preference order. A late row may join several
    /// groups. Link their rows after the bridge so aliases keep lookup priority
    /// without copying the whole group each time two identities meet.
    static func merge<Row>(_ rows: [Row], type: (Row) -> String, ids: (Row) -> [String],
                           combine: (Row, [String]) -> Row) -> [Row] {
        guard rows.count > 1 else { return rows }
        var owner: [Identity: Int] = [:]
        var parent = Array(rows.indices)
        var last = parent
        var next = Array(repeating: -1, count: rows.count)
        func root(_ index: Int) -> Int {
            var i = index
            while i != parent[i] {
                parent[i] = parent[parent[i]]
                i = parent[i]
            }
            return i
        }
        for (index, row) in rows.enumerated() {
            let media = type(row)
            var matches = Set<Int>()
            for id in ids(row) {
                let key = Identity(type: media, id: id)
                if let known = owner[key] {
                    if known != index { matches.insert(root(known)) }
                } else {
                    owner[key] = index
                }
            }
            guard let first = matches.min() else { continue }
            for other in [index] + matches.sorted().dropFirst() {
                parent[other] = first
                next[last[first]] = other
                last[first] = last[other]
            }
        }
        var result: [Row] = []
        for i in rows.indices where parent[i] == i {
            guard next[i] != -1 else { result.append(rows[i]); continue }
            var seen = Set<String>()
            var aliases: [String] = []
            var current = i
            while current != -1 {
                for id in ids(rows[current]) where seen.insert(id).inserted { aliases.append(id) }
                current = next[current]
            }
            result.append(combine(rows[i], Array(aliases.dropFirst())))
        }
        return result
    }
}
