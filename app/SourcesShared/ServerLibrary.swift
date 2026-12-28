import Foundation
import CoreFoundation

/// Read-only facts for a single authorized movie or series shelf. A row is not a
/// playback grant or evidence that any other title is missing from the server.
enum ServerLibrary {
    static let limit = 48
    enum Kind: String, Hashable, CaseIterable, Sendable { case movie, series }
    enum Order: Hashable, CaseIterable, Sendable { case title, added, released }
    struct Query: Hashable, Sendable {
        var kind: Kind = .movie
        var offset = 0
        var search = ""
        var order: Order = .title
    }
    struct Credit: Hashable, Sendable {
        let type: String
        let id: String
    }
    struct Row: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        var genres: [String] = []
        var played: Bool?
        var added: Date?
        var released: Date?
        var credits = Set<Credit>()
        var route: String? {
            credits.first { $0.id.hasPrefix("tt") }?.id ?? credits.first?.id
        }
    }
    struct Page: Sendable {
        let rows: [Row]
        let next: Int?
        let total: Int?
    }
    enum Genre: Hashable { case all, unknown, named(String) }
    enum Recency: CaseIterable { case all, added, released, unknownAdded, unknownRelease }
    enum Watch: CaseIterable { case all, played, unwatched, unknown }
    struct Filter: Equatable {
        var search = ""
        var prefix = false
        var genre = Genre.all
        var date = Recency.all
        var watch = Watch.all
    }

    private static func fold(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Only the visible page is projected. Index entries point at real, focusable
    /// rows, and filters can be cleared even when their last matching row goes away.
    struct Projection {
        let rows: [Row]
        let genres: [String]
        let initials: [String]
        private let targets: [String: String]
        func firstID(for initial: String) -> String? { targets[initial] }

        init(_ page: [Row], filter: Filter, now: Date = Date()) {
            let term = fold(filter.search)
            let today = floor(now.timeIntervalSince1970 / 86_400)
            func recent(_ date: Date?) -> Bool {
                guard let date else { return false }
                return (0..<30).contains(today - floor(date.timeIntervalSince1970 / 86_400))
            }
            var labels = [String: String]()
            if case .named(let name) = filter.genre { labels[fold(name)] = name }
            var matched = [Row](), letters = [String](), first = [String: String]()
            for row in page {
                for name in row.genres where labels[fold(name)] == nil { labels[fold(name)] = name }
                switch filter.genre {
                case .all: break
                case .unknown: guard row.genres.isEmpty else { continue }
                case .named(let name): guard row.genres.contains(where: { fold($0) == fold(name) }) else { continue }
                }
                switch filter.date {
                case .all: break
                case .added: guard recent(row.added) else { continue }
                case .released: guard recent(row.released) else { continue }
                case .unknownAdded: guard row.added == nil else { continue }
                case .unknownRelease: guard row.released == nil else { continue }
                }
                switch filter.watch {
                case .all: break
                case .played: guard row.played == true else { continue }
                case .unwatched: guard row.played == false else { continue }
                case .unknown: guard row.played == nil else { continue }
                }
                let title = fold(row.title.addonDisplayText.withoutDisplayIsolates)
                guard term.isEmpty || (filter.prefix ? title.hasPrefix(term) : title.contains(term)) else { continue }
                let letter = title.first.flatMap { $0.isLetter ? String($0).uppercased() : nil } ?? "#"
                if first[letter] == nil {
                    letters.append(letter)
                    first[letter] = row.id
                }
                matched.append(row)
            }
            rows = matched
            genres = labels.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            initials = letters.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            targets = first
        }
    }

    enum Failure: Error { case invalidPage }

    /// A field with the wrong shape remains unknown. In particular NSNumber's
    /// usual Bool/Int bridging must not convert an absent or malformed play flag.
    private static func integer(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let count = Int(exactly: n.doubleValue), count >= 0 else { return nil }
        return count
    }

    static func label(_ raw: Any?, token: String) -> String? {
        guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.utf8.count <= 192, !token.isEmpty, text.isPublicProviderCaption,
              text.passesDisplayCheck({ value in
                  !value.contains(token) && !value.contains("/") && !value.contains("\\") &&
                      value.range(of: #"[?&#]\S*=|%2f|%5c|\.(mkv|mp4|m4v|avi|mov|ts|m2ts|mts|webm|wmv|flv|mpg|mpeg|ogv|3gp|vob|divx|iso|strm)\s*($|[?#])"#,
                                  options: [.caseInsensitive, .regularExpression]) == nil
              }) else { return nil }
        return text
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String, (10...40).contains(text.utf8.count) else { return nil }
        let prefix = text.prefix(10)
        guard prefix.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}/#) != nil,
              let day = try? Date(String(prefix), strategy: .iso8601.year().month().day()),
              day.formatted(.iso8601.year().month().day()) == prefix else { return nil }
        if text.count == 10 { return day }
        guard text.dropFirst(10).wholeMatch(of: #/T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]{1,9})?(?:Z|[+-](?:0[0-9]|1[0-3]):[0-5][0-9]|[+-]14:00)/#) != nil
        else { return nil }
        return try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains(".")))
    }

    private static func credits(_ fields: [String: Any], plex: Bool, kind: Kind, token: String) -> Set<Credit> {
        var ids = [String: Set<String>]()
        if plex {
            let values = (fields["Guid"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
            for value in values + [fields["guid"] as? String ?? ""] {
                let parts = value.components(separatedBy: "://")
                if parts.count == 2 { ids[parts[0].lowercased(), default: []].insert(parts[1]) }
            }
        } else if let values = fields["ProviderIds"] as? [String: Any] {
            for (key, value) in values { ids[key.lowercased(), default: []].insert(value as? String ?? "") }
        }
        var result = Set<Credit>()
        for key in ["imdb", "tmdb"] {
            guard let candidates = ids[key] else { continue }
            guard candidates.count == 1, let value = candidates.first else { return [] }
            if key == "imdb" {
                guard value.wholeMatch(of: #/tt[0-9]{5,12}/#) != nil, value.dropFirst(2).contains(where: { $0 != "0" }) else { continue }
            } else {
                guard value.wholeMatch(of: #/[1-9][0-9]{0,9}/#) != nil else { continue }
            }
            let id = key == "imdb" ? value : "tmdb:" + value
            if !id.contains(token) { result.insert(Credit(type: kind.rawValue, id: id)) }
        }
        return result
    }

    // Jellyfin may return its UUIDs with or without hyphens. Opaque identifiers
    // retain exact spelling and case, including non-GUID server identifiers.
    private static func canonicalID(_ value: String) -> String {
        guard value.wholeMatch(of: #/[0-9a-fA-F]{32}|[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}/#) != nil
        else { return value }
        return value.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private static func matches(_ supplied: Any?, _ expected: String?) -> Bool {
        guard let supplied else { return true }
        guard let value = supplied as? String, let expected, !expected.isEmpty else { return false }
        return canonicalID(value).utf8.elementsEqual(canonicalID(expected).utf8)
    }

    private static func itemID(_ item: [String: Any], plex: Bool) -> String? {
        if plex {
            let value = item["ratingKey"]
            if let key = value as? String, let number = Int64(key), number > 0 { return String(number) }
            if let number = integer(value), number > 0 { return String(number) }
            return nil
        }
        guard let id = item["Id"] as? String, id.wholeMatch(of: #/[A-Za-z0-9-]{1,128}/#) != nil else { return nil }
        return canonicalID(id)
    }

    static func decode(_ data: Data, plex: Bool, query: Query, watchAccess: Bool, token: String,
                       user: String? = nil, machine: String? = nil) throws -> Page {
        let root = try VortxProfileOverlayWitness.decodeObject(json: data)
        guard (0...Int(Int32.max) - limit).contains(query.offset),
              let body = plex ? root["MediaContainer"] as? [String: Any] : root,
              matches(body[plex ? "machineIdentifier" : "ServerId"], machine), matches(body["UserId"], user),
              let entries = body[plex ? "Metadata" : "Items"] as? [Any] ??
                (plex && body["Metadata"] == nil && integer(body["size"]) == 0 ? [] : nil),
              entries.count <= limit
        else { throw Failure.invalidPage }
        let start = body[plex ? "offset" : "StartIndex"]
        let count = body[plex ? "totalSize" : "TotalRecordCount"]
        let total = integer(count)
        let end = query.offset + entries.count
        guard start == nil || integer(start) == query.offset,
              !plex || body["size"] == nil || integer(body["size"]) == entries.count,
              count == nil || total.map({ $0 >= end && $0 <= Int32.max && (!entries.isEmpty || $0 == end) }) == true
        else { throw Failure.invalidPage }
        let more = total.map { $0 > end } ?? (entries.count == limit)
        let expected = plex ? (query.kind == .movie ? "movie" : "show") : (query.kind == .movie ? "Movie" : "Series")
        var rows = [Row](), seen = Set<String>(), conflicts = Set<String>()
        for entry in entries {
            try Task.checkCancellation()
            guard let item = entry as? [String: Any],
                  let id = itemID(item, plex: plex), !id.contains(token) else { continue }
            guard seen.insert(id).inserted else { conflicts.insert(id); continue }
            let userData = item["UserData"] as? [String: Any]
            guard item[plex ? "type" : "Type"] as? String == expected,
                  matches(item[plex ? "machineIdentifier" : "ServerId"], machine), matches(item["UserId"], user),
                  matches(userData?["UserId"], user), matches(userData?["ItemId"], id),
                  item["LocationType"] as? String != "Virtual", item["LocationType"] as? String != "Offline",
                  item["IsPlaceHolder"] as? Bool != true, item["IsVirtualItem"] as? Bool != true,
                  item["PlayAccess"] == nil || item["PlayAccess"] as? String == "Full",
                  let title = label(item[plex ? "title" : "Name"], token: token) else { continue }
            var row = Row(id: id, title: title)
            row.credits = credits(item, plex: plex, kind: query.kind, token: token)
            let genres = plex ? (item["Genre"] as? [[String: Any]])?.compactMap { $0["tag"] as? String }
                              : item["Genres"] as? [String]
            var keys = Set<String>()
            for entry in (genres ?? []).prefix(32) {
                if let name = label(entry, token: token), keys.insert(fold(name)).inserted { row.genres.append(name) }
            }
            if plex {
                if let seconds = integer(item["addedAt"]), (1...253_402_300_799).contains(seconds) {
                    row.added = Date(timeIntervalSince1970: Double(seconds))
                }
                row.released = date(item["originallyAvailableAt"])
                if watchAccess { row.played = integer(item["viewCount"]).map { $0 > 0 } }
            } else {
                row.added = date(item["DateCreated"])
                row.released = date(item["PremiereDate"])
                if watchAccess, let flag = userData?["Played"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() {
                    row.played = flag.boolValue
                }
            }
            rows.append(row)
        }
        return Page(rows: rows.filter { !conflicts.contains($0.id) }, next: more ? end : nil, total: total)
    }
}
