import Foundation

/// Native resource results projected into the existing CoreModels/EngineState read wire. This is
/// host presentation state only; no Stremio runtime is involved. Account/library state is deliberately
/// supplied by its separate owner, rather than invented by catalog or metadata requests.
enum VortxResourceProjection {
    private static func validate(_ snapshot: VortxResourceSnapshot, registry: [VortxResourceAddon]) throws {
        guard Set(registry.map(\.id)).count == registry.count,
              snapshot.groups.allSatisfy({ group in
                  registry.first(where: { $0.id == group.addonId })?.transportUrl == snapshot.sourceURLs[group.addonId]
              }) else { throw VortxNativeError.invalidResponse }
    }
    /// Scope repeats to one source and catalogue. Only a search collision needs
    /// the extra comparison. Changing artwork alone must not keep a pager alive.
    private struct CatalogTitles {
        private var ordinary = Set<[String]>()
        private var first = [[String]: VortxJSON]()
        private var versions = [[String]: Set<Data>]()

        mutating func insert(_ item: VortxJSON, type: String, id: String, searching: Bool) -> Bool {
            let key = [type, id]
            guard searching, type == "movie" || type == "series" else { return ordinary.insert(key).inserted }
            guard let original = first[key] else { first[key] = item; return true }
            if versions[key] == nil {
                guard let signature = Self.signature(original) else { return true }
                versions[key] = [signature]
            }
            guard let signature = Self.signature(item) else { return true }
            return versions[key, default: []].insert(signature).inserted
        }

        private static let identityFields: Set<String> = [
            "id", "type", "name", "year", "releaseYear", "releaseInfo", "releaseDate", "released", "release_date", "firstAirDate",
            "edition", "editionID", "editionId", "edition_id", "cut", "cutID", "cutId", "cut_id", "season", "seasonNumber", "seasons",
            "aliases", "alternateNames", "alternateTitles", "alternativeTitles", "originalTitle", "originalName", "original_title",
            "original_name", "aka", "transliterations", "region", "country", "countries", "originCountry", "origin_country",
            "defaultVideoId", "featuredVideoId", "runtime", "duration", "season_number",
            "editionName", "cutName", "version", "variant", "versionId", "versionID", "version_id"
        ]

        private static func signature(_ item: VortxJSON) -> Data? {
            guard case .object(let fields) = item else { return nil }
            var facts = fields.filter { identityFields.contains($0.key) }
            if case .object(let hints) = item["behaviorHints"] {
                facts["behaviorHints"] = .object(hints.filter { identityFields.contains($0.key) })
            }
            // Do not retain video locators, ratings or arbitrary links as edition evidence.
            if let videos = item["videos"]?.array {
                let keys = ["id", "season", "episode", "seasonNumber", "season_number", "episodeNumber", "episode_number"]
                facts["videos"] = .array(videos.map { row in .array(keys.map { row[$0] ?? .null }) })
            }
            if let links = item["links"]?.array {
                facts["links"] = .array(links.compactMap { row in
                    guard let category = row["category"]?.stringValue, category.lowercased() != "imdb" else { return nil }
                    return .array([.string(category), row["name"] ?? .null])
                })
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try? encoder.encode(facts)
        }
    }

    static func entry(_ group: VortxResourceGroup, request: VortxResourceRequest,
                      registry: [VortxResourceAddon], generation: String? = nil, excluding: Set<String> = []) throws -> VortxJSON {
        var seen = CatalogTitles()
        return try entry(group, request: request, registry: registry, generation: generation, excluding: excluding, seen: &seen)
    }

    private static func entry(_ group: VortxResourceGroup, request: VortxResourceRequest,
                              registry: [VortxResourceAddon], generation: String?, excluding: Set<String>,
                              seen: inout CatalogTitles) throws -> VortxJSON {
        guard let addon = registry.first(where: { $0.id == group.addonId }) else { throw VortxNativeError.invalidResponse }
        let payload: VortxJSON
        if group.status == .ready {
            let items = try group.items(for: request.resource)
            if request.resource == .catalog {
                // The provider counts raw entries. Visible growth is a separate question, so a
                // boundary overlap must never change the offset sent for the next page.
                let searching = request.extra.contains { $0.first == "search" }
                var hasIdentity = false
                let fresh = items.filter { item in
                    guard case .string(let type) = item["type"], !type.allSatisfy(\.isWhitespace),
                          case .string(let id) = item["id"], !id.allSatisfy(\.isWhitespace) else { return false }
                    hasIdentity = true
                    guard excluding.isEmpty || !excluding.contains(type.lowercased()) else { return false }
                    return seen.insert(item, type: type, id: id, searching: searching)
                }
                if !items.isEmpty && !hasIdentity {
                    payload = .object(["type": .string("Err"), "content": .object(["code": .string("invalid_response")])])
                } else {
                    payload = .object(["type": .string("Ready"), "content": .array(fresh),
                                       "sourceCount": .integer(Int64(items.count))])
                }
            } else if request.resource == .meta, items.isEmpty {
                payload = .object(["type": .string("Err"), "content": .object(["code": .string("empty_resource")])])
            } else {
                let value = request.resource == .meta || request.resource == .manifest ? items.first ?? .null : .array(items)
                payload = .object(["type": .string("Ready"), "content": value])
            }
        } else {
            let failure = group.error ?? .init(code: group.status.rawValue)
            var receipt: [String: VortxJSON] = ["code": .string(failure.code)]
            if let status = failure.status { receipt["status"] = .integer(Int64(status)) }
            payload = .object(["type": .string("Err"), "content": .object(receipt)])
        }
        var entry: [String: VortxJSON] = [
            "request": .object(["base": .string(addon.transportUrl), "path": try path(request)]), "content": payload
        ]
        // A local receipt binds delayed view callbacks to this settled page, even when the
        // same account selects the same catalogue again. It never enters a provider request.
        if request.resource == .catalog { entry["pageGeneration"] = .string(generation ?? UUID().uuidString) }
        return .object(entry)
    }

    static func path(_ request: VortxResourceRequest) throws -> VortxJSON {
        try JSONDecoder().decode(VortxJSON.self, from: JSONEncoder().encode(request))
    }

    /// Pages append within the exact addon/type/catalog identity; the caller supplies accepted,
    /// ordered page snapshots. Different account owners can never be combined into one board.
    static func board(pages: [VortxResourceSnapshot], registry: [VortxResourceAddon],
                      exclusions: [String: Set<String>] = [:]) throws -> VortxJSON {
        var rows: [[VortxJSON]] = []
        var keys: [[String]] = []
        var seenPages = Set<String>()
        var seenTitles = [[String]: CatalogTitles]()
        for page in pages {
            try validate(page, registry: registry)
            guard page.request.resource == .catalog, page.ownerID == pages.first?.ownerID else { throw VortxNativeError.invalidResponse }
            for group in page.groups {
                let filters = page.request.extra.filter { $0.first != "skip" }.flatMap { $0 }
                let key = [group.addonId, page.request.type, page.request.id] + filters
                // Exact page identity includes all extras (search/genre/skip), not just the title ID.
                let pageKey = String(decoding: try JSONEncoder().encode(key + [String(decoding: JSONEncoder().encode(page.request.extra), as: UTF8.self)]), as: UTF8.self)
                guard seenPages.insert(pageKey).inserted else { throw VortxNativeError.invalidResponse }
                let value = try entry(group, request: page.request, registry: registry, generation: page.requestID,
                    excluding: exclusions[group.addonId] ?? [], seen: &seenTitles[key, default: .init()])
                if let index = keys.firstIndex(of: key) { rows[index].append(value) }
                else { keys.append(key); rows.append([value]) }
            }
        }
        return .object(["selected": pages.isEmpty ? .null : .object([:]), "catalogs": .array(rows.map(VortxJSON.array))])
    }

    /// Scheduling hint only. Inspect provider envelopes without decoding their streams.
    /// The normal typed decoder and generation checks still decide what can be published.
    static func hasStreamRows(_ value: VortxJSON) -> Bool {
        func nonempty(_ group: VortxJSON) -> Bool {
            group["content"]?["type"] == .string("Ready")
                && group["content"]?["content"]?.array?.isEmpty == false
        }
        return value["streams"]?.array?.contains(where: nonempty) == true
            || value["metaStreams"]?.array?.contains(where: nonempty) == true
    }

    /// An empty answer or error can finish the ordinary stream request. An embedded
    /// row alone says nothing about whether the add-ons have answered.
    static func ordinaryStreamsComplete(_ value: VortxJSON) -> Bool {
        guard let groups = value["streams"]?.array, !groups.isEmpty else { return false }
        return groups.allSatisfy { group in
            let type = group["content"]?["type"]
            return type == .string("Ready") || type == .string("Err")
        }
    }

    /// Keep each provider's immutable entry in its installation slot. A late reply
    /// replaces one Loading row without reparsing earlier providers' streams.
    struct DetailRows {
        private let selected: VortxJSON
        var metaItems: [VortxJSON]
        var streams: [VortxJSON]
        var embedded: [VortxJSON?]

        init(request: VortxResourceRequest, stream: VortxResourceRequest?, addons: [VortxResourceAddon]) throws {
            let metaPath = try path(request), streamPath = try stream.map(path)
            func loading(_ path: VortxJSON) -> [VortxJSON] {
                addons.map { addon in
                    .object(["request": .object(["base": .string(addon.transportUrl), "path": path]),
                             "content": .object(["type": .string("Loading")])])
                }
            }
            selected = .object(["metaPath": metaPath, "streamPath": streamPath ?? .null])
            metaItems = loading(metaPath)
            streams = streamPath.map(loading) ?? []
            embedded = .init(repeating: nil, count: addons.count)
        }

        var value: VortxJSON {
            .object(["selected": selected, "metaItems": .array(metaItems), "streams": .array(streams),
                     "metaStreams": .array(embedded.compactMap { $0 })])
        }
    }

    static func embeddedStreamEntry(_ group: VortxResourceGroup, request: VortxResourceRequest,
                                    expectedStream: VortxResourceRequest?, registry: [VortxResourceAddon]) throws -> VortxJSON? {
        guard group.status == .ready, let value = try group.items(for: .meta).first else { return nil }
        let target = expectedStream ?? VortxResourceRequest(resource: .stream, type: request.type, id: request.id)
        let video = value["videos"]?.array?.first { $0["id"] == .string(target.id) }
        guard let items = video?["streams"]?.array ?? (target.id == request.id ? value["streams"]?.array : nil) else { return nil }
        let source = VortxResourceGroup(addonId: group.addonId, status: .ready, content: .object(["streams": .array(items)]), error: nil)
        return try entry(source, request: target, registry: registry)
    }

    static func metaDetails(meta: VortxResourceSnapshot, streams: VortxResourceSnapshot?,
                            expectedStream: VortxResourceRequest?, registry: [VortxResourceAddon]) throws -> VortxJSON {
        guard meta.request.resource == .meta else { throw VortxNativeError.invalidResponse }
        try validate(meta, registry: registry)
        if let streams {
            try validate(streams, registry: registry)
            guard streams.ownerID == meta.ownerID, streams.request == expectedStream,
                  streams.request.resource == .stream, streams.request.type == meta.request.type
            else { throw VortxNativeError.invalidResponse }
        }
        let embedded = try meta.groups.compactMap {
            try embeddedStreamEntry($0, request: meta.request, expectedStream: expectedStream, registry: registry)
        }
        return .object([
            "selected": .object(["metaPath": try path(meta.request), "streamPath": try expectedStream.map(path) ?? .null]),
            "metaItems": .array(try meta.groups.map { try entry($0, request: meta.request, registry: registry) }),
            "streams": .array(try streams.map { snapshot in try snapshot.groups.map { try entry($0, request: snapshot.request, registry: registry) } } ?? []),
            "metaStreams": .array(embedded),
        ])
    }

    static func subtitles(_ snapshot: VortxResourceSnapshot, registry: [VortxResourceAddon]) throws -> VortxJSON {
        guard snapshot.request.resource == .subtitles else { throw VortxNativeError.invalidResponse }
        try validate(snapshot, registry: registry)
        return .array(try snapshot.groups.map { try entry($0, request: snapshot.request, registry: registry) })
    }
}

/// One admitted detail request may retain its preceding metadata while that same resource loads.
/// Only presentation metadata is carried; streams and embedded stream groups stay with the new load.
enum VortxMetaLoadingProjection {
    static func retainingReadyMetadata(previous: VortxJSON?, incoming: VortxJSON,
                                       ownerIsCurrent: Bool) -> VortxJSON {
        guard ownerIsCurrent, let previous,
              previous["nativeError"] == nil, incoming["nativeError"] == nil,
              let metaPath = incoming["selected"]?["metaPath"],
              metaPath["resource"] == .string("meta"),
              case .string(let id) = metaPath["id"], !id.isEmpty,
              case .string(let type) = metaPath["type"], !type.isEmpty,
              previous["selected"]?["metaPath"] == metaPath,
              let priorRows = previous["metaItems"]?.array,
              let incomingRows = incoming["metaItems"]?.array,
              case .object(var fields) = incoming else { return incoming }
        fields["metaItems"] = .array(incomingRows.map { row in
            guard row["content"]?["type"] == .string("Loading"),
                  let request = row["request"], request["path"] == metaPath,
                  case .string(let base) = request["base"], !base.isEmpty,
                  case .object(var fields) = row else { return row }
            // Duplicate provider receipts are ambiguous; never choose one by incidental order.
            let matching = priorRows.filter { $0["request"] == request }
            guard matching.count == 1 else { return row }
            let prior = matching[0], retained: VortxJSON?
            switch prior["content"]?["type"] {
            case .string("Ready"): retained = prior["content"]
            case .string("Loading"): retained = prior["retainedWhileLoading"]
            default: retained = nil
            }
            guard retained?["type"] == .string("Ready"),
                  retained?["content"]?["id"] == .string(id),
                  retained?["content"]?["type"] == .string(type) else { return row }
            // Actual content remains Loading for every freshness/terminal consumer. Only the
            // display accessor reads this raw envelope; fresh Ready/Err rows replace it normally.
            fields["retainedWhileLoading"] = retained
            return .object(fields)
        })
        return .object(fields)
    }
}
