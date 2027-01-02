import Foundation

/// Read-only authority captured before episode work. The profile-selection epoch rejects A -> B -> A;
/// credential and source snapshots reject a same-profile account/provider replacement without depending
/// on the playback mutation queue being idle.
@MainActor
struct EpisodeSourceOwner {
    private let profileID = ProfileStore.shared.activeID
    private let profileEpoch = ContinueWatchingPreferences.selectionEpoch
    private let credential = CredentialScopeRegistry.shared.capture()
    private let inventory: EpisodeSourceInventory?
    private let legacySources: [StreamSource]
    private let authority: @MainActor () -> Bool

    init(core: CoreBridge = .shared, account: StremioAccount) {
        let sources = account.streamSources, epoch = account.credentialBoundaryGeneration
        let addons = account.addons, capabilities = EpisodeSourceInventory(legacyAddons: addons)
        self.init(core: core, legacySources: sources, legacyAddons: addons, legacyIsCurrent: {
            account.credentialBoundaryGeneration == epoch && account.streamSources == sources
                && EpisodeSourceInventory(legacyAddons: account.addons) == capabilities
        })
    }

    init(core: CoreBridge = .shared, legacySources: [StreamSource], legacyAddons: [AddonDescriptor] = [],
         legacyIsCurrent: @escaping @MainActor () -> Bool) {
        let captured = core.captureNativeEpisodeSourceRegistry()
        inventory = captured.flatMap { try? JSONDecoder().decode(EpisodeSourceInventory.self, from: $0.data) }
        self.legacySources = []
        authority = { captured?.isCurrent() == true }
    }

    func providers(seriesID: String?, videoID: String, mediaType: String = "series") -> [EpisodeSourceProvider] {
        if let inventory { return inventory.providers(seriesID: seriesID, videoID: videoID, mediaType: mediaType) }
        return []
    }

    func sources(for videoID: String) -> [StreamSource] {
        inventory?.sources(for: videoID) ?? []
    }

    var installed: [(base: String, name: String)] { inventory?.installed ?? [] }

    var isCurrent: Bool {
        guard !Task.isCancelled && profileID != nil && ProfileStore.shared.activeID == profileID
            && ContinueWatchingPreferences.selectionEpoch == profileEpoch
            && CredentialScopeRegistry.shared.isCurrent(credential)
            && authority() else { return false }
        return inventory != nil
    }
}

/// Decode complete native manifests rather than CoreManifest's display-only subset. Matching mirrors
/// the native manifest contract: nonempty resource types override manifest types; absent prefixes inherit.
struct EpisodeSourceInventory: Decodable, Equatable {
    private struct Descriptor: Decodable, Equatable {
        let transportUrl: String
        let manifest: Manifest
    }
    private struct DescriptorRow: Decodable {
        let value: Descriptor?
        init(from decoder: Decoder) throws { value = try? Descriptor(from: decoder) }
    }
    private struct Manifest: Decodable, Equatable {
        let id: String?
        let name: String
        let types: [String]?
        let idPrefixes: [String]?
        let resources: [Resource]?
    }
    private struct Resource: Decodable, Equatable {
        let name: String
        let types: [String]?
        let idPrefixes: [String]?
        enum CodingKeys: String, CodingKey { case name, types, idPrefixes }
        init(name: String, types: [String]?, idPrefixes: [String]?) {
            self.name = name; self.types = types; self.idPrefixes = idPrefixes
        }
        init(from decoder: Decoder) throws {
            if let name = try? decoder.singleValueContainer().decode(String.self) {
                self.name = name; types = nil; idPrefixes = nil
            } else {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                name = try c.decode(String.self, forKey: .name)
                types = try c.decodeIfPresent([String].self, forKey: .types)
                idPrefixes = try c.decodeIfPresent([String].self, forKey: .idPrefixes)
            }
        }
    }
    private let descriptors: [Descriptor]
    var installed: [(base: String, name: String)] {
        descriptors.map { ($0.transportUrl, $0.manifest.name) }
    }
    init(from decoder: Decoder) throws { descriptors = try decoder.singleValueContainer().decode([DescriptorRow].self).compactMap(\.value) }
    init(legacyAddons: [AddonDescriptor]) {
        descriptors = legacyAddons.map { addon in
            Descriptor(transportUrl: addon.transportUrl, manifest: Manifest(id: addon.manifest.id,
                name: addon.manifest.name, types: addon.manifest.types, idPrefixes: addon.manifest.idPrefixes,
                resources: addon.manifest.resources.map { Resource(name: $0.name, types: $0.types, idPrefixes: $0.idPrefixes) }))
        }
    }
    func sources(for videoID: String) -> [StreamSource] {
        providers(seriesID: nil, videoID: videoID).map(\.source)
    }
    func providers(seriesID: String?, videoID: String, mediaType: String = "series") -> [EpisodeSourceProvider] {
        guard mediaType == "movie" || mediaType == "series" else { return [] }
        return descriptors.compactMap { descriptor in
            let manifest = descriptor.manifest
            func supports(_ name: String, id: String) -> Bool {
                guard !id.isEmpty else { return false }
                return (manifest.resources ?? []).contains(where: { resource in
                    let types = resource.types?.isEmpty == false ? resource.types! : manifest.types ?? []
                    let prefixes = resource.idPrefixes ?? manifest.idPrefixes ?? []
                    return resource.name == name && (types.isEmpty || types.contains(mediaType))
                        && (prefixes.isEmpty || prefixes.contains(where: id.hasPrefix))
                })
            }
            let streamID = supports("stream", id: videoID) ? videoID : nil
            let metadataID = seriesID.flatMap { supports("meta", id: $0) ? $0 : nil }
            guard streamID != nil || metadataID != nil,
                var url = URLComponents(string: descriptor.transportUrl), url.host != nil,
                ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                url.user == nil, url.password == nil, url.fragment == nil else { return nil }
            if url.percentEncodedPath.hasSuffix("/manifest.json") {
                url.percentEncodedPath = String(url.percentEncodedPath.dropLast("/manifest.json".count))
            }
            guard let base = url.string else { return nil }
            return EpisodeSourceProvider(source: StreamSource(base: base, name: manifest.name),
                                         videoID: videoID, streamID: streamID, metadataID: metadataID)
        }
    }
}

/// Immutable, resource-specific eligibility for one exact title and video. Metadata-only addons never
/// acquire a stream capability, and a legacy source without a manifest remains stream-only.
struct EpisodeSourceProvider: Equatable, Sendable {
    let source: StreamSource
    let videoID: String
    let streamID: String?
    let metadataID: String?
    /// Nil permits a label-only preference. A watched installation is exact even if its label is shared.
    var matchesWatchedInstallation: Bool? = nil
}

/// An in-memory, task-scoped handoff, never a global cache or a PlayerEpisodeStream schema change.
@MainActor final class EpisodeSourceReceipt {
    let videoID: String
    let owner: EpisodeSourceOwner
    /// Only the player that proved an immediate successor may arm this cold attempt.
    /// Its selected rows never enter a prepared pick or another episode's lookup.
    struct DirectNext {
        let seriesID: String
        let title: String
        let season: Int
        let episode: Int
        let current: CoreStream
        let excluded: Set<URL>
        let audio: String
        var episodeTitle: String?
        var ranked: [CoreStream] = []
        // Memory-only negative evidence. A retry cannot open or restore the refused link.
        struct RefusedFile {
            enum Cause { case unavailable, wrongFile, audio }
            let cause: Cause
            let location: Int?
            let filename: Int?
            let videoHash: Int?
        }
        var rejected: [RefusedFile] = []
        var failedOpenings: Int { rejected.filter { $0.cause != .audio }.count }
        var issuedFreshResolution: CoreStream?
        var issuedLabel: (season: Int, episode: Int)?
        var issuedResolutionURL: URL?
        var issuedInstallation: String?
        // The player can mount the incoming file before the identity commits.
        // Retain the verified outgoing reference only for this transition.
        var watchedURL: URL?
        var numberedCurrent = false
        var currentCachedService: DebridService?
        // A known hit vetoes raw fallback. Only a verified live reference can authorize it.
        var peerCachedHashes: Set<String> = []
        var selectedByViewer = false
        var followsFileCount = false
        var crossesGap = false
        var opensSeason = false // the very next episode, and the first of its season
        var watchedEpisode: Int?
    }
    // One selection belongs to a single pending reply. Changing the episode,
    // exclusions, issued file, or accepted groups invalidates its duplicate checks.
    var previousMeta: PlaybackMeta?
    private(set) var nextRevision: UInt = 0
    /// A single ordinary file, never the add-on's whole answer. The viewer,
    /// source and choice must still agree when Next consumes it.
    @MainActor final class PreparedNext {
        let owner: EpisodeSourceOwner
        let source: PlaybackMeta
        let current: CoreStream
        let choice: SeriesSourceSticky.Snapshot
        let videoID: String
        let row: CoreStream
        let base: String
        let kids: Bool
        private let saved = Date()
        private let until = ProcessInfo.processInfo.systemUptime + 120
        private(set) var deadline: TimeInterval?
        private var claimed = false

        init(owner: EpisodeSourceOwner, source: PlaybackMeta, current: CoreStream, choice: SeriesSourceSticky.Snapshot,
             videoID: String, row: CoreStream, base: String, kids: Bool) {
            self.owner = owner
            self.source = source
            self.current = current
            self.choice = choice
            self.videoID = videoID
            self.row = row
            self.base = base
            self.kids = kids
        }

        var isFresh: Bool {
            let now = ProcessInfo.processInfo.systemUptime
            return owner.isCurrent && (0..<120).contains(Date().timeIntervalSince(saved)) &&
                now < until && now < (deadline ?? .infinity)
        }

        func claim(deadline: TimeInterval?) -> Bool {
            guard !claimed, isFresh else { return false }
            claimed = true
            self.deadline = deadline
            return isFresh
        }
    }

    var preparedAlternate: PreparedNext?
    var offeredNext: (choice: SeriesSourceSticky.Snapshot, row: CoreStream, label: (season: Int, episode: Int),
                      kids: Bool, held: PreparedNext?)?
    var directNext: DirectNext? {
        didSet {
            checkedMembers = nil
            offeredNext = nil
            nextRevision &+= 1
        }
    }
    var checkedMembers: (choice: SeriesSourceSticky.Snapshot, rows: [CoreStream])?
    func watchedReply(seriesID: String, requiringFresh: Bool = false) -> CoreStreamSourceGroup? {
        guard let pending, pending.seriesID == seriesID, pending.provider.streamID == videoID,
              pending.provider.matchesWatchedInstallation == true,
              !requiringFresh || (pending.provider.source.base == pending.group.id &&
                  ProcessInfo.processInfo.systemUptime < pending.deadline) else { return nil }
        return pending.group
    }
    private(set) var groups: [CoreStreamSourceGroup]?
    private typealias Reply = (seriesID: String, provider: EpisodeSourceProvider, group: CoreStreamSourceGroup,
                               deadline: TimeInterval)
    private var pending: Reply?
    private var remaining: Reply?
    /// The complete answer a prepared pick was chosen from. A prepared start opens that pick without asking
    /// the add-on, so this is all a failed opening has until the add-on answers again.
    private struct PreparedAnswer {
        let seriesID: String
        let group: CoreStreamSourceGroup
        let deadline: TimeInterval
        var retries = 0
        var unanswered = false
    }
    private var prepared: PreparedAnswer?
    /// Long enough for every retry of one opening. The pick itself was checked for age when it started.
    private static let preparedAnswerLifetime: TimeInterval = 5 * 60
    /// Copies of the prepared answer that may be tried before the add-on is asked again.
    private static let preparedRetriesBeforeAsking = 2
    /// The rows now offered were kept from preparation. They cannot prove that the add-on has nothing else.
    private(set) var answeredFromPreparation = false
    /// They are offered although the add-on was not asked. It may still have the right file at a new address.
    private(set) var keptWithoutAsking = false
    /// The add-on was asked for this opening and sent nothing in time.
    private(set) var isUnanswered = false
    /// The rows now offered are what an earlier answer left. The add-on was not asked for this opening yet.
    private(set) var reusesAnswer = false

    /// Never fills the panel and never counts as this advance's own reply until a retry takes it.
    func keepPrepared(_ group: CoreStreamSourceGroup?, seriesID: String) {
        guard let group, owner.isCurrent, group.streams.count > 1 else { return }
        prepared = .init(seriesID: seriesID, group: group,
                         deadline: ProcessInfo.processInfo.systemUptime + Self.preparedAnswerLifetime)
    }

    /// `unanswered`: the add-on was asked again and had nothing in time, so the kept rows stay in use.
    func preparedReply(seriesID: String, provider: EpisodeSourceProvider,
                       unanswered: Bool = false) -> CoreStreamSourceGroup? {
        guard owner.isCurrent, let kept = prepared, kept.seriesID == seriesID,
              unanswered || kept.unanswered || kept.retries < Self.preparedRetriesBeforeAsking,
              provider.matchesWatchedInstallation == true, provider.streamID == videoID,
              provider.videoID == videoID, provider.source.base == kept.group.id,
              ProcessInfo.processInfo.systemUptime < kept.deadline else { return nil }
        acceptWatched(kept.group, seriesID: seriesID, provider: provider, deadline: kept.deadline)
        prepared?.retries += 1
        if unanswered { prepared?.unanswered = true }
        answeredFromPreparation = true
        reusesAnswer = true
        keptWithoutAsking = !unanswered && !kept.unanswered
        return kept.group
    }

    /// The add-on sent nothing in time. Rows kept from preparation go on, when there are any.
    /// `provider` is nil when more than one installation could have given them.
    func acceptSilence(seriesID: String, provider: EpisodeSourceProvider?, retryDeadline: TimeInterval? = nil) -> CoreStreamSourceGroup? {
        // The listing deadline on the first answer can expire during the second request.
        // Keep its whole inventory for the last eight seconds reserved for opening a file.
        if let retryDeadline, let provider, let first = pending, first.seriesID == seriesID, first.provider == provider,
           provider.matchesWatchedInstallation == true, provider.streamID == videoID, provider.source.base == first.group.id,
           owner.isCurrent, !reusesAnswer, directNext?.rejected.isEmpty == true, directNext?.issuedFreshResolution == nil,
           ProcessInfo.processInfo.systemUptime < retryDeadline + 8 {
            acceptWatched(first.group, seriesID: seriesID, provider: provider, deadline: retryDeadline + 8)
            isUnanswered = true
            return first.group
        }
        let kept = provider.flatMap { preparedReply(seriesID: seriesID, provider: $0, unanswered: true) }
        if kept == nil { accept([], videoID: videoID) }
        isUnanswered = true
        return kept
    }

    /// The add-on answered again, but with nothing that fits, such as a notice sent as a source. The kept rows go on
    /// as they do after no answer at all.
    func returnToPrepared() -> Bool {
        guard !answeredFromPreparation, let kept = prepared,
              ProcessInfo.processInfo.systemUptime < kept.deadline else { return false }
        prepared?.unanswered = true
        return true
    }

    // Only an unexpired answer to this very advance may save a second network
    // trip. This carries the complete inventory for duplicate checks, never a pick.
    func inheritRemaining(from prior: EpisodeSourceReceipt) {
        guard let target = directNext, let last = target.rejected.last,
              prior.owner.isCurrent, prior.videoID == videoID else { return }
        if prior.prepared?.seriesID == target.seriesID {
            prepared = prior.prepared
            prior.prepared = nil
        }
        // The refused file named no language or the wrong one. Its siblings wait until the add-on was asked.
        defer { if last.cause == .audio { prepared?.retries = Self.preparedRetriesBeforeAsking } }
        guard !prior.answeredFromPreparation, let reply = prior.pending,
              reply.seriesID == target.seriesID, reply.group.streams.count > 1 else { return }
        prior.pending = nil
        if last.cause != .audio, ProcessInfo.processInfo.systemUptime < reply.deadline {
            remaining = reply
        } else {
            // Two players can need longer for a dead link than the search was allowed. What the add-on sent last is
            // then kept like a prepared answer, by the same rules. It is newer than the one from preparation.
            prepared = .init(seriesID: reply.seriesID, group: reply.group, deadline: reply.deadline + Self.preparedAnswerLifetime)
        }
    }

    func remainingReply(seriesID: String, provider: EpisodeSourceProvider) -> CoreStreamSourceGroup? {
        defer { remaining = nil }
        guard remaining != nil else { return preparedReply(seriesID: seriesID, provider: provider) }
        guard owner.isCurrent, let reply = remaining, reply.seriesID == seriesID, reply.provider == provider,
              provider.matchesWatchedInstallation == true, provider.streamID == videoID,
              provider.videoID == videoID, provider.source.base == reply.group.id,
              ProcessInfo.processInfo.systemUptime < reply.deadline else { return nil }
        acceptWatched(reply.group, seriesID: seriesID, provider: provider, deadline: reply.deadline)
        reusesAnswer = true
        return reply.group
    }
    fileprivate var panelReads: EpisodeSourceCollection.PanelReads?
    func cancelPanelReads() { panelReads = nil }
    var needsPanel: Bool { groups == nil || pending != nil }

    init(videoID: String, owner: EpisodeSourceOwner) { self.videoID = videoID; self.owner = owner }
    func accept(_ groups: [CoreStreamSourceGroup], videoID: String) {
        guard self.videoID == videoID, owner.isCurrent else { return }
        directNext?.ranked = []
        remaining = nil
        answeredFromPreparation = false
        keptWithoutAsking = false
        isUnanswered = false
        reusesAnswer = false
        self.groups = groups
        panelReads = nil
        pending = nil
    }

    /// A cold advance fetched every resource from the only installation eligible for
    /// automatic selection. Hand its reply to this same player's full picker once.
    func acceptWatched(_ group: CoreStreamSourceGroup, seriesID: String,
                       provider: EpisodeSourceProvider, deadline: TimeInterval) {
        guard videoID == provider.videoID, owner.isCurrent else { return }
        directNext?.ranked = []
        remaining = nil
        answeredFromPreparation = false
        keptWithoutAsking = false
        isUnanswered = false
        reusesAnswer = false
        panelReads = nil
        groups = EpisodeSourceCollection.displayGroups([group])
        pending = (seriesID, provider, group, deadline)
    }

    func takeWatched(seriesID: String, videoID: String, providers: [EpisodeSourceProvider]) -> CoreStreamSourceGroup? {
        defer { pending = nil; panelReads = nil }
        // The list shows what the add-on has now, never what it had at preparation.
        guard !answeredFromPreparation, let pending, owner.isCurrent, self.videoID == videoID, pending.seriesID == seriesID,
              ProcessInfo.processInfo.systemUptime < pending.deadline, providers.contains(pending.provider),
              providers.filter({ $0.source.base == pending.group.id }).count == 1 else { return nil }
        return pending.group
    }
}

enum EpisodeRefindCompletionPolicy {
    enum Action { case ignore, clear, restoreFailure }
    static func action(attempt: UUID, active: UUID?, sameMediaGeneration: Bool,
                       sameTarget: Bool, exited: Bool, cancelled: Bool) -> Action {
        guard active == attempt else { return .ignore }
        return sameMediaGeneration && sameTarget && !exited && !cancelled ? .restoreFailure : .clear
    }
}

/// No CoreBridge input: resolving E+1 must never replace the mounted episode's shared detail slot.
/// Each call owns its auxiliary publishers, so cancellation/ABA cleanup cannot clear another request.
enum EpisodeSourceCollection {
    @TaskLocal static var receipt: EpisodeSourceReceipt?
    /// The iOS and Mac preparer lives outside the player. Scope provider comparison
    /// to this one warm request, without adding the active URL to a saved pick.
    @TaskLocal static var preparingAlternate: EpisodeSourceReceipt?
    @TaskLocal static var preparingFrom: (stream: CoreStream?, meta: PlaybackMeta?)?

    enum Purpose {
        case all
        case advance(EpisodeSourceReceipt?)
        case remaining(EpisodeSourceReceipt?)
    }

    /// One add-on resource answer. The HTTP status is kept so the binge diagnostics can say why the
    /// remembered add-on supplied nothing.
    enum Reply: Sendable {
        /// The add-on answered with this status; `group` holds the episode's rows, nil when it had none.
        case answered(statusCode: Int, group: CoreStreamSourceGroup?)
        /// The request's own timeout ended it.
        case timedOut
        /// No usable answer: an invalid address, a transport error or a cancellation.
        case failed

        var group: CoreStreamSourceGroup? {
            if case .answered(_, let group) = self { return group }
            return nil
        }
    }

    /// What the remembered add-on contributed to one collection. Logged once per collection, by token only.
    enum WantedAddonOutcome: Equatable, Sendable {
        /// No installed add-on carries the remembered name (not installed, or renamed).
        case notInstalled
        /// Installed, but it serves neither streams nor metadata for this video.
        case noRequest
        case rows(Int)
        /// A 2xx answer with no rows for the episode.
        case empty(statusCode: Int)
        case httpStatus(Int)
        case failed
        case timedOut
        /// The shared batch ended before the remembered add-on's own cap.
        case batchCut
        /// The attempt itself was cancelled.
        case cancelled

        /// Rows win. Otherwise the first reason the answer was not a clean empty one: the attempt's own
        /// cancellation, a request with no reply (the batch or its own cap ended it), a request timeout, a
        /// refusal, a transport failure. A clean 2xx answer with no rows for the episode comes last.
        static func classify(rows: Int, replies: [Reply?], cancelled: Bool, cutByBatch: Bool) -> WantedAddonOutcome {
            if rows > 0 { return .rows(rows) }
            guard !replies.isEmpty else { return .noRequest }
            if cancelled { return .cancelled }
            var empty: Int?
            var refused: Int?
            var unanswered = false
            var timedOut = false
            var failed = false
            for reply in replies {
                switch reply {
                case .answered(let statusCode, _)?:
                    if (200..<300).contains(statusCode) { empty = empty ?? statusCode } else { refused = refused ?? statusCode }
                case .timedOut?: timedOut = true
                case .failed?: failed = true
                case nil: unanswered = true
                }
            }
            if unanswered { return cutByBatch ? .batchCut : .timedOut }
            if timedOut { return .timedOut }
            if let refused { return .httpStatus(refused) }
            if failed { return .failed }
            return .empty(statusCode: empty ?? 0)
        }

        var logValue: String {
            switch self {
            case .notInstalled: return "notInstalled"
            case .noRequest: return "noRequest"
            case .rows(let count): return "rows:\(count)"
            case .empty(let statusCode): return "empty:\(statusCode)"
            case .httpStatus(let statusCode): return "http:\(statusCode)"
            case .failed: return "failed"
            case .timedOut: return "timeout"
            case .batchCut: return "batchCut"
            case .cancelled: return "cancelled"
            }
        }
    }

    typealias Fetch = @Sendable (StreamSource, String, TimeInterval) async -> Reply
    typealias MetadataFetch = @Sendable (StreamSource, String, String, TimeInterval) async -> Reply
    /// The one installation an advance asks, when it is known which one played the episode before.
    static func watchedAlone(in providers: [EpisodeSourceProvider], videoID: String) -> EpisodeSourceProvider? {
        let matching = providers.filter { $0.matchesWatchedInstallation == true }
        guard matching.count == 1, let watched = matching.first, watched.videoID == videoID,
              providers.allSatisfy({ $0.matchesWatchedInstallation != nil }) else { return nil }
        return watched
    }

    @MainActor
    static func collect(seriesID: String, videoID: String, season: Int?, episode: Int?, title: String?,
                        defaultVideoID: String? = nil, sources: [StreamSource], wantedAddon: String?,
                        deadline: TimeInterval, isSignedIn: Bool,
                        fetch: Fetch? = nil,
                        isCurrent: () -> Bool) async -> [CoreStreamSourceGroup]? {
        await collect(seriesID: seriesID, videoID: videoID, season: season, episode: episode, title: title,
            defaultVideoID: defaultVideoID,
            providers: sources.map { EpisodeSourceProvider(source: $0, videoID: videoID, streamID: videoID, metadataID: nil) },
            wantedAddon: wantedAddon, deadline: deadline, isSignedIn: isSignedIn, fetch: fetch, isCurrent: isCurrent)
    }

    @MainActor
    static func collect(seriesID: String, videoID: String, season: Int?, episode: Int?, title: String?,
                        indexSeasonFallback: Int? = nil, defaultVideoID: String? = nil,
                        providers: [EpisodeSourceProvider], wantedAddon: String?,
                        deadline: TimeInterval, isSignedIn: Bool, purpose: Purpose = .all, refind: Bool = false,
                        patience: TimeInterval = NextEpisodePreparationBudget.foregroundWantedAddonFetchBudget,
                        fetch: Fetch? = nil,
                        fetchMetadata: MetadataFetch? = nil,
                        isCurrent: () -> Bool) async -> [CoreStreamSourceGroup]? {
        guard !Task.isCancelled, isCurrent(), deadline > ProcessInfo.processInfo.systemUptime else {
            if case .remaining(let handoff) = purpose { handoff?.cancelPanelReads() }
            return nil
        }
        // A snapshot is usable only for the title whose owner admitted this request.
        let exactProviders = providers.map {
            EpisodeSourceProvider(source: $0.source, videoID: $0.videoID, streamID: $0.streamID,
                                  metadataID: $0.metadataID == seriesID ? $0.metadataID : nil,
                                  matchesWatchedInstallation: $0.matchesWatchedInstallation)
        }
        // Only automaticGroups callers opt in. A label, ambiguous installation or
        // an ordinary picker still collects the full inventory. Never cut either
        // resource of the watched provider short on the strength of the other.
        if case .advance(let handoff) = purpose {
            if let handoff, handoff.videoID != videoID || !handoff.owner.isCurrent { return nil }
            if let previous = handoff?.panelReads {
                handoff?.panelReads = nil
                await previous.stop()
                guard !Task.isCancelled, isCurrent(), handoff?.owner.isCurrent == true else { return nil }
            }
            if let watched = watchedAlone(in: exactProviders, videoID: videoID) {
                if !refind, exactProviders.filter({ $0.source.base == watched.source.base }).count == 1,
                   let reply = handoff?.remainingReply(seriesID: seriesID, provider: watched) {
                    DiagnosticsLog.log("binge", "checking remaining mirrors in the current episode reply")
                    return displayGroups([reply])
                }
                async let selection = rawGroups(providers: [watched], episodeID: videoID, wantedAddon: wantedAddon,
                    deadline: deadline, attemptSequence: refind ? 2 : 1, fetchBudget: SourceSettlementPolicy.maximumWait,
                    wantedAddonReserve: 0, prior: nil, owner: handoff?.owner, patience: patience, fetch: fetch, fetchMetadata: fetchMetadata)
                // Only a demanded advance with an owned picker can use spare native slots.
                // Keep auxiliary sources and any subsequent wave behind the player's normal
                // presentation fence. These replies never participate in automatic selection.
                let reads: PanelReads?
                if let handoff, !refind, exactProviders.count > 1,
                   exactProviders.filter({ $0.source.base == watched.source.base }).count == 1 {
                    reads = PanelReads(providers: exactProviders, watched: watched, owner: handoff.owner,
                                       deadline: deadline, fetch: fetch, fetchMetadata: fetchMetadata)
                } else {
                    reads = nil
                }
                let groups = await selection
                guard !Task.isCancelled, isCurrent(), handoff?.owner.isCurrent != false else {
                    await reads?.stop()
                    return nil
                }
                if let group = groups.first {
                    handoff?.acceptWatched(group, seriesID: seriesID, provider: watched, deadline: deadline)
                    handoff?.panelReads = reads
                } else {
                    await reads?.stop()
                    guard !Task.isCancelled, isCurrent(), handoff?.owner.isCurrent != false else { return nil }
                    let isOnly = exactProviders.filter { $0.source.base == watched.source.base }.count == 1
                    if let kept = handoff?.acceptSilence(seriesID: seriesID, provider: isOnly ? watched : nil,
                                                         retryDeadline: refind ? deadline : nil) {
                        DiagnosticsLog.log("binge", "no new answer in time, keeping the previous listing")
                        return displayGroups([kept])
                    }
                }
                return displayGroups(groups)
            }
        }
        let prior: CoreStreamSourceGroup?
        let reads: PanelReads?
        let owner: EpisodeSourceOwner?
        if case .remaining(let handoff) = purpose {
            owner = handoff?.owner
            let started = handoff?.panelReads
            let reply = handoff?.takeWatched(seriesID: seriesID, videoID: videoID, providers: exactProviders)
            prior = refind ? nil : reply
            if prior != nil, started?.providers == exactProviders {
                reads = started
            } else {
                await started?.stop()
                guard !Task.isCancelled, isCurrent(), handoff?.owner.isCurrent != false else { return nil }
                reads = nil
            }
        } else {
            owner = nil
            prior = nil
            reads = nil
        }
        let torbox = TorBoxSearchSource(), sourceIndex = SourceIndexServeSource(), mediaServers = MediaServerSource()
        defer { torbox.clearResults(); sourceIndex.clearResults(); mediaServers.clearResults() }
        let roles = SourceIndexIdentity.Roles(catalogID: seriesID, defaultVideoID: defaultVideoID,
                                               currentVideoID: videoID, kind: .series)
        let titleID = SourceIndexIdentity.resolve(roles).titleID
        let target = SourceIndexIdentity.publicationTarget(roles, season: season ?? indexSeasonFallback, episode: episode)
        let mediaTarget = SourceIndexIdentity.mediaServerTarget(preferring: target, metaID: seriesID, videoID: videoID,
                                                               season: season, episode: episode)
        // Only the requested provider can use an extended deadline. Other providers and
        // auxiliary sources retain their ordinary settlement window.
        let auxiliaryDeadline = min(deadline, ProcessInfo.processInfo.systemUptime + SourceSettlementPolicy.maximumWait)
        async let raw = rawGroups(providers: exactProviders, episodeID: videoID, wantedAddon: wantedAddon,
                                 deadline: deadline, attemptSequence: refind ? 2 : 1, fetchBudget: SourceSettlementPolicy.maximumWait,
                                 wantedAddonReserve: 0, prior: prior, reads: reads, owner: owner, patience: patience,
                                 fetch: fetch, fetchMetadata: fetchMetadata)
        AuxiliarySourcePipeline.refresh(target: target, torBox: torbox, sourceIndex: sourceIndex, isSignedIn: isSignedIn)
        mediaServers.refresh(imdb: titleID, season: season, episode: episode, title: title, publicationTarget: mediaTarget)
        while !Task.isCancelled && isCurrent() {
            let expired = ProcessInfo.processInfo.systemUptime >= auxiliaryDeadline
            let auxiliary = [torbox.settlementState(for: target), sourceIndex.settlementState(for: target),
                             mediaServers.settlementState(for: mediaTarget)]
            let decision = SourceSettlementPolicy.decide(raw: .terminal, auxiliary: auxiliary, deadlineExpired: expired)
            if decision.isSettled {
                #if canImport(VortxEngine)
                if SourceDecisions.settlementEnabled {
                    let current = isCurrent() && !Task.isCancelled
                    let answer = await Task.detached(priority: .utility) {
                        SourceDecisions.settlement(current: current, pending: decision == .settledDeadline,
                                                   deadline: expired)
                    }.value
                    guard answer != "wait" else { return nil }
                }
                #endif
                break
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return nil }
        }
        guard !Task.isCancelled, isCurrent() else { return nil }
        var groups = await raw
        guard !Task.isCancelled, isCurrent(), reads?.owner.isCurrent != false else { return nil }
        groups = TorBoxSearchSource.merge(authorizedBy: SourceIndexIdentity.mergeAuthorization(published: torbox.publishedTarget, page: target), torbox.streams, into: groups)
        groups = SourceIndexServeSource.merge(authorizedBy: SourceIndexIdentity.mergeAuthorization(published: sourceIndex.publishedTarget, page: target), sourceIndex.streams, into: groups)
        groups = MediaServerSource.merge(authorizedBy: SourceIndexIdentity.mediaServerMergeAuthorization(published: mediaServers.publishedTarget, page: mediaTarget), mediaServers.settledGroups, into: groups)
        let result = displayGroups(groups)
        if case .advance(let handoff) = purpose {
            guard handoff?.owner.isCurrent != false else { return nil }
            handoff?.accept(result, videoID: videoID)
        } else {
            receipt?.accept(result, videoID: videoID)
        }
        return result
    }

    static func displayGroups(_ groups: [CoreStreamSourceGroup]) -> [CoreStreamSourceGroup] {
        guard PlaybackSettings.directLinksOnly else { return groups }
        return groups.compactMap { group in
            let streams = group.streams.filter { !$0.isTorrent }
            return streams.isEmpty ? nil : CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: streams)
        }
    }

    /// The same rotated, bounded pool serves preload and fallback. Completion order never becomes rank order.
    static func rawGroups(sources: [StreamSource], episodeID: String, wantedAddon: String?, deadline: TimeInterval,
                          attemptSequence: Int = 1,
                          fetchBudget: TimeInterval = NextEpisodePreparationBudget.addonFetchBudget,
                          wantedAddonReserve: TimeInterval? = NextEpisodePreparationBudget.wantedAddonResolutionReserve,
                          fetch: Fetch? = nil) async -> [CoreStreamSourceGroup] {
        await rawGroups(providers: sources.map { EpisodeSourceProvider(source: $0, videoID: episodeID, streamID: episodeID, metadataID: nil) },
                        episodeID: episodeID, wantedAddon: wantedAddon, deadline: deadline,
                        attemptSequence: attemptSequence, fetchBudget: fetchBudget,
                        wantedAddonReserve: wantedAddonReserve, fetch: fetch)
    }

    fileprivate struct ResourceWork: Equatable, Sendable {
        let providerIndex: Int
        let source: StreamSource
        let metadataID: String?

        static func requests(_ provider: EpisodeSourceProvider, index: Int, episodeID: String) -> [Self] {
            guard provider.videoID == episodeID else { return [] }
            var requests: [Self] = []
            if let metadataID = provider.metadataID, !metadataID.isEmpty {
                requests.append(Self(providerIndex: index, source: provider.source, metadataID: metadataID))
            }
            if provider.streamID == episodeID {
                requests.append(Self(providerIndex: index, source: provider.source, metadataID: nil))
            }
            return requests
        }

        func perform(episodeID: String, timeout: TimeInterval, refind: Bool,
                     fetch: Fetch?, fetchMetadata: MetadataFetch?) async -> Reply {
            if let metadataID {
                if let fetchMetadata { return await fetchMetadata(source, metadataID, episodeID, timeout) }
                return await fetchMetadataStreams(source, titleID: metadataID, episodeID: episodeID,
                                                  timeout: timeout, refind: refind)
            }
            if let fetch { return await fetch(source, episodeID, timeout) }
            return await fetchStreams(source, episodeID: episodeID, timeout: timeout, refind: refind)
        }
    }

    /// Start only the prefix that the ordinary picker would admit alongside the watched
    /// resources. At hydration those same requests take their usual slots in the sliding
    /// window, so even a large registry keeps the full width without a second producer.
    fileprivate final class PanelReads: Sendable {
        let providers: [EpisodeSourceProvider]
        let owner: EpisodeSourceOwner
        private let work: [(ResourceWork, Task<Reply, Never>)]

        init?(providers: [EpisodeSourceProvider], watched: EpisodeSourceProvider, owner: EpisodeSourceOwner,
              deadline: TimeInterval, fetch: Fetch?, fetchMetadata: MetadataFetch?) {
            self.providers = providers
            self.owner = owner
            let episodeID = watched.videoID
            let reserved = ResourceWork.requests(watched, index: 0, episodeID: episodeID).count
            guard !episodeID.isEmpty, reserved > 0 else { return nil }
            let available = max(0, NextEpisodePreparationBudget.addonConcurrencyLimit - reserved)
            let requests = providers.indices.lazy.filter { providers[$0] != watched }.flatMap {
                ResourceWork.requests(providers[$0], index: $0, episodeID: episodeID)
            }
            let timeout = NextEpisodePreparationBudget.addonRequestTimeout
            let end = min(deadline, ProcessInfo.processInfo.systemUptime + timeout)
            work = requests.prefix(available).map { request in
                // Don't inherit the receipt via the player task's task-local storage.
                let task = Task.detached(priority: .utility) { () -> Reply in
                    guard !Task.isCancelled, await owner.isCurrent else { return .failed }
                    return await BoundedPreloadWorkPool.valueBeforeDeadline(end) {
                        await request.perform(episodeID: episodeID, timeout: timeout, refind: false,
                                              fetch: fetch, fetchMetadata: fetchMetadata)
                    } ?? .timedOut
                }
                return (request, task)
            }
        }

        func cancel() { for (_, task) in work { task.cancel() } }
        func stop() async {
            cancel()
            for (_, task) in work { _ = await task.value }
        }
        deinit { cancel() }

        fileprivate func result(for request: ResourceWork) async -> Reply? {
            guard let task = work.first(where: { $0.0 == request })?.1 else { return nil }
            return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        }
    }

    /// `wantedAddonReserve` lets the remembered add-on answer after the shared batch, up to the deadline less
    /// that reserve (`NextEpisodePreparationBudget.wantedAddonWindow`). Nil keeps it inside the batch.
    static func rawGroups(providers: [EpisodeSourceProvider], episodeID: String, wantedAddon: String?, deadline: TimeInterval,
                          attemptSequence: Int = 1,
                          fetchBudget: TimeInterval = NextEpisodePreparationBudget.addonFetchBudget,
                          wantedAddonReserve: TimeInterval? = NextEpisodePreparationBudget.wantedAddonResolutionReserve,
                          patience: TimeInterval = NextEpisodePreparationBudget.foregroundWantedAddonFetchBudget,
                          fetch: Fetch? = nil,
                          fetchMetadata: MetadataFetch? = nil) async -> [CoreStreamSourceGroup] {
        await rawGroups(providers: providers, episodeID: episodeID, wantedAddon: wantedAddon, deadline: deadline,
                        attemptSequence: attemptSequence, fetchBudget: fetchBudget, wantedAddonReserve: wantedAddonReserve,
                        prior: nil, patience: patience, fetch: fetch, fetchMetadata: fetchMetadata)
    }

    private static func rawGroups(providers: [EpisodeSourceProvider], episodeID: String, wantedAddon: String?,
                                  deadline: TimeInterval, attemptSequence: Int, fetchBudget: TimeInterval,
                                  wantedAddonReserve: TimeInterval?, prior: CoreStreamSourceGroup?, reads: PanelReads? = nil,
                                  owner: EpisodeSourceOwner? = nil,
                                  patience: TimeInterval = NextEpisodePreparationBudget.foregroundWantedAddonFetchBudget,
                                  fetch: Fetch?, fetchMetadata: MetadataFetch?) async -> [CoreStreamSourceGroup] {
        let started = ProcessInfo.processInfo.systemUptime
        let untilDeadline = deadline - ProcessInfo.processInfo.systemUptime
        let remaining = max(0, min(fetchBudget, untilDeadline))
        guard remaining > 0, !Task.isCancelled, !episodeID.isEmpty else { return [] }
        let reused = prior.flatMap { group in providers.firstIndex { $0.source.base == group.id && $0.videoID == episodeID } }
        let wantedIndex = wantedAddon.flatMap { wanted in
            providers.firstIndex {
                $0.matchesWatchedInstallation ?? ($0.source.name.caseInsensitiveCompare(wanted) == .orderedSame)
            }
        }
        let requestCap: @Sendable (ResourceWork) -> TimeInterval = { request in
            // Legacy choices identify a label only. Each namesake keeps its in-batch allowance,
            // while only one provider can extend beyond the shared deadline.
            let match = providers[request.providerIndex].matchesWatchedInstallation
            return NextEpisodePreparationBudget.requestTimeout(addon: request.source.name,
                wantedAddon: match == nil ? wantedAddon : (request.providerIndex == wantedIndex ? request.source.name : nil))
        }
        let order = PreloadProviderRotation.order(count: providers.count, attemptSequence: attemptSequence,
            stride: NextEpisodePreparationBudget.providerRotationStride,
            prioritizedIndex: wantedIndex)
        // Pool resource requests, rather than doubling network concurrency for mixed-capability providers.
        // Metadata precedes stream within each provider, matching the existing detail projection contract.
        let work = order.flatMap { index -> [ResourceWork] in
            guard index != reused else { return [] }
            return ResourceWork.requests(providers[index], index: index, episodeID: episodeID)
        }
        // The remembered add-on is often an aggregator slower than the shared batch. When the attempt leaves it
        // more time than the batch, its requests run beside the batch until the deadline less the resolution
        // reserve. The batch keeps every other add-on's request cap and narrows by the remembered add-on's
        // requests, so the device still runs at most five add-on requests at once.
        let window: TimeInterval? = if wantedIndex == nil { nil } else {
            NextEpisodePreparationBudget.wantedAddonWindow(batch: remaining, untilDeadline: untilDeadline,
                                                           reserve: wantedAddonReserve)
        }
        var batchWork: [ResourceWork] = []
        var windowWork: [ResourceWork] = []
        for request in work {
            if window != nil && request.providerIndex == wantedIndex { windowWork.append(request) } else { batchWork.append(request) }
        }
        let perform: @Sendable (ResourceWork, TimeInterval, Bool) async -> Reply = { request, timeout, again in
            // Somebody else may be watching by now.
            if again, await owner?.isCurrent == false { return .failed }
            if let reads, !again {
                guard await reads.owner.isCurrent else { return .failed }
                if let result = await reads.result(for: request) { return result }
            }
            return await request.perform(episodeID: episodeID, timeout: timeout, refind: again || attemptSequence > 1,
                                         fetch: fetch, fetchMetadata: fetchMetadata)
        }
        let ownWindow = window ?? 0
        // Somebody waits for this answer. The details of the series may not hold back a listing that is already there,
        // and a listing that says nothing for this long is asked for once more.
        let isPatient = wantedAddonReserve != 0 || ownWindow <= patience
        let listsStreams = windowWork.contains { $0.metadataID == nil }
        let ownTimeout: @Sendable (ResourceWork) -> TimeInterval = { request in
            isPatient || request.metadataID == nil || !listsStreams ? ownWindow : patience
        }
        async let windowReplies: [Reply?] = BoundedPreloadWorkPool.map(windowWork,
            limit: windowWork.count,
            timeoutNanoseconds: UInt64(ownWindow * 1_000_000_000),
            operationTimeoutFor: { UInt64(ownTimeout($0) * 1_000_000_000) }
        ) { (request: ResourceWork) async -> Reply? in
            guard !isPatient, request.metadataID == nil else { return await perform(request, ownTimeout(request), false) }
            return await BoundedPreloadWorkPool.askingAgain(after: patience, isUseful: { $0.group != nil }) { again in
                await perform(request, again ? ownWindow - patience : ownWindow, again)
            }
        }
        let batchReplies: [Reply?] = await BoundedPreloadWorkPool.map(batchWork,
            limit: max(1, NextEpisodePreparationBudget.addonConcurrencyLimit - windowWork.count),
            timeoutNanoseconds: UInt64(remaining * 1_000_000_000),
            operationTimeoutFor: { (request: ResourceWork) -> UInt64? in
                UInt64(requestCap(request) * 1_000_000_000)
            }
        ) { (request: ResourceWork) async -> Reply? in
            await perform(request, requestCap(request), false)
        }
        let answered = Array(zip(batchWork, batchReplies)) + Array(zip(windowWork, await windowReplies))
        var groups = Array<CoreStreamSourceGroup?>(repeating: nil, count: providers.count)
        if let reused { groups[reused] = prior }
        for (request, reply) in answered {
            guard let result = reply?.group, !result.streams.isEmpty else { continue }
            let index = request.providerIndex, source = request.source
            // A short reply costs less to scan than to index. For larger replies start from an
            // empty group on first contact so duplicates within that reply are removed too.
            if result.streams.count > 16 {
                let prior = groups[index] ?? CoreStreamSourceGroup(id: source.base, addon: source.name, streams: [])
                groups[index] = prior.appendingDistinct(result.streams)
                continue
            }
            var streams = groups[index]?.streams ?? []
            for stream in result.streams where !streams.contains(stream) { streams.append(stream) }
            groups[index] = CoreStreamSourceGroup(id: source.base, addon: source.name, streams: streams)
        }
        if let wantedAddon, !wantedAddon.isEmpty {
            let outcome: WantedAddonOutcome
            if let wantedIndex {
                let wantedReplies = answered.filter { (entry: (ResourceWork, Reply?)) -> Bool in entry.0.providerIndex == wantedIndex }
                    .map { (entry: (ResourceWork, Reply?)) -> Reply? in entry.1 }
                let cap = NextEpisodePreparationBudget.stickyAddonRequestTimeout
                outcome = .classify(rows: groups[wantedIndex]?.streams.count ?? 0, replies: wantedReplies,
                                    cancelled: Task.isCancelled, cutByBatch: window == nil && remaining < cap)
            } else {
                outcome = .notInstalled
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            DiagnosticsLog.log("binge", "episode sources wanted target=\(VXProbeRedaction.identityToken(episodeID)) attempt=\(attemptSequence) addon=\(VXProbeRedaction.identityToken(wantedAddon)) outcome=\(outcome.logValue) window=\(window == nil ? "batch" : "extended") budgetMs=\(Int((window ?? remaining) * 1_000)) elapsedMs=\(Int(elapsed * 1_000))")
        }
        return groups.compactMap { $0 }
    }

    static func resourceURL(base: String, episodeID: String) -> URL? {
        resourceURL(base: base, resource: "stream", id: episodeID)
    }

    static func resourceURL(base: String, resource: String, id: String, mediaType: String = "series") -> URL? {
        guard mediaType == "movie" || mediaType == "series", var url = URLComponents(string: base), url.host != nil,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.fragment == nil,
              ["stream", "meta"].contains(resource), !id.isEmpty,
              let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#%"))) else { return nil }
        url.percentEncodedPath = url.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .isEmpty ? "/\(resource)/\(mediaType)/\(escaped).json"
            : url.percentEncodedPath + (url.percentEncodedPath.hasSuffix("/") ? "" : "/") + "\(resource)/\(mediaType)/\(escaped).json"
        return url.url
    }

    static func fetchStreams(_ source: StreamSource, episodeID: String, timeout: TimeInterval,
                             refind: Bool, mediaType: String = "series") async -> Reply {
        struct Response: Decodable { let streams: [CoreStream]? }
        let fetched = await fetchResource(source, resource: "stream", id: episodeID, timeout: timeout,
                                          refind: refind, mediaType: mediaType)
        guard case .answered(let statusCode, let data?) = fetched else { return fetched.reply }
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data),
              let streams = decoded.streams, !streams.isEmpty else { return .answered(statusCode: statusCode, group: nil) }
        return .answered(statusCode: statusCode, group: CoreStreamSourceGroup(id: source.base, addon: source.name, streams: streams))
    }

    private static func fetchMetadataStreams(_ source: StreamSource, titleID: String, episodeID: String,
                                            timeout: TimeInterval, refind: Bool) async -> Reply {
        struct Response: Decodable {
            struct Meta: Decodable {
                struct Video: Decodable { let id: String; let streams: [CoreStream]? }
                struct VideoRow: Decodable {
                    let value: Video?
                    init(from decoder: Decoder) throws { value = try? Video(from: decoder) }
                }
                let id: String
                let type: String?
                let videos: [VideoRow]?
            }
            let meta: Meta?
        }
        let fetched = await fetchResource(source, resource: "meta", id: titleID, timeout: timeout, refind: refind)
        guard case .answered(let statusCode, let data?) = fetched else { return fetched.reply }
        guard let meta = (try? JSONDecoder().decode(Response.self, from: data))?.meta,
              meta.id == titleID, meta.type == nil || meta.type == "series",
              let streams = meta.videos?.compactMap(\.value).first(where: { $0.id == episodeID })?.streams,
              !streams.isEmpty else { return .answered(statusCode: statusCode, group: nil) }
        return .answered(statusCode: statusCode, group: CoreStreamSourceGroup(id: source.base, addon: source.name, streams: streams))
    }

    /// One add-on resource body. A non-2xx answer keeps its status and drops its body.
    private enum ResourceFetch {
        case answered(statusCode: Int, data: Data?)
        case timedOut
        case failed

        /// The reply for an answer that carries no rows to decode.
        var reply: Reply {
            switch self {
            case .answered(let statusCode, _): return .answered(statusCode: statusCode, group: nil)
            case .timedOut: return .timedOut
            case .failed: return .failed
            }
        }
    }

    private static func fetchResource(_ source: StreamSource, resource: String, id: String, timeout: TimeInterval,
                                      refind: Bool, mediaType: String = "series") async -> ResourceFetch {
        guard let url = resourceURL(base: source.base, resource: resource, id: id, mediaType: mediaType) else { return .failed }
        var request = URLRequest(url: url)
        if refind {
            // A retry must reach the provider, including after a long pause. Do not alter signed URLs.
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        }
        request.timeoutInterval = timeout
        // Match AddonClient's CDN-compatible request identity; configured credentials remain in the
        // captured source base, and playback-specific headers remain on the decoded CoreStream.
        request.setValue("Mozilla/5.0 (Apple TV; CPU OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/604.1", forHTTPHeaderField: "User-Agent")
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            return .timedOut
        } catch {
            return .failed
        }
        guard !Task.isCancelled, let http = response as? HTTPURLResponse else { return .failed }
        return .answered(statusCode: http.statusCode, data: (200..<300).contains(http.statusCode) ? data : nil)
    }
}
