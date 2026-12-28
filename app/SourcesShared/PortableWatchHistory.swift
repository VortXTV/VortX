import Foundation

/// On-device interchange for one profile. The file carries only public title identity and progress.
/// The destination profile, account, merge operation and deletion clocks never come from the file.
struct PortableWatchHistory: Sendable {
    enum Format: String, Sendable { case csv, json }
    enum Failure: LocalizedError {
        case tooLarge, invalid, empty, unavailable, saveUnconfirmed
        var errorDescription: String? {
            switch self {
            case .tooLarge: "Use a file up to 16 MB with at most 50,000 entries."
            case .invalid: "Check the watch history format and try again. Nothing was imported."
            case .empty: "No supported movies or episodes were found."
            case .unavailable: "Open the active profile again before transferring watch history."
            case .saveUnconfirmed: "Couldn’t confirm the import. Check your profile, watch history and available sync space before trying again."
            }
        }
    }
    struct Entry: Codable, Equatable, Sendable {
        let type: String
        let metaId: String
        let videoId: String
        let title: String
        let watchedAt: String
        let watched: Bool
        let offsetMs: Int64
        let durationMs: Int64
        let timesWatched: Int64
    }
    private struct File: Codable {
        let format: String
        let version: Int
        let entries: [Entry]
    }
    static let maxBytes = 16 * 1024 * 1024
    private static let maxRows = 50_000
    private static let header = ["type", "metaId", "videoId", "title", "watchedAt", "watched",
                                 "offsetMs", "durationMs", "timesWatched"]
    private static let fileType = "vortx.watch-history"
    let entries: [Entry]
    let duplicates: Int
    let skipped: Int
    private var tracker = false

    private static func utf8Body(_ data: Data) throws -> Data {
        guard data.count <= maxBytes else { throw Failure.tooLarge }
        let body = data.starts(with: [0xef, 0xbb, 0xbf]) ? Data(data.dropFirst(3)) : data
        guard !body.contains(0), String(data: body, encoding: .utf8) != nil else { throw Failure.invalid }
        return body
    }

    static func readTrakt(_ data: Data, now: Date = Date()) throws -> Self {
        var reader = try HistoryJSON(utf8Body(data))
        return try reader.readTrakt(now: now)
    }

    static func read(_ data: Data, as format: Format, now: Date = Date()) throws -> Self {
        let body = try utf8Body(data)
        let records: [Entry]
        switch format {
        case .json:
            var reader = HistoryJSON(body)
            records = try reader.read()
        case .csv:
            records = try parseCSV(body)
        }
        guard !records.isEmpty else { throw Failure.empty }
        return try checked(records, now: now, exporting: false)
    }

    /// The visible row contains one unfinished episode per series. Supplement
    /// it only with per-unit positions belonging to this same profile.
    struct Snapshot: Sendable {
        private struct Record: Decodable {
            let kind, id, type, metaId, videoId, name, poster: String?
            let watched: Bool?
            let offsetMs, durationMs, updatedAt, timesWatched: Int64?
        }
        private struct Signal: Decodable {
            let resume_ms, resume_at, watched_at, reset_at, removed_at: Int64?
            var retired: Int64 { max(reset_at ?? 0, removed_at ?? 0) }
        }
        private struct Playback: Decodable {
            let history, continueWatching: [Record]
            let resumeById: [String: Record?]?
        }
        private struct Library: Decodable {
            struct Vault: Decodable { let aliases: [String: String]? }
            let resumeVault: Vault?
            let items: [Record]?
            let watchContexts: [String: Record]?
            let watchLog: [String: Signal]?
        }
        private let playback: Playback
        private let saved: [String: Record]
        private let contexts: [String: Record]
        private let log: [String: Signal]
        private let aliases: [String: String]
        private let types: [String: String]
        private let ambiguous: Set<String>

        init(playback data: Data, library: Data? = nil) throws {
            let decoder = JSONDecoder()
            let playback = try decoder.decode(Playback.self, from: data)
            let library = try library.map { try decoder.decode(Library.self, from: $0) }
            var saved: [String: Record] = [:], types: [String: String] = [:]
            var ambiguous = Set<String>()
            func note(_ id: String?, _ type: String?) {
                guard let id, let type else { return }
                if let previous = types.updateValue(type, forKey: id), previous != type {
                    ambiguous.insert(id)
                }
            }
            for item in library?.items ?? [] where item.kind == "standard" {
                guard let id = item.id else { continue }
                if saved.updateValue(item, forKey: id) != nil { ambiguous.insert(id) }
                note(id, item.type)
            }
            let contexts = library?.watchContexts ?? [:]
            for (unit, context) in contexts {
                note(context.metaId, context.type ?? (unit != context.metaId ? "series" : nil))
            }
            for rows in [playback.history, playback.continueWatching] {
                for row in rows {
                    note(row.metaId, row.type ?? (row.videoId != nil && row.videoId != row.metaId ? "series" : nil))
                }
            }
            self.playback = playback
            self.contexts = contexts
            self.saved = saved
            self.log = library?.watchLog ?? [:]
            self.aliases = library?.resumeVault?.aliases ?? [:]
            self.types = types
            self.ambiguous = ambiguous
        }

        private func retired(_ id: String, _ unit: String) -> Int64 {
            max(log[unit]?.retired ?? 0, log[id]?.retired ?? 0)
        }

        func export(now: Date = Date()) throws -> PortableWatchHistory {
            var records: [Entry] = []
            var visible = Set<String>()
            var skipped = 0
            func include(_ row: Record, unit: String, id: String, completed: Bool) throws {
                guard records.count < maxRows else { throw Failure.tooLarge }
                let context = contexts[unit]
                guard !ambiguous.contains(id), context == nil ||
                      (context?.metaId == id && (context?.videoId ?? unit) == unit) else {
                    skipped += 1
                    return
                }
                var seconds = row.updatedAt ?? 0
                if seconds == 0 { seconds = log[unit]?.resume_at ?? 0 }
                if seconds > 0 && seconds <= retired(id, unit) { return }
                let valid = seconds > 0 && Double(seconds) <= now.timeIntervalSince1970 + 86_400
                let candidates = [row.name, context?.name, saved[id]?.name, contexts[id]?.name]
                let title = candidates.compactMap { $0 }.first { $0 != id && validTitle($0) } ?? id
                let duration = (row.durationMs ?? 0) > 0 ? row.durationMs : context?.durationMs
                // The display projection zeroes completed positions. Only the playhead
                // written with this completion belongs to it. A rewatch has its own clock.
                var offset = row.offsetMs ?? 0
                if completed, offset == 0, let signal = log[unit],
                   signal.watched_at == seconds, signal.resume_at == seconds,
                   let position = signal.resume_ms, (1...31_536_000_000).contains(position),
                   (duration ?? 0) == 0 || position <= (duration ?? 0) {
                    offset = position
                }
                records.append(Entry(type: row.type ?? types[id] ?? (unit == id ? "movie" : "series"),
                                     metaId: id, videoId: unit, title: title,
                                     watchedAt: valid ? Date(timeIntervalSince1970: Double(seconds)).ISO8601Format() : "",
                                     watched: completed, offsetMs: offset, durationMs: duration ?? 0,
                                     timesWatched: completed ? max(1, row.timesWatched ?? 1) : 0))
                visible.insert(unit)
            }
            for row in playback.history {
                let id = row.metaId ?? ""
                try include(row, unit: row.videoId ?? id, id: id, completed: row.watched ?? true)
            }
            for row in playback.continueWatching where (row.offsetMs ?? 0) > 0 && row.watched != true {
                let id = row.metaId ?? ""
                try include(row, unit: row.videoId ?? id, id: id, completed: false)
            }
            for (unit, value) in playback.resumeById ?? [:] where !visible.contains(unit) {
                guard let row = value, (row.offsetMs ?? 0) > 0 else { continue }
                let context = contexts[unit]
                guard let id = context?.metaId ?? saved[unit]?.id, (context?.videoId ?? id) == unit else {
                    skipped += 1
                    continue
                }
                if let signal = log[unit], let watched = signal.watched_at, watched > 0,
                   watched >= (signal.reset_at ?? 0) { continue }
                try include(row, unit: unit, id: id, completed: false)
            }
            let file = try checked(records, now: now, exporting: true)
            return PortableWatchHistory(entries: file.entries, duplicates: file.duplicates, skipped: file.skipped + skipped)
        }

        /// Filter against local clocks, including hidden resets and removals.
        /// Local artwork is retained in the native merge only, never in the file.
        func plan(_ incoming: PortableWatchHistory) throws -> ImportPlan {
            var changes = [Entry](), posters = [String: String]()
            var visible = [String: Int64]()
            for rows in [playback.history, playback.continueWatching] {
                for item in rows {
                    guard let unit = item.videoId ?? item.metaId else { continue }
                    visible[unit] = max(visible[unit] ?? 0, item.updatedAt ?? 0)
                }
            }
            // A tracker only supplies IMDb IDs. Respect explicit links in this
            // profile, including a parent link shared by its numbered episodes.
            let linked = incoming.tracker && !aliases.isEmpty
            func key(_ raw: String) -> String {
                guard linked else { return raw }
                if let direct = aliases[raw] { return direct }
                guard let end = raw.lastIndex(of: ":"), let start = raw[..<end].lastIndex(of: ":"),
                      decimal(raw[raw.index(after: start)..<end]), decimal(raw[raw.index(after: end)...]),
                      let parent = aliases[String(raw[..<start])] else { return raw }
                return parent + raw[start...]
            }
            var linkedChanges = [String: Int64](), linkedRetirements = [String: Int64]()
            var linkedTypes = [String: String](), conflicts = Set<String>()
            if linked {
                // This planner uses the profile's direct links. An unresolved chain or
                // cycle can hide a more recent retirement under a different key.
                guard aliases.values.allSatisfy({ !$0.isEmpty && key($0) == $0 }) else { throw Failure.invalid }
                conflicts = Set(ambiguous.map(key))
                for (id, type) in types {
                    let title = key(id)
                    if let prior = linkedTypes.updateValue(type, forKey: title), prior != type { conflicts.insert(title) }
                }
                func protect(_ id: String, _ at: Int64?) {
                    let unit = key(id)
                    linkedChanges[unit] = max(linkedChanges[unit] ?? 0, at ?? 0)
                }
                for (id, at) in visible { protect(id, at) }
                for (id, row) in contexts { protect(id, row.updatedAt) }
                for (id, row) in playback.resumeById ?? [:] { protect(id, row?.updatedAt) }
                for (id, signal) in log {
                    let unit = key(id)
                    protect(id, max(signal.retired, signal.resume_at ?? 0, signal.watched_at ?? 0))
                    linkedRetirements[unit] = max(linkedRetirements[unit] ?? 0, signal.retired)
                }
            }
            var linkedUnits = Set<String>()
            for entry in incoming.entries {
                let id = entry.metaId, unit = entry.videoId
                if linked {
                    let title = key(id), video = key(unit)
                    guard key(video) == video, !conflicts.contains(title),
                          (linkedTypes[title] ?? entry.type) == entry.type,
                          linkedUnits.insert(video).inserted else { throw Failure.invalid }
                    linkedTypes[title] = entry.type
                }
                let context = contexts[unit]
                guard !ambiguous.contains(id), (types[id] ?? entry.type) == entry.type,
                      context == nil || (context?.metaId == id && (context?.videoId ?? id) == unit) else {
                    throw Failure.invalid
                }
                let signal = log[unit]
                let at = Int64(try Date(entry.watchedAt, strategy: .iso8601).timeIntervalSince1970)
                let last = max(visible[unit] ?? 0, context?.updatedAt ?? 0, retired(id, unit),
                               signal?.watched_at ?? 0, signal?.resume_at ?? 0,
                               playback.resumeById?[unit]??.updatedAt ?? 0)
                guard at > max(last, linkedChanges[key(unit)] ?? 0, linkedRetirements[key(id)] ?? 0) else { continue }
                posters[unit] = context?.poster
                let known = [context?.name, saved[id]?.name].compactMap { $0 }.first { !$0.isEmpty && $0 != id }
                let title = entry.title == id ? known ?? entry.title : entry.title
                let duration = entry.durationMs == 0 && (context?.durationMs ?? 0) >= entry.offsetMs
                    ? context?.durationMs ?? 0 : entry.durationMs
                changes.append(Entry(type: entry.type, metaId: id, videoId: unit, title: title,
                                     watchedAt: entry.watchedAt, watched: entry.watched, offsetMs: entry.offsetMs,
                                     durationMs: duration, timesWatched: entry.timesWatched))
            }
            return ImportPlan(entries: changes, unchanged: incoming.entries.count - changes.count, posters: posters)
        }
    }

    struct ImportPlan: Sendable {
        fileprivate let entries: [Entry]
        let unchanged: Int
        fileprivate let posters: [String: String]
        var count: Int { entries.count }

        // Freeze the reviewed units, without freezing local metadata. Confirmation
        // plans them again against the live profile and may further reduce the set.
        func reviewed(from file: PortableWatchHistory) -> PortableWatchHistory {
            let accepted = Set(entries.map(\.videoId))
            return PortableWatchHistory(entries: file.entries.filter { accepted.contains($0.videoId) },
                                        duplicates: file.duplicates, skipped: file.skipped, tracker: file.tracker)
        }

        func document() throws -> Data {
            try PortableWatchHistory(entries: entries, duplicates: 0, skipped: 0).document(preserving: posters)
        }
    }

    static func export(playback: Data, now: Date = Date()) throws -> Self {
        try Snapshot(playback: playback).export(now: now)
    }

    func encoded(as format: Format) throws -> Data {
        guard !entries.isEmpty else { throw Failure.empty }
        let result: Data
        switch format {
        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            result = try encoder.encode(File(format: Self.fileType, version: 1, entries: entries))
        case .csv:
            var data = Data((Self.header.joined(separator: ",") + "\r\n").utf8)
            for row in entries {
                let cells = [row.type, row.metaId, row.videoId, Self.csvText(row.title), row.watchedAt,
                             String(row.watched), String(row.offsetMs), String(row.durationMs), String(row.timesWatched)]
                data.append(contentsOf: (cells.joined(separator: ",") + "\r\n").utf8)
                guard data.count <= Self.maxBytes else { throw Failure.tooLarge }
            }
            result = data
        }
        guard result.count <= Self.maxBytes else { throw Failure.tooLarge }
        return result
    }

    private static let reservedIDs: Set<String> = [
        "__proto__", "prototype", "constructor", "toString", "toLocaleString", "valueOf",
        "hasOwnProperty", "isPrototypeOf", "propertyIsEnumerable", "__defineGetter__",
        "__defineSetter__", "__lookupGetter__", "__lookupSetter__"
    ]
    private static let schemes: Set<String> = ["http", "https", "file", "magnet", "data", "stremiox", "vortx"]

    private static func letterOrDigit(_ c: UInt8) -> Bool {
        (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c)
    }

    static func validID(_ id: String) -> Bool {
        guard id.utf8.count <= 256, let first = id.utf8.first, letterOrDigit(first),
              id.utf8.allSatisfy({ letterOrDigit($0) || [45, 46, 58, 95].contains($0) }) else { return false }
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        return !schemes.contains(parts[0].lowercased()) && parts.allSatisfy {
            !$0.isEmpty && !reservedIDs.contains(String($0))
        }
    }

    static func validTitle(_ value: String) -> Bool {
        guard value.utf8.count <= 1_024, !value.utf8.contains(0), !value.contains("://") else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard let colon = trimmed.firstIndex(of: ":"), schemes.contains(trimmed[..<colon].lowercased()) else { return true }
        // Preserve titles like "Magnet: A Story" while excluding links and bare schemes.
        let suffix = trimmed[trimmed.index(after: colon)...].utf8
        guard suffix.first == 32, let next = suffix.drop(while: { $0 == 32 }).first else { return false }
        return letterOrDigit(next)
    }

    private static func decimal<S: StringProtocol>(_ text: S) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func validUnit(type: String, metaID: String, videoID: String) -> Bool {
        guard type == "movie" || type == "series", validID(metaID), validID(videoID) else { return false }
        if videoID == metaID { return true }
        guard type == "series", videoID.hasPrefix(metaID + ":") else { return false }
        let suffix = videoID.dropFirst(metaID.count + 1).split(separator: ":", omittingEmptySubsequences: false)
        return (1...2).contains(suffix.count) && suffix.allSatisfy { decimal($0) }
    }

    // Compare a strict round trip. Foundation's permissive ISO parsers can normalize e.g. February 30.
    private static func canonicalTime(_ input: String, now: Date) -> String? {
        let bytes = input.utf8
        guard (20...30).contains(bytes.count), bytes.last == 90,
              bytes.allSatisfy({ $0 < 128 }) else { return nil }
        if bytes.count > 20 {
            let fraction = bytes.dropFirst(19).dropLast()
            guard fraction.first == 46, fraction.count > 1,
                  fraction.dropFirst().allSatisfy({ (48...57).contains($0) }) else { return nil }
        }
        let time = String(decoding: bytes.prefix(19), as: UTF8.self) + "Z"
        guard let date = try? Date(time, strategy: .iso8601), date.ISO8601Format() == time,
              date.timeIntervalSince1970 > 0, date.timeIntervalSince(now) <= 86_400 else { return nil }
        return time
    }

    private static func checked(_ rows: [Entry], now: Date, exporting: Bool) throws -> Self {
        guard rows.count <= maxRows else { throw Failure.tooLarge }
        var seen: [String: Entry] = [:]
        var kinds: [String: String] = [:]
        var skipped = 0
        for row in rows {
            guard validUnit(type: row.type, metaID: row.metaId, videoID: row.videoId), validTitle(row.title),
                  (0...31_536_000_000).contains(row.durationMs), (0...31_536_000_000).contains(row.offsetMs),
                  row.durationMs == 0 || row.offsetMs <= row.durationMs, row.watched || row.offsetMs > 0,
                  (0...1_000_000).contains(row.timesWatched),
                  let time = canonicalTime(row.watchedAt, now: now) else {
                if exporting { skipped += 1; continue }
                throw Failure.invalid
            }
            if let kind = kinds[row.metaId], kind != row.type {
                if exporting { skipped += 1; continue }
                throw Failure.invalid
            }
            kinds[row.metaId] = row.type
            let next = Entry(type: row.type, metaId: row.metaId, videoId: row.videoId, title: row.title,
                             watchedAt: time, watched: row.watched, offsetMs: row.offsetMs,
                             durationMs: row.durationMs, timesWatched: row.watched ? max(1, row.timesWatched) : 0)
            if let old = seen[row.videoId] {
                guard old.metaId == next.metaId, old.type == next.type else { throw Failure.invalid }
                if (old.watchedAt, old.watched ? 1 : 0, old.offsetMs, old.timesWatched) >=
                    (next.watchedAt, next.watched ? 1 : 0, next.offsetMs, next.timesWatched) { continue }
            }
            seen[row.videoId] = next
        }
        let sorted = seen.values.sorted { $0.watchedAt == $1.watchedAt ? $0.videoId < $1.videoId : $0.watchedAt > $1.watchedAt }
        return Self(entries: sorted, duplicates: rows.count - skipped - sorted.count, skipped: skipped)
    }

    /// Assemble a new allowlisted watch document. No profile, reset, removal or raw action is deserialized.
    func document(preserving posters: [String: String] = [:]) throws -> Data {
        struct Signal: Encodable { let resume_ms, resume_at, watched_at, times_watched: Int64 }
        struct Context: Encodable {
            let metaId: String
            let videoId: String?
            let name, type: String
            let poster: String?
            let durationMs, updatedAt: Int64
        }
        struct Document: Encodable { var log: [String: Signal] = [:]; var contexts: [String: Context] = [:] }
        var result = Document()
        for row in entries {
            let seconds = Int64(try Date(row.watchedAt, strategy: .iso8601).timeIntervalSince1970)
            result.log[row.videoId] = Signal(resume_ms: row.offsetMs, resume_at: seconds,
                                              watched_at: row.watched ? seconds : 0, times_watched: row.timesWatched)
            result.contexts[row.videoId] = Context(metaId: row.metaId, videoId: row.videoId == row.metaId ? nil : row.videoId,
                                                    name: row.title, type: row.type, poster: posters[row.videoId],
                                                    durationMs: row.durationMs, updatedAt: seconds)
        }
        return try JSONEncoder().encode(result)
    }

    private static func needsEscape(_ name: String) -> Bool {
        if let first = name.utf8.first, [9, 10, 13].contains(first) { return true }
        guard let first = name.drop(while: \.isWhitespace).first else { return false }
        return "'=+-@".contains(first)
    }
    private static func csvText(_ name: String) -> String {
        let safe = needsEscape(name) ? "'" + name : name
        return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    // The v1 schema has two object shapes, one array and no arbitrary nested values.
    // Parse those tokens directly so duplicate keys and non-integer numeric spellings
    // cannot disappear during dictionary construction or number conversion.
    private struct HistoryJSON {
        let bytes: [UInt8]
        private var index = 0
        private let decoder = JSONDecoder()

        init(_ body: Data) { bytes = Array(body) }

        private mutating func space() {
            while index < bytes.count {
                switch bytes[index] {
                case 9, 10, 13, 32: index += 1
                default: return
                }
            }
        }

        private mutating func take(_ byte: UInt8) -> Bool {
            space()
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        private mutating func string() throws -> String {
            guard take(34) else { throw Failure.invalid }
            let start = index
            var escaped = false
            // The largest decoded field is a 1,024-byte title. Every ASCII
            // character can occupy six input bytes as a JSON Unicode escape.
            while index < bytes.count, index - start <= 6 * 1_024 {
                let byte = bytes[index]
                index += 1
                if byte == 34 {
                    if !escaped { return String(decoding: bytes[start..<(index - 1)], as: UTF8.self) }
                    let token = Data(bytes[(start - 1)..<index])
                    guard let value = try? decoder.decode(String.self, from: token) else { throw Failure.invalid }
                    return value
                }
                guard byte >= 32 else { throw Failure.invalid }
                if byte == 92 {
                    guard index < bytes.count else { throw Failure.invalid }
                    escaped = true
                    index += 1
                }
            }
            throw Failure.invalid
        }

        private mutating func integer(maxDigits: Int = 11) throws -> String {
            space()
            let start = index
            while index < bytes.count, (48...57).contains(bytes[index]) {
                guard index - start < maxDigits else { throw Failure.invalid }
                index += 1
            }
            guard index > start, index == start + 1 || bytes[start] != 48 else { throw Failure.invalid }
            return String(decoding: bytes[start..<index], as: UTF8.self)
        }

        private mutating func boolean() throws -> String {
            space()
            let value = index < bytes.count && bytes[index] == 116 ? "true" : "false"
            for byte in value.utf8 {
                guard index < bytes.count, bytes[index] == byte else { throw Failure.invalid }
                index += 1
            }
            return value
        }

        private mutating func member(_ seen: inout Set<String>) throws -> String {
            let key = try string()
            guard seen.insert(key).inserted, take(58) else { throw Failure.invalid }
            return key
        }

        // The offline Trakt v1 reader accepts an array of history events. Parse only
        // the bounded reference objects, even for events that cannot be imported.
        private mutating func null() throws -> Bool {
            guard take(110) else { return false }
            for c in "ull".utf8 {
                guard index < bytes.count, bytes[index] == c else { throw Failure.invalid }
                index += 1
            }
            return true
        }

        private mutating func number(_ range: ClosedRange<Int64> = 1...9_007_199_254_740_991) throws -> Int64 {
            guard let value = try Int64(integer(maxDigits: 16)), range.contains(value) else { throw Failure.invalid }
            return value
        }

        private mutating func tag() throws -> String {
            let value = try string()
            guard value.range(of: #"^[a-z][a-z0-9_]{0,31}\z"#, options: .regularExpression) != nil else { throw Failure.invalid }
            return value
        }

        private mutating func imdb() throws -> String? {
            guard take(123) else { throw Failure.invalid }
            if take(125) { return nil }
            var seen = Set<String>(), result: String?
            repeat {
                switch try member(&seen) {
                case "imdb":
                    if try !null() {
                        let id = try string()
                        if id.isEmpty { continue }
                        guard id.hasPrefix("tt"), (8...14).contains(id.utf8.count), decimal(id.dropFirst(2)) else {
                            throw Failure.invalid
                        }
                        if id.utf8.contains(where: { (49...57).contains($0) }) { result = id }
                    }
                case "slug":
                    if try !null() {
                        let slug = try string()
                        guard (1...256).contains(slug.utf8.count),
                              slug.utf8.allSatisfy({ letterOrDigit($0) || $0 == 45 || $0 == 95 }) else { throw Failure.invalid }
                    }
                case "trakt", "tmdb", "tvdb", "tvrage":
                    if try !null() { _ = try number() }
                default: throw Failure.invalid
                }
            } while take(44)
            guard take(125) else { throw Failure.invalid }
            return result
        }

        private struct Subject {
            var id, title: String?
            var season, number: Int64?
        }

        private static let unsafe = #"(?i)[\x00-\x1f\x7f-\x9f\u2028-\u202e\u2066-\u2069]|[<>\\]|//|www\.|(?:https?|magnet|file|data|javascript|mailto|vortx|stremiox):\S|\b(?:bearer\s+\S|(?:auth(?:orization)?|access|session|cookie|(?:(?:access|refresh|auth|id)[_-]?)?token|password|(?:client[_-]?)?secret|(?:api[_-]?)?key|credentials?)\s*[:=])|[a-z0-9_-]{32,}|\S+@\S+\.\S+"#

        private mutating func subject(episode: Bool = false) throws -> Subject? {
            if try null() { return nil }
            guard take(123) else { throw Failure.invalid }
            var seen = Set<String>(), result = Subject()
            if take(125) { return result }
            repeat {
                switch try member(&seen) {
                case "ids": if try !null() { result.id = try imdb() }
                case "title":
                    if try !null() {
                        let title = try string()
                        guard title.utf8.count <= 1024,
                              title.range(of: Self.unsafe, options: .regularExpression) == nil else { throw Failure.invalid }
                        result.title = title
                    }
                case "year" where !episode: if try !null() { _ = try number(0...9999) }
                case "season" where episode: if try !null() { result.season = try number(0...9999) }
                case "number" where episode: if try !null() { result.number = try number(1...99999) }
                default: throw Failure.invalid
                }
            } while take(44)
            guard take(125) else { throw Failure.invalid }
            return result
        }

        private mutating func event(now: Date, claims: inout [Int64: String]) throws -> (Int64?, Entry)? {
            guard take(123) else { throw Failure.invalid }
            var seen = Set<String>(), id: Int64?, kind: String?, watchedAt: String?, action: String?
            var movie: Subject?, show: Subject?, episode: Subject?
            var fraction = ""
            repeat {
                switch try member(&seen) {
                case "id": if try !null() { id = try number() }
                case "type": kind = try tag()
                case "action": if try !null() { action = try tag() }
                case "watched_at":
                    let raw = try string()
                    watchedAt = canonicalTime(raw, now: now)
                    fraction = String(raw.dropFirst(20).dropLast())
                    while fraction.last == "0" { fraction.removeLast() }
                case "movie": movie = try subject()
                case "show": show = try subject()
                case "episode": episode = try subject(episode: true)
                default: throw Failure.invalid
                }
            } while take(44)
            guard take(125), let kind, let watchedAt,
                  (movie == nil && kind != "movie") || (show == nil && episode == nil),
                  kind != "episode" || movie == nil else { throw Failure.invalid }
            // Reserve the event ID before skipping an unsupported action or
            // missing title. Only storage rounds the source instant to seconds.
            if let id {
                let claim = [kind, movie?.id ?? "", show?.id ?? "", episode?.season?.description ?? "",
                             episode?.number?.description ?? "", watchedAt, fraction].joined(separator: "|")
                if let prior = claims.updateValue(claim, forKey: id), prior != claim { throw Failure.invalid }
            }
            let source = kind == "movie" ? movie : kind == "episode" ? show : nil
            guard action == nil || ["watch", "scrobble", "checkin"].contains(action ?? ""),
                  let meta = source?.id, let title = source?.title else { return nil }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty && trimmed != meta else { return nil }
            var unit = meta
            if kind == "episode" {
                guard let season = episode?.season, let number = episode?.number else { return nil }
                unit += ":\(season):\(number)"
            }
            return (id, Entry(type: kind == "movie" ? "movie" : "series", metaId: meta, videoId: unit,
                              title: title, watchedAt: watchedAt, watched: true, offsetMs: 0, durationMs: 0, timesWatched: 1))
        }

        mutating func readTrakt(now: Date) throws -> PortableWatchHistory {
            guard take(91), !take(93) else { throw Failure.invalid }
            var claims = [Int64: String](), counted = Set<Int64>()
            var seconds = Set<String>(), identified = Set<String>()
            var events: [Entry] = [], plays = [String: Int64]()
            var rows = 0, skipped = 0, duplicates = 0
            repeat {
                guard rows < maxRows else { throw Failure.tooLarge }
                rows += 1
                guard let (id, entry) = try event(now: now, claims: &claims) else { skipped += 1; continue }
                if let id, !counted.insert(id).inserted { duplicates += 1; continue }
                let second = entry.videoId + "|" + entry.watchedAt
                // ID-less events provide at most one play per second. Distinct
                // IDs in that second still represent separate completed plays.
                let distinct = seconds.insert(second).inserted || (id != nil && identified.contains(second))
                if id != nil { identified.insert(second) }
                guard distinct else { duplicates += 1; continue }
                plays[entry.videoId, default: 0] += 1
                events.append(entry)
            } while take(44)
            guard take(93) else { throw Failure.invalid }
            space()
            guard index == bytes.count else { throw Failure.invalid }
            let units = try checked(events, now: now, exporting: false)
            let entries = units.entries.map { row in
                Entry(type: row.type, metaId: row.metaId, videoId: row.videoId, title: row.title,
                      watchedAt: row.watchedAt, watched: true, offsetMs: 0, durationMs: 0,
                      timesWatched: plays[row.videoId] ?? 1)
            }
            return PortableWatchHistory(entries: entries, duplicates: duplicates, skipped: skipped, tracker: true)
        }

        private mutating func entry() throws -> Entry {
            guard take(123) else { throw Failure.invalid }
            var seen = Set<String>()
            var fields = [String](repeating: "", count: header.count)
            repeat {
                let key = try member(&seen)
                guard let column = header.firstIndex(of: key) else { throw Failure.invalid }
                switch column {
                case 0...4: fields[column] = try string()
                case 5: fields[column] = try boolean()
                default: fields[column] = try integer()
                }
            } while take(44)
            guard take(125), seen.count == header.count else { throw Failure.invalid }
            return try record(fields, csv: false)
        }

        mutating func read() throws -> [Entry] {
            guard take(123) else { throw Failure.invalid }
            var seen = Set<String>(), rows: [Entry] = []
            repeat {
                switch try member(&seen) {
                case "format":
                    guard try string() == fileType else { throw Failure.invalid }
                case "version":
                    guard try integer() == "1" else { throw Failure.invalid }
                case "entries":
                    guard take(91) else { throw Failure.invalid }
                    if !take(93) {
                        repeat {
                            guard rows.count < maxRows else { throw Failure.tooLarge }
                            rows.append(try entry())
                        } while take(44)
                        guard take(93) else { throw Failure.invalid }
                    }
                default: throw Failure.invalid
                }
            } while take(44)
            guard seen.count == 3, take(125) else { throw Failure.invalid }
            space()
            guard index == bytes.count else { throw Failure.invalid }
            return rows
        }
    }

    private static func record(_ fields: [String], csv: Bool) throws -> Entry {
        guard fields.count == header.count, let watched = Bool(fields[5]),
              decimal(fields[6]), let offset = Int64(fields[6]),
              decimal(fields[7]), let duration = Int64(fields[7]),
              decimal(fields[8]), let plays = Int64(fields[8]) else { throw Failure.invalid }
        var title = fields[3]
        if csv, title.first == "'", needsEscape(String(title.dropFirst())) { title.removeFirst() }
        return Entry(type: fields[0], metaId: fields[1], videoId: fields[2], title: title,
                     watchedAt: fields[4], watched: watched, offsetMs: offset, durationMs: duration, timesWatched: plays)
    }

    // Parse UTF-8 bytes rather than splitting lines. CRLF is one Swift Character and can be inside a title.
    private static func parseCSV(_ bytes: Data) throws -> [Entry] {
        var result: [Entry] = [], fields: [String] = [], cell: [UInt8] = []
        var inQuotes = false, closed = false, afterCR = false, hasHeader = false
        func finishField() throws {
            guard fields.count < header.count, let value = String(bytes: cell, encoding: .utf8) else { throw Failure.invalid }
            fields.append(value)
            cell.removeAll(keepingCapacity: true)
            closed = false
        }
        func finishRow() throws {
            try finishField()
            defer { fields.removeAll(keepingCapacity: true) }
            if !hasHeader {
                guard fields == header else { throw Failure.invalid }
                hasHeader = true
                return
            }
            guard result.count < maxRows else { throw Failure.tooLarge }
            result.append(try record(fields, csv: true))
        }
        for byte in bytes {
            if afterCR {
                guard byte == 10 else { throw Failure.invalid }
                afterCR = false
                continue
            }
            if inQuotes {
                if byte == 34 { closed = true; inQuotes = false }
                else { cell.append(byte) }
            } else if byte == 34 {
                if closed { cell.append(34); closed = false }
                else if !cell.isEmpty { throw Failure.invalid }
                inQuotes = true
            } else if byte == 44 { try finishField() }
            else if byte == 13 || byte == 10 { try finishRow(); afterCR = byte == 13 }
            else if closed { throw Failure.invalid }
            else { cell.append(byte) }
            guard cell.count <= 1_025 else { throw Failure.invalid }
        }
        guard !inQuotes, !afterCR else { throw Failure.invalid }
        if !fields.isEmpty || !cell.isEmpty || closed { try finishRow() }
        return result
    }
}
