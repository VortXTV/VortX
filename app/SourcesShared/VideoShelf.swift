import Foundation

/// Only a typed identifier and an optional local title survive the paste.
struct VideoLink: Equatable, Identifiable, Codable {
    enum Kind: String, CaseIterable, Codable { case next, video, channel, playlist }
    fileprivate(set) var kind: Kind
    fileprivate(set) var pinned = false
    let code: String
    let label: String
    var id: String {
        let identifier = kind == .channel && code.hasPrefix("@") ? code.lowercased() : code
        return (kind == .next ? Kind.video : kind).rawValue + "/" + identifier
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: "^" + pattern + #"\z"#, options: .regularExpression) != nil
    }

    private var path: String? {
        guard code.utf8.count <= 64, code.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        switch kind {
        case .next, .video:
            return Self.matches(code, "[A-Za-z0-9_-]{11}") ? "watch?v=" + code : nil
        case .channel:
            if Self.matches(code, "UC[A-Za-z0-9_-]{22}") { return "channel/" + code }
            return Self.matches(code, "@[A-Za-z0-9_.-]{3,30}") ? code : nil
        case .playlist:
            return Self.matches(code, "PL[A-Za-z0-9_-]{10,62}") ? "playlist?list=" + code : nil
        }
    }

    private static let spaces = CharacterSet.whitespaces.subtracting(.controlCharacters)
    private static let unsafeLabel = #"[\p{Cc}\p{Cf}\x{2028}\x{2029}/\\<>]|www\.|(?:data|file|magnet|javascript):|(?:token|password|key|auth)\s*="#

    var url: URL? {
        // Match UTF-16 ranges so a format scalar inside a grapheme cannot disappear in String.Index conversion.
        guard let path, label.utf16.count <= 80, label == label.trimmingCharacters(in: Self.spaces),
              (label as NSString).range(of: Self.unsafeLabel, options: [.regularExpression, .caseInsensitive]).location == NSNotFound
        else { return nil }
        return URL(string: "https://www.youtube.com/" + path)
    }

    init?(_ input: String, label: String = "") {
        guard input.utf8.count <= 1024, input.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        self.label = label.trimmingCharacters(in: Self.spaces)
        if input.count == 11 {
            kind = .video
            code = input
        } else {
            let short = "https://youtu.be/"
            let sites = [short, "https://youtube.com/", "https://www.youtube.com/", "https://m.youtube.com/"]
            guard let site = sites.first(where: { input.hasPrefix($0) }) else { return nil }
            let parts = input.dropFirst(site.count).split(separator: "?", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { return nil }
            var parameters = [String: String]()
            if parts.count == 2 {
                for pair in parts[1].split(separator: "&", omittingEmptySubsequences: false) {
                    let entry = pair.split(separator: "=", omittingEmptySubsequences: false)
                    guard entry.count == 2, parameters.updateValue(String(entry[1]), forKey: String(entry[0])) == nil
                    else { return nil }
                }
            }
            let route = String(parts[0])
            if site == short { kind = .video; code = route }
            else if route == "watch" { kind = .video; code = parameters.removeValue(forKey: "v") ?? "" }
            else if route == "playlist" { kind = .playlist; code = parameters.removeValue(forKey: "list") ?? "" }
            else if route.hasPrefix("@") { kind = .channel; code = route }
            else {
                let path = route.split(separator: "/", omittingEmptySubsequences: false)
                guard path.count == 2, ["shorts", "live", "channel"].contains(path[0]),
                      !path[1].hasPrefix("@") else { return nil }
                kind = path[0] == "channel" ? .channel : .video
                code = String(path[1])
            }
            let ignored = ["si", "feature", "t", "start", "pp", "ab_channel", "utm_source", "utm_medium",
                           "utm_campaign", "utm_term", "utm_content"]
            guard parameters.allSatisfy({ ignored.contains($0.key) && Self.matches($0.value, "[A-Za-z0-9_.-]{1,256}") })
            else { return nil }
        }
        guard url != nil else { return nil }
    }

    static func group(_ rows: [Self], kind: Kind, search: String) -> [Self] {
        let visible = rows.filter { $0.kind == kind && $0.matches(search) }
        if kind == .next { return visible }
        return visible.filter(\.pinned) + visible.filter { !$0.pinned }
    }

    func matches(_ search: String) -> Bool {
        search.isEmpty || code.localizedStandardContains(search) || label.localizedStandardContains(search)
    }
}

/// Every read, edit and external handoff requires the same live viewer, including the visit generation.
@MainActor struct VideoShelf<Owner: Equatable> {
    let owner: Owner
    let key: String
    var defaults: UserDefaults = .standard
    let current: () -> Owner?
    var active: Bool { owner == current() }

    enum Edit {
        case save(VideoLink), pin(VideoLink), queue(VideoLink), move(VideoLink, Int), remove(VideoLink), clear
    }

    private func encode(_ rows: [VideoLink]) -> Data? {
        guard rows.count <= 100, Set(rows.map(\.id)).count == rows.count, rows.allSatisfy({ $0.url != nil })
        else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(rows), data.count <= 128 * 1024 else { return nil }
        return data
    }

    func read() -> [VideoLink]? {
        guard active else { return nil }
        guard let value = defaults.object(forKey: key) else { return active ? [] : nil }
        guard let data = value as? Data, data.count <= 128 * 1024,
              let rows = try? JSONDecoder().decode([VideoLink].self, from: data), encode(rows) == data, active
        else { return nil }
        return rows
    }

    func destination(_ link: VideoLink) -> URL? {
        guard read()?.contains(link) == true else { return nil }
        return link.url
    }

    func apply(_ edit: Edit, replacing prior: [VideoLink]?) -> [VideoLink]? {
        guard !Task.isCancelled, active, read() == prior else { return nil }
        var rows = prior ?? []
        if prior == nil { guard case .clear = edit else { return nil } }
        switch edit {
        case .save(let item): rows.append(item)
        case .pin(let item):
            guard item.kind != .next, let i = rows.firstIndex(of: item) else { return nil }
            rows[i].pinned.toggle()
        case .queue(let item):
            guard let i = rows.firstIndex(of: item), item.kind == .video || item.kind == .next else { return nil }
            var moved = rows.remove(at: i)
            moved.kind = item.kind == .video ? .next : .video
            moved.pinned = false
            rows.append(moved)
        case .move(let item, let offset):
            let section = rows.indices.filter {
                rows[$0].kind == item.kind && (item.kind == .next || rows[$0].pinned == item.pinned)
            }
            guard let index = section.firstIndex(where: { rows[$0] == item }), [-1, 1].contains(offset),
                  section.indices.contains(index + offset) else { return nil }
            rows.swapAt(section[index], section[index + offset])
        case .remove(let item):
            guard let index = rows.firstIndex(of: item) else { return nil }
            rows.remove(at: index)
        case .clear: rows.removeAll()
        }
        guard let data = encode(rows), active else { return nil }
        if rows.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(data, forKey: key) }
        return read() == rows ? rows : nil
    }
}
