import CryptoKit
import Foundation

// MARK: - Live Source Index authorization lifecycle

/// Process-local authorization identity for Source Index work. The counters are lock-protected because remote
/// config installs advance them on the installing actor before the UI can be notified. No secret is stored here.
struct SourceIndexLifecycleSnapshot: Hashable, Sendable {
    let sourceGeneration: UInt64
    let sessionGeneration: UInt64
    let consentGeneration: UInt64
}

struct SourceIndexLifecycleTransition: Sendable {
    let retired: SourceIndexLifecycleSnapshot
    let current: SourceIndexLifecycleSnapshot
    let retiredSession: Bool
    let retiredConsent: Bool
}

enum SourceIndexLifecycleClock {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var sourceGeneration: UInt64 = 0
    nonisolated(unsafe) private static var sessionGeneration: UInt64 = 0
    nonisolated(unsafe) private static var consentGeneration: UInt64 = 0

    static func snapshot() -> SourceIndexLifecycleSnapshot {
        lock.withLock {
            SourceIndexLifecycleSnapshot(
                sourceGeneration: sourceGeneration,
                sessionGeneration: sessionGeneration,
                consentGeneration: consentGeneration
            )
        }
    }

    /// Linearize a prepared subtitle contribution against consent/session retirement.
    /// Only task.resume executes below request -> load lifetime -> config -> lifecycle -> credential -> profile.
    static func resumeContributionTask(_ task: URLSessionTask, ifCurrent original: SourceIndexLifecycleSnapshot,
                                      credential: CredentialScopeRegistry.Capture,
                                      applicationEpoch: UUID) -> LegacyWatchOwnership.TaskAdmission {
        lock.withLock {
            guard sourceGeneration == original.sourceGeneration,
                  sessionGeneration == original.sessionGeneration,
                  consentGeneration == original.consentGeneration,
                  MoatConsent.contributeAndConsume else { return .stale }
            return CredentialScopeRegistry.shared.resumeContributionTask(task, ifCurrent: credential,
                                                                         applicationEpoch: applicationEpoch)
        }
    }

    /// Retire all current Source Index work while leaving the shared moat authorization untouched.
    static func closeSource() -> SourceIndexLifecycleTransition {
        advance(session: false, consent: false)
    }

    /// Retire a VortX account session and every Source Index request that belonged to it.
    static func mutateSession() -> SourceIndexLifecycleTransition {
        advance(session: true, consent: false)
    }

    /// Rotate give-to-get authorization on both opt-out and opt-in. The signal is emitted before the preference
    /// write, so each edge needs a fresh source and consent generation: work created in either narrow pre-write
    /// gap is retired by the next edge and cannot become authorized under the reopened scope.
    static func rotateConsentAuthorization() -> SourceIndexLifecycleTransition {
        advance(session: false, consent: true)
    }

    private static func advance(session: Bool, consent: Bool) -> SourceIndexLifecycleTransition {
        lock.withLock {
            let retired = SourceIndexLifecycleSnapshot(
                sourceGeneration: sourceGeneration,
                sessionGeneration: sessionGeneration,
                consentGeneration: consentGeneration
            )
            sourceGeneration &+= 1
            if session { sessionGeneration &+= 1 }
            if consent { consentGeneration &+= 1 }
            return SourceIndexLifecycleTransition(
                retired: retired,
                current: SourceIndexLifecycleSnapshot(
                    sourceGeneration: sourceGeneration,
                    sessionGeneration: sessionGeneration,
                    consentGeneration: consentGeneration
                ),
                retiredSession: session,
                retiredConsent: consent
            )
        }
    }
}

@MainActor
protocol SourceIndexLifecycleParticipant: AnyObject {
    /// Clear any published/selectable Source Index state now. The owning lifecycle scope separately cancels
    /// shared work only through the retired generation, so a delayed cleanup cannot reach reopened requests.
    func sourceIndexLifecycleDidClose(retiredSourceGeneration: UInt64)
}

struct SourceIndexPreferenceGateState: Equatable, Sendable {
    let consent: Bool
    let serve: Bool
    let fleet: Bool
}

/// One weak registry for live serve sources and source-list models. Gate mutations are delivered explicitly at
/// their write boundaries; UserDefaults notification is a fallback for any future direct writer.
@MainActor
final class SourceIndexLifecycleScope {
    static let shared = SourceIndexLifecycleScope()

    typealias GateStateProvider = @Sendable () -> SourceIndexPreferenceGateState
    typealias CancelShared = @Sendable (UInt64) async -> Void
    typealias ClearMoat = @Sendable (UInt64?, UInt64?) async -> Void

    private final class WeakParticipant {
        weak var value: (any SourceIndexLifecycleParticipant)?
        init(_ value: any SourceIndexLifecycleParticipant) { self.value = value }
    }

    private var participants: [WeakParticipant] = []
    private let gateStateProvider: GateStateProvider
    private let cancelShared: CancelShared
    private let clearMoat: ClearMoat
    private var observedGateState: SourceIndexPreferenceGateState
    private var defaultsObserver: NSObjectProtocol?
    private var remoteConfigObserver: NSObjectProtocol?

    init(
        observeMutations: Bool = true,
        gateStateProvider: @escaping GateStateProvider = {
            SourceIndexPreferenceGateState(
                consent: MoatConsent.contributeAndConsume,
                serve: SourceIndexClient.serveEnabled,
                fleet: RemoteConfig.snapshot.isFeatureOn(
                    "sourceIndex", default: RemoteConfigDefaults.featureSourceIndex
                )
            )
        },
        cancelShared: @escaping CancelShared = { retiredGeneration in
            SourceIndexFetchCoalescer.shared.cancel(upToSourceGeneration: retiredGeneration)
        },
        clearMoat: @escaping ClearMoat = { retiredSession, retiredConsent in
            MoatToken.shared.clear(
                retiredSessionGeneration: retiredSession,
                retiredConsentGeneration: retiredConsent
            )
        }
    ) {
        self.gateStateProvider = gateStateProvider
        self.cancelShared = cancelShared
        self.clearMoat = clearMoat
        observedGateState = gateStateProvider()
        guard observeMutations else { return }

        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.preferencesDidChangeFromDefaults() }
        }
        remoteConfigObserver = NotificationCenter.default.addObserver(
            forName: RemoteConfig.sourceIndexFeatureDidInstall,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let oldFleet = notification.userInfo?[RemoteConfig.sourceIndexOldValueKey] as? Bool
            let newFleet = notification.userInfo?[RemoteConfig.sourceIndexNewValueKey] as? Bool
            let transition = notification.object as? SourceIndexLifecycleTransition
            Task { @MainActor [weak self] in
                self?.remoteConfigDidInstall(oldFleet: oldFleet, newFleet: newFleet, transition: transition)
            }
        }
    }

    func register(_ participant: any SourceIndexLifecycleParticipant) {
        participants.removeAll { $0.value == nil || $0.value === participant }
        participants.append(WeakParticipant(participant))
    }

    /// Called before a known preference writer applies its new values. Advancing first makes rapid off/on
    /// transitions observable even when UserDefaults coalesces its later notification.
    func preferencesWillApply(consent: Bool? = nil, serve: Bool? = nil) {
        let before = observedGateState
        let after = SourceIndexPreferenceGateState(
            consent: consent ?? before.consent,
            serve: serve ?? before.serve,
            fleet: before.fleet
        )
        applyPreferenceTransition(from: before, to: after)
    }

    /// Every restore, adoption, and sign-out retires the current account scope before credentials mutate.
    func sessionWillMutate() {
        apply(SourceIndexLifecycleClock.mutateSession(), clearRetiredMoat: true)
    }

    private func preferencesDidChangeFromDefaults() {
        applyPreferenceTransition(from: observedGateState, to: gateStateProvider())
    }

    private func applyPreferenceTransition(
        from before: SourceIndexPreferenceGateState,
        to after: SourceIndexPreferenceGateState
    ) {
        observedGateState = after
        if before.consent != after.consent {
            apply(SourceIndexLifecycleClock.rotateConsentAuthorization(), clearRetiredMoat: true)
            return
        }
        let wasOpen = before.consent && before.serve && before.fleet
        let isOpen = after.consent && after.serve && after.fleet
        if wasOpen != isOpen {
            apply(SourceIndexLifecycleClock.closeSource(), clearRetiredMoat: false)
        }
    }

    func remoteConfigDidInstall(
        oldFleet: Bool?,
        newFleet: Bool?,
        transition: SourceIndexLifecycleTransition?
    ) {
        guard let newFleet else { return }
        observedGateState = SourceIndexPreferenceGateState(
            consent: observedGateState.consent,
            serve: observedGateState.serve,
            fleet: newFleet
        )
        guard oldFleet == true, newFleet == false, let transition else { return }
        apply(transition, clearRetiredMoat: false)
    }

    private func apply(_ transition: SourceIndexLifecycleTransition, clearRetiredMoat: Bool) {
        participants.removeAll { $0.value == nil }
        for participant in participants.compactMap(\.value) {
            participant.sourceIndexLifecycleDidClose(
                retiredSourceGeneration: transition.retired.sourceGeneration
            )
        }

        let cancelShared = self.cancelShared
        let clearMoat = self.clearMoat
        Task {
            await cancelShared(transition.retired.sourceGeneration)
            guard clearRetiredMoat else { return }
            await clearMoat(
                transition.retiredSession ? transition.retired.sessionGeneration : nil,
                transition.retiredConsent ? transition.retired.consentGeneration : nil
            )
        }
    }
}

/// Client for VortX's community SOURCE INDEX at `sources.vortx.tv` ("Singularity"): the pooled record of which
/// torrent sources exist for a title, corroborated across users.
///
/// TWO halves, both 100% fail-soft (any miss / error / offline is a silent no-op; nothing ever blocks or slows
/// playback or a screen):
///
///   1. HOARD (default ON, anonymous): whenever the app assembles a title's stream results from its add-ons /
///      debrid / usenet / torrent sources, it reports the source DESCRIPTORS -- NOT the media, NOT any account
///      token or user id. Every link kind is contributed as a re-resolvable FACT (DEC-260723-D1):
///      { kind, id, quality, sizeBytes, seeders?, provider? } where kind is torrent (id = 40-hex infohash),
///      http (id = a credential-stripped public link), or usenet (id = a credential-stripped nzb link). A
///      debrid-resolved row contributes the underlying torrent HASH (+ an optional provider fact), never the
///      personal, expiring CDN link. Fire-and-forget, batched, deduped by (kind, id).
///
///   2. SERVE (opt-in): when the user turns the Singularity toggle ON AND is signed in, the detail / stream
///      screen reads the corroborated pooled sources for ALL kinds and MERGES them into the stream list. Rows
///      are filtered by what the REQUESTER can consume: torrent rows are shown to everyone (self-verifying,
///      resolved via the requester's OWN debrid cache-check), http rows are shown as public direct links, and
///      usenet rows are shown ONLY when the requester has a usenet-capable service. No user's personal link or
///      credential is ever replayed to another user. Empty on any miss; signed-out disables the read entirely
///      (hard login gate, matching the worker).
///
/// GIVE-TO-GET: every method is additionally gated on `MoatConsent.contributeAndConsume`. If the user has
/// opted out of the anonymized-data pool, this client neither contributes nor consumes.
///
/// GATING (VortX-only): `sources.vortx.tv` is in `VortXEdgeAuth.gatedHosts`, so BOTH the POST and the GET are
/// HMAC-signed. Signing is a safe no-op without a provisioned secret (the worker's observe mode allows it).
enum SourceIndexClient {

    // MARK: - Public models

    /// The three wire kinds, matching the worker contract: a torrent infohash, a public http(s) direct link,
    /// and a usenet nzb link. Every kind re-resolves through the REQUESTER's OWN debrid / usenet account; no
    /// personal link or credential is ever pooled (see the descriptor path and the client-side strip).
    enum Kind: String { case torrent, http, usenet }

    /// One anonymized source descriptor for the HOARD upload. Carries ONLY public, non-personal fields.
    struct Descriptor: Encodable, Sendable {
        let kind: String
        let id: String            // torrent: 40-hex infohash. http/usenet: the credential-stripped public link.
        let quality: String       // e.g. "4K", "1080p", "Other" (from StreamRanking.qualityLabel)
        let sizeBytes: Int64      // 0 when the add-on advertised no size
        let seeders: Int?         // torrent only, when advertised
        /// Optional debrid provider fact (rd/tb/pm/ad): which provider THIS device confirmed had the source
        /// cached. A media fact, never a user identity. nil (the common case) is omitted from the wire body by
        /// the synthesized `encodeIfPresent`, so a provider-less torrent descriptor is byte-identical to v1.
        let provider: String?

        init(kind: String, id: String, quality: String, sizeBytes: Int64, seeders: Int?, provider: String? = nil) {
            self.kind = kind
            self.id = id
            self.quality = quality
            self.sizeBytes = sizeBytes
            self.seeders = seeders
            self.provider = provider
        }
    }

    /// One corroborated source the pool returns for SERVE. `id` matches the descriptor id space.
    struct PooledSource: Decodable, Sendable {
        let kind: String?
        let id: String?
        let quality: String?
        let sizeBytes: Int64?
        /// An optional display tag the worker stores (`source_tag`). Sanitized, display-only, and empty for
        /// every row current fleets contribute (the client Descriptor carries no tag). Decoded so a future
        /// tag is not silently dropped and so `streams(from:)` can fold any quality token it carries into the
        /// row's parse text. Never rendered as a visible name -- the row's shown label stays neutral.
        let sourceTag: String?
        let seeders: Int?
        let corroboration: Int?   // number of distinct witnesses; the worker only returns >= its quarantine floor
        /// The debrid providers (rd/tb/pm/ad) confirmed to have this source cached. Used to boost/badge a row
        /// only for a requester who has that provider. Absent on legacy responses -> nil.
        let providers: [String]?

        init(kind: String?, id: String?, quality: String?, sizeBytes: Int64?, seeders: Int?,
             corroboration: Int?, providers: [String]? = nil, sourceTag: String? = nil) {
            self.kind = kind
            self.id = id
            self.quality = quality
            self.sizeBytes = sizeBytes
            self.sourceTag = sourceTag
            self.seeders = seeders
            self.corroboration = corroboration
            self.providers = providers
        }
    }

    private struct ContributionBody: Encodable {
        let content_id: String
        let sources: [Descriptor]
    }

    enum ContributionOutcome: Equatable, Sendable {
        case deferred
        case acceptedByProcess
    }

    // MARK: - Content id (colon form: imdb[:season:episode])

    /// The pool `content_id` for a title, in the worker's colon form (`tt0903747` for a movie, `tt…:S:E` for an
    /// episode). nil when the value carries no canonical title id (ad-hoc paste-a-link plays have no shareable
    /// id), and nil for a PARTIAL coordinate pair -- see `SourceIndexIdentity.contentKey` for why widening a
    /// half-resolved episode context to the show-wide key is a data-mixing bug, not a graceful fallback.
    ///
    /// Reduction to the TITLE id happens inside the shared resolver, which every caller now goes through:
    /// series call sites pass `behaviorHints.defaultVideoId`, which is often already "tt...:1:1", and appending
    /// this episode's :S:E to that produced "tt...:1:1:3:5", failed the canonical regex, and silently removed
    /// every episode of every such show from the pool (no contribute, no serve).
    ///
    /// IMDb ONLY (decision REQ-260721-33). A tmdb value canonicalizes to a title head here but is refused by
    /// `canonicalContentID` at the end, so it never becomes a key; see that function for why.
    ///
    /// SCOPE: this is the LOW-LEVEL entry, for shared code that has already resolved a single title id. View
    /// and coordinator code must not call it -- those callers state ROLES via `contentID(roles:)` or, for a
    /// Continue-Watching card, `resumeContentID`. `IdentityCallerGateTests` fails if that is violated.
    #if SOURCE_INDEX_IDENTITY_TESTING
    static func contentID(imdbId: String?, season: Int? = nil, episode: Int? = nil) -> String? {
        guard let bounded = SourceIndexIdentity.boundedIdentityInput(imdbId),
              let titleID = SourceIndexContract.canonicalTitleID(bounded) else {
            diag(.contentIDSkip, reason: .notATitleID,
                 counts: [(.rawLen, SourceIndexDiag.identityLength(imdbId))])
            return nil
        }
        guard let composed = SourceIndexIdentity.contentKeyForTesting(
            titleID: titleID, season: season, episode: episode
        ) else {
            diag(.contentIDSkip, reason: .nonCanonicalEpisodeKey,
                 counts: [(.hasSeason, season == nil ? 0 : 1), (.hasEpisode, episode == nil ? 0 : 1)])
            return nil
        }
        return composed
    }
    #endif

    /// The pool `content_id` for a SCREEN, from its named identity roles.
    ///
    /// This is the entry point every view and coordinator uses. It exists so that no screen ever picks which
    /// of its several ids "is" the title: it declares what each id IS (catalog, default-video, current-video)
    /// and what the page is (movie / series / live), and the shared resolver requires every applicable valid head
    /// to agree. A disagreement returns no target, so an add-on's episode-shaped `defaultVideoId` cannot be
    /// published under the catalog id of the page the user was on. The previous shape took an ordered array, and
    /// the ORDER silently decided which conflicting identity escaped.
    static func contentID(
        roles: SourceIndexIdentity.Roles,
        season: Int? = nil,
        episode: Int? = nil
    ) -> String? {
        SourceIndexIdentity.publicationTarget(roles, season: season, episode: episode).target?.contentID
    }

    /// The pool `content_id` for a Continue-Watching DIRECT RESUME, which has no page to arbitrate between its
    /// two ids: the library item id and the stored last-played video id.
    ///
    /// Returns nil when those two disagree on the canonical TITLE HEAD. That is the check that catches the
    /// worked failure (`item tt1375666` + stored video `tt0903747:1:1` published Game-of-Thrones groups under
    /// `tt1375666:1:1`); the old guard compared episode NUMBERS, which matched, so it caught nothing.
    ///
    /// A nil return means ONLY "contribute nothing to the pool". It is never a playback gate: both resume
    /// paths continue to resume the user's own stored link on a mismatch, unchanged.
    static func resumeContentID(
        itemID: String?,
        videoID: String?,
        season: Int? = nil,
        episode: Int? = nil
    ) -> String? {
        guard let key = SourceIndexIdentity.resumeKey(
            itemID: itemID, videoID: videoID, season: season, episode: episode
        ) else {
            diag(.contentIDSkip, reason: .resumeIdentityMismatch,
                 counts: [(.rawLen, SourceIndexDiag.identityLength(itemID)),
                          (.contentLen, SourceIndexDiag.identityLength(videoID))])
            return nil
        }
        return key
    }

    // MARK: - Diagnostics (bounded categories only)

    /// Sink seam for the bounded diagnostics. Production writes to the exportable diag log; the standalone
    /// contract harness swaps in a capture so it can PROVE that no rejected add-on text and no catalog id ever
    /// reaches the output, including newline-bearing and very long inputs.
    nonisolated(unsafe) private static var diagnosticSinkStorage: @Sendable (String) -> Void = {
        VXProbe.log("sing", $0)
    }
    private static let diagnosticSinkLock = NSLock()

    static var diagnosticSink: @Sendable (String) -> Void {
        get { diagnosticSinkLock.withLock { diagnosticSinkStorage } }
        set { diagnosticSinkLock.withLock { diagnosticSinkStorage = newValue } }
    }

    /// Process-wide playback pressure gate for contribution work. The provider is
    /// replaceable only for deterministic contract tests; production reads the
    /// main-actor player depth maintained by every player host.
    nonisolated(unsafe) private static var playbackActiveProviderStorage:
        @Sendable () async -> Bool = {
            await MainActor.run { CoreBridge.shared.playerActive }
        }
    private static let playbackActiveProviderLock = NSLock()

    static var playbackActiveProvider: @Sendable () async -> Bool {
        get {
            playbackActiveProviderLock.withLock {
                playbackActiveProviderStorage
            }
        }
        set {
            playbackActiveProviderLock.withLock {
                playbackActiveProviderStorage = newValue
            }
        }
    }

    static func contributionAllowedNow() async -> Bool {
        let provider = playbackActiveProvider
        return !(await provider())
    }

    /// The ONLY way this file emits a diagnostic. Every textual part of a line -- the event label, the bail
    /// reason, the pool outcome, and each count's KEY -- is a case of a closed enum declared in
    /// SourceIndexIdentity.swift. There is no `String` parameter left, so free text genuinely cannot be
    /// interpolated in from a call site.
    ///
    /// The previous version of this comment claimed exactly that while `event` and the count keys were both
    /// plain `String`, and a verifier compiled a call that interpolated a raw identifier straight into the
    /// event label. The claim is now enforced by the type rather than asserted by the comment.
    ///
    /// What this does NOT constrain, stated precisely instead of glossed: a count VALUE is an `Int`, so a call
    /// site can still put a number derived from an identifier on a line. That is why the only identity-derived
    /// number emitted anywhere here comes from `SourceIndexDiag.identityLength`, which is capped and bucketed.
    static func diag(
        _ event: SourceIndexDiag.Event,
        reason: SourceIndexDiag.Reason? = nil,
        outcome: SourceIndexDiag.Outcome? = nil,
        counts: [(SourceIndexDiag.Count, Int)] = []
    ) {
        diagnosticSink(SourceIndexDiag.line(event, reason: reason, outcome: outcome, counts: counts))
    }

    // MARK: - Descriptor extraction (pure; no user data)

    /// Build the anonymized descriptor set for a title's assembled source groups. Uses `StreamRanking` as the
    /// single source of truth for quality / size / classification, so the pool's view matches the app's. Skips
    /// YouTube trailers. Deduped by (kind, id).
    ///
    /// PER-USER RESOLVE (DEC-260723-D1): EVERY link kind is contributed as a re-resolvable FACT: a torrent
    /// infohash, a public http(s) direct link, or a usenet nzb link. `providerByHash` optionally tags a torrent
    /// with the debrid provider THIS device confirmed had it cached (a media fact, never a user identity).
    ///
    /// PRIVACY: a debrid-resolved `url` produced FROM a hash is never sent as an http link -- the underlying
    /// torrent hash + provider tag is contributed instead (hash-first precedence below), because a personal
    /// debrid CDN link is user-bound and expires. A genuine public http(s) link (no recoverable hash) is
    /// contributed only after the client-side credential strip. No account token, user id, or filename crosses
    /// this boundary.
    static func descriptors(from groups: [CoreStreamSourceGroup],
                            providerByHash: [String: String] = [:]) -> [Descriptor] {
        var seen = Set<String>()
        var out: [Descriptor] = []
        for group in groups {
            guard !Task.isCancelled else { return [] }
            for stream in group.streams where !stream.isYouTubeTrailer {
                guard !Task.isCancelled else { return [] }
                guard let d = descriptor(for: stream, providerByHash: providerByHash) else { continue }
                guard seen.insert(d.kind + "|" + d.id).inserted else { continue }
                out.append(d)
            }
        }
        return out
    }

    /// Stable fingerprint of the exact normalized descriptor snapshot. Order does not matter, so add-on
    /// republishing or reranking the same rows cannot launch another full contribution walk.
    static func descriptorFingerprint(_ descriptors: [Descriptor]) -> String {
        let normalizedKeys = uploadableDescriptors(descriptors).map { descriptor in
            "\(descriptor.kind)|\(descriptor.id)|\(descriptor.quality)|\(descriptor.sizeBytes)|\(descriptor.seeders ?? -1)|\(descriptor.provider ?? "")"
        }.sorted()
        var hash: UInt64 = 14_695_981_039_346_656_037
        for key in normalizedKeys {
            guard !Task.isCancelled else { return "" }
            for byte in key.utf8 {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            hash ^= 0xff
            hash &*= 1_099_511_628_211
        }
        return String(format: "%016llx", hash)
    }

    /// One descriptor for one stream, or nil when it carries no poolable public identity.
    private static func descriptor(for stream: CoreStream, providerByHash: [String: String] = [:]) -> Descriptor? {
        let sizeGB = StreamRanking.sizeForSort(stream)               // GB (0 when unknown)
        let sizeBytes = sizeGB > 0 ? Int64((sizeGB * 1024 * 1024 * 1024).rounded()) : 0
        let quality = StreamRanking.qualityLabel(stream)

        // TORRENT (hash-first, most authoritative). A resolved torrent may also carry a personal URL; only its
        // public infohash crosses this boundary. A DEBRID-mode add-on returns a resolved `url` row with NO
        // `infoHash`; the public 40-hex then lives only in `sources` as the documented `dht:<40hex>` entry.
        // The resolved `url` is DELIBERATELY not scanned as a torrent: it carries a personal debrid token.
        //
        // PRECEDENCE IS SEMANTIC, most-authoritative first. The explicit `infoHash` field IS the identity;
        // `dht:<40hex>` is the one exactly-specified place a debrid row republishes it. Hash-first is also what
        // makes a debrid-resolved row contribute the underlying HASH (+ provider tag) rather than the ephemeral
        // personal CDN link: when a hash is recoverable, the `url` is never considered as an http descriptor.
        // EXACT-SCHEMA ONLY (`infoHashFromSourceEntry` requires a whole-token match), so a private tracker
        // passkey embedded in a `tracker:` URL is never mistaken for an infohash (REQ-260721-05).
        let declaredHash = SourceIndexContract.normalizeInfoHash(stream.infoHash)
            ?? stream.sources?.lazy.compactMap({ SourceIndexContract.infoHashFromSourceEntry($0) }).first
        if let hash = declaredHash {
            let seeders = StreamRanking.seedersForSort(stream)
            return Descriptor(kind: Kind.torrent.rawValue, id: hash, quality: quality,
                              sizeBytes: sizeBytes, seeders: seeders >= 0 ? seeders : nil,
                              provider: SourceIndexContract.normalizeProviderTag(providerByHash[hash]))
        }

        // HTTP (genuine public direct link only). A `url` on a stream that shows TORRENT LINEAGE (a `dht:` or
        // `tracker:` sources marker, or a hash-shaped bingeGroup token) is a debrid-RESOLVED personal CDN link:
        // it is user-bound and expires, so contributing it is useless + risky, and its underlying hash was
        // either recovered above (via `dht:`) or is unrecoverable (only a tracker passkey / bingeGroup token,
        // which must NEVER be pooled). So the http path fires ONLY for a stream with no torrent lineage at all,
        // i.e. a real public direct link. The client-side strip then drops any credential/config material
        // BEFORE the network boundary; the worker re-screens.
        if let rawURL = stream.url, !rawURL.isEmpty, !hasTorrentLineage(stream),
           let stripped = SourceIndexContract.normalizePooledNonTorrentID(kind: Kind.http.rawValue, raw: rawURL) {
            return Descriptor(kind: Kind.http.rawValue, id: stripped, quality: quality,
                              sizeBytes: sizeBytes, seeders: nil)
        }

        // USENET (nzb link, no direct url). Contribute the credential-stripped public nzb link so a requester
        // with a usenet-capable service can resolve it through their OWN account.
        if let rawNZB = stream.nzbUrl, !rawNZB.isEmpty,
           let stripped = SourceIndexContract.normalizePooledNonTorrentID(kind: Kind.usenet.rawValue, raw: rawNZB) {
            return Descriptor(kind: Kind.usenet.rawValue, id: stripped, quality: quality,
                              sizeBytes: sizeBytes, seeders: nil)
        }

        return nil
    }

    /// Whether a stream carries TORRENT/DEBRID lineage, meaning any `url` it holds is a debrid-resolved personal
    /// link (never poolable as http) rather than a genuine public direct link. Lineage = a `dht:`/`tracker:`
    /// entry in `sources`, or a 40-hex-shaped token in the unconstrained `bingeGroup`. Deliberately conservative:
    /// a debrid CDN link is excluded from the http path even when the strip would not catch its signed path.
    private static func hasTorrentLineage(_ stream: CoreStream) -> Bool {
        if (stream.sources ?? []).contains(where: { $0.hasPrefix("dht:") || $0.hasPrefix("tracker:") }) { return true }
        if let bingeGroup = stream.behaviorHints?.bingeGroup,
           bingeGroup.range(of: #"[0-9a-fA-F]{40}"#, options: .regularExpression) != nil { return true }
        return false
    }

    // MARK: - HOARD: POST /sources/contribute (signed, fire-and-forget)

    /// Report the assembled source descriptors for a title. Gated on consent + the fleet feature flag. Popular
    /// titles routinely resolve far more than one client batch can carry, so we chunk the whole deduped set
    /// into `batchSize`-descriptor POSTs. The worker considers at most the first 100 input descriptors.
    /// [SourceUploadCoordinator] provides one process-wide per-(content,hash) ledger and reserves every POST a
    /// globally spaced start time, including overlapping detached detail/resume call sites. Transient transport
    /// and server failures receive a bounded, jittered retry. Validation/authentication rejection is terminal.
    /// A descriptor becomes durably complete only after a semantic acknowledgement of its entire wire batch.
    @discardableResult
    static func contribute(
        contentID: String,
        descriptors: [Descriptor],
        runtime injectedRuntime: SourceContributionRuntime? = nil
    ) async -> ContributionOutcome {
        let runtime = injectedRuntime ?? .live()
        var acceptedByProcess = false

        // Every bail below used to be SILENT. A give-to-get pool whose "give" half fails invisibly is why this
        // shipped dead in the field: a full day of playback produced zero contributions and left no trace.
        // Each exit now names its reason exactly once, so the next diag log answers "why" without a code read.
        guard isEnabled else {
            // The consent VALUE is still not printed. What IS printed is WHICH of the two gates is shut,
            // because they are not the same kind of fact and one combined reason made them indistinguishable:
            // the fleet kill switch is server-side config (something WE did to everyone) while consent is user
            // state. A support reader who cannot tell "we disabled it fleet-wide" from "this user opted out"
            // cannot answer the only question this line exists for. The by-elimination consequence of the
            // split is documented on SourceIndexDiag.Reason.gateOff rather than left to be discovered.
            diag(.contributeSkip, reason: closedGateReason, counts: [(.candidates, descriptors.count)])
            return .deferred
        }
        guard SourceIndexContract.canonicalContentID(contentID) == contentID else {
            diag(.contributeSkip, reason: .nonCanonicalContentID,
                 counts: [(.contentLen, SourceIndexDiag.identityLength(contentID))])
            return .deferred
        }
        guard await contributionAllowedNow() else {
            diag(.contributeStop, reason: .playbackActive)
            return .deferred
        }
        // Revalidate at the network boundary. Descriptor is intentionally a simple value type, so a caller
        // can construct one without going through descriptors(from:); no such value reaches the encoder unless
        // its reference passes the kind-specific normalization and confidentiality boundary.
        let uploadable = uploadableDescriptors(descriptors)
        guard !uploadable.isEmpty else {
            diag(.contributeSkip, reason: .nothingUploadable, counts: [(.candidates, descriptors.count)])
            return .deferred
        }
        diag(.contributeBegin, counts: [(.candidates, descriptors.count), (.uploadable, uploadable.count)])
        // Read every remote-tunable pacing value ONCE, up front. A config swap partway through this loop would
        // otherwise slice with one batch size and re-validate the encoder against another (dropping the batch),
        // or pace prepareLaunch and finishAttempt on two different intervals for the same POST.
        let perTitleCap = maxDescriptorsPerTitle
        let chunkSize = batchSize
        let intervalNanoseconds = interBatchDelayMs * 1_000_000
        let timeout = requestTimeout
        let lifecycle = SourceIndexLifecycleClock.snapshot()
        // Bound the whole title: a pathological title still never sends an unbounded number of batches.
        let all = Array(uploadable.prefix(perTitleCap))
        // batchSize MUST stay <= the worker's input bound so no descriptors are silently left unconsidered.
        // Slice into <= batchSize chunks.
        let batches = uploadBatches(all, batchSize: chunkSize, perTitleCap: perTitleCap)

        // EVERY exit below now names itself. They were silent, which is the same defect the reasons above
        // were added to cure one level up: a contribute that stopped after two of five batches, or whose POST
        // was rejected, left a trace identical to one that completed, so "the pool is not filling" had no
        // answer in the log.
        for (i, candidates) in batches.enumerated() {
            guard !Task.isCancelled else {
                diag(.contributeStop, reason: .cancelled, counts: [(.batch, i + 1), (.batches, batches.count)])
                return acceptedByProcess ? .acceptedByProcess : .deferred
            }
            guard await contributionAllowedNow() else {
                diag(.contributeStop, reason: .playbackActive,
                     counts: [(.batch, i + 1), (.batches, batches.count)])
                return acceptedByProcess ? .acceptedByProcess : .deferred
            }
            guard let reservation = await runtime.coordinator.reserve(
                contentID: contentID,
                descriptors: candidates,
                lifecycle: lifecycle
            ) else {
                // Not a failure: every descriptor in this batch is already claimed by this process. Named
                // anyway, so a whole title contributing nothing on a re-open is legible as dedupe, not loss.
                diag(.contributeSkip, reason: .alreadyClaimed,
                     counts: [(.batch, i + 1), (.batches, batches.count), (.descriptors, candidates.count)])
                acceptedByProcess = true
                continue
            }
            guard let data = contributionBody(contentID: contentID,
                                              descriptors: reservation.descriptors,
                                              batchSize: chunkSize) else {
                await runtime.coordinator.release(reservation)
                diag(.contributeSkip, reason: .bodyEncodingFailed,
                     counts: [(.batch, i + 1), (.batches, batches.count)])
                continue
            }

            retryLoop: while true {
                guard !Task.isCancelled else {
                    await runtime.coordinator.release(reservation)
                    diag(.contributeStop, reason: .cancelled,
                         counts: [(.batch, i + 1), (.batches, batches.count)])
                    return .deferred
                }
                guard SourceIndexLifecycleClock.snapshot() == lifecycle, isEnabled else {
                    await runtime.coordinator.release(reservation)
                    diag(.contributeStop, reason: isEnabled ? .gateClosed : closedGateReason,
                         counts: [(.batch, i + 1), (.batches, batches.count)])
                    return .deferred
                }
                guard await contributionAllowedNow() else {
                    await runtime.coordinator.release(reservation)
                    diag(.contributeStop, reason: .playbackActive,
                         counts: [(.batch, i + 1), (.batches, batches.count)])
                    return .deferred
                }
                switch await runtime.coordinator.prepareLaunch(
                    reservation,
                    nowNanoseconds: runtime.nowNanoseconds(),
                    intervalNanoseconds: intervalNanoseconds,
                    gate: {
                        SourceIndexClient.isEnabled
                            && SourceIndexLifecycleClock.snapshot() == lifecycle
                    }
                ) {
                case let .wait(delayNanoseconds):
                    do { try await runtime.sleepNanoseconds(delayNanoseconds) }
                    catch {
                        await runtime.coordinator.release(reservation)
                        diag(.contributeStop, reason: .cancelled,
                             counts: [(.batch, i + 1), (.batches, batches.count)])
                        return .deferred
                    }
                case let .launch(descriptors):
                    guard !descriptors.isEmpty else {
                        await runtime.coordinator.release(reservation)
                        return .deferred
                    }

                    var req = URLRequest(
                        url: baseURL.appendingPathComponent("sources").appendingPathComponent("contribute"),
                        timeoutInterval: timeout
                    )
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "content-type")
                    req.httpBody = data
                    VortXEdgeAuth.sign(&req)
                    diag(.contributePost, counts: [(.batch, i + 1), (.batches, batches.count),
                                                   (.descriptors, descriptors.count)])
                    do {
                        try await runtime.transport(req)
                        try Task.checkCancellation()
                        diag(.contributePostResult, counts: [(.batch, i + 1), (.batches, batches.count),
                                                             (.succeeded, 1),
                                                             (.accepted, SourceIndexContract.contributedSourceCount(in: data) ?? 0),
                                                             (.rejected, 0)])
                        let finish = await runtime.coordinator.finishAttempt(
                            reservation,
                            result: .succeeded,
                            nowNanoseconds: runtime.nowNanoseconds(),
                            retryPolicy: runtime.retryPolicy
                        )
                        guard finish == .completed else { return .deferred }
                        acceptedByProcess = true
                        break retryLoop
                    } catch {
                        diag(.contributePostResult, counts: [(.batch, i + 1), (.batches, batches.count),
                                                             (.succeeded, 0)] + contributionResultCounts(for: error))
                        let kind = contributionFailureKind(for: error)
                        let result: SourceUploadCoordinator.AttemptResult
                        switch kind {
                        case .transient:
                            result = .transient(jitterPermille: runtime.jitterPermille())
                        case .validation:
                            result = .validationRejected
                        case .authentication:
                            result = .authorizationRejected
                        case .permanent:
                            result = .permanentRejected
                        case .cancelled:
                            result = .cancelled
                        }
                        let finish = await runtime.coordinator.finishAttempt(
                            reservation,
                            result: result,
                            nowNanoseconds: runtime.nowNanoseconds(),
                            retryPolicy: runtime.retryPolicy
                        )
                        if kind == .transient, finish == .retry { continue retryLoop }
                        diag(.contributeStop, reason: kind == .cancelled ? .cancelled : .postFailed,
                             counts: [(.batch, i + 1), (.batches, batches.count)])
                        if kind == .validation || kind == .authentication || kind == .permanent {
                            return .acceptedByProcess
                        }
                        return .deferred
                    }
                case .unavailable:
                    // The live gate closed while this batch waited for its pacing slot, or the reservation is
                    // already gone. Distinct from the pre-loop gate check: this one happened MID-TITLE.
                    diag(.contributeStop, reason: closedGateReason,
                         counts: [(.batch, i + 1), (.batches, batches.count)])
                    return .deferred
                }
            }
        }
        return acceptedByProcess ? .acceptedByProcess : .deferred
    }

    /// Revalidate and normalize arbitrary descriptor values immediately before upload, deduped by (kind, id).
    /// This is the final confidentiality boundary used by both the POST path and deterministic tests. Each kind
    /// re-runs its own canonicalizer here so a caller that built a `Descriptor` by hand (bypassing
    /// `descriptors(from:)`) still cannot push a non-canonical torrent hash or a credential-bearing http/usenet
    /// link across the boundary. seeders and the provider tag are torrent-only signals.
    static func uploadableDescriptors(_ descriptors: [Descriptor]) -> [Descriptor] {
        var seen: Set<String> = []
        return descriptors.compactMap { descriptor in
            let quality = SourceIndexContract.normalizeQuality(descriptor.quality)
            let sizeBytes = min(max(0, descriptor.sizeBytes), SourceIndexContract.maxSafeSizeBytes)
            switch descriptor.kind {
            case Kind.torrent.rawValue:
                guard let hash = SourceIndexContract.normalizeInfoHash(descriptor.id),
                      seen.insert(Kind.torrent.rawValue + "|" + hash).inserted else { return nil }
                return Descriptor(
                    kind: Kind.torrent.rawValue, id: hash, quality: quality, sizeBytes: sizeBytes,
                    seeders: descriptor.seeders.flatMap {
                        (0...SourceIndexContract.maxSeeders).contains($0) ? $0 : nil
                    },
                    provider: SourceIndexContract.normalizeProviderTag(descriptor.provider)
                )
            case Kind.http.rawValue, Kind.usenet.rawValue:
                guard let id = SourceIndexContract.normalizePooledNonTorrentID(kind: descriptor.kind, raw: descriptor.id),
                      seen.insert(descriptor.kind + "|" + id).inserted else { return nil }
                return Descriptor(
                    kind: descriptor.kind, id: id, quality: quality, sizeBytes: sizeBytes,
                    seeders: nil,
                    provider: SourceIndexContract.normalizeProviderTag(descriptor.provider)
                )
            default:
                return nil
            }
        }
    }

    /// The actual POST encoder. It applies the same final boundary itself so a future caller cannot bypass
    /// filtering by invoking the encoder directly.
    static func contributionBody(contentID: String, descriptors: [Descriptor]) -> Data? {
        contributionBody(contentID: contentID, descriptors: descriptors, batchSize: batchSize)
    }

    /// The encoder against an EXPLICIT batch size, so one POST is sliced and re-validated against the same
    /// number even if a RemoteConfig swap lands between those two steps.
    static func contributionBody(contentID: String, descriptors: [Descriptor], batchSize: Int) -> Data? {
        guard SourceIndexContract.canonicalContentID(contentID) == contentID,
              !descriptors.isEmpty,
              descriptors.count <= batchSize else { return nil }
        let sources = uploadableDescriptors(descriptors)
        guard !sources.isEmpty else { return nil }
        return try? JSONEncoder().encode(ContributionBody(content_id: contentID, sources: sources))
    }

    /// Final upload normalization followed by worker-sized chunks. Exposed to the standalone contract harness.
    static func uploadBatches(_ descriptors: [Descriptor]) -> [[Descriptor]] {
        uploadBatches(descriptors, batchSize: batchSize, perTitleCap: maxDescriptorsPerTitle)
    }

    /// Chunking against EXPLICIT bounds, for the same reason the encoder takes one: the whole title must be
    /// sliced with a single consistent pair of values.
    static func uploadBatches(_ descriptors: [Descriptor], batchSize: Int, perTitleCap: Int) -> [[Descriptor]] {
        let step = max(1, batchSize)
        let all = Array(uploadableDescriptors(descriptors).prefix(max(1, perTitleCap)))
        return stride(from: 0, to: all.count, by: step).map {
            Array(all[$0 ..< min($0 + step, all.count)])
        }
    }

    /// Extract descriptors and contribute only for a relationally valid publication target. The typed call keeps
    /// a screen from pairing one title's groups with another title's raw content id. `providerByHash` preserves
    /// beta's existing privacy-safe provider fact behavior.
    static func hoard(
        call: AuxiliarySourcePipeline.Call,
        groups: [CoreStreamSourceGroup],
        providerByHash: [String: String] = [:]
    ) async {
        guard isEnabled, await contributionAllowedNow() else { return }
        guard let target = SourceIndexIdentity.validatedTarget(call.resolution) else { return }
        let descriptors = descriptors(from: groups, providerByHash: providerByHash)
        await contribute(contentID: target.contentID, descriptors: descriptors)
    }

    /// HOARD the SINGLE source a Continue-Watching / card resume actually plays. The resume path re-resolves one
    /// stored source and plays it WITHOUT assembling the title's full stream groups, so the detail-view `hoard`
    /// never runs for a card resume and those (very common) playbacks never seeded the pool at all. This seeds
    /// exactly that one source from the resume's already-stored fields: no new stream-resolve, no network fan-out,
    /// no hot-path work. Gated identically (contribute re-checks `isEnabled` = consent + fleet flag). Deduped per
    /// content id per process by the shared descriptor ledger, so re-resuming the same title does not re-POST.
    ///
    /// Only TORRENT sources carry a shareable, corroboratable public id (the infohash). A non-torrent resume
    /// (plain direct link) has no poolable id here and is a clean no-op, matching the detail-view descriptor
    /// rules which never send the raw resolved url.
    static func hoardResumedSource(contentID: String, infoHash: String?, quality: String?,
                                   sizeBytes: Int64, sourceTag: String, seeders: Int?) async {
        guard isEnabled else { return }
        guard let hash = SourceIndexContract.normalizeInfoHash(infoHash) else { return }
        _ = sourceTag // Kept for call-site compatibility; provider metadata never crosses the v1 boundary.
        let d = Descriptor(kind: Kind.torrent.rawValue, id: hash,
                           quality: (quality?.isEmpty == false) ? quality! : "Other",
                           sizeBytes: max(0, sizeBytes),
                           seeders: (seeders ?? -1) >= 0 ? seeders : nil)
        await contribute(contentID: contentID, descriptors: [d])
    }

    /// HOARD the FULL assembled source groups a Continue-Watching / card resume produces, once the resume path's
    /// background `loadMeta` has populated them. A card resume plays one stored source WITHOUT opening the detail
    /// view, so the detail-view `hoard` never fires for it; the older `hoardResumedSource` seeded only the
    /// resumed torrent's single infohash. This bridges the gap: the resume already kicks `loadMeta` (for the auto-hop
    /// safety net), which asynchronously fills `streamGroups(forStreamId:)`; we poll for that becoming non-empty
    /// under a short bounded cap, then fire the same full-group `hoard` the detail view uses. Descriptor extraction
    /// still admits only exact torrent infohashes.
    ///
    /// 100% fail-soft + off the hot path: bounded poll (`maxWaitMs`), a hung/empty meta simply times out to a
    /// no-op, and the eventual `hoard` is itself consent + fleet-flag gated. Deduped per exact (content,hash)
    /// by the shared coordinator so torrents arriving in later resume waves remain eligible. `resolveGroups` is called
    /// on the main actor (it reads `CoreBridge`'s published state); nothing here blocks the resume/playback.
    /// The two poll bounds default to the resolved RemoteConfig values (baked 5000 / 250, identical to the
    /// literals they replace) because the production call sites pass neither: a cold-network resume whose meta
    /// settles late is the case this budget exists for, and it has no other backend lever.
    static func hoardResumedGroups(contentID: String,
                                   maxWaitMs: Int = RemoteConfig.snapshot.sourceIndexResumeHoardMaxWaitMs,
                                   pollIntervalMs: Int = RemoteConfig.snapshot.sourceIndexResumeHoardPollIntervalMs,
                                   resolveGroups: @MainActor @Sendable @escaping () -> [CoreStreamSourceGroup]) async {
        guard isEnabled, await contributionAllowedNow() else { return }
        let candidateDescriptors = await resumedDescriptors(
            maxWaitMs: maxWaitMs,
            pollIntervalMs: pollIntervalMs,
            resolveGroups: resolveGroups
        )
        guard !candidateDescriptors.isEmpty else { return }
        await contribute(contentID: contentID, descriptors: candidateDescriptors)
    }

    /// Continue-Watching launches this owned task beside player presentation. It
    /// observes the mount, remains asleep throughout playback, then performs the
    /// bounded group poll after the player releases the device. A failed mount
    /// abandons after 30 seconds, and caller cancellation stops every wait.
    static func hoardResumedGroupsAfterPlayback(
        contentID: String,
        resolveGroups: @MainActor @Sendable @escaping () -> [CoreStreamSourceGroup]
    ) async {
        let pollNanoseconds: UInt64 = 250_000_000
        var deferral = ContinueWatchingHoardDeferral(
            activationCheckLimit: 120
        )
        while !Task.isCancelled {
            let active = await playbackActiveProvider()
            switch deferral.observe(playerActive: active) {
            case .run:
                await hoardResumedGroups(
                    contentID: contentID,
                    resolveGroups: resolveGroups
                )
                return
            case .abandon:
                return
            case .wait:
                do {
                    try await Task<Never, Never>.sleep(
                        nanoseconds: pollNanoseconds
                    )
                } catch {
                    return
                }
            }
        }
    }

    /// Descriptor-first resume polling, split from the network submission so the late-arrival decision surface
    /// is deterministic in a standalone test. Direct-only groups yield no candidates and polling continues.
    @MainActor
    static func resumedDescriptors(
        maxWaitMs: Int,
        pollIntervalMs: Int,
        resolveGroups: @MainActor @Sendable @escaping () -> [CoreStreamSourceGroup]
    ) async -> [Descriptor] {
        // The attempt count is DERIVED from two independently clamped values, so it gets its own ceiling: each
        // attempt resolves groups on the MainActor during playback start, and a wide wait over a short interval
        // would otherwise multiply into far more of that than either value alone looks like it buys. The baked
        // pair derives 20 attempts, well under the cap, so this changes nothing today.
        // The CAP, not the resolved count: this function is handed caller-supplied wait/interval values, which
        // need not be the resolved pair, so the ceiling has to be applied here rather than trusted from a
        // precomputed number. (Those were one field and disagreed between `.baked` and `validate({})`.)
        let deadline = min(RemoteConfig.snapshot.sourceIndexResumeHoardAttemptCap,
                           max(1, maxWaitMs / max(1, pollIntervalMs)))
        return await SourceIndexContract.firstNonEmpty(
            attempts: deadline,
            pollIntervalNanoseconds: UInt64(max(1, pollIntervalMs)) * 1_000_000
        ) {
            guard !CoreBridge.shared.playerActive else { return [] }
            let groups = resolveGroups()
            return descriptors(from: groups)
        }
    }

    // MARK: - SERVE: GET /sources?content_id=… (signed, opt-in + login-gated)

    /// Read the corroborated pooled sources for `contentID`. Returns `[]` unless the Singularity SERVE toggle is
    /// on AND the user is signed in AND consent is granted AND the fleet flag is on. Fail-soft to `[]` on any
    /// error, on the worker's `login_required` empty read, or when disabled.
    static func fetchPooled(contentID: String, isSignedIn: Bool) async -> [PooledSource] {
        let lifecycle = SourceIndexLifecycleClock.snapshot()
        let liveGate: @Sendable () async -> Bool = {
            guard SourceIndexLifecycleClock.snapshot() == lifecycle,
                  SourceIndexClient.isEnabled,
                  SourceIndexClient.serveEnabled else { return false }
            return await MainActor.run { VortXSyncManager.shared.isSignedIn }
        }
        return await fetchPooledUsing(
            contentID: contentID,
            isSignedIn: isSignedIn,
            gate: liveGate,
            moatProvider: {
                let liveSignedIn = await MainActor.run { VortXSyncManager.shared.isSignedIn }
                return await MoatToken.shared.current(isSignedIn: liveSignedIn)
            },
            transport: { request in try await sourceIndexTransport.boundedGetResponse(for: request) }
        )
    }

    /// The live GET decision boundary with injectable gate/token/transport seams. The gate is checked before
    /// token work, immediately after token mint/cache lookup, and again immediately before transport. A current
    /// nonempty moat token is mandatory, matching the worker's binding read gate.
    static func fetchPooledUsing(
        contentID: String,
        isSignedIn: Bool,
        gate: @escaping @Sendable () async -> Bool,
        moatProvider: @escaping @Sendable () async -> String?,
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async -> [PooledSource] {
        // Validate before logging or constructing a request. A caller-controlled or user-shaped value must not
        // enter telemetry or a query string even if a future call site bypasses contentID(...).
        guard let url = serveURL(contentID: contentID) else {
            diag(.fetchPooledSkip, reason: .malformedServeURL,
                 counts: [(.contentLen, SourceIndexDiag.identityLength(contentID))])
            return []
        }
        // SERVE opt-in gate: toggle on/off + signed-in state + master enable, with the decision logged. Sign-in
        // IS required (owner decision 2026-07-04: keep Singularity results a VortX-user-only benefit; the worker
        // enforces the same login gate and serves an empty list to a tokenless caller). Contribute stays open.
        let initiallyOpen = await gate()
        // Neither the content id nor the sign-in state is loggable: one is viewing history, the other is
        // account state. The open/closed decision is carried by which of the two lines below is emitted.
        diag(.fetchPooledGate)
        guard initiallyOpen else {
            diag(.fetchPooledGateClosed, reason: .gateClosed)
            return []
        }

        // Account/consent/source generation is checked at every page boundary, not only the first read.
        let currentMoat = await moatProvider()
        guard await gate(), let currentMoat, !currentMoat.isEmpty else {
            diag(.fetchPooledGateClosed, reason: .gateChangedOrNoMoat)
            return []
        }
        do {
            var pageURL = url
            let deadline = ProcessInfo.processInfo.systemUptime + SourceIndexContract.maxServeTraversalSeconds
            var totalBytes = 0
            var cursors = Set<String>()
            var identities = Set<String>()
            var requiresVersionedPage = false
            var sources: [PooledSource] = []
            while true {
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
                guard await gate(), !Task.isCancelled else {
                    diag(.fetchPooledGateClosed, reason: .gateClosedBeforeTransport)
                    return []
                }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw URLError(.timedOut) }
                var req = URLRequest(url: pageURL, timeoutInterval: min(requestTimeout, remaining))
                req.httpMethod = "GET"
                req.setValue("application/json", forHTTPHeaderField: "accept")
                VortXEdgeAuth.sign(&req)
                req.setValue(currentMoat, forHTTPHeaderField: MoatToken.header)
                diag(.fetchPooledGet, counts: [(.edgeSigned, req.value(forHTTPHeaderField: "X-VX-Sig") == nil ? 0 : 1), (.moatToken, 1)])
                let (data, resp) = try await transport(req)
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
                guard await gate(), !Task.isCancelled else {
                    diag(.fetchPooledGateClosed, reason: .gateClosedAfterTransport)
                    return []
                }
                guard let http = resp as? HTTPURLResponse, isSuccessfulHTTPStatus(http.statusCode) else {
                    diag(.fetchPooledHTTP, reason: .httpNon2xx,
                         counts: [(.status, (resp as? HTTPURLResponse)?.statusCode ?? -1)])
                    return []
                }
                guard data.count <= SourceIndexContract.maxResponseBodyBytes,
                      data.count <= SourceIndexContract.maxAssembledResponseBytes - totalBytes else {
                    throw SourceIndexTransportError.tooLarge
                }
                totalBytes += data.count
                let decoded = try JSONDecoder().decode(SourcesResponse.self, from: data)
                let page = decoded.sources ?? []
                if decoded.paginationVersion != nil {
                    guard case .some = decoded.sources else { throw SourceIndexTransportError.invalidAcknowledgement }
                    guard decoded.paginationVersion == 1,
                          page.count <= SourceIndexContract.maxServedSources,
                          let hasMore = decoded.hasMore,
                          hasMore == (decoded.nextCursor != nil) else {
                        throw SourceIndexTransportError.invalidAcknowledgement
                    }
                    requiresVersionedPage = true
                } else if requiresVersionedPage || decoded.nextCursor != nil || decoded.hasMore != nil {
                    throw SourceIndexTransportError.invalidAcknowledgement
                }
                for source in page {
                    // An ineligible observation must not consume a later valid row's identity.
                    guard (source.corroboration ?? 0) >= SourceIndexContract.minimumServedCorroboration else { continue }
                    if let kind = source.kind, let id = source.id {
                        guard identities.insert(kind + "\n" + id).inserted else { continue }
                    }
                    sources.append(source)
                }
                diag(.fetchPooledHTTPOK, outcome: SourceIndexDiag.Outcome(worker: decoded.reason),
                     counts: [(.status, http.statusCode), (.corroboratedSources, sources.count)])
                guard let cursor = decoded.nextCursor else {
                    guard await gate(), !Task.isCancelled else { return [] }
                    guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
                    return sources
                }
                guard SourceIndexContract.isValidServeCursor(cursor), cursors.insert(cursor).inserted,
                      let nextURL = serveURL(contentID: contentID, cursor: cursor) else {
                    throw SourceIndexTransportError.invalidAcknowledgement
                }
                pageURL = nextURL
            }
        } catch {
            // `localizedDescription` embeds the failing URL (hence the content id) on URLError, so only the
            // transport error CODE crosses into the log.
            diag(.fetchPooledHTTP, reason: .httpError,
                 counts: [(.code, (error as? URLError)?.errorCode ?? 0)])
            return []
        }
    }

    /// Requester facts retained for source compatibility and display. Transport admission is independent of
    /// these capabilities: a configured HTTP/usenet consumer does not prove a pooled URL connects publicly.
    /// Torrent identities continue through the requester's own resolver/cache checks.
    struct ServeCapabilities: Sendable {
        let canPlayDirectHTTP: Bool
        let hasUsenet: Bool
        /// The debrid providers THIS requester has configured, in the pool's code space (rd/tb/pm/ad). Used
        /// ONLY to surface a provider hint for a source the user can actually reach through their own account;
        /// the pool's provider claim never fabricates a cached badge (the live own-key cache-check is the
        /// authority). Empty by default so the torrent-only path stays byte-identical.
        let debridProviders: Set<String>

        init(canPlayDirectHTTP: Bool, hasUsenet: Bool, debridProviders: Set<String> = []) {
            self.canPlayDirectHTTP = canPlayDirectHTTP
            self.hasUsenet = hasUsenet
            self.debridProviders = debridProviders
        }

        /// The v1 behaviour: torrent-only. Kept as the default so pure-torrent reconstruction (and the
        /// deterministic contract tests) stay byte-identical to before this change.
        static let torrentOnly = ServeCapabilities(canPlayDirectHTTP: false, hasUsenet: false)
    }

    /// Turn canonical pooled torrent identities into playable `CoreStream`s, and
    /// carrying the pool's real display metadata so a Singularity row renders like any other source (resolution
    /// badge, size, seeders) through the SAME `StreamRanking` text parse the whole app uses. Pooled HTTP/NZB
    /// references are withheld until their complete connection path pins public peers across DNS, redirects
    /// and media subrequests. A URL syntax or credential check alone cannot provide that guarantee. The
    /// user's own add-on and LAN sources enter through their existing groups and are unaffected. Fail-soft.
    ///
    /// EVERY pooled field is UNTRUSTED contributor data. Quality is forced through the closed vocabulary, size
    /// and seeders are clamped, the source tag is charset-stripped, and the provider hint is shown only for a
    /// provider THIS requester has -- so an adversarial response can never inject arbitrary text into a row and
    /// the pool's provider claim never fabricates a cached badge (the own-key cache-check stays the authority).
    ///
    /// Metadata-poor rows sort after rich rows but remain available through the same lazy UI windows.
    static func streams(from pooled: [PooledSource],
                        capabilities: ServeCapabilities = .torrentOnly) -> [CoreStream] {
        var rich: [CoreStream] = []
        var anonymous: [CoreStream] = []
        for src in pooled {
            guard let kind = src.kind, SourceIndexContract.canReconstructPooledKind(kind),
                  let id = src.id, !id.isEmpty,
                  // MIRROR the worker's serve floor; never exceed it (the worker already applied its kind-aware
                  // floor before sending). Retained purely as defence against a malformed/absent count so real
                  // policy stays backend-tunable with no app release.
                  (src.corroboration ?? 0) >= SourceIndexContract.minimumServedCorroboration else { continue }
            let display = pooledDisplay(for: src, requesterProviders: capabilities.debridProviders)
            let stream: CoreStream?
            switch kind {
            case Kind.torrent.rawValue:
                // Shown to every requester; their OWN debrid cache-check badges + resolves it (a provider tag
                // from the pool never fabricates a cached badge -- the own-key check is the authority).
                guard let hash = SourceIndexContract.canonicalStoredInfoHash(id) else { continue }
                stream = make(name: display.name, description: display.description, infoHash: hash)
            default:
                continue
            }
            guard let stream else { continue }
            if display.hasMetadata { rich.append(stream) } else { anonymous.append(stream) }
        }
        let built = rich + anonymous
        diag(.streamsReconstruct, counts: [(.pooled, pooled.count), (.playable, built.count)])
        return built
    }

    /// One served row's DISPLAY, composed from normalized + bounded pooled metadata. Returns the parse text the
    /// row renders through (`name` is the human title line, `description` carries the parse tokens), plus whether
    /// the row carries any usable metadata (drives the anonymous-tail bound). All fields are untrusted:
    ///   - resolution is `normalizeQuality`'d to the closed vocabulary, so an odd/hostile quality string (a link,
    ///     free text) becomes "Other" and is simply omitted -- it is never echoed into the row,
    ///   - size is clamped to the same ceiling `StreamRanking` itself applies and printed in a form its size
    ///     parser reads back ("2.35 GB" / "850 MB"),
    ///   - seeders (torrent only) are clamped and printed as the "👤 N" token the ranker parses,
    ///   - the provider hint lists only debrid SERVICE codes (rd/tb/pm/ad -- never an add-on name) the requester
    ///     actually has configured, so it can never claim a source the user cannot reach,
    ///   - the source tag is charset-stripped, length-bounded, and folded ONLY into the parse text, never shown
    ///     as a visible name (the row's shown label stays the neutral "Singularity").
    static func pooledDisplay(for src: PooledSource,
                              requesterProviders: Set<String>) -> (name: String, description: String, hasMetadata: Bool) {
        let resolution = pooledResolutionToken(src.quality)
        let size = pooledSizeText(src.sizeBytes)
        let seeders = pooledSeedersText(kind: src.kind, seeders: src.seeders)
        let providerHint = pooledProviderHint(providers: src.providers, requester: requesterProviders)
        let tag = pooledSourceTag(src.sourceTag)

        let hasMetadata = resolution != nil || size != nil || seeders != nil
            || providerHint != nil || tag != nil

        // Visible title line: neutral brand plus, when present, the requester-reachable provider hint. Never the
        // untrusted tag or the raw pooled quality string.
        let name = providerHint.map { "Singularity · \($0)" } ?? "Singularity"
        // Parse-only text StreamRanking reads for the resolution badge, size line, and seeder-aware ranking. The
        // sanitized tag is folded in here (parse layer only) so any quality token it carries still classifies.
        let description = ([resolution, size, seeders, tag].compactMap { $0 } + ["Singularity source"])
            .joined(separator: " ")
        return (name, description, hasMetadata)
    }

    /// The closed-vocabulary resolution label for a pooled quality string, or nil when the pool carries no
    /// recognizable resolution (so the row honestly shows no resolution rather than a fabricated one). Untrusted
    /// input collapses to "Other" -> nil, so a hostile quality value is never echoed.
    static func pooledResolutionToken(_ quality: String?) -> String? {
        let normalized = SourceIndexContract.normalizeQuality(quality ?? "")
        return normalized == "Other" ? nil : normalized
    }

    /// A bounded, human size string StreamRanking's own size parser reads back ("2.35 GB" / "850 MB"), or nil
    /// when the size is absent or below a meaningful floor. The byte count is clamped to the SAME ceiling
    /// `StreamRanking.sizeGB` applies (100000 GB), so an adversarial MAX size can only ever print a bounded value.
    static func pooledSizeText(_ sizeBytes: Int64?) -> String? {
        guard let raw = sizeBytes, raw > 0 else { return nil }
        let bytes = Double(min(max(0, raw), SourceIndexContract.maxSafeSizeBytes))
        let gb = min(bytes / 1_073_741_824, 100_000)          // 1024^3, clamped like StreamRanking
        if gb >= 1 { return String(format: "%.2f GB", gb) }
        let mb = bytes / 1_048_576                            // 1024^2
        return mb >= 1 ? String(format: "%.0f MB", mb) : nil
    }

    /// The "👤 N" seeder token StreamRanking parses, for a TORRENT row with a positive advertised swarm, clamped
    /// to the parse boundary. Absent/zero seeders yield nil (unknown, not an explicitly dead swarm).
    static func pooledSeedersText(kind: String?, seeders: Int?) -> String? {
        guard kind == Kind.torrent.rawValue, let s = seeders, s > 0 else { return nil }
        return "👤 \(min(s, SourceIndexContract.maxSeeders))"
    }

    /// A neutral provider hint (uppercased debrid SERVICE codes: RD/TB/PM/AD) for the intersection of the row's
    /// pooled provider facts with the providers THIS requester has configured. Empty intersection -> nil, so the
    /// row never advertises a provider the user cannot reach, and no add-on name is ever surfaced.
    static func pooledProviderHint(providers: [String]?, requester: Set<String>) -> String? {
        guard let providers, !requester.isEmpty else { return nil }
        let matched = Set(providers.compactMap { SourceIndexContract.normalizeProviderTag($0) })
            .intersection(requester)
        guard !matched.isEmpty else { return nil }
        return matched.sorted().map { $0.uppercased() }.joined(separator: " · ")
    }

    /// A sanitized, length-bounded source tag, or nil when empty. Charset-stripped to the stored vocabulary the
    /// worker uses, so no punctuation, emoji, or credential-shaped text survives into the parse layer.
    static func pooledSourceTag(_ tag: String?) -> String? {
        guard let trimmed = tag?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let safe = trimmed
            .replacingOccurrences(of: "[^A-Za-z0-9 ._-]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !safe.isEmpty else { return nil }
        return String(safe.prefix(48))
    }

    /// The requester's configured debrid providers, mapped to the pool's provider codes (rd/tb/pm/ad). Used only
    /// to surface a provider hint for a source THIS user can reach -- never to fabricate a cached badge.
    @MainActor
    static func configuredDebridProviders() -> Set<String> {
        var set: Set<String> = []
        if DebridKeys.shared.isConfigured(.realDebrid) { set.insert("rd") }
        if DebridKeys.shared.isConfigured(.torBox) { set.insert("tb") }
        if DebridKeys.shared.isConfigured(.premiumize) { set.insert("pm") }
        if DebridKeys.shared.isConfigured(.allDebrid) { set.insert("ad") }
        return set
    }

    /// Deterministic decode boundary used by the live GET path's contract tests. Invalid JSON is empty and a
    /// valid bounded response retains every row; the page assembler validates the versioned server contract.
    static func pooledSources(fromResponseData data: Data) -> [PooledSource] {
        guard let decoded = try? JSONDecoder().decode(SourcesResponse.self, from: data) else { return [] }
        return decoded.sources ?? []
    }

    static func pooledSources(statusCode: Int, fromResponseData data: Data) -> [PooledSource] {
        guard isSuccessfulHTTPStatus(statusCode) else { return [] }
        return pooledSources(fromResponseData: data)
    }

    static func isSuccessfulHTTPStatus(_ statusCode: Int) -> Bool {
        (200..<300).contains(statusCode)
    }

    // MARK: - Feature gates

    /// The master gate for the whole client: consent (give-to-get) AND the fleet feature flag. When off, HOARD
    /// and SERVE are both hard no-ops that never touch the network.
    static var isEnabled: Bool {
        MoatConsent.contributeAndConsume && fleetEnabled
    }

    /// The RemoteConfig fleet kill switch on its own. Split out of `isEnabled` so a closed gate can name WHICH
    /// half is shut without a call site having to recompute either half.
    static var fleetEnabled: Bool {
        RemoteConfig.snapshot.isFeatureOn("sourceIndex", default: RemoteConfigDefaults.featureSourceIndex)
    }

    /// Which reason a closed master gate reports. The fleet flag is server-side config and is named outright;
    /// otherwise the user-level gate is what is shut and the neutral spelling is used (the consequence of the
    /// split is documented on `SourceIndexDiag.Reason.gateOff`).
    static var closedGateReason: SourceIndexDiag.Reason {
        fleetEnabled ? .gateOff : .fleetOff
    }

    /// The per-user SERVE opt-in (the "Singularity" Settings toggle). Default ON, absent key reads as true
    /// (give-to-get; still sign-in gated in fetchPooled), mirroring MoatConsent.contributeAndConsume.
    static let serveKey = "vortx.singularity.serve"
    static var serveEnabled: Bool {
        if UserDefaults.standard.object(forKey: serveKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: serveKey)
    }

    // MARK: - Singularity source-group identity (shared by the iOS + tvOS source lists)

    /// The stable group id `merged(into:)` stamps on Singularity's merged source group, so the source lists
    /// can find it without a magic string.
    static let groupID = "vortx.singularity.sources"
    /// The user-facing label on Singularity's source group + rows. Kept as one constant so the row labels
    /// and the merge all read identically.
    ///
    /// NOTE (owner decision): Singularity renders INLINE ONLY, as this one merged group flowing through
    /// the ranked list like any add-on, sortable with the user's sort. The old pinned top-of-list section
    /// (`pinnedStreams` / `pinnedSectionMax`) duplicated the same sources unsortably above the list and
    /// was removed on both platforms.
    static let groupAddon = "Singularity"

    // MARK: - Helpers

    /// The overall per-title cap on descriptors uploaded. Far above real fan-out (a title with more unique
    /// sources than this drops the tail, which is acceptable). At `batchSize` per POST this is at most 125 POSTs.
    /// RemoteConfig can only lower it (clamp 16...2000, baked 2000), so the fleet can shed the tail on a
    /// pathological title without a build but can never buy itself more background POSTs.
    private static var maxDescriptorsPerTitle: Int { RemoteConfig.snapshot.sourceIndexMaxDescriptorsPerTitle }
    /// Descriptors per POST. Sixteen sources produce 49 D1 statements (3 each plus one retention prune), under
    /// Cloudflare D1's 50-query Free-plan invocation limit. Keep this equal to the worker maximum: the clamp
    /// (1...16, baked 16) pins the ceiling there because a larger POST is rejected whole.
    static var batchSize: Int { RemoteConfig.snapshot.sourceIndexBatchSize }
    /// Delay between sequential batch POST starts. Just over one second keeps each process near 55/minute,
    /// leaving headroom within the worker's 240/minute per-IP limit for several devices behind one NAT.
    /// RemoteConfig can only lengthen it (clamp 1100...30000, baked 1100), never crowd the worker faster.
    private static var interBatchDelayMs: UInt64 { UInt64(RemoteConfig.snapshot.sourceIndexInterBatchDelayMs) }
    /// Per-request budget for both the contribute POST and the serve GET. Shorten-only from remote
    /// (clamp 3...8, baked 8) so a slow worker fails fast instead of stacking attempts against itself.
    private static var requestTimeout: TimeInterval { RemoteConfig.snapshot.sourceIndexRequestTimeout }

    /// Source Index has one confidentiality origin. A RemoteConfig value is accepted only when it is an exact
    /// spelling of that HTTPS root; every scheme, host-case, userinfo, port, path, query, or fragment variation
    /// falls back to the baked root before signing or request construction.
    static let bakedBaseURL = URL(string: "https://sources.vortx.tv")!
    static func normalizedBaseURL(override candidate: URL?) -> URL {
        guard let candidate else { return bakedBaseURL }
        let raw = candidate.absoluteString
        guard raw == bakedBaseURL.absoluteString || raw == bakedBaseURL.absoluteString + "/" else {
            return bakedBaseURL
        }
        return bakedBaseURL
    }

    private static var baseURL: URL {
        normalizedBaseURL(override: RemoteConfig.snapshot.endpoint("sources"))
    }

    /// One dedicated no-redirect session is shared by both signed GET and POST paths.
    private static let sourceIndexTransport = SourceIndexHTTPTransport.shared
    nonisolated(unsafe) private static var contributionTransportStorage:
        @Sendable (URLRequest) async throws -> Void = { request in
            try await sourceIndexTransport.acknowledgeContribution(for: request)
        }
    private static let contributionTransportLock = NSLock()

    /// Replaceable only by the standalone contract harness. Production always
    /// uses the shared bounded, no-redirect transport above.
    static var contributionTransport:
        @Sendable (URLRequest) async throws -> Void {
        get {
            contributionTransportLock.withLock {
                contributionTransportStorage
            }
        }
        set {
            contributionTransportLock.withLock {
                contributionTransportStorage = newValue
            }
        }
    }

    /// Whether an id is already in its canonical pooled form for its kind, used by the upload coordinator's
    /// at-most-once reservation. Torrent requires the exact stored 40-hex; http/usenet require only that the
    /// client-side strip accepts the value (idempotency quirks of URL re-serialization must not silently drop a
    /// legitimate contribution, and the dedup key is the id string either way).
    static func isCanonicalPoolID(kind: String, id: String) -> Bool {
        switch kind {
        case Kind.torrent.rawValue:
            return SourceIndexContract.canonicalStoredInfoHash(id) == id
        case Kind.http.rawValue, Kind.usenet.rawValue:
            return SourceIndexContract.normalizePooledNonTorrentID(kind: kind, raw: id) != nil
        default:
            return false
        }
    }

    /// Pure SERVE request builder shared with standalone tests. Invalid title keys return nil before telemetry
    /// or network work. Filter on the worker before paging so unsupported URL/NZB kinds do not consume
    /// torrent-only client work. The cursor is opaque and may never replace the baked request origin.
    static func serveURL(contentID: String, cursor: String? = nil) -> URL? {
        if let cursor, !SourceIndexContract.isValidServeCursor(cursor) { return nil }
        guard SourceIndexContract.canonicalContentID(contentID) == contentID,
              var components = URLComponents(
                url: baseURL.appendingPathComponent("sources"),
                resolvingAgainstBaseURL: false
              ) else { return nil }
        components.queryItems = [
            URLQueryItem(name: "content_id", value: contentID),
            URLQueryItem(name: "kind", value: Kind.torrent.rawValue),
            URLQueryItem(name: "paged", value: "1"),
        ]
        if let cursor { components.queryItems?.append(URLQueryItem(name: "cursor", value: cursor)) }
        return components.url
    }

    /// The HTTP status and worker counts a failed POST can state, for the POST RESULT line: a refused 2xx reads
    /// differently from a 5xx or a transport failure. Counts only; never a body, URL or identifier.
    static func contributionResultCounts(for error: Error) -> [(SourceIndexDiag.Count, Int)] {
        switch error as? SourceIndexTransportError {
        case let .badStatus(status)?:
            return [(.status, status)]
        case let .refusedAcknowledgement(status, accepted, rejected)?:
            return [(.status, status), (.accepted, accepted), (.rejected, rejected)]
        default:
            return []
        }
    }

    static func contributionFailureKind(for error: Error) -> SourceContributionFailureKind {
        if Task.isCancelled || error is CancellationError { return .cancelled }
        if let transport = error as? SourceIndexTransportError {
            switch transport {
            case let .badStatus(status):
                if status == 401 || status == 403 { return .authentication }
                if status == 408 || status == 425 || status == 429 || (500...599).contains(status) {
                    return .transient
                }
                if [400, 409, 413, 415, 422].contains(status) { return .validation }
                return .permanent
            case .invalidLength, .tooLarge:
                return .permanent
            case .invalidAcknowledgement:
                return .transient
            case .refusedAcknowledgement:
                // The worker answered and refused: re-posting the identical batch in this lifecycle can only be
                // refused again. Non-transient, so the coordinator backs off further posts for the lifecycle.
                return .permanent
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return .cancelled
            case .badURL, .unsupportedURL, .userAuthenticationRequired,
                 .userCancelledAuthentication, .appTransportSecurityRequiresSecureConnection,
                 .dataLengthExceedsMaximum:
                return .permanent
            default:
                return .transient
            }
        }
        return .transient
    }

    /// Build a `CoreStream` via JSON decode (the all-optional field set has no memberwise init), mirroring
    /// `TorBoxSearch.make`. Exactly one of infoHash / url / nzbUrl identifies the served row's kind.
    private static func make(name: String, description: String,
                             infoHash: String? = nil, url: String? = nil, nzbUrl: String? = nil) -> CoreStream? {
        var json: [String: Any] = ["name": name, "description": description]
        if let infoHash { json["infoHash"] = infoHash }
        if let url { json["url"] = url }
        if let nzbUrl { json["nzbUrl"] = nzbUrl }
        return decodeStream(json)
    }
    private static func decodeStream(_ json: [String: Any]) -> CoreStream? {
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(CoreStream.self, from: data)
    }

    // MARK: - Decodable wire shape

    private struct SourcesResponse: Decodable {
        let sources: [PooledSource]?
        let reason: String?
        let paginationVersion: Int?
        let nextCursor: String?
        let hasMore: Bool?
    }
}

// MARK: - Source Index HTTP transport

enum SourceIndexTransportError: Error, Equatable, Sendable {
    case invalidLength
    case tooLarge
    case badStatus(Int)
    case invalidAcknowledgement
    /// A parsed 2xx answer that refused the batch (ok:false or rejected rows), with its counts.
    case refusedAcknowledgement(status: Int, accepted: Int, rejected: Int)
}

/// Redirects are never followed, including same-origin redirects. Signed Source Index requests are valid only
/// for their original method, path, and body; forwarding them would move authorization headers to a request the
/// client did not sign. Returning nil makes URLSession surface the original 30x response to the caller.
final class SourceIndexNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let redirectObserver: @Sendable (Int) -> Void

    init(redirectObserver: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.redirectObserver = redirectObserver
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        redirectObserver(response.statusCode)
        completionHandler(nil)
    }
}

/// One bounded, no-redirect URLSession transport used for both Source Index reads and contributions. The
/// injectable configuration is for the standalone real-URLSession redirect harness.
final class SourceIndexHTTPTransport: @unchecked Sendable {
    static let shared = SourceIndexHTTPTransport()

    /// RemoteConfig shortens request idle time within 3...8 seconds. An idle timeout resets on received
    /// data, so it cannot bound a trickled GET/ACK. Cap Foundation's complete-resource lifetime separately.
    static let maximumResourceTimeout: TimeInterval = 8

    static func boundedResourceTimeout(_ supplied: TimeInterval) -> TimeInterval {
        guard supplied.isFinite, supplied > 0 else { return maximumResourceTimeout }
        return min(supplied, maximumResourceTimeout)
    }

    let session: URLSession

    init(
        configuration: URLSessionConfiguration = .ephemeral,
        redirectObserver: @escaping @Sendable (Int) -> Void = { _ in }
    ) {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = Self.boundedResourceTimeout(
            configuration.timeoutIntervalForResource
        )
        session = URLSession(
            configuration: configuration,
            delegate: SourceIndexNoRedirectDelegate(redirectObserver: redirectObserver),
            delegateQueue: nil
        )
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// Stream actual response bytes into a hard 64 KiB cap. Content-Length is a rejection hint only; an absent
    /// or dishonest header cannot bypass the incremental cap. Cap-plus-one explicitly cancels the task.
    func boundedGetResponse(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        let declaredLength = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length")
        guard var accumulator = SourceIndexContract.BoundedBodyAccumulator(contentLength: declaredLength) else {
            bytes.task.cancel()
            throw SourceIndexTransportError.invalidLength
        }
        return try await withTaskCancellationHandler {
            for try await byte in bytes {
                guard accumulator.append(byte) else {
                    bytes.task.cancel()
                    throw SourceIndexTransportError.tooLarge
                }
            }
            return (accumulator.data, response)
        } onCancel: {
            bytes.task.cancel()
        }
    }

    /// Read at most 512 acknowledgement bytes and require semantic acceptance of the exact encoded batch.
    /// Every exit cancels the task; task cancellation also tears down an in-progress response read promptly.
    func acknowledgeContribution(for request: URLRequest) async throws {
        guard let expected = SourceIndexContract.contributedSourceCount(in: request.httpBody) else {
            throw SourceIndexTransportError.invalidAcknowledgement
        }
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else {
            throw SourceIndexTransportError.badStatus(-1)
        }
        guard SourceIndexClient.isSuccessfulHTTPStatus(http.statusCode) else {
            throw SourceIndexTransportError.badStatus(http.statusCode)
        }
        guard var acknowledgement = SourceIndexContract.BoundedBodyAccumulator(
            contentLength: http.value(forHTTPHeaderField: "Content-Length"),
            maximumBytes: SourceIndexContract.maxContributionAcknowledgementBytes
        ) else { throw SourceIndexTransportError.invalidAcknowledgement }
        try await withTaskCancellationHandler {
            for try await byte in bytes {
                guard acknowledgement.append(byte) else { throw SourceIndexTransportError.invalidAcknowledgement }
            }
            try Task.checkCancellation()
            switch SourceIndexContract.contributionReceipt(acknowledgement.data, expectedSourceCount: expected) {
            case .accepted:
                break
            case let .refused(accepted, rejected):
                throw SourceIndexTransportError.refusedAcknowledgement(
                    status: http.statusCode, accepted: accepted, rejected: rejected)
            case .unrecognized:
                throw SourceIndexTransportError.invalidAcknowledgement
            }
        } onCancel: {
            bytes.task.cancel()
        }
    }
}

// MARK: - Process-wide HOARD coordination

/// A small, fixed retry policy for contribution POSTs. Attempts are bounded, the delay doubles after each
/// transient failure, and jitter is capped so tests can inject an exact value without changing production
/// timing. Permanent HTTP rejection never reaches this policy.
struct SourceContributionRetryPolicy: Equatable, Sendable {
    static let live = SourceContributionRetryPolicy(
        maximumAttempts: 3,
        baseDelayNanoseconds: 1_100_000_000,
        maximumDelayNanoseconds: 8_000_000_000,
        jitterRangePermille: 200
    )

    let maximumAttempts: Int
    let baseDelayNanoseconds: UInt64
    let maximumDelayNanoseconds: UInt64
    let jitterRangePermille: Int

    init(
        maximumAttempts: Int,
        baseDelayNanoseconds: UInt64,
        maximumDelayNanoseconds: UInt64,
        jitterRangePermille: Int
    ) {
        self.maximumAttempts = max(1, maximumAttempts)
        self.maximumDelayNanoseconds = min(
            max(1, maximumDelayNanoseconds),
            UInt64.max / 1_000
        )
        self.baseDelayNanoseconds = min(
            max(1, baseDelayNanoseconds),
            self.maximumDelayNanoseconds
        )
        self.jitterRangePermille = min(500, max(0, jitterRangePermille))
    }

    /// `attempt` is the failed one-based attempt number. nil means the retry budget is exhausted.
    func retryDelayNanoseconds(afterAttempt attempt: Int, jitterPermille: Int) -> UInt64? {
        guard attempt > 0, attempt < maximumAttempts else { return nil }
        var delay = baseDelayNanoseconds
        if attempt > 1 {
            for _ in 1..<attempt {
                let (doubled, overflow) = delay.multipliedReportingOverflow(by: 2)
                delay = overflow ? maximumDelayNanoseconds : min(doubled, maximumDelayNanoseconds)
            }
        }
        let boundedJitter = min(jitterRangePermille, max(-jitterRangePermille, jitterPermille))
        let magnitude = UInt64(abs(boundedJitter))
        let delta = delay * magnitude / 1_000
        if boundedJitter < 0 { return delay - delta }
        let (adjusted, overflow) = delay.addingReportingOverflow(delta)
        return min(overflow ? maximumDelayNanoseconds : adjusted, maximumDelayNanoseconds)
    }
}

enum SourceContributionFailureKind: Equatable, Sendable {
    case transient
    case validation
    case authentication
    case permanent
    case cancelled
}

/// Only opaque SHA-256 receipts are persisted. No title id, infohash, URL, account value, or descriptor body
/// enters SettingsBackup or sync. These local, reconstructible delivery receipts live in a file, never
/// preferences: tvOS terminates processes whose defaults database reaches 1 MiB.
struct SourceContributionReceiptState: Codable, Equatable, Sendable {
    static let schema = 1

    let schema: Int
    let delivered: [String]
    let rejected: [String]

    init(delivered: [String], rejected: [String]) {
        schema = Self.schema
        self.delivered = delivered
        self.rejected = rejected
    }
}

enum SourceContributionReceiptLoad: Sendable {
    case empty
    case loaded(SourceContributionReceiptState)
    case unavailable
}

protocol SourceContributionReceiptPersisting: Sendable {
    func load() -> SourceContributionReceiptLoad
    @discardableResult func save(_ state: SourceContributionReceiptState) -> Bool
}

final class SourceContributionFileReceiptStore: SourceContributionReceiptPersisting, @unchecked Sendable {
    static let shared = SourceContributionFileReceiptStore()

    private static let dataKey = "delivery-receipts-v1"
    private static let fileBackedKey = "delivery-receipts-file-backed-v1"
    private let fileURL: URL?
    private let legacyDefaults: UserDefaults?
    private let lock = NSLock()

    init(fileURL: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("VortXSourceDelivery", isDirectory: true)
        .appendingPathComponent("delivery-receipts-v1.json"),
         legacyDefaults: UserDefaults? = UserDefaults(suiteName: "tv.vortx.source-index-delivery")) {
        self.fileURL = fileURL
        self.legacyDefaults = legacyDefaults
    }

    func load() -> SourceContributionReceiptLoad {
        lock.withLock {
            guard let fileURL else { return .unavailable }
            let data: Data
            if FileManager.default.fileExists(atPath: fileURL.path) {
                guard let stored = try? Data(contentsOf: fileURL) else { return .unavailable }
                data = stored
            } else if let legacy = legacyDefaults?.data(forKey: Self.dataKey) {
                data = legacy
            } else {
                // tvOS may purge caches. A missing established ledger is NOT a new installation:
                // stop contributing instead of silently re-submitting previously delivered entries.
                return legacyDefaults?.bool(forKey: Self.fileBackedKey) == true ? .unavailable : .empty
            }
            guard let decoded = try? JSONDecoder().decode(SourceContributionReceiptState.self, from: data),
                  decoded.schema == SourceContributionReceiptState.schema else {
                return .unavailable
            }
            // Copy and verify BEFORE retiring the old key. A failed migration closes contributions for
            // this process instead of discarding receipts and re-submitting the entire library.
            if legacyDefaults?.object(forKey: Self.dataKey) != nil {
                guard write(data, to: fileURL) else { return .unavailable }
                legacyDefaults?.removeObject(forKey: Self.dataKey)
            }
            if legacyDefaults?.bool(forKey: Self.fileBackedKey) != true {
                legacyDefaults?.set(true, forKey: Self.fileBackedKey)
            }
            return .loaded(decoded)
        }
    }

    @discardableResult
    func save(_ state: SourceContributionReceiptState) -> Bool {
        lock.withLock {
            guard let fileURL, let data = try? JSONEncoder().encode(state) else { return false }
            guard write(data, to: fileURL) else { return false }
            legacyDefaults?.removeObject(forKey: Self.dataKey)
            if legacyDefaults?.bool(forKey: Self.fileBackedKey) != true {
                legacyDefaults?.set(true, forKey: Self.fileBackedKey)
            }
            return true
        }
    }

    private func write(_ data: Data, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return try Data(contentsOf: url) == data
        } catch {
            return false
        }
    }
}

private enum SourceContributionReceipt {
    static func key(
        contentID: String,
        descriptor: SourceIndexClient.Descriptor
    ) -> String {
        let canonical = "\(contentID.utf8.count):\(contentID)"
            + "\(descriptor.kind.utf8.count):\(descriptor.kind)"
            + "\(descriptor.id.utf8.count):\(descriptor.id)"
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func isValid(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        }
    }
}

/// One process-wide actor shared by detail and resume call sites. It atomically reserves descriptor work, keeps
/// the reservation through bounded transient retries, and commits an opaque durable receipt only after a 2xx.
/// Cancellation and terminal transport failure release the reservation. Validation rejection is durably terminal,
/// while authentication/protocol rejection opens a lifecycle-scoped circuit. Once bounded capacity is full, new
/// work stops instead of evicting an old success receipt and allowing a duplicate after restart.
actor SourceUploadCoordinator {
    static let shared = SourceUploadCoordinator(
        persistence: SourceContributionFileReceiptStore.shared
    )

    private struct StoredReservation {
        let keys: [String]
        let descriptors: [SourceIndexClient.Descriptor]
        let lifecycle: SourceIndexLifecycleSnapshot
        var attempts: Int = 0
        var inFlight = false
        var retryNotBeforeNanoseconds: UInt64?
    }

    private let maxEntries: Int
    private let persistence: (any SourceContributionReceiptPersisting)?
    private var storageAvailable = true
    private var delivered: Set<String> = []
    private var rejected: Set<String> = []
    private var pending: Set<String> = []
    private var reservations: [UInt64: StoredReservation] = [:]
    private var nextReservationID: UInt64 = 1
    private var nextPostNanoseconds: UInt64?
    private var circuitLifecycle: SourceIndexLifecycleSnapshot?

    init(
        maxEntries: Int = 40_000,
        persistence: (any SourceContributionReceiptPersisting)? = nil
    ) {
        self.maxEntries = maxEntries
        self.persistence = persistence
        guard maxEntries > 0, let persistence else { return }
        switch persistence.load() {
        case .empty:
            break
        case let .loaded(state):
            let delivered = Set(state.delivered)
            let rejected = Set(state.rejected)
            let valuesAreCanonical = state.delivered.allSatisfy(SourceContributionReceipt.isValid)
                && state.rejected.allSatisfy(SourceContributionReceipt.isValid)
            guard valuesAreCanonical,
                  delivered.count == state.delivered.count,
                  rejected.count == state.rejected.count,
                  delivered.isDisjoint(with: rejected),
                  delivered.count + rejected.count <= maxEntries else {
                storageAvailable = false
                return
            }
            self.delivered = delivered
            self.rejected = rejected
        case .unavailable:
            storageAvailable = false
        }
    }

    struct Reservation: Sendable {
        let id: UInt64
        let descriptors: [SourceIndexClient.Descriptor]
    }

    enum LaunchDecision: Sendable {
        case wait(UInt64)
        case launch([SourceIndexClient.Descriptor])
        case unavailable
    }

    enum AttemptResult: Sendable {
        case succeeded
        case transient(jitterPermille: Int)
        case validationRejected
        case authorizationRejected
        case permanentRejected
        case cancelled
    }

    enum FinishDecision: Equatable, Sendable {
        case completed
        case retry
        case released
    }

    func reserve(
        contentID: String,
        descriptors: [SourceIndexClient.Descriptor],
        lifecycle: SourceIndexLifecycleSnapshot = SourceIndexLifecycleClock.snapshot()
    ) -> Reservation? {
        guard storageAvailable,
              maxEntries > 0,
              nextReservationID < UInt64.max,
              SourceIndexContract.canonicalContentID(contentID) == contentID else { return nil }
        if let circuitLifecycle {
            guard circuitLifecycle != lifecycle else { return nil }
            self.circuitLifecycle = nil
        }
        var fresh: [SourceIndexClient.Descriptor] = []
        var keys: [String] = []
        var local = Set<String>()
        for descriptor in descriptors {
            guard SourceIndexClient.isCanonicalPoolID(kind: descriptor.kind, id: descriptor.id) else { continue }
            let key = SourceContributionReceipt.key(contentID: contentID, descriptor: descriptor)
            guard !delivered.contains(key), !rejected.contains(key),
                  !pending.contains(key), local.insert(key).inserted else { continue }
            guard delivered.count + rejected.count + pending.count + keys.count < maxEntries else { break }
            keys.append(key)
            fresh.append(descriptor)
        }
        guard !fresh.isEmpty else { return nil }

        let id = nextReservationID
        nextReservationID += 1
        pending.formUnion(keys)
        reservations[id] = StoredReservation(
            keys: keys,
            descriptors: fresh,
            lifecycle: lifecycle
        )
        return Reservation(id: id, descriptors: fresh)
    }

    func release(_ reservation: Reservation) {
        guard let stored = reservations.removeValue(forKey: reservation.id) else { return }
        pending.subtract(stored.keys)
    }

    /// Recheck the current global not-before boundary at actual wake time. A delayed sleeper cannot reuse an
    /// expired precomputed slot: the first ready caller atomically claims now, and every other caller gets a
    /// fresh delay. A failure can move the boundary while callers sleep, and they must honor it on re-entry.
    func prepareLaunch(
        _ reservation: Reservation,
        nowNanoseconds: UInt64,
        intervalNanoseconds: UInt64,
        gate: @Sendable () -> Bool = { true }
    ) -> LaunchDecision {
        guard gate() else {
            release(reservation)
            return .unavailable
        }
        guard var stored = reservations[reservation.id], !stored.inFlight else { return .unavailable }
        // A sibling request can reject the shared authorization while this reservation is sleeping behind the
        // global pacing boundary. Recheck the circuit at the actual launch edge so already-reserved work cannot
        // escape after a 401/403 or protocol rejection. Releasing here also lets a later lifecycle reserve it.
        if circuitLifecycle == stored.lifecycle {
            release(reservation)
            return .unavailable
        }
        let notBefore = max(
            nextPostNanoseconds ?? nowNanoseconds,
            stored.retryNotBeforeNanoseconds ?? nowNanoseconds
        )
        if nowNanoseconds < notBefore { return .wait(notBefore - nowNanoseconds) }

        stored.attempts += 1
        stored.inFlight = true
        stored.retryNotBeforeNanoseconds = nil
        reservations[reservation.id] = stored
        let (next, overflow) = nowNanoseconds.addingReportingOverflow(intervalNanoseconds)
        nextPostNanoseconds = overflow ? UInt64.max : next
        return .launch(stored.descriptors)
    }

    func finishAttempt(
        _ reservation: Reservation,
        result: AttemptResult,
        nowNanoseconds: UInt64,
        retryPolicy: SourceContributionRetryPolicy
    ) -> FinishDecision {
        guard var stored = reservations[reservation.id], stored.inFlight else { return .released }
        switch result {
        case .succeeded:
            // Validate ownership on the actor immediately before persisting receipt keys, after network ACK.
            // A cancellation/session/consent/fleet change while the POST was suspended must remain retryable.
            guard !Task.isCancelled, SourceIndexLifecycleClock.snapshot() == stored.lifecycle,
                  SourceIndexClient.isEnabled else {
                reservations.removeValue(forKey: reservation.id)
                pending.subtract(stored.keys)
                return .released
            }
            reservations.removeValue(forKey: reservation.id)
            pending.subtract(stored.keys)
            delivered.formUnion(stored.keys)
            persistTerminalState()
            return .completed
        case let .transient(jitterPermille):
            guard let delay = retryPolicy.retryDelayNanoseconds(
                afterAttempt: stored.attempts,
                jitterPermille: jitterPermille
            ) else {
                reservations.removeValue(forKey: reservation.id)
                pending.subtract(stored.keys)
                return .released
            }
            let (notBefore, overflow) = nowNanoseconds.addingReportingOverflow(delay)
            stored.inFlight = false
            stored.retryNotBeforeNanoseconds = overflow ? UInt64.max : notBefore
            reservations[reservation.id] = stored
            nextPostNanoseconds = max(
                nextPostNanoseconds ?? nowNanoseconds,
                stored.retryNotBeforeNanoseconds ?? UInt64.max
            )
            return .retry
        case .validationRejected:
            reservations.removeValue(forKey: reservation.id)
            pending.subtract(stored.keys)
            rejected.formUnion(stored.keys)
            persistTerminalState()
            return .completed
        case .authorizationRejected, .permanentRejected:
            reservations.removeValue(forKey: reservation.id)
            pending.subtract(stored.keys)
            circuitLifecycle = stored.lifecycle
            return .completed
        case .cancelled:
            reservations.removeValue(forKey: reservation.id)
            pending.subtract(stored.keys)
            return .released
        }
    }

    @discardableResult
    private func persistTerminalState() -> Bool {
        guard let persistence else { return true }
        let state = SourceContributionReceiptState(
            delivered: delivered.sorted(),
            rejected: rejected.sorted()
        )
        guard persistence.save(state) else {
            storageAvailable = false
            return false
        }
        return true
    }
}

struct SourceContributionRuntime: Sendable {
    let coordinator: SourceUploadCoordinator
    let retryPolicy: SourceContributionRetryPolicy
    let nowNanoseconds: @Sendable () -> UInt64
    let sleepNanoseconds: @Sendable (UInt64) async throws -> Void
    let jitterPermille: @Sendable () -> Int
    let transport: @Sendable (URLRequest) async throws -> Void

    static func live() -> SourceContributionRuntime {
        SourceContributionRuntime(
            coordinator: .shared,
            retryPolicy: .live,
            nowNanoseconds: { DispatchTime.now().uptimeNanoseconds },
            sleepNanoseconds: { try await Task<Never, Never>.sleep(nanoseconds: $0) },
            jitterPermille: { Int.random(in: -200...200) },
            transport: SourceIndexClient.contributionTransport
        )
    }
}

// MARK: - Active SERVE request coalescing

/// Coalesces only requests that are currently in flight. Completed values and failures are removed before any
/// waiter resumes, so a recreated view always refetches and can never warm-paint a stale prior response.
actor SourceIndexFetchCoalescer {
    static let shared = SourceIndexFetchCoalescer()

    private struct Key: Hashable {
        let contentID: String
        let isSignedIn: Bool
        let sourceGeneration: UInt64
        let sessionGeneration: UInt64
    }

    private struct Entry {
        let id: UInt64
        var waiters: [CheckedContinuation<[SourceIndexClient.PooledSource], Never>]
        var task: Task<Void, Never>?
    }

    private var entries: [Key: Entry] = [:]
    private var nextID: UInt64 = 1

    func fetch(
        contentID: String,
        isSignedIn: Bool,
        lifecycle: SourceIndexLifecycleSnapshot = SourceIndexLifecycleClock.snapshot(),
        operation: @escaping @Sendable () async throws -> [SourceIndexClient.PooledSource]
    ) async -> [SourceIndexClient.PooledSource] {
        let key = Key(
            contentID: contentID,
            isSignedIn: isSignedIn,
            sourceGeneration: lifecycle.sourceGeneration,
            sessionGeneration: lifecycle.sessionGeneration
        )
        return await withCheckedContinuation { continuation in
            if var entry = entries[key] {
                entry.waiters.append(continuation)
                entries[key] = entry
                return
            }

            let id = nextID
            nextID &+= 1
            entries[key] = Entry(id: id, waiters: [continuation], task: nil)
            let task = Task {
                let result: [SourceIndexClient.PooledSource]
                do {
                    result = try await operation()
                } catch {
                    result = []
                }
                finish(key: key, id: id, result: result)
            }
            entries[key]?.task = task
        }
    }

    private func finish(key: Key, id: UInt64, result: [SourceIndexClient.PooledSource]) {
        guard let entry = entries[key], entry.id == id else { return }
        entries.removeValue(forKey: key)
        for waiter in entry.waiters { waiter.resume(returning: result) }
    }

    /// Cancel only retired generations. A delayed gate-close task cannot cancel a fresh request that started
    /// after the gate reopened because its key carries the newer source generation.
    func cancel(upToSourceGeneration retiredGeneration: UInt64) {
        let keys = entries.keys.filter { $0.sourceGeneration <= retiredGeneration }
        let canceled = keys.compactMap { entries.removeValue(forKey: $0) }
        for entry in canceled {
            entry.task?.cancel()
            for waiter in entry.waiters { waiter.resume(returning: []) }
        }
    }

    /// Test/support escape hatch for tearing down the complete actor. Production lifecycle invalidation uses
    /// the generation-bounded variant above.
    func cancelAll() {
        let canceled = Array(entries.values)
        entries.removeAll(keepingCapacity: true)
        for entry in canceled {
            entry.task?.cancel()
            for waiter in entry.waiters { waiter.resume(returning: []) }
        }
    }

    func activeCount() -> Int { entries.count }
}

// MARK: - Shared auxiliary-source caller

/// One typed call shared by tvOS, iOS detail, and iOS batch-download owners. The private stored resolution
/// prevents a same-module extension from synthesizing a call with independently forged state.
enum AuxiliarySourcePipeline {
    struct Call: Sendable {
        private let storedResolution: SourceIndexIdentity.TargetResolution

        var resolution: SourceIndexIdentity.TargetResolution { storedResolution }

        fileprivate init(resolution: SourceIndexIdentity.TargetResolution) {
            storedResolution = resolution
        }
    }

    #if SOURCE_INDEX_IDENTITY_TESTING
    static func callForTesting(_ resolution: SourceIndexIdentity.TargetResolution) -> Call {
        Call(resolution: resolution)
    }
    #endif

    @MainActor
    static func refresh(
        target: SourceIndexIdentity.TargetResolution,
        torBox: TorBoxSearchSource,
        sourceIndex: SourceIndexServeSource,
        isSignedIn: Bool,
        jsProvider: JSProviderSource? = nil
    ) {
        let call = Call(resolution: target)
        torBox.refresh(call: call)
        sourceIndex.refresh(call: call, isSignedIn: isSignedIn)
        // Optional: the community JS provider source (default nil; ships dark behind its own gate). Refreshed
        // through the SAME typed Call so its imdb->tmdb resolution keys on the exact validated page target.
        jsProvider?.refresh(call: call)
    }

    @MainActor
    static func jsProviderMerged(
        into groups: [CoreStreamSourceGroup],
        target: SourceIndexIdentity.TargetResolution,
        jsProvider: JSProviderSource
    ) -> [CoreStreamSourceGroup] {
        jsProvider.merged(into: groups, call: Call(resolution: target))
    }

    @MainActor
    static func torBoxMerged(
        into groups: [CoreStreamSourceGroup],
        target: SourceIndexIdentity.TargetResolution,
        torBox: TorBoxSearchSource
    ) -> [CoreStreamSourceGroup] {
        torBox.merged(into: groups, call: Call(resolution: target))
    }

    @MainActor
    static func sourceIndexMerged(
        into groups: [CoreStreamSourceGroup],
        target: SourceIndexIdentity.TargetResolution,
        sourceIndex: SourceIndexServeSource
    ) -> [CoreStreamSourceGroup] {
        sourceIndex.merged(into: groups, call: Call(resolution: target))
    }

    @MainActor
    static func merged(
        into groups: [CoreStreamSourceGroup],
        target: SourceIndexIdentity.TargetResolution,
        torBox: TorBoxSearchSource,
        sourceIndex: SourceIndexServeSource
    ) -> [CoreStreamSourceGroup] {
        let call = Call(resolution: target)
        let withTorBox = torBox.merged(into: groups, call: call)
        return sourceIndex.merged(into: withTorBox, call: call)
    }

    static func hoard(
        target: SourceIndexIdentity.TargetResolution,
        groups: [CoreStreamSourceGroup],
        providerByHash: [String: String] = [:]
    ) async {
        await SourceIndexClient.hoard(
            call: Call(resolution: target),
            groups: groups,
            providerByHash: providerByHash
        )
    }
}

// MARK: - Per-view SERVE contributor

/// A per-detail-view `@StateObject` that reads the community source index for the current title and publishes
/// the corroborated, actionable sources as one extra group to MERGE into the list -- the SERVE half. Mirrors
/// `TorBoxSearchSource`'s shape exactly. Gated inside `SourceIndexClient` (toggle OFF / signed-out / no consent
/// / fleet-off all yield an empty group), so the source list is unchanged unless the user opted in.
@MainActor
final class SourceIndexServeSource: ObservableObject, SourceIndexLifecycleParticipant {
    /// The corroborated community streams, ready to merge. Empty until a fetch completes (and always when the
    /// SERVE toggle is off / signed out / consent withdrawn).
    @Published private(set) var streams: [CoreStream] = [] { didSet { epoch &+= 1 } }
    /// Monotonic epoch bumped whenever `streams` is REPLACED. `SourceListModel` folds this into its
    /// O(1) rebuild signature (a single Int compare instead of hashing the array).
    private(set) var epoch = 0

    /// The sealed target for the rows currently owned by this source. The source-list assembler authorizes its
    /// merge against this value, so a detached E2 snapshot cannot be reused for E3.
    private var lastTarget: SourceIndexIdentity.PublicationTarget?
    /// The lifecycle that established this local owner, including already-published rows. A delayed
    /// retirement announcement may clear only owners at or below its cutoff, not a reopened scope.
    private var ownedLifecycle: SourceIndexLifecycleSnapshot?
    var publishedTarget: SourceIndexIdentity.PublicationTarget? { lastTarget }
    private var task: Task<Void, Never>?
    /// Empty successful/failing fetches do not bump the rows epoch, so settlement has its own observable
    /// generation. This lets SourceListModel atomically rank the complete contributor set.
    @Published private(set) var settlementEpoch = 0
    private var settlementContentID: String?
    private var settlementTerminal = false

    typealias FetchPooled = @Sendable (String, Bool) async throws -> [SourceIndexClient.PooledSource]
    typealias ServeGate = @Sendable () -> Bool
    typealias AccountGate = @MainActor @Sendable () -> Bool
    typealias CapabilitiesProvider = @MainActor @Sendable () -> SourceIndexClient.ServeCapabilities
    private let fetchPooled: FetchPooled
    private let serveGate: ServeGate
    private let accountGate: AccountGate
    private let capabilities: CapabilitiesProvider
    private let coalescer: SourceIndexFetchCoalescer
    private var refreshGeneration: UInt64 = 0

    init(
        fetchPooled: @escaping FetchPooled = { contentID, isSignedIn in
            await SourceIndexClient.fetchPooled(contentID: contentID, isSignedIn: isSignedIn)
        },
        serveGate: @escaping ServeGate = {
            SourceIndexClient.serveEnabled && SourceIndexClient.isEnabled
        },
        accountGate: @escaping AccountGate = {
            VortXSyncManager.shared.isSignedIn
        },
        capabilities: @escaping CapabilitiesProvider = {
            // Only pooled torrent identities have a public-transport-safe handoff today. HTTP/NZB references
            // remain withheld even for a configured consumer; see SourceIndexContract.canReconstructPooledKind.
            // The requester's configured debrid providers are snapshotted here so an off-main reconstruction can
            // show a provider hint for a source THIS user can reach without touching main-actor state later.
            SourceIndexClient.ServeCapabilities(
                canPlayDirectHTTP: false,
                hasUsenet: false,
                debridProviders: SourceIndexClient.configuredDebridProviders()
            )
        },
        coalescer: SourceIndexFetchCoalescer = .shared
    ) {
        self.fetchPooled = fetchPooled
        self.serveGate = serveGate
        self.accountGate = accountGate
        self.capabilities = capabilities
        self.coalescer = coalescer
        SourceIndexLifecycleScope.shared.register(self)
    }

    func settlementState(for contentID: String?) -> SourceContributorSettlement {
        guard let contentID,
              SourceIndexContract.canonicalContentID(contentID) == contentID,
              serveGate(), accountGate() else { return .inactive }
        // Cleared (or never started): no request is in flight, so nothing can arrive to justify holding the
        // source list open until its deadline.
        guard let settled = settlementContentID else { return .inactive }
        guard settled == contentID else { return .pending }
        return settlementTerminal ? .terminal : .pending
    }

    func settlementState(for resolution: SourceIndexIdentity.TargetResolution) -> SourceContributorSettlement {
        guard let target = SourceIndexIdentity.validatedTarget(resolution) else { return .inactive }
        return settlementState(for: target.contentID)
    }

    private func publishSettlement(contentID: String?, terminal: Bool) {
        guard settlementContentID != contentID || settlementTerminal != terminal else { return }
        settlementContentID = contentID
        settlementTerminal = terminal
        settlementEpoch &+= 1
    }

    /// Fetch pooled sources for one resolver-built target when SERVE is enabled + the user is signed in. The
    /// wire content id is derived from the validated target at this owner boundary.
    func refresh(call: AuxiliarySourcePipeline.Call, isSignedIn _: Bool) {
        guard serveGate(), accountGate() else {
            invalidateLocal(clearIdentity: true)
            return
        }
        guard let target = SourceIndexIdentity.validatedTarget(call.resolution) else {
            invalidateLocal(clearIdentity: true)
            return
        }
        let lifecycle = SourceIndexLifecycleClock.snapshot()
        let identityChanged = target != lastTarget || ownedLifecycle != lifecycle
        if identityChanged {
            invalidateLocal(clearIdentity: false)
            lastTarget = target
            ownedLifecycle = lifecycle
            publishSettlement(contentID: target.contentID, terminal: false)
        }

        guard identityChanged else { return }
        let contentID = target.contentID

        let generation = refreshGeneration
        let fetchPooled = self.fetchPooled
        let serveGate = self.serveGate
        let accountGate = self.accountGate
        let coalescer = self.coalescer
        // Snapshot the requester's capabilities on the main actor now, so the off-main reconstruction filters
        // http/usenet rows by what THIS user can consume without reaching the main-actor DebridKeys later.
        let serveCapabilities = capabilities()
        task = Task { [weak self] in
            guard accountGate(), SourceIndexLifecycleClock.snapshot() == lifecycle else { return }
            let pooled = await coalescer.fetch(contentID: contentID, isSignedIn: true, lifecycle: lifecycle) {
                try await fetchPooled(contentID, true)
            }
            let built = SourceIndexClient.streams(from: pooled, capabilities: serveCapabilities)
            guard !Task.isCancelled, let self,
                  self.refreshGeneration == generation,
                  self.lastTarget == target,
                  SourceIndexLifecycleClock.snapshot() == lifecycle,
                  serveGate(),
                  accountGate() else {
                SourceIndexClient.diag(.refreshPublishSkipped, reason: .staleOrCancelled,
                                       counts: [(.built, built.count)])
                return
            }
            SourceIndexClient.diag(.refreshPublish, counts: [(.streams, built.count)])
            self.streams = built
            self.task = nil
            self.publishSettlement(contentID: contentID, terminal: true)
        }
    }

    #if SOURCE_INDEX_IDENTITY_TESTING
    func refresh(target resolution: SourceIndexIdentity.TargetResolution, isSignedIn: Bool) {
        refresh(call: AuxiliarySourcePipeline.callForTesting(resolution), isSignedIn: isSignedIn)
    }
    #endif

    /// Empty the published community streams and invalidate this owner's waiter. Ordinary title changes do not
    /// cancel shared coalescing; a replacement view may still join an active request for the same title.
    func clearResults() {
        invalidateLocal(clearIdentity: true)
    }

    func sourceIndexLifecycleDidClose(retiredSourceGeneration: UInt64) {
        guard let ownedLifecycle,
              ownedLifecycle.sourceGeneration <= retiredSourceGeneration else { return }
        invalidateLocal(clearIdentity: true)
    }

    /// SourceListModel's detached publish fence. Empty snapshots may rebuild ordinary sources while the gate is
    /// closed; a snapshot that contained Singularity rows must still match this source, lifecycle, and live gate.
    func permitsDetachedPublish(
        sourceEpoch: Int,
        lifecycle: SourceIndexLifecycleSnapshot,
        includedSingularity: Bool
    ) -> Bool {
        guard epoch == sourceEpoch, SourceIndexLifecycleClock.snapshot() == lifecycle else { return false }
        return !includedSingularity || (ownedLifecycle == lifecycle && serveGate() && accountGate())
    }

    private func invalidateLocal(clearIdentity: Bool) {
        refreshGeneration &+= 1
        task?.cancel()
        task = nil
        if clearIdentity {
            lastTarget = nil
            ownedLifecycle = nil
            publishSettlement(contentID: nil, terminal: true)
        }
        if !streams.isEmpty { streams = [] }
    }

    /// Merge the community sources into `groups` as its OWN named source group, exactly like any other add-on.
    /// Singularity's corroborated sources appear under the "Singularity" label whenever the pool has any for this
    /// title. A pooled TORRENT whose infohash is ALREADY surfaced by one of the user's own add-ons is dropped
    /// here: it corroborates a row the list already shows (with that add-on's fuller metadata) rather than
    /// rendering a second identical row, so only hashes the add-ons did NOT surface become new Singularity rows.
    /// Internal duplicates within Singularity's own list are dropped too. Empty pool (SERVE off / not signed in /
    /// fleet-off / nothing corroborated) is a pure pass-through, so the list is unchanged.
    func merged(
        into groups: [CoreStreamSourceGroup],
        call: AuxiliarySourcePipeline.Call
    ) -> [CoreStreamSourceGroup] {
        let authorization = SourceIndexIdentity.mergeAuthorization(
            published: lastTarget,
            page: call.resolution
        )
        return Self.merge(authorizedBy: authorization, streams, into: groups)
    }

    #if SOURCE_INDEX_IDENTITY_TESTING
    func merged(
        into groups: [CoreStreamSourceGroup],
        for resolution: SourceIndexIdentity.TargetResolution
    ) -> [CoreStreamSourceGroup] {
        merged(into: groups, call: AuxiliarySourcePipeline.callForTesting(resolution))
    }
    #endif

    /// The pure merge. `nonisolated static` so `SourceListModel`'s off-main assembly can run it over a
    /// snapshotted `streams` array without hopping to the main actor; the instance `merged(into:)`
    /// wraps it for the existing main-actor call sites.
    ///
    /// DELIBERATELY SILENT: the old per-call `[sing] merged` probe fired on every SwiftUI body eval
    /// (thousands of lines, ~150 ms apart, on a loading title) and was the log-flood symptom of the
    /// main-thread source-list storm. The `[sing] merged` health log now lives in
    /// `SourceListModel.rebuild`, once per coalesced rebuild, where its frequency is the metric.
    nonisolated static func merge(
        authorizedBy authorization: SourceIndexIdentity.MergeAuthorization?,
        _ extra: [CoreStream],
        into groups: [CoreStreamSourceGroup]
    ) -> [CoreStreamSourceGroup] {
        guard authorization != nil else { return groups }
        guard !extra.isEmpty else { return groups }
        // Torrent infohashes the user's OWN add-ons already surfaced (any case). A pooled torrent that matches
        // one is corroboration of a row the list already shows, not a new source, so it is dropped below. The
        // Singularity group itself is skipped so a re-merge of an already-merged list never eats its own rows.
        var addonHashes: Set<String> = []
        for group in groups where group.id != SourceIndexClient.groupID {
            for s in group.streams {
                if let hash = SourceIndexContract.normalizeInfoHash(s.infoHash) { addonHashes.insert(hash) }
            }
        }
        var seen: Set<String> = []
        var own: [CoreStream] = []
        for s in extra {
            // Keep the pool boundary closed even for a stale or separately assembled extra snapshot. These
            // are community rows only; user/add-on direct URLs and intentional LAN shares in `groups` pass
            // through unchanged. Pool rows carry a whole hash and display text only. A selector, provider
            // grant or transport from another file must never win the first-match deduplication below.
            guard s.url == nil, s.ytId == nil, s.externalUrl == nil, s.fileIdx == nil, s.sources == nil,
                  s.nzbUrl == nil, s.nzbUrls == nil, s.servers == nil, s.fileMustInclude == nil,
                  s.behaviorHints == nil, s.vortxProvider == nil, s.communityPlaybackGrant == nil,
                  s.mediaServerPlaybackURL == nil, s.mediaServerSelectionID == nil, s.mediaServerLinkedFile == nil,
                  s.mediaServerEditionDigest == nil, s.mediaServerGrantRevision == nil, s.mediaServerResumeID == nil,
                  s.waitingObservedAt == nil, s.waitingSeeders == nil, s.waitingAgeSeconds == nil,
                  s.installedServiceID == nil,
                  let hash = SourceIndexContract.canonicalStoredInfoHash(s.infoHash) else { continue }
            if addonHashes.contains(hash) { continue }
            let key = "t:" + hash
            if seen.insert(key).inserted { own.append(s) }
        }
        guard !own.isEmpty else { return groups }
        return groups + [CoreStreamSourceGroup(id: SourceIndexClient.groupID, addon: SourceIndexClient.groupAddon, streams: own)]
    }
}
