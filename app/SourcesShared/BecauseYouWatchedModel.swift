import SwiftUI

/// A profile-local "Because you watched" rail.
///
/// The inputs are deliberately passed in by Home rather than read from the engine here. That keeps the
/// rail on the same privacy boundary as Top Picks: an overlay profile only ever contributes its own local
/// history/library, and an engine-backed profile only contributes the engine snapshot selected by Home.
/// Every identifier is resolved through the existing TMDB/Cinemeta path before recommendations are fetched;
/// an unknown catalog id is ignored instead of being guessed onto an unrelated title.
@MainActor
final class BecauseYouWatchedModel: ObservableObject {
    @Published private(set) var rail: CuratedCollection?
    /// True only when the inputs most recently accepted by `refresh` belong to the current history
    /// owner. Home uses this to keep Top Picks behind the same engine-account boundary.
    private(set) var historyInputReady = false

    private static let maxSeeds = 4
    private static let maxItems = 20

    /// `lastSignature` describes the rail currently on screen. `inFlightSignature` prevents repeated Home
    /// body emissions from starting another bounded fetch while the same request is still resolving.
    private var lastSignature: String?
    private var inFlightSignature: String?
    private var loadTask: Task<Void, Never>?
    private var requestGeneration: UInt64 = 0
    private var activeProfileID: UUID?
    /// The profile UUID is not sufficient to identify the history owner: a signed-in account, local
    /// history slot, or engine principal can change while the selected profile remains the same.
    private var activeOwnerKey: String?
    private var currentPermit: HomeTaste.Permit?
    /// Foundation-only owner/revision admission keeps account-boundary correctness independent from
    /// SwiftUI and gives delayed recommendation work one reusable completion fence.
    private var historyAdmission = BecauseYouWatchedHistoryAdmission()

    /// Recompute from the active profile's recent watch/library titles. Calls are cheap when the exact
    /// relevant inputs are unchanged, but a watch-progress or watched-count mutation changes the signature.
    func refresh(
        profileID: UUID?,
        cw: [CoreCWItem],
        library: [CoreCWItem],
        ownerKey: String = "",
        usesEngineHistory: Bool = true,
        activeKeychainAccount: String? = nil,
        historySnapshot: BecauseYouWatchedHistoryPolicy.Snapshot? = nil,
    ) {
        let ownerChanged = activeProfileID != profileID || activeOwnerKey != ownerKey

        if ownerChanged {
            retireRecommendationWork()
            activeProfileID = profileID
            activeOwnerKey = ownerKey
        }

        let admission = historyAdmission.evaluate(
            usesEngineHistory: usesEngineHistory,
            activeProfileID: profileID,
            activeKeychainAccount: activeKeychainAccount ?? "",
            ownerKey: ownerKey,
            snapshot: historySnapshot
        )
        historyInputReady = historyAdmission.isReady
        guard admission == .overlay || admission == .readyEngine else {
            // Keep the owner identity/baseline in the production admission latch. The model-level work
            // is retired synchronously, so an older recommendation completion cannot restore the rail
            // while this owner is waiting for a settled history receipt.
            retireRecommendationWork()
            activeProfileID = profileID
            activeOwnerKey = ownerKey
            historyInputReady = false
            return
        }

        guard let permit = HomeTaste.shared.permit(.becauseYouWatched, profile: profileID) else {
            retireRecommendationWork()
            return
        }
        let signature = ownerKey + "|" + (profileID?.uuidString ?? "main") + "|" +
            Self.seedSignature(cw: cw, library: library)
        if currentPermit != permit || (lastSignature != nil && lastSignature != signature) {
            retireRecommendationWork()
        }
        currentPermit = permit
        let seeds = Self.eligibleSeeds(cw: cw, library: library)

        if !ownerChanged, signature == lastSignature, rail != nil {
            activeProfileID = profileID
            return
        }
        if !ownerChanged, signature == inFlightSignature { return }

        requestGeneration &+= 1
        let generation = requestGeneration
        let admissionGeneration = historyAdmission.generation
        loadTask?.cancel()
        inFlightSignature = signature

        // Never display the previous owner's personalized row during a profile/account boundary. A
        // same-owner retry may retain an existing rail until a non-empty replacement is ready.
        if ownerChanged {
            rail = nil
            lastSignature = nil
        }
        activeProfileID = profileID
        activeOwnerKey = ownerKey

        guard !seeds.isEmpty else {
            inFlightSignature = nil
            rail = nil
            lastSignature = nil
            return
        }

        // Exclude everything the active profile already owns. Temporary and removed engine entries are not
        // valid ownership evidence and are ignored on both the seed and exclusion paths.
        let owned = Set((cw + library)
            .filter { !$0.id.isEmpty && $0.removed != true && $0.temp != true }
            .map { $0.type + ":" + $0.id })
        loadTask = Task { [seeds, owned, signature, generation, admissionGeneration, profileID, ownerKey] in
            let built = await Self.build(seeds: seeds, owned: owned, permit: permit)
            guard self.requestGeneration == generation else { return }
            self.inFlightSignature = nil
            self.loadTask = nil
            guard !Task.isCancelled, permit.current(),
                  self.historyAdmission.isCurrent(admissionGeneration) else { return }
            guard let built else {
                // A transient network/provider failure must not replace a valid rail with an error/empty
                // result. The next input mutation retries because the successful signature was not saved.
                self.lastSignature = nil
                return
            }

            // If the response has the same card ids but a provider omitted artwork this time, preserve an
            // already-valid poster from the previous rail. A newer, non-empty response still wins by id and
            // order; this only prevents a late sparse artwork response from blanking a useful card.
            self.rail = Self.preservingArtwork(in: built, from: self.rail)
            self.lastSignature = signature
            self.activeProfileID = profileID
            self.activeOwnerKey = ownerKey
        }
    }

    func currentRail(profileID: UUID?, ownerKey: String) -> CuratedCollection? {
        guard activeProfileID == profileID, activeOwnerKey == ownerKey, historyInputReady,
              currentPermit?.current() == true else { return nil }
        return rail
    }

    /// Clear when the profile signs out or switches to one with no eligible history.
    func clear() {
        retireRecommendationWork()
        activeProfileID = nil
        activeOwnerKey = nil
        historyAdmission.reset()
        historyInputReady = false
        rail = nil
        lastSignature = nil
    }

    /// Retire visible recommendation work while Home has selected an engine profile whose account
    /// binding is still unsettled. This is intentionally different from `clear()`: the production
    /// history latch retains its owner/revision boundary so the first exact current-owner receipt can
    /// restore admission even when no later unrelated engine event is emitted.
    func retireForUnsettledHistory(
        profileID: UUID?,
        ownerKey: String,
        historySnapshot: BecauseYouWatchedHistoryPolicy.Snapshot?
    ) {
        retireRecommendationWork()
        historyAdmission.retireForUnsettledHistory(ownerKey: ownerKey, snapshot: historySnapshot)
        activeProfileID = profileID
        activeOwnerKey = ownerKey
        historyInputReady = false
        rail = nil
        lastSignature = nil
    }

    private func retireRecommendationWork() {
        currentPermit = nil
        requestGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        inFlightSignature = nil
        rail = nil
        lastSignature = nil
    }

    // MARK: - Recommendation seeds

    /// A recent-watch seed: the original catalog id/type/name. The id is resolved immediately before the
    /// recommendation request, so callers do not need to fabricate replacement identifiers.
    struct Seed {
        let id: String
        let type: String
        let name: String
    }

    /// Pick up to `maxSeeds` eligible seeds newest-first: Continue Watching first (freshest intent), then
    /// library. A seed needs actual watch evidence (resume progress, watched count, or watched flag), cannot
    /// be temporary/removed, and must use one of the identifier shapes the existing resolver understands.
    static func eligibleSeeds(cw: [CoreCWItem], library: [CoreCWItem]) -> [Seed] {
        var seen = Set<String>()
        return (cw + library)
            .filter { item in
                (item.type == "movie" || item.type == "series") && !item.id.isEmpty && item.removed != true && item.temp != true &&
                    hasWatchEvidence(item) && supportsResolution(item.id)
            }
            .filter { seen.insert($0.type + ":" + $0.id).inserted }
            .prefix(maxSeeds)
            .map { Seed(id: $0.id, type: $0.type, name: $0.name) }
    }

    /// A stable, profile-independent signature for recommendation-relevant local state. Include ownership
    /// ids so a library mutation removes a newly-owned recommendation, and include watch state so a resume or
    /// watched mutation can promote/reseed without relying on a coarse first-id observer.
    static func seedSignature(cw: [CoreCWItem], library: [CoreCWItem]) -> String {
        let history = cw + library
        let seeds = eligibleSeeds(cw: cw, library: library)
            .map { "\($0.type):\($0.id):\($0.name)" }
            .joined(separator: ",")
        let owned = history
            .filter { !$0.id.isEmpty && $0.removed != true && $0.temp != true }
            .map { $0.type + ":" + $0.id }
            .sorted()
            .joined(separator: ",")
        let watchState = history
            .filter { !$0.id.isEmpty && $0.removed != true && $0.temp != true }
            .map(watchFingerprint)
            .sorted()
            .joined(separator: ",")
        return "seeds=\(seeds)|owned=\(owned)|watch=\(watchState)"
    }

    /// Bounded Home observer key for overlay history (the profile store caps this collection at 30). It
    /// includes progress and watched counters, not just ids, so an interior watch mutation refreshes the rail.
    static func observationSignature(items: [CoreCWItem]) -> String {
        items.map(watchFingerprint).joined(separator: "\u{1}")
    }

    /// Build the non-secret ownership key used by Apple Home call sites. `StremioAccount` intentionally
    /// does not republish `isSignedIn` for a true-to-true replacement, so its published email assignment
    /// is included as a stable identity hint until the engine's settled uid/binding is available. A nil
    /// principal with a numeric authority generation is the explicit local-owner mode; unresolved remote
    /// history keeps both values absent. No auth
    /// token or credential material belongs in this key.
    static func recommendationOwnerKey(
        profileKeychainAccount: String,
        isSignedIn: Bool,
        usesEngineHistory: Bool,
        accountEmail: String?,
        principal: String?,
        authorityGeneration: UInt64?,
        credentialBoundaryGeneration: UInt64 = 0
    ) -> String {
        let email = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "-"
        let principal = principal?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "-"
        let generation = authorityGeneration.map(String.init) ?? "-"
        return [profileKeychainAccount, String(isSignedIn), String(usesEngineHistory), email,
                principal, generation, String(credentialBoundaryGeneration)].joined(separator: "|")
    }

    /// Resolve the bounded seed set, fetch each supported seed in parallel, then round-robin merge the
    /// recommendation buckets. Results are stable by seed order, deduplicated, owned/self-filtered, and capped.
    private static func build(seeds: [Seed], owned: Set<String>, permit: HomeTaste.Permit) async -> CuratedCollection? {
        let resolved: [(seed: Seed, imdbID: String)] = await withTaskGroup(
            of: (Int, (Seed, String)?).self
        ) { group in
            for (index, seed) in seeds.enumerated() {
                group.addTask {
                    guard !Task.isCancelled, await permit.current(),
                          let imdbID = await TMDBClient.imdbID(forCatalogID: seed.id, type: seed.type,
                                                              recommendation: { permit.current() }),
                          HomeProjection.identity(type: seed.type, id: imdbID) != nil else {
                        return (index, nil)
                    }
                    return (index, (seed, imdbID))
                }
            }
            var ordered = [(Seed, String)?](repeating: nil, count: seeds.count)
            for await (index, item) in group { ordered[index] = item }
            return ordered.compactMap { $0 }.map { (seed: $0.0, imdbID: $0.1) }
        }
        guard !resolved.isEmpty, !Task.isCancelled, permit.current() else { return nil }

        let perSeed: [[MetaPreview]] = await withTaskGroup(of: (Int, [MetaPreview]).self) { group in
            for (index, entry) in resolved.enumerated() {
                group.addTask {
                    (index, await AddonClient.tmdbSimilar(type: entry.seed.type, imdbID: entry.imdbID, current: { permit.current() }))
                }
            }
            var buckets = [[MetaPreview]](repeating: [], count: resolved.count)
            for await (index, recs) in group { buckets[index] = recs }
            return buckets
        }

        let seedIDs = Set(resolved.map { $0.seed.type + ":" + $0.imdbID })
        var merged: [MetaPreview] = []
        var added = Set<String>()
        var primary: Seed?
        let maxDepth = perSeed.map(\.count).max() ?? 0
        outer: for depth in 0..<maxDepth {
            for (index, bucket) in perSeed.enumerated() where depth < bucket.count {
                let preview = bucket[depth]
                guard let identity = HomeProjection.identity(type: preview.type, id: preview.id),
                      !owned.contains(identity), !seedIDs.contains(identity),
                      added.insert(identity).inserted else { continue }
                if primary == nil { primary = resolved[index].seed }
                merged.append(preview)
                if merged.count >= maxItems { break outer }
            }
        }
        guard !merged.isEmpty, let primary else { return nil }

        let title = String(localized: "Because you watched \(primary.name)")
        return CuratedCollection(
            id: "becauseYouWatched.\(primary.id)",
            title: title,
            items: merged,
        )
    }

    private static func hasWatchEvidence(_ item: CoreCWItem) -> Bool {
        item.progress > 0 || item.isWatched || item.state.flaggedWatched > 0
    }

    private static func supportsResolution(_ id: String) -> Bool {
        switch DetailMetaRecoveryPolicy.catalogIDShape(id) {
        case .imdb, .tmdb, .tvdb, .kitsu:
            return true
        case .unsupported:
            return false
        }
    }

    private static func watchFingerprint(_ item: CoreCWItem) -> String {
        "\(item.type):\(item.id):\(item.progress):\(item.state.lastWatched ?? ""):\(item.state.flaggedWatched):\(item.state.timesWatched)"
    }

    private static func preservingArtwork(
        in newRail: CuratedCollection,
        from previous: CuratedCollection?
    ) -> CuratedCollection {
        guard let previous else { return newRail }
        let oldByID = Dictionary(uniqueKeysWithValues: previous.items.map { ($0.type + ":" + $0.id, $0) })
        let items = newRail.items.map { item -> MetaPreview in
            guard item.poster == nil, let old = oldByID[item.type + ":" + item.id], old.poster != nil else { return item }
            return MetaPreview(
                id: item.id,
                type: item.type,
                name: item.name,
                poster: old.poster,
                posterShape: item.posterShape ?? old.posterShape,
                popularity: item.popularity ?? old.popularity,
            )
        }
        return CuratedCollection(id: newRail.id, title: newRail.title, items: items)
    }
}
