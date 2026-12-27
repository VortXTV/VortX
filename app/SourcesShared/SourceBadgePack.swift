import Foundation

/// Local display overrides. Never authored into a profile patch or a general settings backup.
struct SourceBadgePack: Equatable, Sendable {
    enum Failure: Error { case malformed, unsupported, tooLarge, unavailable }

    struct Preview: Sendable {
        let pack: SourceBadgePack
        let mapped: Int?
        let ignored: Int
    }

    static let maximumBytes = 64 * 1024
    var choice: SourceBadgeChoice
    var layout: SourceBadgeLayout

    init(choice: SourceBadgeChoice, layout: SourceBadgeLayout = .init()) {
        self.choice = choice
        self.choice.seen = true
        self.layout = layout
    }

    var json: String {
        let fields: [String: Any] = ["version": 1, "style": choice.style, "tints": choice.tints,
                                     "order": layout.order, "hidden": layout.order.filter(layout.hidden.contains)]
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func object(_ data: Data) throws -> OwnerHistoryExactJSON.Object {
        guard data.count <= maximumBytes else { throw Failure.tooLarge }
        // Reject duplicate keys before any dictionary decoder can silently collapse them.
        return try OwnerHistoryExactJSON.Object(data)
    }

    static func decode(_ data: Data) throws -> Self {
        try decode(object(data))
    }

    private static func decode(_ root: OwnerHistoryExactJSON.Object) throws -> Self {
        guard root["version"] == Data("1".utf8) else { throw Failure.unsupported }
        guard Set(root.fields.keys) == ["version", "style", "order", "hidden", "tints"] else { throw Failure.malformed }
        let decoder = JSONDecoder()
        let style = try root.text("style")
        let order = try decoder.decode([String].self, from: root.required("order"))
        let hidden = try decoder.decode([String].self, from: root.required("hidden"))
        let raw = try decoder.decode([String: String].self, from: root.required("tints"))
        var choice = SourceBadgeChoice(style: style, seen: true)
        choice.tints = SourceBadgeChoice.validTints(raw)
        guard choice.style == style, raw.count == choice.tints.count,
              let layout = SourceBadgeLayout(order: order, hidden: hidden) else { throw Failure.malformed }
        return Self(choice: choice, layout: layout)
    }

    /// A foreign filter pack is a suggestion for colours and visibility only.
    /// Never execute, persist or display patterns, custom labels, links or artwork.
    static func preview(_ data: Data) throws -> Preview {
        let root = try object(data)
        guard root["version"] == nil, let filters = root["filters"] else {
            return Preview(pack: try decode(root), mapped: nil, ignored: 0)
        }
        guard root["style"] == nil, root["order"] == nil, root["tints"] == nil, root["hidden"] == nil else { throw Failure.malformed }
        struct Filter: Decodable {
            let name: String
            let isEnabled: Bool
            let tagColor: String?
        }
        let items = try JSONDecoder().decode([Filter].self, from: filters)
        var choice = SourceBadgeChoice(style: "tinted", seen: true)
        var order: [String] = []
        var hidden: [String] = []
        for item in items {
            guard let key = category(item.name), !order.contains(key) else { continue }
            if let hex = item.tagColor {
                guard SourceBadgeChoice.valid(hex) else { throw Failure.malformed }
                choice.tints[key] = hex.uppercased()
            }
            order.append(key)
            if !item.isEnabled { hidden.append(key) }
        }
        let mapped = order.count
        order += SourceBadgeChoice.categories.filter { !order.contains($0) }
        guard mapped > 0, let layout = SourceBadgeLayout(order: order, hidden: hidden) else { throw Failure.unsupported }
        return Preview(pack: Self(choice: choice, layout: layout), mapped: mapped, ignored: items.count - mapped)
    }

    private static func category(_ name: String) -> String? {
        let normalized = name.lowercased().filter { !" -_".contains($0) }
        switch normalized {
        case "quality", "resolution", "4k", "2160p", "1080p", "720p": return "quality"
        case "range", "dynamicrange", "hdr", "hdr10", "hdr10+", "dv", "dolbyvision": return "range"
        case "audio", "audiocodec", "audioformat", "atmos", "dolbyatmos", "dts", "truehd": return "audio"
        case "sourcetype", "source", "remux", "bluray", "web", "webdl": return "sourceType"
        case "codec", "videocodec", "hevc", "av1", "h264", "h.264", "h265", "h.265": return "codec"
        case "direct": return "direct"
        case "size", "filesize": return "size"
        case "seeders", "seeds": return "seeders"
        case "languages", "language", "audiolanguages": return "languages"
        default: return nil
        }
    }

    static func read(_ profile: String, defaults: UserDefaults = .standard) -> Self? {
        guard let data = defaults.data(forKey: SourceBadgeChoice.packPrefix + profile) else { return nil }
        return try? decode(data)
    }

    /// Compare against both the opening visit and the last saved value. A late importer,
    /// colour picker, or second window cannot take ownership of a different edit.
    @MainActor
    static func replace(_ next: Self?, expected: Self?, visit: SourceBadgeVisit, current: SourceBadgeVisit?,
                        defaults: UserDefaults = .standard) -> Bool {
        let profile = visit.viewer.key
        guard visit == current, read(profile, defaults: defaults) == expected else { return false }
        let key = SourceBadgeChoice.packPrefix + profile
        if let next {
            let data = Data(next.json.utf8)
            guard (try? decode(data)) == next else { return false }
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        return true
    }
}
