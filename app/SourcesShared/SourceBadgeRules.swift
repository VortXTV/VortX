import Foundation
import CoreFoundation
import CryptoKit

struct SourceBadgePath: Decodable, Sendable {
    let paint: String
    let strokeWidth: Double?
    let lineCap, lineJoin: String?
    let segments: [Segment]
    struct Segment: Sendable {
        let command: String
        let values: [Double]
    }
    private enum Keys: CodingKey { case paint, strokeWidth, lineCap, lineJoin, d }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        paint = try c.decode(String.self, forKey: .paint)
        strokeWidth = try c.decodeIfPresent(Double.self, forKey: .strokeWidth)
        lineCap = try c.decodeIfPresent(String.self, forKey: .lineCap)
        lineJoin = try c.decodeIfPresent(String.self, forKey: .lineJoin)
        segments = Self.parse(try c.decode(String.self, forKey: .d)) ?? []
    }

    static func parse(_ path: String) -> [Segment]? {
        let tokens = path.components(separatedBy: " ")
        guard tokens.first == "M" else { return nil }
        let arity = ["M": 2, "L": 2, "H": 1, "V": 1, "C": 6, "Q": 4, "Z": 0]
        var result: [Segment] = []
        var index = 0
        while index < tokens.count {
            let command = tokens[index]
            index += 1
            guard let count = arity[command], index + count <= tokens.count else { return nil }
            var values: [Double] = []
            for token in tokens[index..<(index + count)] {
                guard token.range(of: #"\A-?(0|[1-9][0-9]*)(\.[0-9]+)?\z"#, options: .regularExpression) != nil,
                      let value = Double(token), value.isFinite else { return nil }
                values.append(value)
            }
            result.append(Segment(command: command, values: values))
            index += count
        }
        return result
    }
}

struct SourceBadgeBook: Decodable, Sendable {
    struct Drawing: Decodable, Sendable { let viewBox: [Double]; let paths: [SourceBadgePath] }
    struct Run: Decodable, Sendable {
        let weight: Int
        let size, tracking, leading, trailing, rise: Double
        let italic: Bool
    }
    struct Part: Decodable, Sendable {
        let shape, run, text: String?
        let group: [Part]?
    }
    struct Glyph: Decodable, Sendable { let parts: [Part] }
    struct Spec: Decodable, Sendable {
        let id, category, label, spoken: String
        let shortLabel: String?
        let glyph: Glyph
        let shortGlyph: Glyph?
    }
    struct Lookup: Decodable, Sendable {
        let quality, pills, facts, factPatterns: [String: String]
    }
    struct Swatch: Decodable, Sendable { let name, hex: String }
    let shapes: [String: Drawing]
    let runStyles: [String: Run]
    let lookup: Lookup
    let languages: [String: String]
    let badges: [Spec]
    let swatches: [Swatch]
    // Only the compiled, fixture-checked catalogue is decoded here.
    static let shared = try! JSONDecoder().decode(SourceBadgeBook.self, from: Data(sourceBadgeGlyphs.utf8))
    static let byID = Dictionary(uniqueKeysWithValues: shared.badges.map { ($0.id, $0) })
}

struct SourceBadge: Sendable {
    let spec: SourceBadgeBook.Spec
    let fields: [String: String]
    var channel: String? { fields["channels"] }
    var suffix: String { channel.map { " " + $0 } ?? "" }
    var label: String { fill(spec.label) + suffix }
    var spoken: String { fill(spec.spoken) + suffix }
    var shortLabel: String? { spec.shortLabel.map { fill($0) + suffix } }
    func fill(_ template: String) -> String {
        fields.reduce(template) { $0.replacingOccurrences(of: "{\($1.key)}", with: $1.value) }
    }

    static func resolve(_ kind: String, _ value: String) -> Self? {
        let book = SourceBadgeBook.shared
        var fields: [String: String] = [:]
        let id: String?
        switch kind {
        case "quality":
            id = book.lookup.quality[value] ?? "quality.other"
            fields["label"] = value
        case "cached":
            id = value == "showsCached on Android TV" ? "cached.instant" : "cached.cached"
        case "pill":
            if value.hasSuffix(" 5.1") || value.hasSuffix(" 7.1") {
                id = book.lookup.pills[String(value.dropLast(4))]
                guard id?.hasPrefix("audio.") == true else { return nil }
                fields["channels"] = String(value.suffix(3))
            } else { id = book.lookup.pills[value] }
        case "fact":
            if let fact = book.lookup.facts[value] {
                id = fact
            } else if let match = value.wholeMatch(of: #/([0-9]+(?:\.[0-9]+)?)\s*(GB|MB)/#) {
                id = "size"
                fields["number"] = String(match.1)
                fields["unit"] = String(match.2)
                fields["unitWord"] = match.2 == "GB" ? "gigabytes" : "megabytes"
            } else if let match = value.wholeMatch(of: #/([0-9]{1,3}(?:,[0-9]{3})*) (seeders?)/#) {
                id = "seeders"
                fields["count"] = String(match.1)
                fields["word"] = String(match.2)
            } else if value.wholeMatch(of: #/[A-Z]{2}(?: [A-Z]{2})*/#) != nil {
                id = "languages"
                fields["codes"] = value
                var names = value.split(separator: " ").map { book.languages[$0.lowercased()] ?? String($0) }
                let last = names.removeLast()
                fields["names"] = names.isEmpty ? last : names.joined(separator: ", ") + " and " + last
            } else { return nil }
        default: return nil
        }
        guard let id, let spec = SourceBadgeBook.byID[id] else { return nil }
        return Self(spec: spec, fields: fields)
    }
}

/// Applied after source facts have been admitted. Anything outside the editable
/// categories, including cache, warning and release evidence, stays visible.
struct SourceBadgeLayout: Equatable, Sendable {
    enum Preset: CaseIterable { case all, essentials, technical }

    private(set) var order = SourceBadgeChoice.categories
    private(set) var hidden = Set<String>()
    init() {}

    init?(order: [String], hidden: [String]) {
        guard order.count == SourceBadgeChoice.categories.count, Set(order) == Set(SourceBadgeChoice.categories),
              hidden.count == Set(hidden).count, Set(hidden).isSubset(of: order) else { return nil }
        self.order = order
        self.hidden = Set(hidden)
    }

    static func preset(_ preset: Preset) -> Self {
        var layout = Self()
        switch preset {
        case .all: break
        case .essentials: layout.hidden = ["sourceType", "codec", "direct", "seeders"]
        case .technical: layout.order = ["quality", "codec", "range", "audio", "sourceType", "direct", "size", "seeders", "languages"]
        }
        return layout
    }

    mutating func toggle(_ key: String) {
        guard order.contains(key) else { return }
        if hidden.remove(key) == nil { hidden.insert(key) }
    }

    mutating func move(_ key: String, by offset: Int) {
        guard offset == 1 || offset == -1, let start = order.firstIndex(of: key), order.indices.contains(start + offset) else { return }
        order.swapAt(start, start + offset)
    }

    /// Keep multi-value groups (e.g. DV + HDR10) in parser order.
    func arrange<T>(_ items: [T], category: (T) -> String?) -> [T] {
        var fixed: [T] = []
        var groups: [String: [T]] = [:]
        for item in items {
            guard let key = category(item), order.contains(key) else { fixed.append(item); continue }
            if !hidden.contains(key) { groups[key, default: []].append(item) }
        }
        return fixed + order.flatMap { groups[$0] ?? [] }
    }
}

/// Player and preview layouts accept only catalogue entries. In particular a
/// missing quality is not a free-form fallback for an add-on's title or URL.
struct SourceBadgeSample: Sendable {
    private(set) var badges: [SourceBadge]
    private(set) var note: String?
    func applying(_ layout: SourceBadgeLayout?) -> Self {
        guard let layout else { return self }
        var result = self
        result.badges = layout.arrange(badges) { $0.spec.category }
        if (layout.hidden.contains("quality") && note == "Quality not reported") ||
            (layout.hidden.contains("seeders") && note == "Seeder count unavailable") { result.note = nil }
        return result
    }
    var spoken: String { (badges.map(\.spoken) + [note].compactMap { $0 }).joined(separator: ", ") }

    static let example = Self(quality: "4K", pills: ["DV", "ATMOS 7.1"], facts: ["WEB", "HEVC"])
    static let partial = Self(quality: nil, pills: [], facts: ["WEB"])

    init(quality: String?, pills: [String], facts: [String], cached: Bool = false,
         languages: [String] = [], missingSeeders: Bool = false) {
        let book = SourceBadgeBook.shared
        var parts: [SourceBadge] = []
        if let quality, book.lookup.quality[quality] != nil,
           let item = SourceBadge.resolve("quality", quality) { parts.append(item) }
        if cached, let item = SourceBadge.resolve("cached", "showsCached") { parts.append(item) }
        parts += pills.compactMap { SourceBadge.resolve("pill", $0) }
        for value in facts where value.utf8.count <= 36 {
            guard let item = SourceBadge.resolve("fact", value) else { continue }
            if item.spec.id == "languages" {
                guard value == languages.map({ $0.uppercased() }).joined(separator: " "),
                      languages.allSatisfy({ book.languages[$0] != nil }) else { continue }
            }
            if item.spec.id == "seeders" && cached { continue }
            parts.append(item)
        }
        badges = parts
        if missingSeeders { note = "Seeder count unavailable" }
        else if parts.isEmpty { note = "No details reported" }
        else if !parts.contains(where: { $0.spec.category == "quality" }) { note = "Quality not reported" }
        else { note = nil }
    }

    /// Keep short human names. Avoid URLs, account addresses, opaque IDs and
    /// credential-like labels. Never fall back to descriptions or filenames.
    static func title(_ value: String?, fallback: String) -> String {
        guard let value, value.utf8.count <= 56 else { return fallback }
        let title = value.trimmingCharacters(in: .whitespaces)
        let folded = title.lowercased().filter(\.isLetter)
        let words = title.lowercased().split(whereSeparator: { !$0.isLetter })
        guard !title.isEmpty, title.contains(where: \.isLetter),
              title.allSatisfy({ $0.isLetter || $0.isNumber || " -+()".contains($0) }),
              title.filter(\.isNumber).count <= 4, UUID(uuidString: title) == nil,
              !title.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.count > 18 }),
              !words.contains(where: { ["key", "pin", "code", "id", "seeds", "seeders", "basic", "passcode", "user"].contains($0) }),
              !["token", "password", "secret", "credential", "apikey", "passkey", "bearer", "auth", "login", "cookie",
                "username", "account", "session"]
                  .contains(where: folded.contains) else { return fallback }
        return title
    }
}

/// Classification consumes only facts the existing parser has already admitted.
struct SourceBadgeRow {
    enum Piece {
        case badge(SourceBadge), addon(String), torrent, release(String), keep(String)
        var id: String {
            switch self {
            case .badge(let badge): badge.spec.id
            case .addon: "addon"
            case .torrent: "torrent"
            case .release: "release"
            case .keep(let value): value
            }
        }
    }
    var head: [Piece] = []
    var tail: [Piece] = []

    init(quality: String?, addon: String, torrent: Bool, cached: Bool, pills: [String], facts: [String],
         device: String, release: String? = nil, languageCodes: [String] = [], layout: SourceBadgeLayout? = nil) {
        func piece(_ kind: String, _ value: String) -> Piece {
            SourceBadge.resolve(kind, value).map(Piece.badge) ?? .keep(value)
        }
        let compact = layout == nil && device == "appleTvCompact"
        if !compact, let quality { head.append(piece("quality", quality)) }
        if device.hasPrefix("appleTv") || quality?.uppercased() != addon.uppercased() || layout?.hidden.contains("quality") == true {
            head.append(.addon(addon))
        }
        if torrent { head.append(.torrent) }
        if cached { head.append(piece("cached", "showsCached")) }
        guard !compact else { return }
        if let release { head.append(.release(release)) }
        head += pills.map { piece("pill", $0) }
        guard layout != nil || device != "iPhone" else { return }
        let advertised = languageCodes.map { $0.uppercased() }.joined(separator: " ")
        tail = facts.map { value in
            let result = piece("fact", value)
            if case .badge(let badge) = result, badge.spec.id == "languages", value != advertised { return .keep(value) }
            return result
        }
        if let layout {
            head = layout.arrange(head + tail) { piece in
                if case .badge(let badge) = piece { return badge.spec.category }
                return nil
            }
            tail = []
        }
    }
}

/// The owner profile has a fixed UUID across accounts. The epoch guards
/// callbacks from an old visit, without forking the saved settings on return.
struct SourceBadgeViewer: Equatable, Sendable {
    let profile: String
    let prefix: String
    let epoch: UInt64
    var key: String { prefix + profile }

    func prefixIfCurrent(_ current: Self?) -> String? {
        current == self ? prefix : nil
    }
}

/// The same profile can leave and return without a new account session.
struct SourceBadgeVisit: Equatable, Sendable {
    let viewer: SourceBadgeViewer
    let selection: UInt64
}

struct SourceBadgeChoice: Equatable, Sendable {
    static func ownerPrefix(_ namespace: String) -> String {
        SHA256.hash(data: Data(namespace.utf8)).map { String(format: "%02x", $0) }.joined() + "."
    }

    static let packPrefix = "vortx.streams.localBadgePack.v1."
    static let styleKey = "vortx.streams.badgeStyle"
    static let seenKey = "vortx.streams.badgeStyleChooserSeen"
    static let tintsKey = "vortx.streams.badgeTints"
    static let styles = ["classic", "plain", "tinted"]
    static let categories = ["quality", "range", "audio", "sourceType", "codec", "direct", "size", "seeders", "languages"]
    var style: String
    var seen: Bool
    var tints: [String: String] = [:]

    init(style: Any? = nil, seen: Any? = nil, tints: Any? = nil) {
        self.style = (style as? String).flatMap { Self.styles.contains($0) ? $0 : nil } ?? "classic"
        self.seen = (seen as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false
        if let json = tints as? String, let values = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] {
            self.tints = Self.validTints(values)
        }
    }

    static func validTints(_ values: [String: Any]) -> [String: String] {
        var result: [String: String] = [:]
        for key in categories {
            if let hex = values[key] as? String, valid(hex) { result[key] = hex.uppercased() }
        }
        return result
    }

    static func valid(_ hex: String) -> Bool {
        hex.utf8.count == 7 && hex.first == "#" && hex.dropFirst().allSatisfy { $0.isASCII && $0.isHexDigit }
    }
    var json: String {
        guard let data = try? JSONSerialization.data(withJSONObject: tints, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
    func shouldShow(rows: Int, kids: Bool, pin: Bool, picker: Bool, playback: Bool) -> Bool {
        rows > 0 && !seen && !kids && !pin && !picker && !playback
    }
    mutating func answer(_ action: String) {
        let value = action.hasPrefix("settings:") ? String(action.dropFirst(9)) : action
        switch value {
        case "back", "keep", "classic": style = "classic"
        case "plain", "tinted": style = value
        default: return
        }
        seen = true
    }

    static func read(_ profile: String, defaults: UserDefaults = .standard) -> Self {
        Self(style: defaults.dictionary(forKey: styleKey)?[profile],
             seen: defaults.dictionary(forKey: seenKey)?[profile],
             tints: defaults.dictionary(forKey: tintsKey)?[profile])
    }
    static func removeDeleted(_ ids: Set<String>, prefix: String, defaults: UserDefaults = .standard) {
        let deleted = Set(ids.compactMap { UUID(uuidString: $0)?.uuidString }.map { prefix + $0 })
        guard !deleted.isEmpty else { return }
        for profile in deleted { defaults.removeObject(forKey: packPrefix + profile) }
        for key in [styleKey, seenKey, tintsKey] {
            guard let entries = defaults.dictionary(forKey: key) else { continue }
            let retained = entries.filter { !deleted.contains($0.key) }
            guard retained.count < entries.count else { continue }
            if retained.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(retained, forKey: key) }
        }
    }

    static func store(_ choice: Self?, profile: String, defaults: UserDefaults = .standard) {
        if choice == nil { defaults.removeObject(forKey: packPrefix + profile) }
        for (key, value) in [(styleKey, choice?.style as Any?), (seenKey, choice?.seen as Any?), (tintsKey, choice?.json as Any?)] {
            var profiles = defaults.dictionary(forKey: key) ?? [:]
            profiles[profile] = value
            if profiles.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(profiles, forKey: key) }
        }
    }
}

/// The roster carries typed, optional values. Only an explicit empty object resets colours.
struct SourceBadgePatch: Equatable, Sendable {
    let style: String?
    let seen: Bool?
    let tints: [String: String]?
    var isEmpty: Bool { style == nil && seen == nil && tints == nil }

    init(settings: [String: Any]) {
        style = (settings["badgeStyle"] as? String).flatMap { SourceBadgeChoice.styles.contains($0) ? $0 : nil }
        seen = (settings["badgeStyleChooserSeen"] as? NSNumber).flatMap {
            CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil
        }
        tints = (settings["badgeTints"] as? [String: Any]).flatMap { raw in
            let valid = SourceBadgeChoice.validTints(raw)
            return raw.isEmpty || !valid.isEmpty ? valid : nil
        }
    }

    init(from previous: SourceBadgeChoice, to next: SourceBadgeChoice) {
        style = previous.style == next.style ? nil : next.style
        seen = previous.seen == next.seen ? nil : next.seen
        tints = previous.tints == next.tints ? nil : next.tints
    }

    private init(style: String?, seen: Bool?, tints: [String: String]?) {
        self.style = style
        self.seen = seen
        self.tints = tints
    }

    func difference(from previous: Self?) -> Self {
        .init(style: previous?.style == style ? nil : style,
              seen: previous?.seen == seen ? nil : seen,
              tints: previous?.tints == tints ? nil : tints)
    }

    func applied(to previous: SourceBadgeChoice) -> SourceBadgeChoice {
        var choice = previous
        if let style { choice.style = style }
        if let seen { choice.seen = seen }
        if let tints { choice.tints = tints }
        return choice
    }
}
