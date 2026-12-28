import Foundation
import CryptoKit
import os

/// The TV guide: channels down the side, a few hours of programmes across, built from the schedule each live
/// channel's add-on already publishes in its meta (`videos`, one per programme, `released` = start time; the
/// VortX IPTV converter fills it from the playlist's XMLTV). Schedules load lazily, only for the rows on screen.
/// Android implements the same rules in `LiveGuide.kt`.
struct LiveGuideChannel: Identifiable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "LiveGuideChannel" }
    var debugDescription: String { description }

    let id: String
    let type: String
    let name: String
    let logo: String?
    /// The add-on transport URL (`.../manifest.json`) whose catalog listed this channel.
    let addonBase: String
    /// A manifest may contain a credential. Keep it out of navigation, preferences and reminder keys.
    let stationKey: String
    fileprivate(set) var legacyKey: String?
    fileprivate(set) var providerNumbers: Set<Int>
    // Display-only overrides. The raw name still supplies category evidence.
    var localName: String?
    var localNumber: Int?

    // The station key covers provider, type and channel ID. Preview actions also depend on the
    // current listing and whether its old provider-free key still identifies a unique channel.
    var presentationID: String {
        let claims = providerNumbers.sorted().map { String($0) }.joined(separator: ",")
        let fields: [String?] = [stationKey, name, logo, legacyKey, claims, localName, localNumber.map(String.init)]
        return Self.digest(fields.map { value in
            value.map { "\($0.utf16.count):\($0)" } ?? "-"
        }.joined())
    }

    init(id: String, type: String, name: String, logo: String?, addonBase: String, providerNumbers: Set<Int> = []) {
        self.providerNumbers = providerNumbers.filter { (1...9999).contains($0) }
        self.id = id
        self.type = type
        self.name = name
        self.logo = logo
        self.addonBase = addonBase
        let identity = "\(addonBase.utf16.count):\(addonBase)\(type.utf16.count):\(type)\(id)"
        stationKey = "station." + Self.digest(identity)
        legacyKey = "\(type)|\(id)"
    }

    /// Use art and text from a visible rail without narrowing the full board's
    /// provider-number claims or reviving a provider-free legacy alias.
    func presenting(name: String, logo: String?) -> Self {
        guard name != self.name || logo != self.logo else { return self }
        var channel = Self(id: id, type: type, name: name, logo: logo, addonBase: addonBase, providerNumbers: providerNumbers)
        channel.legacyKey = legacyKey
        return channel
    }

    /// The same source can relabel a station from TV to channel or sports. A
    /// restriction follows that source's exact ID even if the playback route changes.
    var lockKey: String { Self.lockKey(base: addonBase, id: id) }

    static func lockKey(base: String, id: String) -> String {
        "station." + digest("\(base.utf16.count):\(base)\(id)")
    }

    /// A provider-free favourite or lookup cannot distinguish an absent protected peer.
    func requiringProvider() -> Self {
        var value = self
        value.legacyKey = nil
        return value
    }

    /// Mixed Live rails also carry sports, events and on-demand titles.
    var isLinearStation: Bool {
        Self.isLinearType(type)
    }

    static func isLinearType(_ type: String) -> Bool {
        ["tv", "channel", "channels", "linear", "iptv", "live"].contains(type.lowercased())
    }

    /// Event listings use the same provider fence as stations but never take a channel step.
    var isEventListing: Bool {
        ["event", "events", "sport", "sports"].contains(type.lowercased())
    }

    var guideName: String { LiveAgendaCaption.safe(localName ?? name, event: isEventListing) }
    var tileName: String { localNumber.map { "\($0) · \(guideName)" } ?? guideName }

    func matchesLabel(_ text: String) -> Bool {
        guideName.localizedStandardContains(text) ||
            (localName != nil && LiveAgendaCaption.safe(name, event: isEventListing).localizedStandardContains(text)) ||
            localNumber.map { String($0) == text } == true
    }

    static func digest(_ value: String) -> String {
        let hex = Array("0123456789abcdef".utf8)
        var result: [UInt8] = []
        result.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(value.utf8)) {
            result.append(hex[Int(byte >> 4)])
            result.append(hex[Int(byte & 15)])
        }
        return String(decoding: result, as: UTF8.self)
    }
}

/// A title and, for a series, its exact episode. The station's event ID is
/// independent of these fields. A title string is never a join key.
struct LiveReleaseReference: Hashable, Sendable {
    let titleID: String
    let episodeID: String?

    private static func imdb(_ value: String) -> Bool {
        value.range(of: #"^tt[0-9]{7,10}\z"#, options: .regularExpression) != nil
    }

    private static func episodeParent(_ value: String) -> String? {
        guard value.range(of: #"^tt[0-9]{7,10}:[0-9]{1,4}:[0-9]{1,5}\z"#, options: .regularExpression) != nil else { return nil }
        return String(value.prefix(while: { $0 != ":" }))
    }

    var global: Bool {
        guard Self.imdb(titleID) else { return false }
        return episodeID.map { Self.episodeParent($0) == titleID } ?? true
    }

    func stationPreference(provider: String) -> String {
        LiveGuideChannel.digest("release-station." + provider + "." + (episodeID == nil ? "movie." : "series.") + titleID)
    }

    private enum Field: String, CodingKey {
        case behaviorHints, behavior_hints
        case titleId, titleID, title_id, metaId, metaID, meta_id, parentId, parentID, parent_id
        case movieId, movieID, movie_id, seriesId, seriesID, series_id, showId, showID, show_id
        case imdbId, imdbID, imdb_id, episodeId, episodeID, episode_id, videoId, videoID, video_id
        case season, episode, seasonNumber, season_number, episodeNumber, episode_number
    }

    private enum Restriction: String, CodingKey {
        case behaviorHints, behavior_hints
        case withdrawn, isWithdrawn, is_withdrawn, removed, hidden, isHidden, is_hidden
        case isPrivate, is_private, privateFlag = "private", blocked, isBlocked, is_blocked, disabled
    }

    /// A restriction applies to its whole subtree, including station and
    /// response envelopes. This permission affects release links only.
    static func permitsLinks(_ decoder: Decoder) throws -> Bool {
        let root = try decoder.container(keyedBy: Restriction.self)
        var layers = [root]
        for key: Restriction in [.behaviorHints, .behavior_hints] where root.contains(key) {
            if try !root.decodeNil(forKey: key) {
                layers.append(try root.nestedContainer(keyedBy: Restriction.self, forKey: key))
            }
        }
        for layer in layers {
            for key in layer.allKeys where key != .behaviorHints && key != .behavior_hints {
                if try layer.decode(Bool.self, forKey: key) { return false }
            }
        }
        return true
    }

    /// All aliases must agree. An unrecognised optional value may leave the
    /// programme visible in the guide, but cannot grant a release link.
    static func decode(_ decoder: Decoder, event: String) throws -> Self? {
        guard try permitsLinks(decoder) else { return nil }
        let root = try decoder.container(keyedBy: Field.self)
        var rows = [root]
        for key: Field in [.behaviorHints, .behavior_hints] where root.contains(key) {
            if try !root.decodeNil(forKey: key) { rows.append(try root.nestedContainer(keyedBy: Field.self, forKey: key)) }
        }
        var movie: String?, series: String?, episode: String?, parent: String?, imdb: String?
        var seasonNumber: Int?, episodeNumber: Int?
        func accept<T: Equatable>(_ slot: inout T?, _ value: T) -> Bool {
            if let slot { return slot == value }
            slot = value
            return true
        }
        for row in rows {
            for key in row.allKeys {
                let valid: Bool
                switch key {
                case .behaviorHints, .behavior_hints: continue
                case .movieId, .movieID, .movie_id:
                    valid = try accept(&movie, row.decode(String.self, forKey: key))
                case .imdbId, .imdbID, .imdb_id:
                    valid = try accept(&imdb, row.decode(String.self, forKey: key))
                case .seriesId, .seriesID, .series_id, .showId, .showID, .show_id:
                    valid = try accept(&series, row.decode(String.self, forKey: key))
                case .episodeId, .episodeID, .episode_id, .videoId, .videoID, .video_id:
                    valid = try accept(&episode, row.decode(String.self, forKey: key))
                case .titleId, .titleID, .title_id, .metaId, .metaID, .meta_id, .parentId, .parentID, .parent_id:
                    valid = try accept(&parent, row.decode(String.self, forKey: key))
                case .season, .seasonNumber, .season_number:
                    valid = try accept(&seasonNumber, row.decode(Int.self, forKey: key))
                case .episode, .episodeNumber, .episode_number:
                    valid = try accept(&episodeNumber, row.decode(Int.self, forKey: key))
                }
                if !valid { return nil }
            }
        }
        guard let result = parse(event: event, movie: movie, imdb: imdb, series: series, episode: episode),
              parent == nil || parent == result.titleID else { return nil }
        if seasonNumber != nil || episodeNumber != nil {
            guard let seasonNumber, let episodeNumber,
                  result.episodeID == "\(result.titleID):\(seasonNumber):\(episodeNumber)" else { return nil }
        }
        return result
    }

    static func parse(event: String, movie: String?, imdb: String?, series: String?, episode: String?) -> Self? {
        guard event.utf8.count <= 512,
              [movie, imdb, series, episode].compactMap({ $0 }).allSatisfy({
                  $0.utf8.count <= 256 && $0.lowercased() != "null" &&
                      $0.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_:.-]*\z"#, options: .regularExpression) != nil
              }), imdb.map(Self.imdb) != false else { return nil }
        let canonicalSeries = episodeParent(event)
        if series != nil || episode != nil || canonicalSeries != nil {
            guard movie == nil, !Self.imdb(event), let video = episode ?? (canonicalSeries == nil ? nil : event),
                  let parent = series ?? episodeParent(video), parent != video,
                  imdb == nil || imdb == parent, episodeParent(video).map({ $0 == parent }) ?? true,
                  canonicalSeries == nil || event == video else { return nil }
            return Self(titleID: parent, episodeID: video)
        }
        guard let id = movie ?? imdb ?? (Self.imdb(event) ? event : nil),
              imdb == nil || imdb == id, !Self.imdb(event) || event == id, episodeParent(id) == nil else { return nil }
        return Self(titleID: id, episodeID: nil)
    }
}

/// A bounded, in-memory projection of successful visible Guide reads. Starting
/// another read retires the prior grant, even if refresh fails or is cancelled.
@MainActor final class LiveReleaseListings: ObservableObject {
    static let shared = LiveReleaseListings()

    struct Match: Identifiable, Equatable {
        let ticket: UUID
        let channel: LiveGuideChannel
        let row: LiveGuideProgramme
        let deadline: Date
        var id: String { row.occurrence?.event ?? "" }

        // The loader verified both exact boundaries against the full station response.
        func canWatch(at now: Date) -> Bool { now < deadline && row.isOn(at: now) }
    }

    private struct Page {
        let loaded: Date
        let current: () -> Bool
        let items: [LiveReleaseReference: [Match]]
    }

    private var recent = [String]()
    private var pending = [String: UUID]()
    private var pages = [String: Page]()
    @Published private(set) var revision: UInt64 = 0

    func begin(_ station: LiveGuideChannel, id: UUID) {
        let key = station.stationKey
        recent.removeAll { $0 == key }
        recent.append(key)
        if recent.count > 64 {
            let retired = recent.removeFirst()
            pages[retired] = nil
            pending[retired] = nil
        }
        pending[key] = id
        pages[key] = nil
        revision &+= 1
    }

    func finish(_ station: LiveGuideChannel, id: UUID, rows: [LiveGuideProgramme], at now: Date,
                current: @escaping () -> Bool) {
        let key = station.stationKey
        guard pending[key] == id else { return }
        pending[key] = nil
        guard current(), station.isLinearStation, rows.count <= 8192 else { return }
        var items = [LiveReleaseReference: [Match]]()
        // Reject ambiguous boundaries in one pass before the Guide's full row checks.
        var starts = [Date: Int]()
        for row in rows { starts[row.start, default: 0] += 1 }
        var count = 0
        for row in rows where row.end > now {
            guard let media = row.release, row.occurrence != nil, starts[row.end] == 1 else { continue }
            // Keep the same ambiguity, provider, redirect and end-boundary
            // checks as Choose live source in the Guide.
            guard row.canChooseLive(on: station, in: rows, now: row.start) else { continue }
            let deadline = min(row.end, now.addingTimeInterval(LiveGuideModel.freshFor))
            items[media, default: []].append(Match(ticket: id, channel: station, row: row, deadline: deadline))
            count += 1
            if count == 128 { break }
        }
        guard !items.isEmpty else { return }
        pages[key] = Page(loaded: now, current: current, items: items)
        revision &+= 1
    }

    func contains(_ media: LiveReleaseReference) -> Bool {
        pages.values.contains { $0.items[media] != nil }
    }

    func matches(_ media: LiveReleaseReference, provider: String, day: Date, calendar: Calendar, now: Date,
                 allowed: (LiveGuideChannel) -> Bool) -> [Match] {
        var result = [Match]()
        for page in pages.values {
            guard let items = page.items[media], let station = items.first?.channel,
                  (0..<LiveGuideModel.freshFor).contains(now.timeIntervalSince(page.loaded)),
                  media.global || provider == LiveGuideChannel.digest(station.addonBase),
                  page.current(), allowed(station) else { continue }
            result += items.filter { $0.row.end > now && calendar.isDate($0.row.start, inSameDayAs: day) }
        }
        return result.sorted { ($0.row.start, $0.id) < ($1.row.start, $1.id) }
    }
}

/// An occurrence is meaningful only on the exact station whose metadata supplied it.
struct LiveGuideOccurrence: Equatable, Sendable {
    let stationKey: String
    let event: String
}

struct LiveGuideProgramme: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let overview: String?
    // A station can be verified even when a provider supplies no stable programme ID.
    enum Attribution: Equatable, Sendable { case local, station(String), displayOnly }
    var occurrence: LiveGuideOccurrence? = nil
    var attribution: Attribution = .local
    var estimatedEnd = false
    // Retain a bad boundary in the timeline without displaying it or extending a neighbouring slot.
    var validRange = true
    var kind: LiveGuideDiscovery.Kind = .other
    // nil denotes absent team metadata. An empty list denotes conflicting or partial names.
    var teams: [String]?
    var league: String?
    // Present only for tied, fully compared provider records. Never use this for actions.
    var repeatedCell: String?
    var release: LiveReleaseReference?

    /// This grants only the normal live source picker. An archive cannot be inferred from a listing.
    func canChooseLive(on channel: LiveGuideChannel, in rows: [Self], now: Date) -> Bool {
        (channel.isLinearStation || channel.isEventListing) && !estimatedEnd &&
            occurrence?.stationKey == channel.stationKey && attribution == .station(channel.stationKey) &&
            LiveGuidePolicy.restartProgramme(in: rows, channelID: channel.id, at: now) == self
    }

    var displayOnly: Self {
        var row = self
        row.attribution = .displayOnly
        row.occurrence = nil
        return row
    }

    func isOn(at now: Date) -> Bool { start <= now && now < end }

    func isGuideEvent(on channel: LiveGuideChannel, category: LiveGuideDiscovery.Kind?) -> Bool {
        if kind == .bulletin { return false }
        if kind == .event || channel.isEventListing { return true }
        let source = (category ?? .other).combining(LiveGuideDiscovery.kind(channel.name, category: true))
        return source == .event
    }

    func guideTitle(on channel: LiveGuideChannel, category: LiveGuideDiscovery.Kind?) -> String {
        LiveAgendaCaption.safe(title, event: isGuideEvent(on: channel, category: category))
    }
}

/// One programme placed on the guide's time axis: offset and width in points from the window's start.
struct LiveGuideCell: Identifiable, Equatable, Sendable {
    let programme: LiveGuideProgramme
    let x: Double
    let width: Double
    var id: String { programme.id }
}

/// Captured from the same resource as the selected stream. Never persist the provider address.
struct LiveProgrammeSchedule {
    let base: String
    let rows: [LiveGuideProgramme]
}

/// Size is shared by the device. Search text, programme titles and the current page stay in the view.
enum LiveGuideDensity: String, CaseIterable {
    case compact, standard, large

    static let storageKey = "vortx.live.guideSize"

    /// A pushed guide can lose part of the compact tab bar's safe area. Reserve only
    /// the missing part, plus room for focus lift or a touch scroll past the last row.
    func bottomInset(tv: Bool, textScale: CGFloat, compactInset: CGFloat = 0, safeArea: CGFloat = 0) -> CGFloat {
        let margin = (height(tv: tv) * max(1, textScale) * (tv ? 0.5 : 0.25)).rounded(.up)
        return margin + max(0, compactInset - safeArea)
    }

    func height(tv: Bool) -> CGFloat {
        switch self {
        case .compact: return tv ? 76 : 52
        case .standard: return tv ? 104 : 72
        case .large: return tv ? 146 : 100
        }
    }
}

/// Follow the clock only until the viewer deliberately pages through the schedule.
struct LiveGuideTimeline {
    private(set) var hours: Double
    private(set) var window: ClosedRange<Date>
    private(set) var following = true

    init(now: Date, hours: Double) {
        self.hours = hours
        window = LiveGuidePolicy.window(now: now, hours: hours)
    }

    struct Marker {
        let minutes: Double
        let label: String
    }

    func marker(at now: Date, locale: Locale = .autoupdatingCurrent,
                timeZone: TimeZone = .autoupdatingCurrent) -> Marker? {
        guard window.lowerBound <= now, now < window.upperBound else { return nil }
        return Marker(minutes: now.timeIntervalSince(window.lowerBound) / 60,
                      label: Self.label(now, locale: locale, timeZone: timeZone))
    }

    /// During a fall-back interval the clock alone cannot identify a programme.
    static func label(_ date: Date, withDate: Bool = false, locale: Locale = .autoupdatingCurrent,
                      timeZone: TimeZone = .autoupdatingCurrent) -> String {
        let style = Date.FormatStyle(date: withDate ? .abbreviated : .omitted, time: .shortened,
                                     locale: locale, timeZone: timeZone)
        let text = date.formatted(style)
        guard let change = timeZone.nextDaylightSavingTimeTransition(after: date.addingTimeInterval(-86400)) else { return text }
        let overlap = TimeInterval(timeZone.secondsFromGMT(for: change.addingTimeInterval(-1)) - timeZone.secondsFromGMT(for: change))
        let distance = date.timeIntervalSince(change)
        guard overlap > 0, distance >= -overlap, distance < overlap else { return text }
        let offset = timeZone.secondsFromGMT(for: date)
        return text + String(format: " UTC%@%02d:%02d", offset < 0 ? "−" : "+", abs(offset) / 3600, abs(offset) / 60 % 60)
    }

    mutating func resize(hours: Double, now: Date) {
        guard hours != self.hours else { return }
        self.hours = hours
        window = window.lowerBound...window.lowerBound.addingTimeInterval(hours * 3600)
        refresh(now: now)
    }

    mutating func page(later: Bool) {
        shift(halfHours: (later ? 1 : -1) * min(3, Int(hours * 2)))
    }

    mutating func shift(halfHours: Int) {
        following = false
        window = LiveGuidePolicy.shifted(window, halfHours: halfHours)
    }

    mutating func reset(now: Date) {
        following = true
        window = LiveGuidePolicy.window(now: now, hours: hours)
    }

    mutating func refresh(now: Date) {
        if following && (now < window.lowerBound || now >= window.upperBound) { reset(now: now) }
    }
}

/// Labels and spoken text share one conservative presentation. Never extract a score,
/// a winner or a result from the listing. Original text is available on explicit reveal.
enum LiveAgendaCaption {
    private static let outcome = try! NSRegularExpression(
        pattern: #"(?iu)\b(?:win[s]?|won|beat[s]?|beaten|defeat(?:ed|s)?|lost|lose[s]?|winner[s]?|draw[n]?|tied|victory|clinche[ds]|prevail(?:s|ed)?|nil|result[s]?|score[s]?|scored|gan[oó]|venci[oó]|derrot[oó]|gagn[eé]|victoire|sieg|besiegt|vittoria|venceu|vencedor|побед(?:а|ил))\b|获胜|勝利|勝者|فاز|⚽.*⚽|\b(?:zero|one|two|three|four|five|six|seven|eight|nine|ten)[\s\-–—−]+(?:zero|one|two|three|four|five|six|seven|eight|nine|ten)\b"#)
    private static let metadata = try! NSRegularExpression(
        pattern: #"(?i)\b(?:(?:series|season|episode)\s+\d+|(?:4|8)k)\b"#)

    private static let scorePart = #"(?:\p{N}{1,3}|zero|nil|one|two|three|four|five|six|seven|eight|nine|ten)"#
    private static let scoreboard = try! NSRegularExpression(
        pattern: #"(?i)(?<![\p{L}\p{N}])\#(scorePart)\s*[-:：/–—−×]\s*\#(scorePart)(?![\p{L}\p{N}])"#)

    static func protected(_ text: String, event: Bool = false) -> Bool {
        guard text.utf8.count <= 1024 else { return event }
        if scoreboard.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil { return true }
        guard event else { return false }
        // Includes non-ASCII numerals, detached scores on either side of a team,
        // and punctuation variants. A lone channel number is still useful.
        var numbers = 0, inNumber = false
        let label = metadata.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        for character in label {
            if character.isNumber && !inNumber { numbers += 1 }
            if numbers > 1 { return true }
            inNumber = character.isNumber
        }
        return outcome.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func safe(_ text: String, event: Bool = false) -> String {
        protected(text, event: event) ? String(localized: "Event details hidden") : text
    }
}

/// Only catalogue fields and schedules the viewer has already loaded participate in discovery.
struct LiveGuideDiscovery {
    struct Hit: Identifiable {
        struct ID: Hashable {
            let key: String
            let start: Date
            let index: Int
        }
        let channel: LiveGuideChannel
        let programme: LiveGuideProgramme
        let index: Int
        var id: ID { ID(key: channel.stationKey, start: programme.start, index: index) }
    }

    private(set) var current: [Hit] = []
    private(set) var upcoming: [Hit] = []
    private(set) var startOnly: [Hit] = []
    private(set) var past: [Hit] = []
    private(set) var stations: [LiveGuideChannel] = []
    var isEmpty: Bool { current.isEmpty && upcoming.isEmpty && startOnly.isEmpty && past.isEmpty && stations.isEmpty }

    // Whole words only. A bulletin mentioning a match is still a bulletin. Descriptions and
    // provider addresses are deliberately excluded, even when a search query matches them.
    enum Kind {
        case event, bulletin, untitled, other

        /// Explicit news metadata wins, including when it arrives last or via a different rail.
        func combining(_ other: Self) -> Self {
            if self == .bulletin || other == .bulletin { return .bulletin }
            return self == .event || other == .event ? .event : .other
        }
    }
    private static let sports: Set<String> = [
        "sport", "sports", "deporte", "deportes", "esporte", "esportes", "sporting", "спортивный", "спорт",
        "football", "soccer", "futbol", "futebol", "fussball", "voetbal", "calcio", "rugby", "cricket",
        "tennis", "hockey", "basketball", "baseball", "golf", "boxing", "motorsport", "athletics",
        "f1", "nba", "nfl", "nhl", "uefa", "fifa", "esports", "olympics", "paralympics",
        "concert", "concierto", "konzert", "体育", "スポーツ", "رياضة"
    ]
    private static let eventCategories: Set<String> = ["event", "events", "evento", "eventos", "evenement", "evenements"]
    private static let bulletins: Set<String> = [
        "news", "bulletin", "headlines", "weather", "noticias", "nachrichten", "actualites", "nieuws", "notizie",
        "nouvelles", "новости", "погода", "新闻", "新聞", "ニュース", "roundup", "highlights"
    ]

    static func kind(_ name: String, category: Bool = false) -> Kind {
        let words = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                 locale: Locale(identifier: "en_GB")).split { !$0.isLetter && !$0.isNumber }
        var event = false
        for part in words {
            let word = String(part)
            if bulletins.contains(word) { return .bulletin }
            if sports.contains(word) || (category && eventCategories.contains(word)) { event = true }
        }
        return event ? .event : .other
    }

    init(channels: [LiveGuideChannel], events: [String: Kind], schedules: [LiveGuideChannel: LiveGuideModel.Schedule],
         sportsOnly: Bool, query: String, now: Date, disabled: Set<String> = [], includePast: Bool = false) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ name: String) -> Bool {
            text.isEmpty || name.range(of: text, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                       locale: .current) != nil
        }
        for channel in channels where channel.isLinearStation || channel.isEventListing {
            let stationMatch = text.isEmpty || matches(channel.guideName) || channel.matchesLabel(text)
            let station = sportsOnly ? (events[channel.stationKey] ?? .other)
                .combining(Self.kind(channel.name, category: true)) : .other
            let includeStation = !sportsOnly || (station != .bulletin && (station == .event || channel.isEventListing))
            if stationMatch && includeStation { stations.append(channel) }
            guard !disabled.contains(channel.stationKey), case let .loaded(rows) = schedules[channel] else { continue }
            for (index, row) in rows.enumerated() where row.validRange && (includePast || row.end > now) && row.kind != .untitled {
                if sportsOnly && (row.kind == .bulletin || (!includeStation && row.kind != .event)) { continue }
                guard stationMatch || matches(row.guideTitle(on: channel, category: events[channel.stationKey])) else { continue }
                let hit = Hit(channel: channel, programme: row, index: index)
                if row.end <= now { past.append(hit) }
                else if row.start > now { upcoming.append(hit) }
                else if row.estimatedEnd { startOnly.append(hit) }
                else { current.append(hit) }
            }
        }
        // Swift's stable sort preserves the guide's channel order and provider order for ties.
        upcoming.sort { $0.programme.start < $1.programme.start }
        past.sort { $0.programme.start > $1.programme.start }
    }
}

enum LiveGuidePolicy {
    /// A programme without a following one is assumed to run this long.
    static let defaultLength: TimeInterval = 3600
    /// Cells narrower than this are dropped from the strip; they cannot hold a title or take focus usefully.
    static let minimumCellWidth: Double = 24

    struct VideoInput: Decodable, Sendable {
        let id: String?
        let title: String?
        let name: String?
        let released: String?
        let overview: String?

        var release: LiveReleaseReference?

        // Optional category fields can be a name or a list. Unknown shapes cannot invalidate the schedule.
        struct Categories: Decodable, Sendable {
            private struct Label: Decodable {
                let kind: LiveGuideDiscovery.Kind
                init(from decoder: Decoder) {
                    let name = try? decoder.singleValueContainer().decode(String.self)
                    kind = name.map { LiveGuideDiscovery.kind($0, category: true) } ?? .other
                }
            }

            let kind: LiveGuideDiscovery.Kind
            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                let labels = (try? container.decode([Label].self)) ?? [Label(from: decoder)]
                kind = labels.reduce(.other) { $0.combining($1.kind) }
            }
        }
        var category: Categories?
        var categories: Categories?
        var genre: Categories?
        var genres: Categories?
        var type: Categories?
        var groupTitle: Categories?

        // Providers may use plain names or objects. A malformed optional field cannot
        // revoke the schedule. Never use IDs, descriptions or participant statistics.
        struct Names: Decodable, Sendable {
            private struct Item: Decodable {
                let name: String?
                enum CodingKeys: CodingKey { case name }
                init(from decoder: Decoder) {
                    let object = try? decoder.container(keyedBy: CodingKeys.self)
                    name = (try? decoder.singleValueContainer().decode(String.self))
                        ?? (try? object?.decode(String.self, forKey: .name))
                }
            }
            let values: [String]
            init(from decoder: Decoder) throws {
                if var items = try? decoder.unkeyedContainer() {
                    guard items.count == 2, let first = try items.decode(Item.self).name,
                          let second = try items.decode(Item.self).name else { values = []; return }
                    values = [first, second]
                } else { values = [Item(from: decoder).name].compactMap { $0 } }
            }
            var single: String? { values.count == 1 ? values.first : nil }
        }
        var league: Names?
        var competition: Names?
        var homeTeam: Names?
        var awayTeam: Names?
        var teams: Names?
        var repeatedCell: String?

        var conflictingCompetition: Bool {
            if league != nil && league?.single == nil { return true }
            if competition != nil && competition?.single == nil { return true }
            guard let a = league?.single, let b = competition?.single else { return false }
            return a != b
        }

        var participants: [String]? {
            // An explicit empty list also disables the title parser for a disputed event.
            if conflictingCompetition { return [] }
            if homeTeam != nil || awayTeam != nil {
                guard let home = homeTeam?.single, let away = awayTeam?.single,
                      teams == nil || teams?.values == [home, away] else { return [] }
                return [home, away]
            }
            guard let teams else { return nil }
            return teams.values.count == 2 ? teams.values : []
        }
        private enum CodingKeys: String, CodingKey {
            case id, title, name, released, overview, category, categories, genre, genres, type
            case league, competition, homeTeam, awayTeam, teams
            case groupTitle = "group-title"
        }

        func kind(for title: String) -> LiveGuideDiscovery.Kind {
            guard !title.isEmpty, title.lowercased() != "null" else { return .untitled }
            let titleKind = LiveGuideDiscovery.kind(title)
            let fields = [category, categories, genre, genres, type, groupTitle]
            let sport = participants?.count == 2 || league?.single != nil || competition?.single != nil
            return fields.reduce(sport ? titleKind.combining(.event) : titleKind) { $0.combining($1?.kind ?? .other) }
        }
    }

    /// Tied programmes share the next distinct start. The final group runs for an estimated hour.
    static func programmes(from videos: [VideoInput], station: LiveGuideChannel? = nil) -> [LiveGuideProgramme] {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        let dated = videos.compactMap { video -> (video: VideoInput, start: Date, valid: Bool)? in
            guard let raw = video.released, let start = fractional.date(from: raw) ?? plain.date(from: raw) else { return nil }
            return (video, start, validGuideTime(raw))
        }.sorted { $0.start < $1.start }
        var ids: [String: Int] = [:], slots: [TimeInterval: Int] = [:]
        let attribution = station.map { LiveGuideProgramme.Attribution.station($0.stationKey) } ?? .local
        if station != nil {
            // Count IDs before excluding undated rows. Slots use the persisted whole-second clock.
            for video in videos { if let id = video.id { ids[id, default: 0] += 1 } }
            for (_, start, _) in dated { slots[start.timeIntervalSince1970.rounded(), default: 0] += 1 }
        }
        var next = 0
        return dated.map { video, start, valid in
            // The cursor only advances, even when a provider repeats a start many times.
            while next < dated.count && dated[next].start <= start { next += 1 }
            let end = next < dated.count ? dated[next].start : start.addingTimeInterval(defaultLength)
            let validRange = valid && (next == dated.count || dated[next].valid)
            let title = (video.title ?? video.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let id = video.id ?? ""
            let occurrence: LiveGuideOccurrence?
            if let station, !station.id.isEmpty, !station.addonBase.isEmpty,
               !id.isEmpty, id != station.id, id.lowercased() != "null",
               id.trimmingCharacters(in: .whitespacesAndNewlines) == id,
               !title.isEmpty, !["programme", "null"].contains(title.lowercased()),
               ids[id] == 1, slots[start.timeIntervalSince1970.rounded()] == 1,
               validRange, exactProgrammeTime(video.released),
               next == dated.count || exactProgrammeTime(dated[next].video.released) {
                occurrence = .init(stationKey: station.stationKey,
                                   event: LiveGuideChannel.digest("\(station.stationKey):\(id)"))
            } else { occurrence = nil }
            return LiveGuideProgramme(id: id, title: title.isEmpty ? String(localized: "Programme") : title,
                                      start: start, end: end, overview: video.overview, occurrence: occurrence,
                                      attribution: attribution, estimatedEnd: next == dated.count,
                                      validRange: validRange, kind: video.kind(for: title),
                                      teams: video.participants,
                                      league: video.conflictingCompetition ? nil : (video.league?.single ?? video.competition?.single),
                                      repeatedCell: video.repeatedCell, release: occurrence == nil ? nil : video.release)
        }
    }

    /// A lenient parser may roll an impossible local date into the following month.
    /// Fractional seconds are valid for display. Actions still require exact, whole-second dates.
    private static func validGuideTime(_ raw: String) -> Bool {
        guard raw.range(of: #"^\d{4}-\d\d-\d\dT(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\z"#,
                        options: .regularExpression) != nil else { return false }
        let parts = raw.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return false }
        return DateComponents(timeZone: TimeZone(secondsFromGMT: 0), year: parts[0], month: parts[1], day: parts[2])
            .isValidDate(in: Calendar(identifier: .iso8601))
    }

    /// The window the guide opens on: from the current half hour, `hours` long.
    static func window(now: Date, hours: Double) -> ClosedRange<Date> {
        let halfHour: TimeInterval = 1800
        let start = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / halfHour).rounded(.down) * halfHour)
        return start...start.addingTimeInterval(hours * 3600)
    }

    /// The window moved by `halfHours` half hours (negative = earlier).
    static func shifted(_ window: ClosedRange<Date>, halfHours: Int) -> ClosedRange<Date> {
        let delta = TimeInterval(halfHours) * 1800
        return window.lowerBound.addingTimeInterval(delta)...window.upperBound.addingTimeInterval(delta)
    }

    /// The programmes overlapping `window`, clipped to it and laid out at `pointsPerMinute`.
    static func cells(_ programmes: [LiveGuideProgramme], window: ClosedRange<Date>, pointsPerMinute: Double) -> [LiveGuideCell] {
        programmes.compactMap { programme in
            guard programme.validRange else { return nil }
            let start = max(programme.start, window.lowerBound)
            let end = min(programme.end, window.upperBound)
            guard end > start else { return nil }
            let x = start.timeIntervalSince(window.lowerBound) / 60 * pointsPerMinute
            let width = end.timeIntervalSince(start) / 60 * pointsPerMinute
            guard width >= minimumCellWidth else { return nil }
            return LiveGuideCell(programme: programme, x: x, width: width)
        }
    }

    /// The time strip has one focus target per visible interval. Its chooser also
    /// retains fully covered and narrow alternatives, in provider order.
    static func overlapping(_ selected: LiveGuideProgramme, in rows: [LiveGuideProgramme]) -> [LiveGuideProgramme] {
        rows.filter { $0.validRange && $0.start < selected.end && $0.end > selected.start }
    }

    /// A row's layout left to right: empty time as spacer widths, programmes as cells, so a focus engine sees
    /// real frames rather than offsets.
    enum Segment: Equatable, Sendable {
        case gap(Double)
        case cell(LiveGuideCell)
    }

    static func segments(_ cells: [LiveGuideCell]) -> [Segment] {
        var result: [Segment] = []
        var cursor = 0.0
        for cell in cells.sorted(by: { $0.x < $1.x }) where cell.x + cell.width > cursor {
            let start = max(cell.x, cursor)
            if start - cursor > 0.5 { result.append(.gap(start - cursor)) }
            result.append(.cell(LiveGuideCell(programme: cell.programme, x: start, width: cell.x + cell.width - start)))
            cursor = cell.x + cell.width
        }
        return result
    }

    /// Half-hour marks inside `window`, for the time ruler.
    static func marks(_ window: ClosedRange<Date>) -> [Date] {
        stride(from: window.lowerBound.timeIntervalSince1970, to: window.upperBound.timeIntervalSince1970, by: 1800)
            .map { Date(timeIntervalSince1970: $0) }
    }

    /// `<add-on>/meta/<type>/<id>.json` for a channel, or nil when the add-on address is not a manifest URL.
    static func metaURL(for channel: LiveGuideChannel) -> URL? {
        guard channel.addonBase.hasSuffix("/manifest.json"),
              !channel.addonBase.contains("?"), !channel.addonBase.contains("#"),
              let type = channel.type.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])),
              let id = channel.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) else { return nil }
        let base = String(channel.addonBase.dropLast("manifest.json".count))
        return URL(string: "\(base)meta/\(type)/\(id).json")
    }

    /// Unique channels from the live catalog rows, in row order.
    static func channels(from rows: [(base: String, items: [(id: String, type: String, name: String, logo: String?)])]) -> [LiveGuideChannel] {
        numberedChannels(from: rows.map { row in
            (base: row.base, items: row.items.map { ($0.id, $0.type, $0.name, $0.logo, Set<Int>()) })
        })
    }

    static func numberedChannels(from rows: [(base: String, items: [(id: String, type: String, name: String,
                                                                   logo: String?, numbers: Set<Int>)])]) -> [LiveGuideChannel] {
        var seen: [String: Int] = [:]
        var result: [LiveGuideChannel] = []
        var first: [String: Int] = [:]
        for row in rows {
            for item in row.items {
                var channel = LiveGuideChannel(id: item.id, type: item.type, name: item.name, logo: item.logo,
                                               addonBase: row.base, providerNumbers: item.numbers)
                if let i = seen[channel.stationKey] {
                    result[i].providerNumbers.formUnion(channel.providerNumbers)
                    continue
                }
                seen[channel.stationKey] = result.count
                // An old type/id entry has no provider. Keep it dormant when more than one could claim it.
                if let key = channel.legacyKey {
                    if let index = first[key] {
                        result[index].legacyKey = nil
                        channel.legacyKey = nil
                    } else { first[key] = result.count }
                }
                result.append(channel)
            }
        }
        return result
    }

    static func nowAndNext(_ programmes: [LiveGuideProgramme], at instant: Date)
        -> (current: LiveGuideProgramme?, next: LiveGuideProgramme?) {
        (programmes.first { $0.validRange && $0.isOn(at: instant) }, programmes.first { $0.validRange && $0.start > instant })
    }

    /// Check raw boundaries before Foundation can round a nonzero fraction down to a second.
    static func exactProgrammeTime(_ raw: String?) -> Bool {
        guard let raw else { return false }
        return raw.range(of: #"^\d{4}-\d\d-\d\dT(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.0+)?(?:Z|[+-]\d\d:\d\d)\z"#,
                         options: .regularExpression) != nil
    }

    /// A guide's last, estimated hour is for display only. Restart needs a unique occurrence
    /// and an independently dated following slot on the same provider's channel.
    static func restartProgramme(in rows: [LiveGuideProgramme], channelID: String, at now: Date) -> LiveGuideProgramme? {
        let active = rows.filter { $0.isOn(at: now) }
        guard active.count == 1, let show = active.first, show.validRange, show.attribution != .displayOnly,
              !show.id.isEmpty, show.id != channelID,
              show.id.lowercased() != "null", show.id == show.id.trimmingCharacters(in: .whitespacesAndNewlines),
              rows.filter({ $0.id == show.id }).count == 1,
              show.start.timeIntervalSince1970 > 0, show.start.timeIntervalSince1970.rounded() == show.start.timeIntervalSince1970,
              show.end.timeIntervalSince1970.rounded() == show.end.timeIntervalSince1970,
              rows.filter({ $0.start == show.end }).count == 1,
              rows.first(where: { $0.start == show.end })?.attribution == show.attribution else { return nil }
        return show
    }

    /// The provider's dated, continuously seekable range must still include the first second.
    /// A wall clock or a guide entry on its own never implies access to earlier media.
    static func restartOffset(for show: LiveGuideProgramme, from first: Date, to edge: Date, now: Date) -> TimeInterval? {
        guard show.validRange, show.attribution != .displayOnly, show.isOn(at: now), first.timeIntervalSince1970 > 0, first <= show.start,
              edge.timeIntervalSince(show.start) >= 1, (0...30).contains(now.timeIntervalSince(edge)) else { return nil }
        return show.start.timeIntervalSince(first)
    }

    /// Convert the player's dated media clock to a window of programme dates. A seek back to
    /// the live presentation uses the provider's recommended latency, never the unbuffered edge.
    struct SeekWindow {
        let first: Date
        let edge: Date
        let live: Date

        init?(start: Double, position: Double, end: Double, date: Date, recommendedDelay: Double, now: Date) {
            guard start.isFinite, end.isFinite, end > start, start <= position, position <= end else { return nil }
            first = date.addingTimeInterval(start - position)
            edge = date.addingTimeInterval(end - position)
            guard first.timeIntervalSince1970 > 0, (0...30).contains(now.timeIntervalSince(edge)) else { return nil }
            let delay = recommendedDelay.isFinite && recommendedDelay > 0 ? recommendedDelay : 3
            live = edge.addingTimeInterval(-min(delay, (end - start) / 2))
        }
    }

    /// Capture both neighbours once, in guide order. A changed provider or a reordered row
    /// must never turn a press on the visible station into a request for a different one.
    struct ChannelSteps: Equatable {
        let current: LiveGuideChannel
        let previous: LiveGuideChannel?
        let next: LiveGuideChannel?

        func permits(_ station: LiveGuideChannel, in channels: [LiveGuideChannel]) -> Bool {
            guard let fresh = LiveGuidePolicy.channelSteps(in: channels, type: current.type, id: current.id,
                                                          stationKey: current.stationKey),
                  fresh.current == current else { return false }
            return (station == previous && station == fresh.previous) || (station == next && station == fresh.next)
        }
    }

    static func channelSteps(in channels: [LiveGuideChannel], type: String, id: String,
                             stationKey: String? = nil, includingSingle: Bool = false) -> ChannelSteps? {
        // The live board may also include events, sports and mixed catalogues. Only
        // explicitly linear stations can be the start or destination of a channel change.
        func station(_ item: LiveGuideChannel) -> Bool {
            item.isLinearStation && !item.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        // Detail and source selection can reuse metadata by ID alone. Suppress
        // ambiguous neighbours after selection so we never skip over a station.
        func unambiguous(_ item: LiveGuideChannel) -> LiveGuideChannel? {
            channels.contains(where: { $0.id == item.id && $0.stationKey != item.stationKey }) ? nil : item
        }
        let matches = channels.indices.filter {
            let item = channels[$0]
            return item.type == type && item.id == id && (stationKey == nil || item.stationKey == stationKey)
        }
        guard matches.count == 1, let index = matches.first, station(channels[index]),
              stationKey != nil || unambiguous(channels[index]) != nil else { return nil }
        let previous = channels[..<index].last(where: station).flatMap(unambiguous)
        let next = channels[(index + 1)...].first(where: station).flatMap(unambiguous)
        guard previous != nil || next != nil || includingSingle else { return nil }
        return ChannelSteps(current: channels[index], previous: previous, next: next)
    }
}

/// One delegate per guide read. Returning to the original URL cannot restore station authority.
final class LiveGuideRedirects: NSObject, URLSessionTaskDelegate {
    private let redirected = OSAllocatedUnfairLock(initialState: false)

    func matches(_ response: URLResponse, original: URL) -> Bool {
        response.url == original && !redirected.withLock { $0 }
    }

    func follow(_ proposed: URLRequest) -> URLRequest? {
        redirected.withLock { $0 = true }
        guard let url = proposed.url, let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { return nil }
        // A new GET carries none of the original provider's signed headers.
        var next = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: proposed.timeoutInterval)
        next.httpMethod = "GET"
        return next
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(follow(request))
    }
}

/// Loads channel schedules on demand, a few at a time, and keeps them for a while.
@MainActor
final class LiveGuideModel: ObservableObject {
    enum Schedule: Equatable {
        case loading
        case loaded([LiveGuideProgramme])
        case unavailable
        case disabled

        func unexpired(at now: Date) -> Schedule? {
            guard case let .loaded(rows) = self else { return nil }
            let remaining = rows.filter { $0.end > now }.map(\.displayOnly)
            return remaining.isEmpty ? nil : .loaded(remaining)
        }

        func hasRemaining(at now: Date) -> Bool {
            guard case let .loaded(rows) = self, let last = rows.last else { return false }
            return last.end > now
        }
    }

    private(set) var scheduleRevision: UInt64 = 0
    @Published private(set) var schedules: [LiveGuideChannel: Schedule] = [:] {
        didSet { scheduleRevision &+= 1 }
    }
    // An all-past response can populate earlier pages, never the live cache or reminders.
    private(set) var pastListings: [LiveGuideChannel: [LiveGuideProgramme]] = [:]
    private var attempts: [LiveGuideChannel: (at: Date, failed: Bool)] = [:]
    private var pending: [LiveGuideChannel: UUID] = [:]
    private var queue: [LiveGuideChannel] = []
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private static let maxConcurrent = 4
    fileprivate static let freshFor: TimeInterval = 15 * 60
    private static let retryAfter: TimeInterval = 30

    private let clock: () -> Date
    private let read: (URLRequest, LiveGuideRedirects) async throws -> (Data, URLResponse)
    let current: () -> Bool
    private let listed: (LiveGuideChannel) -> Bool
    private let enabled: (LiveGuideChannel) -> Bool
    private let onDisabled: (LiveGuideChannel) -> Void
    private let releaseListings: LiveReleaseListings?
    private let onLoaded: (LiveGuideChannel, [LiveGuideProgramme], Date) -> Void

    init(current: @escaping () -> Bool, listed: @escaping (LiveGuideChannel) -> Bool = { _ in true },
         clock: @escaping () -> Date = Date.init,
         enabled: @escaping (LiveGuideChannel) -> Bool = { _ in true },
         onDisabled: @escaping (LiveGuideChannel) -> Void = { _ in },
         releaseListings: LiveReleaseListings? = nil,
         onLoaded: @escaping (LiveGuideChannel, [LiveGuideProgramme], Date) -> Void = { _, _, _ in },
         read: ((URLRequest) async throws -> (Data, URLResponse))? = nil) {
        self.current = current
        self.listed = listed
        self.enabled = enabled
        self.onDisabled = onDisabled
        self.clock = clock
        self.onLoaded = onLoaded
        self.releaseListings = releaseListings
        if let read {
            self.read = { request, _ in try await read(request) }
        } else {
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = 15
            let session = URLSession(configuration: configuration)
            self.read = { try await session.data(for: $0, delegate: $1) }
        }
    }

    /// Asks for `channel`'s schedule; a fresh copy is reused and a request already queued is not repeated.
    func request(_ channel: LiveGuideChannel) {
        guard current() else { retire(); return }
        guard listed(channel) else { discard(channel); return }
        guard schedules[channel] != .disabled else { return }
        guard enabled(channel) else { discard(channel); return }
        guard pending[channel] == nil else { return }
        let now = clock()
        if let attempt = attempts[channel] {
            let interval = attempt.failed ? Self.retryAfter : Self.freshFor
            if (0..<interval).contains(now.timeIntervalSince(attempt.at)) {
                if attempt.failed {
                    let retained = schedules[channel]?.unexpired(at: now) ?? .unavailable
                    if schedules[channel] != retained { schedules[channel] = retained }
                    return
                }
                if schedules[channel]?.hasRemaining(at: now) == true { return }
            }
        }
        let ticket = UUID()
        pending[channel] = ticket
        releaseListings?.begin(channel, id: ticket)
        let retained = attempts[channel].map { now >= $0.at } == true ? schedules[channel]?.unexpired(at: now) : nil
        schedules[channel] = retained ?? .loading
        queue.append(channel)
        pump()
    }

    /// A context menu can outlive the schedule from which it was presented.
    func admitsReminder(_ programme: LiveGuideProgramme, for channel: LiveGuideChannel) -> Bool {
        guard current(), listed(channel), enabled(channel), pending[channel] == nil,
              let attempt = attempts[channel], !attempt.failed,
              (0..<Self.freshFor).contains(clock().timeIntervalSince(attempt.at)),
              case let .loaded(rows) = schedules[channel] else { return false }
        return programme.attribution == .station(channel.stationKey) && rows.contains(programme)
    }

    /// A changed catalogue can retire an off-screen or queued row before another tick.
    func suppressSchedules(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        for channel in Array(schedules.keys) where keys.contains(channel.stationKey) && schedules[channel] != .disabled {
            discard(channel)
        }
    }

    private func discard(_ channel: LiveGuideChannel) {
        if let id = pending.removeValue(forKey: channel) {
            jobs[id]?.cancel()
            queue.removeAll { $0 == channel }
        }
        attempts[channel] = nil
        pastListings[channel] = nil
        schedules[channel] = nil
    }

    /// Leave valid responses cached on a trip into a channel. A cancelled task still
    /// occupies its slot until the transport unwinds, even if the viewer returns first.
    func suspendReads() {
        for job in jobs.values { job.cancel() }
        for channel in pending.keys where schedules[channel] == .loading { schedules[channel] = nil }
        queue.removeAll()
        pending.removeAll()
    }

    private func retire() {
        suspendReads()
        attempts.removeAll()
        pastListings.removeAll()
        schedules.removeAll()
    }

    private func pump() {
        while jobs.count < Self.maxConcurrent, !queue.isEmpty {
            let channel = queue.removeFirst()
            guard let id = pending[channel] else { continue }
            jobs[id] = Task { [weak self] in
                guard let self else { return }
                defer { self.jobs[id] = nil; self.pump() }
                guard !Task.isCancelled, self.pending[channel] == id else { return }
                guard self.current() else { self.retire(); return }
                guard self.listed(channel), self.enabled(channel) else { self.discard(channel); return }
                let response = await self.fetch(channel)
                guard !Task.isCancelled, self.pending[channel] == id else { return }
                guard self.current() else { self.retire(); return }
                guard self.listed(channel), self.enabled(channel) else { self.discard(channel); return }
                self.pending[channel] = nil
                self.pastListings[channel] = nil
                if response == .disabled {
                    self.attempts[channel] = nil
                    self.schedules[channel] = .disabled
                    if self.current(), self.listed(channel) { self.onDisabled(channel) }
                    return
                }
                let finished = self.clock()
                let result: Schedule = response.hasRemaining(at: finished) ? response : .unavailable
                if result == .unavailable, case let .loaded(rows) = response,
                   !rows.contains(where: { $0.end > finished }) {
                    self.pastListings[channel] = rows.suffix(512).map(\.displayOnly)
                }
                self.attempts[channel] = (finished, result == .unavailable)
                // A timeout changes the retry deadline, never the end of an on-air programme.
                self.schedules[channel] = result == .unavailable
                    ? self.schedules[channel]?.unexpired(at: finished) ?? .unavailable
                    : result
                // A stale listing retained after a failed refresh is display-only.
                if case .loaded(let rows) = result, rows.first?.attribution == .station(channel.stationKey),
                   self.current(), self.listed(channel) {
                    self.releaseListings?.finish(channel, id: id, rows: rows, at: finished) {
                        [current = self.current, listed = self.listed, enabled = self.enabled] in
                        current() && listed(channel) && enabled(channel)
                    }
                    self.onLoaded(channel, rows, finished)
                }
            }
        }
    }

    private func fetch(_ channel: LiveGuideChannel) async -> Schedule {
        guard let url = LiveGuidePolicy.metaURL(for: channel) else { return .unavailable }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        VortXEdgeAuth.sign(&request)   // no-op except for VortX's own services (the IPTV converter)
        struct Envelope: Decodable {
            // Isolate malformed display rows. Channel identity and playback admission stay strict.
            struct Row: Decodable {
                let video: LiveGuidePolicy.VideoInput?
                init(from decoder: Decoder) { video = try? LiveGuidePolicy.VideoInput(from: decoder) }
            }
            struct Meta: Decodable {
                let id, type: String?
                let videos: [Row]?
                let disabled: Bool
                let permitsLinks: Bool

                private enum CodingKeys: String, CodingKey { case id, type, videos, behaviorHints, hasScheduledVideos }
                init(from decoder: Decoder) throws {
                    let meta = try decoder.container(keyedBy: CodingKeys.self)
                    permitsLinks = (try? LiveReleaseReference.permitsLinks(decoder)) == true
                    id = try meta.decodeIfPresent(String.self, forKey: .id)
                    type = try meta.decodeIfPresent(String.self, forKey: .type)
                    let hints = try? meta.nestedContainer(keyedBy: CodingKeys.self, forKey: .behaviorHints)
                    disabled = (try? meta.decode(Bool.self, forKey: .hasScheduledVideos)) == false ||
                        (try? hints?.decode(Bool.self, forKey: .hasScheduledVideos)) == false
                    videos = disabled ? nil : try meta.decodeIfPresent([Row].self, forKey: .videos)
                }
            }
            let meta: Meta
            let permitsLinks: Bool

            private enum CodingKeys: String, CodingKey { case meta }
            init(from decoder: Decoder) throws {
                let root = try decoder.container(keyedBy: CodingKeys.self)
                meta = try root.decode(Meta.self, forKey: .meta)
                permitsLinks = meta.permitsLinks && (try? LiveReleaseReference.permitsLinks(decoder)) == true
            }
        }
        let redirects = LiveGuideRedirects()
        guard let (data, response) = try? await read(request, redirects),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.meta.id.map({ $0 == channel.id }) != false,
              envelope.meta.type.map({ $0 == channel.type }) != false else { return .unavailable }
        // Only the original provider can revoke this station's guide. No videos are required for an opt-out.
        let exact = redirects.matches(response, original: url) && !channel.id.isEmpty && !channel.type.isEmpty
            && envelope.meta.id == channel.id && envelope.meta.type == channel.type
        if envelope.meta.disabled { return exact ? .disabled : .unavailable }
        guard let videos = envelope.meta.videos else { return .unavailable }
        var rows = videos.compactMap(\.video)
        if !envelope.permitsLinks {
            for i in rows.indices { rows[i].release = nil }
        }
        // A missing identity, redirect or undecodable row can hide a conflicting occurrence.
        let attributed = exact && rows.count == videos.count
        // Compare the complete source objects only when the provider repeats an ID.
        // Keep every input when attribution or the original metadata cannot be proven.
        if attributed, rows.count <= 8192, data.count <= 4_194_304 {
            var seen = Set<String>(), tied = Set<String>()
            for row in rows {
                if let id = row.id, !id.isEmpty, id != channel.id, id.lowercased() != "null",
                   id == id.trimmingCharacters(in: .whitespacesAndNewlines), !seen.insert(id).inserted { tied.insert(id) }
            }
            if !tied.isEmpty, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let meta = object["meta"] as? [String: Any], let raw = meta["videos"] as? [[String: Any]],
               raw.count == rows.count {
                for i in rows.indices where rows[i].id.map(tied.contains) == true {
                    if let value = try? JSONSerialization.data(withJSONObject: raw[i], options: [.sortedKeys]) {
                        rows[i].repeatedCell = LiveGuideChannel.digest(String(decoding: value, as: UTF8.self))
                    }
                }
            }
        }
        let programmes = LiveGuidePolicy.programmes(from: rows, station: attributed ? channel : nil)
        return programmes.isEmpty ? .unavailable : .loaded(attributed ? programmes : programmes.map(\.displayOnly))
    }
}

extension LiveGuidePolicy.VideoInput {
    // Keep the memberwise construction used for display-only schedules. Only
    // a complete provider object can establish an external title reference.
    init(from decoder: Decoder) throws {
        let row = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try row.decodeIfPresent(String.self, forKey: .id),
                  title: try row.decodeIfPresent(String.self, forKey: .title),
                  name: try row.decodeIfPresent(String.self, forKey: .name),
                  released: try row.decodeIfPresent(String.self, forKey: .released),
                  overview: try row.decodeIfPresent(String.self, forKey: .overview))
        category = try row.decodeIfPresent(Categories.self, forKey: .category)
        categories = try row.decodeIfPresent(Categories.self, forKey: .categories)
        genre = try row.decodeIfPresent(Categories.self, forKey: .genre)
        genres = try row.decodeIfPresent(Categories.self, forKey: .genres)
        type = try row.decodeIfPresent(Categories.self, forKey: .type)
        groupTitle = try row.decodeIfPresent(Categories.self, forKey: .groupTitle)
        league = try row.decodeIfPresent(Names.self, forKey: .league)
        competition = try row.decodeIfPresent(Names.self, forKey: .competition)
        homeTeam = try row.decodeIfPresent(Names.self, forKey: .homeTeam)
        awayTeam = try row.decodeIfPresent(Names.self, forKey: .awayTeam)
        teams = try row.decodeIfPresent(Names.self, forKey: .teams)
        release = try? LiveReleaseReference.decode(decoder, event: id ?? "")
    }
}
