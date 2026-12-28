import Foundation

/// Read only explicitly reported fields. A stream URL, a playlist's creation time and
/// the number of players on this device say nothing about the provider's account.
struct LiveSourceReport: Equatable {
    enum Status: String { case active, inactive, disabled, banned, expired, trial }
    let transports: [String]
    let maximum: Int?
    let active: Int?
    let reserved: Int?
    let status: Status?
    let expiry: Date?

    var isEmpty: Bool {
        transports.isEmpty && maximum == nil && active == nil && reserved == nil && status == nil && expiry == nil
    }

    init(_ descriptor: [String: Any]) {
        let manifest = descriptor["manifest"] as? [String: Any]
        let containers = [descriptor, manifest, manifest?["behaviorHints"] as? [String: Any]].compactMap { $0 }
        let scopes = containers + containers.flatMap { parent in
            ["user_info", "userInfo"].compactMap { parent[$0] as? [String: Any] }
        }
        func read<Value: Equatable>(_ keys: [String], _ convert: (Any) -> Value?) -> Value? {
            var found: Value?
            for scope in scopes {
                for key in keys {
                    guard let raw = scope[key] else { continue }
                    guard let value = convert(raw), found == nil || found == value else { return nil }
                    found = value
                }
            }
            return found
        }
        func number(_ input: Any) -> Int? {
            let text: String
            if let value = input as? String { text = value }
            else if let value = input as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() {
                text = value.stringValue
            } else { return nil }
            guard text.utf8.count <= 10, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(text)
        }
        func count(_ input: Any) -> Int? {
            guard let value = number(input), value <= UInt16.max else { return nil }
            return value
        }
        maximum = read(["max_connections", "maxConnections", "connectionLimit"], count)
        reserved = read(["reserved_connections", "reservedConnections"], count)
        active = read(["active_cons", "activeCons", "active_connections", "activeConnections"], count)
        status = read(["status", "accountStatus"]) { ($0 as? String).flatMap { Status(rawValue: $0.lowercased()) } }
        expiry = read(["exp_date", "expiresAt", "expires_at"]) { input in
            if let seconds = number(input), seconds > 0 { return Date(timeIntervalSince1970: Double(seconds)) }
            guard let stamp = input as? String, LiveGuidePolicy.exactProgrammeTime(stamp) else { return nil }
            return ISO8601DateFormatter().date(from: stamp)
        }
        transports = read(["allowed_output_formats", "allowedOutputFormats", "supportedTransports"]) { raw -> [String]? in
            guard let values = raw as? [String], values.count <= 16 else { return nil }
            let known = ["m3u8": "HLS", "hls": "HLS", "ts": "MPEG-TS", "mpeg-ts": "MPEG-TS", "mpegts": "MPEG-TS",
                         "rtmp": "RTMP", "dash": "DASH", "mpd": "DASH"]
            return Set(values.compactMap { known[$0.lowercased()] }).sorted()
        } ?? []
    }
}

@MainActor
struct LiveOnDemandIndex {
    struct Entry: Identifiable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
        let id: String
        let source: String
        let origin: String
        let type: String
        let titleID: String
        let title: String
        let year: String?
        var association: String?
        var canOpen: Bool
        var description: String { "On-demand listing" }
        var debugDescription: String { description }
    }
    struct Group: Identifiable {
        let id: String
        var entries: [Entry]
    }
    private(set) var entries: [Entry] = []
    private(set) var sources: [String: String] = [:]
    private(set) var pages: [CoreBoardRow] = []

    init(rows: [CoreBoardRow], installed: [CoreDescriptor], hidden: Set<String>, disabled: Set<String>,
         membership: LiveStationMembership, layouts: [String: LiveChannelLayout], country: String) {
        guard membership.hasPolicy else { return }
        let identities = Dictionary(grouping: installed.indices, by: { installed[$0].transportUrl })
        var seen: [String: Entry] = [:]
        var refused = Set<String>()
        var order: [String] = []
        // A provider can repeat one hidden channel under a different catalogue type.
        // Carry its aliases across that installation only, before considering movie rows.
        var hiddenAliases = Set<String>()
        for row in rows where LiveTypes.contains(row.type) {
            let base = LiveGuideChannel.base(of: row)
            let layout = layouts[LiveGuideChannel.digest(base)]
            let withheld = hidden.contains(row.id) || layout?.hidesGroup("rail." + LiveGuideChannel.digest(row.id)) == true
            guard withheld || layout?.filtersVisibility == true else { continue }
            for meta in row.items {
                let key = LiveGuideChannel(id: meta.id, type: meta.type, name: "", logo: nil, addonBase: base).key
                guard withheld || layout?.hidesChannel(key) == true else { continue }
                for id in [meta.id] + meta.stationAliases { hiddenAliases.insert(LiveGuideChannel.lockKey(base: base, id: id)) }
            }
        }
        for row in rows {
            let mixed = LiveTypes.contains(row.type)
            guard (mixed ? !membership.restricted : Self.kind(row.type)), !hidden.contains(row.id) else { continue }
            let base = LiveGuideChannel.base(of: row)
            guard !base.isEmpty, let indices = identities[base], indices.count == 1, let index = indices.first,
                  !disabled.contains(ProfileAddonPreferencesPolicy.identity(base)) else { continue }
            let source = installed[index]
            let manifest = source.manifest
            let declarations = manifest.catalogs.filter { catalog in
                catalog.type == row.type && row.id.utf8.elementsEqual("\(source.transportUrl)|\(catalog.type)|\(catalog.id)".utf8)
            }
            guard declarations.count == 1, let declaration = declarations.first, declaration.permitsHome,
                  source.onDemandAllowance?.permitsOnDemand(in: country) != false,
                  declaration.onDemandAllowance.permitsOnDemand(in: country),
                  manifest.resources?.contains(where: {
                      $0.name == "catalog" && $0.mayApply(to: row.type, id: declaration.id) &&
                          !$0.onDemandAllowance.permitsOnDemand(in: country)
                  }) != true else { continue }
            let provider = LiveGuideChannel.digest(base)
            let layout = layouts[provider]
            guard !membership.unavailable(provider),
                  layout?.hidesGroup("rail." + LiveGuideChannel.digest(row.id)) != true else { continue }
            let origin = Self.label(source, index: index)
            if !mixed { pages.append(row) }
            for meta in row.items {
                guard Self.kind(meta.type), mixed || row.type == meta.type,
                      manifest.types?.contains(meta.type) != false,
                      LiveMultiviewDirect.supportsID(meta.id) else { continue }
                let key = LiveGuideChannel(id: meta.id, type: meta.type, name: "", logo: nil, addonBase: base).key
                let resources = Self.supports(meta, source: source, country: country)
                let route = meta.type + "|" + meta.id
                let ids = [meta.id] + meta.stationAliases
                guard !resources.denied, layout?.hidesChannel(key) != true,
                      !ids.contains(where: { membership.withholds($0, provider: provider) }),
                      hiddenAliases.isEmpty || !ids.contains(where: { hiddenAliases.contains(LiveGuideChannel.lockKey(base: base, id: $0)) }),
                      LiveViewerLease.permitsOnDemand(meta, country: country),
                      let title = Self.publicLabel(meta.name) else {
                    refused.insert(key)
                    continue
                }
                let release = Self.release(meta)
                let normalized = title.lowercased().precomposedStringWithCanonicalMapping
                let evidence = route + "\0" + normalized + "\0" + (release.year ?? "")
                let global = Self.globalID(meta.id)
                let entry = Entry(id: key, source: provider, origin: origin, type: meta.type, titleID: meta.id,
                                  title: title, year: release.year,
                                  association: global && release.valid ? LiveGuideChannel.digest(evidence) : nil,
                                  canOpen: !ids.contains { membership.withholds($0) } && resources.declared &&
                                      (global || !installed.contains { other in
                                          other.transportUrl != base && Self.supports(meta, source: other, country: country).declared
                                      }))
                if let previous = seen[key] {
                    if previous != entry { refused.insert(key) }
                } else {
                    seen[key] = entry
                    order.append(key)
                }
            }
        }
        for key in order where !refused.contains(key) {
            guard let entry = seen[key] else { continue }
            entries.append(entry)
            sources[entry.source] = entry.origin
        }
        let matches = Dictionary(grouping: entries.indices.filter { entries[$0].association != nil },
                                 by: { entries[$0].association! })
        for (key, positions) in matches {
            let members = positions.map { entries[$0].source }.sorted()
            let association = positions.count > 1 ? LiveGuideChannel.digest(key + members.joined()) : nil
            for position in positions { entries[position].association = association }
        }
    }

    static func publicLabel(_ raw: String) -> String? {
        guard let name = LiveChannelLayout.label(raw), name.isPublicProviderCaption,
              name.passesDisplayCheck({ LiveChannelLayout.label($0) != nil }) else { return nil }
        return name
    }

    static func label(_ source: CoreDescriptor, index: Int) -> String {
        guard let name = publicLabel(source.manifest.name) else { return String(localized: "Source \(index + 1)") }
        return "\(index + 1) · \(name)"
    }

    static func kind(_ type: String) -> Bool { type == "movie" || type == "series" }

    // Player history is keyed by a title ID. A series can also trigger a
    // title-wide episode refresh, so it is kept outside this route.
    func permitsHistory(_ entry: Entry) -> Bool {
        entry.type == "movie" && Self.globalID(entry.titleID) && entry.canOpen &&
            entries.filter { $0.titleID == entry.titleID } == [entry]
    }

    private static func globalID(_ id: String) -> Bool {
        guard id.hasPrefix("tt") || id.hasPrefix("tmdb:") else { return false }
        let digits = id.dropFirst(id.hasPrefix("tt") ? 2 : 5)
        guard !id.hasPrefix("tmdb:") || digits.first != "0" else { return false }
        return (id.hasPrefix("tt") ? 7...10 : 1...10).contains(digits.utf8.count) &&
            digits.utf8.allSatisfy { (48...57).contains($0) } && digits.contains { $0 != "0" }
    }

    static func release(_ item: CoreMeta) -> (year: String?, valid: Bool) {
        let unknown: (String?, Bool) = (nil, false)
        let hints = item.behaviorHints
        var years = ([item.previewYear, item.previewReleaseYear].compactMap { $0 } + (hints?.years ?? [])).map(\.value)
        if let value = item.releaseInfo {
            guard value.range(of: #"^[0-9]{4}(?:[-–][0-9]{0,4})?$"#, options: .regularExpression) != nil,
                  [4, 5, 9].contains(value.count) else { return unknown }
            years.append(String(value.prefix(4)))
        }
        let dates = [item.releaseDate, item.released, item.previewFirstAirDate, item.previewReleaseDate]
            .compactMap { $0 } + (hints?.releaseStamps ?? [])
        for date in dates {
            guard let value = date.value, value.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}"#, options: .regularExpression) != nil,
                  ISO8601DateFormatter().date(from: String(value.prefix(10)) + "T00:00:00Z") != nil,
                  value.count == 10 || LiveGuidePolicy.exactProgrammeTime(value) else { return unknown }
            years.append(String(value.prefix(4)))
        }
        guard years.allSatisfy({ value in value.flatMap(Int.init).map { (1800...9999).contains($0) } == true }),
              Set(years).count <= 1 else { return unknown }
        return (years.first ?? nil, true)
    }

    // A denied peer still declares a private ID. Its refusal cannot make the
    // identifier unique or authorize a fallback to a different installation.
    private static func supports(_ item: CoreMeta, source: CoreDescriptor, country: String) -> (declared: Bool, denied: Bool) {
        guard source.manifest.types?.contains(item.type) != false else { return (false, false) }
        var meta = false, stream = false, denied = false
        for resource in source.manifest.resources ?? [] {
            guard resource.name == "meta" || resource.name == "stream",
                  resource.mayApply(to: item.type, id: item.id, defaultPrefixes: source.manifest.idPrefixes) else { continue }
            if !resource.onDemandAllowance.permitsOnDemand(in: country) { denied = true }
            guard !resource.invalidTypes, !resource.invalidPrefixes else { continue }
            if resource.name == "meta" { meta = true } else { stream = true }
        }
        return (meta && stream, denied)
    }

    func groups(separate: Set<String>) -> [Group] {
        var result: [Group] = []
        var positions: [String: Int] = [:]
        for entry in entries {
            let key = entry.association.flatMap { separate.contains($0) ? nil : $0 } ?? entry.id
            if let index = positions[key] { result[index].entries.append(entry) }
            else {
                positions[key] = result.count
                result.append(.init(id: key, entries: [entry]))
            }
        }
        return result
    }
}
