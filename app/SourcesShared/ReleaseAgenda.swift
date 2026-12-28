import Foundation
import CryptoKit

/// The schedule never contains a stream or a playback action. A date without a
/// time denotes the same local day even after the viewer changes time zone.
enum ReleaseAgenda {
    enum Stamp: Codable, Hashable {
        case instant(Date)
        case day(String)

        // Long watch histories can check hundreds of dates in one detail pass.
        // Reuse the value formatters instead of creating ICU formatters for each row.
        static let utcDay = Date.ISO8601FormatStyle().year().month().day()
        private static let seconds = Date.ISO8601FormatStyle()
        private static let fractions = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

        static func parse(_ value: String?) -> Self? {
            guard let value, value.utf8.count <= 48 else { return nil }
            if value.utf8.count == 10 {
                guard let date = try? utcDay.parse(value), utcDay.format(date) == value else { return nil }
                return .day(value)
            }
            guard value.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.[0-9]+)?(Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])\z"#,
                              options: .regularExpression) != nil,
                  parse(String(value.prefix(10))) != nil else { return nil }
            let parser = value.contains(".") ? fractions : seconds
            return (try? parser.parse(value)).map(Self.instant)
        }

        func date(in calendar: Calendar) -> Date {
            switch self {
            case .instant(let date): return date
            case .day(let day):
                let format = ReleaseAgenda.format("yyyy-MM-dd")
                format.timeZone = calendar.timeZone
                return format.date(from: day) ?? .distantPast
            }
        }
    }

    /// A missing date is a legacy episode. Keep an invalid supplied value out of
    /// unattended playback, including after saving a local copy. Never persist the raw label.
    static func automaticEpisodeDate(_ released: String?) -> Date? {
        guard let raw = released?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        guard let stamp = Stamp.parse(raw) else { return .distantFuture }
        switch stamp {
        case .instant(let instant): return instant
        case .day(let day): return (try? Stamp.utcDay.parse(day)) ?? .distantFuture
        }
    }

    static func episodeHasAired(_ released: String?, now: Date = Date()) -> Bool {
        automaticEpisodeDate(released).map { $0 <= now } ?? true
    }

    static func isSaved(removed: Bool?, temp: Bool?, previouslyWatched: Bool?) -> Bool {
        removed != true && temp != true && previouslyWatched != true
    }

    static func libraryKey(_ profileKey: String) -> String { "vortx.releaseLibrary." + profileKey }

    /// A display choice shared by Home and Upcoming. An empty saved library differs from no filter.
    struct LibraryFilter {
        private let members: Set<[String]>?
        var enabled: Bool { members != nil }

        init(library: [[String]] = [], enabled: Bool = false) {
            members = enabled ? Set(library) : nil
        }

        func visible<Row: Identifiable>(_ rows: [Row], type: String, by date: KeyPath<Row, Date>,
                                        now: Date = Date()) -> [Row] where Row.ID == String {
            rows.filter { row in
                row[keyPath: date] > now && (members?.contains([type, row.id]) ?? true)
            }
        }
    }

    /// A matching response supersedes its cached date even if no release now qualifies.
    /// Keep future dates only for individual titles whose metadata could not be read.
    static func merged<Row: Identifiable>(_ fresh: [Row], cached: [Row], unavailable: Set<String>,
                                          by date: KeyPath<Row, Date>, now: Date) -> [Row] where Row.ID == String {
        let fallback = cached.filter { unavailable.contains($0.id) }
        return (fresh + fallback).filter { $0[keyPath: date] > now }
            .sorted { ($0[keyPath: date], $0.id) < ($1[keyPath: date], $1.id) }
    }

    static func boundedIDs(_ ids: [String], maximum: Int) -> [String] {
        guard maximum > 0 else { return [] }
        var result: [String] = [], seen = Set<String>()
        for id in ids where !id.isEmpty && seen.insert(id).inserted {
            result.append(id)
            if result.count == maximum { break }
        }
        return result
    }

    static func digest(_ fields: [String]) -> String {
        let bytes = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(bytes.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    struct Event: Identifiable, Hashable {
        let id: String
        let title: String
        let stamp: Stamp

        init(kind: String, titleID: String, episodeID: String?, title: String, stamp: Stamp, episodeLabel: String? = nil) {
            id = ReleaseAgenda.digest(["release-v1", kind, titleID, episodeID ?? ""])
            self.stamp = stamp
            // Never export a provider's URL, structured identifier or injected calendar property as a name.
            let unsafe = title.utf8.count > 1024 || title.rangeOfCharacter(from: .controlCharacters) != nil
                || title.range(of: #"(?i)([a-z][a-z0-9+.-]*:/{1,2}|www\.|@|[\p{L}0-9-]+\.[a-z]{2,}\b)"#, options: .regularExpression) != nil
                || [titleID, episodeID].compactMap { $0 }.contains { !$0.isEmpty && title.contains($0) }
            let suffix = episodeLabel.flatMap { $0.range(of: #"^S[0-9?]+E[0-9]+$"#, options: .regularExpression) == nil ? nil : " · " + $0 }
            self.title = (unsafe || title.isEmpty ? "Release" : title) + (suffix ?? "")
        }
    }

    static func horizon(from date: Date, calendar: Calendar) -> Date {
        calendar.date(byAdding: .day, value: 45, to: date) ?? date
    }

    static func shift(_ anchor: Date, months: Int, calendar: Calendar) -> Date {
        let start = calendar.dateInterval(of: .month, for: anchor)?.start ?? anchor
        return calendar.date(byAdding: .month, value: months, to: start) ?? start
    }

    static func month(containing date: Date, calendar: Calendar) -> [Date?] {
        let start = shift(date, months: 0, calendar: calendar)
        let blanks = (calendar.component(.weekday, from: start) - calendar.firstWeekday + 7) % 7
        let length = calendar.range(of: .day, in: .month, for: start)?.count ?? 0
        return Array(repeating: nil, count: blanks) + (0..<length).map { calendar.date(byAdding: .day, value: $0, to: start) }
    }

    static func future(_ events: [Event], at now: Date, calendar: Calendar) -> [Event] {
        var seen = Set<String>()
        let end = horizon(from: now, calendar: calendar)
        return events.compactMap { event -> (Event, Date)? in
            let date = event.stamp.date(in: calendar)
            guard date > now, date < end, seen.insert(event.id).inserted else { return nil }
            return (event, date)
        }.sorted { ($0.1, $0.0.id) < ($1.1, $1.0.id) }.map(\.0)
    }

    private static func format(_ pattern: String) -> DateFormatter {
        let result = DateFormatter()
        result.locale = Locale(identifier: "en_US_POSIX")
        result.calendar = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(secondsFromGMT: 0)
        result.dateFormat = pattern
        return result
    }

    /// RFC 5545 counts the continuation space within the 75-octet limit.
    private static func fold(_ line: String) -> String {
        var text = "", count = 0
        for scalar in line.unicodeScalars {
            let size = scalar.utf8.count
            if count + size > 75 { text += "\r\n "; count = 1 }
            text.unicodeScalars.append(scalar)
            count += size
        }
        return text
    }

    static func export(_ events: [Event], selected: Set<String>, authorised: Bool, now: Date, calendar: Calendar) -> Data? {
        guard authorised, !selected.isEmpty else { return nil }
        let picked = future(events, at: now, calendar: calendar).filter { selected.contains($0.id) }
        guard picked.count == selected.count else { return nil }
        let utc = format("yyyyMMdd'T'HHmmss'Z'")
        let created = utc.string(from: now)
        var lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//VortX//Upcoming//EN", "CALSCALE:GREGORIAN"]
        for event in picked {
            let start: String
            switch event.stamp {
            case .day(let day):
                guard Stamp.parse(day) == event.stamp else { return nil }
                start = "DTSTART;VALUE=DATE:" + day.replacingOccurrences(of: "-", with: "")
            case .instant(let date): start = "DTSTART:" + utc.string(from: date)
            }
            let title = event.title.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: ";", with: "\\;").replacingOccurrences(of: ",", with: "\\,")
            lines += ["BEGIN:VEVENT", "UID:" + event.id, "DTSTAMP:" + created, start,
                      "SUMMARY:" + title, "TRANSP:TRANSPARENT", "END:VEVENT"]
        }
        lines.append("END:VCALENDAR")
        return Data((lines.map(fold).joined(separator: "\r\n") + "\r\n").utf8)
    }
}
