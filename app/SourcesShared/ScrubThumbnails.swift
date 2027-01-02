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

/// Detailed JPEGs clear the size floor without rasterising the capture a second time.
/// A flat-colour scene can be just as small as a black frame, so check its pixels before discarding it.
enum TrickplayFrameByteFloor {
    static let nonBlackByteFloor = 8000

    static func keepBySize(byteCount: Int) -> Bool {
        byteCount >= nonBlackByteFloor
    }

    static func keep(byteCount: Int, samplerBlack: Bool) -> Bool {
        keepBySize(byteCount: byteCount) || !samplerBlack
    }

    static func keepCapture(byteCount: Int, image: () -> CGImage?) -> Bool {
        if keepBySize(byteCount: byteCount) { return true }
        guard let source = image(), let black = isBlack(source) else {
            // Preserve each platform's previous behaviour when a sample is unavailable.
            #if canImport(AppKit)
            return true
            #else
            return false
            #endif
        }
        return keep(byteCount: byteCount, samplerBlack: black)
    }

    private static func isBlack(_ image: CGImage) -> Bool? {
        // Render into a known sRGB format. The source can have wide components, padding or alpha first.
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
                                      bytesPerRow: 64, space: space, bitmapInfo: info) else { return nil }
        context.setBlendMode(.copy)
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        return withExtendedLifetime(context) {
            guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            var lit = 0
            for (x, y) in [(4, 4), (12, 4), (8, 8), (4, 12), (12, 12)] {
                let offset = y * context.bytesPerRow + x * 4
                if max(bytes[offset], bytes[offset + 1], bytes[offset + 2]) >= 30 {
                    lit += 1
                    if lit == 2 { return false }
                }
            }
            return true
        }
    }
}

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

extension PlaybackMeta {
    var matchesPreviewTimeline: Bool {
        if type == "movie" { return videoId == libraryId && season == nil && episode == nil }
        guard type == "series", let season, let episode,
              (0...9999).contains(season), (1...99999).contains(episode) else { return false }
        return videoId == "\(libraryId):\(season):\(episode)"
    }
}

extension CoreStream {
    /// Reuse locally captured tiles only for the file actually mounted. An
    /// add-on's fileIdx need not identify the file a debrid service selected.
    @MainActor static func localPreviewFile(stream: CoreStream?, playing url: URL,
                                            installation: String?, debrid: DebridPlaybackRef?) -> String? {
        if let debrid {
            guard debrid.usenetRoute == nil, debrid.nativeUsenetLease == nil,
                  debrid.url.absoluteString == url.absoluteString else { return nil }
            return SeekPreviewFrameKeys.providerFile(service: debrid.service.rawValue,
                installation: debrid.installedServiceID, hash: debrid.infoHash,
                torrent: debrid.torrentId, file: debrid.fileId)
        }
        guard let stream, !stream.indicatesLive, stream.vortxProvider == nil, stream.archive == nil,
              stream.mediaServerPlaybackURL == nil, stream.mediaServerSelectionID == nil,
              stream.mediaServerLinkedFile != true, stream.communityPlaybackGrant == nil,
              stream.ytId == nil, stream.externalUrl == nil, stream.infoHash == nil, stream.fileIdx == nil,
              stream.nzbUrl == nil, stream.nzbUrls == nil, stream.servers == nil,
              let hints = stream.behaviorHints, hints.proxyHeaders == nil else { return nil }
        return SeekPreviewFrameKeys.directFile(installation: installation, url: stream.url,
            mounted: url, name: hints.filename, size: hints.videoSize)
    }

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
    private var viewer: SeekPreviewViewer?
    private var options = SeekPreviewOptions(density: .off)
    private var visit: SeekPreviewVisit?
    private var captureBudget = SeekPreviewBudget()
    private var captureCurrent: (() -> Bool)?
    private var hostedAttempts = 0

    var enabled: Bool { viewer != nil && options.density != .off }
    var captureInterval: Double {
        options.density.interval(defaultSeconds: RemoteConfig.snapshot.captureIntervalSecs) ?? 60
    }

    /// Account, restriction and opt-out transitions abandon pending work without
    /// turning retirement into a new upload. The per-visit budget never resets here.
    @discardableResult
    func bind(_ next: SeekPreviewViewer?) -> Bool {
        let preferences = next?.options ?? .init(density: .off)
        guard viewer != next || options != preferences else { return false }
        clear()
        retireHostedPreview()
        captureCurrent = nil
        if next != viewer || preferences.density == .off {
            viewer = nil
            uploadTask?.cancel()
            for snapshot in deferredUploadSnapshots.values { snapshot.durable?.cancel() }
            deferredUploadSnapshots.removeAll()
            configure(localCacheKey: nil)
        }
        viewer = next
        options = preferences
        return true
    }

    /// Exact identified files can reuse this viewer's previous session on the
    /// same measured timeline. Unidentified files get a fresh, load-only key.
    private func accept(_ next: SeekPreviewVisit, time: Double, display: Bool = false) -> Bool {
        guard enabled, let localCacheKey, viewer == next.owner.viewer, options == next.options,
              next.window.permits(time), let measured = captureDurations.duration(for: next.owner.source)
        else { return false }
        let sameFile = visit?.owner == next.owner && visit?.edition == next.edition
            && visit?.localFile == next.localFile && visit?.isEpisode == next.isEpisode
            && visit?.accountMedia == next.accountMedia
        let sameDuration = SeekPreviewWindow.matchesDuration(measured, anchor: displayDurationAnchor, episode: next.isEpisode)
            && SeekPreviewWindow.matchesDuration(next.window.duration, anchor: displayDurationAnchor, episode: next.isEpisode)
        // A capture must still match the attributed native callback exactly.
        guard measured == next.window.duration || (display && (!sameFile || sameDuration)
            && SeekPreviewWindow.matchesDuration(next.window.duration, anchor: measured, episode: next.isEpisode)) else { return false }
        if !sameFile || !sameDuration {
            // A remux seek swaps AVPlayerItems under one logical load. Retire
            // all callbacks and upload evidence, but keep this file's local tiles.
            let prior = visit
            let sameRemount = prior?.owner.source.mountGeneration != 0 && next.owner.source.mountGeneration != 0
                && prior?.owner.source.engine == next.owner.source.engine
                && prior?.owner.source.loadToken == next.owner.source.loadToken
                && prior?.owner.viewer == next.owner.viewer && prior?.owner.session == next.owner.session
                && prior?.owner.episodeGeneration == next.owner.episodeGeneration
                && prior?.owner.sourceGeneration == next.owner.sourceGeneration
                && prior?.isEpisode == next.isEpisode && prior?.edition == next.edition && prior?.localFile == next.localFile
                && prior?.accountMedia == next.accountMedia
                && sameDuration
            clear()
            retireHostedPreview()
            cancelDurableCaptureSet()
            captureCurrent = nil
            sessionFrames = []
            hostedAttempts = 0
            if !sameRemount || scopedFrameKey == nil {
                guard let keys = SeekPreviewFrameKeys(viewer: next.owner.viewer.viewer.stamp,
                    media: localCacheKey, file: next.edition?.localFingerprint ?? next.localFile,
                    duration: measured)
                else { return false }
                scopedFrameKey = keys.primary
                alternateFrameKeys = keys.alternatives
                wideRead = keys.wideRead(episode: next.isEpisode)
                accountFrames = nil
                if localCacheKey == next.accountMedia, localCacheKey.hasPrefix("v:"),
                   let account = next.owner.viewer.accountPreviewNamespace,
                   let title = SeekPreviewFrameKeys(viewer: account, media: localCacheKey, file: "title", duration: measured) {
                    accountFrames = (title, title.wideRead(episode: next.isEpisode))
                }
                displayDurationAnchor = measured
            }
        } else if visit?.window.sameSceneRules(as: next.window) != true {
            clear()
            retireHostedPreview()
        }
        visit = next
        return true
    }

    private var wideRead: SeekPreviewFrameKeys.WideRead?
    private var accountFrames: (keys: SeekPreviewFrameKeys, wide: SeekPreviewFrameKeys.WideRead?)?

    func beginCapture(at time: Double, visit: SeekPreviewVisit, current: @escaping () -> Bool) -> Bool {
        guard accept(visit, time: time), visit.window.permitsCapture(at: time),
              !savedPreviewCovers(time, visit: visit),
              captureBudget.begin(now: ProcessInfo.processInfo.systemUptime, interval: captureInterval) else { return false }
        captureCurrent = current
        return true
    }

    func cancelCapture() { captureCurrent = nil }

    func requestPreview(at time: Double, visit: SeekPreviewVisit?,
                        current: @escaping @MainActor () -> SeekPreviewVisit?, show: @escaping @MainActor () -> Void) {
        guard let visit, accept(visit, time: time, display: true),
              let anchor = displayDurationAnchor else { clear(); return }
        let episode = visit.isEpisode
        schedulePreview(time: time, in: visit.window, delay: options.delayMilliseconds, current: {
            guard let now = current(), now.owner == visit.owner, now.options == visit.options,
                  now.accountMedia == visit.accountMedia,
                  now.edition == visit.edition, now.localFile == visit.localFile, now.isEpisode == episode,
                  now.window.sameSceneRules(as: visit.window), now.window.permits(time) else { return false }
            return SeekPreviewWindow.matchesDuration(now.window.duration, anchor: anchor, episode: episode)
        }, show: show)
    }

    /// Keep the hosted file identity stable across small timing adjustments.
    /// Source, scene and permission checks still run at each transfer boundary.
    func hostedDuration(_ current: Double?, for source: TrickplayCaptureSource) -> Double? {
        guard let visit, visit.owner.source == source, let anchor = displayDurationAnchor,
              SeekPreviewWindow.matchesDuration(current, anchor: anchor, episode: visit.isEpisode),
              SeekPreviewWindow.matchesDuration(captureDurations.duration(for: source), anchor: anchor, episode: visit.isEpisode)
        else { return nil }
        return anchor
    }

    /// A hide ends an in-flight read. An allowed move within this exact file
    /// can reuse both pending and complete sheets.
    private func stopRequests() {
        if hostedTask != nil {
            hostedTask?.cancel()
            hostedTask = nil
            hostedClaim = nil
            hostedObserver = nil
        }
    }

    private var displayDurationAnchor: Double?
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

    // MARK: Consented community contributions

    // A shared sheet contains approximate timing for a title, never edition
    // evidence. It is a read-only fallback for an ordinary, unprotected scrub.
    private struct SavedVisit: Equatable {
        let key: String
        let endpoint: URL
        let viewer: SeekPreviewViewer
        let session: String
        let episode: Int
        let source: Int
        let localKey: String
        let imdb: String
        let season: Int?
        let number: Int?
        let durationAnchor: Double

        func matches(_ visit: SeekPreviewVisit, measured: Double?) -> Bool {
            viewer == visit.owner.viewer && session == visit.owner.session
                && episode == visit.owner.episodeGeneration && source == visit.owner.sourceGeneration
                && SeekPreviewWindow.matchesDuration(visit.window.duration, anchor: durationAnchor, episode: number != nil)
                && SeekPreviewWindow.matchesDuration(measured, anchor: durationAnchor, episode: number != nil)
                && SeekPreviewWindow.matchesDuration(visit.window.duration, anchor: measured, episode: number != nil)
        }
    }
    private var savedVisit: SavedVisit?
    private var savedPreviewTask: Task<Void, Never>?
    private var savedFrames: CommunityTrickplay.Sheet?
    private var savedFrameToken: Int?
    private var savedEpoch: UInt64 = 0
    private var savedFetch = TrickplayCommunityFetchPolicy()
    private var communityExistingFrameCount: Int {
        // A display may outlive a bucket transition. Its frames aren't evidence
        // that the newly keyed upload already exists.
        let existing = savedFrames?.readBucket == communityDurationBucket ? savedFrames?.frameCount : nil
        return max(uploadPolicy.progressiveStoredFrameCount ?? 0, existing ?? 0)
    }

    private var canReadSavedPreviews: Bool {
        guard let savedVisit, viewer == savedVisit.viewer, viewer == SeekPreviewViewer.current(),
              localCacheKey == savedVisit.localKey, communityKey != nil,
              communityImdb == savedVisit.imdb, communitySeason == savedVisit.season,
              communityEpisode == savedVisit.number,
              CommunityTrickplay.isEnabled, savedVisit.endpoint.absoluteString == CommunityTrickplay.baseURL
        else { return false }
        return true
    }

    func retireSavedPreviews() {
        savedEpoch &+= 1
        savedPreviewTask?.cancel()
        savedPreviewTask = nil
        savedVisit = nil
        savedFrames = nil
        savedFetch.reset()
        if savedFrameToken == showToken { clear() }
        savedFrameToken = nil
    }

    /// Preload once after the real, admitted timeline arrives. The debounced
    /// scrub can also fill a late metadata miss, independent of the rendering engine.
    func prepareSavedPreviews(metadata: PlaybackMeta, visit: SeekPreviewVisit,
                              current: @escaping @MainActor () -> SeekPreviewVisit?) {
        let owner = visit.owner
        guard enabled, viewer == owner.viewer, hasRealDuration, let activeKey = communityKey,
              !visit.window.pending, !visit.window.hasHiddenScenes,
              CommunityTrickplay.isEnabled, let endpoint = URL(string: CommunityTrickplay.baseURL),
              let localCacheKey, localCacheKey == "v:\(metadata.libraryId):\(metadata.videoId)",
              communitySeason == metadata.season, communityEpisode == metadata.episode,
              metadata.matchesPreviewTimeline, let imdb = CommunityTrickplay.cachedIMDbID(for: metadata.libraryId) ?? (metadata.libraryId.hasPrefix("tt") ? metadata.libraryId : nil),
              imdb == communityImdb, let measured = captureDurations.duration(for: owner.source),
              SeekPreviewWindow.matchesDuration(visit.window.duration, anchor: measured, episode: communityEpisode != nil)
        else { retireSavedPreviews(); return }
        // Read against the first admitted clock. Jitter can straddle the Worker's
        // ten-second bucket, but must never walk the anchor or authorize an upload.
        let anchor: Double
        if let savedVisit, canReadSavedPreviews, savedVisit.matches(visit, measured: measured) {
            anchor = savedVisit.durationAnchor
        } else {
            retireSavedPreviews()
            guard communityDurationBucket == CommunityTrickplay.durationBucket(measured)
                || communityDurationBucket == CommunityTrickplay.durationBucket(visit.window.duration) else { return }
            anchor = measured
        }
        guard savedFetch.begin(now: ProcessInfo.processInfo.systemUptime) else { return }
        // Only a permitted retry after a miss may follow a new measured bucket.
        let claim = SavedVisit(key: activeKey, endpoint: endpoint, viewer: owner.viewer, session: owner.session,
                               episode: owner.episodeGeneration, source: owner.sourceGeneration,
                               localKey: localCacheKey, imdb: imdb, season: metadata.season,
                               number: metadata.episode, durationAnchor: anchor)
        savedVisit = claim
        let epoch = savedEpoch
        let key = claim.key
        let readBucket = communityDurationBucket
        VXProbe.log("tp", "saved preview lookup started")
        savedPreviewTask = Task(priority: .utility) { @MainActor [weak self] in
            let stillCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
                guard let self, self.savedEpoch == epoch, self.savedVisit == claim,
                      self.canReadSavedPreviews, let now = current(), now.owner == owner,
                      claim.matches(now, measured: self.captureDurations.duration(for: owner.source)),
                      !now.window.pending,
                      !now.window.hasHiddenScenes else { return false }
                return true
            }
            let result = await CommunityTrickplay.fetch(key: key, endpoint: endpoint,
                imdb: claim.imdb, season: claim.season, episode: claim.number,
                bucket: readBucket, current: stillCurrent)
            guard !Task.isCancelled, let self, self.savedVisit == claim, self.savedEpoch == epoch else { return }
            savedPreviewTask = nil
            guard stillCurrent() else { retireSavedPreviews(); return }
            var missing = false
            switch result {
            case .hit(let sheet):
                savedFrames = sheet
                VXProbe.log("tp", "saved preview hit frames=\(sheet.frameCount) offset=\(sheet.readBucket - readBucket)s")
                refreshAfterSavedPreviewHit()
            case .unavailable(let reason):
                if case .missing = reason { missing = true }
                VXProbe.log("tp", "saved preview miss reason=\(reason.diagnosticCode)")
            case .cancelled: break
            }
            savedFetch.finish(now: ProcessInfo.processInfo.systemUptime, succeeded: savedFrames != nil, missing: missing)
            if image == nil, activeScrubTime != nil, pendingLocalReadToken == nil {
                previewState = previewStateForRemoteState()
            }
        }
    }

    private func savedPreviewCovers(_ time: Double, visit: SeekPreviewVisit) -> Bool {
        guard let savedFrames, let savedVisit, canReadSavedPreviews,
              savedVisit.matches(visit, measured: captureDurations.duration(for: visit.owner.source))
        else { return false }
        return savedFrames.covers(time, in: visit.window)
    }

    private func displaySavedPreview(at time: Double) -> Bool {
        guard let visit, previewCurrent?() == true, activeScrubTime == time,
              savedPreviewCovers(time, visit: visit), let frame = savedFrames?.crop(at: time)
        else { return false }
        // A disk frame from this exact file may still replace the shared tile.
        savedFrameToken = showToken
        image = frame
        previewState = .ready
        return true
    }

    /// A placeholder can be refined by a local read. It never suppresses
    /// capture, counts as a local hit or enters the export path.
    private func displayNearbySavedPreview(at time: Double) -> Bool {
        guard let visit, let savedVisit, let savedFrames, activeScrubTime == time,
              previewCurrent?() == true, canReadSavedPreviews,
              savedVisit.matches(visit, measured: captureDurations.duration(for: visit.owner.source)),
              let frame = savedFrames.nearbyCrop(at: time, in: visit.window, episode: savedVisit.number != nil) else { return false }
        savedFrameToken = showToken
        image = frame
        previewState = .ready
        return true
    }

    // Keep a current-file still on screen while its local JPEG is encoded.
    // A move or change of visit invalidates the token, even without a write.
    private var rendererFrameToken: Int?
    private func refreshAfterSavedPreviewHit() {
        guard let time = activeScrubTime, hostedFrameToken != showToken, rendererFrameToken != showToken else { return }
        if scopedFrameKey != nil, let visit, savedPreviewCovers(time, visit: visit) {
            // Retire a wider disk search before it can paint over the covering tile.
            cancelPendingLocalRead()
            show(time: time)
        } else if image == nil, !displaySavedPreview(at: time) {
            _ = displayNearbySavedPreview(at: time)
        }
    }

    private var activeScrubTime: Double?
    private var pendingLocalReadToken: Int?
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
    /// Ordinary spacing represented by the currently retained timeline. Whole-session retention may make this
    /// coarser than the capture dial; coverage admission and uploaded metadata must describe that coarser cadence.
    private var sessionNominalInterval: Double {
        TrickplayTimeline.nominalCadence(
            captureTimes: sessionFrames.map(\.time),
            fallbackInterval: captureInterval
        )
    }

    /// A provisional metadata duration is enough to retain local capture
    /// frames, but never enough to publish one. The
    /// server key includes a duration bucket, so admitting a POST before the
    /// engine reports the real duration can permanently poison a neighbouring
    /// title's bucket.
    private var permitsCommunityUpload: Bool {
        // The shared pool is give-to-get. Keep the master consent explicit at
        // admission as well as at CommunityTrickplay's final POST boundary.
        guard MoatConsent.contributeAndConsume else { return false }
        guard enabled, viewer == SeekPreviewViewer.current() else { return false }
        return TrickplayCommunityUploadEligibilityPolicy.permitsUpload(
            communityEnabled: CommunityTrickplay.isEnabled,
            hasRealDuration: hasRealDuration
        )
    }

    deinit {
        pendingLocalReadLease?.cancel()
        hostedTask?.cancel()
        savedPreviewTask?.cancel()
        durableCaptureSet?.lease.cancel()
        durableSelectionLease?.cancel()
        durableSelectionTask?.cancel()
    }

    private func cancelPendingLocalRead() {
        pendingLocalReadLease?.cancel()
        pendingLocalReadLease = nil
    }

    func configure(localCacheKey: String?) {
        guard TrickplayCaptureSessionPolicy.transition(
            from: self.localCacheKey,
            to: localCacheKey
        ) == .reset else { return }
        clear()
        captureCurrent = nil
        visit = nil
        displayDurationAnchor = nil
        scopedFrameKey = nil
        alternateFrameKeys = []
        wideRead = nil
        accountFrames = nil
        #if VORTX_AETHER_ENGINE
        nextPlaybackStill = 0
        #endif
        retireHostedPreview()
        cancelPendingLocalRead()
        retireCommunityUploadIfNeeded()
        retireSavedPreviews()
        cancelDurableCaptureSet()
        showToken &+= 1
        self.localCacheKey = localCacheKey
        image = nil
        previewState = .hidden; activeScrubTime = nil; pendingLocalReadToken = nil
        communityKey = nil
        hasRealDuration = false
        sessionFrames = []
    }

    /// A provisional title can hold contribution frames until real timing arrives.
    /// Use only mappings already on this device. Scrubbing never looks up a title.
    func configureCommunity(imdbId rawImdbId: String?, season: Int?, episode: Int?, duration: Double,
                            isRealDuration: Bool = true, enabled: Bool = CommunityTrickplay.isEnabled) {
        guard self.enabled else { return }
        var imdbId = rawImdbId
        if enabled, CommunityTrickplay.isEnabled,
           let raw = rawImdbId, raw.lowercased().hasPrefix("tmdb") {
            guard let tt = CommunityTrickplay.cachedIMDbID(for: raw) else { return }
            imdbId = tt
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
            return
        }
        if communityKey != nil, !isRealDuration { return }   // keep the provisional key until the real one lands
        let rekeying = communityKey != nil
        VXProbe.log("tp", "community \(rekeying ? "re-keyed" : "keyed"): \(VXProbeRedaction.identityToken(key)) (imdb=\(VXProbeRedaction.identityToken(imdbId)) real=\(isRealDuration ? "yes" : "no"))")
        if !isRealDuration || !canReadSavedPreviews || communityImdb != imdbId
            || communitySeason != season || communityEpisode != episode
            || !SeekPreviewWindow.matchesDuration(duration, anchor: savedVisit?.durationAnchor, episode: episode != nil) {
            retireSavedPreviews()
        }
        communityKey = key
        communityImdb = imdbId
        communitySeason = season
        communityEpisode = episode
        communityDurationBucket = CommunityTrickplay.durationBucket(duration)
        uploadPolicy.reset(for: key)
        // A bucket-changing real-duration re-key preserves session frames. They
        // are now attributable to this exact bucket and may be admitted once.
        if hasRealDuration { maybeUploadProgressively() }
    }

    /// Monotonic token so a slow disk read+decode that resolves after the user has scrubbed on (or after a
    /// hosted or in-memory hit already set a newer frame) is discarded instead of clobbering the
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
        guard previewWindow != nil, let claim = current(), claim.localKey == localCacheKey,
              hostedDuration(claim.preview.duration, for: claim.source) == claim.preview.duration else {
            retireHostedPreview()
            show(time: time)
            return
        }
        guard previewWindow?.permits(time) == true else { clear(); return }
        if hostedClaim != claim {
            retireHostedPreview()
            guard hostedAttempts < 3 else { show(time: time); return }
            hostedAttempts += 1
            hostedClaim = claim
            hostedObserver = HostedPreviewConsent.shared.$grant.dropFirst().sink { [weak self] _ in
                self?.retireHostedPreview()
            }
            hostedTask = Task { @MainActor [weak self] in
                let admitted: @MainActor @Sendable () -> Bool = { [weak self] in
                    guard let self else { return false }
                    return self.previewCurrent?() == true && self.hostedClaim == claim && self.localCacheKey == claim.localKey
                        && self.hostedDuration(claim.preview.duration, for: claim.source) == claim.preview.duration
                        && current() == claim
                }
                let sheet = await claim.preview.fetch(current: admitted)
                guard !Task.isCancelled, let self, self.hostedClaim == claim else { return }
                self.hostedTask = nil
                guard admitted(), let latest = self.activeScrubTime,
                      self.previewWindow?.permits(latest) == true else {
                    self.retireHostedPreview()
                    return
                }
                self.hostedSheet = sheet
                if !self.showHostedCrop(at: latest), self.image == nil, self.pendingLocalReadToken == nil {
                    self.previewState = self.previewStateForRemoteState()
                }
            }
        }
        // Instant skips the debounce's eager local path. Even a warm hosted sheet
        // must let a resident frame win or allow a disk read to refine it.
        show(time: time)
        _ = showHostedCrop(at: time)
    }

    #if VORTX_AETHER_ENGINE
    /// Fills only a still-missing preview for an actual scrub. The engine
    /// returns an already buffered still, never a background decoder grab.
    func showAetherFallback(at time: Double, player: AetherEngineController, current: @escaping () -> Bool) {
        guard image == nil, activeScrubTime == time, permitsApproximation,
              Self.allowsAetherPreviews else { return }
        let token = showToken
        let needed = { [weak self] in
            guard let self else { return false }
            return showToken == token && activeScrubTime == time
                && image == nil && previewCurrent?() != false && current()
        }
        player.requestScrubImage(at: time, current: needed) { [weak self] frame in
            guard let self, needed(), Self.allowsAetherPreviews else { return }
            cancelPendingLocalRead()
            pendingLocalReadToken = nil
            rendererFrameToken = token
            image = frame
            previewState = .ready

            guard let visit, visit.edition != nil || visit.localFile != nil || accountFrames != nil,
                  captureBudget.begin(now: ProcessInfo.processInfo.systemUptime, interval: captureInterval)
            else { return }
            saveAether(frame, at: time, visit: visit) { [weak self] in
                guard let self else { return false }
                return showToken == token && activeScrubTime == time && image === frame
                    && previewCurrent?() == true && permitsApproximation && current()
            }
        }
    }

    private var nextPlaybackStill: TimeInterval = 0

    /// An idle renderer may sample the cached playhead. Never take over a scrub,
    /// and never pass an approximate keyframe to the contribution pipeline.
    @discardableResult
    func captureAether(at time: Double, player: AetherEngineController, now: TimeInterval,
                       firstFrame: TimeInterval?, displaySettled: Bool,
                       current: @escaping () -> SeekPreviewVisit?) -> Bool {
        guard now >= nextPlaybackStill, activeScrubTime == nil, enabled, Self.allowsAetherPreviews else { return false }
        let uhd = player.needsConservativePreviewCadence
        guard TrickplayPresentationReadinessPolicy.isReady(elapsedSinceFirstFrame: firstFrame.map { now - $0 },
                displaySwitchSettled: displaySettled, isUltraHighDefinitionHDR: uhd) else { return false }
        let interval = uhd ? max(30, captureInterval) : captureInterval
        // Avoid rebuilding the viewer and timeline on every tick while no file is identified.
        nextPlaybackStill = now + min(2, interval)
        guard let visit = current(), !visit.window.hasHiddenScenes, visit.window.permitsCapture(at: time),
              accept(visit, time: time), visit.edition != nil || visit.localFile != nil || accountFrames != nil,
              !savedPreviewCovers(time, visit: visit),
              captureBudget.begin(now: now, interval: interval) else { return false }
        nextPlaybackStill = now + interval
        let token = showToken
        let valid = { [weak self] in
            guard let self else { return false }
            return showToken == token && activeScrubTime == nil && self.visit == visit && enabled
                && Self.allowsAetherPreviews && current() == visit
        }
        player.requestScrubImage(at: time, periodic: true, current: valid) { [weak self] frame in
            guard valid() else { return }
            self?.saveAether(frame, at: time, visit: visit, current: valid)
        }
        return true
    }

    private func saveAether(_ frame: ScrubImage, at time: Double, visit: SeekPreviewVisit,
                            current: @escaping () -> Bool) {
        guard let key = scopedFrameKey, let pixels = frame.cgImageForCrop,
              (1...480).contains(pixels.width), (1...1024).contains(pixels.height) else { return }
        Task { @MainActor [weak self] in
            let data = await Task.detached(priority: .utility) { () -> Data? in
                guard let data = pixels.jpegData(quality: 0.7),
                      TrickplayFrameByteFloor.keepCapture(byteCount: data.count, image: { pixels })
                else { return nil }
                return data
            }.value
            guard let self, let data, current(), self.visit == visit, scopedFrameKey == key,
                  enabled, viewer == visit.owner.viewer, Self.allowsAetherPreviews,
                  captureBudget.admit(bytes: data.count, now: ProcessInfo.processInfo.systemUptime)
            else { return }
            // Local JPEG only. Never create a contribution or durable export receipt.
            Self.localFrameCache.store(image: frame, data: data, for: "renderer:" + key, time: time)
            storeAccountPicture(frame, data: data, at: time, renderer: true)
        }
    }

    private static var allowsAetherPreviews: Bool {
        (UserDefaults.standard.object(forKey: VortXAetherFeatures.scrubKey) as? Bool)
            ?? VortXAetherFeatures.defaultScrubStills
    }

    #endif

    private func showHostedCrop(at time: Double) -> Bool {
        guard let window = previewWindow, window.permits(time), previewCurrent?() == true,
              let sheet = hostedSheet, let last = sheet.index.cues.last, let visit,
              time < last.end || (!window.hasHiddenScenes
                  && SeekPreviewWindow.matchesDuration(last.end, anchor: window.duration, episode: visit.isEpisode)
                  && window.permits(last.start, through: time.nextUp) && window.permitsCapture(at: time)),
              let crop = sheet.crop(at: min(time, last.end.nextDown), permitting: { start, end in
                  if end <= window.duration { return window.permits(start, through: end) }
                  // An admitted final cue may slightly overrun the player's
                  // measured end. Never relax a hidden scene boundary.
                  return !window.hasHiddenScenes && end == last.end
                      && SeekPreviewWindow.matchesDuration(end, anchor: displayDurationAnchor, episode: visit.isEpisode)
                      && SeekPreviewWindow.matchesDuration(end, anchor: window.duration, episode: visit.isEpisode)
                      && window.permits(start, through: window.duration)
              }) else { return false }
        // Local frames, including an exact-file read still on disk, win at this position.
        if image != nil && savedFrameToken != showToken && hostedFrameToken != showToken { return true }
        delayGate.cancel()
        savedFrameToken = nil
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

    /// A new link may represent another cut. Never use these pictures as exact
    /// file evidence, on a hidden-scene timeline, or for community exports.
    private func storeAccountPicture(_ frame: ScrubImage, data: Data, at time: Double, renderer: Bool) {
        guard let accountFrames, let visit, let media = visit.accountMedia, media == localCacheKey,
              !visit.window.hasHiddenScenes, visit.window.permitsCapture(at: time),
              let measured = captureDurations.duration(for: visit.owner.source),
              measured == visit.window.duration else { return }
        // A remux can correct its first duration. Keep stable reads for this mount
        // but never extend another watch's tolerance by writing to the old anchor.
        var title = accountFrames.keys.primary
        if measured.rounded() != displayDurationAnchor?.rounded() {
            guard let account = visit.owner.viewer.accountPreviewNamespace,
                  let corrected = SeekPreviewFrameKeys(viewer: account, media: media, file: "title", duration: measured)
            else { return }
            title = corrected.primary
        }
        let key = (renderer ? "renderer:" : "") + title
        Self.localFrameCache.store(image: frame, data: data, for: key, time: time)
    }

    /// A missing hosted cue falls back to this viewer's local captures.
    /// Disk reads run off the main actor and may publish only to the original request.
    func show(time: Double) {
        guard time.isFinite, time >= 0 else { clear(); return }
        // A settled provider miss must not restart the same local decode.
        if activeScrubTime == time, pendingLocalReadToken == showToken, pendingLocalReadLease != nil { return }
        // Retire queued I/O even when the newest preview resolves from memory.
        cancelPendingLocalRead()
        guard previewCurrent?() != false, previewWindow?.permits(time) != false else { clear(); return }
        activeScrubTime = time; showToken &+= 1; pendingLocalReadToken = nil; image = nil
        guard let key = scopedFrameKey else {
            previewState = previewStateForRemoteState(); return
        }
        var allowed = previewWindow.map { $0.localBuckets(at: time, seconds: LocalTrickplayFramePolicy.bucketSeconds) }
        let keys = readableFrameKeys(key)
        if displayReadyPreview(at: time, keys: keys, allowed: allowed) { return }
        let covered = displaySavedPreview(at: time)
        let title = !covered && permitsApproximation ? accountFrames : nil
        let titleKeys = title.map { readableFrameKeys($0.keys.primary, alternatives: $0.keys.alternatives, account: true) } ?? []
        if covered {
            // Only this file’s exact two-second bucket can improve on a covering tile.
            guard let bucket = LocalTrickplayFramePolicy.bucketFor(time), allowed?.contains(bucket) != false else { return }
            allowed = bucket..<(bucket + 1)
        } else if let placeholder = Self.localFrameCache.placeholder(for: keys, time: time, allowed: allowed)
            ?? Self.localFrameCache.placeholder(for: titleKeys, time: time, allowed: allowed) {
            image = placeholder; previewState = .ready
        } else if !displayNearbySavedPreview(at: time) {
            previewState = .loading
        }
        // Cache miss: read + decode off the main thread, then assign on the MainActor if still current.
        let token = showToken
        let lease = TrickplayLocalReadLease()
        pendingLocalReadLease = lease
        pendingLocalReadToken = token
        let finish: @MainActor (ScrubImage?) -> Void = { [weak self] resolved in
            guard let self,
                  self.pendingLocalReadLease === lease,
                  TrickplayPreviewReadGate.accepts(
                      requestToken: token,
                      requestMediaKey: key,
                      currentToken: self.showToken,
                      currentMediaKey: self.scopedFrameKey
                  ), self.pendingLocalReadToken == token else { return }
            guard self.previewCurrent?() != false else { self.clear(); return }
            self.pendingLocalReadToken = nil
            self.pendingLocalReadLease = nil
            if let resolved {
                self.hostedFrameToken = nil
                self.savedFrameToken = nil
                self.image = resolved; self.previewState = .ready
            } else if self.image == nil {
                self.previewState = self.previewStateForRemoteState()
            }
        }
        Self.localFrameCache.imageAsync(for: key, time: time, lease: lease, allowed: allowed,
                                        alternatives: Array(keys.dropFirst()), wideRead: wideRead) { [weak self] resolved in
            guard let self, !lease.isCancelled else { return }
            guard resolved == nil, let title, let primary = titleKeys.first, permitsApproximation,
                  previewCurrent?() == true else { finish(resolved); return }
            Self.localFrameCache.imageAsync(for: primary, time: time, lease: lease, allowed: allowed,
                                            alternatives: Array(titleKeys.dropFirst()), wideRead: title.wide,
                                            completion: finish)
        }
    }

    private func readableFrameKeys(_ key: String, alternatives: [String]? = nil, account: Bool = false) -> [String] {
        let keys = [key] + (alternatives ?? alternateFrameKeys)
        #if VORTX_AETHER_ENGINE
        // A renderer can return the nearest keyframe. Keep these apart from
        // precise captures, including after a user adds hidden scenes.
        if let visit, account || visit.edition != nil || visit.localFile != nil,
           permitsApproximation, Self.allowsAetherPreviews {
            return keys + keys.map { "renderer:" + $0 }
        }
        #endif
        return keys
    }

    private func displayReadyPreview(at time: Double, keys: [String], allowed: Range<Int>?) -> Bool {
        if let bucket = LocalTrickplayFramePolicy.bucketFor(time), allowed?.contains(bucket) != false {
            for key in keys {
                if let cached = Self.localFrameCache.exactMemoryImage(for: key, time: time) {
                    image = cached
                    previewState = .ready
                    return true
                }
            }
        }
        return false
    }

    private var scopedFrameKey: String?
    private var alternateFrameKeys: [String] = []
    private var previewWindow: SeekPreviewWindow?
    private var previewCurrent: (@MainActor () -> Bool)?
    private let delayGate = SeekPreviewDebounce()

    /// Approximate frames and renderer stills have no provable cue boundaries.
    private var permitsApproximation: Bool {
        guard let window = previewWindow, let time = activeScrubTime else { return false }
        return !window.hasHiddenScenes && window.permitsCapture(at: time)
    }

    func schedulePreview(time: Double, in window: SeekPreviewWindow, delay: Int,
                         current: @escaping @MainActor () -> Bool, show: @escaping @MainActor () -> Void) {
        guard window.permits(time), current() else { clear(); return }
        // The per-position lease and renderer still belong to the old thumb.
        // Keep only the file-bound sheet transfer across a move.
        resetPosition()
        activeScrubTime = time
        previewWindow = window
        previewCurrent = current
        // The 600 ms TV seek commits independently of the preview delay.
        // Start the cancellable local read now, including on a held press.
        // Only an uncovered, settled position may start a provider request.
        if delay > 0 { self.show(time: time) }
        delayGate.schedule(milliseconds: delay) { [weak self] in
            guard let self, current() else { self?.clear(); return }
            if image == nil { show() }
        }
    }

    /// A callback from the remote or drag gesture captures an older SwiftUI
    /// view. During a body update @State reads on that copy can still describe
    /// the previous press. Validate the visit supplied by this render instead.
    func visibleImage(at time: Double, for current: SeekPreviewVisit?) -> ScrubImage? {
        guard let current, let visit, let anchor = displayDurationAnchor,
              current.owner == visit.owner, current.options == visit.options, current.accountMedia == visit.accountMedia,
              current.edition == visit.edition, current.localFile == visit.localFile, current.isEpisode == visit.isEpisode,
              current.window.sameSceneRules(as: visit.window), current.window.permits(time),
              SeekPreviewWindow.matchesDuration(current.window.duration, anchor: anchor, episode: visit.isEpisode)
        else { return nil }
        return admittedImage(at: time)
    }

    /// Outside a render pass an async completion still needs the live request.
    func visibleImage(at time: Double) -> ScrubImage? {
        guard previewCurrent?() == true else { return nil }
        return admittedImage(at: time)
    }

    private func admittedImage(at time: Double) -> ScrubImage? {
        guard let image, activeScrubTime == time, previewWindow?.permits(time) == true else { return nil }
        if savedFrameToken == showToken && !canReadSavedPreviews { return nil }
        return image
    }

    func clear() {
        stopRequests()
        resetPosition()
    }

    private func resetPosition() {
        delayGate.cancel()
        previewCurrent = nil
        previewWindow = nil
        cancelPendingLocalRead()
        showToken &+= 1; activeScrubTime = nil; pendingLocalReadToken = nil; image = nil; previewState = .hidden
    }

    private func previewStateForRemoteState() -> PreviewState {
        hostedTask == nil && savedPreviewTask == nil ? .unavailable : .loading
    }

    /// The capture queue can decode and sample small tiles before updating the store on the main actor.
    nonisolated static func decodeCapturedFrame(_ data: Data, at time: Double) -> ScrubImage? {
        guard TrickplayTimeline.milliseconds(time) != nil,
              (1...SeekPreviewBudget.frameBytes).contains(data.count) else { return nil }
        guard let decoded = ScrubImage(data: data) else {
            VXProbe.log("tp", "dropping frame at \(Int(time))s: JPEG decode failed")
            return nil
        }
        let kept = TrickplayFrameByteFloor.keepCapture(byteCount: data.count) {
            #if canImport(AppKit)
            decoded.cgImage(forProposedRect: nil, context: nil, hints: nil)
            #else
            decoded.cgImage
            #endif
        }
        VXProbe.log("tp", "frame at \(Int(time))s bytes=\(data.count) kept=\(kept ? "true" : "false")")
        guard kept else { return nil }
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
        let current = captureCurrent
        captureCurrent = nil
        guard current?() == true, let key = scopedFrameKey, captureSource == visit?.owner.source,
              LocalTrickplayFramePolicy.bucketFor(time) != nil,
              captureBudget.admit(bytes: data.count, now: ProcessInfo.processInfo.systemUptime) else { return }
        let capture = durableCaptureWrite(source: captureSource)
        Self.localFrameCache.store(image: decoded, data: data, for: key, time: time, capture: capture)
        storeAccountPicture(decoded, data: data, at: time, renderer: false)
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
        if let visit, visit.owner.source != source || visit.window.duration != seconds {
            captureCurrent = nil
            if visit.owner.source != source || !SeekPreviewWindow.matchesDuration(seconds, anchor: displayDurationAnchor, episode: visit.isEpisode) {
                clear()
                retireHostedPreview()
            }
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
        let interval = captureInterval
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
        guard permitsCommunityUpload, let mediaKey = scopedFrameKey, let set = durableCaptureSet,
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
                  scopedFrameKey == mediaKey, durableCaptureSet?.source == set.source,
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
}

// MARK: - Local frame cache

private enum LocalTrickplayFramePolicy {
    static let bucketSeconds: Double = 2
    static let maxLookbackBuckets = 180        // ~6 min back at 2 s per bucket
    static let maxNearestBuckets = 8100        // ~4.5 h, preserving the full-range nearest fallback
    static let ttl: TimeInterval = 48 * 3600
    static let maxDiskBytes: Int64 = 256 * 1024 * 1024

    static func nearby(target: Int, allowed: Range<Int>) -> [Int] {
        guard allowed.lowerBound >= 0, allowed.count <= Int(2 * SeekPreviewWindow.localRadius / bucketSeconds)
        else { return [] }
        return allowed.sorted { a, b in
            let left = abs(a - target), right = abs(b - target)
            return left == right ? a < b : left < right
        }
    }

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
    let expires: Date
    #if canImport(AppKit)
    let size: CGSize
    #else
    let scale: CGFloat
    let orientation: Int
    #endif

    static func decode(_ data: Data, disk: TrickplayFrameDiskStore, key: String, bucket: Int) -> Self? {
        // A cold read can precede the first write and its cleanup. Loading a tile
        // into memory must not restart its lifetime.
        let file = disk.directory.appendingPathComponent(disk.captureFrameName(mediaKey: key, bucket: bucket))
        guard let written = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else { return nil }
        let expires = written.addingTimeInterval(LocalTrickplayFramePolicy.ttl)
        guard expires > Date(), let decoded = ScrubImage(data: data) else { return nil }
        #if canImport(AppKit)
        guard let image = decoded.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return Self(image: image, expires: expires, size: decoded.size)
        #else
        guard let image = decoded.cgImage else { return nil }
        return Self(image: image, expires: expires, scale: decoded.scale, orientation: decoded.imageOrientation.rawValue)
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
    case decoded(key: String, bucket: Int, frame: LocalTrickplayDecodedFrame)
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
        // A file and the account fallback each index the directory once per mount.
        var wide: [(id: UUID, keys: [String], modified: Date, buckets: [Int: [String]])] = []
    }

    private let state: OSAllocatedUnfairLock<State>
    private let ioQueue = DispatchQueue(label: "com.stremiox.trickplay.localcache", qos: .utility)

    init(directory: URL? = nil) {
        state = OSAllocatedUnfairLock(initialState: State(directory: directory))
    }

    func prepare() {
        ioQueue.async { self.pruneIfNeeded(directory: self.cacheDirectory()) }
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

    /// Keep the file list only until the directory changes. Captures can arrive during a drag.
    /// Match names on the utility queue before opening any scene-approved JPEG.
    private func indexedKeys(_ search: SeekPreviewFrameKeys.WideRead, keys: [String], renderer: Bool,
                             disk: TrickplayFrameDiskStore, lease: TrickplayLocalReadLease) -> [Int: [String]]? {
        let modified = try? FileManager.default.attributesOfItem(atPath: disk.directory.path)[.modificationDate] as? Date
        if let modified, let cache = state.withLock({ $0.wide.first {
            $0.id == search.id && $0.keys == keys && $0.modified == modified
        } }) {
            return cache.buckets
        }
        var present = [Substring: [Int]]()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: disk.directory.path) else { return nil }
        for name in names {
            if lease.isCancelled { return [:] }
            guard name.hasSuffix(".jpg"), let split = name.lastIndex(of: "-"),
                  let bucket = Int(name[name.index(after: split)...].dropLast(4)), bucket >= 0 else { continue }
            present[name[..<split], default: []].append(bucket)
        }
        var buckets = [Int: [String]]()
        func include(_ key: String) {
            for bucket in present[disk.filePrefix(key)[...]] ?? [] {
                buckets[bucket, default: []].append(key)
            }
        }
        if !present.isEmpty {
            // Index the exact and nearby seconds too. An empty two-tier lookup
            // should not try hundreds of files that are known to be absent.
            keys.forEach(include)
            search.forEachKey(cancelled: { lease.isCancelled }) { candidate in
                include(candidate)
                if renderer { include("renderer:" + candidate) }
            }
        }
        guard !lease.isCancelled else { return [:] }
        guard let modified else { return buckets }
        state.withLock { [buckets] state in
            state.wide.removeAll { $0.modified != modified || $0.id == search.id }
            if state.wide.count == 2 { state.wide.removeFirst() }
            state.wide.append((search.id, keys, modified, buckets))
        }
        return buckets
    }

    func read(for key: String, target: Int, resident: LocalTrickplayResidentPlan,
              allowed: Range<Int>?, alternatives: [String], wideRead: SeekPreviewFrameKeys.WideRead? = nil,
              lease: TrickplayLocalReadLease,
              completion: @escaping @Sendable (LocalTrickplayReadResult) -> Void) {
        ioQueue.async {
            guard !lease.isCancelled else { completion(.cancelled); return }
            let diskStore = TrickplayFrameDiskStore(directory: self.cacheDirectory())
            // A real scrub supplies a scene-bounded window of at most 30 two-second
            // buckets. Search it first, nearest first, without ever opening disallowed
            // tiles. An older out-of-window frame cannot shadow a closer later one.
            if let allowed {
                let keys = [key] + alternatives
                let nearby = LocalTrickplayFramePolicy.nearby(target: target, allowed: allowed)
                let indexed = nearby.isEmpty ? nil : wideRead.flatMap {
                    indexedKeys($0, keys: keys, renderer: alternatives.contains("renderer:" + key), disk: diskStore, lease: lease)
                }
                for bucket in nearby {
                    guard !lease.isCancelled else { completion(.cancelled); return }
                    if resident.buckets.contains(bucket) || resident.nearestBucket == bucket {
                        completion(.resident(bucket)); return
                    }
                    let candidates = indexed.map { $0[bucket] ?? [] } ?? keys
                    for candidate in candidates {
                        guard !lease.isCancelled else { completion(.cancelled); return }
                        guard let data = diskStore.data(mediaKey: candidate, bucket: bucket),
                              !lease.isCancelled, let decoded = LocalTrickplayDecodedFrame.decode(data, disk: diskStore, key: candidate, bucket: bucket) else { continue }
                        guard !lease.isCancelled else { completion(.cancelled); return }
                        completion(.decoded(key: candidate, bucket: bucket, frame: decoded)); return
                    }
                }
                completion(.missing)
                return
            }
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
                guard let decoded = LocalTrickplayDecodedFrame.decode(data, disk: diskStore, key: key, bucket: bucket) else { continue }
                guard !lease.isCancelled else { completion(.cancelled); return }
                completion(.decoded(key: key, bucket: bucket, frame: decoded)); return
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
                if preferDisk, let decoded = LocalTrickplayDecodedFrame.decode(hit.data, disk: diskStore, key: key, bucket: hit.bucket) {
                    guard !lease.isCancelled else { completion(.cancelled); return }
                    completion(.decoded(key: key, bucket: hit.bucket, frame: decoded)); return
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
        let expires: Date
        init(_ image: ScrubImage, expires: Date) { self.image = image; self.expires = expires }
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
        case read(key: String, target: Int, lease: TrickplayLocalReadLease, allowed: Range<Int>?, alternatives: [String],
                  wideRead: SeekPreviewFrameKeys.WideRead?, completion: @MainActor (ScrubImage?) -> Void)
        case export(key: String, context: TrickplayCaptureContext, lease: TrickplayLocalReadLease,
                    completion: @MainActor @Sendable (LocalTrickplayDurableExport?) -> Void)
    }
    private var operations: [Operation?] = []
    private var operationHead = 0
    private var operationInFlight = false

    private func memKey(_ key: String, _ bucket: Int) -> NSString { "\(key)#\(bucket)" as NSString }

    private let now: () -> Date

    init(diskWorker: LocalTrickplayDiskWorker = LocalTrickplayDiskWorker(), now: @escaping () -> Date = Date.init) {
        self.now = now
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

    private func insert(_ image: ScrubImage, for key: String, bucket: Int, expires: Date) {
        residentIndex = residentIndex.compactMapValues { buckets in
            let live = buckets.filter { $0.value.value != nil }
            return live.isEmpty ? nil : live
        }
        let frame = ResidentFrame(image, expires: expires)
        memory.setObject(frame, forKey: memKey(key, bucket))
        residentIndex[key, default: [:]][bucket] = WeakResidentFrame(frame)
    }

    private func resident(_ key: String, _ bucket: Int) -> ResidentFrame? {
        guard let frame = memory.object(forKey: memKey(key, bucket)), frame.expires > now() else { return nil }
        return frame
    }

    func exactMemoryImage(for key: String, time: Double) -> ScrubImage? {
        guard let bucket = LocalTrickplayFramePolicy.bucketFor(time) else { return nil }
        return resident(key, bucket)?.image
    }

    func placeholder(for keys: [String], time: Double, allowed: Range<Int>?) -> ScrubImage? {
        guard let key = keys.first, let target = LocalTrickplayFramePolicy.bucketFor(time) else { return nil }
        guard let allowed else {
            return memoryImage(for: key, time: time) ??
                nearestResidentImage(for: key, time: time, maxRadius: syncNearestRadius)
        }
        let residentKeys = keys.filter { residentIndex[$0] != nil }
        guard !residentKeys.isEmpty else { return nil }
        for bucket in LocalTrickplayFramePolicy.nearby(target: target, allowed: allowed) {
            for candidate in residentKeys {
                if let cached = resident(candidate, bucket) { return cached.image }
            }
        }
        return nil
    }

    /// Approximate in-memory placeholder. The disk lookup still checks for a closer at-or-before frame.
    func memoryImage(for key: String, time: Double, allowed: Range<Int>? = nil) -> ScrubImage? {
        guard let target = LocalTrickplayFramePolicy.bucketFor(time) else { return nil }
        let minBucket = max(0, target - LocalTrickplayFramePolicy.maxLookbackBuckets)
        for bucket in stride(from: target, through: minBucket, by: -1) {
            if allowed?.contains(bucket) != false, let cached = resident(key, bucket) { return cached.image }
        }
        return nil
    }

    /// Synchronous bounded warm path. Higher-bucket wins a bidirectional distance tie, as before.
    func nearestResidentImage(for key: String, time: Double, maxRadius: Int, allowed: Range<Int>? = nil,
                              cancellation: TrickplayLocalReadLease? = nil) -> ScrubImage? {
        if cancellation?.isCancelled == true { return nil }
        guard let target = LocalTrickplayFramePolicy.bucketFor(time) else { return nil }
        if allowed?.contains(target) != false, let hit = resident(key, target) { return hit.image }
        var radius = 1
        while radius <= maxRadius {
            if cancellation?.isCancelled == true { return nil }
            if allowed?.contains(target + radius) != false,
               let hit = resident(key, target + radius) { return hit.image }
            let low = target - radius
            if low >= 0, allowed?.contains(low) != false,
               let hit = resident(key, low) { return hit.image }
            radius += 1
        }
        return nil
    }

    var syncNearestRadius: Int { LocalTrickplayFramePolicy.maxLookbackBuckets * 4 }

    private struct ResidentSnapshot {
        let images: [Int: ResidentFrame]
        let plan: LocalTrickplayResidentPlan
    }

    private func residentSnapshot(for key: String, target: Int) -> ResidentSnapshot {
        let minBucket = max(0, target - LocalTrickplayFramePolicy.maxLookbackBuckets)
        var primary: [Int: ResidentFrame] = [:]
        var nearest: (bucket: Int, image: ResidentFrame)?
        for (bucket, reference) in residentIndex[key] ?? [:] {
            guard reference.value != nil,
                  let frame = resident(key, bucket) else { continue }
            if bucket <= target, bucket >= minBucket { primary[bucket] = frame }
            let distance = abs(bucket - target)
            guard distance <= LocalTrickplayFramePolicy.maxNearestBuckets else { continue }
            if let current = nearest {
                let currentDistance = abs(current.bucket - target)
                guard distance < currentDistance || (distance == currentDistance && bucket > current.bucket) else { continue }
            }
            nearest = (bucket, frame)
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
        let lease: TrickplayLocalReadLease
        let snapshot: ResidentSnapshot
        let allowed: Range<Int>?
        let completion: @MainActor (ScrubImage?) -> Void

        init(cache: LocalTrickplayFrameCache, lease: TrickplayLocalReadLease,
             snapshot: ResidentSnapshot, allowed: Range<Int>?, completion: @escaping @MainActor (ScrubImage?) -> Void) {
            self.cache = cache; self.lease = lease
            self.snapshot = snapshot; self.allowed = allowed; self.completion = completion
        }

        func complete(_ result: LocalTrickplayReadResult) {
            guard !lease.isCancelled else { return }
            switch result {
            case .resident(let bucket):
                guard allowed?.contains(bucket) != false, let frame = snapshot.images[bucket],
                      frame.expires > cache.now() else { completion(nil); return }
                completion(frame.image)
            case .decoded(let key, let bucket, let frame):
                guard allowed?.contains(bucket) != false else { completion(nil); return }
                guard frame.expires > cache.now() else { completion(nil); return }
                let image = frame.makeImage()
                guard !lease.isCancelled else { return }
                cache.insert(image, for: key, bucket: bucket, expires: frame.expires)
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
    func imageAsync(for key: String, time: Double, lease: TrickplayLocalReadLease, allowed: Range<Int>? = nil,
                    alternatives: [String] = [], wideRead: SeekPreviewFrameKeys.WideRead? = nil,
                    completion: @escaping @MainActor (ScrubImage?) -> Void) {
        guard let target = LocalTrickplayFramePolicy.bucketFor(time) else { completion(nil); return }
        operations.append(.read(key: key, target: target, lease: lease, allowed: allowed,
                                alternatives: alternatives, wideRead: wideRead, completion: completion))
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
                insert(image, for: key, bucket: bucket, expires: now().addingTimeInterval(LocalTrickplayFramePolicy.ttl))
                diskWorker.store(data: data, for: key, bucket: bucket, time: time, capture: capture) {
                    Task { @MainActor in self.finishOperation() }
                }
                return
            case .read(let key, let target, let lease, let allowed, let alternatives, let wideRead, let completion):
                guard !lease.isCancelled else { continue }
                operationInFlight = true
                let snapshot = residentSnapshot(for: key, target: target)
                let receiver = ReadReceiver(cache: self, lease: lease,
                                            snapshot: snapshot, allowed: allowed, completion: completion)
                diskWorker.read(for: key, target: target, resident: snapshot.plan,
                                allowed: allowed, alternatives: alternatives, wideRead: wideRead, lease: lease) { result in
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
