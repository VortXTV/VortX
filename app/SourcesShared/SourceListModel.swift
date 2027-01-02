import Foundation
import Combine

/// Compare only unambiguous, provider-confirmed single videos from the visible list.
/// A pack hit or an add-on claim cannot stand in for an individual file.
private enum SourceCacheObservation {
    static func rows(_ groups: [CoreStreamSourceGroup], hits: [String: (service: DebridService, files: [DebridFile])],
                     episode: DebridEpisode?) -> [(String, Int)]? {
        var rows: [(String, Int)] = []
        var remaining = 4096
        for group in groups {
            guard group.streams.count <= remaining else { return nil }
            remaining -= group.streams.count
            for row in group.streams where row.isTorrent && row.url == nil && row.fileIdx == nil && !row.isYouTubeTrailer {
                guard let value = row.infoHash, value.utf8.count == 40, value.utf8.allSatisfy({
                    (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
                }) else { continue }
                let hash = value.lowercased()
                guard let hit = hits[hash], hit.service == .torBox, hit.files.count == 1,
                      let file = hit.files.first, file.name.utf8.count <= 1024, file.shortName.utf8.count <= 1024,
                      DebridResolve.verifiedFile(hit.files, episode: episode) != nil else { continue }
                let height = StreamRanking.knownResolution(file.shortName.isEmpty ? file.name : file.shortName) ?? 0
                rows.append((hash, height == 4000 ? 2160 : height))
            }
        }
        return rows
    }
}

/// Owns a detail screen's ENTIRE source-list pipeline off the SwiftUI render path:
/// snapshot -> merge (TorBox search + Singularity) -> tombstone subtraction -> direct-links filter ->
/// StreamRanking, all coalesced and run OFF the main thread, publishing ONE immutable ranked result
/// per real change.
///
/// WHY: the detail bodies used to re-assemble the whole list inside `body` (streamGroups rebuild +
/// two merges + an O(N) signature string over every stream) on EVERY CoreBridge @Published bump, and
/// `revision` bumps 6-7x/sec while sources load. On a 1200+ stream title that saturated the main
/// thread (Mac force-quit, dead keyboard nav, beachball; the earlier DetailRankMemo cached only the
/// rank and deliberately left the assembly outside). This model inverts the flow:
///
///  1. O(1) EPOCH SIGNATURE: a tuple of monotonic epochs (CoreBridge.streamsEpoch, which bumps only
///     when the coalescer saw the ready-stream set really change, plus the TorBox / Singularity
///     source epochs) and one Hasher fold of the small ranking inputs. Comparing signatures is a few
///     Int compares, zero allocation, instead of joining a string over 1256 streams.
///  2. 250 ms TRAILING COALESCER: a Combine throttle (latest: true) over the epoch publishers, so a
///     burst of engine events during source loading produces at most ~4 rebuilds/sec and the LAST
///     event of a burst always lands. It subscribes to the specific publishers, never to
///     CoreBridge.objectWillChange.
///  3. OFF-MAIN ASSEMBLY, PUBLISH ONCE: on a coalesced signature change it snapshots the immutable
///     inputs on the main actor, hops to a detached task for merge + tombstone subtraction + rank
///     (StreamRanking is pure and lock-protected), and publishes ONE `[CoreStreamSourceGroup]` (+
///     `best`) back on the main actor. A generation counter discards a stale completion superseded
///     mid-flight. Steady-state main-thread cost for the UI is an Equatable array check.
///
/// One instance per detail screen (`@StateObject`). The source-list section consumes ONLY
/// `groups` / `best`; it must not derive the list from CoreBridge inside `body` anymore.
@MainActor
final class SourceListModel: ObservableObject, SourceIndexLifecycleParticipant {

    // MARK: Published output (the ONLY thing the source-list UI observes)

    /// The assembled, filtered, ranked source groups, ready to render. Replaced atomically per rebuild,
    /// so an unchanged list is the SAME array instance and `==` on it is a buffer-identity fast path.
    @Published private var publishedGroups: [CoreStreamSourceGroup] = []
    /// The ranked best playable stream (continuity-aware), the Watch-Now pick.
    @Published private var publishedBest: CoreStream?
    private(set) var sourceReasons: SourceExplanations?
    /// Resolution-tier labels present in the ranked list (["4K","1080p",...]); the Quality picker's first level.
    /// Computed once per off-main rebuild so the detail bodies stop re-ranking on every body eval.
    @Published private var publishedTiers: [String] = []
    /// Best playable stream per resolution label (forward-compat: the player's resolution dropdown).
    /// Published with the tiers when scoring finishes, using the same snapshot as the rows.
    @Published private var publishedResolutionOptions: [(label: String, stream: CoreStream)] = []
    /// Published in the same main-actor transaction as the ranked rows it describes. Auto-pick reads this
    /// receipt instead of independently polling one subset of contributors.
    @Published private var publishedSettlement: SourceSettlementDecision = .waiting
    let selectionUpdates = SourceSelectionUpdates()
    /// Session-scoped audio-language filter (ISO codes) chosen in the pre-play picker. Non-nil overrides the
    /// persisted `TrackPreferences.audioLanguages` for RANKING only (the profile preference is never mutated).
    /// Setting it changes `inputsHash`, which retriggers the detached rank with the override installed as a
    /// task-local. nil = profile preference.
    @Published var sessionAudioLanguages: [String]? = nil
    /// Transient list projection only. It never changes ranking, best, settlement or playback receipts.
    @Published var nzbOrder = NZBDisplayOrder.original { didSet { orderedIndexerRows = nil } }
    @Published private var quickFilterSession = SourceQuickFilterPolicy.Session() {
        didSet { orderedIndexerRows = nil }
    }
    private var orderedIndexerRows: [SourceQuickFilterPolicy.Group]?
    private var quickFilterWork: Task<Void, Never>?
    var preparingQuickFilters: Bool { quickFilterSession.isPreparing }
    private var quickFilterIdentity: OutputIdentity?
    private var waitingExpiryTask: Task<Void, Never>?
    private var quickFilterProfileID: UUID?
    private var quickFilterCacheCapture: CredentialScopeRegistry.Capture?
    var quickFilters: SourceQuickFilterPolicy.Selection { quickFilterSession.selection }
    /// Unfiltered installation IDs, so a search never changes the add-on tabs or their totals.
    var sourceAddonIDs: [String] { quickFilterSession.index.groups.map(\.id) }

    var quickFilterGroups: [SourceQuickFilterPolicy.Group] {
        let groups = quickFilterSession.displayed(
            scopeIsCurrent: publishedIdentity == outputIdentity(for: context) && quickFilterIdentity == publishedIdentity,
            cacheIsCurrent: quickFilterCacheCapture.map { CredentialScopeRegistry.shared.isCurrent($0) } == true)
        return applyingIndexerOrder(to: groups)
    }

    func setManualBest(_ enabled: Bool) {
        guard quickFilterSession.manualBest != enabled else { return }
        quickFilterSession.manualBest = enabled
        projectQuickFilters()
    }

    func setQuickFilters(_ selection: SourceQuickFilterPolicy.Selection) {
        let chipsChanged = selection.pills != quickFilterSession.selection.pills
        let snapshot = debridCache?.confirmedCacheSnapshot
        quickFilterCacheCapture = snapshot?.capture
        quickFilterSession.select(selection, cachedHashes: snapshot?.hashes ?? [], cachedUsenetURLs: snapshot?.usenetURLs ?? [])
        prepareQuickFiltersIfNeeded()
        // Remember filters (off by default): the chips, never the search, for this profile on this device.
        // Typing in the search changes no chip, so it writes nothing.
        if chipsChanged { SourceQuickFilterMemory.remember(selection, profile: quickFilterProfileID) }
    }

    private func projectQuickFilters() {
        let snapshot = debridCache?.confirmedCacheSnapshot
        quickFilterCacheCapture = snapshot?.capture
        quickFilterSession.refresh(cachedHashes: snapshot?.hashes ?? [], cachedUsenetURLs: snapshot?.usenetURLs ?? [])
        prepareQuickFiltersIfNeeded()
    }

    private func installQuickFilterIndex(_ index: SourceQuickFilterPolicy.Index) {
        let identity = outputIdentity(for: context)
        let profileID = ProfileStore.shared.activeID
        let snapshot = debridCache?.confirmedCacheSnapshot
        let reset = quickFilterIdentity != identity || quickFilterProfileID != profileID
            || quickFilterCacheCapture != snapshot?.capture
        quickFilterIdentity = identity
        quickFilterProfileID = profileID
        quickFilterCacheCapture = snapshot?.capture
        // A new title, profile or account scope starts from the remembered chips when Remember filters is
        // on, otherwise from none. The search always starts empty.
        let restoring = reset ? SourceQuickFilterMemory.restored(profile: profileID) : .init()
        quickFilterWork?.cancel()
        quickFilterWork = nil
        let now = Date()
        quickFilterSession.install(index, resetSelection: reset, restoring: restoring,
            cachedHashes: snapshot?.hashes ?? [], cachedUsenetURLs: snapshot?.usenetURLs ?? [])
        scheduleWaitingExpiry(after: now)
        prepareQuickFiltersIfNeeded()
    }

    // One wake-up per response batch. Expiry only reprojects this list, even after the
    // device sleeps. It never schedules a fetch, changes the ranked play choice or writes settings.
    private func scheduleWaitingExpiry(after now: Date) {
        waitingExpiryTask?.cancel()
        waitingExpiryTask = nil
        guard let expiry = quickFilterSession.index.nextWaitingExpiry(now: now) else { return }
        waitingExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self, self.quickFilterIdentity == self.publishedIdentity,
                  self.quickFilterIdentity == self.outputIdentity(for: self.context),
                  self.quickFilterProfileID == ProfileStore.shared.activeID,
                  self.quickFilterCacheCapture == self.debridCache?.confirmedCacheSnapshot.capture else { return }
            let now = Date()
            self.projectQuickFilters()
            self.scheduleWaitingExpiry(after: now)
        }
    }

    /// A first chip or typed search may arrive while the same title is still gathering
    /// sources. Share one scan across keystrokes, then project the latest choice and proof.
    private func prepareQuickFiltersIfNeeded() {
        guard preparingQuickFilters, !quickFilterSession.awaitingRefresh else {
            quickFilterWork?.cancel()
            quickFilterWork = nil
            return
        }
        guard quickFilterWork == nil else { return }
        let input = quickFilterSession.index
        let selection = quickFilters
        // Cache publication may update the session's capture while this job is in flight.
        let capture = quickFilterCacheCapture
        quickFilterWork = Task.detached(priority: .userInitiated) { [weak self] in
            guard let prepared = input.prepared(for: selection, reportedTags: StreamRanking.flavorTags) else { return }
            await self?.finishQuickFilters(prepared, from: input, capture: capture)
        }
    }

    private func finishQuickFilters(_ prepared: SourceQuickFilterPolicy.Index, from input: SourceQuickFilterPolicy.Index,
                                    capture: CredentialScopeRegistry.Capture?) {
        guard !Task.isCancelled, input.matches(quickFilterSession.index) else { return }
        quickFilterWork = nil
        let snapshot = debridCache?.confirmedCacheSnapshot
        guard quickFilterIdentity == publishedIdentity, publishedIdentity == outputIdentity(for: context),
              quickFilterProfileID == ProfileStore.shared.activeID,
              capture == quickFilterCacheCapture, capture == snapshot?.capture else {
            retireQuickFilters(preservingOrder: true)
            return
        }
        quickFilterSession.install(prepared, resetSelection: false,
            cachedHashes: snapshot?.hashes ?? [], cachedUsenetURLs: snapshot?.usenetURLs ?? [])
        // A search can start during a chip scan. Build only its missing words in that case.
        prepareQuickFiltersIfNeeded()
    }

    private func retireQuickFilters(preservingOrder: Bool = false) {
        waitingExpiryTask?.cancel()
        waitingExpiryTask = nil
        quickFilterWork?.cancel()
        quickFilterWork = nil
        quickFilterSession.invalidate(preservingOrder: preservingOrder)
        quickFilterIdentity = nil
        quickFilterProfileID = nil
        quickFilterCacheCapture = nil
    }

    deinit {
        rankWork?.cancel()
        qualityWork?.cancel()
        quickFilterWork?.cancel()
        waitingExpiryTask?.cancel()
    }

    var groups: [CoreStreamSourceGroup] {
        publishedIdentity == outputIdentity(for: context) ? publishedGroups : []
    }
    var best: CoreStream? {
        publishedIdentity == outputIdentity(for: context) ? publishedBest : nil
    }
    var tiers: [String] {
        publishedIdentity == outputIdentity(for: context) ? publishedTiers : []
    }
    var resolutionOptions: [(label: String, stream: CoreStream)] {
        publishedIdentity == outputIdentity(for: context) ? publishedResolutionOptions : []
    }
    var settlement: SourceSettlementDecision {
        publishedIdentity == outputIdentity(for: context) ? publishedSettlement : .waiting
    }
    var isSettled: Bool { settlement.isSettled }

    /// Score the first add-on-ordered menu after Watch is available. This task cannot publish a
    /// selection or change settlement. Every rebuild, re-find and page retirement cancels it.
    private func prepareQualityMenu(tiers: [String],
                                    options: @escaping @Sendable () -> [(label: String, stream: CoreStream)],
                                    current: @escaping @MainActor @Sendable () -> Bool) {
        let gen = generation
        guard let signature = publishedSignature else { return }
        qualityWork = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            let choices = options()
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard !Task.isCancelled, let self, generation == gen,
                      publishedSignature == signature, pendingSignature == nil else { return }
                qualityWork = nil
                guard current() else {
                    // Inputs can change and revert before the coalesced rebuild. Even an identical
                    // signature needs another pass when this batch never received its menu.
                    publishedSignature = nil
                    trigger.send()
                    return
                }
                publishedResolutionOptions = choices
                publishedTiers = tiers
            }
        }
    }

    // BEGIN RANDOM PLAY SOURCE RECEIPT
    struct PlaybackReceipt: Equatable {
        fileprivate let generation: Int
        fileprivate let signature: Signature
    }

    /// The existing complete-set publication, not merely a non-empty list. Fresh epochs also reject
    /// a contributor change BEFORE the trailing coalescer has rebuilt/published another list.
    func playbackReceipt(pin: ResolvedPin?) -> PlaybackReceipt? {
        guard isSettled, pendingSignature == nil, let signature = publishedSignature,
              signature == currentPlaybackSignature(context: livePlaybackContext(pin: pin)) else { return nil }
        return PlaybackReceipt(generation: generation, signature: signature)
    }

    func playbackReceiptIsCurrent(_ receipt: PlaybackReceipt, pin: ResolvedPin?) -> Bool {
        playbackReceipt(pin: pin) == receipt
    }

    private func livePlaybackContext(pin: ResolvedPin?) -> Context {
        var current = context
        current.pin = pin
        current.prefsSignature = SourcePreferences.shared.rankingSignature
        current.sessionAudioLanguages = sessionAudioLanguages
        current.isKids = ProfileStore.activeIsKids()
        current.directLinksOnly = PlaybackSettings.directLinksOnly
        current.disabledAddons = ProfileStore.activeDisabledAddons()
        current.titleMatchThreshold = SourcePreferences.shared.titleMatchThreshold
        return current
    }

    private func currentPlaybackSignature(context ctx: Context, inputHashes: Set<String>? = nil) -> Signature? {
        guard let core, let torbox, let singularity, let mediaServers, let debridCache else { return nil }
        let cachedHashes = inputHashes ?? debridCache.cachedHashes
        let tombstones: Set<String> = core.usesNativeProfileState ? [] : AddonTombstones.all()
        let sticky: (addon: String?, bingeGroup: String?)? = ctx.streamId != nil && !ctx.metaId.isEmpty
            ? SeriesSourceSticky.preference(for: ctx.metaId) : nil
        // O(1)-ish signature: three epochs + one fold of the small inputs. No per-stream work.
        var hasher = Hasher()
        hasher.combine(ctx.metaId)
        hasher.combine(LiveStationPrivacy.shared.revision)
        hasher.combine(ctx.streamId)
        hasher.combine(ctx.auxiliaryTarget)
        hasher.combine(ctx.mediaServerTarget)
        hasher.combine(ctx.continuity)
        hasher.combine(String(describing: ctx.pin))
        hasher.combine(ctx.prefsSignature)
        hasher.combine(ctx.sessionAudioLanguages)
        hasher.combine(ctx.isKids)
        hasher.combine(ctx.directLinksOnly)
        hasher.combine(ctx.disabledAddons)
        hasher.combine(ctx.titleMatch)
        hasher.combine(ctx.titleMatchThreshold)
        hasher.combine(cachedHashes)
        hasher.combine(tombstones)
        // A pick made in the player changes the rank without changing any epoch, so it has to be in the
        // signature or the list would keep serving the pre-pick order until something else moved.
        hasher.combine(sticky?.addon)
        hasher.combine(sticky?.bingeGroup)
        // A remembered usenet release (dead or played) re-orders and re-labels rows without moving any epoch.
        hasher.combine(UsenetReleaseMemory.shared.revision)
        // A failure or expiry for another title must not invalidate an in-flight playback receipt.
        let refusals = UsenetIndexerRefusals.shared.snapshot(for: core.indexerRefusalScope(for: ctx.metaId))
        let signature = Signature(streamsEpoch: core.streamsEpoch,
                                  torboxEpoch: torbox.epoch,
                                  searchOwner: torbox.currentOwnerToken,
                                  singularityEpoch: singularity.epoch,
                                  mediaServerEpoch: mediaServers.epoch,
                                  torboxSettlementEpoch: torbox.settlementEpoch,
                                  singularitySettlementEpoch: singularity.settlementEpoch,
                                  mediaServerSettlementEpoch: mediaServers.settlementEpoch,
                                  jsProviderEpoch: jsProvider?.epoch ?? 0,
                                  jsProviderSettlementEpoch: jsProvider?.settlementEpoch ?? 0,
                                  settlementDeadlineExpired: settlementDeadlineExpired,
                                  refusals: refusals,
                                  inputsHash: hasher.finalize())
        return signature
    }
    // END RANDOM PLAY SOURCE RECEIPT

    /// Match the winner to its original native row and exact configured transport.
    /// Checking a candidate must never issue or renew an installation ID.
    nonisolated static func allowsInstalledWatch(_ stream: CoreStream, in ranked: [CoreStreamSourceGroup],
                                                raw: [CoreStreamSourceGroup], slots: [UUID: String],
                                                profile: UUID?, namespace: String) -> Bool {
        guard let id = stream.installedServiceID, let slot = slots[id], let profile,
              let origin = SourceOrigin.current(for: stream, clicked: nil, groups: ranked),
              let transport = origin.engineBase,
              SourceOrigin.current(for: stream, clicked: origin, groups: ranked) == origin,
              let native = SourceOrigin.current(for: stream, clicked: origin, groups: raw),
              native.id.utf8.elementsEqual(transport.utf8) else { return false }
        return slot == InstalledDebridAccess.slot(namespace: namespace, profile: profile, transport: transport)
    }

    /// An explicit Watch press can use one already displayed direct link. This never
    /// grants a playback receipt, changes settlement or authorizes unattended playback.
    struct EarlyWatch {
        let generation: Int
        fileprivate let owner: UUID
        fileprivate let metaID: String
        fileprivate let episodeID: String?
        fileprivate let signature: Signature
        fileprivate let profile: UUID?
        fileprivate let viewer: CredentialScopeRegistry.Capture
        fileprivate let audioLanguages: [String]
        let stream: CoreStream
        fileprivate let origin: SourceOrigin
        // A settled, fresh Watch may offer a ready link in place of a raw NZB.
        fileprivate var replacing: CoreStream? = nil
    }
    private let watchOwner = UUID()
    private var earlyWatch: EarlyWatch?

    private func publishWatch(_ offer: EarlyWatch?) {
        // A service edit or installation change may have overtaken detached ranking.
        if let offer, offer.replacing?.installedServiceID != nil, !owns(offer) {
            earlyWatch = nil
        } else {
            earlyWatch = offer
        }
    }

    private func owns(_ offer: EarlyWatch) -> Bool {
        guard offer.owner == watchOwner, offer.metaID == context.metaId, offer.episodeID == context.streamId,
              offer.profile == ProfileStore.shared.activeID, publishedIdentity == outputIdentity(for: context),
              let selected = core?.metaDetails?.selected, selected.liveProvider == nil,
              selected.metaPath.id == context.metaId,
              selected.metaPath.type == (context.streamId == nil ? "movie" : "series"),
              selected.streamPath?.type == selected.metaPath.type,
              selected.streamPath?.id == (context.streamId ?? context.metaId) else { return false }
        if let id = offer.replacing?.installedServiceID {
            guard InstalledDebridAccess.shared.selection(id)?.services == Set(DebridService.allCases) else { return false }
        }
        return CredentialScopeRegistry.shared.isCurrent(offer.viewer)
    }

    private func stillUnconfirmed(_ descriptor: CoreStream) -> Bool {
        guard let cache = debridCache?.confirmedCacheSnapshot else { return false }
        return !descriptor.usenetURLs.contains(where: cache.usenetURLs.contains)
    }

    /// Capture the displayed choice in the button closure, before the task can yield.
    var earlyWatchOffer: EarlyWatch? {
        guard let earlyWatch, earlyWatch.signature == publishedSignature, owns(earlyWatch) else { return nil }
        if let original = earlyWatch.replacing {
            guard isSettled, original == best, stillUnconfirmed(original) else { return nil }
            return earlyWatch
        }
        guard !isSettled else { return nil }
        if let pendingSignature {
            guard generation == earlyWatch.generation &+ 1,
                  pendingSignature.isNativeUpdate(of: earlyWatch.signature) else { return nil }
        } else if generation != earlyWatch.generation { return nil }
        return earlyWatch
    }

    /// Movie Watch and tvOS episode Watch may renew an older request. Check the
    /// active profile both when displaying the button and when admitting its tap.
    func watchCanSkipRenewal(for libraryID: String, episodeID: String? = nil) -> Bool {
        guard let entry = LastStreamStore.entry(for: libraryID, profileID: ProfileStore.shared.activeID) else { return true }
        return !SourceSettlementPolicy.savedSourceMayOverrideWatch(
            service: entry.debridService, infoHash: entry.infoHash, url: entry.url,
            blockedTorrent: PlaybackSettings.torrentsDisabled && entry.torrent == true,
            savedVideoID: entry.videoId, episodeID: episodeID)
    }

    /// A last reply can invalidate the displayed rank between rendering Watch and
    /// receiving its tap. Join at most one normal rebuild. Never select raw rows.
    func awaitEarlyWatchRank(_ offer: EarlyWatch, pin: ResolvedPin?) async {
        guard !Task.isCancelled, offer.replacing == nil, publishedSignature == offer.signature, owns(offer),
              core?.streamsEpoch != offer.signature.streamsEpoch,
              let live = currentPlaybackSignature(context: livePlaybackContext(pin: pin)),
              live.isNativeUpdate(of: offer.signature) else { return }
        if generation == offer.generation, pendingSignature == nil { rebuild() }
        guard generation == offer.generation &+ 1, pendingSignature == live else { return }
        for await _ in selectionUpdates.observe(timeout: .milliseconds(600)) {
            guard !Task.isCancelled, generation == offer.generation &+ 1, pendingSignature == live else { return }
        }
    }

    /// Even a settled replacement must still admit the exact displayed direct
    /// stream, with its original headers and unique installation. No substitutions.
    func admittedEarlyWatchOrigin(_ stream: CoreStream, offer: EarlyWatch, pin: ResolvedPin?) -> SourceOrigin? {
        guard !Task.isCancelled, pendingSignature == nil, owns(offer),
              let current = earlyWatch, current.generation == generation, owns(current),
              current.signature == publishedSignature, current.origin == offer.origin,
              current.stream == stream, stream == offer.stream, current.replacing == offer.replacing,
              current.audioLanguages == offer.audioLanguages else { return nil }
        if let original = current.replacing {
            guard isSettled, generation == offer.generation, current.signature == offer.signature,
                  best == original, stillUnconfirmed(original) else { return nil }
        } else if stream != best {
            return nil
        } else if generation == offer.generation {
            guard !isSettled, current.signature == offer.signature else { return nil }
        } else {
            guard generation == offer.generation &+ 1,
                  current.signature.isNativeUpdate(of: offer.signature) else { return nil }
        }
        if isSettled {
            guard playbackReceipt(pin: pin) != nil else { return nil }
        } else {
            guard current.signature == currentPlaybackSignature(context: livePlaybackContext(pin: pin)) else { return nil }
        }
        let languages = TrackPreferences.$audioLanguagesOverride.withValue(sessionAudioLanguages) {
            TrackPreferences.current.audioLanguages
        }
        return current.audioLanguages == languages ? current.origin : nil
    }

    // MARK: Context (the view-owned ranking inputs, set from body, equality-guarded)

    /// The small per-screen inputs the assembly needs from the view. Set via `setContext` from `body`
    /// (cheap: a handful of strings and flags); an unchanged context is a no-op, a changed one nudges
    /// the coalescer. Never published, so setting it from body cannot re-enter the render.
    struct Context: Equatable {
        var metaId = ""              // for the pin scope + the health-metric log only
        var streamId: String?        // nil = all loaded groups (movie/live); set = one episode's groups (iOS + tvOS episode pages)
        var auxiliaryTarget: SourceIndexIdentity.TargetResolution = .absent
        var mediaServerTarget: SourceIndexIdentity.MediaServerTarget?
        var continuity: String?      // remembered quality signature for the best() pick (nil for live)
        var pin: ResolvedPin?        // resolved pinned source, from the view's SourcePinStore lookup
        var prefsSignature = ""      // SourcePreferences.rankingSignature (filter/rank settings)
        var sessionAudioLanguages: [String]? = nil   // session audio filter (ISO codes); nil = profile pref
        var isKids = false           // Kids content guard state (read inside applyUserFilters)
        var directLinksOnly = false  // drop torrent sources entirely
        var disabledAddons: Set<String> = []   // per-profile disabled add-on bases
        var titleMatch: SourceTitleMatch.Target?   // the opened title, for the optional title-match filter (#172)
        var titleMatchThreshold = 0  // SourcePreferences.titleMatchThreshold; 0 = off
    }

    // MARK: Internals

    /// O(1) rebuild signature: epochs + one hash. Equal signature = the published output is already
    /// correct, skip the whole assembly.
    fileprivate struct Signature: Equatable {
        var streamsEpoch: Int
        let torboxEpoch: Int
        let searchOwner: UUID?
        let singularityEpoch: Int
        let mediaServerEpoch: Int
        let torboxSettlementEpoch: Int
        let singularitySettlementEpoch: Int
        let mediaServerSettlementEpoch: Int
        let jsProviderEpoch: Int
        let jsProviderSettlementEpoch: Int
        let settlementDeadlineExpired: Bool
        let refusals: UsenetIndexerRefusals.Snapshot
        let inputsHash: Int

        func isNativeUpdate(of original: Self) -> Bool {
            guard streamsEpoch != original.streamsEpoch else { return false }
            var normalized = self
            normalized.streamsEpoch = original.streamsEpoch
            return normalized == original
        }
    }

    /// Capture the viewer before the worker hop. Read the complete saved
    /// configuration off main and send only its endpoint projection.
    private lazy var releaseLookups: UsenetReleaseLookups = {
        UsenetReleaseLookups(endpoint: { StremioServer.usenetEndpoint?.base }, captureServers: {
            let viewer = CredentialScopeRegistry.shared.capture()
            return {
                guard let saved = UsenetProviderStore.loadEnabledServers(ownerCapture: viewer) else { return [] }
                return UsenetProviderServerList.lookupURLs(saved)
            }
        })
    }()

    // The deadline and one-shot recovery belong to the page. Starting or changing a
    // search retires its selectable output without creating a new page.
    private struct PageIdentity: Equatable {
        let metaId: String
        let streamId: String?
        let auxiliaryContentToken: String?
        let mediaServerTargetToken: String?
    }

    private struct OutputIdentity: Equatable {
        let stationRevision: UUID
        let page: PageIdentity
        let searchOwner: UUID?
    }

    private weak var core: CoreBridge?
    private weak var torbox: TorBoxSearchSource?
    private weak var singularity: SourceIndexServeSource?
    private weak var mediaServers: MediaServerSource?
    private weak var debridCache: DebridCacheAwareness?
    /// Optional community JS provider source. Nil at every existing call site (the feature ships dark behind
    /// its OFF-by-default gate), so its epochs fold in as 0 and its merge is a pure pass-through until a screen
    /// opts in by passing one to `bind`.
    private weak var jsProvider: JSProviderSource?

    private var context = Context()
    private var subscriptions: Set<AnyCancellable> = []
    private let trigger = PassthroughSubject<Void, Never>()
    private var qualityWork: Task<Void, Never>?
    private var rankWork: Task<Void, Never>?
    private var generation = 0 {
        didSet {
            rankWork?.cancel()
            rankWork = nil
            qualityWork?.cancel()
            qualityWork = nil
        }
    }

    /// A stable per-instance discriminator for the shared health log ONLY. When two SourceListModel instances
    /// exist for one title (a detail page re-created while the old one is still tearing down), their
    /// per-instance `generation` counters, each monotonic on its own, interleave in the single log with nothing
    /// to tell them apart, which reads as the counter "going backward". This tags each rebuild line so the two
    /// streams separate. Assigned once at init from a main-actor counter; never load-bearing.
    private static var instanceSeq = 0
    private let instanceID: Int = { SourceListModel.instanceSeq += 1; return SourceListModel.instanceSeq }()
    private var publishedSignature: Signature?
    private var publishedIdentity: OutputIdentity?
    private var pendingSignature: Signature?
    private var settlementDeadlineExpired = false
    /// The page target whose undispatched episode Load this model already re-issued. Once per target: a
    /// re-issue makes a new request, so a per-request budget alone could not stop a refusal loop.
    private var undispatchedReissueIdentity: PageIdentity?
    private var settlementDeadlineTask: Task<Void, Never>?
    private let settlementMaximumWait: TimeInterval

    init(settlementMaximumWait: TimeInterval = SourceSettlementPolicy.maximumWait) {
        self.settlementMaximumWait = max(0, settlementMaximumWait)
    }

    /// Intermediate replies share a window of about four rebuilds per second.
    /// First rows and contributor settlement can wake ranking outside it.
    private static let coalesceMs = 250

    /// Wire the model to its per-screen sources and start the coalesced rebuild pipeline. Idempotent:
    /// a re-appear just nudges a refresh. Subscribes to the SPECIFIC epoch/content publishers (never
    /// CoreBridge.objectWillChange, whose revision storm is exactly what this model exists to absorb).
    func bind(core: CoreBridge, torbox: TorBoxSearchSource,
              singularity: SourceIndexServeSource, mediaServers: MediaServerSource,
              debridCache: DebridCacheAwareness,
              jsProvider: JSProviderSource? = nil) {
        SourceIndexLifecycleScope.shared.register(self)
        guard subscriptions.isEmpty else {
            trigger.send()
            return
        }
        self.core = core
        self.torbox = torbox
        self.singularity = singularity
        self.mediaServers = mediaServers
        self.debridCache = debridCache
        debridCache.observeFileHits = { [weak self] in self?.observeFileHits($0) }
        self.jsProvider = jsProvider
        // Consume admitted hits synchronously, before a later episode replaces the snapshot.
        // This only withdraws a previously spoken count, without issuing a cache request.
        debridCache.$cachedHashes
            .sink { [weak torbox] hits in torbox?.retireSwarmCounts(hits) }
            .store(in: &subscriptions)
        // Deliver after @Published's willSet, then read the current-credential snapshot. Queued
        // emissions cannot restore another account's retained cache facts. No new provider requests.
        Publishers.CombineLatest(debridCache.$cachedHashes, debridCache.$cachedUsenetURLs)
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.projectQuickFilters()
                }
            }
            .store(in: &subscriptions)

        var events: [AnyPublisher<Void, Never>] = [
            LiveStationPrivacy.shared.$revision.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            core.streamsEpochPublisher.map { _ in () }.eraseToAnyPublisher(),      // ready-stream set really changed
            core.$addons.map { _ in () }.eraseToAnyPublisher(),            // add-on installed/removed (tombstones)
            DebridKeys.shared.objectWillChange.receive(on: DispatchQueue.main).eraseToAnyPublisher(),
            debridCache.$cachedHashes.map { _ in () }.eraseToAnyPublisher(), // cache awareness re-ranks
            trigger.eraseToAnyPublisher(),                                 // context change / manual nudge
            // A usenet release remembered dead or played re-orders and re-labels rows. The memory posts on the
            // thread that changed it, often a background lookup. Every closure formed here is main-actor
            // isolated and traps when called off main (the 0.5.8 build 303 crash), so hop BEFORE the map; the
            // throttle below sitting downstream does not protect it.
            NotificationCenter.default.publisher(for: UsenetReleaseMemory.didChange)
                .receive(on: DispatchQueue.main)
                .map { (_: Notification) -> Void in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: UsenetIndexerRefusals.didChange)
                .receive(on: DispatchQueue.main)
                .map { (_: Notification) -> Void in () }.eraseToAnyPublisher(),
        ]
        // Server and community groups can be selectable before the last add-on answers.
        // Keep incremental replies throttled, but wake the same ranker on first rows and
        // settlement changes (including empty or failed replies). Combine near-simultaneous
        // changes after @Published's willSet, so the ranker reads one current snapshot.
        var auxiliaryMilestones: [AnyPublisher<Void, Never>] = []
        func observeContributor<Row>(_ rows: Published<[Row]>.Publisher, settlement: Published<Int>.Publisher) {
            events.append(rows.map { _ in () }.eraseToAnyPublisher())
            auxiliaryMilestones.append(rows.map { !$0.isEmpty }.removeDuplicates().dropFirst()
                .filter { $0 }.map { _ in () }.eraseToAnyPublisher())
            auxiliaryMilestones.append(settlement.dropFirst().map { _ in () }.eraseToAnyPublisher())
        }
        observeContributor(torbox.$streams, settlement: torbox.$settlementEpoch)
        observeContributor(singularity.$streams, settlement: singularity.$settlementEpoch)
        observeContributor(mediaServers.$groups, settlement: mediaServers.$settlementEpoch)
        if let jsProvider { observeContributor(jsProvider.$groups, settlement: jsProvider.$settlementEpoch) }
        // Bind paints the current snapshot. Wake the normal rank on either rising edge,
        // even when the last add-on returns no rows. Never infer settlement here.
        let streamMilestones = core.streamsEpochPublisher
            .scan((rows: false, complete: false, wake: false)) { [weak core] prior, _ in
                let rows = core?.hasReadyStreamRows == true
                let complete = core?.ordinaryStreamsComplete == true
                return (rows, complete, (rows && !prior.rows) || (complete && !prior.complete))
            }
            .dropFirst()
            .filter { $0.wake }
            .receive(on: DispatchQueue.main)
            .filter { [weak core] edge in
                // A clear, retry or final reply can supersede a queued wake in this turn.
                guard let core, edge.complete == core.ordinaryStreamsComplete else { return false }
                return edge.complete || core.hasReadyStreamRows
            }
            .map { _ in () }
        Publishers.MergeMany(events)
            .throttle(for: .milliseconds(Self.coalesceMs), scheduler: DispatchQueue.main, latest: true)
            .merge(with: streamMilestones, Publishers.MergeMany(auxiliaryMilestones)
                .debounce(for: .milliseconds(4), scheduler: DispatchQueue.main))
            .sink { [weak self] in MainActor.assumeIsolated { self?.rebuild() } }
            .store(in: &subscriptions)
        // Paint immediately on first bind (back-navigation can arrive with streams already resident).
        rebuild()
    }

    /// Update the view-owned ranking inputs. Safe (and intended) to call from `body`: it is a few
    /// cheap reads plus an equality check, publishes nothing synchronously, and only nudges the
    /// coalescer when an input actually moved.
    func setContext(
        metaId: String,
        streamId: String?,
        continuity: String?,
        pin: ResolvedPin?,
        auxiliaryTarget: SourceIndexIdentity.TargetResolution,
        mediaServerTarget: SourceIndexIdentity.MediaServerTarget?,
        titleMatch: SourceTitleMatch.Target? = nil
    ) {
        var next = Context()
        next.metaId = metaId
        next.streamId = streamId
        next.auxiliaryTarget = auxiliaryTarget
        next.mediaServerTarget = mediaServerTarget
        next.continuity = continuity
        next.pin = pin
        next.prefsSignature = SourcePreferences.shared.rankingSignature
        next.sessionAudioLanguages = sessionAudioLanguages
        next.isKids = ProfileStore.activeIsKids()
        next.directLinksOnly = PlaybackSettings.directLinksOnly
        next.disabledAddons = ProfileStore.activeDisabledAddons()
        next.titleMatch = titleMatch
        next.titleMatchThreshold = SourcePreferences.shared.titleMatchThreshold
        guard next != context else { return }
        let identityChanged = next.metaId != context.metaId || next.streamId != context.streamId
            || next.auxiliaryTarget != context.auxiliaryTarget
            || next.mediaServerTarget != context.mediaServerTarget
        context = next
        if identityChanged {
            if nzbOrder != .original { nzbOrder = .original }
            // A detached rebuild for the prior title/episode may still be running. Retire its generation and
            // synchronously remove every selectable output before asking the coalescer for the new identity.
            // Without this fence, one render after E2 -> E3 can still expose E2's rows and Watch-Now pick.
            generation &+= 1
            pendingSignature = nil
            publishedSignature = nil
            publishedSettlement = .waiting
            sourceReasons = nil
            retireQuickFilters()
            resetSettlementDeadline(for: pageIdentity(for: next))
        }
        trigger.send()
    }

    /// Repaint the list back to its loading ("Finding sources...") state for a SAME-id re-find. `setContext`
    /// only re-arms the deadline and blanks the settled receipt on an IDENTITY change (a new title/episode);
    /// a "Re-find sources" tap keeps the identity, so without this the section would keep showing the stale
    /// settled rows while the fresh add-on re-query is in flight. Retire the published signature (so the
    /// coalesced rebuild runs again even if nothing else moved), blank the settlement receipt, and re-arm the
    /// settlement deadline for the CURRENT identity. The engine's Unload -> Load then empties and refills the
    /// ranked rows through the normal `streamsEpoch` path.
    func beginRefresh() {
        quickFilterWork?.cancel()
        quickFilterWork = nil
        quickFilterSession.beginRefresh()
        generation &+= 1
        pendingSignature = nil
        publishedSignature = nil
        publishedSettlement = .waiting
        resetSettlementDeadline(for: pageIdentity(for: context))
        trigger.send()
    }

    private func resetSettlementDeadline(for identity: PageIdentity) {
        settlementDeadlineTask?.cancel()
        settlementDeadlineExpired = false
        let maximumWait = settlementMaximumWait
        settlementDeadlineTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(maximumWait))
            } catch {
                return
            }
            guard let self, !Task.isCancelled,
                  self.pageIdentity(for: self.context) == identity else { return }
            self.settlementDeadlineTask = nil
            self.settlementDeadlineExpired = true
            self.trigger.send()
        }
    }

    private func outputIdentity(for context: Context) -> OutputIdentity {
        OutputIdentity(stationRevision: LiveStationPrivacy.shared.revision,
                       page: pageIdentity(for: context), searchOwner: torbox?.currentOwnerToken)
    }

    private func pageIdentity(for context: Context) -> PageIdentity {
        PageIdentity(
            metaId: context.metaId,
            streamId: context.streamId,
            auxiliaryContentToken: SourceIndexIdentity.validatedTarget(context.auxiliaryTarget)?.contentID,
            mediaServerTargetToken: context.mediaServerTarget?.token
        )
    }

    /// Sample before the cache publication schedules another rank. Never wait for a sample.
    private func observeFileHits(_ hits: [String: (service: DebridService, files: [DebridFile])]) {
        guard VXProbe.enabled, SourceDecisions.settlementEnabled, hits.count <= 4096,
              let core, let debridCache, let title = context.titleMatch, !context.isKids,
              let signature = publishedSignature, pendingSignature == nil,
              signature == currentPlaybackSignature(context: livePlaybackContext(pin: context.pin)),
              publishedIdentity == outputIdentity(for: context) else { return }
        let episode: DebridEpisode?
        if context.streamId != nil {
            guard let season = title.season, season >= 0, let number = title.episode, number > 0 else { return }
            episode = DebridEpisode(season: season, episode: number)
        } else {
            guard title.season == nil, title.episode == nil else { return }
            episode = nil
        }
        let target = PlaybackMutationTarget.capture(core: core)
        let revision = DebridKeys.shared.revision
        let generation = self.generation, cacheGeneration = debridCache.fileHitGeneration
        // This very response replaces the published cache. Recheck all other inputs and contributor epochs.
        let inputHashes = debridCache.cachedHashes
        let rows = publishedGroups, pending = publishedSettlement != .settledAll
        let deadline = publishedSettlement == .settledDeadline
        Task { [weak self, weak core, weak debridCache] in
            let message = await Task.detached(priority: .utility) {
                guard let facts = SourceCacheObservation.rows(rows, hits: hits, episode: episode) else { return nil as String? }
                return SourceDecisions.observe(facts, pending: pending, deadline: deadline)
            }.value
            guard let message, let self, let core, let debridCache, VXProbe.enabled, SourceDecisions.settlementEnabled,
                  self.generation == generation, self.core === core, self.debridCache === debridCache,
                  !self.context.isKids, !ProfileStore.activeIsKids(),
                  self.publishedIdentity == self.outputIdentity(for: self.context),
                  debridCache.fileHitGeneration == cacheGeneration, self.pendingSignature == nil,
                  signature == self.currentPlaybackSignature(context: self.livePlaybackContext(pin: self.context.pin),
                                                              inputHashes: inputHashes),
                  DebridKeys.shared.revision == revision, target.stillOwnsCurrentContext(core: core) else { return }
            VXProbe.log("sources", message)
        }
    }

    // MARK: Rebuild (coalesced entry; snapshot on main, assemble off-main, publish once)

    private func rebuild() {
        guard let core, let torbox, let singularity, let mediaServers, let debridCache else { return }
        let ctx = context
        let tombstones: Set<String> = core.usesNativeProfileState ? [] : AddonTombstones.all()
        let cachedHashes = debridCache.cachedHashes

        // The remembered manual pick + the just-failed-provider demotion, snapshotted HERE on the main actor
        // (diag-21). `SeriesSourceSticky.preference` reads main-actor state and so cannot be called from the
        // detached rank below, and without these two terms this list ranked by up to `stickyWeight` (6000)
        // differently from the player and the preload, which DO apply them: the row the list showed first was
        // then not the one Watch-Now played. Same discipline as `prefsSnapshot` further down.
        //
        // Keyed on `metaId` - the show id, exactly what `pin` is scoped to - and only for an EPISODIC context
        // (`streamId != nil`), the same gate the tvOS detail page uses to scope its groups. Nothing writes a
        // sticky record for a non-series key (the player gates its write on `type == "series"`), so a
        // franchise/collection page routed through the same lane simply reads nil.
        let sticky: (addon: String?, bingeGroup: String?)? = ctx.streamId != nil && !ctx.metaId.isEmpty
            ? SeriesSourceSticky.preference(for: ctx.metaId)
            : nil

        guard let signature = currentPlaybackSignature(context: ctx) else { return }
        guard signature != publishedSignature, signature != pendingSignature else { return }
        pendingSignature = signature
        generation &+= 1
        let gen = generation
        let followsEarlyWatch = !isSettled && earlyWatch.map {
            gen == $0.generation &+ 1 && signature.isNativeUpdate(of: $0.signature)
        } == true
        let retainsQuickFilters = quickFilterIdentity == outputIdentity(for: ctx)
            && quickFilterProfileID == ProfileStore.shared.activeID
            && quickFilterCacheCapture.map { CredentialScopeRegistry.shared.isCurrent($0) } == true
        let previousQuickFilterIndex = retainsQuickFilters ? quickFilterSession.index : .empty
        // Keep active chips and typed search ready on the worker during same-title rebuilds.
        // A retired viewer's query must never delay a different title or profile.
        let quickFilterSearchTyped = retainsQuickFilters && quickFilterSession.selection.search.isActive
        let includeReportedTags = retainsQuickFilters && quickFilterSession.selection.requiresReportedTags

        // Immutable snapshot on the main actor; everything below is value types.
        let stationRevision = LiveStationPrivacy.shared.revision
        let raw = ctx.streamId.map { core.streamGroups(forStreamId: $0) } ?? core.streamGroups()
        // A delayed stream reply may follow an embedded result from a later installation.
        // Capture the same active inventory used by Add-ons for the display projection only.
        let addonOrder = VortXSyncManager.orderedByApplied(core.addonsForManagement, url: { $0.transportUrl })
            .map { $0.transportUrl }
        let lookupViewer = CredentialScopeRegistry.shared.capture()
        let lookupProfile = ProfileStore.shared.activeID
        let reasonViewer = SourcePlaybackNotes.Viewer.current
        let refusals = signature.refusals
        // Capture-free and lock-guarded inside, so it is safe to call from the detached rank.
        let providerPenalty: @Sendable (String) -> Bool = {
            ProviderHealth.penaltyActive(addonName: $0)
        }
        let target = ctx.auxiliaryTarget
        let torboxAuthorization = SourceIndexIdentity.mergeAuthorization(
            published: torbox.publishedTarget,
            page: target
        )
        let singularityAuthorization = SourceIndexIdentity.mergeAuthorization(
            published: singularity.publishedTarget,
            page: target
        )
        let torboxStreams = torboxAuthorization == nil ? [] : torbox.streams
        let singularityStreams = singularityAuthorization == nil ? [] : singularity.streams
        let singularityEpoch = singularity.epoch
        let sourceLifecycle = SourceIndexLifecycleClock.snapshot()
        let includedSingularity = !singularityStreams.isEmpty
        let mediaTarget = ctx.mediaServerTarget
        let mediaAuthorization = SourceIndexIdentity.mediaServerMergeAuthorization(
            published: mediaServers.publishedTarget,
            page: mediaTarget
        )
        let mediaServerGroups = mediaAuthorization == nil ? [] : mediaServers.groups
        let serverSettlement = mediaServers.settlementState(for: mediaTarget)
        let manualOnlyGroups: Set<String> = serverSettlement == .pending ? Set(mediaServerGroups.map(\.id)) : []
        // Community JS providers: same IMDb-target authorization as TorBox, published per-provider groups like
        // the media-server lane. Nil source (feature dark / screen didn't opt in) => empty, pass-through merge.
        let jsProviderAuthorization = jsProvider.flatMap {
            SourceIndexIdentity.mergeAuthorization(published: $0.publishedTarget, page: target)
        }
        let jsProviderGroups = jsProviderAuthorization == nil ? [] : (jsProvider?.groups ?? [])
        let rawProgress = ctx.streamId.map { core.streamLoadProgress(forStreamId: $0) }
            ?? core.streamLoadProgress()
        let rawSettlement = core.streamContributorSettlement(metaId: ctx.metaId, streamId: ctx.streamId)
        if rawSettlement == .notDispatched, let streamId = ctx.streamId,
           undispatchedReissueIdentity != pageIdentity(for: ctx) {
            // The page's one-shot Load for this episode was never admitted. Re-issue it once, off this
            // rebuild turn, instead of letting the list settle empty at the deadline.
            undispatchedReissueIdentity = pageIdentity(for: ctx)
            let metaId = ctx.metaId
            Task { @MainActor [weak core] in core?.reissueUndispatchedMetaLoad(metaId: metaId, streamId: streamId) }
        }
        let auxiliarySettlement = [
            torbox.settlementState(for: target),
            singularity.settlementState(for: target),
            serverSettlement,
            jsProvider?.settlementState(for: target) ?? .inactive,
        ]
        let hasPendingContributor = ([rawSettlement] + auxiliarySettlement).contains(where: \.isUnsettled)
        if SourceSettlementPolicy.shouldRearmDeadline(
            previous: publishedSettlement,
            hasPendingContributor: hasPendingContributor,
            deadlineTaskActive: settlementDeadlineTask != nil
        ) {
            // A contributor may retry for the SAME title after an empty/error terminal result. The prior
            // settled-all receipt canceled its deadline, so this new generation needs a fresh bounded owner;
            // otherwise a hung retry would leave auto-pick waiting forever.
            pendingSignature = nil
            publishedSettlement = .waiting
            resetSettlementDeadline(for: pageIdentity(for: ctx))
            trigger.send()
            return
        }
        // Freeze every mutable ranking preference before the worker hop. The
        // worker entry accepts only these checked values, never a TaskLocal
        // branch that can fall back to a live actor/profile singleton.
        let prefsSnapshot = SourcePreferences.shared.snapshot()
        let watchSlots = prefsSnapshot.useAddonOrder && ctx.pin == nil && sticky == nil && ctx.continuity == nil
            && (!hasPendingContributor || signature.settlementDeadlineExpired)
            ? InstalledDebridAccess.shared.unrestrictedWatchSlots : [:]
        // The first add-on-ordered list can start playback before its menu is scored.
        // Keep existing menus populated as later providers arrive.
        let canDeferQuality = prefsSnapshot.useAddonOrder && groups.isEmpty
        let workerPreferences = StreamRanking.WorkerPreferences(
            source: prefsSnapshot,
            audioLanguages: TrackPreferences.$audioLanguagesOverride.withValue(ctx.sessionAudioLanguages) {
                TrackPreferences.current.audioLanguages
            },
            isKids: ctx.isKids,
            releases: UsenetReleaseMemory.shared.snapshot(),
            indexerRefused: { refusals.penalizes($0) })
        // SourceListModel is a real MainActor reference (implicitly Sendable).
        // Carry only the original Bridge identity across the detached hop.
        let owner = self
        let originalCoreIdentity = ObjectIdentifier(core)
        // Only movie and episode pages supply a title target. Live and explicit add-on order
        // never enter the video comparison.
        let comparisonOwner = ctx.titleMatch != nil && !prefsSnapshot.useAddonOrder
            ? SourceOrderComparison.admission(for: debridCache, rankedHashes: cachedHashes) : nil
        let comparisonTarget = comparisonOwner != nil ? PlaybackMutationTarget.capture(core: core) : nil
        let metaToken = VXProbeRedaction.identityToken(ctx.metaId.isEmpty ? nil : ctx.metaId)

        rankWork = Task.detached(priority: .userInitiated) { [weak owner] in
            guard !Task.isCancelled else { return }
            // The concrete CoreBridge native route already resolves installation membership in the
            // kernel. Only a legacy route may subtract its legacy removal carrier; applying that
            // carrier again could hide an active configured instance behind a stale/case-folded key.
            var assembled = raw
            if !tombstones.isEmpty {
                assembled = assembled.filter { !tombstones.contains(AddonTombstones.normalize($0.id)) }
            }
            // Merge order preserved from the old per-body displayGroups: TorBox search first, then the
            // Singularity pool, then the media-server direct-play groups, then the community JS provider groups,
            // then the direct-links filter so a merged torrent obeys the same rule. Final rank order is decided
            // by StreamRanking, not merge order.
            assembled = JSProviderSource.merge(
                authorizedBy: jsProviderAuthorization,
                jsProviderGroups,
                into: MediaServerSource.merge(
                    authorizedBy: mediaAuthorization,
                    mediaServerGroups,
                    into: SourceIndexServeSource.merge(
                        authorizedBy: singularityAuthorization,
                        singularityStreams,
                        into: TorBoxSearchSource.merge(
                            authorizedBy: torboxAuthorization,
                            torboxStreams,
                            into: assembled
                        )
                    )
                )
            )
            if ctx.directLinksOnly {
                assembled = assembled.compactMap { group in
                    let streams = group.streams.filter { !$0.isTorrent }
                    guard !streams.isEmpty else { return nil }
                    return CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: streams)
                }
            }
            let settlement = SourceSettlementPolicy.decide(raw: rawSettlement, auxiliary: auxiliarySettlement,
                deadlineExpired: signature.settlementDeadlineExpired) { pending, deadline in
                SourceDecisions.settlement(current: !Task.isCancelled, pending: pending, deadline: deadline)
            }
            let orderRows: (([Int], [Int]) -> [Int]?)?
            if SourceDecisions.orderingEnabled {
                orderRows = { SourceDecisions.order(scores: $0, groupLengths: $1) }
            } else {
                orderRows = nil
            }
            guard !Task.isCancelled else { return }
            var comparison: SourceOrderComparison.Batch?
            let (ranked, rankedBest, rankedTiers, prepareQuality) =
                StreamRanking.capturedPresentation(assembled, preferences: workerPreferences,
                    continuity: ctx.continuity, pin: ctx.pin, sticky: sticky,
                    providerPenalty: providerPenalty, debridCachedHashes: cachedHashes,
                    titleMatch: ctx.titleMatch, titleMatchThreshold: ctx.titleMatchThreshold,
                    manualOnlyGroups: manualOnlyGroups,
                    orderRows: orderRows,
                    observeOrder: comparisonOwner != nil ? { admitted, eligible in
                        comparison = SourceOrderComparison.Batch(groups: admitted, ranked: eligible,
                            cachedHashes: cachedHashes, episode: ctx.streamId != nil)
                    } : nil)
            guard !Task.isCancelled else { return }
            let sample = comparison
            // A duplicate across installations must never label both as the winning add-on.
            let bestOrigin = rankedBest.flatMap { SourceOrigin.current(for: $0, clicked: nil, groups: ranked) }
            // Require a unique native add-on occurrence. Leave complete-set decisions to
            // the normal path for server versions, title fallbacks and remembered releases.
            // Compute a separate, labelled choice for an explicit fresh Watch. Leave the
            // complete-set winner used by Resume, Live, downloads and auto-play alone.
            let alternative = settlement.isSettled && !serverSettlement.isUnsettled && ctx.titleMatchThreshold == 0
                ? StreamRanking.orderedWatchLink(in: ranked, insteadOf: rankedBest, preferences: workerPreferences,
                    continuity: ctx.continuity, pin: ctx.pin, sticky: sticky,
                    manualOnlyGroups: manualOnlyGroups, providerPenalty: providerPenalty,
                    allowsInstalled: { stream in
                        Self.allowsInstalledWatch(stream, in: ranked, raw: raw, slots: watchSlots,
                            profile: lookupProfile, namespace: lookupViewer.namespace)
                    }) : nil
            let watchStream = alternative ?? rankedBest
            let watchOrigin = watchStream.flatMap { stream -> SourceOrigin? in
                guard !serverSettlement.isUnsettled, ctx.titleMatchThreshold == 0, ctx.continuity == nil, sticky == nil,
                      alternative != nil || ((!settlement.isSettled || followsEarlyWatch) &&
                          StreamRanking.canWatchWhileLoading(stream, preferences: workerPreferences,
                              debridCachedHashes: cachedHashes)),
                      let origin = SourceOrigin.current(for: stream, clicked: nil, groups: ranked),
                      origin.engineBase != nil, !providerPenalty(origin.addon),
                      SourceOrigin.current(for: stream, clicked: origin, groups: ranked) == origin else { return nil }
                if let pin = ctx.pin, !SourcePinStore.matches(stream, addon: origin.addon, groupID: origin.id, pin: pin) {
                    return nil
                }
                return origin
            }
            let streamCount = ranked.reduce(0) { $0 + $1.streams.count }
            let deferQuality = canDeferQuality && streamCount > 1 && !rankedTiers.isEmpty
            guard !Task.isCancelled else { return }
            let rankedResOpts = deferQuality ? [] : prepareQuality()
            guard !Task.isCancelled else { return }
            // Preserve the provider's sequence among available rows without reviving
            // denied sources or promoting a previously failed Usenet release.
            assembled = StreamRanking.manualSourceOrder(assembled, language: ctx.sessionAudioLanguages?.first,
                                                         releases: workerPreferences.releases)
            let manualBestScore = StreamRanking.manualBestScore(preferences: workerPreferences, pin: ctx.pin,
                                                               debridCachedHashes: cachedHashes)
            guard !Task.isCancelled else { return }
            let quickFilterIndex = SourceQuickFilterPolicy.Index(groups: ranked, previous: previousQuickFilterIndex,
                supplied: assembled, addonOrder: addonOrder,
                includeReportedTags: includeReportedTags, reportedTags: StreamRanking.flavorTags,
                searchLabel: StreamRanking.qualityLabel, bestScore: manualBestScore)
            if quickFilterSearchTyped { quickFilterIndex.prepareSearch() }
            guard !Task.isCancelled else { return }

            // Route only rows without their own add-on servers through the viewer’s
            // saved providers. Parsing mirrors for every result belongs off the UI thread.
            let releaseLinks = UsenetReleaseOutcomes.judgedLinks(raw.flatMap { group in
                group.streams.compactMap { stream -> (nzbURLs: [String], addonServers: [String])? in
                    let urls = stream.usenetURLs
                    return urls.isEmpty ? nil : (urls, stream.servers ?? [])
                }
            })

            // Freeze the weak actor reference before the nested Sendable hop;
            // MainActor.run never closes over mutable weak-capture storage.
            guard !Task.isCancelled else { return }
            guard let publicationOwner = owner else { return }
            await MainActor.run { [publicationOwner] in
                // Never transfer/recapture a Bridge across the worker hop. Only
                // the original identity plus captured epoch may complete here.
                guard gen == publicationOwner.generation, let core = publicationOwner.core,
                      ObjectIdentifier(core) == originalCoreIdentity else { return }
                // A contributor can finish or retry while detached ranking is running. Never attach a
                // complete receipt to a rank built from a different contributor generation.
                guard LiveStationPrivacy.shared.revision == stationRevision,
                      core.streamsEpoch == signature.streamsEpoch,
                      workerPreferences.releases.revision == UsenetReleaseMemory.shared.revision,
                      UsenetIndexerRefusals.shared.accepts(refusals, scope: core.indexerRefusalScope(for: ctx.metaId)),
                      torbox.epoch == signature.torboxEpoch,
                      torbox.currentOwnerToken == signature.searchOwner,
                      singularity.epoch == signature.singularityEpoch,
                      mediaServers.epoch == signature.mediaServerEpoch,
                      torbox.settlementEpoch == signature.torboxSettlementEpoch,
                      singularity.settlementEpoch == signature.singularitySettlementEpoch,
                      mediaServers.settlementEpoch == signature.mediaServerSettlementEpoch,
                      (publicationOwner.jsProvider?.epoch ?? 0) == signature.jsProviderEpoch,
                      (publicationOwner.jsProvider?.settlementEpoch ?? 0) == signature.jsProviderSettlementEpoch,
                      publicationOwner.settlementDeadlineExpired == signature.settlementDeadlineExpired else {
                    publicationOwner.pendingSignature = nil
                    publicationOwner.trigger.send()
                    return
                }
                guard singularity.permitsDetachedPublish(
                    sourceEpoch: singularityEpoch,
                    lifecycle: sourceLifecycle,
                    includedSingularity: includedSingularity
                ) else {
                    publicationOwner.pendingSignature = nil
                    publicationOwner.trigger.send()
                    return
                }
                // Only an accepted batch may start an engine lookup, under the same viewer
                // who supplied the immutable raw groups. Empty lists also retire old scopes.
                if publicationOwner.context == ctx, ProfileStore.shared.activeID == lookupProfile,
                   CredentialScopeRegistry.shared.isCurrent(lookupViewer) {
                    publicationOwner.releaseLookups.ask(nzbURLs: releaseLinks,
                        list: "\(ctx.metaId)\u{1F}\(ctx.streamId ?? "")")
                }
                publicationOwner.pendingSignature = nil
                publicationOwner.publishedSignature = signature
                publicationOwner.publishedIdentity = publicationOwner.outputIdentity(for: ctx)
                if let watchOrigin, let watchStream {
                    publicationOwner.publishWatch(EarlyWatch(generation: gen, owner: publicationOwner.watchOwner,
                        metaID: ctx.metaId, episodeID: ctx.streamId, signature: signature, profile: lookupProfile,
                        viewer: lookupViewer, audioLanguages: workerPreferences.audioLanguages,
                        stream: watchStream, origin: watchOrigin, replacing: alternative == nil ? nil : rankedBest))
                } else {
                    publicationOwner.earlyWatch = nil
                }
                VXProbe.log("sing", "merged rebuild inst=\(publicationOwner.instanceID) meta=\(metaToken) groups=\(ranked.count) streams=\(streamCount) torbox=\(torboxStreams.count) singularity=\(singularityStreams.count) gen=\(gen)")
                publicationOwner.sourceReasons = SourceExplanations(
                    preferences: workerPreferences, best: rankedBest, bestGroup: bestOrigin?.id, bestAddon: bestOrigin?.addon,
                    manualOnly: manualOnlyGroups, pin: ctx.pin, continuity: ctx.continuity,
                    sticky: sticky, viewer: reasonViewer)
                publicationOwner.publishedGroups = ranked
                publicationOwner.installQuickFilterIndex(quickFilterIndex)
                publicationOwner.publishedBest = rankedBest
                publicationOwner.publishedTiers = deferQuality ? [] : rankedTiers
                publicationOwner.publishedResolutionOptions = rankedResOpts
                if publicationOwner.publishedSettlement != settlement {
                    let pending = auxiliarySettlement.filter { $0 == .pending }.count
                    VXProbe.log(
                        "sources",
                        "settlement meta=\(metaToken) decision=\(String(describing: settlement)) raw=\(rawProgress.loaded)/\(rawProgress.total) rawState=\(rawSettlement.rawValue) auxiliaryPending=\(pending) gen=\(gen)"
                    )
                }
                publicationOwner.publishedSettlement = settlement
                publicationOwner.selectionUpdates.published()
                if settlement == .settledAll {
                    publicationOwner.settlementDeadlineTask?.cancel()
                    publicationOwner.settlementDeadlineTask = nil
                }
                if deferQuality, publicationOwner.generation == gen {
                    publicationOwner.prepareQualityMenu(tiers: rankedTiers, options: prepareQuality) { [weak publicationOwner] in
                        guard let model = publicationOwner, model.context == ctx,
                              let core = model.core, ObjectIdentifier(core) == originalCoreIdentity,
                              ProfileStore.shared.activeID == lookupProfile,
                              CredentialScopeRegistry.shared.isCurrent(lookupViewer) else { return false }
                        return signature == model.currentPlaybackSignature(context: model.livePlaybackContext(pin: ctx.pin))
                    }
                }
                if let sample, let comparisonOwner, let comparisonTarget {
                    SourceOrderComparison.start(sample, mode: comparisonOwner.mode, current: { [weak publicationOwner] in
                        guard let model = publicationOwner, model.generation == gen,
                              model.context == ctx, model.pendingSignature == nil,
                              let core = model.core, ObjectIdentifier(core) == originalCoreIdentity,
                              SourceOrderComparison.acceptsTarget(mode: comparisonOwner.mode, title: ctx.titleMatch,
                                  streamID: ctx.streamId, metaID: ctx.metaId, selectedID: core.metaDetails?.selected?.metaPath.id,
                                  selectedType: core.metaDetails?.selected?.metaPath.type),
                              let cache = model.debridCache,
                              SourceOrderComparison.admission(for: cache, rankedHashes: sample.cachedHashes) == comparisonOwner,
                              comparisonTarget.stillOwnsCurrentContext(core: core) else { return false }
                        return signature == model.currentPlaybackSignature(context: model.livePlaybackContext(pin: ctx.pin))
                    }, consume: { report in
                        switch comparisonOwner.mode {
                        case .legacy: VXProbe.log("sources", report.diagnostic)
                        case .grades: SourceOrderComparison.recordGrade(report)
                        }
                    })
                }
            }

        }
    }

    /// A Source Index gate closure must make every pooled row unselectable before the throttled rebuild can run.
    /// Blank all derived choices, invalidate detached work and signatures, then request a clean ordinary-source
    /// snapshot. The rebuild may repopulate non-Singularity groups while the Source Index gate stays closed.
    func sourceIndexLifecycleDidClose(retiredSourceGeneration _: UInt64) {
        generation &+= 1
        pendingSignature = nil
        publishedSignature = nil
        publishedIdentity = nil
        publishedGroups = []
        sourceReasons = nil
        retireQuickFilters(preservingOrder: true)
        publishedBest = nil
        publishedTiers = []
        publishedResolutionOptions = []
        publishedSettlement = .waiting
        trigger.send()
    }
}

extension SourceListModel {
    var libraryGeneration: Int { generation }

    /// Freeze the displayed occurrences and their exact account, episode and source generation at tap.
    func libraryCheck(meta: PlaybackMeta, isEpisode: Bool, filter: String?) -> CloudSourceSession.Check? {
        let listing = DebridLibraryItem.Listing.capture()
        guard listing.isCurrent, let profile = ProfileStore.shared.active, !profile.isKids,
              !ProfileStore.shared.needsPicker, profile.id == listing.profile, profile.id == quickFilterProfileID,
              !context.directLinksOnly, !context.isKids, !meta.libraryId.isEmpty, meta.libraryId == context.metaId,
              context.streamId == (isEpisode ? meta.videoId : nil),
              let receipt = playbackReceipt(pin: context.pin),
              DebridKeys.shared.owner == listing.owner.scope, DebridKeys.shared.isConfigured(.torBox),
              let providers = debridCache?.providerSnapshot, providers.owner.credential == listing.owner,
              providers.revision == listing.revision else { return nil }
        let episode: DebridEpisode?
        if isEpisode {
            guard !meta.videoId.isEmpty, let season = meta.season, season >= 0,
                  let number = meta.episode, number > 0 else { return nil }
            episode = DebridEpisode(season: season, episode: number)
        } else {
            guard meta.type == "movie", meta.season == nil, meta.episode == nil else { return nil }
            episode = nil
        }
        let selection = quickFilters
        let rows = quickFilterGroups.lazy.filter { filter == nil || $0.id == filter }
            .flatMap { $0.rows }.prefix(CloudSourceOrder.rowLimit)
        var attributed = Set<String>()
        var origins = Set<UUID>()
        let candidates: [(UUID, CloudSourceFile)] = rows.compactMap { row -> (UUID, CloudSourceFile)? in
            guard let file = CloudSourceFile(stream: row.stream),
                  InstalledDebridAccess.shared.permits(row.stream.installedServiceID, .torBox) else { return nil }
            if let evidence = providers.evidence(for: row.stream) {
                guard evidence.service == .torBox else { return nil }
                attributed.insert(file.hash)
            }
            if let id = row.stream.installedServiceID { origins.insert(id) }
            return (row.id, file)
        }
        let routes = debridCache?.cachedProviderByHash
        let current: @MainActor @Sendable () -> Bool = { [weak self, origins] in
            guard let self, let cache = self.debridCache, listing.isCurrent, !ProfileStore.shared.needsPicker,
                  ProfileStore.shared.active?.isKids == false, self.quickFilters == selection,
                  self.playbackReceiptIsCurrent(receipt, pin: self.context.pin) else { return false }
            // The published rows can lag a contributor or preference change. Use the same live
            // receipt and credential-bound tags for reads, the final commit and every display.
            return origins.allSatisfy { InstalledDebridAccess.shared.selection($0) != nil } &&
                cache.cachedHashes == providers.hashes && cache.cachedProviderByHash == routes &&
                cache.providerSnapshot.tags == providers.tags
        }
        return CloudSourceSession.Check(isCurrent: current) { [attributed] in
            guard !candidates.isEmpty else { return CloudSourceOrder(ids: []) }
            let matches = try await DebridCoordinator.shared.compareLibraryFiles(
                candidates.map { $0.1 }, attributed: attributed, episode: episode, listing: listing) {
                    guard await providers.owner.isCurrent() else { return false }
                    return await current()
                }
            return CloudSourceOrder(ids: Set(candidates.compactMap { matches.contains($0.1) ? $0.0 : nil }))
        }
    }
}

extension SourceListModel {
    /// Read a published manual list without driving ranking, settlement or cache lookups.
    func shortlistBasis(meta: PlaybackMeta, owner: SourcePlaybackNotes.Viewer, filter: String?) -> SourceShortlist.Basis? {
        let episode = meta.type == "series"
        guard let core, let best, let profile = ProfileStore.shared.activeID, profile == quickFilterProfileID,
              !context.isKids, !meta.libraryId.isEmpty, !meta.videoId.isEmpty, context.metaId == meta.libraryId,
              context.streamId == (episode ? meta.videoId : nil),
              let selected = core.metaDetails?.selected, selected.liveProvider == nil,
              selected.metaPath.id == meta.libraryId, selected.metaPath.type == meta.type,
              let capture = quickFilterCacheCapture, CredentialScopeRegistry.shared.isCurrent(capture),
              let cache = debridCache?.confirmedCacheSnapshot, cache.capture == capture,
              let inputs = sourceReasons?.shortlistInputs(for: owner), !preparingQuickFilters else { return nil }
        let details = core.metaDetails
        let movie = details?.meta.flatMap { $0.id == meta.libraryId && $0.type == "movie" ? $0 : nil }
        if let request = selected.streamPath {
            guard request.type == meta.type, !request.id.isEmpty,
                  request.id == meta.videoId || (!episode && request.id == movie?.behaviorHints?.defaultVideoId) else { return nil }
        } else {
            guard !episode, movie != nil else { return nil }
        }
        let library = details?.libraryItem
        let exact = library?.id == meta.libraryId && library?.type == meta.type &&
            (library?.state.videoId == meta.videoId || (!episode && library?.state.videoId == nil))
        let seconds = SourceShortlist.duration(milliseconds: library?.state.duration, movieRuntime: movie?.runtime,
                                                episode: episode, exactVideo: exact)
        var basis = SourceShortlist.Basis(best: best, bestGroup: inputs.group, duration: seconds,
                                          audio: inputs.preferences.audioLanguages)
        if episode {
            guard let season = meta.season, season >= 0, let number = meta.episode, number > 0 else { return nil }
            basis.episode = (season, number)
        } else {
            guard meta.type == "movie", meta.videoId == meta.libraryId, meta.season == nil, meta.episode == nil else { return nil }
        }
        if let previous = context.continuity, let height = StreamRanking.knownResolution(previous) {
            basis.minimumHeight = height == 4000 ? 2160 : height
        }
        basis.explicitAudio = sessionAudioLanguages?.isEmpty == false
        basis.manualOnly = inputs.manualOnly
        basis.filter = filter
        basis.target = context.titleMatch
        basis.titleThreshold = context.titleMatchThreshold
        basis.releases = inputs.preferences.releases
        if DebridKeys.shared.isConfigured(.torBox) { basis.cachedUsenet = cache.usenetURLs }
        let slots = InstalledDebridAccess.shared.unrestrictedWatchSlots
        let refused = inputs.preferences.indexerRefused
        basis.blocked = { row in
            refused(row) || row.installedServiceID.map { slots[$0] == nil } == true
        }
        for group in quickFilterGroups {
            if ProviderHealth.penaltyActive(addonName: group.group.addon) { basis.manualOnly.insert(group.id) }
            guard group.id.hasPrefix("mediaserver:"), !basis.manualOnly.contains(group.id) else { continue }
            for row in group.rows {
                guard let id = row.stream.mediaServerSelectionID,
                      let hit = mediaServers?.originalHit(row.stream, for: context.mediaServerTarget),
                      hit.multipart == nil, hit.type == (episode ? "episode" : "movie"),
                      let height = hit.resolution else { continue }
                basis.servers[id] = .init(height: height, bytes: hit.sizeBytes,
                                          seconds: hit.durationMS.map { Double($0) / 1000 }, tracks: hit.embeddedTracks)
            }
        }
        return basis
    }

    /// The shortcut is an explicit source tap, never a deferred Watch. Reject a stale
    /// occurrence even when another installation reports identical display text.
    func acceptShortlist(_ offer: SourceShortlist.Offer, publication: ObjectIdentifier,
                         meta: PlaybackMeta, owner: SourcePlaybackNotes.Viewer, filter: String?) -> (CoreStream, URL, SourceOrigin)? {
        let pin = SourcePinStore.shared.effectivePin(.init(metaId: meta.libraryId, isSeries: meta.type == "series"))
        guard !Task.isCancelled, let sourceReasons, ObjectIdentifier(sourceReasons) == publication,
              pendingSignature == nil, let signature = publishedSignature,
              signature == currentPlaybackSignature(context: livePlaybackContext(pin: pin)),
              let basis = shortlistBasis(meta: meta, owner: owner, filter: filter),
              let row = SourceShortlist.current(offer, in: quickFilterGroups),
              !basis.manualOnly.contains(row.groupID), filter == nil || row.groupID == filter,
              !basis.blocked(row.stream), row.stream.infoHash == nil, !row.stream.isTorrent,
              let url = row.stream.playableURL(isEpisode: meta.type == "series"),
              let origin = SourceOrigin.current(for: row.stream, clicked: .init(id: row.groupID, addon: row.addon), groups: groups),
              SourcePlaybackNotes.shared.status(viewer: owner, meta: meta, group: row.groupID, stream: row.stream)?.failure == nil,
              basis.audio == TrackPreferences.$audioLanguagesOverride.withValue(sessionAudioLanguages, operation: {
                  TrackPreferences.current.audioLanguages
              }) else { return nil }
        if let base = origin.engineBase, ProfileStore.shared.isAddonDisabledForActive(base: base) { return nil }
        if let id = row.stream.installedServiceID {
            guard let live = InstalledDebridAccess.shared.selection(id), let base = origin.engineBase,
                  let profile = quickFilterProfileID, let capture = quickFilterCacheCapture,
                  live.slot == InstalledDebridAccess.slot(namespace: capture.scope.storageNamespace, profile: profile,
                                                         transport: base) else { return nil }
        }
        if let id = row.stream.mediaServerSelectionID, basis.servers[id] == nil { return nil }
        if row.stream.isUsenet {
            guard row.stream.usenetURLs.contains(where: basis.cachedUsenet.contains),
                  InstalledDebridAccess.shared.permits(row.stream.installedServiceID, .torBox),
                  StreamRanking.releaseVerdict(row.stream) != .dead else { return nil }
        }
        return (row.stream, url, origin)
    }
}

extension SourceListModel {
    /// Only the secondary, manual list inside a direct provider changes. Keep all
    /// ranked rows, score receipts and selection identities intact. Reuse this
    /// projection until a filter, cache, rank or explicit order change invalidates it.
    func applyingIndexerOrder(to groups: [SourceQuickFilterPolicy.Group]) -> [SourceQuickFilterPolicy.Group] {
        guard nzbOrder != .original, !groups.isEmpty, !context.isKids, !quickFilterSession.manualBest,
              quickFilterProfileID == ProfileStore.shared.activeID,
              let capture = quickFilterCacheCapture, CredentialScopeRegistry.shared.isCurrent(capture),
              let scope = core?.indexerRefusalScope(for: context.metaId) else { return groups }
        if let orderedIndexerRows { return orderedIndexerRows }
        guard let cache = debridCache?.confirmedCacheSnapshot, cache.capture == capture else { return groups }
        let releases = UsenetReleaseMemory.shared.snapshot()
        let refusals = UsenetIndexerRefusals.shared.snapshot(for: scope)
        let result = groups.map { group in
            guard group.id.hasPrefix("nzbindexer:"), group.addonRows.count > 1,
                  group.addonRows.allSatisfy({ $0.stream.indexerEvidence?.scope == scope }) else { return group }
            var display = group
            display.addonRows = nzbOrder.sorted(group.addonRows) { row in
                let stream = row.stream
                let bytes = stream.indexerEvidence?.bytes
                if nzbOrder == .largest || nzbOrder == .smallest {
                    return .init(bytes: bytes, cached: false, status: .unknown)
                }
                let status: NZBDisplayOrder.Fact.Status
                if refusals.penalizes(stream) {
                    status = .failed
                } else {
                    switch StreamRanking.releaseVerdict(stream, in: releases) {
                    case .dead?: status = .failed
                    case .played?: status = releases.releaseOutcomes ? .played : .opened
                    case .opened?: status = .opened
                    case nil: status = .unknown
                    }
                }
                return .init(bytes: bytes, cached: stream.usenetURLs.contains(where: cache.usenetURLs.contains),
                             status: status)
            }
            return display
        }
        orderedIndexerRows = result
        return result
    }
}
