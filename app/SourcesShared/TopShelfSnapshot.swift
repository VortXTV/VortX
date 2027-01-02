import Foundation

/// The Apple TV **Top Shelf** hand-off: the tiny, self-contained contract shared by the app (writer)
/// and the `VortXTopShelf` app extension (reader).
///
/// The Top Shelf extension is a SEPARATE process with its own container, and the system runs it when
/// VortX is focused on the tvOS Home screen, often while the app itself is not running at all. It
/// therefore cannot reach the engine, the account, or `UserDefaults.standard`: nothing of ours is
/// booted in that process, and booting stremio-core inside an extension (with its far smaller memory
/// ceiling and a "return content promptly or the system falls back to the static image" deadline)
/// is not viable. So the app publishes a plain JSON snapshot into the shared App Group container and
/// the extension does nothing but read and render it.
///
/// Deliberately Foundation-ONLY and free of every VortX type (no `CoreCWItem`, no `ProfileStore`,
/// no `Theme`). It is the ONE file the extension target compiles out of `SourcesShared`, mirroring
/// how `DiagnosticsLog` / `VXProbe` / `ServerDiagnostics` are pulled into the web-host target as
/// single self-contained files. Keeping the engine models out of here is what keeps the extension's
/// compile surface at one file instead of dragging in `CoreModels` and its transitive world.
///
/// The app-side mapping from the engine's Continue Watching (`CoreCWItem`) into these value types
/// lives in `SourcesTV/TopShelfSnapshotWriter.swift`, which the extension does NOT compile.
enum TopShelfSnapshot {

    /// App Group the project provisions for the tvOS app and its Top Shelf extension (`project.yml`).
    ///
    /// VortX Lite deliberately does NOT declare the group (it ships no Top Shelf extension in v1), so
    /// on Lite `containerURL` is nil, every write is a silent no-op, and nothing else changes. That is
    /// also exactly what happens in an UNSIGNED / CODE_SIGNING_ALLOWED=NO build, where the entitlement
    /// is not provisioned: the whole feature degrades to "no snapshot, static Top Shelf image", never
    /// to a crash. Every entry point here is nil-tolerant for that reason.
    static let canonicalAppGroupID = "group.com.stremiox.tv"

    /// The App Group this signed copy actually shares with its Top Shelf extension.
    ///
    /// A sideload signer re-signs under its own team, which cannot hold `canonicalAppGroupID`, so it grants
    /// the app and the extension a group of its own instead (a FlareStore log shows `group.<hex>.1`). Asking
    /// only for the canonical ID then found no container in either process, so the shelf stayed the static
    /// image under re-signing. Both processes intersect known grants from the app and extension, then
    /// each verifies access to the same container. Profile hints alone do not establish access.
    ///
    /// A signer's group can be shared by every app that service signs for the viewer, so it is used only by
    /// a bundle that ships or is the Top Shelf extension; Lite never writes there. What it carries is the
    /// Continue Watching row the Home screen already shows. Nil means the feature is off, never an error.
    private static let appGroupResolution = resolveAppGroup(bundle: .main)
    static let appGroupID: String? = appGroupResolution.id

    /// Closed, identifier-free diagnostic reason. Never expose App Group ids, paths, teams, or entitlement bytes.
    static var appGroupResolutionSource: String { appGroupResolution.source.rawValue }
    static var appGroupResolutionDecision: String { appGroupResolution.decision.rawValue }
    /// How many usable groups the signed copy offered, capped at nine: a count, never a name.
    static var appGroupCandidateCount: Int { appGroupResolution.candidateCount }
    static let maxReportedAppGroupCandidates = 9

    /// `dedicated` is a signer's copy of VortX's own group; `signer` is a signer group other apps can share.
    enum AppGroupSource: String, Sendable { case canonical, dedicated, signer, none }

    /// Which kind of group this copy uses; the identifier itself is not logged. Trakt and SIMKL rows go only
    /// to a group no other app shares (`TopShelfSnapshotWriter.publishCurrent`).
    ///
    /// Classified once: the signed bundle cannot change inside a process, and a signer group would otherwise
    /// reread and reparse the provisioning profile on every publication.
    static let appGroupSource: AppGroupSource = {
        guard let appGroupID else { return .none }
        if appGroupID == canonicalAppGroupID { return .canonical }
        return isDedicatedSignerGroup(appGroupID, bundle: .main) ? .dedicated : .signer
    }()

    static func isDedicatedSignerGroup(_ id: String, bundle: Bundle) -> Bool {
        let profile = bundle.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
        return isDedicatedSignerGroup(id,
            recordedGroups: bundle.infoDictionary?["ALTAppGroups"] as? [String] ?? [],
            teamIdentifiers: profile.map(provisionedTeamIdentifiers) ?? [])
    }

    /// AltStore and SideStore give each app its own copy of every group it declares, named after it and the
    /// signing team (`group.com.stremiox.tv.<team>`), and record it in the bundle's `ALTAppGroups`. Such a copy
    /// is VortX's only when all of that holds for this signed bundle: the group is recorded there, and its suffix
    /// is exactly this copy's team identifier (ASCII letters and digits). Anything else, including a signing
    /// service's generic group (a FlareStore log shows `group.<hex>.1`) that other apps it signs can share,
    /// stays a shared signer group.
    static func isDedicatedSignerGroup(_ id: String, recordedGroups: [String], teamIdentifiers: [String]) -> Bool {
        let prefix = canonicalAppGroupID + "."
        guard id.hasPrefix(prefix), recordedGroups.contains(id) else { return false }
        let suffix = String(id.dropFirst(prefix.count))
        let isTeamIdentifier = !suffix.isEmpty && suffix.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) }
        return isTeamIdentifier && teamIdentifiers.contains(suffix)
    }

    private enum AppGroupResolutionSource: String, Sendable {
        case missingProvider, metadata, signedXML, signedEmpty, signedMalformed
        case metadataDERUnsupported, metadataLayoutUnsupported
    }

    private enum AppGroupResolutionDecision: String, Sendable {
        case selected, noCandidate, containerDenied
    }

    private struct AppGroupResolution: Sendable {
        let id: String?
        let source: AppGroupResolutionSource
        let decision: AppGroupResolutionDecision
        var candidateCount = 0
    }

    /// A valid XML claim is authoritative. An uninspected representation retains the exact original
    /// provider-metadata route, while a malformed signature or a confirmed empty claim stops resolution.
    enum SignedAppGroupState: Equatable, Sendable {
        case absent, xml([String]), emptyXML, malformed, derUnsupported, layoutUnsupported
    }

    static func resolveAppGroupID(
        bundle: Bundle,
        hasContainer: (String) -> Bool = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil
        }
    ) -> String? {
        resolveAppGroup(bundle: bundle, hasContainer: hasContainer).id
    }

    /// The count `appGroupCandidateCount` reports, for any bundle: the same field of the same resolution.
    static func resolveAppGroupCandidateCount(
        bundle: Bundle,
        hasContainer: (String) -> Bool = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil
        }
    ) -> Int {
        resolveAppGroup(bundle: bundle, hasContainer: hasContainer).candidateCount
    }

    /// The containing app and its one known provider must both choose the same group.
    /// tvOS uses App.app/PlugIns, while the Mac test fixture uses App.app/Contents/PlugIns.
    private static func containingApp(of provider: Bundle) -> Bundle? {
        let plugins = provider.bundleURL.deletingLastPathComponent()
        guard plugins.lastPathComponent == "PlugIns" else { return nil }
        var root = plugins.deletingLastPathComponent()
        if root.lastPathComponent == "Contents" { root.deleteLastPathComponent() }
        guard root.pathExtension == "app", let app = Bundle(url: root),
              app.builtInPlugInsURL?.standardizedFileURL == plugins.standardizedFileURL else { return nil }
        return app
    }

    private struct Grant {
        let source: AppGroupResolutionSource
        let recorded: [String]
        let teams: [String]
        // nil means this bundle has no group hints. An explicit empty set rules out sharing.
        let candidates: Set<String>?

        func identifiesDedicatedCopy(_ id: String) -> Bool {
            TopShelfSnapshot.isDedicatedSignerGroup(id, recordedGroups: recorded, teamIdentifiers: teams)
        }
    }

    private static func grant(for bundle: Bundle) -> Grant {
        let signed: [String]?
        let source: AppGroupResolutionSource
        switch signedAppGroups(executable: bundle.executableURL) {
        case let .xml(groups): signed = groups; source = .signedXML
        case .absent: signed = nil; source = .metadata
        case .derUnsupported: signed = nil; source = .metadataDERUnsupported
        case .layoutUnsupported: signed = nil; source = .metadataLayoutUnsupported
        case .emptyXML: return Grant(source: .signedEmpty, recorded: [], teams: [], candidates: [])
        case .malformed: return Grant(source: .signedMalformed, recorded: [], teams: [], candidates: [])
        }
        let profile = bundle.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
        let recorded = bundle.infoDictionary?["ALTAppGroups"] as? [String] ?? []
        let provisioned = profile.map(provisionedAppGroups) ?? []
        let teams = profile.map(provisionedTeamIdentifiers) ?? []
        let unknown = signed == nil && recorded.isEmpty && provisioned.isEmpty
        let candidates = unknown ? nil : appGroupCandidates(recordedGroups: recorded, profileGroups: provisioned,
                                                              signedGroups: signed)
        return Grant(source: source, recorded: recorded, teams: teams, candidates: candidates)
    }

    private static func resolveAppGroup(
        bundle: Bundle,
        hasContainer: (String) -> Bool = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil
        }
    ) -> AppGroupResolution {
        guard let provider = topShelfBundle(for: bundle) else {
            return .init(id: nil, source: .missingProvider, decision: .noCandidate)
        }
        let nested = grant(for: provider)
        let host = containingApp(of: provider).map(grant(for:))
        // A signer can include different pools or leave only one component's profile.
        // Never guess between disjoint grants or revive a missing signed entitlement.
        let shared: Set<String>
        switch (nested.candidates, host?.candidates) {
        case let (a?, b?): shared = a.intersection(b)
        case let (a?, nil): shared = a
        case let (nil, b?): shared = b
        case (nil, nil): shared = [canonicalAppGroupID]
        }
        let source = host?.candidates?.isEmpty == true ? (host?.source ?? nested.source) : nested.source
        var checkedContainer = false
        // Either component can identify a dedicated copy. The recorded name and the
        // signing team must come from the same component, even if both list the group.
        let id = selectAppGroup(candidates: shared, dedicated: {
            nested.identifiesDedicatedCopy($0) || host?.identifiesDedicatedCopy($0) == true
        }) { candidate in
            checkedContainer = true
            return hasContainer(candidate)
        }
        let decision: AppGroupResolutionDecision = id != nil ? .selected : (checkedContainer ? .containerDenied : .noCandidate)
        let candidateCount = min(shared.count, maxReportedAppGroupCandidates)
        return .init(id: id, source: source, decision: decision, candidateCount: candidateCount)
    }

    /// The usable group names one signed copy offers. A signed executable group set is authoritative; it is
    /// never unioned with mutable Info/profile hints.
    static func appGroupCandidates(recordedGroups: [String], profileGroups: [String], signedGroups: [String]?) -> Set<String> {
        func identifiers(_ groups: [String]) -> Set<String> {
            Set(groups.filter { $0.hasPrefix("group.") && $0.count > "group.".count && !$0.contains("*") })
        }
        if let signedGroups { return identifiers(signedGroups) }
        let recorded = identifiers(recordedGroups)
        let provisioned = identifiers(profileGroups)
        if recorded.isEmpty && provisioned.isEmpty { return [canonicalAppGroupID] }
        if recorded.isEmpty || provisioned.isEmpty { return recorded.union(provisioned) }
        return recorded.intersection(provisioned)
    }

    /// Choose before checking access. The final FileManager probe remains the operating system's authority.
    static func selectAppGroup(
        recordedGroups: [String],
        profileGroups: [String],
        signedGroups: [String]? = nil,
        teamIdentifiers: [String] = [],
        hasContainer: (String) -> Bool
    ) -> String? {
        let candidates = appGroupCandidates(recordedGroups: recordedGroups, profileGroups: profileGroups,
                                            signedGroups: signedGroups)
        return selectAppGroup(candidates: candidates, dedicated: {
            isDedicatedSignerGroup($0, recordedGroups: recordedGroups, teamIdentifiers: teamIdentifiers)
        }, hasContainer: hasContainer)
    }

    private static func selectAppGroup(
        candidates: Set<String>, dedicated isDedicated: (String) -> Bool,
        hasContainer: (String) -> Bool
    ) -> String? {
        let candidate: String
        if candidates.contains(canonicalAppGroupID) {
            candidate = canonicalAppGroupID
        } else {
            // A signing service can grant a numbered pool of groups (one Apple TV reported five). Refusing every
            // set of two or more left both processes without a container, so the shelf stayed the static image.
            // The app and the extension derive this set from the same pair of bundles. A total order over
            // it gives both the same answer: a VortX-specific signer copy first, otherwise the first group by
            // UTF-8 bytes. Never "any member": `Set` iteration order is seeded per process and would split them.
            let dedicated = candidates.filter(isDedicated)
            let pool = dedicated.isEmpty ? candidates : dedicated
            guard let first = pool.min(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) else { return nil }
            candidate = first
        }
        // One access check and no second choice: a process that cannot open the shared pick turns the feature
        // off instead of publishing to, or reading from, a container the other process is not using.
        return hasContainer(candidate) ? candidate : nil
    }

    // Apple Mach-O loader.h: mach_header_64 / LC_CODE_SIGNATURE / linkedit_data_command.
    // Apple Code Signing Services: CSMAGIC_EMBEDDED_SIGNATURE, CSMAGIC_EMBEDDED_ENTITLEMENTS and slots 5/7.
    private static let machHeader64Size = 32, maxLoadCommands = 4_096, maxLoadCommandBytes = 1_048_576
    private static let maxSignatureBytes = 4_194_304, maxEntitlementXMLBytes = 262_144, maxSuperBlobEntries = 256
    private static let mhMagic64: UInt32 = 0xfeedfacf, cpuTypeArm64: UInt32 = 0x0100000c, lcCodeSignature: UInt32 = 0x1d
    private static let csMagicEmbeddedSignature: UInt32 = 0xfade0cc0, csMagicEmbeddedEntitlements: UInt32 = 0xfade7171
    private static let csSlotEntitlements: UInt32 = 5, csSlotDEREntitlements: UInt32 = 7

    static func signedAppGroups(executable: URL?) -> SignedAppGroupState {
        guard let executable else { return .absent }
        guard let values = try? executable.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let fileSize = values.fileSize, fileSize >= machHeader64Size else { return .malformed }
        do {
            let handle = try FileHandle(forReadingFrom: executable); defer { try? handle.close() }
            guard let header = try handle.read(upToCount: machHeader64Size), header.count == machHeader64Size
            else { return .malformed }
            // A universal executable needs an architecture-table reader. Keep it on the original
            // metadata route rather than sampling a slice or treating an unsupported layout as corrupt.
            switch bigEndian32(header, 0) {
            case 0xcafebabe, 0xcafebabf, 0xbebafeca, 0xbfbafeca: return .layoutUnsupported
            default: break
            }
            guard littleEndian32(header, 0) == mhMagic64 else { return .malformed }
            guard littleEndian32(header, 4) == cpuTypeArm64 else { return .layoutUnsupported }
            guard let count = littleEndian32(header, 16), let byteCount = littleEndian32(header, 20),
                  count <= maxLoadCommands, byteCount <= maxLoadCommandBytes,
                  machHeader64Size + Int(byteCount) <= fileSize,
                  let commands = try handle.read(upToCount: Int(byteCount)), commands.count == Int(byteCount)
            else { return .malformed }
            let location = codeSignatureLocation(commands, count: Int(count), fileSize: fileSize,
                                                 minimumOffset: machHeader64Size + Int(byteCount))
            let signature: (offset: Int, size: Int)
            switch location {
            case .absent: return .absent
            case .malformed: return .malformed
            case let .range(range): signature = range
            }
            guard signature.size <= maxSignatureBytes else { return .malformed }
            try handle.seek(toOffset: UInt64(signature.offset))
            guard let blob = try handle.read(upToCount: signature.size), blob.count == signature.size else { return .malformed }
            return signedAppGroups(signature: blob)
        } catch { return .malformed }
    }

    private enum CodeSignatureLocation {
        case absent, malformed, range((offset: Int, size: Int))
    }

    private static func codeSignatureLocation(_ commands: Data, count: Int, fileSize: Int,
                                              minimumOffset: Int) -> CodeSignatureLocation {
        var cursor = 0; var result: (offset: Int, size: Int)?
        for _ in 0..<count {
            guard let command = littleEndian32(commands, cursor), let size = littleEndian32(commands, cursor + 4),
                  size >= 8, Int(size) <= commands.count - cursor else { return .malformed }
            if command == lcCodeSignature {
                guard size == 16, result == nil, let offset = littleEndian32(commands, cursor + 8),
                      let length = littleEndian32(commands, cursor + 12), length > 0,
                      Int(offset) >= minimumOffset, Int(offset) <= fileSize, Int(length) <= fileSize - Int(offset) else { return .malformed }
                result = (Int(offset), Int(length))
            }
            cursor += Int(size)
        }
        guard cursor == commands.count else { return .malformed }
        return result.map(CodeSignatureLocation.range) ?? .absent
    }

    private static func signedAppGroups(signature: Data) -> SignedAppGroupState {
        guard bigEndian32(signature, 0) == csMagicEmbeddedSignature, let totalLength = bigEndian32(signature, 4),
              Int(totalLength) <= signature.count, let count = bigEndian32(signature, 8), count <= maxSuperBlobEntries,
              12 + Int(count) * 8 <= Int(totalLength) else { return .malformed }
        let indexEnd = 12 + Int(count) * 8
        var xml: Range<Int>?
        var hasDER = false
        var ranges: [Range<Int>] = []
        for index in 0..<Int(count) {
            let cursor = 12 + index * 8
            guard let slot = bigEndian32(signature, cursor), let offset = bigEndian32(signature, cursor + 4),
                  Int(offset) >= indexEnd, Int(offset) <= Int(totalLength) - 8,
                  let length = bigEndian32(signature, Int(offset) + 4),
                  length >= 8, Int(length) <= Int(totalLength) - Int(offset) else { return .malformed }
            let range = Int(offset)..<(Int(offset) + Int(length))
            ranges.append(range)
            switch slot {
            case csSlotEntitlements:
                guard xml == nil, bigEndian32(signature, range.lowerBound) == csMagicEmbeddedEntitlements,
                      range.count <= maxEntitlementXMLBytes + 8 else { return .malformed }
                xml = range
            case csSlotDEREntitlements:
                guard !hasDER, bigEndian32(signature, range.lowerBound) == 0xfade7172 else { return .malformed }
                hasDER = true
            default:
                break
            }
        }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        guard zip(ranges, ranges.dropFirst()).allSatisfy({ $0.upperBound <= $1.lowerBound }) else { return .malformed }
        guard let xml else { return hasDER ? .derUnsupported : .absent }
        let body = signature.subdata(in: (xml.lowerBound + 8)..<xml.upperBound)
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let plist = try? PropertyListSerialization.propertyList(from: body, format: &format) as? [String: Any],
              format == .xml
        else { return .malformed }
        guard let value = plist["com.apple.security.application-groups"] else { return .emptyXML }
        guard let groups = value as? [String] else { return .malformed }
        return groups.isEmpty ? .emptyXML : .xml(groups)
    }

    private static func littleEndian32(_ data: Data, _ offset: Int) -> UInt32? {
        guard offset >= 0, offset <= data.count - 4 else { return nil }
        return data[offset..<(offset + 4)].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
    }
    private static func bigEndian32(_ data: Data, _ offset: Int) -> UInt32? {
        guard offset >= 0, offset <= data.count - 4 else { return nil }
        return data[offset..<(offset + 4)].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
    }

    /// The application groups in a provisioning profile, a signed envelope around an XML property list.
    static func provisionedAppGroups(profile: Data) -> [String] {
        guard let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: profile.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else { return [] }
        return entitlements["com.apple.security.application-groups"] as? [String] ?? []
    }

    /// The signing team of a provisioning profile, from its `TeamIdentifier` list and its entitlements.
    static func provisionedTeamIdentifiers(profile: Data) -> [String] {
        guard let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: profile.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any]
        else { return [] }
        var teams = plist["TeamIdentifier"] as? [String] ?? []
        if let team = (plist["Entitlements"] as? [String: Any])?["com.apple.developer.team-identifier"] as? String {
            teams.append(team)
        }
        return teams
    }

    /// Only the bundled provider may participate. Other extensions must never supply group choices.
    static func topShelfBundle(for bundle: Bundle) -> Bundle? {
        let extensionName = "VortXTopShelf.appex"
        if bundle.bundleURL.lastPathComponent == extensionName {
            return isTopShelfExtension(bundle.infoDictionary) ? bundle : nil
        }
        guard let plugins = bundle.builtInPlugInsURL,
              let provider = Bundle(url: plugins.appendingPathComponent(extensionName, isDirectory: true)),
              isTopShelfExtension(provider.infoDictionary)
        else { return nil }
        return provider
    }

    static func isTopShelfExtension(_ info: [String: Any]?) -> Bool {
        (info?["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String == "com.apple.tv-top-shelf"
    }

    /// Snapshot filename inside the group container.
    private static let filename = "top-shelf.json"

    /// Most items the Top Shelf row carries. The Top Shelf is a glance surface, not a browse surface:
    /// it is the resume queue's head, and the system only ever shows a handful before the row scrolls
    /// out of reach. The item cap bounds constructed rows; the separate byte ceiling below bounds
    /// the file passed to the extension's decoder.
    static let maxItems = 8

    /// Most recommended titles one publication carries beside the Continue Watching rows. The writer keeps the
    /// first eight; the decoder stops reading there, so a longer list in a shared file costs nothing.
    static let maxRecommended = 8
    // A bounded pool gives the extension a choice even when some artwork hasn't arrived.
    static let maxSpotlightPool = 16

    static func recommendationLimit(for layout: Layout) -> Int {
        layout == .spotlight ? maxSpotlightPool : maxRecommended
    }

    /// Ceiling for the complete UTF-8 JSON cache, including metadata and both parts (at most sixteen rows).
    /// A 256 KiB budget allows roughly 16 KiB per row for titles, summaries and URLs without admitting an
    /// unbounded file into the extension. This is a conservative cache policy, not a measured system memory
    /// allowance. The producer also enforces this limit. An oversized publication gives up previews and summaries,
    /// then its recommended titles, then becomes a compact display-only projection, never a reason to retain
    /// the previous owner's visible cache.
    static let maxSnapshotBytes = 256 * 1024

    /// Overflow-only title allowance. Unicode scalars bound encoded bytes even for a pathological
    /// single grapheme with thousands of combining marks; ordinary publications are not truncated.
    static let maxOverflowTitleScalars = 512

    /// Longest text the reader shows beside a title, counted in Unicode scalars so that one character built
    /// from many combining marks cannot pass as short. The file is untrusted, so the reader applies these on
    /// every read: a context label or a genre over its bound is removed, a summary over its bound is cut to
    /// its first scalars, and a section title over its bound is replaced by its English literal.
    static let maxContextScalars = 80, maxSummaryScalars = 400, maxGenreScalars = 80, maxLabelScalars = 60

    /// Payload schema version. Bumped when the shape changes so an OLD extension paired with a NEW
    /// app (or the reverse, mid-update) rejects a payload it cannot read instead of mis-rendering it.
    /// A version mismatch reads as "no content", which shows the static image: the correct degrade.
    static let currentVersion = 1

    // MARK: Model

    /// One shelf row, a Continue Watching entry or a recommended title, flattened to exactly what the
    /// Top Shelf can render and what a tap needs to route back into the app.
    enum RowArtwork: Equatable, Sendable {
        case poster(URL)
        case landscape(URL)
    }

    struct Item: Codable, Equatable, Sendable {
        /// The engine library id (an imdb `tt…` id for most titles), used as the item's stable
        /// Top Shelf identifier and as the deep link's `id`.
        let id: String
        /// "movie" or "series".
        let type: String
        let title: String
        /// Poster art URL. Local engine rows keep their existing raw add-on/metahub URL; private Trakt
        /// rows carry a `file://` URL into the managed App Group cache after the app warms the image.
        /// Neither path is a signed `poster.vortx.tv` URL.
        let poster: String?
        /// 0…1 watch progress, matching `TVTopShelfSectionedItem.playbackProgress`'s required range.
        let progress: Double
        /// File address of the row's 16:9 artwork inside the app's managed wide-art folder. Never a remote
        /// address: the system draws this image across the whole shelf, so it must be a file the app itself stored.
        let wide: String?
        /// Why the row is on the shelf, already localized by the app (the extension has no string catalog).
        let context: String?
        let summary: String?
        let genre: String?
        /// Only a short-lived reference to a completed file. No media address crosses the process boundary.
        private(set) var preview: Preview?

        private enum CodingKeys: String, CodingKey {
            case id, type, title, poster, progress, wide, context, summary, genre, preview
        }

        /// Called on the extension's validated rows. tvOS can evict a cached poster
        /// independently of the wide image. A title can still open without artwork.
        var rowArtwork: RowArtwork? {
            if let poster, let url = URL(string: poster) {
                if !url.isFileURL || entryType(of: url.resolvingSymlinksInPath()) == .typeRegular {
                    return .poster(url)
                }
            }
            guard let wide, let url = URL(string: wide), url.isFileURL else { return nil }
            return .landscape(url)
        }

        /// Optional fields default to nil, so a call that names only the original five
        /// builds the row an earlier build would have built.
        init(id: String, type: String, title: String, poster: String?, progress: Double, wide: String? = nil,
             context: String? = nil, summary: String? = nil, genre: String? = nil) {
            self.id = id
            self.type = type
            self.title = title
            self.poster = poster
            self.progress = progress
            self.wide = wide
            self.context = context
            self.summary = summary
            self.genre = genre
        }

        /// The five original keys decode exactly as before: a missing or wrong-typed one fails the row, and
        /// with it the payload. Each key added at version 1 is read on its own and a malformed value reads as
        /// absent, so a bad new field costs that field and never a Continue Watching row. The encoder is the
        /// synthesized one, which leaves out every nil field: a row without new data has the earlier bytes.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            type = try container.decode(String.self, forKey: .type)
            title = try container.decode(String.self, forKey: .title)
            poster = try container.decodeIfPresent(String.self, forKey: .poster)
            progress = try container.decode(Double.self, forKey: .progress)
            wide = try? container.decode(String.self, forKey: .wide)
            context = try? container.decode(String.self, forKey: .context)
            summary = try? container.decode(String.self, forKey: .summary)
            genre = try? container.decode(String.self, forKey: .genre)
            preview = try? container.decode(Preview.self, forKey: .preview)
        }

        /// Home distinguishes a movie and series with the same provider id. The system shelf
        /// needs that same distinction, while actions must keep the original provider id.
        /// Length-prefix the type so even delimiter-bearing future types cannot collide.
        var shelfIdentifier: String { "\(type.utf8.count):\(type):\(id)" }

        // Copies that change one field. Every place that rebuilds a row goes through these, so a field added
        // to the row later cannot be dropped by a rebuild that was written before it existed.

        func replacingPoster(_ poster: String?) -> Item {
            Item(id: id, type: type, title: title, poster: poster, progress: progress,
                 wide: wide, context: context, summary: summary, genre: genre).replacingPreview(preview)
        }

        func replacingProgress(_ progress: Double) -> Item {
            Item(id: id, type: type, title: title, poster: poster, progress: progress,
                 wide: wide, context: context, summary: summary, genre: genre).replacingPreview(preview)
        }

        func replacingWide(_ wide: String?) -> Item {
            Item(id: id, type: type, title: title, poster: poster, progress: progress,
                 wide: wide, context: context, summary: summary, genre: genre).replacingPreview(preview)
        }

        func replacingSummary(_ summary: String?) -> Item {
            Item(id: id, type: type, title: title, poster: poster, progress: progress,
                 wide: wide, context: context, summary: summary, genre: genre).replacingPreview(preview)
        }

        func replacingContext(_ context: String?) -> Item {
            Item(id: id, type: type, title: title, poster: poster, progress: progress,
                 wide: wide, context: context, summary: summary, genre: genre).replacingPreview(preview)
        }

        func replacingGenre(_ genre: String?) -> Item {
            Item(id: id, type: type, title: title, poster: poster, progress: progress,
                 wide: wide, context: context, summary: summary, genre: genre).replacingPreview(preview)
        }

        func replacingPreview(_ value: Preview?) -> Item {
            var copy = self
            copy.preview = wide == nil ? nil : value
            return copy
        }

        /// The overflow projection of a row: its action identity and progress unchanged, its title cut to
        /// `titleScalars` Unicode scalars, and the short context label that says why it is shown. Art, summary
        /// and genre are dropped. A zero or negative allowance gives an empty title.
        func compacted(titleScalars: Int) -> Item {
            Item(id: id, type: type,
                 title: String(String.UnicodeScalarView(title.unicodeScalars.prefix(max(0, titleScalars)))),
                 poster: nil, progress: progress, context: context)
        }
    }

    /// How the app asks the extension to present a publication. The extension still falls back to rows by
    /// itself when a spotlight cannot be shown from what the file and the disk hold.
    enum Layout: String, Codable, Sendable { case spotlight, rows }

    /// The two section titles, already localized by the app because the extension has no string catalog.
    struct Labels: Codable, Equatable, Sendable {
        let continueWatching: String
        let recommended: String
    }

    /// Everything one publication shows: the Continue Watching rows, the recommended titles after them, the
    /// requested layout and the section titles. This is the unit the writer compares, so a publication that
    /// changes none of it writes nothing and wakes nothing.
    struct Content: Equatable, Sendable {
        let items: [Item]
        let recommended: [Item]
        let layout: Layout
        let labels: Labels?
    }

    /// The content of a publication that carries Continue Watching rows and nothing else. Its wire form has
    /// exactly the keys an earlier build wrote.
    private static func continueWatchingOnly(_ items: [Item]) -> Content {
        Content(items: items, recommended: [], layout: .rows, labels: nil)
    }

    /// Fourteen random base-64 digits (84 bits) leave two bytes for the output in the
    /// existing sixteen-byte receipt. Independent of the viewer, content and wall clock.
    struct PublicationID: RawRepresentable, Codable, Equatable, Sendable {
        private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)
        let rawValue: String

        init() {
            rawValue = String(decoding: (0..<14).map { _ in
                Self.alphabet[Int.random(in: Self.alphabet.indices)]
            }, as: UTF8.self)
        }

        init?(rawValue: String) {
            guard rawValue.utf8.count == 14, rawValue.utf8.allSatisfy(Self.alphabet.contains) else { return nil }
            self.rawValue = rawValue
        }
    }

    struct Payload: Codable, Equatable, Sendable {
        let version: Int
        /// Wall-clock write time. Diagnostics only; the extension does not expire on it, because a
        /// stale resume row is still a useful row and the app rewrites on every Home refresh anyway.
        let writtenAt: Date
        /// The Continue Watching rows. Their meaning and their cap of eight are those of every earlier build.
        let items: [Item]
        /// Added at version 1 and optional: absent when there are no recommended titles.
        let recommended: [Item]?
        /// Added at version 1 and optional: a `Layout` raw value. Absent or unknown means rows.
        let layout: String?
        /// Added at version 1 and optional.
        let labels: Labels?

        let publicationID: PublicationID?

        private enum CodingKeys: String, CodingKey { case version, writtenAt, items, recommended, layout, labels, publicationID }

        init(version: Int, writtenAt: Date, items: [Item], recommended: [Item]? = nil, layout: String? = nil,
             labels: Labels? = nil, publicationID: PublicationID? = nil) {
            self.publicationID = publicationID
            self.version = version
            self.writtenAt = writtenAt
            self.items = items
            self.recommended = recommended
            self.layout = layout
            self.labels = labels
        }

        /// The optional identifier is ignored by earlier readers. The same identifier follows
        /// every overflow candidate for this write and is never part of content equality.
        init(content: Content, writtenAt: Date, publicationID: PublicationID) {
            self.init(version: TopShelfSnapshot.currentVersion, writtenAt: writtenAt, items: content.items,
                      recommended: content.recommended.isEmpty ? nil : content.recommended,
                      layout: content.layout == .rows ? nil : content.layout.rawValue,
                      labels: content.labels, publicationID: publicationID)
        }

        /// What the payload shows, with every absent or unreadable addition at its default.
        var content: Content {
            Content(items: items, recommended: recommended ?? [],
                    layout: layout.flatMap(Layout.init(rawValue:)) ?? .rows, labels: labels)
        }

        /// The three original keys are strict, as before: a ninth item or one item that does not decode fails
        /// the payload. The keys added at version 1 are lenient, each on its own: a wrong-typed layout or labels
        /// value reads as absent, and the recommended list ends at its first element that does not decode and
        /// at the limit for the selected layout. So nothing a new key holds can cost the Continue Watching rows.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            writtenAt = try container.decode(Date.self, forKey: .writtenAt)
            var rows = try container.nestedUnkeyedContainer(forKey: .items)
            if let count = rows.count, count > TopShelfSnapshot.maxItems {
                throw DecodingError.dataCorruptedError(in: rows, debugDescription: "Too many Top Shelf items")
            }
            var decoded: [Item] = []
            decoded.reserveCapacity(TopShelfSnapshot.maxItems)
            while !rows.isAtEnd {
                guard decoded.count < TopShelfSnapshot.maxItems else {
                    throw DecodingError.dataCorruptedError(in: rows, debugDescription: "Too many Top Shelf items")
                }
                decoded.append(try rows.decode(Item.self))
            }
            items = decoded

            layout = try? container.decode(String.self, forKey: .layout)
            let limit = TopShelfSnapshot.recommendationLimit(for: layout.flatMap(Layout.init(rawValue:)) ?? .rows)
            var suggestions: [Item] = []
            if var list = try? container.nestedUnkeyedContainer(forKey: .recommended) {
                // A failed element does not advance the list, so reading stops there instead of skipping it.
                while !list.isAtEnd, suggestions.count < limit,
                      let item = try? list.decode(Item.self) {
                    suggestions.append(item)
                }
            }
            recommended = suggestions.isEmpty ? nil : suggestions
            labels = try? container.decode(Labels.self, forKey: .labels)
            publicationID = try? container.decode(PublicationID.self, forKey: .publicationID)
        }
    }

    /// Pure state transitions used by the app-side private Trakt publisher. Keeping these rules in the
    /// Foundation-only contract lets the standalone tests exercise the privacy boundary without linking
    /// TVServices or the engine model, while the Top Shelf extension still compiles only this file.
    enum PrivatePublicationPolicy {
        /// The stable identity of one selected row. Playback progress is deliberately absent: a progress
        /// tick must update the JSON row but must not cancel an in-flight image warm or prune its cache.
        struct ArtworkInput: Equatable, Sendable {
            let id: String
            let type: String
            let poster: String?
        }

        private struct RowKey: Hashable {
            let id: String
            let type: String
        }

        /// Restart warming only when ownership or the selected row/artwork set changes. Titles and
        /// progress belong to the publication payload, not to the CDN/cache identity.
        static func requiresWarmRestart(
            previousSessionRaw: String?,
            currentSessionRaw: String?,
            previousArtworkInputs: [ArtworkInput]?,
            currentArtworkInputs: [ArtworkInput]
        ) -> Bool {
            previousSessionRaw != currentSessionRaw
                || previousArtworkInputs != currentArtworkInputs
        }

        /// Apply a fresh title/progress publication while retaining only previously generated managed
        /// `file://` posters. A remote URL can never be carried forward through this merge.
        static func mergingCurrentProgress(
            pending: [Item],
            previouslyPublished: [Item]
        ) -> [Item] {
            var managedPosters: [RowKey: String] = [:]
            for item in previouslyPublished {
                guard let poster = item.poster,
                      let url = URL(string: poster),
                      url.isFileURL else { continue }
                managedPosters[RowKey(id: item.id, type: item.type)] = poster
            }
            return pending.map { item in
                guard let poster = managedPosters[RowKey(id: item.id, type: item.type)] else {
                    return item
                }
                return item.replacingPoster(poster)
            }
        }

        /// The managed posters live in the group's cache folder, which the system may empty while the app
        /// that warmed them is still alive. A progress-only publication may carry the remembered file URLs
        /// forward only while every one of those files is still on disk; otherwise the caller starts a new
        /// warm pass instead of publishing tiles that point at nothing. Rows without a managed poster
        /// (still pending, or remote) are never looked up.
        static func retainsManagedArtwork(
            previouslyPublished: [Item],
            fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
        ) -> Bool {
            previouslyPublished.allSatisfy { item in
                guard let poster = item.poster, let url = URL(string: poster), url.isFileURL else { return true }
                return fileExists(url)
            }
        }

        /// An auth-boundary callback is relevant only while the emitted session is still the certified
        /// current session. A stale callback for an old account cannot clear a newer private publication;
        /// a current callback never clears a local overlay row.
        static func shouldClearObsoletePrivateOwner(
            emittedSessionRaw: String?,
            currentSessionRaw: String?,
            privateOwnerRaw: String?,
            publishedPrivateRows: Bool
        ) -> Bool {
            guard emittedSessionRaw == currentSessionRaw,
                  let privateOwnerRaw,
                  privateOwnerRaw != currentSessionRaw else { return false }
            return publishedPrivateRows
        }

        /// Validate response metadata before accepting a bounded byte stream. The writer supplies the
        /// strict first-party-final-URL result from `TraktArtworkPolicy`; this helper owns status/MIME/
        /// length accounting and is intentionally independent of URLSession.
        static func acceptsArtworkResponse(
            finalURLIsFirstParty: Bool,
            statusCode: Int,
            mimeType: String?,
            expectedContentLength: Int64?,
            accumulatedBytes: Int
        ) -> Bool {
            guard finalURLIsFirstParty,
                  (200..<300).contains(statusCode),
                  mimeType?.lowercased().hasPrefix("image/") == true,
                  accumulatedBytes > 0,
                  accumulatedBytes <= TopShelfSnapshot.maxArtworkBytes else { return false }
            if let expectedContentLength,
               expectedContentLength > Int64(TopShelfSnapshot.maxArtworkBytes) {
                return false
            }
            return true
        }
    }

    // MARK: Container

    /// The shared container, or nil when the App Group is not provisioned (unsigned build, Lite, or a
    /// profile without the capability). Callers MUST treat nil as "feature off", never as an error.
    static var containerURL: URL? {
        guard let appGroupID else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// Where the snapshot and its managed artwork live inside a group container.
    ///
    /// Not the container root. On Apple TV hardware the app's own container accepts writes only under
    /// `Library/Caches` and `tmp`, and the one group container inspected on a real Apple TV held nothing but a
    /// system-made `Library/Caches` and `Library/Preferences`. Whether tvOS lets a process create a file at a
    /// group container's root is unproven, so both processes use the folder the system itself creates. The
    /// file is a display cache: the app republishes it on every Home refresh, so a purge costs one publication
    /// for the rows and one warm pass for private artwork. The reader does not look at the root, so an
    /// earlier build's copy stops showing with the update and the shelf returns on the app's next launch.
    static func storageDirectoryURL(inContainer container: URL) -> URL {
        container.appendingPathComponent("Library", isDirectory: true).appendingPathComponent("Caches", isDirectory: true)
    }

    static func snapshotFileURL(inContainer container: URL) -> URL {
        storageDirectoryURL(inContainer: container).appendingPathComponent(filename, isDirectory: false)
    }

    static func artworkDirectoryURL(inContainer container: URL) -> URL {
        storageDirectoryURL(inContainer: container).appendingPathComponent(artworkDirectoryName, isDirectory: true)
    }

    // MARK: Managed private artwork

    /// Exact App Group subdirectory owned by the app's Trakt Top Shelf warmer. The extension only
    /// reads the file URLs embedded in the JSON snapshot; it never enumerates or writes this folder.
    /// Keeping the path here (instead of deriving it at each call site) makes the cleanup boundary
    /// auditable: sign-out and account changes remove this directory and nothing above it.
    static let artworkDirectoryName = "top-shelf-artwork"

    /// Maximum bytes retained for one warmed poster. Trakt's normal 600x900 WebP/JPEG responses are
    /// far below this; the bound prevents a malformed first-party response from consuming unbounded
    /// shared-container storage before the image reaches the system shelf.
    static let maxArtworkBytes = 12 * 1024 * 1024

    /// Deterministic, path-safe filename for one exact source URL. A short FNV-1a key avoids putting
    /// query strings or title ids into a path while keeping the cache Foundation-only (the extension
    /// target deliberately does not link CryptoKit). The source URL is never logged or serialized.
    private static func artworkKey(_ sourceURL: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in sourceURL.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }

    /// The local file URL for an exact source URL. This only computes a path; it does not create the
    /// directory, touch disk or resolve an App Group. Callers must validate the source URL first.
    static func localArtworkURL(for sourceURL: String, in directory: URL) -> URL? {
        guard !sourceURL.isEmpty else { return nil }
        let sourceExtension = URL(string: sourceURL)?.pathExtension.lowercased()
        let allowedExtensions = Set(["jpg", "jpeg", "png", "webp", "heic", "avif", "gif"])
        let fileExtension = sourceExtension.flatMap { allowedExtensions.contains($0) ? $0 : nil } ?? "image"
        return directory.appendingPathComponent("\(artworkKey(sourceURL)).\(fileExtension)", isDirectory: false)
    }

    /// Persist one already-validated image response into the managed App Group cache. The write is
    /// atomic so the Top Shelf extension can never observe a partially-written image. Failure is
    /// intentionally silent: the row remains useful with title/progress and a missing poster.
    @discardableResult
    static func storeArtwork(_ data: Data, for sourceURL: String) -> URL? {
        guard let container = containerURL else { return nil }
        return storeArtwork(data, for: sourceURL, inContainer: container)
    }

    /// The same store into one group container: the folder comes from the function the reader's check uses.
    @discardableResult
    static func storeArtwork(_ data: Data, for sourceURL: String, inContainer container: URL) -> URL? {
        let directory = artworkDirectoryURL(inContainer: container)
        guard !data.isEmpty, data.count <= maxArtworkBytes,
              let url = localArtworkURL(for: sourceURL, in: directory) else { return nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Remove only the managed Trakt artwork directory. This is cache cleanup, never account data;
    /// still keep the target exact so a broken path can never broaden into the rest of the App Group.
    static func clearArtworkCache() {
        guard let container = containerURL else { return }
        clearArtworkCache(inContainer: container)
    }

    static func clearArtworkCache(inContainer container: URL) {
        try? FileManager.default.removeItem(at: artworkDirectoryURL(inContainer: container))
    }

    // MARK: Managed spotlight trailers

    /// The host inspects the complete movie before committing it. The extension only checks the receipt and file
    /// attributes. The title and random generation determine the filename, so neither a URL nor a path from a
    /// snapshot can name an outside file or reuse another item's movie.
    struct Preview: Codable, Equatable, Sendable {
        let generation: UUID
        let bytes: Int
        let expires: Int
        static let maximumBytes = 32 * 1024 * 1024
        static let lifetime = 6 * 60 * 60

        static func directory(in container: URL) -> URL {
            storageDirectoryURL(inContainer: container).appendingPathComponent("top-shelf-previews", isDirectory: true)
        }

        func file(for item: Item, in container: URL) -> URL {
            let name = artworkKey(item.shelfIdentifier) + "-" + generation.uuidString + ".mp4"
            return Self.directory(in: container).appendingPathComponent(name, isDirectory: false)
        }
    }

    static func previewVideoURL(for item: Item, group: AppGroupSource = appGroupSource,
                                inContainer container: URL? = containerURL, now: Date = Date()) -> URL? {
        guard group == .canonical || group == .dedicated, let container, item.wide != nil,
              let preview = item.preview, (1...Preview.maximumBytes).contains(preview.bytes),
              Double(preview.expires) > now.timeIntervalSince1970,
              Double(preview.expires) <= now.timeIntervalSince1970 + Double(Preview.lifetime),
              isRealDirectory(Preview.directory(in: container)) else { return nil }
        let url = preview.file(for: item, in: container)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              attributes[.referenceCount] as? Int == 1, attributes[.size] as? Int == preview.bytes else { return nil }
        return url
    }

    // MARK: Managed wide artwork

    /// Exact App Group subfolder for the 16:9 images a spotlight shows, beside the poster folder. The app is
    /// its only writer. The reader accepts a row's wide address only when it names a file in this folder and
    /// never lists the folder, so a file that no row names is never shown.
    static let wideArtworkDirectoryName = "top-shelf-wide"

    /// Most bytes one stored wide image may have. A larger temporary file is never renamed into place.
    static let maxWideArtworkBytes = 4 * 1024 * 1024

    private static let wideArtworkExtension = "jpg"
    private static let temporaryWideArtworkExtension = "part"

    static func wideArtworkDirectoryURL(inContainer container: URL) -> URL {
        storageDirectoryURL(inContainer: container).appendingPathComponent(wideArtworkDirectoryName, isDirectory: true)
    }

    /// Only pair an already requested public backdrop with that same title on that same host.
    /// Never send an add-on path, credentials or a private recommendation to another image service.
    static func spotlightLogoAddress(forBackdrop address: String) -> String? {
        let prefix = "https://images.metahub.space/background/big/tt"
        let suffix = "/img"
        guard address.hasPrefix(prefix), address.hasSuffix(suffix) else { return nil }
        let digits = address.dropFirst(prefix.count).dropLast(suffix.count).utf8
        guard (7...12).contains(digits.count), digits.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return "https://images.metahub.space/logo/medium/tt" + String(decoding: digits, as: UTF8.self) + "/img"
    }

    /// A cache identity, never a network address. Keep the old key for the original unbranded image.
    private static let logoVariantPrefix = "logo-v2:"

    static func logoVariant(for address: String) -> String? {
        spotlightLogoAddress(forBackdrop: address) == nil ? nil : logoVariantPrefix + address
    }

    static func backdrop(forLogoVariant key: String) -> String? {
        guard key.hasPrefix(logoVariantPrefix) else { return nil }
        let base = String(key.dropFirst(logoVariantPrefix.count))
        return logoVariant(for: base) == key ? base : nil
    }

    /// Use the same preference for lookup and eviction so a failed logo never removes usable artwork.
    static func titleVariant(for address: String, title: String?) -> String? {
        guard !address.isEmpty, let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return "title-v1:" + artworkKey(title) + ":" + address
    }

    static func preferredWideFile(for address: String, in directory: URL, title: String? = nil,
                                  present: (URL) -> Bool) -> URL? {
        if let key = logoVariant(for: address), let branded = wideArtworkURL(for: key, in: directory),
           present(branded) { return branded }
        if let key = titleVariant(for: address, title: title), let titled = wideArtworkURL(for: key, in: directory),
           present(titled) { return titled }
        guard let plain = wideArtworkURL(for: address, in: directory), present(plain) else { return nil }
        return plain
    }

    /// A fixed JPEG filename in the wide folder, never the source address.
    static func wideArtworkURL(for sourceURL: String, in directory: URL) -> URL? {
        guard !sourceURL.isEmpty else { return nil }
        return directory.appendingPathComponent("\(artworkKey(sourceURL)).\(wideArtworkExtension)", isDirectory: false)
    }

    /// Where the bytes for one source address are written before they are committed: the same key with the
    /// extension `part`, in the same folder, so the commit is one rename. The reader never accepts this name.
    static func temporaryWideArtworkURL(for sourceURL: String, in directory: URL) -> URL? {
        guard !sourceURL.isEmpty else { return nil }
        return directory.appendingPathComponent("\(artworkKey(sourceURL)).\(temporaryWideArtworkExtension)", isDirectory: false)
    }

    /// Move one finished temporary file to the final name of its source address and return that name.
    ///
    /// The move is a single rename inside the wide folder, so the extension sees the previous image or the
    /// new one and never a partly written file. Nothing is moved, created or removed unless the temporary
    /// file is a regular `.part` file directly inside this container's wide folder, that folder is a real
    /// folder and not a link, and the file is neither empty nor larger than `maxWideArtworkBytes`. A refused
    /// temporary file is left for the task that wrote it to delete.
    static func commitWideArtwork(temporary: URL, for sourceURL: String, inContainer container: URL) -> URL? {
        let directory = wideArtworkDirectoryURL(inContainer: container)
        guard let destination = wideArtworkURL(for: sourceURL, in: directory),
              temporary.isFileURL, temporary.pathExtension == temporaryWideArtworkExtension,
              isRealDirectory(directory), isDirectChild(temporary, of: directory),
              hasWideArtworkBytes(temporary) else { return nil }
        guard rename(temporary.path, destination.path) == 0 else { return nil }
        return destination
    }

    /// Remove the wide folder with everything in it, and nothing above it. A link found in its place is
    /// removed as a link: the folder it points at is left alone.
    static func clearWideArtworkCache() {
        guard let container = containerURL else { return }
        clearWideArtworkCache(inContainer: container)
    }

    static func clearWideArtworkCache(inContainer container: URL) {
        try? FileManager.default.removeItem(atPath: wideArtworkDirectoryURL(inContainer: container).path)
    }

    /// Remove every entry of the wide folder except the files named in `urls`. Files are matched by name, so
    /// two spellings of one container path keep the same files. Only direct entries of the folder are removed
    /// and the folder itself stays. A link found where the folder should be is removed as a link and never
    /// followed. This is the app's cleanup: the reader never calls it and never lists the folder.
    static func pruneWideArtwork(keeping urls: Set<URL>, inContainer container: URL) {
        let directory = wideArtworkDirectoryURL(inContainer: container)
        guard isRealDirectory(directory) else {
            if entryType(of: directory) == .typeSymbolicLink { try? FileManager.default.removeItem(atPath: directory.path) }
            return
        }
        let kept = Set(urls.map(\.lastPathComponent))
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where !kept.contains(name) {
            try? FileManager.default.removeItem(atPath: directory.appendingPathComponent(name, isDirectory: false).path)
        }
    }

    /// Move the wide folder of one container into another with only the files named in `urls`, and say whether it
    /// arrived. What the destination held is removed first. The move is one rename, so no picture is read or
    /// decoded. The two containers can be on different volumes, where a rename fails: then, as after any other
    /// failure, the folder is deleted. Whatever the answer, the source folder is gone.
    static func moveWideArtwork(keeping urls: Set<URL>, from source: URL, to destination: URL) -> Bool {
        clearWideArtworkCache(inContainer: destination)
        pruneWideArtwork(keeping: urls, inContainer: source)
        let old = wideArtworkDirectoryURL(inContainer: source)
        let new = wideArtworkDirectoryURL(inContainer: destination)
        let parent = storageDirectoryURL(inContainer: destination)
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        guard isRealDirectory(old), isRealDirectory(parent), rename(old.path, new.path) == 0 else {
            clearWideArtworkCache(inContainer: source)
            return false
        }
        return true
    }

    /// The wide files `content` names: the `wide` value of every row of both parts that is a file address. A folder
    /// pruned to these keeps exactly the files that content can show, so on a group other apps can read no backdrop
    /// outlives the titles it was stored for. A value that is not a file address names nothing. Nothing is read.
    static func wideArtworkNamed(by content: Content) -> Set<URL> {
        Set((content.items + content.recommended).compactMap { (item: Item) -> URL? in
            guard let wide = item.wide, let url = URL(string: wide), url.isFileURL else { return nil }
            return url
        })
    }

    /// What a path names on disk right now. The answer describes the entry itself, never the target of a
    /// link, and is read without the per-URL resource cache, so a check made after the disk changed sees the
    /// change.
    private static func entryType(of url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }

    /// True only for a real folder. A link put where a managed folder should be is not one, so nothing is
    /// read, stored or removed through it.
    private static func isRealDirectory(_ url: URL) -> Bool {
        entryType(of: url) == .typeDirectory
    }

    /// Whether `url` names an entry directly inside `directory`. The folder's real location is compared, so
    /// two spellings of one container path agree; the entry's own last component is not resolved.
    private static func isDirectChild(_ url: URL, of directory: URL) -> Bool {
        url.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath().path
            == directory.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Whether a row's `wide` value is an image this container's app stored: a file address with no host,
    /// query or fragment whose name ends in `.jpg` and which resolves, links followed, to a regular `.jpg`
    /// file directly inside the managed wide folder. A remote address, a file anywhere else, a temporary
    /// name, a missing file and a link that leaves the folder all fail. Exactly one path is examined.
    private static func acceptsWideArtwork(_ wide: String, wideDirectory: URL?) -> Bool {
        guard let directory = wideDirectory, let url = URL(string: wide), url.isFileURL,
              (url.host ?? "").isEmpty, url.query == nil, url.fragment == nil,
              url.pathExtension == wideArtworkExtension, isRealDirectory(directory) else { return false }
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        return resolved.pathExtension == wideArtworkExtension
            && isDirectChild(resolved, of: directory)
            && hasWideArtworkBytes(resolved)
    }

    static func hasWideArtworkBytes(_ file: URL) -> Bool {
        guard file.isFileURL, let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value else { return false }
        return size > 0 && size <= Int64(maxWideArtworkBytes)
    }

    // MARK: Read (extension side)

    /// The current snapshot's items, or [] when there is nothing to show: no container, no file yet,
    /// unreadable bytes, or a version we do not understand. Never throws, never traps. The extension
    /// turns [] into nil content, which is the system's cue to show the static Top Shelf image.
    static func read() -> [Item] {
        readResult().items
    }

    // The extension runs in another process. Leave one bounded, best-effort
    // diagnostic for the next visit to Settings. It is advisory only and
    // carries no owner, URL, item, count, invitation or credential.
    // Each word fits the receipt's 16-byte limit and has a distinct initial for tagged responses.
    enum ProviderOutput: String, CaseIterable, Sendable {
        case rows, spotlight, empty, unavailable, fileUnavailable, invalidSnapshot, noUsableTitles

        static func noContent(for status: ReadStatus) -> Self {
            switch status {
            case .empty: return .empty
            case .ready: return .noUsableTitles
            case .noContainer: return .unavailable
            case .unavailableFile: return .fileUnavailable
            case .invalidFile, .oversized, .rejectedBytes, .invalidPayload, .unsupportedVersion: return .invalidSnapshot
            }
        }
    }

    struct ProviderReceipt: Equatable, Sendable {
        let output: ProviderOutput
        let publicationID: PublicationID?

        /// This identifies a read of the current publication, never what tvOS actually showed.
        func matches(written: PublicationID?, read: PublicationID?) -> Bool {
            guard let publicationID else { return false }
            return publicationID == written && publicationID == read
        }
    }

    private static func providerReceipt(in container: URL) -> URL? {
        let directory = storageDirectoryURL(inContainer: container)
        guard isRealDirectory(container), isRealDirectory(directory.deletingLastPathComponent()),
              isRealDirectory(directory) else { return nil }
        return directory.appendingPathComponent("vortx-top-shelf-output-v1")
    }

    static func noteProviderOutput(_ output: ProviderOutput, publicationID: PublicationID? = nil,
                                   inContainer container: URL? = containerURL) {
        guard let container, let url = providerReceipt(in: container) else { return }
        if let type = entryType(of: url), type != .typeRegular { return }
        let text = publicationID.map { output.rawValue.prefix(1) + ":" + $0.rawValue } ?? output.rawValue
        try? Data(text.utf8).write(to: url, options: .atomic)
    }

    static func lastProviderOutput(inContainer container: URL? = containerURL, now: Date = Date()) -> ProviderOutput? {
        lastProviderReceipt(inContainer: container, now: now)?.output
    }

    static func lastProviderReceipt(inContainer container: URL? = containerURL, now: Date = Date()) -> ProviderReceipt? {
        guard let container, let url = providerReceipt(in: container),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let stamp = attributes[.modificationDate] as? Date,
              (0...86_400).contains(now.timeIntervalSince(stamp)),
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 17), data.count <= 16,
              let text = String(data: data, encoding: .utf8) else { return nil }
        if let output = ProviderOutput(rawValue: text) { return .init(output: output, publicationID: nil) }
        guard data.count == 16, text.dropFirst().first == ":",
              let output = ProviderOutput.allCases.first(where: { $0.rawValue.first == text.first }),
              let id = PublicationID(rawValue: String(text.dropFirst(2))) else { return nil }
        return .init(output: output, publicationID: id)
    }

    /// Fixed diagnostic vocabulary only: no paths, payload values or underlying error text.
    enum ReadStatus: String, Sendable {
        case noContainer, invalidFile, unavailableFile, oversized, rejectedBytes
        case invalidPayload, unsupportedVersion, empty, ready
    }

    struct ReadResult: Sendable {
        let status: ReadStatus
        let publicationID: PublicationID?
        /// The Continue Watching rows.
        let items: [Item]
        let recommended: [Item]
        let layout: Layout
        let labels: Labels?

        /// A result with no readable file has no recommended titles, the rows layout and no labels.
        init(status: ReadStatus, items: [Item], recommended: [Item] = [], layout: Layout = .rows,
             labels: Labels? = nil, publicationID: PublicationID? = nil) {
            self.publicationID = publicationID
            self.status = status
            self.items = items
            self.recommended = recommended
            self.layout = layout
            self.labels = labels
        }
    }

    /// The same single bounded read used by read(); not an additional diagnostic probe.
    static func readResult() -> ReadResult {
        guard let container = containerURL else { return .init(status: .noContainer, items: []) }
        return readResult(inContainer: container)
    }

    static func readResult(inContainer container: URL) -> ReadResult {
        readResult(from: snapshotFileURL(inContainer: container))
    }

    /// nil models an unavailable group without probing any real container in fixtures.
    static func readResult(from url: URL?) -> ReadResult {
        guard let url else { return .init(status: .noContainer, items: []) }
        let result = inspectPayload(from: url)
        guard let content = result.payload?.content else { return .init(status: result.status, items: []) }
        // Both managed folders sit beside the snapshot file, so a row can only name art of its own container.
        let storage = url.deletingLastPathComponent()
        let artwork = storage.appendingPathComponent(artworkDirectoryName, isDirectory: true)
        let wide = storage.appendingPathComponent(wideArtworkDirectoryName, isDirectory: true)
        // Both parts come from the same untrusted file, so a recommended row passes the same checks.
        let rows = uniqueRows(
            continueWatching: content.items.compactMap { displayable($0, artworkDirectory: artwork, wideDirectory: wide) },
            recommended: content.recommended.compactMap { displayable($0, artworkDirectory: artwork, wideDirectory: wide) })
        return .init(status: result.status, items: rows.continueWatching, recommended: rows.recommended,
                     layout: content.layout, labels: content.labels.map { displayLabels($0) },
                     publicationID: result.payload?.publicationID)
    }

    /// An explicit file seam keeps fixtures out of the real App Group. Invalid input is read-only:
    /// return no content without deleting, rewriting, normalizing or pruning any cache/history.
    static func read(from url: URL) -> [Item] {
        readResult(from: url).items
    }

    /// The snapshot file is untrusted input: under a signing service's shared group another app could have
    /// written it. A row is shown only when its action round-trips through the app's own link parser, and
    /// its progress satisfies TVServices' 0...1 contract. A row that passes is never dropped for anything
    /// else it carries; a field that fails its own check is removed alone:
    /// - the poster must be https or a file inside the managed artwork folder;
    /// - the wide image must be a regular `.jpg` file directly inside the managed wide folder;
    /// - a context label or a genre over its bound is removed, and a summary over its bound is cut to it.
    /// Reject malformed rows without repairing the shared cache.
    static func displayable(_ item: Item, artworkDirectory: URL?, wideDirectory: URL?) -> Item? {
        guard hasValidAction(type: item.type, id: item.id),
              item.progress.isFinite, (0...1).contains(item.progress) else { return nil }
        var shown = item
        if let poster = item.poster {
            let accepted: Bool
            if let url = URL(string: poster), url.scheme?.lowercased() == "https", url.host?.isEmpty == false {
                accepted = true
            } else if let url = URL(string: poster), url.isFileURL, let directory = artworkDirectory {
                let base = directory.standardizedFileURL.resolvingSymlinksInPath().path + "/"
                accepted = url.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(base)
            } else {
                accepted = false
            }
            if !accepted { shown = shown.replacingPoster(nil) }
        }
        if let wide = item.wide, !acceptsWideArtwork(wide, wideDirectory: wideDirectory) {
            shown = shown.replacingWide(nil)
        }
        if let context = item.context, context.unicodeScalars.count > maxContextScalars {
            shown = shown.replacingContext(nil)
        }
        if let summary = item.summary, summary.unicodeScalars.count > maxSummaryScalars {
            shown = shown.replacingSummary(clipped(summary, toScalars: maxSummaryScalars))
        }
        if let genre = item.genre, genre.unicodeScalars.count > maxGenreScalars {
            shown = shown.replacingGenre(nil)
        }
        return shown
    }

    /// The first `limit` Unicode scalars of a text, or the whole text when it is no longer than that.
    static func clipped(_ text: String, toScalars limit: Int) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.prefix(max(0, limit))))
    }

    /// The two section titles in English, shown for a file that carries no usable title of its own. The
    /// extension has no string catalog, so these literals are the only text it holds itself.
    static let fallbackLabels = Labels(continueWatching: "Continue Watching", recommended: "Recommended")

    /// The section titles to show for what a file carried: each title as written when it is not empty and
    /// within `maxLabelScalars`, otherwise its English literal. Missing labels give both literals.
    static func displayLabels(_ labels: Labels?) -> Labels {
        func title(_ written: String?, or literal: String) -> String {
            guard let written, !written.isEmpty, written.unicodeScalars.count <= maxLabelScalars else { return literal }
            return written
        }
        return Labels(continueWatching: title(labels?.continueWatching, or: fallbackLabels.continueWatching),
                      recommended: title(labels?.recommended, or: fallbackLabels.recommended))
    }

    /// Both parts with every row that repeats an earlier row's shelf identifier removed, Continue Watching
    /// rows first. The system requires each identifier to be unique among the items it is handed, so a
    /// recommended title that is also in progress is shown once, as the row the viewer can resume.
    private static func uniqueRows(continueWatching: [Item], recommended: [Item])
        -> (continueWatching: [Item], recommended: [Item]) {
        var seen = Set<String>()
        let first = continueWatching.filter { seen.insert($0.shelfIdentifier).inserted }
        let second = recommended.filter { seen.insert($0.shelfIdentifier).inserted }
        return (first, second)
    }

    // MARK: Presentation

    /// One ready title is enough to fill the screen. tvOS advances the carousel when more arrive.
    static let maxSpotlightItems = 12, minSpotlightItems = 1
    static let spotlightPerType = 5

    /// Which part of a publication a spotlight item came from. The extension gives the two kinds different
    /// buttons, and the app uses the same value to say which slots it stores wide art for.
    enum SpotlightKind: String, Sendable { case continueWatching, recommended }

    /// One slot of a spotlight: the row, and the part it came from.
    struct SpotlightEntry: Equatable, Sendable {
        let item: Item
        let kind: SpotlightKind
    }

    /// Give five movies and five shows first choice. A short category lends its unused slots
    /// to the other. Continue Watching always has at least two places if there are two items.
    static func spotlightOrder(continueWatching: [Item], recommended: [Item]) -> [SpotlightEntry] {
        let rows = uniqueRows(continueWatching: continueWatching, recommended: recommended)
        var counts: [String: Int] = [:]
        var selected: [Item] = []
        var extras: [Item] = []
        for item in rows.recommended.prefix(maxSpotlightPool) {
            guard item.type == "movie" || item.type == "series" else { continue }
            if counts[item.type, default: 0] < spotlightPerType {
                counts[item.type, default: 0] += 1
                selected.append(item)
            } else {
                extras.append(item)
            }
        }
        selected += extras.prefix(2 * spotlightPerType - selected.count)
        let continueCount = min(maxItems, maxSpotlightItems - selected.count)
        return rows.continueWatching.prefix(continueCount).map { SpotlightEntry(item: $0, kind: .continueWatching) }
            + selected.map { SpotlightEntry(item: $0, kind: .recommended) }
    }

    /// Warm the selected artwork before filling reserves within the same time budget.
    static func preparationOrder(continueWatching: [Item], recommended: [Item]) -> [SpotlightEntry] {
        let rows = uniqueRows(continueWatching: continueWatching, recommended: recommended)
        let first = spotlightOrder(continueWatching: rows.continueWatching, recommended: rows.recommended)
        var seen = Set(first.map(\.item.shelfIdentifier))
        let rest = rows.recommended.prefix(maxSpotlightPool).map { SpotlightEntry(item: $0, kind: .recommended) }
            + rows.continueWatching.prefix(maxItems).map { SpotlightEntry(item: $0, kind: .continueWatching) }
        return first + rest.filter { seen.insert($0.item.shelfIdentifier).inserted }
    }

    private static func rotate(_ items: [Item], by offset: Int) -> [Item] {
        guard !items.isEmpty else { return [] }
        let start = max(0, offset) % items.count
        return Array(items[start...] + items[..<start])
    }

    /// Mix resume cards through the carousel, starting with a new film or show when available.
    private static func mixed(_ items: [SpotlightEntry]) -> [SpotlightEntry] {
        let resume = items.filter { $0.kind == .continueWatching }
        let fresh = items.filter { $0.kind == .recommended }
        guard !fresh.isEmpty, !resume.isEmpty else { return items }
        var result: [SpotlightEntry] = []
        var index = 0
        for (i, entry) in fresh.enumerated() {
            result.append(entry)
            if index < resume.count, (i + 1) * (resume.count + 1) >= (index + 1) * fresh.count {
                result.append(resume[index])
                index += 1
            }
        }
        return result + resume.dropFirst(index)
    }

    /// What the extension shows for one read.
    enum Presentation: Equatable, Sendable {
        /// No shelf content: the system shows the app's static image.
        case none
        /// Up to two sections of posters, each at most eight titles, under these section titles.
        case rows(continueWatching: [Item], recommended: [Item], labels: Labels)
        /// A carousel of these items in this order. Every one has a wide image.
        case spotlight([SpotlightEntry])
    }

    /// The single place that decides between nothing, rows and a spotlight.
    ///
    /// - Nothing, when neither part has a row. Leftover files in the wide folder change nothing here.
    /// - A spotlight for the requested slots that have a usable backdrop. While every resume image is
    ///   missing, keep the resume posters visible instead of showing only recommendations.
    /// - Rows otherwise, with a section title that is missing or unusable replaced by its English literal.
    ///
    /// The decision is made from the rows of the result alone, with no clock, disk or stored setting, so the
    /// same result always gives the same answer. A `wide` value in a result from `readResult` has already
    /// been checked against the disk by `displayable`, which is what makes a non-nil value mean a stored image.
    static func presentation(for result: ReadResult, visit: Int? = nil) -> Presentation {
        let rows = uniqueRows(continueWatching: result.items, recommended: result.recommended)
        guard !rows.continueWatching.isEmpty || !rows.recommended.isEmpty else { return .none }
        if result.layout == .spotlight {
            let watching = rows.continueWatching.filter { $0.wide != nil }
            let ready = rows.recommended.filter { $0.wide != nil }
            let shown = spotlightOrder(continueWatching: rotate(watching, by: visit ?? 0),
                                       recommended: rotate(ready, by: visit ?? 0))
            let keepsResume = rows.continueWatching.isEmpty || shown.contains { $0.kind == .continueWatching }
            if keepsResume, shown.count >= minSpotlightItems {
                return .spotlight(visit == nil ? shown : mixed(shown))
            }
        }
        return .rows(continueWatching: Array(rows.continueWatching.prefix(maxItems)),
                     recommended: Array(rows.recommended.prefix(maxRecommended)),
                     labels: displayLabels(result.labels))
    }

    private static func readPayload(from url: URL) -> Payload? {
        inspectPayload(from: url).payload
    }

    private static func inspectPayload(from url: URL) -> (payload: Payload?, status: ReadStatus) {
        guard url.isFileURL else { return (nil, .invalidFile) }
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { return (nil, .invalidFile) }
            if let size = values.fileSize, size > maxSnapshotBytes { return (nil, .oversized) }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            // The existing collector deliberately conflates empty/I-O/sentinel failures. Report
            // that bounded rejection honestly; do not retry or perform a second filesystem read.
            guard let data = boundedSnapshotData(readChunk: { try handle.read(upToCount: $0) }) else {
                return (nil, .rejectedBytes)
            }
            guard let payload = try? decoder.decode(Payload.self, from: data) else {
                return (nil, .invalidPayload)
            }
            guard payload.version == currentVersion else { return (nil, .unsupportedVersion) }
            // Empty means both parts are empty: a shelf of recommended titles alone is content.
            let isEmpty = payload.items.isEmpty && (payload.recommended ?? []).isEmpty
            return (payload, isEmpty ? .empty : .ready)
        } catch {
            // Includes missing files, denied metadata/open and other filesystem errors.
            return (nil, .unavailableFile)
        }
    }

    /// FileHandle may return a short chunk before EOF. Keep reading within a single byte budget;
    /// one extra byte distinguishes an exact-limit file from an oversized file or stale size hint.
    /// JSONDecoder sees at most maxSnapshotBytes; only the byte reader may retain the sentinel byte.
    static func boundedSnapshotData(readChunk: (Int) throws -> Data?) -> Data? {
        var data = Data()
        do {
            while data.count <= maxSnapshotBytes {
                let requested = min(16 * 1024, maxSnapshotBytes + 1 - data.count)
                guard let chunk = try readChunk(requested), !chunk.isEmpty else { break }
                guard chunk.count <= requested else { return nil }
                data.append(chunk)
            }
            guard !data.isEmpty, data.count <= maxSnapshotBytes else { return nil }
            return data
        } catch {
            return nil
        }
    }

    // MARK: Write (app side)

    /// Replace the snapshot with `items` (capped at `maxItems`) and no recommended titles.
    ///
    /// Pass [] to CLEAR the shelf. Clearing has to be an explicit write rather than "stop writing":
    /// the file outlives the app, so a user who turns the feature off, signs out, or switches to a
    /// profile with no history must have the old row actively erased, not merely left un-refreshed.
    ///
    /// Silent no-op when the container is unavailable. Returns true when the shelf's content actually
    /// changed on disk, so the caller knows whether it is worth telling the system to re-read (that
    /// notification wakes the extension, so firing it on every unchanged Home refresh would be waste).
    @discardableResult
    static func write(_ items: [Item]) -> Bool {
        writeResult(items) == .written
    }

    enum WriteResult: String, Hashable, Sendable {
        case written, unchanged, noContainer, invalidDestination, encodingFailed, writeFailed
    }

    /// What one write did and what the file holds after it: for `written` and `unchanged`, the content now in the
    /// file, which an overflow can make smaller than the content asked for (no summaries, no recommended part, or
    /// compacted rows); nil for any other result, because the file still holds whatever it held before.
    struct WriteOutcome: Equatable, Sendable {
        let result: WriteResult
        let content: Content?
        let publicationID: PublicationID?

        init(result: WriteResult, content: Content?, publicationID: PublicationID? = nil) {
            self.result = result
            self.content = content
            self.publicationID = publicationID
        }
    }

    struct ContentNotification {
        private var didNotify = false

        /// An earlier request may have reached the extension before it could open the snapshot.
        /// Retry once on the next usable publication when leaving the app, never on every progress tick.
        mutating func prepareForHome(publicationID: PublicationID?, last: ProviderReceipt?) {
            guard let publicationID, let last, last.publicationID == publicationID,
                  last.output == .rows || last.output == .spotlight || last.output == .empty else {
                didNotify = false
                return
            }
        }

        mutating func shouldNotify(after result: WriteResult) -> Bool {
            // On the first usable publication, tvOS may still hold a display from before app launch
            // or an update, even when the retained snapshot already matches the current profile.
            guard result == .written || (result == .unchanged && !didNotify) else { return false }
            didNotify = true
            return true
        }
    }

    /// Outcomes come from the actual operation. The compatibility Bool remains true ONLY for
    /// a changed successful write; unchanged content is not diagnosed as a failure.
    ///
    /// The three item-array forms publish Continue Watching rows with an empty recommended part, the rows
    /// layout and no labels. They are the clear paths, so a clear can never leave recommended titles behind.
    static func writeResult(_ items: [Item]) -> WriteResult {
        writeResult(continueWatchingOnly(items))
    }

    static func writeResult(_ items: [Item], inContainer container: URL) -> WriteResult {
        writeResult(continueWatchingOnly(items), inContainer: container)
    }

    /// Replace the snapshot with one content: both parts, the layout and the labels.
    static func writeResult(_ content: Content) -> WriteResult {
        writeOutcome(content).result
    }

    /// The same write, reporting what the file holds after it.
    static func writeOutcome(_ content: Content) -> WriteOutcome {
        guard let container = containerURL else { return WriteOutcome(result: .noContainer, content: nil) }
        return writeOutcome(content, inContainer: container)
    }

    /// The app-side publication into one group container. The cache folder is created when the system has not
    /// made it yet; a failure there surfaces as the write's own `writeFailed`.
    static func writeResult(_ content: Content, inContainer container: URL) -> WriteResult {
        writeOutcome(content, inContainer: container).result
    }

    /// The same publication into one group container, reporting what the file holds after it.
    static func writeOutcome(_ content: Content, inContainer container: URL) -> WriteOutcome {
        try? FileManager.default.createDirectory(at: storageDirectoryURL(inContainer: container),
                                                 withIntermediateDirectories: true)
        let outcome = writeOutcome(content, to: snapshotFileURL(inContainer: container))
        // Not tied to the outcome. A clear can report `unchanged` (the cache folder already holds the empty
        // shelf after a downgrade and a second update) or fail in the cache folder, and neither may leave rows
        // behind at the root. Once the copy is gone this is two lookups of names that do not exist.
        removeEarlierRootCopy(inContainer: container)
        return outcome
    }

    /// Builds up to 0.5.7 published at the container root. A signer's group can be shared with other apps, so
    /// rows left there must not outlive the move. Exactly these two names are removed and nothing else.
    private static func removeEarlierRootCopy(inContainer container: URL) {
        try? FileManager.default.removeItem(at: container.appendingPathComponent(filename, isDirectory: false))
        try? FileManager.default.removeItem(at: container.appendingPathComponent(artworkDirectoryName, isDirectory: true))
    }

    /// Explicit destination is for the same cache contract and disposable fixtures, not account data.
    @discardableResult
    static func write(_ items: [Item], to url: URL) -> Bool {
        writeResult(items, to: url) == .written
    }

    static func writeResult(_ items: [Item], to url: URL) -> WriteResult {
        writeResult(continueWatchingOnly(items), to: url)
    }

    static func writeResult(_ content: Content, to url: URL) -> WriteResult {
        writeOutcome(content, to: url).result
    }

    /// The one write every form above ends in, reporting what the file holds after it.
    static func writeOutcome(_ content: Content, to url: URL) -> WriteOutcome {
        func failed(_ result: WriteResult) -> WriteOutcome { WriteOutcome(result: result, content: nil) }
        guard url.isFileURL else { return failed(.invalidDestination) }
        var bounded = Content(items: Array(content.items.prefix(maxItems)),
                              recommended: Array(content.recommended.prefix(recommendationLimit(for: content.layout))),
                              layout: content.layout, labels: content.labels)
        // Compare CONTENT, not the encoded bytes: `writtenAt` changes on every call, so comparing
        // payloads would always report a change and defeat the point of the check. The whole content is
        // compared: both parts, the layout and the labels.
        // A failed read is not evidence of an already-empty file: an explicit [] must still clear
        // a malformed/oversized prior publication on sign-out, profile change or feature-off.
        let previous = readPayload(from: url)
        if let previous, bounded == previous.content {
            return WriteOutcome(result: .unchanged, content: bounded, publicationID: previous.publicationID)
        }
        let writtenAt = Date()
        let publicationID = PublicationID()
        guard var data = try? encoder.encode(Payload(content: bounded, writtenAt: writtenAt, publicationID: publicationID)) else {
            return failed(.encodingFailed)
        }
        if data.count > maxSnapshotBytes {
            guard let fitted = fittingByteCeiling(bounded, writtenAt: writtenAt, publicationID: publicationID) else { return failed(.encodingFailed) }
            bounded = fitted.content
            if let previous, bounded == previous.content {
                return WriteOutcome(result: .unchanged, content: bounded, publicationID: previous.publicationID)
            }
            data = fitted.data
        }
        // Atomic: the extension can be reading this file in another process at any moment, and a
        // torn read would decode to nothing (harmless, but it would blank the shelf for a cycle).
        do { try data.write(to: url, options: .atomic) } catch { return failed(.writeFailed) }
        return WriteOutcome(result: .written, content: bounded, publicationID: publicationID)
    }

    /// The projection of an oversized content that fits `maxSnapshotBytes`, with its encoded bytes.
    ///
    /// This file is only the system's display cache, never saved history, so on overflow it gives up the least
    /// important parts first instead of writing bytes the extension must reject:
    /// 1. preview receipts, then every summary in both parts;
    /// 2. then the whole recommended part, because the Continue Watching rows are the older promise;
    /// 3. then the Continue Watching rows are compacted one by one (`Item.compacted`): art, genre and long
    ///    titles go, raw action identities and progress are never changed, and a row that still does not fit
    ///    is left out. This last form carries no layout and no labels, so it is always representable: at
    ///    worst it is a valid empty shelf, never a reason to keep a previous owner's rows on screen.
    /// Nil only when the encoder itself fails.
    private static func fittingByteCeiling(_ content: Content, writtenAt: Date,
                                           publicationID: PublicationID) -> (content: Content, data: Data)? {
        func encoded(_ candidate: Content) -> Data? {
            try? encoder.encode(Payload(content: candidate, writtenAt: writtenAt, publicationID: publicationID))
        }
        var stills = content
        if (content.items + content.recommended).contains(where: { $0.preview != nil }) {
            stills = Content(items: content.items.map { $0.replacingPreview(nil) },
                             recommended: content.recommended.map { $0.replacingPreview(nil) },
                             layout: content.layout, labels: content.labels)
            guard let bytes = encoded(stills) else { return nil }
            if bytes.count <= maxSnapshotBytes { return (stills, bytes) }
        }
        let withoutSummaries = Content(items: stills.items.map { $0.replacingSummary(nil) },
                                       recommended: stills.recommended.map { $0.replacingSummary(nil) },
                                       layout: content.layout, labels: content.labels)
        guard let first = encoded(withoutSummaries) else { return nil }
        if first.count <= maxSnapshotBytes { return (withoutSummaries, first) }

        let withoutRecommended = Content(items: withoutSummaries.items, recommended: [],
                                         layout: content.layout, labels: content.labels)
        guard let second = encoded(withoutRecommended) else { return nil }
        if second.count <= maxSnapshotBytes { return (withoutRecommended, second) }

        var compact: [Item] = []
        for item in content.items {
            let candidate = item.compacted(titleScalars: maxOverflowTitleScalars)
            guard let bytes = encoded(continueWatchingOnly(compact + [candidate])) else { return nil }
            guard bytes.count <= maxSnapshotBytes else { continue }
            compact.append(candidate)
        }
        let compacted = continueWatchingOnly(compact)
        guard let last = encoded(compacted), last.count <= maxSnapshotBytes else { return nil }
        return (compacted, last)
    }

    // MARK: Deep links

    /// The URL scheme the Top Shelf uses to hand a tap back to the app.
    ///
    /// Read from the bundle (Info.plist `VortXURLScheme`, substituted from the `VORTX_URL_SCHEME`
    /// build setting) rather than hardcoded, because VortX and VortX Lite are separate apps that can
    /// be installed side by side. Two apps registering the SAME scheme makes the OS's choice of
    /// handler undefined, so each target registers its own ("vortx" / "vortx-lite") and each reads
    /// back whatever it registered. The literal fallback keeps a target without the key working.
    static var urlScheme: String {
        let declared = Bundle.main.object(forInfoDictionaryKey: "VortXURLScheme") as? String
        let trimmed = (declared ?? "").trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "vortx" : trimmed
    }

    /// A parsed inbound deep link.
    enum Link: Equatable {
        /// Open a title's detail page.
        case open(type: String, id: String)
        /// Ask for a title's trailer. The link names the title and nothing else: what the app presents for
        /// it is the app's decision, taken when the link is handled.
        case trailer(type: String, id: String)
    }

    private static let openHost = "open", trailerHost = "trailer"

    /// `vortx://open?type=<movie|series>&id=<id>` for a title's detail page.
    static func openURL(type: String, id: String) -> URL? {
        linkURL(host: openHost, type: type, id: id)
    }

    /// `vortx://trailer?type=<movie|series>&id=<id>` for a title's trailer. It differs from an open link in
    /// its host alone, so both kinds are built and validated by the same code.
    static func trailerURL(type: String, id: String) -> URL? {
        linkURL(host: trailerHost, type: type, id: id)
    }

    private static func linkURL(host: String, type: String, id: String) -> URL? {
        var c = URLComponents()
        c.scheme = urlScheme
        c.host = host
        c.queryItems = [URLQueryItem(name: "type", value: type), URLQueryItem(name: "id", value: id)]
        return c.url
    }

    /// The app writer and extension reader require the same exact, routable title identity.
    static func hasValidAction(type: String, id: String) -> Bool {
        guard let link = openURL(type: type, id: id) else { return false }
        return parse(link) == .open(type: type, id: id)
    }

    /// Content types a link may address. A URL scheme is an OPEN door: any app on the device can send
    /// us one, so what arrives is untrusted input and is validated against what we actually emit
    /// rather than passed through. The shelf only ever carries movies and series, in progress or
    /// recommended, so nothing else is accepted and no third party can drive arbitrary engine lookups
    /// through our front door. Widen this deliberately if a later link type needs it.
    private static let allowedTypes: Set<String> = ["movie", "series"]

    /// Upper bound on an accepted id. Real ids are short ("tt0111161", "tmdb:1396", "kitsu:1:2"); this
    /// only exists so a hostile caller cannot hand us an unbounded string to carry around.
    private static let maxIDLength = 256

    /// Parse an inbound URL, or nil when it is not one of ours or does not validate.
    ///
    /// Checks the scheme (so an unrelated URL handed to `onOpenURL` is ignored), the host, that both
    /// query values are present, that the type is one we serve, and that the id is a sane length.
    /// Anything failing those is dropped rather than routed, so a malformed or hostile link can never
    /// open a blank or unexpected page. The hosts `open` and `trailer` pass through one validation, so
    /// neither kind of link accepts a type or an id the other refuses.
    static func parse(_ url: URL) -> Link? {
        guard url.scheme?.lowercased() == urlScheme.lowercased(),
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        // `uniquingKeysWith` rather than `uniqueKeysWithValues`: a caller can legally repeat a query
        // name, and the strict initializer TRAPS on a duplicate key. That would turn a hand-crafted
        // `vortx://open?id=a&id=b` into a crash, from an input any app on the device can send.
        let q = Dictionary((c.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        let type = (q["type"] ?? "").lowercased()
        let id = (q["id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowedTypes.contains(type), !id.isEmpty, id.count <= maxIDLength else { return nil }
        switch url.host?.lowercased() ?? "" {
        case openHost:
            return .open(type: type, id: id)
        case trailerHost:
            return .trailer(type: type, id: id)
        default:
            return nil
        }
    }

    // MARK: Coding

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
