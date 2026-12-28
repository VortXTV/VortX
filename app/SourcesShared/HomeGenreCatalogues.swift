import Foundation

/// Home can filter only a row which can also be requested with no extras. Catalogues
/// requiring a genre remain available through the separate saved Xperience browser.
struct HomeGenreCatalogues {
    struct Entry: Sendable {
        let title: String
        let options: [String]?
        fileprivate let catalog: CoreManifestCatalog
        fileprivate let candidate: XperienceAddonBinding.Candidate
        fileprivate let screen: CatalogueExportScreen
        fileprivate let installation: String

        var stationProvider: String { candidate.stationProvider }
        var isLive: Bool { LiveTypes.contains(catalog.type) }
        func isEnabled(disabled: Set<String>) -> Bool { !disabled.contains(installation) }
        func accepts(_ item: CoreMeta) -> Bool { item.type.utf8.elementsEqual(catalog.type.utf8) }

        func selection(_ value: String) -> HomeCatalogueLayout.Genre? {
            let filter = HomeCatalogueLayout.Genre(value: value, source: HomeCatalogueLayout.catalogue(candidate.manifestID))
            return url(for: filter) == nil ? nil : filter
        }

        func url(for filter: HomeCatalogueLayout.Genre, skip: Int? = nil) -> URL? {
            guard filter.source == HomeCatalogueLayout.catalogue(candidate.manifestID),
                  HomeCatalogueLayout.Genre.isPlain(filter.value), screen.allows(filter.value),
                  options?.contains(where: { $0.utf8.elementsEqual(filter.value.utf8) }) ?? true,
                  catalog.accepts(query: nil, skip: skip) else { return nil }
            let source = XperienceCollections.Source(raw: .object([:]), provider: "addon",
                addonID: candidate.manifestID, type: catalog.type, catalogID: catalog.id, genre: filter.value)
            guard let url = try? XperienceAddonBinding.catalogURL(source: source, candidate: candidate, skip: skip),
                  url.absoluteString.utf8.count <= AddonURLGuard.ResponseContext.xperienceCatalog.maximumURLBytes
            else { return nil }
            return url
        }
    }

    private(set) var entries: [String: Entry] = [:]

    /// Visibility and capability are temporary. Only a removed installation or
    /// catalogue belongs in the bulk cleanup action.
    static func missing(_ filters: [String: HomeCatalogueLayout.Genre], installed: [CoreDescriptor]) -> Set<String> {
        var missing = Set(filters.keys)
        for addon in installed where !missing.isEmpty {
            guard let manifest = addon.manifest.id else { continue }
            let source = HomeCatalogueLayout.catalogue(manifest)
            for catalog in addon.manifest.catalogs {
                let key = CatalogLayoutKey.make(base: addon.transportUrl, type: catalog.type, id: catalog.id)
                let row = HomeCatalogueLayout.catalogue(key)
                if filters[row]?.source == source { missing.remove(row) }
            }
        }
        return missing
    }

    init(installed: [CoreDescriptor], disabled: Set<String> = [], only: Set<String>? = nil) {
        guard only?.isEmpty != true, let screen = CatalogueExportScreen(installed, local: true) else { return }
        var seen = Set<String>()
        for addon in installed {
            let transport = addon.transportUrl
            let installation = ProfileAddonPreferencesPolicy.identity(transport)
            let enabled = !disabled.contains(installation)
            for (number, catalog) in addon.manifest.catalogs.enumerated() {
                let key = CatalogLayoutKey.make(base: transport, type: catalog.type, id: catalog.id)
                let id = HomeCatalogueLayout.catalogue(key)
                guard only?.contains(id) != false else { continue }
                guard seen.insert(id).inserted else { entries[id] = nil; continue }
                guard enabled, catalog.permitsGenre, addon.manifest.resources != nil,
                      addon.manifest.offers(catalog), let manifestID = addon.manifest.id,
                      let candidate = try? XperienceAddonBinding.Candidate(manifestID: manifestID, transport: transport,
                        catalogs: [.init(type: catalog.type, id: catalog.id, acceptsGenre: true,
                                         requiresGenre: false, supportsSkip: catalog.permitsSkip)]) else { continue }
                var values = Set<Data>()
                let options = catalog.genreOptions?.filter {
                    HomeCatalogueLayout.Genre.isPlain($0) && screen.allows($0) && values.insert(Data($0.utf8)).inserted
                }
                guard options?.isEmpty != true else { continue }
                let name = catalog.name ?? catalog.id
                let title = screen.allowsTitle(name) ? name : String(localized: "Catalogue \(number + 1)")
                entries[id] = Entry(title: title, options: options, catalog: catalog, candidate: candidate,
                                    screen: screen, installation: installation)
            }
        }
    }
}
