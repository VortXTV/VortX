import Foundation
import os
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

#if canImport(AppKit)
typealias ScrubImage = NSImage
#elseif canImport(UIKit)
typealias ScrubImage = UIImage
#endif

/// Pure, platform-independent size-floor rule for a captured trickplay frame (task 3). A real detailed frame
/// JPEG-compresses to tens of KB, while a black or unrendered frame compresses to ~2-4 KB, so the encoded byte
/// count alone separates them with no pixel decode. Extracted from `decodeCapturedFrame` so the keep decision is
/// unit testable without decoding an image, and so both platform branches read the exact same floor constant.
enum TrickplayFrameByteFloor {
    /// A frame at or above this encoded size is treated as definitely real (not black) on every platform.
    static let nonBlackByteFloor = 8000

    /// Non-sampler platforms (tvOS/iOS): the size test IS the whole keep decision. A ~2-4 KB black or unrendered
    /// tile is dropped; a real tens-of-KB frame is kept.
    static func keepBySize(byteCount: Int) -> Bool {
        byteCount >= nonBlackByteFloor
    }

    /// macOS: a large frame is kept even when the crude pixel sampler misfires and reports black; otherwise the
    /// sampler verdict decides. The only case that drops is a small frame the sampler also calls black.
    static func keep(byteCount: Int, samplerBlack: Bool) -> Bool {
        byteCount >= nonBlackByteFloor || !samplerBlack
    }
}

// The pure `TrickplayFrameByteFloor` above has no dependencies; the store below pulls in the engine bridge,
// RemoteConfig, VXProbe, and Combine. TRICKPLAY_BYTEFLOOR_TESTING (defined only by the standalone byte-floor test
// harness, never by any real build) drops the store so the pure floor rule compiles and is unit-tested in
// isolation. This mirrors CommunityTrickplay.swift's TRICKPLAY_E2E_POLICY_TESTING seam; production never sets it.
#if !TRICKPLAY_BYTEFLOOR_TESTING
import CryptoKit
import Combine

enum PreviewState: Equatable { case hidden, loading, ready, unavailable }

/// In-memory equality witness only. Native object addresses and load tokens are never serialized.
struct TrickplayCaptureSource: Equatable, Sendable {
    let loadToken: PlayerLoadToken
    let engine: ObjectIdentifier
    let mountGeneration: UInt64

    @MainActor init?(player: (any PlayerEngine)?, loadToken: PlayerLoadToken?) {
        guard let player, let loadToken, player.activeLoadToken == loadToken else { return nil }
        self.loadToken = loadToken
        engine = ObjectIdentifier(player)
        mountGeneration = (player as? AVPlayerEngineController)?.currentItemGeneration ?? 0
    }
}

extension CoreStream {
    /// Match the actual selection, never a refreshed source-list row that happens to share a URL.
    /// A native provider's chosen file can differ from its source index and is excluded by both hosts.
    @MainActor func hostedPreviewEdition(playing mountedURL: URL, isEpisode: Bool) -> HostedScrubPreview.Edition? {
        guard vortxProvider == nil, mediaServerPlaybackURL == nil, mediaServerSelectionID == nil,
              mediaServerLinkedFile != true, ytId == nil, externalUrl == nil,
              nzbUrl == nil, nzbUrls == nil, servers == nil,
              let scheme = mountedURL.scheme?.lowercased(), scheme == "https" || scheme == "http",
              mountedURL.host?.isEmpty == false, mountedURL.user == nil, mountedURL.password == nil,
              !["m3u", "m3u8", "mpd"].contains(mountedURL.pathExtension.lowercased()),
              let edition = HostedScrubPreview.Edition(
                torrent: isTorrent, videoHash: behaviorHints?.videoHash, videoSize: behaviorHints?.videoSize,
                infoHash: infoHash, fileIdx: fileIdx),
              playableURL(isEpisode: isEpisode)?.absoluteString == mountedURL.absoluteString else { return nil }
        return edition
    }
}

/// A self-hosted preview is authorised for one accepted viewer, title and physical load.
struct HostedScrubClaim: Equatable, Sendable {
    let grantID: UUID
    let preview: HostedScrubPreview
    let localKey: String
    let source: TrickplayCaptureSource
    let playbackSessionID: String
    let sourceGeneration: Int
    let episodeGeneration: Int

    @MainActor init?(target: PlaybackMutationTarget, metadata: PlaybackMeta, source: TrickplayCaptureSource,
                     duration: Double, edition: HostedScrubPreview.Edition, playbackSessionID: String,
                     sourceGeneration: Int, episodeGeneration: Int) {
        guard let grant = HostedPreviewConsent.shared.grant, grant.viewer.target == target,
              grant.viewer == HostedPreviewConsent.Viewer.current(),
              let preview = HostedScrubPreview(origin: grant.origin, type: metadata.type, id: metadata.libraryId,
                                               video: metadata.videoId, season: metadata.season,
                                               episode: metadata.episode, duration: duration,
                                               edition: edition) else { return nil }
        grantID = grant.id
        self.preview = preview
        localKey = "v:\(metadata.libraryId):\(metadata.videoId)"
        self.source = source
        self.playbackSessionID = playbackSessionID
        self.sourceGeneration = sourceGeneration
        self.episodeGeneration = episodeGeneration
    }
}

/// Provides scrub-preview thumbnails from locally captured frames.
/// When no server storyboard is available the player captures a frame every ~10 s of playback
/// and stores it via `recordCapturedFrameData`. During scrubbing `show(time:)` serves the
/// nearest stored frame so the user gets a preview even without a network trickplay service.
@MainActor
final class ScrubThumbnailsStore: ObservableObject {
    @Published private(set) var image: ScrubImage?
    @Published private(set) var previewState: PreviewState = .hidden

    private var localCacheKey: String?
    private var hostedClaim: HostedScrubClaim?
    private var hostedTask: Task<Void, Never>?
    private var hostedSheet: HostedScrubPreview.Sheet?
    private var hostedObserver: AnyCancellable?
    private var hostedFrameToken: Int?
    private static let localFrameCache = LocalTrickplayFrameCache()

    private var captureDurations = TrickplayCaptureDurationEvidence<TrickplayCaptureSource>()
    private struct DurableCaptureSet {
        let source: TrickplayCaptureSource
        let context: TrickplayCaptureContext
        let lease: TrickplayLocalReadLease
    }
    private var durableCaptureSet: DurableCaptureSet?
    private var durableSelectionTask: Task<Void, Never>?
    private var durableSelectionID: UUID?
    private var durableSelectionLease: TrickplayLocalReadLease?
    private var durableSelectionNeedsFinal = false
    private var durableProgressiveSelectionAttempted = false
    private var durableFinalSelectionAttempted = false

    // MARK: Community trickplay (shared across users; 100% fail-soft -> local capture)

    /// The downloaded community sheet, when this title had one. While present, `show(time:)` serves a crop
    /// from it instead of the local cache, so a title brand-new to this device shows previews immediately.
    private var communitySheet: CommunityTrickplay.Sheet?
    /// True when the L1 community fetch returned a set (used to serve it while scrubbing).
    private var communityAlreadyExists = false
    /// Frame count of the community set the L1 fetch returned (0 = none). We only UPLOAD when our own capture
    /// is strictly fuller than this, so a thin community set gets improved (keep-fuller) while a full one is
    /// not needlessly re-POSTed. The worker also keep-fuller-merges as a race safety net.
    private var communityExistingFrameCount = 0
    /// The fixed, redacted reason for the latest settled community miss. It is diagnostic state only: local
    /// capture and nearest-frame fallback selection must remain exactly independent of its category.
    @Published private(set) var communityUnavailableReason: CommunityTrickplay.FetchUnavailableReason?
    private enum CommunityRemotePhase { case idle, loading, settled }
    private var communityRemotePhase = CommunityRemotePhase.idle
    private var communityFetchTask: Task<Void, Never>?; private var communityFetchEpoch: UInt64 = 0
    private var communityFetchPolicy = TrickplayCommunityFetchPolicy()
    private var communityFetchKey: String?; private var activeScrubTime: Double?; private var pendingLocalReadToken: Int?
    private var pendingLocalReadLease: TrickplayLocalReadLease?
    /// The shareable identity for the current title, set by `configureCommunity`. nil for ad-hoc plays.
    private var communityKey: String?
    private var communityImdb: String?
    private var communitySeason: Int?
    private var communityEpisode: Int?
    private var communityDurationBucket = 0
    private var communitySrcHeight = 0
    /// True only once we have keyed on the REAL playback duration (mpv's `duration` event), not the
    /// provisional `meta.runtime` estimate. The key is allowed to form provisionally so capture starts at
    /// the first positive `timePos` (a debrid MKV may never deliver a `duration` event), but an UPLOAD is
    /// gated on this so a wrong provisional bucket can never write a poisoned community set.
    private var hasRealDuration = false
    /// Raw JPEG frames captured THIS session, time-ordered build input for the upload sprite-sheet.
    private var sessionFrames: [CommunityTrickplay.CapturedFrame] = []
    /// One exact-key upload owner. A session builds at most one progressive sheet after reaching the server's
    /// coverage floor. Teardown can retry a transient failure or replace a materially thinner stored set once.
    /// A deliberate decline and a stored teardown reply are terminal.
    private var uploadPolicy = TrickplayUploadPolicy()
    private var uploadTask: Task<Void, Never>?
    /// Teardown can arrive while the progressive task is still posting. Preserve
    /// the exact old-key frames and metadata rather than reading mutable current
    /// title state after that task completes.
    private struct UploadSnapshot {
        let claim: TrickplayUploadPolicy.Claim
        let imdb: String
        let season: Int?
        let episode: Int?
        let durationBucket: Int
        let srcHeight: Int
        let interval: Double
        let frames: [CommunityTrickplay.CapturedFrame]
        let durable: LocalTrickplayDurableExport?
    }
    private var deferredUploadSnapshots: [UInt64: UploadSnapshot] = [:]
    /// Low-rate playback telemetry reads this to correlate frame drops with a community-sheet build/upload.
    /// It exposes only activity, never task ownership or mutable policy state.
    var isCommunityUploadInFlight: Bool { uploadTask != nil }
    /// Capture cadence the local pipeline records at (~every 10s); also the sheet/vtt tile interval. Sourced
    /// from the RemoteConfig `trickplay.captureIntervalSecs` dial (clamped 2..60), so the owner can tune
    /// coverage density with no app update. Baked default 10 == the shipping value; a null/out-of-range remote
    /// value keeps 10. Read once at use; the value is stable for a playback session.
    private static var captureInterval: Double { Double(RemoteConfig.snapshot.captureIntervalSecs) }
    /// Ordinary spacing represented by the currently retained timeline. Whole-session retention may make this
    /// coarser than the capture dial; coverage admission and uploaded metadata must describe that coarser cadence.
    private var sessionNominalInterval: Double {
        TrickplayTimeline.nominalCadence(
            captureTimes: sessionFrames.map(\.time),
            fallbackInterval: Self.captureInterval
        )
    }

    /// A provisional metadata duration is enough to look up a community sheet
    /// and retain local capture frames, but never enough to publish one. The
    /// server key includes a duration bucket, so admitting a POST before the
    /// engine reports the real duration can permanently poison a neighbouring
    /// title's bucket.
    private var permitsCommunityUpload: Bool {
        // The shared pool is give-to-get. Keep the master consent explicit at
        // admission as well as at CommunityTrickplay's final POST boundary.
        guard MoatConsent.contributeAndConsume else { return false }
        return TrickplayCommunityUploadEligibilityPolicy.permitsUpload(
            communityEnabled: CommunityTrickplay.isEnabled,
            hasRealDuration: hasRealDuration
        )
    }

    deinit {
        pendingLocalReadLease?.cancel()
        communityFetchTask?.cancel()
        hostedTask?.cancel()
        durableCaptureSet?.lease.cancel()
        durableSelectionLease?.cancel()
        durableSelectionTask?.cancel()
    }

    private func cancelPendingLocalRead() {
        pendingLocalReadLease?.cancel()
        pendingLocalReadLease = nil
    }

    private func cancelCommunityFetch() {
        communityFetchEpoch &+= 1; communityFetchTask?.cancel(); communityFetchTask = nil; communityFetchKey = nil
        communityFetchPolicy.reset()
    }

    func configure(localCacheKey: String?) {
        guard TrickplayCaptureSessionPolicy.transition(
            from: self.localCacheKey,
            to: localCacheKey
        ) == .reset else { return }
        retireHostedPreview()
        cancelPendingLocalRead()
        retireCommunityUploadIfNeeded()
        cancelDurableCaptureSet()
        _ = communityIdentityGeneration.advance()
        cancelCommunityFetch()
        showToken &+= 1
        self.localCacheKey = localCacheKey
        image = nil
        previewState = .hidden; activeScrubTime = nil; pendingLocalReadToken = nil
        // A new stable media or episode timeline: drop the prior community sheet and session frames.
        communitySheet = nil
        communityAlreadyExists = false
        communityExistingFrameCount = 0
        communityUnavailableReason = nil
        communityRemotePhase = .idle
        communityKey = nil
        communityResolveTriedFor = nil
        hasRealDuration = false
        sessionFrames = []
    }

    /// Plumb the shareable identity + kick off the L1 community fetch. Call EARLY with a provisional duration
    /// derived from `meta.runtime` (so capture can begin at the first positive `timePos`, since a debrid MKV
    /// may never deliver mpv's `duration` event), then AGAIN with `isRealDuration: true` once the real mpv
    /// duration arrives. The provisional call keys + fetches but never uploads; the real call re-keys if the
    /// duration bucket changed and flips `hasRealDuration` so uploads can begin. Fully fail-soft.
    func configureCommunity(imdbId rawImdbId: String?, season: Int?, episode: Int?, duration: Double,
                            isRealDuration: Bool = true, enabled: Bool = CommunityTrickplay.isEnabled) {
        // TMDB-keyed play (our hub/TMDB catalogs key with `tmdb:…`, not `tt…`): resolve to the IMDb identity
        // so these plays contribute + fetch like any Cinemeta play. THE root cause of an account that never
        // fed the pool from any device: every hub-launched play carried a tmdb id and was dropped below. A
        // cached mapping proceeds inline; a miss kicks ONE async resolve and re-enters with the tt id (the
        // chrome re-calls this every tick anyway, so the cache also catches the next call).
        var imdbId = rawImdbId
        if enabled, CommunityTrickplay.isEnabled,
           let raw = rawImdbId, raw.lowercased().hasPrefix("tmdb") {
            if let tt = CommunityTrickplay.cachedIMDbID(for: raw) {
                imdbId = tt
            } else {
                resolveCommunityIdentity(rawId: raw, season: season, episode: episode,
                                         duration: duration, isRealDuration: isRealDuration)
                return
            }
        }
        guard enabled, CommunityTrickplay.isEnabled, let imdbId, duration > 0,
              let key = CommunityTrickplay.contentKey(imdbId: imdbId, season: season, episode: episode, duration: duration)
        else {
            // Diagnose an empty server table: log WHY we never key (the remaining culprits are a non-tt,
            // non-tmdb libraryId, e.g. kitsu:/paste-a-link, or a zero duration).
            if enabled, communityKey == nil {
                VXProbe.log("tp", "community NOT keyed (need a tt-imdb id + duration>0): imdb=\(VXProbeRedaction.identityToken(imdbId)) dur=\(duration)")
            }
            return
        }
        let durationBecameReal = TrickplayUploadPolicy.shouldReconsiderSameKeyDuration(
            hadRealDuration: hasRealDuration, incomingIsReal: isRealDuration)
        // Mark the real-duration arrival regardless of whether the key changes, so uploads unblock.
        if isRealDuration { hasRealDuration = true }
        // No-op if already keyed on this exact content key (idempotent across repeated calls). The real
        // duration re-keys ONLY when its bucket differs from the provisional one.
        if communityKey == key {
            // A real duration can land in the same bucket as the provisional
            // estimate. Retained local frames become uploadable at that moment,
            // so do not wait for another capture tick to reconsider them.
            // Repeated 2–4 Hz clock configuration is not new evidence. Checking on every tick caused
            // thousands of identical skip logs and work even when no additional frame was captured.
            if durationBecameReal { maybeUploadProgressively() }
            startCommunityFetchIfNeeded(key: key)
            return
        }
        if communityKey != nil, !isRealDuration { return }   // keep the provisional key until the real one lands
        let rekeying = communityKey != nil
        if rekeying { cancelCommunityFetch() }
        VXProbe.log("tp", "community \(rekeying ? "re-keyed" : "keyed"): \(VXProbeRedaction.identityToken(key)) (imdb=\(VXProbeRedaction.identityToken(imdbId)) real=\(isRealDuration ? "yes" : "no"))")
        communityKey = key
        communityImdb = imdbId
        communitySeason = season
        communityEpisode = episode
        communityDurationBucket = CommunityTrickplay.durationBucket(duration)
        // A community duration-bucket re-key is separate from the stable local media identity above. It
        // invalidates only the fetched sheet; captured session frames remain valid because they are time-indexed.
        if rekeying {
            communitySheet = nil
            communityAlreadyExists = false
            communityExistingFrameCount = 0
            communityUnavailableReason = nil
        }
        uploadPolicy.reset(for: key)
        startCommunityFetchIfNeeded(key: key)
        if rekeying, hostedFrameToken != showToken, let activeTime = activeScrubTime { show(time: activeTime) }
        // A bucket-changing real-duration re-key preserves session frames. They
        // are now attributable to this exact bucket and may be admitted once.
        if hasRealDuration { maybeUploadProgressively() }
    }

    private func startCommunityFetchIfNeeded(key: String) {
        guard CommunityTrickplay.isEnabled, communityKey == key,
              communityFetchPolicy.begin(now: ProcessInfo.processInfo.systemUptime) else { return }
        communityFetchEpoch &+= 1
        let fetchEpoch = communityFetchEpoch
        communityRemotePhase = .loading
        if image == nil { previewState = activeScrubTime == nil ? .hidden : .loading }
        communityFetchKey = key
        communityFetchTask = Task { [weak self] in
            let result = await CommunityTrickplay.fetch(key: key)
            await MainActor.run {
                self?.completeCommunityFetch(result, epoch: fetchEpoch, key: key)
            }
        }
    }

    private func completeCommunityFetch(_ result: CommunityTrickplay.FetchResult, epoch: UInt64, key: String) {
        guard TrickplayFetchClaim.accepts(
            requestEpoch: epoch, requestKey: key,
            currentEpoch: communityFetchEpoch, currentKey: communityFetchKey
        ), communityKey == key else { return }
        communityFetchTask = nil
        communityFetchKey = nil
        let succeeded: Bool
        if case .hit = result { succeeded = true } else { succeeded = false }
        communityFetchPolicy.finish(now: ProcessInfo.processInfo.systemUptime, succeeded: succeeded)
        let receipt: String
        let diagnosticDetail: String
        let hit: Bool
        switch result {
        case .hit(let sheet):
            receipt = "hit"
            diagnosticDetail = "none"
            hit = true
            communitySheet = sheet
            communityAlreadyExists = true
            communityExistingFrameCount = sheet.frameCount
            communityUnavailableReason = nil
        case .unavailable(let reason):
            receipt = "unavailable"
            diagnosticDetail = reason.diagnosticCode
            hit = false
            communitySheet = nil
            communityAlreadyExists = false
            communityExistingFrameCount = 0
            communityUnavailableReason = reason
        case .cancelled:
            receipt = "cancelled"
            diagnosticDetail = "none"
            hit = false
            communityUnavailableReason = nil
        }
        VXProbe.log("tp", "community-fetch outcome=\(receipt) detail=\(diagnosticDetail)")
        if case .cancelled = result {
            communityRemotePhase = .idle
            if hostedFrameToken != showToken { previewState = .hidden }
            return
        }
        communityRemotePhase = .settled
        guard hostedFrameToken != showToken else { return }
        if let activeTime = activeScrubTime { if pendingLocalReadToken == nil || hit { show(time: activeTime) } } else { previewState = .hidden }
    }

    /// The raw `tmdb:…` id currently being (or already) resolved, so a burst of per-tick `configureCommunity`
    /// calls (timePos handler + wall-clock timer) mints exactly ONE network resolve. Deliberately NOT cleared
    /// on failure: it then marks the id one-shot-failed so the per-tick callers stop re-firing the lookup
    /// (the session stays local-only, exactly the old behavior). Reset per title in `configure`.
    private var communityResolveTriedFor: String?
    /// Captured by async TMDB to IMDb resolution. A first-frame episode re-key advances this
    /// generation, so an outgoing episode's slow completion cannot configure the incoming episode.
    private var communityIdentityGeneration = TrickplayIdentityGeneration()

    /// One-shot tmdb->imdb resolve, then re-enter `configureCommunity` with the tt identity. Fail-soft.
    private func resolveCommunityIdentity(rawId: String, season: Int?, episode: Int?,
                                          duration: Double, isRealDuration: Bool) {
        guard communityResolveTriedFor != rawId else { return }
        communityResolveTriedFor = rawId
        let identityGeneration = communityIdentityGeneration.value
        Task { [weak self] in
            let tt = await CommunityTrickplay.resolveIMDbID(rawId: rawId, seriesHint: season != nil)
            await MainActor.run {
                guard let self,
                      self.communityIdentityGeneration.accepts(identityGeneration) else { return }
                guard let tt else {
                    VXProbe.log("tp", "tmdb->imdb resolve FAILED for \(VXProbeRedaction.identityToken(rawId)) (session stays local-only)")
                    return
                }
                self.configureCommunity(imdbId: tt, season: season, episode: episode,
                                        duration: duration, isRealDuration: isRealDuration)
            }
        }
    }

    /// Monotonic token so a slow disk read+decode that resolves after the user has scrubbed on (or after a
    /// community-sheet / in-memory hit already set a newer frame) is discarded instead of clobbering the
    /// current preview with a stale one.
    private var showToken = 0

    func retireHostedPreview() {
        hostedTask?.cancel()
        hostedTask = nil
        hostedObserver = nil
        hostedClaim = nil
        hostedSheet = nil
        if hostedFrameToken == showToken { clear() }
        hostedFrameToken = nil
    }

    /// Only an actual scrub can start a request. Keep a settled miss for this load so seeking never
    /// becomes a retry loop. Remote pixels stay in this store and never enter capture or upload.
    func showPreview(time: Double, current: @escaping @MainActor @Sendable () -> HostedScrubClaim?) {
        guard time.isFinite, time >= 0 else { clear(); return }
        guard let claim = current(), claim.localKey == localCacheKey,
              captureDurations.duration(for: claim.source) == claim.preview.duration else {
            retireHostedPreview()
            show(time: time)
            return
        }
        guard time < claim.preview.duration else { show(time: time); return }
        if hostedClaim != claim {
            retireHostedPreview()
            hostedClaim = claim
            hostedObserver = HostedPreviewConsent.shared.$grant.dropFirst().sink { [weak self] _ in
                self?.retireHostedPreview()
            }
            hostedTask = Task { @MainActor [weak self] in
                let admitted: @MainActor @Sendable () -> Bool = { [weak self] in
                    guard let self else { return false }
                    return self.hostedClaim == claim && self.localCacheKey == claim.localKey
                        && self.captureDurations.duration(for: claim.source) == claim.preview.duration
                        && current() == claim
                }
                guard let sheet = await claim.preview.fetch(current: admitted), admitted(),
                      !Task.isCancelled, let self else { return }
                self.hostedSheet = sheet
                if let time = self.activeScrubTime, time < claim.preview.duration {
                    _ = self.showHostedCrop(at: time)
                }
            }
        }
        if !showHostedCrop(at: time) { show(time: time) }
    }

    private func showHostedCrop(at time: Double) -> Bool {
        guard let crop = hostedSheet?.crop(at: time) else { return false }
        cancelPendingLocalRead()
        pendingLocalReadToken = nil
        showToken &+= 1
        hostedFrameToken = showToken
        activeScrubTime = time
        #if canImport(AppKit)
        image = NSImage(cgImage: crop, size: NSSize(width: crop.width, height: crop.height))
        #else
        image = UIImage(cgImage: crop)
        #endif
        previewState = .ready
        return true
    }

    /// Shows the stored frame nearest to `time`. Call while the user is scrubbing. Community sheet first
    /// (shared), then the per-device local cache.
    ///
    /// The synchronous fast paths (community crop + in-memory NSCache hit) assign `image` inline so a warm
    /// scrub stays instant. A cache MISS used to do a blocking `ioQueue.sync` disk read + JPEG decode ON THE
    /// MAIN THREAD during scrubbing; that read+decode is now hopped off the main actor and the resolved frame
    /// is assigned back on the MainActor, gated by `showToken` so a stale late result can't overwrite a newer one.
    func show(time: Double) {
        guard time.isFinite, time >= 0 else { clear(); return }
        // Retire queued I/O even when the newest preview resolves from community or memory.
        cancelPendingLocalRead()
        activeScrubTime = time; showToken &+= 1; pendingLocalReadToken = nil; image = nil
        if CommunityTrickplay.isEnabled,
           let sheet = communitySheet, let crop = sheet.crop(at: time) {
            image = crop; previewState = .ready; return
        }
        guard let key = localCacheKey else {
            if let fallback = nearestCommunityFallback() { image = fallback; previewState = .ready; return }
            previewState = previewStateForRemoteState(); return
        }
        // Only an exact resident bucket can rule out a better frame from an earlier watch on disk.
        if let cached = Self.localFrameCache.exactMemoryImage(for: key, time: time) {
            image = cached; previewState = .ready; return
        }
        // Show a warm approximate frame immediately, but continue the off-main lookup. A pair of new
        // captures must not conceal the prior session's fuller disk cache across the whole seek bar.
        if let placeholder = Self.localFrameCache.memoryImage(for: key, time: time)
            ?? Self.localFrameCache.nearestResidentImage(
            for: key, time: time, maxRadius: Self.localFrameCache.syncNearestRadius
        ) {
            image = placeholder; previewState = .ready
        } else {
            previewState = .loading
        }
        // Cache miss: read + decode off the main thread, then assign on the MainActor if still current.
        let token = showToken
        let lease = TrickplayLocalReadLease()
        pendingLocalReadLease = lease
        pendingLocalReadToken = token
        Self.localFrameCache.imageAsync(for: key, time: time, lease: lease) { [weak self] resolved in
            guard let self,
                  self.pendingLocalReadLease === lease,
                  TrickplayPreviewReadGate.accepts(
                      requestToken: token,
                      requestMediaKey: key,
                      currentToken: self.showToken,
                      currentMediaKey: self.localCacheKey
                  ), self.pendingLocalReadToken == token else { return }
            self.pendingLocalReadToken = nil
            self.pendingLocalReadLease = nil
            if resolved == nil, let fallback = self.nearestCommunityFallback() {
                self.image = fallback; self.previewState = .ready
            } else if let resolved {
                self.image = resolved; self.previewState = .ready
            } else if self.image == nil {
                self.previewState = self.previewStateForRemoteState()
            }
        }
    }

    func clear() {
        cancelPendingLocalRead()
        showToken &+= 1; activeScrubTime = nil; pendingLocalReadToken = nil; image = nil; previewState = .hidden
    }

    /// Last-resort preview when neither an exact community tile nor a local captured frame covers the scrub
    /// position: serve the NEAREST community tile so scrubbing shows an approximate frame instead of
    /// "Previews unavailable". nil only when this title has no downloaded community sheet.
    private func nearestCommunityFallback() -> ScrubImage? {
        guard CommunityTrickplay.isEnabled,
              let sheet = communitySheet, let time = activeScrubTime else { return nil }
        return sheet.nearestCrop(at: time)
    }

    private func previewStateForRemoteState() -> PreviewState {
        switch communityRemotePhase { case .idle: return .unavailable; case .loading: return .loading; case .settled: return .unavailable }
    }

    /// Heavy frame processing (JPEG decode + macOS near-black rasterization/sampling), kept OFF the main
    /// actor. `nonisolated` + `static` so a background capture-queue caller can run it before hopping to the
    /// main actor: previously this decode + the macOS cgImage rasterization + the isBlackImage pixel sample all
    /// ran on @MainActor (the capture completion hops to main before touching store state), so every ~10s a 4K
    /// JPEG was decoded on the UI thread, contributing to jank. Returns the decoded image, or nil when the JPEG
    /// failed to decode or the frame is near-black (unrendered) and should be dropped. Fail-soft: logs the drop.
    nonisolated static func decodeCapturedFrame(_ data: Data, at time: Double) -> ScrubImage? {
        guard TrickplayTimeline.milliseconds(time) != nil else { return nil }
        guard let decoded = ScrubImage(data: data) else {
            VXProbe.log("tp", "dropping frame at \(Int(time))s: JPEG decode failed")
            return nil
        }
        // SIZE-BASED FLOOR (shared by both platform branches, task 3): see TrickplayFrameByteFloor. A real
        // detailed frame JPEG-compresses to tens of KB, while a black or unrendered frame compresses to ~2-4 KB,
        // so the encoded byte count alone separates them with no pixel decode. macOS additionally runs a crude
        // pixel sampler and keeps a large frame even when that sampler misfires; the non-AppKit path (tvOS/iOS)
        // has no sampler, so its keep decision is purely this size test. Both branches read the one shared floor.
        #if canImport(AppKit)
        // macOS-only unrendered-frame guard. This USED to silently drop the frame with no log, which made it a
        // prime suspect for the owner-device zero-contribution bug: a libmpv 4K/HDR/DV frame can JPEG-decode to a
        // CGImage that is NOT plain 8-bit/32-bpp (wide-gamut / 16-bit-per-component), and the old sampler hardcoded
        // an 8-bit RGBA byte layout (x*4 striding, <30 thresholds), so it could read garbage and wrongly flag EVERY
        // real frame as black - dropping them all before sessionFrames.append, with zero trace. isBlackImage is now
        // format-guarded (only samples a safe 8-bit/32-bpp buffer; any other layout is treated as NOT black so a
        // valid frame is never discarded on a format we can't sample), and the drop is logged so it is traceable.
        //
        // SIZE-BASED OVERRIDE (task 3): a real detailed frame JPEG-compresses to tens of KB, while a truly black /
        // unrendered frame compresses to ~2-4 KB. So a frame whose encoded JPEG is >= the floor is DEFINITELY
        // not black no matter what the pixel sampler reads (the sampler misfires on 10-bit/HDR frames). We only drop
        // as near-black when BOTH the sampler says black AND the encoded size is small. The probe below logs the
        // encoded size + sampler verdict + keep decision so every frame's fate is visible in the terminal log.
        var samplerBlack = false
        if let cgImage = decoded.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            samplerBlack = isBlackImage(cgImage)
        }
        let kept = TrickplayFrameByteFloor.keep(byteCount: data.count, samplerBlack: samplerBlack)
        VXProbe.log("tp", "frame at \(Int(time))s bytes=\(data.count) samplerBlack=\(samplerBlack ? "true" : "false") kept=\(kept ? "true" : "false")")
        if !kept {
            VXProbe.log("tp", "dropping frame at \(Int(time))s: near-black (unrendered) bytes=\(data.count)")
            return nil
        }
        #else
        // Non-AppKit platforms (tvOS/iOS, the platforms most users are on) have no pixel sampler, so the keep
        // decision is purely the size floor above: a black or unrendered ~2-4 KB tile is dropped, a real
        // tens-of-KB frame is kept. Without this, every captured frame was kept unconditionally, so tiny
        // black/unrendered tiles were accepted into the shared community pool (and, because session retention
        // pins the timeline endpoints, an un-evictable black tile 0). No sampler here, so kept = size >= floor.
        let kept = TrickplayFrameByteFloor.keepBySize(byteCount: data.count)
        VXProbe.log("tp", "frame at \(Int(time))s bytes=\(data.count) samplerBlack=n/a kept=\(kept ? "true" : "false") floor=\(TrickplayFrameByteFloor.nonBlackByteFloor)")
        if !kept {
            VXProbe.log("tp", "dropping frame at \(Int(time))s: near-black (unrendered) bytes=\(data.count) floor=\(TrickplayFrameByteFloor.nonBlackByteFloor)")
            return nil
        }
        #endif
        return decoded
    }

    /// Stores a captured frame for future scrub previews. Convenience path that decodes on the CURRENT actor
    /// (the caller's context) then records; the player capture path instead calls `decodeCapturedFrame` off the
    /// main actor and `recordDecodedFrame` on it, to keep the heavy decode off the UI thread.
    func recordCapturedFrameData(_ data: Data, at time: Double) {
        guard let decoded = Self.decodeCapturedFrame(data, at: time) else { return }
        recordDecodedFrame(decoded, data: data, at: time)
    }

    /// Light main-actor state mutations for an already-decoded (and black-checked) frame: cache the tile and
    /// buffer the raw JPEG for a possible community upload. Keep the heavy decode/black-check in
    /// `decodeCapturedFrame` so only this small tail touches @MainActor state.
    func recordDecodedFrame(_ decoded: ScrubImage, data: Data, at time: Double,
                            captureSource: TrickplayCaptureSource? = nil) {
        guard let key = localCacheKey, !key.isEmpty, LocalTrickplayFramePolicy.bucketFor(time) != nil else { return }
        let capture = durableCaptureWrite(source: captureSource)
        Self.localFrameCache.store(image: decoded, data: data, for: key, time: time, capture: capture)
        // Keep a bounded sample spanning the whole observed timeline. Once the current validated fleet maximum
        // is full, admit every later capture and remove the most temporally redundant interior frame.
        // Buffer EVEN when a community set already exists, so a fuller local capture can improve a thin one.
        if communityKey != nil {
            let candidates = sessionFrames + [
                CommunityTrickplay.CapturedFrame(time: time, jpeg: data)
            ]
            let captureLimit = TrickplaySessionFrameRetention.captureLimit(
                frameBoundsMax: RemoteConfig.snapshot.trickplayFrameBounds.max
            )
            let retained = TrickplaySessionFrameRetention.retainedIndices(
                captureTimes: candidates.map(\.time),
                limit: captureLimit
            )
            sessionFrames = retained.map { candidates[$0] }
            if !startDurableUploadSelection(kind: .progressive) { maybeUploadProgressively() }
        }
    }

    /// Called only at the attributed native duration-event boundary, never from catalog/UI duration.
    /// Keep this raw source observation over a media-key commit: a parked incoming episode can report
    /// duration before its first-frame commit. Content association is created only by its accepted capture.
    func observeNativeCaptureDuration(_ seconds: Double, source: TrickplayCaptureSource) {
        if let claim = hostedClaim, claim.source != source || claim.preview.duration != seconds {
            retireHostedPreview()
        }
        let previous = captureDurations.duration(for: source)
        captureDurations.observe(seconds, source: source)
        if durableCaptureSet?.source != source || previous != captureDurations.duration(for: source) {
            cancelDurableCaptureSet()
        }
    }

    private func cancelDurableCaptureSet() {
        durableCaptureSet?.lease.cancel()
        durableCaptureSet = nil
        durableSelectionLease?.cancel()
        durableSelectionTask?.cancel()
        durableSelectionTask = nil; durableSelectionLease = nil; durableSelectionID = nil
        durableSelectionNeedsFinal = false
        durableProgressiveSelectionAttempted = false; durableFinalSelectionAttempted = false
    }

    private func durableCaptureWrite(source: TrickplayCaptureSource?) -> LocalTrickplayCaptureWrite? {
        guard CommunityTrickplay.isEnabled, let source,
              let realDuration = captureDurations.duration(for: source),
              let imdb = communityImdb, let key = communityKey,
              CommunityTrickplay.contentKey(imdbId: imdb, season: communitySeason,
                  episode: communityEpisode, duration: realDuration) == key else {
            cancelDurableCaptureSet()
            return nil
        }
        let interval = Self.captureInterval
        let context = TrickplayCaptureContext(
            setID: durableCaptureSet?.context.setID ?? UUID(), communityKey: key,
            imdb: imdb, season: communitySeason, episode: communityEpisode,
            realDuration: realDuration, nominalInterval: interval
        )
        guard context.isValid else { cancelDurableCaptureSet(); return nil }
        if durableCaptureSet?.source != source || durableCaptureSet?.context != context {
            cancelDurableCaptureSet()
            let fresh = TrickplayCaptureContext(
                setID: UUID(), communityKey: key, imdb: imdb, season: communitySeason,
                episode: communityEpisode, realDuration: realDuration, nominalInterval: interval
            )
            durableCaptureSet = DurableCaptureSet(source: source, context: fresh,
                                                  lease: TrickplayLocalReadLease())
        }
        guard let set = durableCaptureSet else { return nil }
        return LocalTrickplayCaptureWrite(context: set.context, lease: set.lease)
    }

    /// Upload during playback once the local capture is storable. Teardown may replace it once after material
    /// coverage growth. A deliberate decline is terminal; a transport/build failure gets one teardown retry.
    private func maybeUploadProgressively() {
        guard permitsCommunityUpload,
              let key = communityKey,
              let imdb = communityImdb else { return }
        // Fix C: once this key can do no more progressive work, stop the per-capture recompute and gate log that
        // otherwise fire about every 10s (roughly 1000 lines over a 3h film) on @MainActor for no effect. A
        // progressive attempt is one-shot per key and a terminal key uploads nothing further, so the
        // uploadPolicy.request below would return nil regardless, and skipping it changes no upload behavior; it
        // only silences the redundant log and recompute once the outcome is settled. Finals ride the teardown and
        // retirement paths, never this one. uploadPolicy.key is kept aligned with communityKey (configureCommunity
        // resets it on every re-key), so these read the CURRENT key's state, and early captures before the
        // progressive attempt still log, keeping the gate diagnosable until nothing more can upload.
        if uploadPolicy.isTerminal || uploadPolicy.progressiveAttempted { return }
        let coverageReady = CommunityTrickplay.uploadCanStore(
            frameCount: sessionFrames.count, intervalS: sessionNominalInterval,
            durationBucket: communityDurationBucket)
        let admission = uploadPolicy.request(
            key: key, kind: .progressive, frameCount: sessionFrames.count,
            existingFrameCount: communityExistingFrameCount, coverageReady: coverageReady
        )
        VXProbe.log(
            "tp",
            "progressive-gate frames=\(sessionFrames.count) existing=\(communityExistingFrameCount) coverageReady=\(coverageReady ? "true" : "false") terminal=\(uploadPolicy.isTerminal ? "true" : "false") inFlight=\(uploadPolicy.inFlight == nil ? "false" : "true") -> \(admission == nil ? "skip" : "UPLOAD")"
        )
        guard let admission else { return }
        admitUpload(admission, imdb: imdb)
    }

    /// Select behind the cache FIFO so already accepted stores publish before the snapshot. The bounded
    /// async selection owns no upload until current consent, source, context and ordinary policy gates pass.
    /// An invalid/partial/legacy cache falls back to the existing session-only path and stays on disk.
    @discardableResult
    private func startDurableUploadSelection(kind: TrickplayUploadPolicy.Kind) -> Bool {
        guard permitsCommunityUpload, let mediaKey = localCacheKey, let set = durableCaptureSet,
              !set.lease.isCancelled, communityKey == set.context.communityKey,
              !uploadPolicy.isTerminal else { return false }
        if durableSelectionTask != nil {
            if kind == .final { durableSelectionNeedsFinal = true; durableFinalSelectionAttempted = true }
            return true
        }
        // Spend the progressive disk probe only once the ordinary in-session input is uploadable.
        // Probing after the first frame would consume it on an unbuildable partial set and let a later
        // session-only progressive upload make the final terminal before durable reclaim can be attempted.
        if kind == .progressive {
            guard sessionFrames.count >= 2,
                  CommunityTrickplay.uploadCanStore(frameCount: sessionFrames.count,
                      intervalS: sessionNominalInterval, durationBucket: communityDurationBucket) else { return false }
        }
        if kind == .progressive && (uploadPolicy.progressiveAttempted || durableProgressiveSelectionAttempted) { return false }
        if kind == .final && (uploadPolicy.finalAttempted || durableFinalSelectionAttempted) { return false }
        // At most one startup probe and one final probe per accepted capture set, never a disk scan per frame.
        if kind == .progressive { durableProgressiveSelectionAttempted = true }
        else { durableFinalSelectionAttempted = true }
        let id = UUID(), lease = TrickplayLocalReadLease()
        durableSelectionID = id; durableSelectionLease = lease
        durableSelectionNeedsFinal = kind == .final
        durableSelectionTask = Task(priority: .utility) { [self] in
            let selected = await withTaskCancellationHandler {
                await Self.localFrameCache.export(for: mediaKey, matching: set.context, lease: lease)
            } onCancel: { lease.cancel() }
            guard durableSelectionID == id else {
                if let selected { Self.localFrameCache.releaseExport(selected.snapshot.id) }
                return
            }
            let requestedKind: TrickplayUploadPolicy.Kind = durableSelectionNeedsFinal ? .final : .progressive
            durableSelectionTask = nil; durableSelectionID = nil; durableSelectionLease = nil
            durableSelectionNeedsFinal = false
            guard !Task.isCancelled, !lease.isCancelled, permitsCommunityUpload,
                  localCacheKey == mediaKey, durableCaptureSet?.source == set.source,
                  durableCaptureSet?.context == set.context else {
                if let selected { Self.localFrameCache.releaseExport(selected.snapshot.id) }
                return
            }
            if let selected {
                let interval = TrickplayTimeline.nominalCadence(
                    captureTimes: selected.snapshot.frames.map { $0.receipt.captureTime },
                    fallbackInterval: selected.snapshot.context.nominalInterval)
                let coverage = CommunityTrickplay.uploadCanStore(frameCount: selected.snapshot.frames.count,
                    intervalS: interval, durationBucket: communityDurationBucket)
                if let admission = uploadPolicy.request(key: set.context.communityKey, kind: requestedKind,
                    frameCount: selected.snapshot.frames.count, existingFrameCount: communityExistingFrameCount,
                    coverageReady: coverage) {
                    admitUpload(admission, imdb: set.context.imdb, durable: selected)
                    return
                }
                Self.localFrameCache.releaseExport(selected.snapshot.id)
            }
            if requestedKind == .final { finishSessionUploadIfNeeded() }
            else { maybeUploadProgressively() }
        }
        return true
    }

    /// Teardown flush. This is the first attempt when playback ended before a progressive upload, or the single
    /// retry after a transient progressive failure. It never repeats a stored or deliberately declined key.
    func finishAndUploadIfNeeded(srcHeight: Int = 0) {
        if srcHeight > 0 { communitySrcHeight = srcHeight }
        if startDurableUploadSelection(kind: .final) { return }
        finishSessionUploadIfNeeded()
    }

    private func finishSessionUploadIfNeeded() {
        guard permitsCommunityUpload,
              let key = communityKey,
              let imdb = communityImdb else { return }
        let coverageReady = CommunityTrickplay.uploadCanStore(
            frameCount: sessionFrames.count, intervalS: sessionNominalInterval,
            durationBucket: communityDurationBucket)
        let admission = uploadPolicy.request(
            key: key, kind: .final, frameCount: sessionFrames.count,
            existingFrameCount: communityExistingFrameCount, coverageReady: coverageReady
        )
        VXProbe.log(
            "tp",
            "teardown-gate frames=\(sessionFrames.count) existing=\(communityExistingFrameCount) coverageReady=\(coverageReady ? "true" : "false") terminal=\(uploadPolicy.isTerminal ? "true" : "false") inFlight=\(uploadPolicy.inFlight == nil ? "false" : "true") -> \(admission == nil ? "skip" : "FLUSH")"
        )
        guard let admission else { return }
        admitUpload(admission, imdb: imdb)
    }

    /// Atomically reserve and snapshot the old key before a title or episode
    /// switch clears its mutable capture state. If an explicit teardown already
    /// reserved the final, the policy returns nil and this remains once-only.
    private func retireCommunityUploadIfNeeded() {
        guard permitsCommunityUpload,
              communityKey != nil,
              let imdb = communityImdb else {
            uploadPolicy.reset(for: nil)
            return
        }
        let coverageReady = CommunityTrickplay.uploadCanStore(
            frameCount: sessionFrames.count,
            intervalS: sessionNominalInterval,
            durationBucket: communityDurationBucket
        )
        let admission = uploadPolicy.retireCurrent(
            frameCount: sessionFrames.count,
            existingFrameCount: communityExistingFrameCount,
            coverageReady: coverageReady,
            selecting: nil
        )
        VXProbe.log(
            "tp",
            "retirement-gate frames=\(sessionFrames.count) existing=\(communityExistingFrameCount) coverageReady=\(coverageReady ? "true" : "false") -> \(admission == nil ? "skip" : "PRESERVE")"
        )
        guard let admission else { return }
        admitUpload(admission, imdb: imdb)
    }

    private func admitUpload(
        _ admission: TrickplayUploadPolicy.Admission,
        imdb: String,
        durable: LocalTrickplayDurableExport? = nil
    ) {
        let claim: TrickplayUploadPolicy.Claim
        switch admission {
        case .start(let admitted), .deferred(let admitted):
            claim = admitted
        }
        let snapshot = UploadSnapshot(
            claim: claim,
            imdb: imdb,
            season: communitySeason,
            episode: communityEpisode,
            durationBucket: communityDurationBucket,
            srcHeight: communitySrcHeight,
            interval: durable.map { value in
                TrickplayTimeline.nominalCadence(captureTimes: value.snapshot.frames.map { $0.receipt.captureTime },
                    fallbackInterval: value.snapshot.context.nominalInterval)
            } ?? sessionNominalInterval,
            frames: durable.map { value in
                value.snapshot.frames.map { CommunityTrickplay.CapturedFrame(time: $0.receipt.captureTime, jpeg: $0.jpeg) }
            } ?? Array(sessionFrames.prefix(claim.frameCount)),
            durable: durable
        )
        switch admission {
        case .start:
            pushUpload(snapshot)
        case .deferred:
            deferredUploadSnapshots[claim.sequence] = snapshot
            VXProbe.log(
                "tp",
                "upload deferred key=\(VXProbeRedaction.identityToken(claim.key)) frames=\(snapshot.frames.count)"
            )
        }
    }

    /// Build and POST one immutable policy-owned snapshot. The task retains this
    /// store until completion so an admitted teardown drain survives UI teardown.
    private func pushUpload(_ snapshot: UploadSnapshot) {
        let claim = snapshot.claim
        let key = claim.key
        VXProbe.log("tp", "pushUpload FIRING key=\(VXProbeRedaction.identityToken(key)) imdb=\(VXProbeRedaction.identityToken(snapshot.imdb)) frames=\(snapshot.frames.count)")
        uploadTask = Task(priority: .utility) { [self] in
            // Every exit releases the process-local claim, including cancellation and stale completion.
            defer { snapshot.durable?.release() }
            let attempt = await withTaskCancellationHandler {
                await CommunityTrickplay.buildAndUploadWithReceipt(
                key: key, imdbId: snapshot.imdb,
                season: snapshot.season, episode: snapshot.episode,
                durationBucket: snapshot.durationBucket,
                srcHeight: snapshot.srcHeight,
                intervalS: snapshot.interval, frames: snapshot.frames)
            } onCancel: { snapshot.durable?.cancel() }
            let outcome = attempt.outcome
            if case .stored = outcome, let durable = snapshot.durable, let witness = attempt.witness,
               uploadPolicy.inFlight == claim, MoatConsent.contributeAndConsume,
               CommunityTrickplay.isEnabled, !Task.isCancelled, !durable.lease.isCancelled {
                let verified = await withTaskCancellationHandler {
                    await CommunityTrickplay.verifyStoredUpload(witness)
                } onCancel: { durable.cancel() }
                if verified, uploadPolicy.inFlight == claim, MoatConsent.contributeAndConsume,
                   CommunityTrickplay.isEnabled, !Task.isCancelled, !durable.lease.isCancelled {
                    await withTaskCancellationHandler {
                        await Self.localFrameCache.reclaimExport(durable)
                    } onCancel: { durable.cancel() }
                }
            }
            // Honest result: a 200 the Worker consciously declined (below_coverage_threshold, a keep-fuller race
            // with another contributor, a remote frameBounds drop) is "rejected(reason)", NOT "failed". Reserve
            // "failed" for a real transport error, a non-200, or a local build failure that never POSTed.
            let resultLabel: String
            switch outcome {
            case .stored: resultLabel = "stored"
            case .rejected(let reason): resultLabel = "rejected(\(reason))"
            case .failed: resultLabel = "failed"
            }
            VXProbe.log("tp", "upload key=\(VXProbeRedaction.identityToken(key)) frames=\(snapshot.frames.count) -> \(resultLabel)")
            let policyOutcome: TrickplayUploadPolicy.Outcome
            switch outcome {
            case .stored: policyOutcome = .stored
            case .rejected: policyOutcome = .rejected
            case .failed: policyOutcome = .failed
            }
            let completion = uploadPolicy.complete(claim, outcome: policyOutcome)
            guard completion.applied else { return }
            uploadTask = nil

            let nextSnapshot = completion.nextClaim.flatMap {
                deferredUploadSnapshots.removeValue(forKey: $0.sequence)
            }
            let queuedSequences = Set(uploadPolicy.deferredFinals.map(\.sequence))
            for (sequence, retired) in deferredUploadSnapshots where !queuedSequences.contains(sequence) {
                retired.durable?.cancel()
            }
            deferredUploadSnapshots = deferredUploadSnapshots.filter {
                queuedSequences.contains($0.key)
            }
            if let nextSnapshot {
                VXProbe.log(
                    "tp",
                    "upload draining deferred final key=\(VXProbeRedaction.identityToken(nextSnapshot.claim.key)) frames=\(nextSnapshot.frames.count)"
                )
                pushUpload(nextSnapshot)
            }
        }
    }

    /// Samples five points; considers the frame black (unrendered) if four or more are near-black.
    ///
    /// FORMAT-GUARDED: the raw byte sampler below is only valid for a plain 8-bit, 32-bits-per-pixel buffer
    /// (RGBA/BGRA - the first three channels are colour on both, so a <30 test on bytes [off..off+2] holds).
    /// A libmpv 4K/HDR/DV capture can JPEG-decode to a 16-bit-per-component or otherwise non-32bpp CGImage; for
    /// those the byte striding + <30 threshold are meaningless and previously flagged EVERY frame as black,
    /// silently discarding all community frames on a tester's Mac. So anything that is not a safe 8-bit/32bpp
    /// buffer returns false (NOT black) - never discard a real frame on a layout we cannot sample.
    #if canImport(AppKit)
    // nonisolated: pure pixel sampling with no main-actor state, so the nonisolated `decodeCapturedFrame`
    // (run off the main thread on the capture queue) can call it without an actor hop.
    nonisolated private static func isBlackImage(_ cgImage: CGImage) -> Bool {
        guard cgImage.width > 0, cgImage.height > 0 else { return false }
        // Only trust the raw sampler on a plain 8-bit, 4-byte-per-pixel image. Bail (not-black) otherwise.
        guard cgImage.bitsPerComponent == 8, cgImage.bitsPerPixel == 32 else { return false }
        let w = cgImage.width, h = cgImage.height
        guard let data = cgImage.dataProvider?.data else { return false }
        let bytes = CFDataGetBytePtr(data)
        let bpr = cgImage.bytesPerRow
        let len = CFDataGetLength(data)
        let points = [(w/4, h/4), (3*w/4, h/4), (w/2, h/2), (w/4, 3*h/4), (3*w/4, 3*h/4)]
        let blackCount = points.filter { x, y in
            let off = y * bpr + x * 4
            guard off + 3 < len else { return false }
            return (bytes?[off] ?? 0) < 30 && (bytes?[off+1] ?? 0) < 30 && (bytes?[off+2] ?? 0) < 30
        }.count
        return blackCount >= 4
    }
    #endif
}

// MARK: - Local frame cache

private enum LocalTrickplayFramePolicy {
    static let bucketSeconds: Double = 2
    static let maxLookbackBuckets = 180        // ~6 min back at 2 s per bucket
    static let maxNearestBuckets = 8100        // ~4.5 h, preserving the full-range nearest fallback
    static let ttl: TimeInterval = 48 * 3600
    static let maxDiskBytes: Int64 = 256 * 1024 * 1024

    static func bucketFor(_ time: Double) -> Int? {
        guard TrickplayTimeline.milliseconds(time) != nil else { return nil }
        return Int(time / bucketSeconds)
    }
}

/// Immutable scalar provenance crosses the existing serial I/O queue. Hashing and JSON/file work
/// remain there; native source/engine identity never leaves the main actor or reaches disk.
private struct LocalTrickplayCaptureWrite: Sendable {
    let context: TrickplayCaptureContext
    let lease: TrickplayLocalReadLease
}

/// The immutable export and its cancellation lease cross only the serial worker and upload task.
private struct LocalTrickplayDurableExport: Sendable {
    let snapshot: TrickplayDurableExportSnapshot
    let lease: TrickplayLocalReadLease
    let worker: LocalTrickplayDiskWorker
    func release() { worker.releaseExport(snapshot.id) }
    func cancel() { lease.cancel(); release() }
}

/// Immutable bucket admission from one main-actor resident snapshot. The worker never reads native images.
private struct LocalTrickplayResidentPlan: Sendable {
    let buckets: Set<Int>
    let nearestBucket: Int?
}

/// Only SDK-owned CGImage and scalar presentation metadata cross back from the disk worker. Native image
/// decode and macOS cgImage materialization both happen on the original utility queue, never on MainActor.
private struct LocalTrickplayDecodedFrame: Sendable {
    let image: CGImage
    #if canImport(AppKit)
    let size: CGSize
    #else
    let scale: CGFloat
    let orientation: Int
    #endif

    static func decode(_ data: Data) -> Self? {
        guard let decoded = ScrubImage(data: data) else { return nil }
        #if canImport(AppKit)
        guard let image = decoded.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return Self(image: image, size: decoded.size)
        #else
        guard let image = decoded.cgImage else { return nil }
        return Self(image: image, scale: decoded.scale, orientation: decoded.imageOrientation.rawValue)
        #endif
    }

    @MainActor func makeImage() -> ScrubImage {
        #if canImport(AppKit)
        return ScrubImage(cgImage: image, size: size)
        #else
        return ScrubImage(cgImage: image, scale: scale,
                          orientation: ScrubImage.Orientation(rawValue: orientation) ?? .up)
        #endif
    }
}

private enum LocalTrickplayReadResult: Sendable {
    case resident(Int)
    case decoded(bucket: Int, frame: LocalTrickplayDecodedFrame)
    case missing
    case cancelled
}

/// Checked scalar/URL state; the queue retains the original serialization of directory preparation, writes,
/// reads and pruning. No disk operation, image decode or client callback runs while the state lock is held.
private struct LocalTrickplayDiskWorker: Sendable {
    private struct State: Sendable {
        var directory: URL?
        var lastPrune = Date.distantPast
        var exportClaims = TrickplayDurableExportClaims()
    }

    private let state: OSAllocatedUnfairLock<State>
    private let ioQueue = DispatchQueue(label: "com.stremiox.trickplay.localcache", qos: .utility)

    init(directory: URL? = nil) {
        state = OSAllocatedUnfairLock(initialState: State(directory: directory))
    }

    func prepare() {
        ioQueue.async { _ = self.cacheDirectory() }
    }

    func store(data: Data, for key: String, bucket: Int, time: Double,
               capture: LocalTrickplayCaptureWrite?, completion: @escaping @Sendable () -> Void) {
        ioQueue.async {
            let directory = self.cacheDirectory()
            let disk = TrickplayFrameDiskStore(directory: directory)
            self.state.withLock { value in
                value.exportClaims.willWrite([disk.captureFrameName(mediaKey: key, bucket: bucket),
                    disk.captureReceiptName(mediaKey: key, bucket: bucket)])
            }
            let permits = { @Sendable in
                capture.map { !$0.lease.isCancelled } == true && CommunityTrickplay.isEnabled
            }
            let digest = { (bytes: Data) in SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
            let receipt = capture.flatMap { value -> TrickplayCaptureReceipt? in
                guard permits(), data.count <= TrickplayCaptureReceipt.maximumJPEGBytes else { return nil }
                return TrickplayCaptureReceipt(context: value.context,
                    frameNameSHA256: digest(Data(disk.captureFrameName(mediaKey: key, bucket: bucket).utf8)), bucket: bucket,
                    captureTime: time, jpegBytes: data.count, jpegSHA256: digest(data),
                    mediaKeySHA256: digest(Data(key.utf8)))
            }
            try? disk.write(data, mediaKey: key, bucket: bucket, captureReceipt: receipt,
                            permitsCaptureReceipt: permits)
            self.pruneIfNeeded(directory: directory)
            completion()
        }
    }

    func read(for key: String, target: Int, resident: LocalTrickplayResidentPlan,
              lease: TrickplayLocalReadLease,
              completion: @escaping @Sendable (LocalTrickplayReadResult) -> Void) {
        ioQueue.async {
            guard !lease.isCancelled else { completion(.cancelled); return }
            let diskStore = TrickplayFrameDiskStore(directory: self.cacheDirectory())
            // 1) Preserve at-or-before priority, checking the admitted resident bucket before its disk file.
            let minBucket = max(0, target - LocalTrickplayFramePolicy.maxLookbackBuckets)
            for bucket in stride(from: target, through: minBucket, by: -1) {
                guard !lease.isCancelled else { completion(.cancelled); return }
                if resident.buckets.contains(bucket) {
                    guard !lease.isCancelled else { completion(.cancelled); return }
                    completion(.resident(bucket)); return
                }
                guard let data = diskStore.data(mediaKey: key, bucket: bucket) else { continue }
                guard !lease.isCancelled else { completion(.cancelled); return }
                guard let decoded = LocalTrickplayDecodedFrame.decode(data) else { continue }
                guard !lease.isCancelled else { completion(.cancelled); return }
                completion(.decoded(bucket: bucket, frame: decoded)); return
            }
            // 2) Compare both cache tiers. A warm but farther frame cannot hide a closer disk frame
            // outside the primary lookback. Higher bucket wins equal-distance ties in both tiers.
            guard !lease.isCancelled else { completion(.cancelled); return }
            if let hit = diskStore.nearest(mediaKey: key, targetBucket: target,
                                            shouldContinue: { !lease.isCancelled }) {
                guard !lease.isCancelled else { completion(.cancelled); return }
                let preferDisk = resident.nearestBucket.map { bucket in
                    abs(hit.bucket - target) < abs(bucket - target)
                        || (abs(hit.bucket - target) == abs(bucket - target) && hit.bucket > bucket)
                } ?? true
                if preferDisk, let decoded = LocalTrickplayDecodedFrame.decode(hit.data) {
                    guard !lease.isCancelled else { completion(.cancelled); return }
                    completion(.decoded(bucket: hit.bucket, frame: decoded)); return
                }
            }
            guard !lease.isCancelled else { completion(.cancelled); return }
            if let bucket = resident.nearestBucket {
                completion(.resident(bucket)); return
            }
            completion(.missing)
        }
    }

    func export(for key: String, matching context: TrickplayCaptureContext,
                lease: TrickplayLocalReadLease,
                completion: @escaping @Sendable (LocalTrickplayDurableExport?) -> Void) {
        ioQueue.async {
            let permits = { @Sendable in !lease.isCancelled && CommunityTrickplay.isEnabled }
            guard permits(), self.state.withLock({ $0.exportClaims.activeID == nil }) else {
                completion(nil); return
            }
            let disk = TrickplayFrameDiskStore(directory: self.cacheDirectory())
            guard let snapshot = disk.exportSnapshot(mediaKey: key, matching: context,
                sha256: { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() },
                communityKey: { value in CommunityTrickplay.contentKey(imdbId: value.imdb,
                    season: value.season, episode: value.episode, duration: value.realDuration) },
                shouldContinue: permits), permits(),
                self.state.withLock({ $0.exportClaims.begin(snapshot) }) else { completion(nil); return }
            guard permits() else {
                self.state.withLock { $0.exportClaims.release(snapshot.id) }
                completion(nil); return
            }
            completion(LocalTrickplayDurableExport(snapshot: snapshot, lease: lease, worker: self))
        }
    }

    func releaseExport(_ id: UUID) {
        ioQueue.async { self.state.withLock { $0.exportClaims.release(id) } }
    }

    func reclaimExport(_ value: LocalTrickplayDurableExport,
                       completion: @escaping @Sendable () -> Void) {
        ioQueue.async {
            defer {
                self.state.withLock { $0.exportClaims.release(value.snapshot.id) }
                completion()
            }
            let permits = { @Sendable in
                !value.lease.isCancelled && CommunityTrickplay.isEnabled
                    && self.state.withLock { $0.exportClaims.permitsReclaim(value.snapshot.id) }
            }
            guard permits() else { return }
            TrickplayFrameDiskStore(directory: self.cacheDirectory()).reclaim(value.snapshot, permits: permits)
        }
    }

    private func cacheDirectory() -> URL {
        if let directory = state.withLock({ $0.directory }) { return directory }
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let directory = base.appendingPathComponent("trickplay-local", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        state.withLock { $0.directory = directory }
        return directory
    }

    private func pruneIfNeeded(directory: URL) {
        let now = Date()
        let shouldPrune = state.withLock { value in
            guard now.timeIntervalSince(value.lastPrune) > 600 else { return false }
            value.lastPrune = now
            return true
        }
        guard shouldPrune else { return }
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return }
        let pinned = state.withLock { $0.exportClaims.pinned }
        var retained: [(url: URL, date: Date, size: Int64)] = []
        var total: Int64 = 0
        for file in files {
            guard let vals = try? file.resourceValues(forKeys: Set(keys)),
                  vals.isRegularFile == true else { continue }
            let modified = vals.contentModificationDate ?? .distantPast
            let size = Int64(vals.fileSize ?? 0)
            if !pinned.contains(file.lastPathComponent), now.timeIntervalSince(modified) > LocalTrickplayFramePolicy.ttl {
                try? FileManager.default.removeItem(at: file); continue
            }
            total += size
            if !pinned.contains(file.lastPathComponent) { retained.append((file, modified, size)) }
        }
        if total > LocalTrickplayFramePolicy.maxDiskBytes {
            for item in retained.sorted(by: { $0.date < $1.date }) {
                if total <= LocalTrickplayFramePolicy.maxDiskBytes { break }
                try? FileManager.default.removeItem(at: item.url)
                total -= item.size
            }
        }
    }
}

/// This narrow actor owns only decoded-image residency and final delivery. Every actual caller already
/// enters from ScrubThumbnailsStore on MainActor. File I/O and JPEG materialization stay in the serial worker.
@MainActor
private final class LocalTrickplayFrameCache {
    private final class ResidentFrame {
        let image: ScrubImage
        init(_ image: ScrubImage) { self.image = image }
    }

    private final class WeakResidentFrame {
        weak var value: ResidentFrame?
        init(_ value: ResidentFrame) { self.value = value }
    }

    /// The metadata index holds no frame strongly: NSCache remains the only resident-frame owner, retaining
    /// its original pressure eviction and 40/240 count budgets. Dead weak entries are compacted at insertion.
    private var residentIndex: [String: [Int: WeakResidentFrame]] = [:]
    private let memory: NSCache<NSString, ResidentFrame> = {
        let cache = NSCache<NSString, ResidentFrame>()
        #if os(iOS) || os(tvOS)
        cache.countLimit = 40
        #else
        cache.countLimit = 240
        #endif
        return cache
    }()
    private let diskWorker: LocalTrickplayDiskWorker

    /// Native images and client closures stay in this actor-owned FIFO. One operation completes publication
    /// before its successor starts, preserving the original serial worker's read/store ordering without
    /// assuming Task FIFO. In particular an older disk decode cannot overwrite a newer same-bucket capture.
    private enum Operation {
        case store(image: ScrubImage, data: Data, key: String, bucket: Int, time: Double,
                   capture: LocalTrickplayCaptureWrite?)
        case read(key: String, target: Int, lease: TrickplayLocalReadLease,
                  completion: @MainActor (ScrubImage?) -> Void)
        case export(key: String, context: TrickplayCaptureContext, lease: TrickplayLocalReadLease,
                    completion: @MainActor @Sendable (LocalTrickplayDurableExport?) -> Void)
    }
    private var operations: [Operation?] = []
    private var operationHead = 0
    private var operationInFlight = false

    private func memKey(_ key: String, _ bucket: Int) -> NSString { "\(key)#\(bucket)" as NSString }

    init(diskWorker: LocalTrickplayDiskWorker = LocalTrickplayDiskWorker()) {
        self.diskWorker = diskWorker
        diskWorker.prepare()
    }

    func store(image: ScrubImage, data: Data, for key: String, time: Double,
               capture: LocalTrickplayCaptureWrite? = nil) {
        guard let bucket = LocalTrickplayFramePolicy.bucketFor(time) else { return }
        operations.append(.store(image: image, data: data, key: key, bucket: bucket,
                                 time: time, capture: capture))
        startNextOperation()
    }

    private func insert(_ image: ScrubImage, for key: String, bucket: Int) {
        residentIndex = residentIndex.compactMapValues { buckets in
            let live = buckets.filter { $0.value.value != nil }
            return live.isEmpty ? nil : live
        }
        let frame = ResidentFrame(image)
        memory.setObject(frame, forKey: memKey(key, bucket))
        residentIndex[key, default: [:]][bucket] = WeakResidentFrame(frame)
    }

    func exactMemoryImage(for key: String, time: Double) -> ScrubImage? {
        guard let bucket = LocalTrickplayFramePolicy.bucketFor(time) else { return nil }
        return memory.object(forKey: memKey(key, bucket))?.image
    }

    /// Approximate in-memory placeholder. The disk lookup still checks for a closer at-or-before frame.
    func memoryImage(for key: String, time: Double) -> ScrubImage? {
        guard let target = LocalTrickplayFramePolicy.bucketFor(time) else { return nil }
        let minBucket = max(0, target - LocalTrickplayFramePolicy.maxLookbackBuckets)
        for bucket in stride(from: target, through: minBucket, by: -1) {
            if let cached = memory.object(forKey: memKey(key, bucket)) { return cached.image }
        }
        return nil
    }

    /// Synchronous bounded warm path. Higher-bucket wins a bidirectional distance tie, as before.
    func nearestResidentImage(for key: String, time: Double, maxRadius: Int,
                              cancellation: TrickplayLocalReadLease? = nil) -> ScrubImage? {
        if cancellation?.isCancelled == true { return nil }
        guard let target = LocalTrickplayFramePolicy.bucketFor(time) else { return nil }
        if let hit = memory.object(forKey: memKey(key, target)) { return hit.image }
        var radius = 1
        while radius <= maxRadius {
            if cancellation?.isCancelled == true { return nil }
            if let hit = memory.object(forKey: memKey(key, target + radius)) { return hit.image }
            let low = target - radius
            if low >= 0, let hit = memory.object(forKey: memKey(key, low)) { return hit.image }
            radius += 1
        }
        return nil
    }

    var syncNearestRadius: Int { LocalTrickplayFramePolicy.maxLookbackBuckets * 4 }

    private struct ResidentSnapshot {
        let images: [Int: ScrubImage]
        let plan: LocalTrickplayResidentPlan
    }

    private func residentSnapshot(for key: String, target: Int) -> ResidentSnapshot {
        let minBucket = max(0, target - LocalTrickplayFramePolicy.maxLookbackBuckets)
        var primary: [Int: ScrubImage] = [:]
        var nearest: (bucket: Int, image: ScrubImage)?
        for (bucket, reference) in residentIndex[key] ?? [:] {
            guard reference.value != nil,
                  let frame = memory.object(forKey: memKey(key, bucket)) else { continue }
            if bucket <= target, bucket >= minBucket { primary[bucket] = frame.image }
            let distance = abs(bucket - target)
            guard distance <= LocalTrickplayFramePolicy.maxNearestBuckets else { continue }
            if let current = nearest {
                let currentDistance = abs(current.bucket - target)
                guard distance < currentDistance || (distance == currentDistance && bucket > current.bucket) else { continue }
            }
            nearest = (bucket, frame.image)
        }
        var images = primary
        if let nearest { images[nearest.bucket] = nearest.image }
        return ResidentSnapshot(images: images, plan: LocalTrickplayResidentPlan(
            buckets: Set(primary.keys), nearestBucket: nearest?.bucket
        ))
    }

    /// One actor-owned receiver retains the original completion and admitted resident images until delivery.
    /// The queue only captures its checked MainActor reference. An old lease cannot publish into a successor.
    @MainActor
    private final class ReadReceiver {
        let cache: LocalTrickplayFrameCache
        let key: String
        let lease: TrickplayLocalReadLease
        let snapshot: ResidentSnapshot
        let completion: @MainActor (ScrubImage?) -> Void

        init(cache: LocalTrickplayFrameCache, key: String, lease: TrickplayLocalReadLease,
             snapshot: ResidentSnapshot, completion: @escaping @MainActor (ScrubImage?) -> Void) {
            self.cache = cache; self.key = key; self.lease = lease
            self.snapshot = snapshot; self.completion = completion
        }

        func complete(_ result: LocalTrickplayReadResult) {
            guard !lease.isCancelled else { return }
            switch result {
            case .resident(let bucket):
                completion(snapshot.images[bucket])
            case .decoded(let bucket, let frame):
                let image = frame.makeImage()
                guard !lease.isCancelled else { return }
                cache.insert(image, for: key, bucket: bucket)
                completion(image)
            case .missing:
                completion(nil)
            case .cancelled:
                break
            }
        }
    }

    /// Disk and JPEG work stays off-main; only bounded residency and the one original UI completion are
    /// actor-owned. The final hop occurs exactly once, not once for each primary or nearest-search bucket.
    func imageAsync(for key: String, time: Double, lease: TrickplayLocalReadLease,
                    completion: @escaping @MainActor (ScrubImage?) -> Void) {
        guard let target = LocalTrickplayFramePolicy.bucketFor(time) else { completion(nil); return }
        operations.append(.read(key: key, target: target, lease: lease, completion: completion))
        startNextOperation()
    }

    func export(for key: String, matching context: TrickplayCaptureContext,
                lease: TrickplayLocalReadLease) async -> LocalTrickplayDurableExport? {
        await withCheckedContinuation { continuation in
            operations.append(.export(key: key, context: context, lease: lease,
                completion: { continuation.resume(returning: $0) }))
            startNextOperation()
        }
    }

    func releaseExport(_ id: UUID) { diskWorker.releaseExport(id) }

    func reclaimExport(_ value: LocalTrickplayDurableExport) async {
        await withCheckedContinuation { continuation in
            diskWorker.reclaimExport(value) { continuation.resume() }
        }
    }

    private func startNextOperation() {
        guard !operationInFlight else { return }
        while let operation = takeNextOperation() {
            switch operation {
            case .export(let key, let context, let lease, let completion):
                // A cancelled operation still resumes its continuation exactly once.
                operationInFlight = true
                diskWorker.export(for: key, matching: context, lease: lease) { value in
                    Task { @MainActor in
                        completion(value)
                        self.finishOperation()
                    }
                }
                return
            case .store(let image, let data, let key, let bucket, let time, let capture):
                operationInFlight = true
                insert(image, for: key, bucket: bucket)
                diskWorker.store(data: data, for: key, bucket: bucket, time: time, capture: capture) {
                    Task { @MainActor in self.finishOperation() }
                }
                return
            case .read(let key, let target, let lease, let completion):
                guard !lease.isCancelled else { continue }
                operationInFlight = true
                let snapshot = residentSnapshot(for: key, target: target)
                let receiver = ReadReceiver(cache: self, key: key, lease: lease,
                                            snapshot: snapshot, completion: completion)
                diskWorker.read(for: key, target: target, resident: snapshot.plan, lease: lease) { result in
                    Task { @MainActor in
                        receiver.complete(result)
                        self.finishOperation()
                    }
                }
                return
            }
        }
    }

    private func takeNextOperation() -> Operation? {
        guard operationHead < operations.count else {
            operations.removeAll(keepingCapacity: true)
            operationHead = 0
            return nil
        }
        let operation = operations[operationHead]
        operations[operationHead] = nil // Release retired native images and callbacks immediately.
        operationHead += 1
        // Amortized compaction: a cancelled scrub burst must not cause repeated O(n) main-actor shifts.
        if operationHead >= 64, operationHead >= operations.count - operationHead {
            operations.removeFirst(operationHead)
            operationHead = 0
        }
        return operation
    }

    private func finishOperation() {
        operationInFlight = false
        startNextOperation()
    }
}
#endif
