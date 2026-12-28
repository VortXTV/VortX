import Foundation

// Apply the same guide policy before and after presenting add-on text.
extension LiveAgendaCaption {
    static func allowsDisplay(_ text: String, event: Bool) -> Bool {
        text.utf8.count <= 1_024 && safe(text, event: event) == text
    }

    static func displayText(_ raw: String, event: Bool) -> String {
        guard raw.passesDisplayCheck({ allowsDisplay($0, event: event) }) else {
            return String(localized: "Event details hidden")
        }
        return raw.addonDisplayText
    }
}

extension LiveGuideChannel {
    var displayedTileName: String {
        let label = LiveAgendaCaption.displayText(localName ?? name, event: isEventListing)
        return localNumber.map { "\($0) · \(label)" } ?? label
    }
}

/// Extra presentation of the existing release response. Nothing here can start
/// a lookup, admit playback or turn a civil date into a timed reminder.
enum ReleaseGrid {
    enum Span: String, CaseIterable {
        case week, month, agenda
    }

    static func shift(_ date: Date, weeks: Int, calendar: Calendar) -> Date {
        let start = calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? calendar.startOfDay(for: date)
        return calendar.date(byAdding: .weekOfYear, value: weeks, to: start) ?? start
    }

    static func week(containing date: Date, calendar: Calendar) -> [Date] {
        let start = shift(date, weeks: 0, calendar: calendar)
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }

    static func window(now: Date, calendar: Calendar) -> Range<Date> {
        calendar.startOfDay(for: now)..<ReleaseAgenda.horizon(from: now, calendar: calendar)
    }

    struct Episode {
        let id: String
        let season: Int?
        let episode: Int?
        let parentAllowed: Bool
        var coordinate: [Int]? {
            guard let season, let episode else { return nil }
            return [season, episode]
        }
    }

    /// Count conflicts before filtering by date. An older or undated duplicate
    /// is still a second possible target for guide actions and player evidence.
    static func verified(_ videos: [Episode], series: String) -> Set<Int> {
        let ids = Dictionary(grouping: videos, by: \.id)
        let coordinates = Dictionary(grouping: videos.compactMap(\.coordinate), by: { $0 })
        return Set(videos.indices.filter { index in
            let video = videos[index]
            guard video.parentAllowed, !video.id.isEmpty, video.id != series, ids[video.id]?.count == 1,
                  let season = video.season, let episode = video.episode,
                  (0...9999).contains(season), (1...99999).contains(episode),
                  coordinates[[season, episode]]?.count == 1 else { return false }
            if video.id.range(of: #"^tt[0-9]"#, options: .regularExpression) != nil {
                return video.id == "\(series):\(season):\(episode)"
            }
            return !video.id.hasPrefix(series + ":") || video.id == "\(series):\(season):\(episode)"
        })
    }

    static func verified(_ meta: CoreMetaItem) -> Set<Int> {
        guard meta.permitsRelease, !meta.indicatesLive, meta.type == "series" else { return [] }
        return verified((meta.videos ?? []).map {
            Episode(id: $0.id, season: $0.season, episode: $0.episode,
                    parentAllowed: $0.permitsRelease && $0.releaseScope.allows(meta.id))
        }, series: meta.id)
    }

    enum Kind: String, CaseIterable {
        case movie, episode, theatrical, digital, streaming, physical, broadcast, premiere

        var label: String {
            switch self {
            case .movie: return String(localized: "Movie")
            case .episode: return String(localized: "Episode")
            case .theatrical: return String(localized: "In cinemas")
            case .digital: return String(localized: "Digital")
            case .streaming: return String(localized: "Streaming")
            case .physical: return String(localized: "Physical release")
            case .broadcast: return String(localized: "Broadcast")
            case .premiere: return String(localized: "Premiere")
            }
        }
    }

    struct Coverage: Equatable {
        let kind: Kind
        var media: Kind?
        var provider: String?
        var region: String?
        var description: String?

        var cached: Self { Self(kind: media ?? kind) }

        func matches(_ selected: Kind) -> Bool { kind == selected || media == selected }
    }

    struct Filter: Equatable {
        var kind: Kind?
        var provider: String?
        var region: String?

        func includes(_ value: Coverage) -> Bool {
            (kind.map(value.matches) ?? true) && (provider == nil || provider == value.provider)
                && (region == nil || region == value.region)
        }

        mutating func reconcile(_ values: [Coverage]) {
            if let kind, !values.contains(where: { $0.matches(kind) }) { self.kind = nil }
            if !values.contains(where: { $0.provider == provider }) { provider = nil }
            if !values.contains(where: { $0.region == region }) { region = nil }
        }
    }

    /// Never expose an add-on address, credential-like query or control sequence
    /// as the name of an installed provider or as a release description.
    static func caption(_ value: String?, limit: Int = 400, permits: (String) -> Bool = { _ in true }) -> String? {
        guard let value, value.utf8.count <= 4_096, limit > 0 else { return nil }
        func safe(_ text: String) -> Bool {
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                text.rangeOfCharacter(from: .controlCharacters) == nil &&
                text.range(of: #"(?i)(://|www\.|@|[?&]\w+=|[\p{L}0-9-]+\.[a-z]{2,}\b)"#, options: .regularExpression) == nil &&
                permits(text)
        }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.passesDisplayCheck(safe) else { return nil }
        // A shortened token can decode differently or turn a suffix into a domain.
        let prefix = text.prefix(limit)
        if prefix.endIndex == text.endIndex { return text }
        let shortened = String(prefix)
        return shortened.passesDisplayCheck(safe) ? shortened : nil
    }

    static func liveCaption(_ value: String, event: Bool = false, limit: Int = 1_024) -> String? {
        let raw = caption(value, limit: limit) { text in
            LiveAgendaCaption.allowsDisplay(text, event: event)
        }
        return raw?.addonDisplayText
    }

    static func stationName(_ station: LiveGuideChannel) -> String {
        liveCaption(station.guideName, event: station.isEventListing) ?? String(localized: "Event details hidden")
    }

    struct Metadata {
        let blocked: Bool
        private let provider: String?
        private let movie: [String: Any]?
        private let videos: [[String: Any]]?
        private static let regions = Set(Locale.Region.isoRegions.map(\.identifier))

        init(data: Data, provider: String?) {
            self.provider = provider
            struct Flags: Decodable {
                let allowed: Bool
                private enum Key: CodingKey { case meta }
                init(from decoder: Decoder) throws {
                    let root = try decoder.container(keyedBy: Key.self)
                    allowed = try CoreVideo.ReleasePermission(from: decoder).allowed &&
                        root.decode(CoreVideo.ReleasePermission.self, forKey: .meta).allowed
                }
            }
            blocked = (try? JSONDecoder().decode(Flags.self, from: data).allowed) != true
            let json = data.count <= 4_194_304
                ? (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] : nil
            movie = json?["meta"] as? [String: Any]
            videos = movie?["videos"] as? [[String: Any]]
        }

        var live: Bool {
            guard let movie else { return true }
            func marked(_ row: [String: Any]) -> Bool {
                var layers = [row]
                for key in ["behaviorHints", "behavior_hints"] where row[key] != nil {
                    if let hints = row[key] as? [String: Any] { layers.append(hints) }
                }
                return layers.contains { value in
                    let type = (value["type"] as? String)?.lowercased() ?? ""
                    if LiveGuideChannel.isLinearType(type) || ["sport", "sports", "event", "events"].contains(type) { return true }
                    return ["live", "isLive", "is_live", "scheduled", "isScheduled", "is_scheduled",
                            "hasScheduledVideos", "has_scheduled_videos"].contains { value[$0] as? Bool == true }
                }
            }
            if marked(movie) { return true }
            for key in ["videos", "trailerStreams"] where movie[key] != nil && !(movie[key] is NSNull) {
                guard let children = movie[key] as? [[String: Any]], !children.contains(where: marked) else { return true }
            }
            return false
        }

        func coverage(episode: Int?) -> Coverage {
            let fallback: Kind = episode == nil ? .movie : .episode
            let fields: [String: Any]?
            if let episode {
                fields = videos?.indices.contains(episode) == true ? videos?[episode] : nil
            } else { fields = movie }
            guard let fields, let provider else { return Coverage(kind: fallback) }
            let raw = (fields["releaseKind"] ?? fields["releaseType"]) as? String
            let kind = raw.flatMap { Kind(rawValue: $0.lowercased()) }
            let regionFields = ["releaseRegion", "releaseCountry"].compactMap { fields[$0] }
            let regions = Set(regionFields.map { ($0 as? String)?.uppercased() ?? "" })
            let region = regions.count == 1 ? regions.first.flatMap {
                $0.utf8.count == 2 && Self.regions.contains($0) ? $0 : nil
            } : nil
            let text = (fields["releaseDescription"] ?? fields[episode == nil ? "description" : "overview"]) as? String
            return Coverage(kind: kind == .movie || kind == .episode ? fallback : kind ?? fallback,
                            media: fallback, provider: provider, region: region, description: caption(text))
        }
    }
}
