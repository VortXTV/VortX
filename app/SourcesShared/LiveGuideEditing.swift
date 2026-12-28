import Foundation

/// All keys are opaque and provider-specific. Never store manifests, station IDs, file
/// locations, XML attributes or artwork URLs. The supplemental text stays on this device.
struct LiveGuideEdits: Codable, Equatable, Sendable {
    static let partition = LiveGuideChannel.digest("guide-corrections-v1")
    static let range = -720...720
    var sourceMinutes: [String: Int] = [:]
    var stationMinutes: [String: Int] = [:]
    var listings: [String: String] = [:]
    var artwork: [String: String] = [:]
    var language = ""
    var openingGroup: String?
    var populatedOnly = false
    var supplement: LiveXMLGuide?

    mutating func replaceSupplement(_ next: LiveXMLGuide?) {
        guard next != supplement else { return }
        listings = listings.filter { !$0.value.hasPrefix("xml.") }
        sourceMinutes[LiveXMLGuide.source] = nil
        supplement = next
    }

    mutating func reset(_ channel: LiveGuideChannel) {
        listings[channel.key] = nil
        artwork[channel.key] = nil
        stationMinutes[channel.key] = nil
    }

    static func digest(_ value: String, prefix: String = "") -> Bool {
        value.utf8.count == prefix.utf8.count + 64 && value.hasPrefix(prefix) &&
            value.utf8.dropFirst(prefix.utf8.count).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func validLanguage(_ value: String) -> Bool {
        value.isEmpty || (value.utf8.count <= 32 && value.range(of: #"^[a-zA-Z]{2,3}(-[a-zA-Z0-9]{2,8})*\z"#,
                                                                  options: .regularExpression) != nil)
    }

    var valid: Bool {
        func station(_ value: String) -> Bool { Self.digest(value, prefix: "station.") }
        if let group = openingGroup, !Self.digest(group, prefix: "rail."), !Self.digest(group, prefix: "custom.") { return false }
        guard sourceMinutes.count <= 512, stationMinutes.count <= 4096, listings.count <= 4096, artwork.count <= 4096,
              Self.validLanguage(language), supplement?.valid != false else { return false }
        let local = Set(supplement?.channels.map(\.id) ?? [])
        return sourceMinutes.allSatisfy { Self.digest($0.key) && Self.range.contains($0.value) } &&
            stationMinutes.allSatisfy { station($0.key) && Self.range.contains($0.value) } &&
            listings.allSatisfy { station($0.key) && $0.key != $0.value && (station($0.value) || local.contains($0.value)) } &&
            artwork.allSatisfy { station($0.key) && $0.key != $0.value && station($0.value) }
    }
}

extension LiveTVPreferences {
    private func decodeGuide(_ data: Data) -> LiveGuideEdits? {
        if data.isEmpty { return .init() }
        guard let saved = try? JSONDecoder().decode(LiveGuideEdits.self, from: data), saved.valid else { return nil }
        return saved
    }

    func guide(for scope: GuideScope, current: () -> Bool) -> LiveGuideEdits? {
        guard let data = guideRecord(for: scope, current: current), let edits = decodeGuide(data), current() else { return nil }
        return edits
    }

    func saveGuide(_ next: LiveGuideEdits, replacing prior: LiveGuideEdits, scope: GuideScope,
                   current: () -> Bool) -> Bool {
        guard next.valid, let bytes = guideRecord(for: scope, current: current), decodeGuide(bytes) == prior,
              let data = next == LiveGuideEdits() ? Data() : try? LiveTVJSON.encoder().encode(next) else { return false }
        return replaceGuideRecord(data, replacing: bytes, scope: scope, current: current)
    }
}

/// A display projection. Playback, reconciliation, sports actions and reminder admission
/// continue to use the original provider rows and clock in LiveGuideModel.
struct LiveGuideProjection {
    let edits: LiveGuideEdits
    let admitted: [String: LiveGuideChannel]
    let disabled: Set<String>
    var events: [String: LiveGuideDiscovery.Kind] = [:]

    private func allowed(_ channel: LiveGuideChannel) -> Bool {
        channel.isLinearStation && admitted[channel.key] == channel && !disabled.contains(channel.key)
    }

    private func donor(_ key: String) -> LiveGuideChannel? {
        guard let channel = admitted[key], channel.key == key, allowed(channel) else { return nil }
        return channel
    }

    func provider(for channel: LiveGuideChannel) -> LiveGuideChannel? {
        guard !disabled.contains(channel.key) else { return nil }
        guard allowed(channel), let key = edits.listings[channel.key] else { return channel }
        return donor(key)
    }

    func logo(for channel: LiveGuideChannel) -> String? {
        guard allowed(channel), let key = edits.artwork[channel.key], let alternate = donor(key),
              let logo = alternate.logo, Self.admitsLogo(logo) else { return channel.logo }
        return logo
    }

    static func admitsLogo(_ logo: String?) -> Bool {
        guard let logo, let url = URL(string: logo), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return false }
        return true
    }

    func source(for channel: LiveGuideChannel) -> String? {
        guard allowed(channel) else { return nil }
        if let provider = provider(for: channel) { return LiveGuideChannel.digest(provider.addonBase) }
        guard let key = edits.listings[channel.key], edits.supplement?.channels.contains(where: { $0.id == key }) == true
        else { return nil }
        return LiveXMLGuide.source
    }

    func minutes(for channel: LiveGuideChannel) -> Int {
        guard allowed(channel) else { return 0 }
        let source = edits.sourceMinutes.isEmpty ? nil : source(for: channel)
        return (source.flatMap { edits.sourceMinutes[$0] } ?? 0) + (edits.stationMinutes[channel.key] ?? 0)
    }

    func schedule(for channel: LiveGuideChannel, in schedules: [LiveGuideChannel: LiveGuideModel.Schedule],
                  past: [LiveGuideChannel: [LiveGuideProgramme]] = [:]) -> LiveGuideModel.Schedule? {
        var budget = Int.max
        return schedule(for: channel, in: schedules, past: past, remaining: &budget)
    }

    private func schedule(for channel: LiveGuideChannel, in schedules: [LiveGuideChannel: LiveGuideModel.Schedule],
                          past: [LiveGuideChannel: [LiveGuideProgramme]], remaining: inout Int) -> LiveGuideModel.Schedule? {
        let limit = remaining
        guard !disabled.contains(channel.key), schedules[channel] != .disabled else { return .disabled }
        let rows: [LiveGuideProgramme]
        let provider = provider(for: channel)
        if let provider {
            switch schedules[provider] {
            case .loaded(let loaded):
                remaining -= loaded.count
                rows = loaded.count <= limit ? loaded : Array(loaded.prefix(limit))
            case .disabled: return .unavailable
            case .unavailable, .loading, .none:
                guard let older = past[provider] else { return schedules[provider] }
                remaining -= older.count
                rows = older.count <= limit ? older : Array(older.prefix(limit))
            }
        } else {
            guard allowed(channel), let key = edits.listings[channel.key],
                  let listing = edits.supplement?.channels.first(where: { $0.id == key }) else { return .unavailable }
            remaining -= listing.rows.count
            rows = listing.rows.prefix(limit).map { $0.programme(language: edits.language) }
        }
        let seconds = TimeInterval(minutes(for: channel)) * 60
        let informational = seconds != 0 || edits.listings[channel.key] != nil
        let display = Self.distinct(rows)
        guard informational else { return .loaded(display) }
        return .loaded(display.map { row in
            let event = provider.map { row.isGuideEvent(on: $0, category: events[$0.key]) } == true
            return LiveGuideProgramme(id: row.id, title: row.title, start: row.start.addingTimeInterval(seconds),
                                      end: row.end.addingTimeInterval(seconds), overview: row.overview,
                                      attribution: .displayOnly, estimatedEnd: row.estimatedEnd, validRange: row.validRange,
                                      kind: event ? .event : row.kind, teams: row.teams, league: row.league)
        })
    }

    /// Only the loader has enough information to prove matching source records.
    /// It calculates occurrence and reminder eligibility before this presentation pass.
    private static func distinct(_ rows: [LiveGuideProgramme]) -> [LiveGuideProgramme] {
        guard rows.contains(where: { $0.repeatedCell != nil }) else { return rows }
        var seen = Set<String>()
        return rows.filter { row in
            guard row.validRange, let key = row.repeatedCell else { return true }
            return seen.insert(key).inserted
        }
    }

    /// One supplemental schedule can be linked to thousands of stations. Cap
    /// expansion before localising and shifting the rows, including repeated links.
    func discoverySchedules(_ channels: [LiveGuideChannel], in schedules: [LiveGuideChannel: LiveGuideModel.Schedule],
                            past: [LiveGuideChannel: [LiveGuideProgramme]] = [:], limit: Int = 8192)
        -> (schedules: [LiveGuideChannel: LiveGuideModel.Schedule], limited: Bool) {
        var result: [LiveGuideChannel: LiveGuideModel.Schedule] = [:]
        var remaining = max(0, min(limit, 8192))
        for channel in channels {
            guard remaining > 0 else { return (result, true) }
            guard case .loaded(let rows) = schedule(for: channel, in: schedules, past: past, remaining: &remaining) else { continue }
            result[channel] = .loaded(rows)
            if remaining < 0 { return (result, true) }
        }
        return (result, false)
    }

    func filter(_ channels: [LiveGuideChannel], members: Set<String>?,
                in schedules: [LiveGuideChannel: LiveGuideModel.Schedule], past: [LiveGuideChannel: [LiveGuideProgramme]] = [:])
        -> [LiveGuideChannel] {
        guard members != nil || edits.populatedOnly else { return channels }
        return channels.filter { channel in
            guard members?.contains(channel.key) != false else { return false }
            guard edits.populatedOnly else { return true }
            guard !disabled.contains(channel.key), schedules[channel] != .disabled else { return false }
            if let provider = provider(for: channel) {
                if case .loaded(let rows) = schedules[provider] { return rows.contains(where: \.validRange) }
                return schedules[provider] != .disabled && past[provider]?.isEmpty == false
            }
            guard allowed(channel), let id = edits.listings[channel.key] else { return false }
            return edits.supplement?.channels.contains { $0.id == id && !$0.rows.isEmpty } == true
        }
    }
}

struct LiveXMLGuide: Codable, Equatable, Sendable {
    static let byteLimit = 2 * 1024 * 1024
    static let source = LiveGuideChannel.digest("local-xmltv-v1")
    static let maxStations = 512
    static let maxRows = 4096

    struct Translation: Codable, Equatable, Sendable {
        let language: String
        let text: String
        var valid: Bool { LiveGuideEdits.validLanguage(language) && LiveXMLGuide.safe(text) }
    }
    struct Row: Codable, Equatable, Sendable {
        let id: String
        let start: Date
        let end: Date
        let titles: [Translation]
        let summaries: [Translation]
        let event: Bool

        func programme(language: String) -> LiveGuideProgramme {
            func select(_ values: [Translation]) -> String? {
                if language.isEmpty { return values.first?.text }
                let preferred = language.lowercased()
                let base = preferred.split(separator: "-").first
                return (values.first { $0.language.lowercased() == preferred } ??
                        values.first { $0.language.lowercased().split(separator: "-").first == base } ??
                        values.first)?.text
            }
            let title = select(titles) ?? String(localized: "Programme")
            return LiveGuideProgramme(id: id, title: title, start: start, end: end, overview: select(summaries),
                                      attribution: .displayOnly, kind: event ? .event : LiveGuideDiscovery.kind(title))
        }

        var valid: Bool {
            LiveGuideEdits.digest(id) && start.timeIntervalSince1970.isFinite && end.timeIntervalSince1970.isFinite &&
                start < end && end.timeIntervalSince(start) <= 7 * 86400 && !titles.isEmpty &&
                titles.count <= 16 && summaries.count <= 16 && titles.allSatisfy(\.valid) && summaries.allSatisfy(\.valid)
        }
    }
    struct Listing: Codable, Equatable, Sendable, Identifiable {
        let id: String
        let name: String
        var rows: [Row] = []
    }
    var channels: [Listing]
    var languages: [String] {
        Set(channels.flatMap { $0.rows.flatMap { ($0.titles + $0.summaries).map(\.language) } }).subtracting([""]).sorted()
    }
    var valid: Bool {
        guard !channels.isEmpty, channels.count <= Self.maxStations, Set(channels.map(\.id)).count == channels.count,
              channels.reduce(0, { $0 + $1.rows.count }) <= Self.maxRows else { return false }
        return channels.allSatisfy {
            LiveGuideEdits.digest($0.id, prefix: "xml.") && Self.safe($0.name) && $0.name.utf8.count <= 256 &&
                !$0.rows.isEmpty && $0.rows.allSatisfy(\.valid) && Set($0.rows.map(\.id)).count == $0.rows.count &&
                $0.rows.map(\.start) == $0.rows.map(\.start).sorted()
        }
    }

    static func safe(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 4096 && !value.contains("://") &&
            !value.contains("@") && value.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

extension LiveXMLGuide {
    enum ImportError: Error { case size, format, cancelled }

    #if !os(tvOS)
    static func read(_ url: URL) throws -> Self {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              !Task.isCancelled else { throw ImportError.format }
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .volumeIsLocalKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, values.volumeIsLocal == true,
              let size = values.fileSize, size > 0 else { throw ImportError.format }
        guard size <= byteLimit else { throw ImportError.size }
        try Task.checkCancellation()
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: byteLimit + 1), data.count == size else { throw ImportError.size }
        return try parse(data)
    }
    #endif

    /// Accept only UTF-8 XMLTV with explicit clock offsets. Reject declarations before
    /// the parser can expand a DTD. Ordinary escaped text and CDATA are still allowed.
    static func parse(_ data: Data, cancelled: @escaping () -> Bool = { Task.isCancelled }) throws -> Self {
        guard !cancelled() else { throw ImportError.cancelled }
        guard data.count <= byteLimit else { throw ImportError.size }
        guard !data.contains(0), let text = String(data: data, encoding: .utf8),
              !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY"),
              text.range(of: #"(?i)<\?xml\s[^?]*encoding\s*=\s*["'](?!utf-8["'])"#,
                         options: .regularExpression) == nil else { throw ImportError.format }
        let reader = XMLGuideReader(cancelled: cancelled)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = reader
        guard parser.parse(), parser.parserError == nil, reader.completed, !cancelled() else {
            throw cancelled() ? ImportError.cancelled : ImportError.format
        }
        var guide = Self(channels: reader.listings.filter { !$0.rows.isEmpty })
        for index in guide.channels.indices { guide.channels[index].rows.sort { $0.start < $1.start } }
        guard guide.valid else { throw ImportError.format }
        guard try JSONEncoder().encode(guide).count <= 750_000 else { throw ImportError.size }
        return guide
    }

    fileprivate static func date(_ value: String?) -> Date? {
        guard let value, value.utf8.count <= 24,
              value.range(of: #"^[0-9]{14}\s*(?:Z|[+-][0-9]{4})\z"#, options: .regularExpression) != nil else { return nil }
        let digits = Array(value.utf8.prefix(14))
        func part(_ i: Int) -> Int { Int(digits[i] - 48) * 10 + Int(digits[i+1] - 48) }
        let zone = value.suffix(5)
        var offset = 0
        if !value.hasSuffix("Z") {
            guard let h = Int(zone.dropFirst().prefix(2)), let m = Int(zone.suffix(2)),
                  h <= 14, m < 60, h < 14 || m == 0 else { return nil }
            offset = (zone.first == "-" ? -1 : 1) * (h * 3600 + m * 60)
        }
        guard let timeZone = TimeZone(secondsFromGMT: offset) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let fields = DateComponents(timeZone: timeZone, year: part(0) * 100 + part(2), month: part(4), day: part(6),
                                    hour: part(8), minute: part(10), second: part(12))
        guard part(8) < 24, part(10) < 60, part(12) < 60, fields.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: fields)
    }
}

private final class XMLGuideReader: NSObject, XMLParserDelegate {
    private let cancelled: () -> Bool
    private var path: [String] = []
    private var index: [String: Int] = [:]
    private var seen = Set<String>()
    private var nodes = 0, programmes = 0
    private var listing = 0, language = "", text = "", evidence = ""
    private var start: Date?, end: Date?
    private var event = false
    private var titles: [LiveXMLGuide.Translation] = [], summaries: [LiveXMLGuide.Translation] = []
    private(set) var listings: [LiveXMLGuide.Listing] = []
    private(set) var completed = false

    init(cancelled: @escaping () -> Bool) { self.cancelled = cancelled }

    // Fingerprint the entire programme, including unknown metadata. Two programmes with
    // different episode IDs or language alternatives must never collapse to one cell.
    private func record(_ value: String) {
        if start != nil { evidence += "\(value.utf8.count):" + value }
    }

    private func key(_ value: String?) -> String? {
        guard let value, (1...512).contains(value.utf8.count),
              value.trimmingCharacters(in: .whitespacesAndNewlines) == value else { return nil }
        return "xml." + LiveGuideChannel.digest(value)
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        nodes += 1
        guard !completed, !cancelled(), nodes <= 65_536, path.count < 12, attributes.count <= 32 else {
            parser.abortParsing(); return
        }
        path.append(name)
        switch path.count {
        case 1:
            guard name == "tv" else { parser.abortParsing(); return }
        case 2:
            if name == "channel" {
                guard listings.count < LiveXMLGuide.maxStations, let id = key(attributes["id"]), index[id] == nil else {
                    parser.abortParsing(); return
                }
                listing = listings.count
                index[id] = listing
                listings.append(.init(id: id, name: ""))
            } else if name == "programme" {
                programmes += 1
                guard programmes <= LiveXMLGuide.maxRows, let id = key(attributes["channel"]), let target = index[id],
                      let from = LiveXMLGuide.date(attributes["start"]), let to = LiveXMLGuide.date(attributes["stop"]),
                      to > from else { parser.abortParsing(); return }
                listing = target
                start = from
                end = to
                evidence = ""
                event = LiveGuideDiscovery.kind(listings[target].name, category: true) == .event
                titles = []
                summaries = []
            } else { parser.abortParsing(); return }
        case 3:
            text = ""
            language = (attributes["lang"] ?? "").replacingOccurrences(of: "_", with: "-").lowercased()
        default:
            if ["display-name", "title", "desc", "category"].contains(path[2]) { parser.abortParsing(); return }
        }
        record("<")
        record(name)
        for attribute in attributes.keys.sorted() { record(attribute); record(attributes[attribute] ?? "") }
        record(">")
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard !cancelled() else { parser.abortParsing(); return }
        record(string)
        guard path.count == 3, ["display-name", "title", "desc", "category"].contains(path[2]) else { return }
        guard text.utf8.count + string.utf8.count <= 4096 else { parser.abortParsing(); return }
        text += string
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        guard let string = String(data: data, encoding: .utf8) else { parser.abortParsing(); return }
        self.parser(parser, foundCharacters: string)
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard path.last == name, !cancelled() else { parser.abortParsing(); return }
        record("</")
        record(name)
        if path.count == 3 {
            let value = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if LiveXMLGuide.safe(value) {
                if path[1] == "channel", name == "display-name", listings[listing].name.isEmpty {
                    listings[listing] = .init(id: listings[listing].id, name: value)
                } else if path[1] == "programme", name == "category" {
                    if LiveGuideDiscovery.kind(value, category: true) == .event { event = true }
                } else if path[1] == "programme", name == "title" || name == "desc" {
                    let field = LiveXMLGuide.Translation(language: language, text: value)
                    if name == "title" { titles.append(field) } else { summaries.append(field) }
                }
            }
            text = ""
        } else if path.count == 2, name == "programme" {
            guard let start, let end, !titles.isEmpty else { parser.abortParsing(); return }
            let id = LiveGuideChannel.digest(evidence)
            if seen.insert(id).inserted {
                listings[listing].rows.append(.init(id: id, start: start, end: end, titles: titles,
                                                    summaries: summaries, event: event))
            }
            self.start = nil
            self.end = nil
            evidence = ""
        } else if path.count == 1 { completed = true }
        path.removeLast()
    }
}
