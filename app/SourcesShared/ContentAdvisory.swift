import CryptoKit
import Foundation

/// Only explicit guide edits are stored. Opening a detail page or playing a video never
/// records a visit. Raw IDs, titles, provider names, links and notes stay out of the document.
struct ContentAdvisory: Codable, Equatable {
    enum Category: String, CaseIterable, Codable {
        case violence, sex, language, substances, frightening

        init?(field: String) {
            switch field.lowercased() {
            case "violence": self = .violence
            case "sex", "sex and nudity", "sex & nudity": self = .sex
            case "language": self = .language
            case "substances": self = .substances
            case "frightening", "frightening scenes": self = .frightening
            default: return nil
            }
        }
    }
    enum Severity: String, CaseIterable, Codable { case mild, moderate, severe }
    enum Duration: Int, CaseIterable, Codable { case detailOnly = 0, five = 5, ten = 10, fifteen = 15 }
    enum Source { case personal, metadata }

    struct Signal: Codable, Equatable {
        var severity: Severity
        var spoiler: Bool
    }

    struct Storage {
        private static let prefix = "vortx.local.contentAdvisories.v1."
        private let suffix: String

        init(account: UUID) {
            suffix = "." + Data(SHA256.hash(data: Data(account.uuidString.utf8))).base64EncodedString()
        }

        func key(_ id: UUID) -> String { Self.prefix + id.uuidString + suffix }

        /// A confirmed retirement removes only this account's exact guide key.
        func omitted(in keys: some Sequence<String>, retaining live: Set<UUID>, owner: UUID, active: UUID) -> [String] {
            guard live.contains(owner), live.contains(active) else { return [] }
            return keys.filter { key in
                guard key.hasPrefix(Self.prefix), key.hasSuffix(suffix),
                      let id = UUID(uuidString: String(key.dropFirst(Self.prefix.count).prefix(36))) else { return false }
                return !live.contains(id) && key == self.key(id)
            }
        }

        func tombstoned(_ deleted: Set<String>, owner: UUID) -> [String] {
            deleted.compactMap { id in
                guard let uuid = UUID(uuidString: id), uuid != owner else { return nil }
                return key(uuid)
            }
        }
    }

    struct Subject: Hashable {
        let key: String
        let titleKey: String
        private let video: Data?
        private let season: Int?
        private let episode: Int?
        var isEpisode: Bool { video != nil }

        /// Match UTF-8 bytes including case, namespace and separators. Missing coordinates,
        /// a partial pair or an episode sharing the series ID must never widen to a series.
        init?(type: String, id: String, videoID: String? = nil, season: Int? = nil, episode: Int? = nil) {
            func valid(_ value: String) -> Bool {
                (1...512).contains(value.utf8.count) && !value.contains("://") &&
                    value.rangeOfCharacter(from: .controlCharacters) == nil &&
                    value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard (type == "movie" || type == "series"), valid(id) else { return nil }
            self.season = season
            self.episode = episode
            titleKey = Self.digest([type, id])
            if type == "series", let videoID {
                guard valid(videoID), !videoID.utf8.elementsEqual(id.utf8),
                      let season, let episode, season >= 0, episode >= 0 else { return nil }
                video = Data(videoID.utf8)
                key = Self.digest([type, id, videoID, String(season), String(episode)])
            } else {
                guard season == nil, episode == nil,
                      videoID == nil || (type == "movie" && videoID?.utf8.elementsEqual(id.utf8) == true) else { return nil }
                video = nil
                key = titleKey
            }
        }

        private static func digest(_ parts: [String]) -> String {
            let packed = parts.map { String($0.utf8.count) + ":" + $0 }.joined()
            return Data(SHA256.hash(data: Data(packed.utf8))).base64EncodedString()
        }

        private func matchingVideo(in item: CoreMetaItem) -> CoreVideo? {
            guard let video, let videos = item.videos else { return nil }
            var matched: CoreVideo?
            for row in videos {
                let sameID = video.elementsEqual(row.id.utf8)
                let samePosition = row.season == season && row.episode == episode
                if sameID || samePosition {
                    guard sameID, samePosition, matched == nil, row.advisoryScope.allows(item.id) else { return nil }
                    matched = row
                }
            }
            return matched
        }

        func matches(_ item: CoreMetaItem?) -> Bool {
            guard let item, !item.indicatesLive,
                  Subject(type: item.type, id: item.id)?.key == titleKey else { return false }
            return !isEpisode || matchingVideo(in: item) != nil
        }

        func metadata(_ item: CoreMetaItem?) -> [Category: Signal] {
            guard let item, !item.indicatesLive,
                  Subject(type: item.type, id: item.id)?.key == titleKey else { return [:] }
            let supplied = isEpisode ? matchingVideo(in: item)?.contentAdvisories : item.contentAdvisories
            var fields: [Category: Signal] = [:]
            var disputed = Set<Category>()
            func accept(_ name: String, _ level: String, _ spoiler: Bool) {
                guard let category = Category(field: name), let severity = Severity(rawValue: level.lowercased()),
                      !disputed.contains(category) else { return }
                if let old = fields[category], old.severity != severity {
                    disputed.insert(category)
                    fields[category] = nil
                    return
                }
                fields[category] = .init(severity: severity, spoiler: spoiler || fields[category]?.spoiler == true)
            }
            // A truncated tail could carry a conflict or a spoiler flag on an earlier category.
            if let supplied {
                guard let rows = supplied.rows else { return [:] }
                for row in rows { accept(row.category, row.severity, row.spoiler) }
            }
            if !isEpisode, let links = item.links {
                guard links.count <= 256 else { return [:] }
                for link in links where link.category.utf8.count <= 24 && link.name.utf8.count <= 80 {
                    guard let spoiler = link.advisorySpoiler,
                          ["content advisory", "content advisories"].contains(link.category.lowercased()) else { continue }
                    let parts = link.name.split(separator: ":", omittingEmptySubsequences: false)
                    if parts.count == 2 {
                        accept(parts[0].trimmingCharacters(in: .whitespaces), parts[1].trimmingCharacters(in: .whitespaces), spoiler)
                    }
                }
            }
            return fields
        }
    }

    struct Row: Equatable {
        let category: Category
        let severity: Severity
        let source: Source
    }

    struct Report: Equatable {
        var rows: [Row] = []
        var unavailable: [Category] = []
        var hidden = false
    }

    var enabled = false
    var categories = Set(Category.allCases)
    var duration = Duration.ten
    var revealAtStart = false
    private var personal: [String: [Category: Signal]] = [:]

    func personal(_ category: Category, on subject: Subject) -> Signal? {
        personal[subject.key]?[category]
    }

    mutating func set(_ value: Signal?, for category: Category, on subject: Subject) {
        personal[subject.key, default: [:]][category] = value
        if personal[subject.key]?.isEmpty == true { personal[subject.key] = nil }
    }

    func report(_ subject: Subject, metadata: CoreMetaItem?, reveal: Bool) -> Report? {
        guard enabled, !categories.isEmpty else { return nil }
        let supplied = subject.metadata(metadata)
        var report = Report()
        for category in Category.allCases where categories.contains(category) {
            let mine = personal(category, on: subject)
            guard let signal = mine ?? supplied[category] else {
                report.unavailable.append(category)
                continue
            }
            guard reveal || !signal.spoiler else { report.hidden = true; continue }
            report.rows.append(.init(category: category, severity: signal.severity,
                                     source: mine == nil ? .metadata : .personal))
        }
        return report
    }

    func encoded() throws -> Data {
        let data = try JSONEncoder().encode(self)
        guard personal.count <= 500, data.count <= 192 * 1024 else { throw CocoaError(.fileWriteOutOfSpace) }
        return data
    }

    static func read(_ data: Data) -> Self? {
        guard data.count <= 192 * 1024, let guide = try? JSONDecoder().decode(Self.self, from: data),
              guide.personal.count <= 500, guide.personal.allSatisfy({
                  $0.key.utf8.count == 44 && Data(base64Encoded: $0.key)?.count == 32 &&
                      !$0.value.isEmpty && $0.value.count <= Category.allCases.count
              }) else { return nil }
        return guide
    }

    /// Owned by one player presentation. A new source or load token is not a new viewing.
    struct Starts {
        private var seen = Set<String>()
        mutating func accept(_ subject: Subject) -> Bool { seen.insert(subject.key).inserted }
    }
}
