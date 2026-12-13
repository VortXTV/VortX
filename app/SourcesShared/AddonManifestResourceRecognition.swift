import Foundation

// MARK: - What an installed add-on declares, including resources VortX never calls

// Kept apart from Addon.swift on purpose: two standalone runners compile Addon.swift without the manifest
// models, and these extensions need both `AddonManifest` (StremioAccount.swift) and `CoreManifest`
// (CoreModels.swift). The recogniser itself is AddonManifestResources.swift, tested from
// test-fixtures/addon-manifest-resources.json.

extension AddonManifest {
    /// Every resource this manifest declares, `player` and `library` included. Recognition only: the
    /// existing `providesStreams` style checks still decide what VortX calls, and they never call these.
    var resourceSummary: AddonManifestResourceSummary {
        AddonManifestResources.summary(declared: resources.compactMap(\.declared))
    }
}

extension AddonResource {
    var declared: AddonDeclaredResource? {
        name.isEmpty ? nil : AddonDeclaredResource(name: name, types: types ?? [], idPrefixes: idPrefixes ?? [])
    }
}

extension CoreManifest {
    /// Every resource this manifest declares, `player` and `library` included. Recognition only.
    var resourceSummary: AddonManifestResourceSummary {
        AddonManifestResources.summary(declared: (resources ?? []).compactMap(\.declared))
    }
}

extension CoreManifestResource {
    var declared: AddonDeclaredResource? {
        name.isEmpty ? nil : AddonDeclaredResource(name: name, types: types ?? [], idPrefixes: idPrefixes ?? [])
    }
}
