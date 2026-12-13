import Foundation

// MARK: - Add-on manifest resources (recognised, not all acted on)

/// A resource name from the add-on protocol. `player` and `library` belong to tracking add-ons: VortX
/// recognises them so it can describe what an add-on offers, but it never calls them. Only `actedOn`
/// resources are ever fetched. Android mirrors this in AddonManifestResources (AddonManifestFetcher.kt), and
/// both run `test-fixtures/addon-manifest-resources.json`.
enum AddonResourceKind: String, CaseIterable, Sendable {
    case catalog
    case meta
    case stream
    case subtitles
    case addonCatalog = "addon_catalog"
    case player
    case library
}

/// One `resources` entry as the manifest declared it. `kind` is nil for a name VortX does not know; the
/// name is kept exactly as sent (names match exactly, as the protocol spells them).
struct AddonDeclaredResource: Equatable, Sendable {
    let name: String
    let kind: AddonResourceKind?
    let types: [String]
    let idPrefixes: [String]

    init(name: String, kind: AddonResourceKind?, types: [String], idPrefixes: [String]) {
        self.name = name
        self.kind = kind
        self.types = types
        self.idPrefixes = idPrefixes
    }

    init(name: String, types: [String] = [], idPrefixes: [String] = []) {
        self.init(name: name, kind: AddonResourceKind(rawValue: name), types: types, idPrefixes: idPrefixes)
    }
}

/// A tolerant decoder for one `resources` entry: a bare string, or an object with `name` and optional
/// `types` and `idPrefixes`. Anything else (a number, an object without a name) decodes to nil rather than
/// failing the whole manifest.
struct AddonResourceEntry: Decodable, Sendable {
    let resource: AddonDeclaredResource?

    private enum CodingKeys: String, CodingKey { case name, types, idPrefixes }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let name = try? single.decode(String.self) {
            resource = name.isEmpty ? nil : AddonDeclaredResource(name: name)
            return
        }
        guard let object = try? decoder.container(keyedBy: CodingKeys.self),
              let name = try? object.decode(String.self, forKey: .name), !name.isEmpty else {
            resource = nil
            return
        }
        resource = AddonDeclaredResource(
            name: name,
            types: AddonManifestResources.strings(try? object.decode([LenientString].self, forKey: .types)),
            idPrefixes: AddonManifestResources.strings(try? object.decode([LenientString].self, forKey: .idPrefixes))
        )
    }
}

/// A string array element that tolerates non-strings by dropping them.
struct LenientString: Decodable, Sendable {
    let value: String?

    init(from decoder: Decoder) throws {
        value = try? decoder.singleValueContainer().decode(String.self)
    }
}

/// What a manifest declares, in declaration order.
struct AddonManifestResourceSummary: Equatable, Sendable {
    let resources: [AddonDeclaredResource]

    /// A tracking add-on that wants to hear about playback. Recognised only: VortX never calls it.
    var declaresPlayer: Bool { resources.contains { $0.kind == .player } }
    /// A tracking add-on that wants the viewer's library. Recognised only: VortX never calls it.
    var declaresLibrary: Bool { resources.contains { $0.kind == .library } }
    /// Names VortX does not know, kept so a future version can explain them.
    var unknownNames: [String] { resources.filter { $0.kind == nil }.map(\.name) }
    /// The declared resources VortX actually fetches, in declaration order.
    var actedOnNames: [String] {
        resources.compactMap { resource in
            resource.kind.flatMap { AddonManifestResources.actedOn.contains($0) ? $0.rawValue : nil }
        }
    }
}

enum AddonManifestResources {
    /// The only resources VortX calls. `addon_catalog`, `player` and `library` are recognised, never fetched.
    static let actedOn: [AddonResourceKind] = [.catalog, .meta, .stream, .subtitles]

    static func summary(declared: [AddonDeclaredResource]) -> AddonManifestResourceSummary {
        AddonManifestResourceSummary(resources: declared)
    }

    /// Reads `resources` from a manifest's JSON bytes. An unreadable manifest declares nothing.
    static func summary(manifestJSON data: Data) -> AddonManifestResourceSummary {
        guard let probe = try? JSONDecoder().decode(ManifestResourcesProbe.self, from: data) else {
            return AddonManifestResourceSummary(resources: [])
        }
        return AddonManifestResourceSummary(resources: probe.resources)
    }

    static func strings(_ values: [LenientString]?) -> [String] {
        (values ?? []).compactMap(\.value)
    }
}

/// Decodes only `resources`, one tolerant entry at a time, so one odd entry never hides the rest.
private struct ManifestResourcesProbe: Decodable {
    let resources: [AddonDeclaredResource]

    private enum CodingKeys: String, CodingKey { case resources }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard var list = try? container.nestedUnkeyedContainer(forKey: .resources) else {
            resources = []
            return
        }
        var out: [AddonDeclaredResource] = []
        while !list.isAtEnd {
            if let entry = try? list.decode(AddonResourceEntry.self), let resource = entry.resource {
                out.append(resource)
            } else {
                // Step past an entry that could not decode at all so the loop always advances.
                _ = try? list.decode(AnyDecodable.self)
            }
        }
        resources = out
    }
}

/// Consumes one JSON value of any shape.
private struct AnyDecodable: Decodable {
    init(from decoder: Decoder) throws {}
}
