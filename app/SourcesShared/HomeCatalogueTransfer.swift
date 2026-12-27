import Foundation

/// A selected source is an opaque row identity, never a stored URL. Resolve its exact
/// installation again immediately before a request and after the answer arrives.
struct BingeCatCatalogue: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let instance: Int
    let browseable: Bool
    let searchable: Bool

    static func choices(installed: [CoreDescriptor], disabled: Set<String>, hidden: Set<String>,
                        layout: HomeCatalogueLayout) -> [Self] {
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
                let name = catalog.name ?? catalog.id
                let title = screen?.allowsTitle(name) == true ? name : String(localized: "Catalogue \(number + 1)")
                let type = screen?.allowsCoordinate(catalog.type) == true ? " · " + catalog.type : ""
                choices.append(Self(id: id, title: title + type, instance: index + 1,
                                    browseable: catalog.permitsHome, searchable: catalog.permitsSearch))
            }
        }
        return choices.filter { !repeated.contains($0.id) }
    }

    func url(installed: [CoreDescriptor], disabled: Set<String>, hidden: Set<String>,
             layout: HomeCatalogueLayout, query: String?, skip: Int?) -> URL? {
        let query = query?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.choices(installed: installed, disabled: disabled, hidden: hidden, layout: layout).contains(self),
              installed.indices.contains(instance - 1) else { return nil }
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

private extension CoreManifest {
    func offers(_ catalog: CoreManifestCatalog) -> Bool {
        guard types?.contains(catalog.type) != false else { return false }
        return resources?.contains { $0.name == "catalog" && !$0.invalidTypes && ($0.types?.contains(catalog.type) ?? true) } ?? true
    }
}

/// A different add-on can reflect a configured path or query value in a public-looking
/// catalogue ID. Check every candidate against every installation, including disabled ones.
private struct CatalogueExportScreen {
    private let fragments: Set<String>
    init?(_ installed: [CoreDescriptor]) {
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
                  let url = URLComponents(string: raw), url.scheme?.lowercased() == "https",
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
            of: #"(?i)token|secret|password|api[-_]?key|bearer|[a-z0-9]{24,}|[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}"#,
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
        for addon in installed {
            guard let manifestID = addon.manifest.id, screen.allowsCoordinate(manifestID) else { continue }
            for catalog in addon.manifest.catalogs {
                let key = CatalogLayoutKey.make(base: addon.transportUrl, type: catalog.type, id: catalog.id)
                let id = HomeCatalogueLayout.catalogue(key)
                guard seen.insert(id).inserted else { repeated.insert(id); continue }
                let source = Source(addonId: manifestID, type: catalog.type, catalogId: catalog.id)
                counts[source, default: 0] += 1
                guard catalog.permitsHome, addon.manifest.offers(catalog),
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
                return source
            }
            guard !sources.isEmpty else { continue }
            let value = Folder(id: id, title: folder.title, sources: sources)
            collections.append(Collection(id: id, title: folder.title, pinToTop: layout.pins[group.id] == true, folders: [value]))
            included += sources.count
            omitted -= sources.count
        }
    }
}
