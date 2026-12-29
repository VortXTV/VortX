import CryptoKit
import Foundation

struct HomeWatchOptions: Codable, Equatable, Sendable {
    enum Visibility: String, Codable, CaseIterable, Sendable { case show, dim, hide }
    var visibility: Visibility = .show
    var split = false
    var recent = false
    var requiresHistory: Bool { visibility != .show || recent }
    var allowsAutomaticCatalogueBatches: Bool { visibility != .hide }
}

extension HomeWatchOptions {
    // An unsupported display choice must not invalidate a viewer's existing folders and order.
    init(from decoder: Decoder) throws {
        self.init()
        guard let values = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        visibility = (try? values.decode(Visibility.self, forKey: .visibility)) ?? .show
        split = (try? values.decode(Bool.self, forKey: .split)) ?? false
        recent = (try? values.decode(Bool.self, forKey: .recent)) ?? false
    }
}

/// This overlay never becomes part of the account's catalogue order, a backup or an export.
/// A source key includes the configured instance, but only its digest enters this document.
struct HomeCatalogueLayout: Codable, Equatable {
    struct RowStyle: Codable, Equatable, Sendable {
        enum Ranking: String, Codable, CaseIterable, Sendable { case provider, latest, earliest }
        enum Shape: String, Codable, CaseIterable, Sendable {
            case profile, portrait, landscape

            func landscape(default value: Bool) -> Bool { self == .profile ? value : self == .landscape }
        }
        var ranking: Ranking = .provider
        var shape: Shape = .profile
    }
    struct Folder: Identifiable, Codable, Equatable {
        let id: String
        var title: String
    }
    struct Group: Identifiable, Equatable {
        let id: String
        let children: [String]
    }
    struct Genre: Codable, Equatable, Sendable {
        let value: String
        /// The row already identifies its configured transport. Bind the manifest ID too.
        let source: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.source == rhs.source && lhs.value.utf8.elementsEqual(rhs.value.utf8)
        }

        static func isPlain(_ value: String) -> Bool {
            let text = value.precomposedStringWithCompatibilityMapping
            guard (1...60).contains(value.utf16.count), value.utf8.count <= 240,
                  value == value.trimmingCharacters(in: .whitespacesAndNewlines),
                  value.rangeOfCharacter(from: .controlCharacters) == nil,
                  text != ".", text != ".." else { return false }
            return text.range(
                of: #"(?i)://|www\.|[/\\@?#=%]|manifest\.json|[a-z0-9_-]{24,}|(?:auth(?:orization)?|access|session|cookie|token|password|pwd|passcode|signature|secret|api[_-]?key|key|credentials?)\s*:|bearer\s+"#,
                options: .regularExpression) == nil
        }
    }

    static let byteLimit = 384 * 1024
    private static let maxEntries = 2048
    private(set) var folders: [Folder] = []
    private(set) var members: [String: String] = [:]
    private var order: [String] = []
    var pins: [String: Bool] = [:]
    var visibility: [String: Bool] = [:]
    private var bingeCatFolder: String?
    private var rowStyles: [String: RowStyle]?
    private var suppressRepeats: Bool?
    var hideRepeats: Bool {
        get { suppressRepeats == true }
        set { suppressRepeats = newValue ? true : nil }
    }
    subscript(style id: String) -> RowStyle {
        get { rowStyles?[id] ?? .init() }
        set {
            guard id.hasPrefix("r.") else { return }
            if newValue == .init() {
                rowStyles?[id] = nil
                if rowStyles?.isEmpty == true { rowStyles = nil }
            } else {
                if rowStyles == nil { rowStyles = [:] }
                rowStyles?[id] = newValue
            }
        }
    }

    // A change to these choices does not retire the viewer's open folder or fetch new pages.
    mutating func adoptRowStyles(from next: Self) {
        rowStyles = next.rowStyles
        suppressRepeats = next.suppressRepeats
    }
    // Apply these defaults only to a verified viewer without a saved layout.
    // Older documents omitted both an empty source choice and "show repeats".
    static var fresh: Self {
        var layout = Self()
        layout.hideRepeats = true
        layout.useAllReleaseSources = true
        return layout
    }

    // Source choices are local display preferences. They never widen Home's load window.
    private var allReleaseCatalogues: Bool?
    private var latestReleases: Set<String>?
    var useAllReleaseSources: Bool {
        get { allReleaseCatalogues == true }
        set { allReleaseCatalogues = newValue ? true : nil }
    }
    var showsReleases: Bool { useAllReleaseSources || !releaseSources.isEmpty }
    func includesReleaseSource(_ id: String) -> Bool {
        id.hasPrefix("r.") && (useAllReleaseSources || releaseSources.contains(id))
    }
    var releaseSources: Set<String> {
        get { latestReleases ?? [] }
        set {
            latestReleases = newValue.isEmpty ? nil : newValue
            useAllReleaseSources = false
        }
    }
    var resetKeepingReleaseSources: Self {
        var reset = Self.fresh
        reset.latestReleases = latestReleases
        reset.allReleaseCatalogues = allReleaseCatalogues
        return reset
    }
    // Absent in earlier layouts. Returning to defaults leaves the original document unchanged.
    private var homeWatching: HomeWatchOptions?
    var watching: HomeWatchOptions {
        get { homeWatching ?? .init() }
        set { homeWatching = newValue == .init() ? nil : newValue }
    }
    // Optional for documents saved before genre filters were available.
    private var storedGenres: [String: Genre]?
    var genres: [String: Genre] { storedGenres ?? [:] }

    mutating func setGenre(_ genre: Genre?, for id: String) {
        guard id.hasPrefix("r.") else { return }
        var updated = genres
        updated[id] = genre
        storedGenres = updated.isEmpty ? nil : updated
    }

    private static func digest(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }
    static func catalogue(_ key: String) -> String { "r." + digest(key) }
    static func collection(_ id: String) -> String { "c." + digest(id) }
    static func storageKey(account: String, profile: UUID) -> String {
        "vortx.local.homeLayout.v1." + digest(account + "/" + profile.uuidString)
    }

    static func isBingeCat(_ transport: String) -> Bool {
        // Check the literal authority and path before a URL parser can repair an alias.
        transport.utf8.count <= 8192 && transport.range(
            of: #"\A(?i:https://bingecat\.com)(?::443)?/stremio/(?!(?i:configure|manifest\.json)(?:/|\z))[a-zA-Z0-9_~-][a-zA-Z0-9_.~-]*={0,2}(?:/(?:manifest\.json)?)?\z"#,
            options: .regularExpression) != nil
    }

    func visible(_ id: String, byDefault: Bool = true) -> Bool { visibility[id] ?? byDefault }

    /// A board row can move above the initial window or hide its pagination trigger.
    /// Choosing an imported collection alone must never widen the catalogue range.
    var customisesCatalogues: Bool {
        !genres.isEmpty || !members.isEmpty || order.contains { $0.hasPrefix("r.") }
            || pins.contains { $0.key.hasPrefix("r.") && $0.value }
            || visibility.contains { $0.key.hasPrefix("r.") && !$0.value }
    }

    func admitsCatalogue(_ key: String) -> Bool {
        let id = Self.catalogue(key)
        return visible(id) && (members[id].map { visible($0) } ?? true)
    }

    func ordered(_ ids: [String], defaults: Set<String> = []) -> [String] {
        var unique = Set<String>()
        let stable = ids.filter { unique.insert($0).inserted }
        let ranks = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        return stable.sorted { a, b in
            let left = pins[a] ?? defaults.contains(a), right = pins[b] ?? defaults.contains(b)
            if left != right { return left }
            return (ranks[a] ?? Int.max) < (ranks[b] ?? Int.max)
        }
    }

    /// Uninstalled or unloaded rows are absent from this projection only. A returning row
    /// recovers its position, folder and visibility without leaving a dead link on Home.
    func groups(_ ids: [String], editing: Bool = false) -> [Group] {
        let rows = ordered(ids).filter { editing || visible($0) }
        let nested = Dictionary(grouping: rows.filter { members[$0] != nil }) { members[$0]! }
        let loose = rows.filter { members[$0] == nil }
        let available = folders.compactMap { folder in
            editing || (visible(folder.id) && nested[folder.id] != nil) ? folder.id : nil
        }
        return ordered(available + loose).map { Group(id: $0, children: nested[$0] ?? []) }
    }

    /// Flatten the current Home order and visibility into a fresh local document. Rebuild every
    /// row from an installed catalogue. Never carry folder IDs, titles, filters or collection links.
    func rowPresentation(installed: [String], hidden: [String], ranked: [String]) -> Self? {
        guard !installed.isEmpty, installed.count <= Self.maxEntries else { return nil }
        let approved = installed.map(Self.catalogue)
        let available = Set(approved), suppressed = Set(hidden.map(Self.catalogue))
        var seen = Set<String>()
        var rows: [String] = []
        var copy = Self()
        for row in ranked.map(Self.catalogue) + approved where available.contains(row) && seen.insert(row).inserted {
            rows.append(row)
            if suppressed.contains(row) || !visible(row) || members[row].map({ !visible($0) }) == true {
                copy.visibility[row] = false
            }
        }
        for group in groups(rows, editing: true) {
            if group.id.hasPrefix("r.") { copy.order.append(group.id) }
            else { copy.order.append(contentsOf: group.children) }
        }
        return copy
    }

    mutating func move(_ id: String, by offset: Int, among siblings: [String]) {
        guard offset == 1 || offset == -1, let index = siblings.firstIndex(of: id),
              siblings.indices.contains(index + offset) else { return }
        var moved = siblings
        moved.swapAt(index, index + offset)
        let affected = Set(moved)
        order = moved + order.filter { !affected.contains($0) }
    }

    private static func cleanTitle(_ value: String) -> String? {
        let title = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf8.count <= 240, title.count <= 80,
              title.rangeOfCharacter(from: .controlCharacters) == nil,
              !title.contains("://"), !title.localizedCaseInsensitiveContains("manifest.json") else { return nil }
        return title
    }

    mutating func createFolder(_ value: String) -> String? {
        guard folders.count < 64, let title = Self.cleanTitle(value),
              !folders.contains(where: { $0.title.caseInsensitiveCompare(title) == .orderedSame }) else { return nil }
        let id = "f." + UUID().uuidString
        folders.append(.init(id: id, title: title))
        return id
    }

    mutating func rename(_ id: String, to value: String) -> Bool {
        guard let index = folders.firstIndex(where: { $0.id == id }), let title = Self.cleanTitle(value),
              !folders.contains(where: { $0.id != id && $0.title.caseInsensitiveCompare(title) == .orderedSame })
        else { return false }
        folders[index].title = title
        return true
    }

    mutating func place(_ id: String, in folder: String?) {
        guard id.hasPrefix("r."), folder == nil || folders.contains(where: { $0.id == folder }) else { return }
        members[id] = folder
    }

    mutating func applyFolder(_ id: String, rows: [String]) {
        for row in rows { place(row, in: id) }
        let ranked = Set(order)
        order += rows.filter { !ranked.contains($0) }
    }

    mutating func removeFolder(_ id: String) {
        guard folders.contains(where: { $0.id == id }) else { return }
        folders.removeAll { $0.id == id }
        members = members.filter { $0.value != id }
        order.removeAll { $0 == id }
        pins[id] = nil
        visibility[id] = nil
        if bingeCatFolder == id { bingeCatFolder = nil }
    }

    mutating func groupBingeCat(_ ids: [String]) -> String? {
        guard !ids.isEmpty else { return nil }
        let existing = bingeCatFolder ?? folders.first { $0.title.caseInsensitiveCompare("BingeCat") == .orderedSame }?.id
        guard let folder = existing ?? createFolder("BingeCat") else { return nil }
        bingeCatFolder = folder
        for id in ids { place(id, in: folder) }
        return folder
    }

    private var valid: Bool {
        let folderIDs = Set(folders.map(\.id))
        func validID(_ id: String) -> Bool {
            if folderIDs.contains(id) { return true }
            guard id.hasPrefix("r.") || id.hasPrefix("c."), id.utf8.count == 46 else { return false }
            return Data(base64Encoded: String(id.dropFirst(2)))?.count == 32
        }
        guard folders.count <= 64, folders.count == folderIDs.count,
              folders.allSatisfy({ $0.id.hasPrefix("f.") && UUID(uuidString: String($0.id.dropFirst(2))) != nil
                  && Self.cleanTitle($0.title) == $0.title }),
              bingeCatFolder.map(folderIDs.contains) ?? true,
              (rowStyles?.count ?? 0) <= Self.maxEntries,
              rowStyles?.keys.allSatisfy({ $0.hasPrefix("r.") && validID($0) }) != false,
              releaseSources.count <= Self.maxEntries,
              releaseSources.allSatisfy({ $0.hasPrefix("r.") && validID($0) }),
              [order.count, members.count, pins.count, visibility.count].allSatisfy({ $0 <= Self.maxEntries }),
              genres.count <= Self.maxEntries, genres.allSatisfy({ id, genre in
                  id.hasPrefix("r.") && validID(id) && genre.source.hasPrefix("r.") && validID(genre.source)
                      && Genre.isPlain(genre.value)
              }),
              Set(order).count == order.count, order.allSatisfy(validID),
              pins.keys.allSatisfy(validID), visibility.keys.allSatisfy(validID),
              members.allSatisfy({ $0.key.hasPrefix("r.") && validID($0.key) && folderIDs.contains($0.value) })
        else { return false }
        return true
    }

    static func read(_ data: Data) -> Self? {
        guard data.count <= byteLimit, let decoded = try? JSONDecoder().decode(Self.self, from: data),
              decoded.valid else { return nil }
        return decoded
    }

    func encoded() throws -> Data {
        guard valid else { throw CocoaError(.coderInvalidValue) }
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.byteLimit else { throw CocoaError(.fileWriteOutOfSpace) }
        return data
    }

    func persist(in defaults: UserDefaults, key: String, current: () -> Bool) -> Bool {
        guard let data = try? encoded(), !Task.isCancelled, current() else { return false }
        if self == Self.fresh { defaults.removeObject(forKey: key) }
        else { defaults.set(data, forKey: key) }
        return true
    }
}

extension HomeCatalogueLayout.RowStyle {
    init(from decoder: Decoder) throws {
        self.init()
        guard let values = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        ranking = (try? values.decode(Ranking.self, forKey: .ranking)) ?? .provider
        shape = (try? values.decode(Shape.self, forKey: .shape)) ?? .profile
    }
}
