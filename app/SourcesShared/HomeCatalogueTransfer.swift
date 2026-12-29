import Foundation

/// A selected source is an opaque row identity, never a stored URL. Resolve its exact
/// installation again immediately before a request and after the answer arrives.
struct BingeCatCatalogue: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let instance: Int
    let type: String
    let browseable: Bool
    let searchable: Bool

    static func choices(installed: [CoreDescriptor], disabled: Set<String>, hidden: Set<String>,
                        layout: HomeCatalogueLayout,
                        searchAllowed: (String, String) -> Bool = { _, _ in true }) -> [Self] {
        guard installed.contains(where: { HomeCatalogueLayout.isBingeCat($0.transportUrl) }) else { return [] }
        let screen = CatalogueExportScreen(installed)
        var choices: [Self] = []
        var seen = Set<String>(), repeated = Set<String>()
        for (index, addon) in installed.enumerated() {
            guard HomeCatalogueLayout.isBingeCat(addon.transportUrl),
                  !disabled.contains(ProfileAddonPreferencesPolicy.identity(addon.transportUrl)) else { continue }
            for (number, catalog) in addon.manifest.catalogs.enumerated() {
                let key = CatalogLayoutKey.make(base: addon.transportUrl, type: catalog.type, id: catalog.id)
                let id = HomeCatalogueLayout.catalogue(key)
                guard seen.insert(id).inserted else { repeated.insert(id); continue }
                guard !hidden.contains(key), layout.admitsCatalogue(key),
                      catalog.permitsHome || catalog.permitsSearch, addon.manifest.offers(catalog),
                      segment(catalog.type) != nil, segment(catalog.id) != nil else { continue }
                let searchable = catalog.permitsSearch && searchAllowed(addon.transportUrl, catalog.type)
                guard catalog.permitsHome || searchable else { continue }
                let name = catalog.name ?? catalog.id
                let title = screen?.allowsTitle(name) == true ? name : String(localized: "Catalogue \(number + 1)")
                let type = screen?.allowsCoordinate(catalog.type) == true ? " · " + catalog.type : ""
                choices.append(Self(id: id, title: title + type, instance: index + 1,
                                    type: catalog.type, browseable: catalog.permitsHome, searchable: searchable))
            }
        }
        return choices.filter { !repeated.contains($0.id) }
    }

    func url(installed: [CoreDescriptor], disabled: Set<String>, hidden: Set<String>,
             layout: HomeCatalogueLayout, query: String?, skip: Int?,
             searchAllowed: (String, String) -> Bool = { _, _ in true }) -> URL? {
        let query = query?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let current = Self.choices(installed: installed, disabled: disabled, hidden: hidden, layout: layout,
                                         searchAllowed: searchAllowed).first(where: { $0.id == id && $0.instance == instance }),
              current.type == type, current.title == title, installed.indices.contains(instance - 1),
              query == nil ? (browseable && current.browseable) : (searchable && current.searchable) else { return nil }
        let addon = installed[instance - 1]
        guard let catalog = addon.manifest.catalogs.first(where: {
            HomeCatalogueLayout.catalogue(CatalogLayoutKey.make(base: addon.transportUrl, type: $0.type, id: $0.id)) == id
        }), catalog.accepts(query: query, skip: skip),
              let type = Self.segment(catalog.type), let name = Self.segment(catalog.id),
              var components = URLComponents(string: addon.transportUrl) else { return nil }
        var path = components.percentEncodedPath
        if path.hasSuffix("/manifest.json") { path.removeLast("/manifest.json".count) }
        else if path.hasSuffix("/") { path.removeLast() }
        var extras: [String] = []
        if let query {
            guard let escaped = Self.segment(query) else { return nil }
            extras.append("search=" + escaped)
        }
        if let skip { extras.append("skip=" + String(skip)) }
        path += "/catalog/" + type + "/" + name
        if !extras.isEmpty { path += "/" + extras.joined(separator: "&") }
        components.percentEncodedPath = path + ".json"
        guard let url = components.url, url.absoluteString.utf8.count <= AddonPairingProtocol.maxManifestURLBytes else { return nil }
        return url
    }

    private static func segment(_ value: String) -> String? {
        guard !value.isEmpty, value != ".", value != "..", value.utf8.count <= 1024,
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return value.addingPercentEncoding(withAllowedCharacters:
            CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))
    }
}

/// A local projection of a validated preview. The file cannot nominate a transport,
/// unhide a catalogue, or select a different installation from the browser's binding.
struct HomeCatalogueImport: Equatable {
    struct Row: Identifiable, Equatable {
        let id: String
        let title: String
        let genre: HomeCatalogueLayout.Genre?
    }
    struct Group: Identifiable, Equatable {
        let title: String
        let pinned: Bool
        let rows: [Row]
        var id: String { title }
    }
    private(set) var groups: [Group] = []
    private(set) var included = 0
    private(set) var omitted: Int

    init(document: XperienceCollections.Document, bindings: [String: XperienceAddonBinding.Mapping],
         layout: HomeCatalogueLayout, eligible: [String], installed: [CoreDescriptor]) {
        omitted = document.collections.flatMap(\.folders).reduce(0) { $0 + $1.sources.count }
        guard let screen = CatalogueExportScreen(installed) else { return }
        let available = Set(eligible)
        let genres = HomeGenreCatalogues(installed: installed, only: available)
        typealias Coordinate = HomeCatalogueTransfer.Source
        var lookup: [Coordinate: (String, XperienceAddonBinding.Mapping)] = [:]
        var seen = Set<Coordinate>(), repeated = Set<Coordinate>()
        for addon in installed {
            guard let manifest = addon.manifest.id, screen.allowsCoordinate(manifest) else { continue }
            let candidate = try? XperienceAddonBinding.Candidate(manifestID: manifest, transport: addon.transportUrl, catalogs: [])
            for catalog in addon.manifest.catalogs {
                let coordinate = Coordinate(addonId: manifest, type: catalog.type, catalogId: catalog.id)
                guard seen.insert(coordinate).inserted else { repeated.insert(coordinate); continue }
                let key = CatalogLayoutKey.make(base: addon.transportUrl, type: catalog.type, id: catalog.id)
                let id = HomeCatalogueLayout.catalogue(key)
                guard available.contains(id), layout.admitsCatalogue(key), catalog.permitsHome,
                      addon.manifest.resources != nil, addon.manifest.offers(catalog), let candidate,
                      screen.allowsCoordinate(catalog.type), screen.allowsCoordinate(catalog.id) else { continue }
                lookup[coordinate] = (id, candidate.mapping)
            }
        }
        var used = Set<String>(), titles = Set<String>()
        var remaining = 64 - layout.folders.count
        for collection in document.collections where screen.allowsTitle(collection.title) {
            for folder in collection.folders where screen.allowsTitle(folder.title) {
                let qualified = collection.title + " · " + folder.title
                let title = collection.title != folder.title && screen.allowsTitle(qualified) ? qualified : folder.title
                guard !titles.contains(title.lowercased()) else { continue }
                let existing = layout.folders.first { $0.title.caseInsensitiveCompare(title) == .orderedSame }
                guard existing.map({ layout.visible($0.id) }) ?? (remaining > 0) else { continue }
                var rows: [Row] = []
                for source in folder.sources where source.isAddon {
                    guard let manifest = source.addonID, let type = source.type, let catalog = source.catalogID else { continue }
                    let coordinate = Coordinate(addonId: manifest, type: type, catalogId: catalog)
                    guard !repeated.contains(coordinate), let (id, installedBinding) = lookup[coordinate],
                          bindings[XperienceAddonBinding.key(for: source)] == installedBinding,
                          !used.contains(id) else { continue }
                    let genre: HomeCatalogueLayout.Genre?
                    if let value = source.genre {
                        guard let selection = genres.entries[id]?.selection(value) else { continue }
                        genre = selection
                    } else { genre = nil }
                    used.insert(id)
                    rows.append(.init(id: id, title: "\(manifest) · \(type) · \(catalog)", genre: genre))
                }
                guard !rows.isEmpty else { continue }
                if existing == nil { remaining -= 1 }
                titles.insert(title.lowercased())
                let pinned = existing.map { layout.pins[$0.id] == true } ?? collection.pinToTop
                groups.append(.init(title: title, pinned: pinned, rows: rows))
                included += rows.count
                omitted -= rows.count
            }
        }
    }

    func applying(to layout: HomeCatalogueLayout) -> HomeCatalogueLayout? {
        guard !groups.isEmpty else { return nil }
        var next = layout
        for group in groups {
            let existing = next.folders.first { $0.title.caseInsensitiveCompare(group.title) == .orderedSame }
            guard let folder = existing?.id ?? next.createFolder(group.title), next.visible(folder) else { return nil }
            if existing == nil { next.pins[folder] = group.pinned }
            next.applyFolder(folder, rows: group.rows.map(\.id))
            for row in group.rows { next.setGenre(row.genre, for: row.id) }
        }
        return next
    }
}

extension CoreManifest {
    var searchControlTypes: [String] {
        ["movie", "series"].filter { type in
            catalogs.contains { $0.type.lowercased() == type && $0.permitsSearch && offers($0, forSearch: true) }
        }
    }

    func offers(_ catalog: CoreManifestCatalog, forSearch: Bool = false) -> Bool {
        func matches(_ value: String) -> Bool { value.utf8.elementsEqual(catalog.type.utf8) }
        // Native installation writes an omitted global list as an empty array. Keep
        // the exact Search catalogue usable without changing Home or export grants.
        func permits(_ types: [String]?) -> Bool {
            types?.contains(where: matches) != false || (forSearch && catalog.permitsSearch && types?.isEmpty == true)
        }
        guard permits(types) else { return false }
        if forSearch && catalog.permitsSearch && resources?.isEmpty == true { return true }
        return resources?.contains {
            $0.name == "catalog" && !$0.invalidTypes && permits($0.types)
        } ?? true
    }
}

/// A different add-on can reflect a configured path or query value in a public-looking
/// catalogue ID. Check every candidate against every installation, including disabled ones.
struct CatalogueExportScreen: Sendable {
    private let fragments: Set<String>
    init?(_ installed: [CoreDescriptor], local: Bool = false) {
        var values = Set<String>()
        func remember(_ raw: String) -> Bool {
            var decoded = raw
            for _ in 0..<3 where decoded.contains("%") {
                guard let next = decoded.removingPercentEncoding else { return false }
                decoded = next
            }
            guard !decoded.contains("%") else { return false }
            for part in decoded.components(separatedBy: CharacterSet(charactersIn: "/?#&=;:")) where !part.isEmpty {
                values.insert(part.precomposedStringWithCompatibilityMapping.lowercased())
                if values.count > 4096 { return false }
            }
            return true
        }
        for addon in installed {
            let raw = addon.transportUrl
            guard raw.utf8.count <= 8192, !raw.contains("\\"),
                  raw.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                  let url = URLComponents(string: raw),
                  url.scheme?.lowercased() == "https" || (local && url.scheme?.lowercased() == "http"),
                  url.host?.isEmpty == false, url.user == nil, url.password == nil, url.fragment == nil else { return nil }
            var parts = url.percentEncodedPath.split(separator: "/")
            if parts.last?.lowercased() == "manifest.json" { parts.removeLast() }
            if HomeCatalogueLayout.isBingeCat(raw) { parts.removeFirst() }
            guard parts.allSatisfy({ remember(String($0)) }) else { return nil }
            for item in url.percentEncodedQueryItems ?? [] {
                let value = item.value.flatMap { $0.isEmpty ? nil : $0 } ?? item.name
                guard remember(value), remember(value.replacingOccurrences(of: "+", with: " ")) else { return nil }
            }
        }
        fragments = values
    }

    func allows(_ value: String) -> Bool {
        let text = value.precomposedStringWithCompatibilityMapping.lowercased()
        return text.range(of: #"[%@]|(?:auth(?:orization)?|access|session|cookie|token|password|pwd|passcode|signature|secret|api[_-]?key|key|credentials?)\s*[:=]|bearer\s+"#,
                          options: .regularExpression) == nil && !fragments.contains(where: { text.contains($0) })
    }

    func allowsTitle(_ value: String) -> Bool {
        guard (1...60).contains(value.utf16.count), value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              value.rangeOfCharacter(from: .controlCharacters) == nil, allows(value) else { return false }
        return value.precomposedStringWithCompatibilityMapping.range(
            of: #"(?i)://|www\.|[/\\@?#=]|manifest\.json|[a-z0-9_-]{32,}"#,
            options: .regularExpression) == nil
    }

    func allowsCoordinate(_ value: String) -> Bool {
        guard value.range(of: #"\A[a-zA-Z0-9][a-zA-Z0-9._:-]{0,95}\z"#, options: .regularExpression) != nil,
              allows(value) else { return false }
        return value.range(
            of: #"(?i)(?:^|[._:-])(?:auth(?:orization)?|cookie|session|credentials?)(?:[._:-]|$)|token|secret|password|api[-_]?key|bearer|[a-z0-9]{24,}|[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}"#,
            options: .regularExpression) == nil
    }
}

/// Export the narrow Xperience collections array. No installation keys, raw imports,
/// add-on names or other profile fields are members of these Encodable types.
struct HomeCatalogueTransfer: Equatable {
    struct Source: Encodable, Hashable {
        let provider = "addon"
        let addonId: String
        let type: String
        let catalogId: String
        var genre: String?
    }
    struct Folder: Encodable, Equatable {
        let id: String
        let title: String
        let sources: [Source]
    }
    struct Collection: Encodable, Identifiable, Equatable {
        let id: String
        let title: String
        let pinToTop: Bool
        let viewMode = "ROWS"
        let folders: [Folder]
    }
    private(set) var collections: [Collection] = []
    private(set) var included = 0
    private(set) var omitted: Int
    var data: Data? {
        guard !collections.isEmpty, let bytes = try? JSONEncoder().encode(collections),
              bytes.count <= XperienceCollections.maximumBytes else { return nil }
        return bytes
    }

    init(layout: HomeCatalogueLayout, eligible: [String], installed: [CoreDescriptor]) {
        omitted = Set(eligible).union(layout.members.keys).count
        guard let screen = CatalogueExportScreen(installed) else { return }
        var candidates: [String: Source] = [:]
        var counts: [Source: Int] = [:]
        var seen = Set<String>(), repeated = Set<String>()
        let genres = HomeGenreCatalogues(installed: installed, only: Set(layout.genres.keys))
        for addon in installed {
            guard let manifestID = addon.manifest.id, screen.allowsCoordinate(manifestID) else { continue }
            // Personal installations still count towards ambiguity even when their
            // public-looking coordinates and labels contain no configuration text.
            let host = URLComponents(string: addon.transportUrl)?.host?.lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            for catalog in addon.manifest.catalogs {
                let key = CatalogLayoutKey.make(base: addon.transportUrl, type: catalog.type, id: catalog.id)
                let id = HomeCatalogueLayout.catalogue(key)
                let source = Source(addonId: manifestID, type: catalog.type, catalogId: catalog.id)
                counts[source, default: 0] += 1
                guard seen.insert(id).inserted else { repeated.insert(id); continue }
                guard let host, host != "bingecat.com", !host.hasSuffix(".bingecat.com"),
                      catalog.permitsHome, addon.manifest.offers(catalog),
                      screen.allowsCoordinate(catalog.type), screen.allowsCoordinate(catalog.id) else { continue }
                candidates[id] = source
            }
        }
        for group in layout.groups(eligible) where !group.children.isEmpty {
            guard let folder = layout.folders.first(where: { $0.id == group.id }), screen.allowsTitle(folder.title) else { continue }
            let id = "folder-" + XperienceCollections.digestBytes(Data(group.id.utf8))
            guard screen.allows(id) else { continue }
            let sources = group.children.compactMap { key -> Source? in
                guard !repeated.contains(key), let source = candidates[key], counts[source] == 1 else { return nil }
                guard let filter = layout.genres[key] else { return source }
                guard screen.allowsTitle(filter.value), genres.entries[key]?.url(for: filter) != nil else { return nil }
                var filtered = source
                filtered.genre = filter.value
                return filtered
            }
            guard !sources.isEmpty else { continue }
            let value = Folder(id: id, title: folder.title, sources: sources)
            collections.append(Collection(id: id, title: folder.title, pinToTop: layout.pins[group.id] == true, folders: [value]))
            included += sources.count
            omitted -= sources.count
        }
    }
}
