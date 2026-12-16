import SwiftUI
import UIKit
import os

/// Exact-load opt-in for recovering the opening seconds of a failed local NNTP source.
/// Ordinary stored resumes and requests belonging to an earlier load retain the existing cutoff.
enum TVLocalNNTPShortResumePolicy {
    static func admits(target: Double, duration: Double, ownedTarget: Double?, ownerMatches: Bool) -> Bool {
        guard ownerMatches, ownedTarget == target, target <= 5 else { return false }
        return DeferredResumePolicy.decision(
            targetSeconds: target, observedDurationSeconds: duration, engineDurationSeconds: duration,
            deadlineReached: false, allowShortResume: true) == .seek(to: target)
    }
}
// END TVLocalNNTPShortResumePolicy

@MainActor private enum TVPlaybackIdleTimer {
    static var lease = PlaybackIdleTimerLease<UUID>()

    static func claim(_ owner: UUID) { lease.claim(owner) }
    static func update(_ owner: UUID, preventIdle: Bool) {
        guard lease.owns(owner) else { return }
        UIApplication.shared.isIdleTimerDisabled = preventIdle
    }
    static func release(_ owner: UUID) {
        guard lease.release(owner) else { return }
        UIApplication.shared.isIdleTimerDisabled = false
    }
}

/// Stable, opaque identities for the player's virtual accessibility rows. Async panel refreshes may reorder
/// rows or change their detail text while VoiceOver is focused. Identity therefore uses the panel, semantic
/// label, role, and same-label occurrence, never the mutable detail and never raw provider data in the output.
/// Kept pure so focus retention can be exercised without compiling the full SwiftUI player.
enum TVPlayerAccessibilityRowIdentityPolicy {
    struct Candidate: Equatable {
        let explicitID: String?
        let label: String
        let isHeader: Bool
    }

    static func identities(panelKey: String, rows: [Candidate]) -> [String] {
        var semanticOccurrences: [String: Int] = [:]
        var emittedOccurrences: [String: Int] = [:]
        return rows.map { row in
            let base: String
            if let explicitID = row.explicitID, !explicitID.isEmpty {
                base = explicitID
            } else {
                let semanticKey = "\(panelKey)|\(row.isHeader ? "header" : "row")|\(row.label)"
                let occurrence = semanticOccurrences[semanticKey, default: 0]
                semanticOccurrences[semanticKey] = occurrence + 1
                base = "panel.row.\(opaqueHash(semanticKey)).\(occurrence)"
            }
            let emitted = emittedOccurrences[base, default: 0]
            emittedOccurrences[base] = emitted + 1
            return emitted == 0 ? base : "\(base).duplicate.\(emitted)"
        }
    }

    static func restoredFocusIndex(previousID: String?, identities: [String], fallback: Int) -> Int {
        guard let previousID, let restored = identities.firstIndex(of: previousID) else { return fallback }
        return restored
    }

    /// FNV-1a over a bounded UTF-8 prefix is deterministic and intentionally opaque. This is an identity key,
    /// not a security decision; the bound prevents a provider-controlled label from creating unbounded work.
    private static func opaqueHash(_ value: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8.prefix(1_024) {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}
// END TVPlayerAccessibilityRowIdentityPolicy

/// The direct AVPlayer no-frame path is intentionally a two-engine, one-source check: AVFoundation gets its
/// short opportunity first, then libmpv gets one bounded opportunity on the exact same source. If neither
/// engine produces a frame, this is a source-level failure and the normal hop choke point must run rather than
/// spending the ordinary retry budget reopening the same URL again. Keeping this decision pure makes the
/// generation/identity fence visible to a tiny deterministic harness.
enum TVDirectAVStartRecoveryPolicy {
    enum Decision: Equatable {
        case cancel
        case hop
    }

    static func fallbackTimedOut(
        recoveryRecorded: Bool,
        sourceStillCurrent: Bool,
        fallbackIsLibMPV: Bool,
        firstFrameRendered: Bool
    ) -> Decision {
        guard recoveryRecorded,
              sourceStillCurrent,
              fallbackIsLibMPV,
              !firstFrameRendered else { return .cancel }
        return .hop
    }
}

/// A cold libmpv resume deliberately defers its absolute seek until the first frame because an early absolute
/// seek empties the cache and can wedge video output. For the narrow direct-AV fallback case, a single tiny
/// recovery seek uses the no-cache-hold resume path and can wake an input that has opened
/// but has not started decoding. It is never retried: an unframed source after this nudge is failed over.
enum TVLibMPVStartupNudgePolicy {
    enum Decision: Equatable {
        case cancel
        case nudge
        case hop
    }

    static func decision(
        recoveryRecorded: Bool,
        sourceStillCurrent: Bool,
        firstFrameRendered: Bool,
        nudgeAlreadyIssued: Bool
    ) -> Decision {
        guard recoveryRecorded, sourceStillCurrent, !firstFrameRendered else { return .cancel }
        return nudgeAlreadyIssued ? .hop : .nudge
    }
}

// BEGIN native-debrid recovery switch state machine
/// The provider request is one transaction per current native-debrid mount. A user engine request that lands
/// while it is in flight joins the transaction, so the new player can only be mounted from the accepted fresh
/// URL rather than racing ahead on the stale transport URL.
enum TVNativeDebridRecoveryStateMachine {
    struct State: Equatable {
        struct Completion: Equatable {
            let requestedEngine: Bool?
        }

        private(set) var freshLinkUsed = false
        private(set) var freshLinkInFlight = false
        private(set) var requestedEngine: Bool?
        private(set) var activeRecoveryID: UInt64?
        private var nextRecoveryID: UInt64 = 0

        mutating func beginFreshLink(requestedEngine: Bool? = nil) -> UInt64? {
            guard !freshLinkUsed, !freshLinkInFlight else { return nil }
            nextRecoveryID &+= 1
            freshLinkUsed = true
            freshLinkInFlight = true
            self.requestedEngine = requestedEngine
            activeRecoveryID = nextRecoveryID
            return nextRecoveryID
        }

        /// Returns false when there is no live recovery to join. The latest user request wins while the stale
        /// URL is deliberately kept mounted; no provider call and no player surface swap happens here.
        mutating func joinEngineSwitch(_ engine: Bool) -> Bool {
            guard freshLinkInFlight else { return false }
            requestedEngine = engine
            return true
        }

        /// Consumes the joined engine request exactly once with the accepted fresh URL. A stale or cancelled
        /// task has no authority to finish a later transaction after the source state has been reset.
        mutating func finishFreshLink(ownedBy recoveryID: UInt64) -> Completion? {
            guard freshLinkInFlight, activeRecoveryID == recoveryID else { return nil }
            freshLinkInFlight = false
            activeRecoveryID = nil
            defer { requestedEngine = nil }
            return Completion(requestedEngine: requestedEngine)
        }

        /// Cancellation and stale ownership failures make the provider retryable again. The exact owner check
        /// is essential: an old request may complete after an episode/source reset but cannot retire that new
        /// mount's transaction.
        @discardableResult
        mutating func retireFreshLink(ownedBy recoveryID: UInt64) -> Bool {
            guard freshLinkInFlight, activeRecoveryID == recoveryID else { return false }
            freshLinkUsed = false
            freshLinkInFlight = false
            requestedEngine = nil
            activeRecoveryID = nil
            return true
        }

        mutating func reset() {
            freshLinkUsed = false
            freshLinkInFlight = false
            requestedEngine = nil
            activeRecoveryID = nil
        }
    }
}
// END native-debrid recovery switch state machine

/// Full-screen libmpv player for tvOS. All remote input is handled at the UIKit level by a focusable
/// `RemoteCatcher` (pressesBegan), and the control bar / options panel are driven by plain state with
/// no SwiftUI focus, because SwiftUI `@FocusState` is unreliable inside a full-screen cover on tvOS.
/// Shares the MPVKit core with the iOS app.
struct TVPlayerView: View {
    private struct DirectAVNoFrameRecovery: Equatable {
        let url: URL
        let episodeGeneration: Int
        let sourceGeneration: Int
        let resumeGeneration: Int
        let attemptID: String
        let mpvLoadToken: PlayerLoadToken?
    }
    private struct AVToMPVHandoff: Equatable {
        let url: URL
        let episodeGeneration: Int
        let sourceGeneration: Int
        let resumeGeneration: Int
        let attemptID: String
    }
    let url: URL
    let title: String
    var meta: PlaybackMeta? = nil          // when set, resume + record watch progress to the library
    var episodes: [CoreVideo] = []             // series' launch episodes (empty for movies) → Next/Prev/list
    var seriesInventoryAuthority: AppleCWSeriesInventory.Authority = .launch
    var sourceHint: String? = nil              // quality signature of the launching stream (source continuity)
    var torrent: Bool = false                  // stream rides the embedded torrent engine (gets warm-up patience)
    var bingeGroup: String? = nil              // the launching stream's release-group tag, for sticky auto-next
    var headers: [String: String]? = nil       // HTTP headers the stream's add-on requires (proxyHeaders)
    var forceMPV: Bool = false                 // last-resort escape hatch: skip AVPlayer routing, mount libmpv directly
    var shareCaptions: NetworkShareCaptions? = nil
    var initialEnginePreference: PlayerEngineRouter.Override? = nil
    var isTrailer: Bool = false                // FIX I: a trailer clip, not a content stream → never fail over to engine streams
    var trailerYouTubeID: String? = nil        // #95: the trailer's YouTube id, so a dead in-app trailer is handed to the YouTube app before "Trailer unavailable"
    var audioSidecarURL: URL? = nil            // yt-direct adaptive pair: external audio mpv mounts with the video-only url (forces libmpv)
    var debridRef: DebridPlaybackRef? = nil    // native-debrid provenance of the launching link, for CW reresolve of an expired link
    var initialSourceStream: CoreStream? = nil // exact launch row, including a raw torrent's proven fileIdx
    var initialSourceAddon: String? = nil
    var initialSourceInstallation: String? = nil
    var initialEnginePlayerVideoId: String? = nil   // confirmed exact series binding from the presenter
    /// Account-confirmed debrid-cache snapshot captured at launch, so the cached-advance / binge / failover
    /// re-rank (`rankedCandidates` / `best` / `bestCachedResolution`) sees the same cache awareness the source
    /// list ranked with (Beta 26 A2). Default empty keeps every other construction site compiling unchanged.
    var debridProviders: DebridProviderSnapshot? = nil
    private var debridCachedHashes: Set<String> { debridProviders?.hashes ?? [] }
    /// True when the LAUNCH source was an explicit user choice (a tapped source-list row / quality pick),
    /// false for an auto-pick (Watch Now / a Continue-Watching resume). An explicit pick is HONORED on a
    /// start-timeout: retry the SAME source in place with a longer first-buffer grace rather than silently
    /// hopping to a different, often lower-quality, source. Only the auto path may auto-hop.
    var startedFromExplicitPick: Bool = false
    /// True when this launch is a Continue-Watching resume: play the exact stored source first, but hop to a
    /// fresh source on a HARD load failure (a stale debrid link) instead of dead-ending like a manual pick.
    var startedFromResume: Bool = false
    var startedPreparedUpNext: Bool = false
    var initialPreparedChoice: SeriesSourceSticky.Snapshot? = nil
    /// "Play from start" (backlog E): start at 0:00 regardless of any saved resume position. Skips the
    /// engine/account resume lookup below and pins resumeSeconds to 0, leaving the stored resume untouched.
    var startFromZero: Bool = false
    /// An explicit start position in seconds (the Trakt "Resume from <time>" chip). Skips the engine/account
    /// resume lookup exactly as `startFromZero` does and seeks here instead, leaving the stored resume point
    /// untouched. The engine records its own position from here on, so VortX stays the sole authority.
    var startAtSeconds: Double? = nil
    var trackerResume: AcceptedTrackerResume? = nil
    /// Publishes only a media identity that reached the first-frame commit point. The detail page uses it to
    /// return to the episode actually watched while engine Continue Watching persistence catches up.
    var playbackQueueToken: PlaybackTitleQueue.Token? = nil
    var onPlaybackIdentityCommitted: (PlaybackMeta) -> Void = { _ in }
    var liveNavigation: LiveChannelNavigation? = nil
    var ownsLivePresentation: () -> Bool = { false }
    var downloadedPlayback: AppleDownloadedPlayback? = nil
    var onDownloadedAdvance: ((AppleDownloadedPlayback) -> Void)? = nil
    var onClose: () -> Void = {}           // dismiss the dedicated player window

    /// The pinned source for this title (#15), so in-player failover, auto-next, and preload keep using the
    /// user's pinned provider/quality across episodes - and still hop off it if it dies.
    private var sourcePin: ResolvedPin? {
        // Use the LIVE episode meta (curMeta), falling back to the launch prop before it is set. For a
        // series both carry the same show libraryId, but curMeta is the canonical source of truth across
        // auto-next transitions. Read fresh at each failover/auto-next/preload, so a new pin is honoured.
        guard let m = curMeta ?? meta else { return nil }
        return SourcePinStore.shared.effectivePin(SourcePinContext(metaId: m.libraryId, isSeries: m.type == "series"))
    }

    /// The key a remembered manual source pick is stored and looked up under (`SeriesSourceSticky`). It is the
    /// SAME identity `sourcePin` above uses - `libraryId`, the SHOW's id, which every episode of a series shares
    /// (the per-episode identity is `videoId`, which would give a "sticky" that reset every episode and defeat
    /// the whole point). Read live off `curMeta` so it tracks the episode auto-next moved to, exactly like the
    /// pin. Series only: the durable per-show memory is what the binge loop needs, and keying movies here would
    /// spend the store's per-profile cap on titles that never get a next episode.
    private var seriesStickyKey: String? {
        guard let m = curMeta ?? meta, m.type == "series" else { return nil }
        return m.libraryId
    }

    /// The remembered manual pick for this show, in the shape `StreamRanking.best` / `rankedCandidates` take.
    private var seriesSticky: (addon: String?, bingeGroup: String?)? {
        seriesStickyKey.flatMap { SeriesSourceSticky.preference(for: $0) }
    }
    @State private var manualSourceToRemember: (addon: String?, bingeGroup: String?)?
    @State private var observedAudioLanguage: String?
    @State private var metadataRetry = PlayerMetadataRetry<PlayerLoadToken>()
    @State private var episodeOrder = AppleEpisodeNavigationOrder<CoreVideo>()
    @State private var pendingAutomaticAudioLanguage: String?
    @State private var incomingEpisodeChoice: SeriesSourceSticky.Snapshot?
    @State private var incomingAudioInventory = BingeAudioInventoryAdmission<PlayerLoadToken>()
    @State private var incomingAudioInventoryWaitTask: Task<Void, Never>?
    @State private var languageRejectedEpisodeID: String?
    @State private var languageRejectedStreams: Set<String> = []
    @State private var resumeAfterLanguageRetry = false

    private var continuityChoice: SeriesSourceSticky.Snapshot? {
        seriesStickyKey.map { SeriesSourceSticky.currentSnapshot(for: $0) }
    }

    private func rememberSeriesAudio(_ language: String, explicit: Bool) {
        guard !leftPlayback, playbackMutationTarget.stillOwnsCurrentContext(core: core),
              let key = seriesStickyKey, let language = BingeAudioContinuityPolicy.canonical(language),
              explicit || (observedAudioLanguage == nil && incomingEpisodeChoice == nil) else { return }
        observedAudioLanguage = language
        let old = continuityChoice
        SeriesSourceSticky.recordAudio(seriesKey: key, language: language)
        if old != continuityChoice {
            invalidateNextEpisodePreparation(reason: "selected audio changed")
            if explicit, let choice = continuityChoice { restartEpisodeResolutionForAudioChoice(choice) }
        }
        DiagnosticsLog.log("binge", "accepted continuity audio=\(language) manualAudio=\(explicit)")
    }

    private func restartEpisodeResolutionForAudioChoice(_ choice: SeriesSourceSticky.Snapshot) {
        let target = pendingAdvance?.meta.videoId
        incomingEpisodeChoice = choice
        guard let target else { return }
        invalidateEpisodeResolution()
        episodeSwitchGeneration &+= 1
        sourceResolutionTask?.cancel()
        sourceResolutionTask = nil
        sourceSwitchGeneration &+= 1
        resumeRetryGeneration &+= 1
        if pendingAdvance?.issued == true {
            resumeAfterLanguageRetry = resumeAfterLanguageRetry || !isPaused
            coordinator.player?.pause()
            coordinator.player?.invalidateLoadToken()
            loadTimeout?.cancel()
            recoveryDeadline?.cancel(); recoveryDeadline = nil
            hasStartedPlaying = false
            uncommittedIdentityBlocked = true
        }
        pendingAdvance = nil
        supersededAdvance = nil
        DiagnosticsLog.log("binge", "audio choice restarted exact episode=\(VXProbeRedaction.identityToken(target))")
        guard let episode = allEpisodes.first(where: { $0.id == target }) else {
            loadErrorMsg = "Couldn't reload this episode with your selected audio language. Choose it again from Episodes."
            presentTerminalLoadFailure()
            return
        }
        play(episode: episode, origin: .languageRecovery)
    }

    private func rememberAcceptedSeriesChoice() {
        guard let key = seriesStickyKey else { return }
        if let choice = manualSourceToRemember, currentPickWasExplicit {
            SeriesSourceSticky.record(seriesKey: key, addon: choice.addon, bingeGroup: choice.bingeGroup,
                                      resolution: curHint.flatMap(StreamRanking.knownResolution))
            manualSourceToRemember = nil
            invalidateNextEpisodePreparation(reason: "accepted manual source")
        }
        rememberWatchedSourceClass(seriesKey: key)
        refreshTracks()
        if !appliedAutoTracks, !audioTracks.isEmpty {
            appliedAutoTracks = true
            autoSelectTracks()
        }
        if let selected = audioTracks.first(where: { $0.selected && $0.isSelectable }),
           pendingAutomaticAudioLanguage == nil || TrackSelector.matches(selected.lang, pendingAutomaticAudioLanguage ?? "") {
            rememberSeriesAudio(selected.lang, explicit: false)
        }
    }

    /// The owner's source-class rule: remember whether the episode that just rendered plays peer to peer, so the
    /// next automatic binge pick keeps a non-P2P series off raw torrents. A downloaded file says nothing about it.
    private var mountedOrigin: (addon: String, installation: String)? {
        guard isEpisodePlaybackContext, seriesStickyKey != nil, downloadedPlayback == nil,
              let profile = ProfileStore.shared.activeID?.uuidString else { return nil }
        let ref = pendingAdvance == nil ? curDebridRef : pendingAdvance?.debridRef
        return WatchedRelease.mountedOrigin(
            stream: currentStream, url: curURL, resolvedHash: ref?.infoHash ?? currentTorrentHash,
            groups: mountedSourceEvidence, profile: profile, selectedInstallation: mountedInstallation
        )
    }

    // A superseded load may need restoration between panel refresh and first frame.
    // Only its attribution can use retained rows. Source selection still uses the live panel.
    private var mountedSourceEvidence: [CoreStreamSourceGroup] {
        guard let meta = pendingAdvance?.meta ?? curMeta,
              let panel = isolatedEpisodeSources[meta.videoId] else { return currentSourceGroups }
        guard panel.titleID == meta.libraryId, isolatedEpisodeSourceOwner?.isCurrent == true else { return [] }
        return panel.evidence
    }

    private var ownsWatchedRelease: Bool {
        guard let key = seriesStickyKey, let origin = mountedOrigin, seriesItemAnchored || decodedQualityGateApplies else { return false }
        let choice = SeriesSourceSticky.currentSnapshot(for: key)
        guard origin.installation == choice.installation, currentStream?.behaviorHints?.bingeGroup == choice.bingeGroup,
              choice.bingeGroup?.isEmpty == false else { return false }
        return EpisodeSourceOwner(core: core, account: account).watchedRelease(choice) != nil
    }

    private func rememberWatchedSourceClass(seriesKey key: String) {
        guard downloadedPlayback == nil else { return }
        let origin = mountedOrigin
        if let origin { mountedInstallation = origin.installation }
        seriesItemAnchored = origin != nil
        let observed = SeriesSourceSticky.watchedClass(
            isTorrent: currentStream?.isTorrent == true, debridResolved: curDebridRef != nil,
            servedByTorrentEngine: currentTorrentHash != nil
        )
        let summary = coordinator.player?.mediaSummary()
        let decoded = EpisodicAssetSanityPolicy.decodedFloor(
            width: summary?.width ?? 0, height: summary?.height ?? 0
        )
        let stream = currentStream
        // The decoded picture is what was watched. The label caps an automatic floor, so the release on screen
        // stays admissible next episode, and seeds a first anchor of unknown size.
        let label = stream.flatMap { StreamRanking.knownResolution(StreamRanking.signature($0)) }
        let file = stream.map(StreamRanking.episodeFile)
        guard SeriesSourceSticky.recordWatchedClass(
            seriesKey: key, watchedClass: observed, explicit: currentPickWasExplicit,
            decodedResolution: decoded, labelResolution: label, addon: origin?.addon,
            bingeGroup: stream?.behaviorHints?.bingeGroup, installation: origin?.installation ?? "",
            displayedHeight: summary?.height, sourceGrade: file?.grade?.rawValue,
            releaseTeamKey: file?.teamKey, numberedFileKey: file?.numberedFileKey
        ) else { return }
        if incomingEpisodeChoice != nil { incomingEpisodeChoice = SeriesSourceSticky.currentSnapshot(for: key) }
        invalidateNextEpisodePreparation(reason: "watched source class changed")
        DiagnosticsLog.log("binge", "accepted continuity class=\(observed.rawValue) manualSource=\(currentPickWasExplicit)")
    }

    private func admitIncomingEpisodeAudio(loadToken: PlayerLoadToken) -> Bool {
        if let pending = pendingAdvance {
            guard pending.loadToken == loadToken else { return false }
            guard !pending.terminal else { return false }
        } else if !decodedQualityGateApplies {
            return true
        }
        guard !currentPickWasExplicit else { return true }
        guard !leftPlayback, playbackMutationTarget.stillOwnsCurrentContext(core: core),
              coordinator.player?.activeLoadToken == loadToken else { return false }
        guard let choice = incomingEpisodeChoice, SeriesSourceSticky.admits(choice),
              choice.installation == mountedInstallation,
              let desired = EpisodeSourceOwner(core: core, account: account).watchedRelease(choice)?.language else {
            coordinator.player?.pause()
            coordinator.player?.invalidateLoadToken()
            loadErrorMsg = "Your source choice changed. Choose a source to continue."
            presentTerminalLoadFailure()
            return false
        }
        let tracks = coordinator.player?.tracks(ofType: "audio").filter(\.isSelectable) ?? []
        if incomingAudioInventory.owner != loadToken {
            incomingAudioInventoryWaitTask?.cancel(); incomingAudioInventoryWaitTask = nil
        }
        let admission = AppleTrackRecoveryPolicy.admissionAudio(
            desired: desired, tracks: tracks, pending: pendingAudioReapply,
            issuedID: issuedAudio?.currentID(owner: loadToken, tracks: tracks))
        let decision = incomingAudioInventory.evaluate(
            owner: loadToken, languages: admission.waitingForMix ? [] : tracks.map(\.lang), desired: desired,
            now: ProcessInfo.processInfo.systemUptime
        )
        if decision == .waiting {
            if incomingAudioInventoryWaitTask == nil {
                DiagnosticsLog.log("binge", "audio inventory pending; holding exact episode admission")
                incomingAudioInventoryWaitTask = Task { @MainActor in
                    do { try await Task.sleep(for: .seconds(BingeAudioInventoryAdmission<PlayerLoadToken>.observationGraceSeconds)) }
                    catch { return }
                    guard !Task.isCancelled, incomingAudioInventory.owner == loadToken,
                          coordinator.player?.activeLoadToken == loadToken,
                          pendingAdvance == nil || pendingAdvance?.loadToken == loadToken else { return }
                    incomingAudioInventoryWaitTask = nil
                    recheckParkedAssetAfterTelemetry(loadToken: loadToken)
                }
            }
            return false
        }
        incomingAudioInventoryWaitTask?.cancel(); incomingAudioInventoryWaitTask = nil
        if decision == .accepted {
            if let id = admission.restoredID {
                issuedAudio = .init(owner: loadToken, track: tracks.first { $0.id == id })
                pendingAudioReapply = nil
            }
            if let id = admission.id {
                coordinator.player?.setAudioTrack(id)
                guard coordinator.player?.activeLoadToken == loadToken else { return false }
            }
            return true
        }
        let newlyRejected = currentStream.map { languageRejectedStreams.insert($0.id).inserted } ?? false
        let automaticRetry = BadSourceAutoRetrySetting.isEnabled()
        let retry = automaticRetry && BingeAudioContinuityPolicy.shouldRetry(
            newlyRejected: newlyRejected, rejectedCount: languageRejectedStreams.count)
        DiagnosticsLog.log("binge", "audio inventory rejected target=\(VXProbeRedaction.identityToken(pendingAdvance?.meta.videoId ?? curMeta?.videoId ?? "")) desired=\(desired) reason=\(decision) rejected=\(languageRejectedStreams.count) retry=\(retry)")
        resumeAfterLanguageRetry = resumeAfterLanguageRetry || !isPaused
        coordinator.player?.pause()
        coordinator.player?.invalidateLoadToken()
        loadTimeout?.cancel()
        recoveryDeadline?.cancel(); recoveryDeadline = nil
        hasStartedPlaying = false
        guard let pending = pendingAdvance else {
            loadErrorMsg = "This source is missing your selected audio. Choose another source."
            presentTerminalLoadFailure()
            return false
        }
        pendingAdvance?.terminal = true
        uncommittedIdentityBlocked = true
        invalidateNextEpisodePreparation(reason: "next episode audio mismatch")
        if retry, let episode = allEpisodes.first(where: { $0.id == pending.meta.videoId }) {
            play(episode: episode, retryingAudio: true)
            return false
        }
        loadErrorMsg = automaticRetry
            ? "No source with your selected audio language could be played. Choose another source or audio language."
            : "This source is missing your selected audio. Choose another source."
        presentTerminalLoadFailure()
        return false
    }

    @EnvironmentObject private var account: StremioAccount
    /// Read freely but observed narrowly (`PlayerEngineChanges`): observing the whole bridge rebuilt this screen
    /// on every engine event, which made the controls slow to appear on pause.
    private var core: CoreBridge { CoreBridge.shared }
    @StateObject private var engineChanges = PlayerEngineChanges()
    @ReducedMotion private var accessibilityReduceMotion
    /// Episode-scoped auxiliary contributors owned by the player's preload generation. They are separate from
    /// the covered detail page so preparing E2 never mutates the E1 rows behind the player.
    @StateObject private var preloadTorboxSearch = TorBoxSearchSource()
    @StateObject private var preloadSourceIndex = SourceIndexServeSource()
    @StateObject private var preloadMediaServers = MediaServerSource()
    @State private var markedWatched = false   // mark the engine watched once, near end of playback
    @State private var autoAddedThisPlayback = false   // D8/D9: the ~60s auto-add + watch-ping fires once per playback
    @AppStorage("stremiox.autoAddLibrary") private var autoAddLibrary = true   // "Auto-add watched to Library" (default ON)
    @AppStorage("stremiox.playerVolume") private var playerVolume = 100.0   // "Default volume" (D5): level a new playback starts at, SAME key as iOS/Mac
    @StateObject private var coordinator = MPVMetalPlayerView.Coordinator()
    @State private var buffering = true
    @State private var isPaused = false
    /// Identifies this player's hold on progress-only sync uploads (held while playing, see VortXSyncManager).
    @State private var progressUploadHoldToken = UUID()
    @State private var currentTime = 0.0
    @State private var duration = 0.0
    @State private var completionEvidence = PlaybackCompletionEvidence<PlayerLoadToken>()
    @State private var bufferedTime = 0.0       // buffered-ahead edge (seconds) for the YouTube-style grey scrubber band
    @State private var videoWidth = 0           // metadata line: encoded width (resolution is by WIDTH, so 2.40:1 4K is not mislabeled 1440p)
    @State private var videoHeight = 0          // metadata line: encoded height
    @State private var audioCodec = ""          // metadata line: active audio codec (e.g. "eac3")
    @State private var audioChannels = 0        // metadata line: produced remux channels when known
    @State private var isHDR = false            // metadata line: HDR/DV detected (sig-peak > 1)
    @State private var resumeSeconds: Double? = nil   // nil until fetched; applied once duration known
    @State private var isSeekable = true
    @State private var abandonedResumeRecovery: DeferredResumeSeekReconciliationPolicy.OwnedAbandonment<PlayerLoadToken>?
    @State private var pendingResumeSurfaceTransfer: DeferredResumeSeekReconciliationPolicy.SurfaceTransfer<PlayerLoadToken>?
    @State private var retiredResumePersistenceFloor: DeferredResumeSeekReconciliationPolicy.RetiredPersistenceFloor?
    // Set when a resume seek was SUPPRESSED because the forward-only DV remux is mounted (maybeResume):
    // playback restarts at 0, and progress saves below this floor are skipped so the viewer's real resume
    // point is not regressed by the replay. Cleared once playback passes the floor or on the next title.
    @State private var suppressedResumeFloor: Double? = nil
    // A libmpv resume seek stashed by maybeResume and applied at the first-frame commit instead of immediately.
    // A pre-first-frame absolute seek on a cold libmpv pipeline arms mpv's cache-emptying hold and wedges video
    // output (blank screen + frozen timer); deferring it until the first frame has rendered makes it land as an
    // ordinary warm-pipeline scrub, which is proven to render. Cleared at every fresh mount / teardown so it can
    // never leak onto the wrong mount.
    @State private var pendingLibmpvResumeSeek: Double? = nil
    /// One bounded no-cache-hold nudge for the direct-AV fallback's cold libmpv resume only. Reset for every
    /// new source/episode and at first frame; it must never become a periodic seek loop.
    @State private var libmpvStartupNudgeIssued = false
    @State private var trackerAttempt = TrackerResumeAttempt<PlayerLoadToken>()
    @State private var appliedResume = false
    @State private var pendingAetherSeekProgressOwner: PlayerLoadToken?
    @State private var aetherProgressOwner: PlayerLoadToken?
    @State private var lastSaved = -1.0               // last position persisted (throttle)
    @State private var showInfo = true
    @State private var captionTransportHeight: CGFloat = 0
    @State private var hideTask: Task<Void, Never>?
    @State private var hideDeadline: Date = .distantFuture   // controls auto-hide once now passes this
    @State private var audioTracks: [MPVTrack] = []
    @State private var subtitleTracks: [MPVTrack] = []
    @State private var appliedAutoTracks = false       // auto-select audio/subtitle once per load
    // External subtitles from the account's subtitle add-ons (e.g. OpenSubtitles), listed in the
    // subtitles panel next to the file's embedded tracks. Picking one sub-adds it into mpv, after
    // which it lives in the normal track list; addedSubURLs hides its add-on row.
    @State private var addonSubs: [AddonSubtitle] = []
    @State private var addedSubURLs: Set<String> = []
    @State private var mountedForcedFiles = PlayerAutomaticCaptionChoice.MountedFiles()
    @State private var subtitleLoadingURL: String?     // an add-on subtitle is downloading (shows Loading… in its row)
    @State private var subtitleAlignmentPresentation: SubtitleAlignmentPresentationRequest?
    @State private var addonSubtitlePreparationTask: Task<Void, Never>?
    @State private var subtitlePresentationEpoch = UUID()
    @State private var infuseCaptionRequest: InfuseCaptionPicker.Request?
    @State private var externalRouteGeneration = UUID()
    @State private var infuseCaption: InfuseSelectedCaption?
    @State private var infusePreviewTracks = InfusePreviewTracks()
    @State private var addonSubsKey = ""               // type:videoId the fetched list belongs to
    private struct AddonSubtitleFetchOwner: Equatable {
        let player: ObjectIdentifier
        let load: PlayerLoadToken
        let target: PlaybackMutationTarget
        let credential: CredentialScopeRegistry.Capture
        let applicationEpoch: UUID
        let query: SubtitleAddonService.QueryIdentity
    }
    @State private var addonSubsOwner: AddonSubtitleFetchOwner?
    @State private var automaticCaptionRequest = UUID()
    @State private var addonSubsLoadLifetime: SubtitlePoolClient.ContributionLoad?
    @State private var addonSubsRequests = SubtitleAddonService.DiscoveryState()
    @State private var addonSubsResolution = SubtitleAddonService.ResolutionState()

    // One-shot latch for the ADD-ON subtitle auto-select fallback (fires when the container has no track in
    // the preferred language chain but an add-on does). Reset wherever appliedAutoTracks resets, so a source
    // hop / episode switch / reload re-evaluates cleanly; latched after one attempt so a failed or declined
    // auto-load never loops.
    @State private var autoAddonSubTried = false
    // Set on ANY manual subtitle choice this load (panel Off / embedded / add-on / community row). Hard-stops
    // every later ASYNC auto-select re-application, so a list that lands after a manual pick never overrides it.
    // Reset wherever autoAddonSubTried resets.
    @State private var userPickedSubtitle = false
    @State private var seriesSubtitleHold = SeriesSubtitleLoadHold<PlayerLoadToken>()
    // One-shot latch: the tmdb->tt resolve for the add-on/pooled query id has been kicked off this load. Reset
    // wherever autoAddonSubTried resets, so a reload / stall-recovery can retry a failed resolve exactly once.
    @State private var addonSubsResolveTried = false

    // Community-subtitle system (pooled subs P2, sync offset P3, embedded upload P4). All fail-soft + gated.
    @State private var pooledSubs: [SubtitlePoolClient.PooledSubtitle] = []
    @State private var subtitlePoolRequests = SubtitlePoolClient.RequestOwnership()
    @State private var addedPooledIDs: Set<Int> = []
    @State private var embeddedUploadDone = false
    @State private var embeddedContributionTask: Task<Void, Never>?
    @State private var embeddedContributionLoad: SubtitlePoolClient.ContributionLoad?
    @State private var langContributeDone = false      // the container language-index contribute ran once this session
    @State private var offsetCaptureTask: Task<Void, Never>?
    /// Stable local subtitle-timing identity. This is independent from the richer community fingerprint below.
    @State private var subtitleTimingScope: SubtitleTimingScope?
    @State private var subtitleTimingGeneration = 0
    /// Subtitle timing (design section 7): the state machine, the saved hand timings and their player effects.
    /// "Automatic subtitle timing" and the remote community gate are read at every subtitle event. The quiet
    /// candidate check (design S4) only marks subtitles that fit and writes local diagnostic lines.
    @StateObject private var subtitleTiming = SubtitleTimingCoordinator(
        settingOn: SubtitleTimingGates.settingOn, communityGate: SubtitleTimingGates.communityOpen,
        candidates: SubtitleCandidateCheck(diagnose: SubtitleTimingGates.diagnose))
    /// The automatic attempt the player runs for the timing coordinator, so the next pick can cancel it.
    @State private var subtitleTimingAttemptRequest: UInt64?
    /// The line picker's search, typed on the system keyboard: Apple TV has no search box to focus (design S3).
    @State private var lineSearchEntry: RemoteCatcher.TextEntry?
    @State private var subFingerprint: String?
    @State private var subFingerprintKey = ""
    @State private var showOptions = false             // options panel (audio / subtitles / aspect / episodes)
    @State private var panelKind: PanelKind = .audio   // which list the options panel shows
    /// The language drilled into from the subtitle list (its canonical key), so the `.subtitleLanguage`
    /// panel lists every sub in that language across embedded + add-on + community sources.
    @State private var subtitleLanguageCode: String? = nil
    /// Session audio-language filter for the IN-PLAYER source panel (iOS parity, #204); nil = Auto, which
    /// falls back to the persisted profile preference.
    @State private var sessionAudioLanguages: [String]? = nil
    @State private var audioDelayRevision: UInt64 = 0
    @State private var subtitleLookRevision = 0
    @AppStorage(SubtitleStyle.Key.font) private var subFont = SubtitleStyle.defaultFont
    @AppStorage(SubtitleStyle.Key.size) private var subSize = SubtitleStyle.defaultSize
    @AppStorage(SubtitleStyle.Key.sizeScale) private var subSizeScale = 1.0
    @AppStorage(SubtitleStyle.Key.color) private var subColor = SubtitleStyle.defaultColor
    @AppStorage(SubtitleStyle.Key.brightness) private var subBrightness = SubtitleStyle.defaultBrightness
    @AppStorage(SubtitleStyle.Key.background) private var subBackground = SubtitleStyle.defaultBackground
    @State private var optionRow = 0                   // highlighted row in the options panel
    // Skip-segment editor (tvOS): the inline iOS/Mac editor bar is unavailable here, so the editor
    // lives in its own focus-driven options panel. State is tvOS-local; submission reuses SkipDBClient
    // (keyless to skip.vortx.tv, plus skipdb.tv / custom when keyed), exactly like the iOS path. The
    // editor is offered for any tt####### title (the same gate the iOS control-bar button uses).
    @State private var skipEditType: SkipDBSubmitView.SegmentType = .intro
    @State private var skipEditStart: Double = 0       // segment start, seconds; Left/Right adjust, Select = playhead
    @State private var skipEditEnd: Double = 30        // segment end, seconds
    @State private var skipEditSubmitting = false
    @State private var skipEditor: SkipDBClient.Editor?
    @State private var skipEditorIntroEndMs: Int?
    @State private var skipEditReport: SkipDBClient.Report?
    @State private var skipEditSubmittedKeys: Set<String> = []   // imdb:S:E:type already submitted this session
    // Time-row adjust acceleration, mirroring the scrubber's press-repeat ramp (10s → 75s on a hold).
    @State private var skipEditStep = 10.0
    @State private var skipEditLastAdjustAt = 0.0
    @State private var skipEditLastDir = 0   // last adjust direction; a reversal resets the ramp so it does not overshoot
    // Cached so the player body does not rebuild a string and rescan skip spans on
    // every playhead tick (audit #1): updated only when their inputs change.
    @State private var metadataPills: [PlaybackMetadataPill] = []
    @State private var currentSkip: SkipSegment?
    // Same caching contract as metadataPills above, for the three control-bar gates that were the most
    // expensive thing in the player's body: two full walks of every loaded stream (URL parse per stream,
    // 3315 of them in the field log) and a synchronous mpv chapter fetch, all re-run on every pass.
    @State private var altSourceCount = 0        // playable streams loaded for this title / episode
    @State private var sourceRanking = TVPlayerSourceRanking()
    @State private var rankingFocus = TVPlayerSourceRanking.Focus()
    @State private var chapterCount = 0          // embedded chapters, refreshed with the skip segments
    @State private var skipPillDismissedSegment: SkipSegment?   // dismissed span; re-armed on actual exit or a different full countdown key
    @State private var autoSkipCountdown = AutoSkipCountdownState()
    // The UIKit remote catcher owns physical focus, while this flag mirrors which virtual skip-pill action
    // VoiceOver/Switch Control (or Left/Right + Select) has selected. The X action must remain reachable
    // without allowing a center press to accidentally trigger the primary Skip action.
    @State private var skipPillFocusedCancel = false
    /// Cumulative seek amount shown in a brief pill while seeking with the chrome HIDDEN (Netflix-style
    /// L/R seek that doesn't reveal the control bar). nil = no pill. Cleared after a short delay.
    @State private var hiddenSeekDelta: Double?
    @State private var hiddenSeekTask: Task<Void, Never>?
    // The open panel's rows, computed ONCE per open/refresh. The rows used to be a
    // computed property read by the panel body, which re-rendered ~4x a second with
    // the clock; for Sources that meant re-ranking a thousand-plus streams on the
    // main thread per frame, freezing the whole player (the "remote stopped
    // responding / sources came up a minute later" reports).
    @State private var panelRows: [OptionRow] = []
    @State private var loadFailed = false              // playback couldn't start
    @State private var loadErrorMsg = ""
    /// CW-resume only: set once we've waited for a freshly-loaded source after the stored link failed, so the
    /// wait-and-hop runs at most once per playback (TVPlayerView is fresh per playback, so it starts false).
    @State private var awaitedFreshSources = false
    @State private var hasStartedPlaying = false
    @State private var firstFrameCover = PlayerFirstFrameCoverPolicy<PlayerLoadToken>()
    /// Wall-clock uptime of the genuine first-frame event (set only alongside the true `hasStartedPlaying =
    /// true` transition below, never at the "foreground re-mount was not issued, restore the playing state"
    /// sites - those never actually stopped presentation, so resetting this there would wrongly reopen the
    /// trickplay settle window). Nil until the first real frame of this playback has rendered. Drives
    /// `TrickplayPresentationReadinessPolicy` so a capture cannot land in the startup window the report ties
    /// to a drop burst (report item 8).
    @State private var firstFrameRenderedAt: TimeInterval?
    /// A per-playback token for external-sync sessions. TVPlayerView is fresh per playback, so a rewatch of
    /// the same title carries a new token and scrobbles again; the same-title recovery reloads (switchStream
    /// hop, AVPlayer->libmpv demote, retry) keep it unchanged so the coordinator's once-latches survive and a
    /// completion recorded before the reload is never re-sent as a duplicate history record.
    @State private var playbackSessionID = UUID().uuidString
    @State private var appliedVolume = false   // D5: the persisted default-volume apply runs once per load (re-armed on source switch/reload)
    @State private var appliedSize = false     // the persisted aspect-ratio pick applies once per load, mirroring iOS PlayerScreen
    @AppStorage("stremiox.videoSize") private var videoSize = "original"   // same key iOS uses; re-applied on every load
    // #76: AVPlayer could not open this stream (item status .failed); fell back to libmpv for it in place.
    // Flipping this re-renders `playerSurface` from AVPlayer to the mpv surface on the SAME TVPlayerView,
    // so the heavyweight forceMPV window rebuild is no longer needed for the common AVPlayer load failure.
    @State private var avEngineFailed = false
    /// AetherEngine failed for this playback and handed the source to libmpv (`demoteAetherToMPV`). One way.
    @State private var aetherEngineFailed = false
    /// Whether this playback mounts AetherEngine, LATCHED once at start like `engineLatch`, so a RemoteConfig
    /// refresh or a failed engine load can't swap the surface mid-play; only `demoteAetherToMPV` leaves it.
    @State private var aetherLatch: Bool?
    /// The engine routing decision, LATCHED once per playback (seeded in onAppear), mirroring
    /// PlayerScreen.engineLatch. `useAVPlayerEngine` is read by `playerSurface` on every SwiftUI body pass
    /// (4-9x/sec during playback), and re-running the full route each render (regex + UserDefaults +
    /// RemoteConfig reads + two log lines) flooded the exported diagnostic log with hundreds of identical
    /// [dv] route lines and cost main-thread time under 4K memory pressure (#76 b163 stutter). Every new
    /// stream mints a new PlaybackRequest that rebuilds this view via `.id(req.id)`, resetting the latch.
    @State private var engineLatch: Bool?
    /// User-invoked mid-title engine override (P3, #76). nil = automatic (the latch/route decides); true =
    /// the viewer forced AVPlayer; false = the viewer forced libmpv. Set by `switchPlayerEngine`, it supersedes
    /// the latch so `playerSurface` re-renders the other engine on the SAME view. `avEngineFailed` still wins
    /// over a manual AVPlayer pick (a failed manual switch falls back to libmpv, no loop), and a fresh
    /// PlaybackRequest resets it via `.id(req.id)` like the latch.
    @State private var manualEngineAVPlayer: Bool?
    /// A user engine switch constructs a new surface. A fresh native-debrid URL must be available to that
    /// surface immediately, rather than mounting the immutable launch URL and correcting it later.
    @State private var engineSurfaceURLOverride: URL?
    @State private var engineSurfaceHeadersOverride: [String: String]?
    @State private var engineSurfaceUsesActiveTuple = false
    /// Source-timeline origin handed to a newly mounted AVPlayer surface. nil means the initial account resume
    /// is still unresolved; a manual engine swap replaces it with the live position before the host is built.
    @State private var avSurfaceResumeOrigin: Double?
    // Timestamp of the last engine switch / demote. A KVO .failed queued on the main thread from the outgoing
    // AVPlayer can land AFTER the surface swap; within a short grace window (and once the AV engine is no
    // longer mounted) endFileError swallows it so it never cancels the fresh mpv load's watchdog or burns the
    // retry budget. iOS port of PlayerScreen.avDemotedAt.
    @State private var engineSwitchedAt: Date?
    // ENGINE OF ORIGIN for that grace window (W2-A item 3a). `endFileError` is a SHARED channel: the AVPlayer
    // engine emits on it and so does libmpv, so "the AV engine is no longer mounted" alone cannot tell the
    // outgoing engine's stale error from the INCOMING engine's own honest, fast failure - and swallowing the
    // latter silently costs the whole post-demote timeout before anything recovers. The demote captures the
    // dismounted AVPlayer's load token here (PlayerLoadToken is UUID-backed, so it can never collide with the
    // mpv load that follows); the swallow then applies only to that exact load. Untagged events keep the old
    // behaviour: an event we cannot attribute is still assumed to be the outgoing engine's, which is the
    // fail-open direction (the grace exists because a stale KVO .failed used to burn the fresh load's budget).
    @State private var demotedEngineLoadToken: PlayerLoadToken?
    // An explicit in-session subtitle pick captured before an engine switch (#76, mandated check 8), re-applied
    // on the new engine's first trackList instead of the preference-derived auto pick. Consumed in
    // autoSelectTracks; only read while userPickedSubtitle is true. Mirror of PlayerScreen.
    @State private var pendingSubtitleReapply: SubtitleChoice?
    // Automatic same-title recovery is allowed to carry the currently selected audio semantically. Unlike a
    // preference, this is one mount-to-mount intent and must never leak into a manual title or episode change.
    @State private var pendingAudioReapply: PlayerRecoveryAudioChoice?
    @State private var issuedAudio: AppleTrackRecoveryPolicy.IssuedAudio<PlayerLoadToken>?
    /// Transport intent belongs to a replacement mount, not to a particular engine.  A surface hand-off can
    /// construct a new controller that defaults to playing before its first property callback, so bind the
    /// intent to the accepted load token and apply it only when that exact load has rendered.
    private struct PendingTransportIntent {
        var paused: Bool
        let episodeGeneration: Int
        let sourceGeneration: Int
        var loadToken: PlayerLoadToken?
    }
    @State private var pendingTransportIntent: PendingTransportIntent?
    // A brief, transient note explaining WHY the engine fell back (e.g. AVPlayer cannot demux DV-in-MKV),
    // so the silent demote the owner reported becomes an actionable explanation. Auto-clears after a few s.
    @State private var engineNote: String?
    @State private var engineNoteTask: Task<Void, Never>?
    // AVPlayer-only START watchdog: AVPlayer can mount, show the chrome, and silently never produce a
    // playable frame (no item error, no timePos tick). The real fix is in AVPlayerEngineController
    // (automaticallyWaitsToMinimizeStalling = false + explicit play() + the [.initial,.new] status race fix),
    // so a working stream now starts within a second or two; this watchdog is only the SAFETY NET for a
    // genuinely stuck stream. A working AVPlayer stream produces its first frame within a second or two, so a
    // no-frame mount is dead weight, not slow-buffering: 5s is long enough to clear a real start yet short
    // enough that the SILENT in-place demote to libmpv (which just tone-maps a DV link to HDR10) plays the SAME
    // source in about 5s instead of stalling 12s on dead chrome. It routes to the SAME libmpv fallback the
    // .failed case uses. AVPlayer-only: libmpv torrents warm up far longer under the 30s loadTimeout budget.
    @State private var avStartWatchdog: Task<Void, Never>?
    // 10s (was 5s, then 20s). A cold-debrid Dolby Vision remux needs ~8-15s
    // to open the mount + run find_stream_info + write its first fragment before AVPlayer shows a frame; the
    // 5s watchdog fired mid-open and CANCELLED the remux before the Profile-7 -> 8.1 RPU converter ever ran
    // (Apple TV device log: mount at 06.851s, classify at 15.129s, converted=0 bytes=0), so every DV file on
    // Apple TV fell back to HDR10. 20s over-covered the remux but left a genuinely dead mount stalling too long;
    // 10s (b165) is the deliberate middle ground: past the 5s mid-open cancel, yet a fast-fail to libmpv, while
    // the 30s loadTimeout + AVPlayer .failed path stay as backstops for a genuinely dead mount.
    private let avStartWatchdogSeconds: Double = 10
    // libmpv resume START watchdog (safety net for the deferred resume seek). maybeResume defers a cold
    // pre-first-frame libmpv resume seek to the first-frame commit; if that first frame never arrives (a
    // genuinely slow or dead source, not the cold-seek wedge the deferral removes) nothing else recovers a
    // libmpv resume - avStartWatchdog is AVPlayer-only and the mid-play stall watchdog needs hasStartedPlaying,
    // which never flips here. This bounds it: reload the SAME source from 0 with a progress floor + a note.
    @State private var libmpvResumeWatchdog: Task<Void, Never>?
    private let libmpvResumeWatchdogSeconds: Double = 12
    // Remux-only start headroom (b170). Once the local HLS master survives AVFoundation's variant filter (the
    // -1002 fix in VortXRemuxHLSServer: a range-unlabeled lifeboat variant now always survives), a real first
    // frame is classify (3.8-8.2s observed) + the startup-segment publish + fetch/decode, so the flat 10s
    // clips a healthy DV remux mount. ONLY the remux lane waits this long; a non-remux AVPlayer no-frame still
    // demotes on the short deadline, and the .failed instant-demote path is untouched (a real "Cannot Open"
    // still bails in ~1s). NO LONGER a demote wall: the remux watchdog is PROGRESS-AWARE (see
    // startAVStartWatchdog), so this is now only the point past which it starts logging hold decisions.
    private let avRemuxStartWatchdogSeconds: Double = 20
    // External-engine remux attachment is asynchronous: first the Mac control request opens the session, then
    // the client waits for classify/init signalling. Cover both real transport budgets plus scheduling margin
    // so the surface cannot demote a healthy mount before its own bounded startup work completes. Once mounted,
    // the normal progress-aware stall policy takes over.
    private let avRemuxAttachWatchdogSeconds = AppleAVStartWatchdogPolicy.remoteAttachTimeout(
        controlResourceTimeout: VortXExternalEngine.controlResourceTimeoutSeconds,
        signallingTimeout: VortXRemoteRemuxMount.signallingTimeoutSeconds)
    // Progress-aware remux demote thresholds (the 0.3.13 field fix: a heavy 4K DV title that was still
    // steadily downloading produced its first frame AFTER a fixed 20s wall, so the watchdog demoted a
    // perfectly healthy true-DV session to HDR10 + PCM). Demote only on a TRUE stall: NOTHING moved (no new
    // muxed bytes, no new segment, no classify/init flip) for avRemuxStallDemoteSeconds; a slowly-but-surely
    // producing mount is left alone up to a generous hard ceiling that bounds the spinner for the pathological
    // "always trickling yet never framing" mount. A genuinely dead source is still caught FASTER than the old
    // wall in most cases: the remux fails its open/read within its own 10s rw_timeout (+1 warm retry) and the
    // HLS 404 -> AVPlayer .failed path demotes in ~1s, independent of this watchdog.
    private let avRemuxStallDemoteSeconds: Double = 15
    private let avRemuxStartHardCeilingSeconds: Double = 120
    /// Post-demote start budget for the libmpv leg (W2-A item 3b). A demote disarms the fast progress-aware
    /// watchdog by construction (`startAVStartWatchdog` early-returns once `avEngineFailed` is set), so the ONLY
    /// owner of the mpv re-load used to be the plain 30s `startLoadTimeout` timer: 15s of stall plus 30s of mpv
    /// on the very same URL before any code marked the source dead and hopped. 12s is the same order as the
    /// stall window that just expired and is safe to shorten because it is not a wall: `handleStartTimeout`
    /// EXTENDS by 20s whenever the buffered edge has advanced since it armed, so an mpv leg that is genuinely
    /// pulling bytes keeps its long budget and only a second silent leg on the same dead URL pays the 12s.
    private let avPostDemoteStartTimeoutSeconds: Double = 12
    /// A direct AVPlayer mount that never frames has already consumed its short native budget. libmpv still
    /// gets a meaningful chance for an engine/container-only incompatibility, but the second engine cannot be
    /// allowed to spend the normal 30s plus retry loop on the exact same dead signed link.
    private let directAVFallbackMPVStartTimeoutSeconds: Double = 20
    /// When the AVPlayer start watchdog was armed for the current mount; drives the [dv] time-to-first-frame
    /// line when the timePos handler disarms it. Cleared (one-shot) by that handler.
    @State private var avWatchdogArmedAt: Date?
    @State private var loadTimeout: Task<Void, Never>?
    @State private var playbackDeadlineClock = PlaybackActiveTimeClock()
    @State private var recoveryPauseOwner: PlayerLoadToken?
    @State private var recoveryPauseIntent = false
    @State private var recoveryPauseTarget: Double = 0
    @State private var engineSurfaceTransfer: AppleEngineSurfaceTransfer<
        PlayerLoadToken, DeferredResumeSeekReconciliationPolicy.SurfaceContext
    >?
    @State private var playbackIdleTimerOwner = UUID()
    @State private var autoRetryCount = 0              // bounded auto-recovery attempts before the error overlay
    @State private var reconnecting = false            // showing the "Reconnecting…" auto-retry state
    @State private var autoRetryTask: Task<Void, Never>?
    private let maxAutoRetries = 2                     // transient source hiccups recover; a dead link still falls through fast
    private let autoRetryBackoff = 1.2                 // seconds between auto-retries
    // Auto-failover: when a source spends its retry / stall / warm-up budget, hop to the
    // best-ranked UNTRIED source instead of dropping the viewer at the error overlay.
    @State private var exhaustedURLs: Set<URL> = []    // sources already given up on for this video
    @State private var sourceHops = 0                  // automatic source switches so far for this video
    @State private var refinding = false               // a terminal-failure "Re-find sources" is in flight
    @State private var episodeRefindAttempt: UUID?
    @State private var refindTask: Task<Void, Never>? = nil   // bounded settle-then-retry after a re-find
    @State private var emptySourceRecoveryTask: Task<Void, Never>?
    @State private var emptySourceRecoveryOwner: EmptySourceRecoveryOwner<PlayerLoadToken>?
    @State private var triedYouTubeAppRescue = false   // #95: the YouTube-app trailer hand-off fires at most once per playback
    private let maxSourceHops = 4                      // a fully-dead title still errors out, just later
    // Whether the CURRENTLY loading source was explicitly chosen by the user (seeded from
    // `startedFromExplicitPick`, updated on every in-player source/quality pick and auto-hop). An explicit
    // pick is retried in place on a start-timeout instead of hopping to a different, lower-quality source.
    @State private var currentPickWasExplicit = false
    /// The playing item reached its first frame and anchored the series (`rememberWatchedSourceClass`).
    @State private var seriesItemAnchored = false
    @State private var mountedInstallation: String?
    @State private var recoveringWatchedRelease = false
    /// True while the INITIAL source is a Continue-Watching resume (see startedFromResume). Cleared once the
    /// player switches to any other source, so only the first stored-link attempt gets resume-hop treatment.
    @State private var currentPlaybackIsResume = false
    /// One automatic quality replacement per episode, including any language retry of that advance.
    @State private var qualityFloorHopUsed = false
    /// True once this player has switched in place to another episode (prepared, end-of-episode, Next or the
    /// episode list). The player starts outside the binge, so a fresh start never meets the decoded floor.
    @State private var currentEpisodeIsInPlayerAdvance = false
    /// A refused raw-torrent preparation held through an early Next's cold resolve (`RefusedTorrentRetention`).
    @State private var heldRefusedTorrent: RefusedTorrentRetention.Hold?
    /// Compatibility receipt for the former Continue-Watching-only recovery path. The real gate is now the
    /// joinable `nativeDebridFreshLinkRecovery` transaction, which applies to every native-debrid mount.
    @State private var resumeSourceReresolved = false
    /// Exactly one same-source provider refresh is permitted for the current native-debrid mount. While its
    /// fresh URL is in flight, an engine switch joins rather than mounting the known-stale URL.
    @State private var nativeDebridFreshLinkRecovery = TVNativeDebridRecoveryStateMachine.State()
    /// When the app was last suspended while this player stayed mounted, so the foreground hook knows HOW LONG
    /// it was away. Nothing on-device can tell a live debrid link from an expired one, and re-minting a healthy
    /// one would cost the viewer a reload for nothing, so the suspension length is the only honest gate.
    @State private var suspendedAt: Date?
    /// The play head at that same moment. A backgrounded player keeps its audio running, so a position that
    /// MOVED across the suspension proves the mount survived it - the only cheap, honest evidence that a
    /// revalidation would cost the viewer a reload for nothing. nil (no stamp) is "in doubt": revalidate.
    @State private var suspendedTimePos: Double?
    /// A suspension shorter than this leaves the mount alone: the stored debrid link is almost certainly still
    /// valid and today's recovery ladder covers the rare miss. Past it the link has plausibly expired, and
    /// re-minting here saves the ~18s stall-watchdog wait that used to precede it (diag-21).
    private let mountRevalidationSuspensionSeconds: TimeInterval = 60
    /// How far the play head must have moved across a suspension to count as "it kept playing".
    private let healthyForegroundProgressSeconds: Double = 1
    /// True once this foreground has already booked its one delayed loopback re-check, so a foreground can
    /// never queue more than one (no busy loop). Cleared on every foreground entry.
    @State private var foregroundMountRecheckArmed = false
    @State private var foregroundMountRevalidation = ForegroundMountRevalidation<PlayerLoadToken>()
    /// How long the delayed re-check waits. `VortxNativeServer` clears `publishedPort` on background and only
    /// restarts at scenePhase `.active`, which lands AFTER `willEnterForeground`, so at revalidation time
    /// `StremioServer.base` still names the dead port and the heal below can prove nothing. One re-check past
    /// the restart is what makes the heal reachable at all.
    private let foregroundMountRecheckDelay: TimeInterval = 2.0
    /// The load the mid-play failure handler has already claimed. `PlayerLoadToken` changes on every (re)load,
    /// so recording it makes a SECOND mid-play error on the same mount inert while a genuinely new mount can
    /// still fail - the once-per-load latch that keeps the handler from ping-ponging with the stall watchdog.
    @State private var midPlayFailureOwner: PlayerLoadToken?
    /// Mid-play recoveries handed to the ladder on THIS mount. Deliberately NOT cleared by the first frame:
    /// `autoRetryCount` and `recoveryDeadline` are, so a source that frames for a tick and re-dies replenished
    /// every budget it had just spent and looped at roughly a reload a second, forever (a truncated file, or a
    /// debrid link that 403s after the first range). Cleared only where the mount genuinely changes: a manual
    /// source pick, and a successful hop to a DIFFERENT source.
    @State private var midPlayRecoveryCount = 0
    /// After this many mid-play recoveries on one mount, the source itself is the problem: stop re-loading it
    /// and hop, which is bounded by `sourceHops` and ends on the error overlay.
    private let maxMidPlayRecoveries = 3
    /// PROVENANCE of the value currently in `resumeSeconds`: true only while it is the LIVE PLAY HEAD carried
    /// across a mid-play recovery (`handleMidPlayFailure`, and the hop it spawns), rather than a stored resume
    /// offset from the library. `maybeResume` reads it to skip the near-end guard, which exists to stop a FRESH
    /// play of a nearly-finished title from starting in the credits - a rule that turns a source dying eight
    /// seconds from the end into a restart of the whole episode. One-shot: `maybeResume` clears it as it
    /// consumes the value, and any freshly issued source switch clears it too, so it can never make a stored
    /// near-end offset seek.
    @State private var resumeIsMidPlayRecovery = false
    // First-buffer grace for a big 4K remux on slow debrid: a start-timeout that fires while bytes are
    // still arriving (the demuxer-cache edge advanced since the watchdog armed) extends the wait rather
    // than declaring the source dead. Bounded by the extension count and the overall recovery deadline.
    @State private var lastBufferedAtWatchdog = -1.0
    @State private var bufferGraceUsed = 0
    private let maxBufferGraceExtensions = 3           // up to ~3×20s extra on top of the 30s watchdog, deadline-capped
    /// EVIDENCE, not a control: true only while the demote about to run followed POSITIVE dead-input proof
    /// (`MountProgress.inputProvablyDead` at the start-watchdog branch), as opposed to a renderer-only failure
    /// (AVFoundation cannot demux a source libmpv handles). Only that first case earns the shortened
    /// `avPostDemoteStartTimeoutSeconds` budget; #76 says a healthy-source renderer demote MUST keep the full 30s,
    /// because libmpv legitimately needs more than 12s to first-frame a cold 4K DV url. Set immediately before
    /// the demote call and consumed (cleared) as the first statement of `demoteAVPlayerToMPV`, so it can never
    /// leak into an unrelated later demote.
    @State private var demoteFollowedDeadInput = false
    /// Present only while the direct-AVPlayer -> libmpv one-source fallback is in flight. It carries the exact
    /// URL plus episode/source generations so an old timer can never consume the hop budget for a replacement
    /// source or a pending episode.
    @State private var directAVNoFrameRecovery: DirectAVNoFrameRecovery?
    /// The replacement surface remains absent until the retiring AV/remux producer has acknowledged unwind.
    @State private var avToMPVHandoff: AVToMPVHandoff?
    @State private var avToMPVHandoffBlocked = false
    @State private var avToMPVHandoffTask: Task<Void, Never>?
    // Overall wall-clock cap on PRE-START recovery. The per-budget counters (30s load timeout x
    // retries, 2 torrent warm-ups, 4 source hops, stall reloads) are independent, so on a fully
    // dead title they could chain into minutes of spinner before the error overlay. This single
    // deadline spans the whole attempt (started once on the first load, persists across hops) and
    // gives up after maxRecoverySeconds regardless of which budget is live.
    @State private var recoveryDeadline: Task<Void, Never>?
    private let maxRecoverySeconds: Double = 150
    @State private var skipSegments: [SkipSegment] = []   // resolved skip spans (chapters + crowd timestamps)
    @State private var chapterFractions: [Double] = []    // chapter boundary positions (0...1) for scrubber ticks
    @State private var upNextSuppressed = false           // user chose Watch Credits: hide band + don't auto-advance this episode
    @State private var upNextWantsCredits = false         // which band button is focused (false = Play Now, true = Watch Credits)
    // Sleep timer (parity with iOS/Mac): pause playback after a set time, or stop at the end of the current
    // episode. Transport input never cancels it; only picking "Off" (or a genuine dismiss) does.
    @State private var sleepMinutes: Int? = nil           // nil = off (unless sleepAtEpisodeEnd)
    @State private var sleepAtEpisodeEnd = false          // stop at episode end instead of auto-advancing
    @State private var sleepTask: Task<Void, Never>? = nil
    @AppStorage("stremiox.seekStep") private var seekStep = "10"   // skip step in seconds ("10"/"15"/"30"), shared with iOS
    /// What the label beside the progress bar shows (Total, Time left or Ends at) and whether the bar shows the
    /// time of day. Device-local keys shared with iPhone, iPad, Mac, Android and the web (PlayerTimeLabel.swift).
    @AppStorage(PlayerTimeLabelCore.Keys.timeLabelMode) private var timeLabelModeRaw = PlayerTimeLabelCore.defaultMode.rawValue
    @AppStorage(PlayerTimeLabelCore.Keys.showClock) private var showPlayerClock = PlayerTimeLabelCore.defaultShowClock
    @State private var autoSkipDelaySeconds = AutoSkipSettings.delaySeconds()
    private var seekStepSeconds: Double { Double(seekStep) ?? 10 }
    @State private var apiSkipCandidates: [SegmentCandidate] = []   // crowd-sourced spans for the current title
    @State private var skipFetchOwner: SkipLookupRequestOwner<PlayerLoadToken>?
    @State private var skipFetchAttempt: UUID?
    @State private var skipFetchContentIdentity = ""
    @State private var skipLookupRefreshing = false
    @State private var skipFetchTask: Task<Void, Never>?
    // Current episode (changes when switching via Next/Prev/Episodes or auto-advance). Seeded from
    // the passed url/title/meta in onAppear so the first load is unchanged.
    @State private var delayedLiveMount: LiveProgrammePlayback.Mount?
    @State private var liveSeekPending = false
    @State private var curURL: URL?
    @State private var curHeaders: [String: String]?   // the playing stream's required HTTP headers
    @State private var curTitle: String = ""
    @State private var curMeta: PlaybackMeta?
    /// Session ownership is fixed at presentation. Player callbacks must not re-route writes through
    /// whichever profile is selected after the player has already started.
    @State private var playbackMutationTarget = PlaybackMutationTarget.capture(core: CoreBridge.shared)
    @State private var pictureInPicturePickerSuspended: PlayerLoadToken?
    // The episode id the engine Player is ACTUALLY loaded for. Progress attribution (the engine's TimeChanged)
    // keys on the engine Player's own stream request, so writing progress while this disagrees with `curMeta`
    // lands it on the wrong episode. Seeded at launch to the launch episode (the detail page loaded the engine
    // Player for it); re-pointed on every binge advance the moment the engine re-point succeeds, cleared to nil
    // when a re-point could not be confirmed. The periodic tick + exit flush gate on `== curMeta?.videoId`, so a
    // missed re-point degrades to "no engine write" (the correct-identity account write still lands and
    // syncLibraryNow pulls it) instead of a wrong-episode write that clobbers it on mtime.
    @State private var enginePlayerVideoId: String?
    @State private var engineAttributionInitialized = false
    @State private var curDebridRef: DebridPlaybackRef?
    @State private var curSourceStream: CoreStream?
    @State private var sourceSwitchGeneration = 0
    @State private var sourceResolutionTask: Task<Void, Never>?
    @State private var resumeRetryGeneration = 0
    @State private var episodeSwitchGeneration = 0
    /// Retains only the newest manual Next/Previous request while direct-resume metadata is still becoming
    /// an accepted episode inventory. The pure policy fences it to this exact playback before consuming it.
    @State private var pendingManualEpisodeNavigation: AppleManualEpisodeNavigationIntent?
    // UNIFIED CURRENT-EPISODE IDENTITY (binge-desync fix, publish-at-first-frame). A binge advance used to
    // publish `curMeta`/`curTitle` OPTIMISTICALLY at advance start, before the new stream produced a frame,
    // so an advance interrupted across a background boundary stranded the five episode pointers on THREE
    // different episodes (label E18, playing file E17, Back target E15). Now an advance parks everything it
    // wants to publish here, and the ONE commit point is the incoming file's FIRST FRAME (timePos handler):
    // display identity (curMeta/curTitle), the engine attribution gate (enginePlayerVideoId, re-pointed at
    // engine-load time, only OPENS when curMeta catches up), and the LastStreamStore record all move
    // together, so no surface can ever name an episode the player is not actually rendering. The loading
    // chrome runs off this being non-nil. `issued` flips when the incoming load is actually handed to the
    // player, so OUTGOING-file ticks during the resolve window are never mistaken for the incoming
    // episode's first frame; `url` is what a foreground reconcile re-issues if the load died suspended.
    private struct PendingEpisodeAdvance {
        let meta: PlaybackMeta
        let title: String
        var generation: Int
        var debridRef: DebridPlaybackRef? = nil
        var url: URL? = nil
        var issued = false
        var loadToken: PlayerLoadToken? = nil
        var terminal = false
        var deferredDuration: Double? = nil
        var deferredTrackList = false
        var subtitleTimingScope: SubtitleTimingScope? = nil
    }
    /// A same-token AVPlayer replacement changes item generation without recreating this SwiftUI view. Its
    /// first-frame deadline therefore needs both identities, or a retired replacement task could hop a later
    /// source/episode that happens to share the outer player view.
    private struct AVPostReplacementFirstFrameDeadlineOwner {
        let loadToken: PlayerLoadToken
        let itemGeneration: UInt64
    }
    private struct EpisodeSourceSnapshot {
        let url: URL?
        let headers: [String: String]?
        let stream: CoreStream?
        let debridRef: DebridPlaybackRef?
        let hint: String?
        let binge: String?
        let isTorrent: Bool
        let isLive: Bool
        let engineVideoID: String?
        let engineAddonBase: String?
        let resumeSeconds: Double?
    }
    private struct SupersededEpisodeAdvance {
        var pending: PendingEpisodeAdvance
        let source: EpisodeSourceSnapshot
    }
    @State private var pendingAdvance: PendingEpisodeAdvance?
    @State private var supersededAdvance: SupersededEpisodeAdvance?
    @State private var committedLoadToken: PlayerLoadToken?
    @State private var episodeResolutionTask: Task<Void, Never>?
    @State private var episodeResolutionDeadlineTask: Task<Void, Never>?
    @State private var episodeResolutionOwner: EpisodeResolutionOwner?
    @State private var episodeResolutionAdmitted = false
    @State private var failedEpisodeResolutionTarget: CoreVideo?
    private static let episodeResolutionDeadlineSeconds = EpisodeResolutionBudget.maximumDuration
    // Bounded terminal (EOF) fallback (diag-22). When the EOF handler cannot advance or exit because the
    // requested next target is still resolving (`.persistOutgoingCompletionOnly` / `.markSupersededTerminal`),
    // it arms this deadline instead of trusting an unbounded external resolve - a dead TorBox otherwise froze
    // S7E1 ~15 min on its final frame. `eofFrozenAtTerminal` also un-blinds the stall watchdog, which stands
    // down while mpv reports paused-for-cache (mapped to `buffering`) on that final frame. On expiry - or when
    // the watchdog sees the frame frozen at pos ~= duration - the session advances (if the next load already
    // took, via loadIntoPlayer) or clean-exits, exactly like the last-episode finish path. Retired on any real
    // new load (`loadIntoPlayer`) or exit (`leavePlayback`). An exact pending resolver delegates to its
    // shared source+NNTP+fallback budget; this separate20s escape applies only without that bounded owner.
    @State private var eofFrozenAtTerminal = false
    @State private var terminalAdvanceDeadlineTask: Task<Void, Never>?
    private static let terminalAdvanceDeadlineSeconds: Double = 20
    /// EOF while the viewer has paused is a completion, not permission to begin the next episode.  The
    /// completion still persists immediately; an explicit later Play releases this one-shot boundary advance.
    @State private var pendingBoundaryAdvanceAfterPlay = false
    @State private var uncommittedIdentityBlocked = false
    /// The one add-on fallback of the load that opened a prepared final URL.
    @State private var nextVideo = NextVideoPreloader(maxAge: PreparedTransportPolicy.maxAge)
    @State private var finalTransportFallback = PreparedTransportFallback<PlayerLoadToken>()
    @State private var persistenceBlockedForExit = false
    private var hasUncommittedIssuedMedia: Bool {
        uncommittedIdentityBlocked
            || pendingAdvance?.issued == true
            || supersededAdvance?.pending.issued == true
    }
    // Next-episode preparation: settle, rank, and warm the source before the transition. The one live player
    // still mounts and decodes it at admission.
    @State private var preloaded: PreloadedEpisode?
    /// What the libmpv prefetch handoff armed for the next episode, frozen until the advance opens it. Apple TV
    /// arms only when the remote switch turns it on (BingePrefetchConfig: baked off for tvOS memory).
    @State private var bingePrefetchArm: BingePrefetchArmRecord?
    @State private var preloadedSourceOwner: EpisodeSourceOwner?
    @State private var preloadPolicy = NextEpisodePreloadPolicy()
    @State private var preloadTask: Task<Void, Never>?
    @State private var preloadTorrentLease: NextEpisodeTorrentPreparationLease?
    @State private var preloadGeneration = 0
    @State private var switchingEpisode = false        // re-entrancy guard: a rapid double Next / Up-Next-Select must not launch two overlapping episode resolves (mirrors iOS goToEpisode)
    @State private var terminalFinalityRefreshTarget: AppleCWTerminalRefreshTarget?
    @State private var terminalFinalityRefreshGeneration: Int?
    @State private var terminalFinalityRefreshTask: Task<Void, Never>?
    /// Continue Watching can seed a direct-resume series with only the local/current-season rows. Keep a
    /// separate request-owned refresh so manual Next can gain a later episode without waiting for EOF.
    @State private var directResumeInventoryRefreshTarget: AppleCWTerminalRefreshTarget?
    @State private var directResumeInventoryRefreshGeneration: Int?
    @State private var directResumeInventoryRefreshTask: Task<Void, Never>?
    /// Set only while this player owns a direct-resume authoritative inventory request. A provisional launch
    /// list is not, by itself, permission to defer a boundary button press.
    @State private var directResumeInventoryRefreshPending = false
    @State private var episodeInventoryUnavailable = false
    @State private var authoritativeSeriesEpisodes: (id: String, type: String, rows: [CoreVideo])?
    @State private var terminalRewindGate = AppleCWTerminalProgressGate()
    // "Still watching?" idle guard: after a long unattended stretch (no remote input for `idleWatchTimeout`,
    // or `idleAutoAdvanceLimit` back-to-back auto-advances with zero input) pause and ask, so a binge does
    // not run all night. ANY press / swipe re-arms it, so an attended session never trips. Mirrors PlayerScreen.
    @State private var stillWatching = false             // the modal is up (playback paused, awaiting Continue / Stop)
    // Settings toggle (#200): default ON = current behavior. Off disables BOTH triggers below; playback then
    // runs uninterrupted (no idle pause, auto-advance proceeds without asking). SAME key PlayerScreen binds.
    @AppStorage("vortx.stillWatchingPrompt") private var stillWatchingPromptEnabled = true
    // How many back-to-back auto-advances (zero remote input between them) before the binge guard asks
    // "Still watching?". User-configurable in Settings; clamped to >= 1 at the comparison so a stray 0 can
    // never disable the guard silently (the toggle above is the off switch).
    @AppStorage("vortx.stillWatchingAfterEpisodes") private var stillWatchingAfterEpisodes = 4
    @State private var stillWatchingWantsStop = false    // remote focus: false = Continue (default), true = Stop
    @State private var idleDeadline: Date = .distantFuture   // wall-clock idle deadline; pushed forward on every press
    @State private var consecutiveAutoAdvances = 0        // back-to-back auto-advances with no interaction between them
    @State private var stillWatchingPendingAdvance = false  // roll to the next episode when Continue is chosen at a binge boundary
    @State private var pendingStillWatchingQueue = false
    @State private var pendingDownloadedAdvance: AppleDownloadedPlayback?
    @State private var downloadedBoundaryConsumed = false
    @State private var downloadedAdvanceEOF: (owner: PlayerLoadToken, mountGeneration: UInt64)?
    @State private var downloadMountAdmitted = false
    @State private var downloadHandoffProgressFlushed = false
    @State private var downloadedSuccessor: AppleDownloadedPlayback?
    @State private var downloadProfileID: UUID?
    private static let idleWatchTimeout: TimeInterval = 4 * 60 * 60   // 4h of no interaction -> "Still watching?"
    /// How long the control bar stays up after the last remote press. Every press re-arms it, so this is
    /// only the wait once the viewer stops; Menu hides the bar at once. The same wait on every device.
    private static let controlsAutoHideSeconds: TimeInterval = 3
    private static let idleAutoAdvanceLimit = 4                       // 4 back-to-back auto-advances, zero input -> same
    @State private var leftPlayback = false             // set the instant leavePlayback() runs, so a pending EOF backfill never resurrects a stopped player
    @State private var warmedID: String?               // next episode whose source was pre-warmed
    @State private var warmNextTask: Task<Void, Never>?
    @State private var curHint: String?                // quality signature of what is playing now
    @State private var curBinge: String?               // bingeGroup of what is playing now (drives sticky auto-next)
    // Mid-playback stall recovery: a watchdog reloads the stream in place when the
    // position freezes while NOT buffering or paused (the black-screen / hard-stall
    // case), bounded so a genuinely dead source still falls through to the overlay.
    @State private var stallWatchdog: Task<Void, Never>?
    /// Exact AVPlayer-item ownership captured when the post-first-frame watchdog starts observing. A
    /// same-token fresh-item transaction advances this generation, so a delayed watchdog can never recover a
    /// retired item or turn ordinary buffering into the legacy full re-load path.
    @State private var avStallWatchdogItemGeneration: UInt64?
    @State private var avPostReplacementFirstFrameDeadline: Task<Void, Never>?
    @State private var avPostReplacementFirstFrameDeadlineOwner: AVPostReplacementFirstFrameDeadlineOwner?
    private let avPostReplacementFirstFrameDeadlineSeconds: Double = 12
    @State private var lastObservedTime = -1.0
    @State private var stalledTicks = 0
    @State private var stallRecoveries = 0
    @State private var stallStableProgressTicks = 0
    @State private var localNNTPStallRecovery = LocalNNTPStallRecovery<PlayerLoadToken>()
    @State private var localNNTPShortResume: (owner: PlayerLoadToken, target: Double)?
    @State private var stallNudgesIssued = 0          // B2 seek-nudge counter, per continuous stall episode
    // The six-second playhead watchdog cannot see a source that advances briefly between 0-byte cache refills.
    // This is a separate, edge-driven owner for that rapid loop, bounded to one reload then one source hop.
    @State private var rapidBufferingRecovery = PlayerRapidBufferingRecoveryState()
    @State private var rapidBufferingSuppressedUntilUptime: TimeInterval = 0
    @State private var midPlayBufferedReloadUsed = false  // B3 one same-engine reload before any mid-play demote
    // Direct-resume launches (Continue Watching) start without an episode list;
    // it loads in the background so Next/auto-advance still work.
    @State private var loadedEpisodes: [CoreVideo] = []
    @State private var curIsTorrent = false             // current stream is a torrent (switches/auto-next update it)
    @State private var curIsLive = false                // current stream is live HLS/IPTV (switches/auto-next update it)
    @State private var torrentStatus: TorrentWarmup.Status?
    @State private var torrentWarmupsUsed = 0           // bounded warm-up rounds before the error overlay
    @State private var playSpeed = 1.0                  // mpv playback speed (sticky for the session)
    private let playbackSpeeds: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    @State private var showStats = false                // live playback info overlay
    /// The game controller buttons the focus engine leaves free (Start, the triggers, the shoulders, X, Y and
    /// Select), started and stopped with the player. Nothing arrives while the controller switch is off.
    @State private var gameController = GameControllerInput(context: .player)
    /// Drops the remote press tvOS also makes of a pad's Menu or Options press, so that press acts once.
    @State private var controllerEcho = PlayerControllerRemoteEchoGate()
    @State private var statsRows: [(String, String)] = []
    @State private var showStreamQR = false             // QR overlay sharing the playing link to a phone
    @State private var showWatchParty = false
    @Environment(\.scenePhase) private var watchPartyScenePhase
    @State private var watchPartySleepHold = false
    @State private var watchPartyEnabled = WatchPartyPanelModel.betaEnabled
    @State private var watchPartyModel: WatchPartyPanelModel?
    @ObservedObject private var partyLobby = WatchPartyLobby.shared
    @StateObject private var watchPartyOwner = TVWatchPartyPlaybackOwner()
    @StateObject private var scrubThumbnails = ScrubThumbnailsStore()
    @State private var localTrickplayCaptureBreaker = TrickplayLocalCaptureBreaker()
    @State private var lastLocalTrickplayCapture = -1000.0
    @State private var localTrickplayCaptureInFlight = false
    @State private var localTrickplayCaptureGeneration: UInt64 = 0
    @State private var assetSanityAttempt = EpisodicAssetSanityAttempt<PlayerLoadToken>()
    @State private var assetSanityTrackListToken: PlayerLoadToken?
    @State private var assetSanityRequestedResume = 0.0
    @State private var terminalRetiredAssetSanityOwner: PlayerLoadToken?
    @State private var assetSanityDeferredStartToken: PlayerLoadToken?
    @State private var assetSanityDeferredStartPosition = 0.0
    @State private var assetSanityStartEffectsToken: PlayerLoadToken?
    @State private var assetSanityObservationTask: Task<Void, Never>?
    @State private var assetSanityObservationToken: PlayerLoadToken?
    @State private var exitAcceptedLoadToken: PlayerLoadToken?
    @State private var exitAcceptedHistoryDuration: Double?
    /// Wall-clock trickplay capture driver (player-agnostic backstop to the timePos tick). See startTrickplayCaptureTimer.
    @State private var trickplayCaptureTimer: Task<Void, Never>?
    @State private var trickplayRuntimeGate = TrickplayRuntimeLookupGate()
    @State private var trickplayRuntimeTask: Task<Void, Never>?
    @State private var lastFrameDropReceiptAt = 0.0
    @State private var lastFrameDropCount = 0
    @State private var trickplayCaptureAttemptsSinceReceipt = 0
    @State private var trickplayCaptureCompletionsSinceReceipt = 0
    @State private var trickplayCaptureNilSinceReceipt = 0
    /// Both engines use the same clamped cadence that community coverage/VTT advertises. The libmpv GPU
    /// path remains bounded to one in-flight capture with a watchdog; frame-drop telemetry never suppresses it.
    private static var trickplayCaptureIntervalSecs: Double {
        Double(RemoteConfig.snapshot.captureIntervalSecs)
    }

    /// Which on-screen control is currently highlighted (driven by remote left/right, not SwiftUI focus).
    private enum Control: Hashable { case close, watchParty, partyChat, timeLabel, scrub, restart, back, play, fwd, audio, subs, aspect, playback, prev, next, episodes, chapters, sources, quality, settings, skipEdit }
    private enum PanelKind: String { case audio, audioSettings, subtitles, subtitleSettings, secondarySubtitles, subtitleLanguage, aspect, playback, episodes, chapters, sources, sourceAudio, quality, playerSettings, engine, sleep, skipEditor, queue, queueItem }
    @State private var queueSelectedEntryID: UUID?
    @State private var selected: Control = .play
    @State private var lastButton: Control = .play     // remembered button-row spot, so up-then-down returns to it
    // Scrub-to-seek: left/right on the scrubber moves a preview playhead (accelerating on rapid/held
    // presses); the seek commits ~0.6s after the last move, or on Select. One mpv seek per gesture, so
    // holding to travel far doesn't thrash the decoder.
    @State private var scrubbing = false
    @State private var scrubTarget = 0.0
    @State private var scrubStep = 10.0
    @State private var lastScrubAt = 0.0
    @State private var scrubCommit: Task<Void, Never>?
    /// Seek-in-flight guard: the target of the last user-committed absolute seek (scrub commit, Restart,
    /// the resume seek), plus when it was issued. While set, incoming timePos ticks that are still FAR
    /// from the target are ignored instead of overwriting `currentTime`: after a committed seek, mpv can
    /// keep emitting ticks from the OLD position for seconds (an exact seek on a big remux decodes from
    /// the keyframe + refills the cache first, and back-and-forth scrubbing queues several seeks), and
    /// those stale ticks clobbered the freshly committed position - so exiting right after HEAVY
    /// scrubbing saved a stale spot ("progress stuck at 12:20 after scrubbing far past it"). Cleared as
    /// soon as a tick lands near the target (the seek settled) or the settle window expires (the seek
    /// genuinely ended elsewhere - clamped at EOF, failed - so live ticks win again).
    @State private var inFlightSeekTarget: Double?
    @State private var inFlightSeekIssuedAt = 0.0
    private let inFlightSeekSettleWindow = 10.0   // seconds before stale-looking ticks are trusted again
    private let inFlightSeekSnapRadius = 5.0      // a tick this close to the target means the seek landed
    /// The engine's REAL time-pos from the latest raw tick, recorded BEFORE the in-flight seek guard drops
    /// stale ticks. The post-first-frame resume watchdog uses it to tell a landed seek from a wedged one
    /// (the UI-side currentTime stays optimistically pinned to the seek target while the guard is active).
    @State private var lastRawTimePos: Double = -1
    @State private var lastRawTimePosOwner: PlayerLoadToken?
    @State private var lastRawTimePosMountGeneration: UInt64 = 0
    /// Safety net for the deferred resume seek issued at first frame (see armPostFrameResumeSeekWatchdog).
    /// A slow / non-Range source can leave mpv parked at the pre-seek position indefinitely, and the plain
    /// stall ladder answers that with a same-source reload at the SAME offset, wedging again and re-arming
    /// the DV->HDR10 display switch every cycle (the Harry Potter stall loop).
    @State private var postFrameResumeSeekWatchdog: Task<Void, Never>?
    /// The exact deferred-resume obligation owned by the current libmpv mount.  A plain task is not
    /// enough: a late tick from an old source must not settle, or cancel, a newer source's watchdog.
    @State private var postFrameResumeSeekWatchdogTarget: Double?
    @State private var postFrameResumeSeekWatchdogOwner: PlayerLoadToken?
    @State private var failedResumeSeekRetry: (owner: PlayerLoadToken, target: Double)?
    private let postFrameResumeSeekWatchdogSeconds: Double = 12
    @State private var watchedDwell = WatchedPlaybackDwell<PlayerLoadToken>()
    private let plog = Logger(subsystem: "com.stremiox.app", category: "tvplayer")

    private var controlsHidden: Bool { !showInfo && !showOptions && !loadFailed }

    private var firstFrameCoverMetadata: PlaybackMeta? {
        pendingAdvance?.issued == true ? pendingAdvance?.meta : (curMeta ?? meta)
    }

    private var firstFrameCoverMedia: PlayerFirstFrameMedia {
        .init(libraryID: firstFrameCoverMetadata?.libraryId, videoID: firstFrameCoverMetadata?.videoId)
    }

    private var firstFrameCoverLayer: some View {
        let metadata = firstFrameCoverMetadata
        let displayTitle = pendingAdvance?.issued == true
            ? (pendingAdvance?.title ?? title) : (curTitle.isEmpty ? title : curTitle)
        return PlayerFirstFrameArtwork(
            visible: firstFrameCover.showsArtwork(media: firstFrameCoverMedia, failed: loadFailed,
                exited: leftPlayback, contextCurrent: playbackMutationTarget.stillOwnsCurrentContext(core: core)),
            id: metadata?.libraryId, type: metadata?.type ?? "movie", title: displayTitle, poster: metadata?.poster
        )
        .id(firstFrameCoverMedia)
    }

    /// The player surface and its lifecycle observers. The rest of the modifier chain continues in
    /// `body`; splitting the chain keeps each half within the type checker's limits.
    private var playerSceneWithLifecycle: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()

            if downloadedPlayback == nil || downloadMountAdmitted {
                playerSurface
                    .environment(\.captionTransportHeight,
                                 showInfo && !showOptions && !loadFailed ? captionTransportHeight : 0)
            }

            // Shared launch/incoming-episode art replaces the existing pending-advance black gate.
            // Same-media recovery retains the last revealed picture; identity still commits only below.
            firstFrameCoverLayer

            // UIKit owns ALL remote input. Presented in a dedicated key window so the focus engine has no
            // competitor and every press falls through to here. Swipes come via the pan recognizer.
            // The room panel uses real SwiftUI focus. Removing the catcher retires its held-remote
            // repeats and callbacks instead of leaving its exclusive UIKit focus lock above the panel.
            if !showWatchParty {
            RemoteCatcher(
                onPress: { handleRemotePress($0) },
                onKeyboardAction: handlePlayerKeyboardAction,
                onSwipe: { if !showWatchParty { noteInteraction(); if !stillWatching && !showStreamQR { showControls() } } },
                accessibilityItems: remoteAccessibilityItems,
                accessibilityFocusedID: remoteAccessibilityFocusedID,
                accessibilityAnnouncement: remoteAccessibilityAnnouncement,
                onAccessibilityFocus: remoteAccessibilityFocus,
                onAccessibilityActivate: remoteAccessibilityActivate,
                onAccessibilityAdjust: remoteAccessibilityAdjust,
                onAccessibilityEscape: { handlePress(.menu) },
                textEntry: timingLinePicker == nil ? nil : lineSearchEntry,
                onTextEntryChange: { lineSearchTyped($0) },
                onTextEntryEnd: { lineSearchEnded($0) }
            )
            }

            if buffering && !loadFailed {
                VStack(spacing: Theme.Space.md) {
                    BigSpinner()
                    if let torrentStatus {
                        Text(torrentStatus.line)
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                            .multilineTextAlignment(.center).padding(.horizontal, Theme.Space.md)
                    } else if let pending = pendingAdvance {
                        // Publish-at-first-frame: the label/selector deliberately stay on the OUTGOING
                        // episode until the incoming file renders, so THIS line is what says an advance
                        // is in flight (the directive's "Loading episode…" chrome, keyed off the pending
                        // advance, never off a prematurely-advanced curMeta).
                        Text("Loading S\(pending.meta.season ?? 0)E\(pending.meta.episode ?? 0)…")
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    } else if reconnecting {
                        Text(isCurrentLiveStream ? "Reconnecting live stream…" : "Reconnecting…  (\(autoRetryCount)/\(maxAutoRetries))")
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    } else if sourceHops > 0, !hasStartedPlaying {
                        Text("Source failed, trying another…  (\(sourceHops)/\(maxSourceHops))")
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if showInfo && !showOptions && !loadFailed { controlBar }
            if showOptions { optionsPanel }
            if loadFailed { loadErrorOverlay }
            if refinding { refindingOverlay }
            if let seg = skipPillSegment { skipPill(seg) }
            if controlsHidden, let d = hiddenSeekDelta { hiddenSeekPill(d) }
            if controlsHidden, upNextRemaining != nil || isCreditsUpNext { upNextBand }
            if showStats, !loadFailed { statsOverlay }
            if showStreamQR, let link = shareLink {
                StreamLinkQRView(title: isTorrentPlayback ? "Magnet link" : "Stream link", link: link,
                                 onClose: { showStreamQR = false }, closeHighlighted: !stillWatching)
            }
            if let note = engineNote {
                Text(note)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Theme.Space.lg)
                    .padding(.vertical, Theme.Space.md)
                    .frame(maxWidth: 900)
                    // Floating engine note over the video: Liquid Glass on tvOS 26, the frosted material below.
                    .vortxGlassToast(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, Theme.Space.xl)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
            if !showOptions, !showStreamQR, partyLobby.chatExpanded,
               let ticket = playerChatTicket, let room = watchPartyModel {
                WatchPartyPlayerChat(model: room, ticket: ticket) { partyLobby.toggleChat(ticket) }
                    .frame(width: 440)
                    .padding(.trailing, 60)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            }
            if stillWatching { stillWatchingOverlay }
            if showWatchParty, let model = watchPartyModel {
                TVWatchPartyRoomPresentation(model: model, onClose: closeWatchPartyPanel,
                    onOpenTitle: { leavePlayback() }, onChooseSource: { openPanel(.sources) })
            }
        }
        // Every control in the player carries the chosen accent, however it was presented.
        .tint(Theme.Palette.accent)
        .onAppear {
            refreshAutoSkipSettings()
            firstFrameCover.beginPresentation()
            if downloadedPlayback != nil { downloadProfileID = ProfileStore.shared.activeID }
            VXProbeState.shared.setRoute("player")
            startGameController()
            // #130 mitigation: hold a short background assertion while a loopback (torrent) stream plays, so a
            // quick app-switch away does not immediately suspend us and tear down the server listener. No-op
            // for direct/debrid URLs; the in-node rebind is the real recovery for the long-background case.
            LoopbackPlaybackAssertion.begin(for: url)
            // Mark the engine player-active so CoreBridge skips the library-branch In-Library re-decode of
            // the meta_details payload while the player is up (the detail page is not on screen). Cleared in
            // onDisappear. Depth-counted so a nested mount cannot clear it early.
            core.setPlayerActive(true)
            FullscreenPlaybackGate.shared.playerDidAppear(progressUploadHoldToken)
            if !isTrailer { RecentPlayback.shared.record(.begin, screen: progressUploadHoldToken) }
            // Progress-only sync uploads wait while this player plays; pause and close flush them.
            VortXSyncManager.shared.holdPlaybackProgressUploads(owner: progressUploadHoldToken)
            if let downloadedPlayback {
                guard downloadedPlayback.ownsCurrentContext(core: core),
                      let revalidated = downloadedPlayback.revalidated(), revalidated.url == url else {
                    leavePlayback()
                    return
                }
                guard downloadedPlayback.permitsInitialMount(revalidated: revalidated) else {
                    onClose()
                    return
                }
                downloadMountAdmitted = true
            }
            if !engineAttributionInitialized {
                enginePlayerVideoId = initialEnginePlayerVideoId ?? (isEpisodePlaybackContext ? nil : meta?.videoId)
                curDebridRef = debridRef
                curSourceStream = initialSourceStream
                engineAttributionInitialized = true
            }
            if curURL == nil {   // seed from initial request
                curURL = url; curTitle = title; curMeta = meta
                curIsTorrent = torrent; curHeaders = headers; curIsLive = initialLiveMode
                currentPickWasExplicit = startedFromExplicitPick   // honor an explicit launch pick on the first start-timeout
                seriesItemAnchored = false
                if startedFromExplicitPick, !startedFromResume {
                    manualSourceToRemember = (initialSourceAddon, bingeGroup)
                }
                mountedInstallation = initialSourceInstallation
                if startedPreparedUpNext {
                    currentEpisodeIsInPlayerAdvance = true
                    incomingEpisodeChoice = initialPreparedChoice
                }
                currentPlaybackIsResume = startedFromResume        // a resume plays exact first but hops on a HARD failure
                maybeRouteToDefaultExternalPlayer()
            }
            refreshSourceOptionCounts()   // seed the cached control-bar gates for this playback
            scrubThumbnails.configure(localCacheKey: trickplayLocalCacheKey)
            configureCommunityTrickplayProvisional()
            startTrickplayCaptureTimer()   // wall-clock capture backstop (fires on both engines)
            if curHint == nil { curHint = sourceHint }
            if curBinge == nil { curBinge = bingeGroup }
            establishSubtitleTimingScopeIfAvailable()
            // Engine picked ONCE per playback (mirrors PlayerScreen.engineLatch). The seed writes the same
            // Bool the nil-latch renders just computed, so `playerSurface` does not remount; a new stream
            // rebuilds the whole view via `.id(req.id)` and reseeds. In-place switchStream deliberately
            // keeps the launch route, and the demote lane (avEngineFailed) stays outside the latch.
            if engineLatch == nil { engineLatch = routedToAVPlayer }
            if aetherLatch == nil { aetherLatch = routedToAether }
            // A source tag and a routing preference cannot establish the display's output.
            if curURL == url, StreamRanking.isDolbyVision(curHint ?? ""), PlayerEngineRouter.currentOverride == .mpv {
                DiagnosticsLog.log("dv", "Dolby Vision source tag with libmpv override")
                showEngineNote("Source tagged Dolby Vision. Player engine is set to VortX Player.")
            } else if curURL == url, StreamRanking.isDolbyVision(curHint ?? ""),
                      DVDisplaySupport.isCapable,
                      PlayerEngineRouter.isDVRemuxCandidate(url),
                      !PlayerEngineRouter.dvRemuxEngaged(dvDisplayCapable: DVDisplaySupport.isCapable) {
                DiagnosticsLog.log("dv", "Dolby Vision source tag with MKV remux disabled")
                showEngineNote("Source tagged Dolby Vision. Dolby Vision for MKV is off in Settings.")
            }
            startStallWatchdog()
            scheduleHide(); startHideLoop(); noteInteraction()   // arm the "Still watching?" idle deadline at open
            if downloadedPlayback == nil {
                hydrateDirectResumeMetadataForPlayerUI()
                hydrateDirectResumeSeriesInventory()
            }
            if let downloadedPlayback {
                consecutiveAutoAdvances = downloadedPlayback.consecutiveAutoAdvances
            }
            showInfo = true; selected = .play; scheduleHide()
            // The AV surface is intentionally withheld while an account resume lookup is unresolved, so its
            // synchronous `makeHostView` cannot mount a remux at zero before the real origin arrives.
            if (!useAVPlayerEngine && !useAetherEngine) || initialAVResumeOrigin != nil { startLoadTimeout() }
            TVPlaybackIdleTimer.claim(playbackIdleTimerOwner)
            refreshPlaybackIdleTimer()
            if let explicit = startAtSeconds {
                // A chip authorises the offered fraction for this play only. Ordinary
                // explicit offsets retain their original absolute start position.
                resumeSeconds = trackerResume == nil ? explicit : trackerLaunchOffset
                maybeResume()
            } else if startFromZero {
                // "Play from start": begin at 0:00 without consulting the engine/account resume. The stored
                // resume point is deliberately left untouched (only WHERE playback begins changes), so a later
                // Resume still seeks to it. resumeSeconds = 0 makes maybeResume a no-op seek (its r > 5 guard).
                resumeSeconds = 0; maybeResume()
            } else if let m = curMeta {
                if let engineResume = core.engineResumeSeconds(for: m), engineResume > 5 {
                    resumeSeconds = engineResume; maybeResume()       // engine has a real position: use it
                } else {
                    // Engine has no entry - OR answered "start fresh" (0, including its stale-video_id
                    // mismatch branch). The engine's library copy can lag the account: it hears TimeChanged
                    // on a throttle and its video_id can be left stale by a watched/unwatched toggle, while
                    // this device's exit save already put the fresh position on the account. Trusting the
                    // bare 0 replayed the title from 0:00 and the early exit then SAVED ~0 over the real
                    // position (the "scrubbed to 06:20, reopened at the beginning, position lost" report).
                    // Consulting the account here is episode-safe by construction: resumeOffset does its
                    // own video_id match and returns 0 for a different episode, so the wrong-episode resume
                    // the engine's 0-answer guards against cannot happen. Overlay profiles keep their own
                    // private-history path inside resumeOffset, exactly as before.
                    Task { @MainActor in
                        resumeSeconds = await account.resumeOffset(for: m)
                        startLoadTimeout()
                        maybeResume()
                    }
                }
            } else {
                resumeSeconds = 0   // selftest / no library context, nothing to resume
            }
        }
        // UserDefaults posts on the writing thread, and defaults are written off main while this player is up
        // (the usenet memory saves on its own queue after a release's first frame). Main-actor action: hop first.
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            refreshAutoSkipSettings()
        }
        .onReceive(PlaybackTitleQueue.shared.$change) { _ in
            guard showOptions else { return }
            if panelKind == .queue || panelKind == .queueItem || panelKind == .playerSettings {
                refreshPanelRowsPreservingAccessibilityFocus()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: HDRDisplayMode.userHintNotification)) { note in
            // HDRDisplayMode refused a display-mode switch because Match Dynamic Range is OFF (posted once
            // per process): surface the exact tvOS setting to the viewer instead of only logging it. This is
            // the #1 silent-defeat path for DV/HDR (the toggle is OFF by default on every Apple TV).
            if let message = note.userInfo?["message"] as? String { showEngineNote(message) }
        }
        // FOREGROUND RECONCILE (binge-desync fix, leg 2): the player is deliberately NOT torn down on
        // background (see onDisappear), so an episode advance can straddle a background boundary. Outside
        // an advance the published episode and the loaded file agree BY CONSTRUCTION (the advance is
        // published only at the incoming file's first frame), so the only state a suspension can strand
        // is a pending advance - reconcile exactly that on return to foreground. Pairs with (never
        // replaces) MPVMetalViewController.enterForeground, which restores video decode + play state.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            suspendedAt = Date()   // only read on the way back in; see revalidateMountOnForeground
            suspendedTimePos = currentTime   // ... paired with the play head, so a mount that kept playing is provable
            // A backgrounded app can be killed outright (jetsam, or the user swiping it away) with no further
            // callback, and `leavePlayback` would then never run. Flush the debounced sync offset here too, so
            // the last window in which a write is still possible is the one that takes it.
            subtitleTiming.flush()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            let suspended = suspendedAt.map { Date().timeIntervalSince($0) } ?? 0
            let playHead = suspendedTimePos
            suspendedAt = nil
            suspendedTimePos = nil
            foregroundMountRecheckArmed = false   // one delayed re-check per foreground, never a queue of them
            reconcileAdvanceOnForeground()
            // The advance reconcile owns a straddled episode switch; this owns the mount underneath a
            // playback that never moved. They are mutually exclusive by their own guards (a re-issued
            // advance clears hasStartedPlaying, which is exactly what this one requires).
            revalidateMountOnForeground(suspendedFor: suspended, playHeadAtSuspension: playHead)
        }
    }

    /// Watch Party and idle-timer observers on top of the player scene. Kept apart from `body` so
    /// each part of the modifier chain stays within the type checker's limits.
    private var playerSceneWithPartyObservers: some View {
        playerSceneWithLifecycle
        // Sources keep arriving after playback starts (add-ons answer at their own pace), and the Sources /
        // Quality buttons must appear when they do. `streamsEpoch` bumps ONLY when the engine's ready-stream
        // set actually changed, so this is the exact, cheap edge the cached counts need: no per-body-pass walk,
        // and no waiting for the viewer to open a panel before the buttons show up.
        .onReceive(WatchPartyPendingInvite.shared.$revision) { _ in
            // The panel consumes a viewer-bound invite for review only.
            if WatchPartyPendingInvite.shared.hasInvite, !showWatchParty { openWatchPartyPanel() }
        }
        .onReceive(ProfileStore.shared.$activeID.dropFirst()) { next in
            if next != ProfileStore.shared.activeID { retirePictureInPictureForViewerChange() }
            invalidateWatchParty()
        }
        .onReceive(NotificationCenter.default.publisher(for: RemoteConfig.didInstall)
            .merge(with: NotificationCenter.default.publisher(for: WatchPartyPreference.changed))) { _ in
            watchPartyEnabled = WatchPartyPanelModel.betaEnabled
            if !watchPartyEnabled { invalidateWatchParty() }
        }
        .onReceive(ProfileStore.shared.$profiles.dropFirst().receive(on: DispatchQueue.main)) { _ in
            reconcilePictureInPictureViewer()
            if watchPartyModel?.profileIsCurrent == false { invalidateWatchParty() }
        }
        .onReceive(ProfileStore.shared.$pickedThisLaunch.dropFirst().receive(on: DispatchQueue.main)) { _ in
            reconcilePictureInPictureViewer()
            if watchPartyModel?.profileIsCurrent == false { invalidateWatchParty() }
        }
        .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
            .merge(with: NotificationCenter.default.publisher(for: CoreBridge.xperienceContextChangedNote))
            .receive(on: DispatchQueue.main)) { _ in
            reconcilePictureInPictureViewer()
        }
        .onChange(of: playerChatTicket != nil) { _, available in
            guard !available else { return }
            let fallback: Control = canOpenWatchParty ? .watchParty : .play
            if selected == .partyChat { selected = fallback }
            if lastButton == .partyChat { lastButton = fallback }
        }
        .onChange(of: watchPartyScenePhase) { _, phase in
            watchPartyModel?.setChatForeground(phase == .active)
            if phase == .active { restoreWatchPartyPlayer() }
        }
        .onChange(of: playSpeed) { _, rate in
            if rate != 1 { invalidateWatchParty() }
        }
        .onReceive(VortXSyncManager.shared.$isSignedIn.dropFirst()) { next in
            if next != VortXSyncManager.shared.isSignedIn { retirePictureInPictureForViewerChange() }
            invalidateWatchParty()
        }
        .onReceive(VortXSyncManager.shared.$account.map { $0?.id }.removeDuplicates().dropFirst()) { _ in
            retirePictureInPictureForViewerChange()
            invalidateWatchParty()
        }
    }

    private var playerSceneWithSessionObservers: some View {
        playerSceneWithPartyObservers
        .onChange(of: watchPartyCommittedLoad) { _, load in
            // SwiftUI can deliver the accepted-load change after the first Select.
            if let load, watchPartyOwner.binding?.load == load,
               watchPartyModel?.owns(watchPartyOwner.generation) == true,
               currentWatchPartyContext() != nil { return }
            invalidateWatchParty()
            restoreWatchPartyPlayer()
        }
        .onAppear { restoreWatchPartyPlayer() }
        .onReceive(WatchPartyLobby.shared.$connected.removeDuplicates().dropFirst().receive(on: DispatchQueue.main)) { connected in
            if connected { restoreWatchPartyPlayer() }
            else if !showWatchParty, watchPartyModel != nil { invalidateWatchParty() }
        }
        .onChange(of: playbackDeadlineClock.isPaused) { refreshPlaybackIdleTimer() }
        .onChange(of: loadFailed) { if loadFailed { invalidateWatchParty() }; refreshPlaybackIdleTimer() }
    }

    var body: some View {
        playerSceneWithSessionObservers
        .sheet(item: $infuseCaptionRequest) { InfuseCaptionPicker(request: $0).vortxDialogSurface() }
        // The timing notice and the ear bar: over the top of the picture, outside every panel. The notice is
        // never focusable (design 5.10); the remote reaches the bar through handlePress (design S3).
        .overlay(alignment: .top) {
            let earPress: @MainActor (SubtitleEarTool.Control) -> Void = { subtitleTiming.earPress($0) }
            let earAnswer: @MainActor (SubtitleEarTool.Answer) -> Void = { subtitleTiming.earAnswer($0) }
            let earClose: @MainActor () -> Void = { subtitleTiming.closeTool(.ear) }
            VStack(spacing: Theme.Space.sm) {
                if let ear = subtitleTiming.earTool {
                    SubtitleEarTimingBar(tool: ear, onPress: earPress, onAnswer: earAnswer, onClose: earClose)
                }
                SubtitleTimingNoticeView(notice: subtitleTiming.notice)
            }
            .padding(.top, 60)
            .animation(.easeInOut(duration: 0.2), value: subtitleTiming.notice)
            .animation(.easeInOut(duration: 0.2), value: subtitleTiming.earTool)
        }
        // The hand tools follow the viewer's pauses; leaving the Timing page closes the line picker unchanged.
        .onChange(of: isPaused) { _, paused in
            if paused { subtitleTiming.playbackPaused(atMs: subtitleTimingPositionMs, byTool: false) }
            else { subtitleTiming.playbackResumed() }
        }
        .onChange(of: showOptions && panelKind == .subtitleSettings) { _, onTimingPage in
            if !onTimingPage { subtitleTiming.closeTool(.line) }
        }
        // A verdict or a step lands while the Timing page is open: its status and rows follow the machine.
        .onChange(of: subtitleTiming.state) {
            if showOptions, panelKind == .subtitleSettings { refreshPanelRowsPreservingAccessibilityFocus() }
        }
        // The fit marks of design S4 land after a quiet check; the open subtitle list shows them.
        .onChange(of: subtitleTiming.fits) { refreshAddonSubtitleRows() }
        .onChange(of: curDebridRef?.nativeUsenetLease) { oldLease, newLease in
            // Accepted source/episode replacement only; prewarm and engine remount keep this lease.
            if oldLease != newLease { oldLease?.close() }
        }
        // The options panel and the failure screen list sources, so they follow every engine change.
        .onChange(of: showOptions || loadFailed) { _, listsSources in engineChanges.followAll(listsSources) }
        .onChange(of: core.streamsEpoch) {
            refreshSourceOptionCounts()
            refreshOpenSourcePanel()
            establishSubtitleTimingScopeIfAvailable()
        }
        .onChange(of: sourcePanelTarget) {
            refreshSourceOptionCounts()
            refreshOpenSourcePanel()
        }
        .onChange(of: account.streamSources) {
            // Account/profile changes replace the add-on and credential authority behind a preload. A source
            // resolved under the old account must never be published into the new one.
            invalidateNextEpisodePreparation(reason: "stream sources changed")
            refreshSourceOptionCounts()
            refreshOpenSourcePanel()
        }
        .onChange(of: episodeSnapshot.ids) {
            consumePendingManualEpisodeNavigationIfReady()
        }
        .onChange(of: sourceSwitchGeneration) {
            fetchSkipTimestamps()
            cancelDirectResumeInventoryRefresh()
            clearPendingManualEpisodeNavigation(reason: "source replacement")
            episodeInventoryUnavailable = false
            hydrateDirectResumeSeriesInventory()
        }
        .task(id: jellyfinWatchLoad) { await syncJellyfinWatchIfNeeded() }
        .onDisappear { handlePlayerDisappear() }
    }

    // MARK: - Video surface (engine-routed under the same chrome)

    /// The viewer chose AetherEngine for this playback, in Settings or the per-source menu.
    private var useAetherEngine: Bool {
        if (curURL ?? url).scheme == "vortx-plex" { return false }
        if forceMPV || aetherEngineFailed || manualEngineAVPlayer != nil
            || avToMPVHandoff != nil || avToMPVHandoffBlocked { return false }
        return aetherLatch ?? routedToAether
    }

    /// The raw AetherEngine choice, consulted once to seed `aetherLatch`.
    private var routedToAether: Bool {
        if (curURL ?? url).scheme == "vortx-plex" { return false }
        #if VORTX_AETHER_ENGINE
        guard PlayerEngineRouter.aetherEngineAvailable else { return false }
        return (initialEnginePreference ?? PlayerEngineRouter.currentOverride) == .aether
        #else
        return false
        #endif
    }

    private var canUseAetherEngine: Bool {
        if (curURL ?? url).scheme == "vortx-plex" { return false }
        #if VORTX_AETHER_ENGINE
        return !forceMPV && !isTrailer && ((curURL ?? url) != url || audioSidecarURL == nil)
            && PlayerEngineRouter.aetherEngineAvailable
        #else
        return false
        #endif
    }

    private var aetherEngineSwitchReady: Bool {
        canUseAetherEngine && coordinator.player?.activeLoadToken != nil
            && pendingAdvance == nil && supersededAdvance == nil && !hasUncommittedIssuedMedia
            && !nativeDebridFreshLinkRecovery.freshLinkInFlight && !reconnecting && autoRetryTask == nil
            && avToMPVHandoff == nil && !avToMPVHandoffBlocked
    }

    /// AetherEngine gets the same playback inputs as the libmpv surface; it plays loopback and remote HTTP alike.
    @ViewBuilder private var aetherSurface: some View {
        #if VORTX_AETHER_ENGINE
        // Resolve an account-only resume before the synchronous host starts its load.
        if let resumeOrigin = initialAVResumeOrigin {
            AetherEngineView(coordinator: coordinator)
                .play(mpvSurfacePlayback.url, headers: mpvSurfacePlayback.headers,
                      audioSidecar: mpvSurfacePlayback.audioSidecar, isDolbyVision: mpvSurfacePlayback.isDolbyVision)
                .live(mpvSurfacePlayback.live)
                .resumeOrigin(resumeOrigin)
                .initiallyPaused(enginePauseForSurface(engine: .libmpv))
                .onPropertyChange { _, name, data, token in handleProperty(name, data, loadToken: token) }
                .ignoresSafeArea()
        } else {
            Color.black.ignoresSafeArea()
        }
        #else
        Color.black.ignoresSafeArea()
        #endif
    }

    /// Whether to mount the AVFoundation engine instead of libmpv for this stream (#76). The decision comes
    /// from `engineLatch` (seeded ONCE in onAppear); the 1-2 pre-onAppear renders fall through the nil latch
    /// to the same computed value, so the seed cannot swap the mounted surface. The demote lane
    /// (`avEngineFailed`) stays OUTSIDE the latch so an AVPlayer failure still falls back to libmpv in place.
    private var useAVPlayerEngine: Bool {
        if useAetherEngine { return false }
        if forceMPV || avEngineFailed || avToMPVHandoff != nil || avToMPVHandoffBlocked { return false }
        if let forced = manualEngineAVPlayer { return forced }
        if initialEnginePreference == .mpv { return false }
        if initialEnginePreference == .avfoundation, canUseAVPlayerEngine { return true }
        return engineLatch ?? routedToAVPlayer
    }

    /// Whether AVPlayer can actually PLAY the ACTIVE stream, gating the "AVPlayer" row in the engine picker.
    /// The old form forced `.avfoundation` through the router, which returns AVPlayer for ANY non-torrent URL
    /// (the override bypasses every container rule), so it offered AVPlayer for a plain non-DV MKV/AVI/TS,
    /// then a pick mounted the DV remux on non-DV content (shouldDVRemux checks container only), classify
    /// rejected, and demote-bounced. Gate on real playability instead: an AVPlayer-native container
    /// (mp4/mov/m4v/HLS), a Dolby Vision title the DV remux lane can carry, OR (#147) a non-DV Matroska
    /// title the PLAIN remux lane can carry (which restores the AVPlayer pick for ordinary MKVs, this time
    /// on a lane built for them). And gate on the ACTIVE source
    /// (curURL / curIsTorrent), not the immutable LAUNCH url, so an in-player switch to a torrent no longer
    /// offers a dead AVPlayer row that would feed a loopback torrent URL into AVPlayer.
    private var canUseAVPlayerEngine: Bool {
        if audioSidecarURL != nil { return false }
        let activeURL = curURL ?? url
        let loopback = PlayerEngineRouter.isLoopbackURL(activeURL)
        if curIsTorrent || (loopback && !PlayerEngineRouter.isLocalNNTPURL(activeURL)) { return false }
        return PlayerEngineRouter.isAVPlayerContainer(activeURL) || activeAVPlayerWouldRemux
            || activeAVPlayerWouldPlainRemux
    }

    /// True when routing the ACTIVE source to AVPlayer would mount the forward-only DV remux (a Dolby Vision
    /// title in a container AVFoundation cannot demux, with the remux lane enabled for this display). Drives
    /// both the engine-picker gate and the resume-floor handling on a switch. Uses the router's non-isolated
    /// predicates (dvRemuxEngaged + isDVRemuxCandidate), i.e. the exact condition
    /// AVPlayerEngine.loadFile's shouldDVRemux evaluates, without the @MainActor wrapper. `dvRemuxEngaged`
    /// (not `dvRemuxEnabled`) so an explicit "Prefer AVPlayer" pick predicts the same DV mount the engine
    /// will actually make; a mismatch here would hide the AVPlayer row for the very title it was picked for.
    private var activeAVPlayerWouldRemux: Bool {
        let activeURL = curURL ?? url
        let isDV = StreamRanking.isDolbyVision(curHint ?? sourceHint ?? "")
        return isDV
            && PlayerEngineRouter.dvRemuxEngaged(dvDisplayCapable: DVDisplaySupport.isCapable)
            && PlayerEngineRouter.isDVRemuxCandidate(activeURL)
    }

    /// #147: true when routing the ACTIVE source to AVPlayer would mount the forward-only PLAIN (non-DV)
    /// remux: a non-DV Matroska source with the plain lane enabled and HLS delivery live. Re-opens the
    /// engine-picker AVPlayer row for plain MKVs (Picture in Picture lives on AVPlayer); the resume handling
    /// needs no twin here because maybeResume gates on the runtime `isRemuxMounted`, which a plain mount sets
    /// too. Mirrors AVPlayerEngine.loadFile's `wantsPlainRemux` (minus the reactive force flag); mirrors
    /// PlayerScreen.activeAVPlayerWouldPlainRemux on iOS/macOS.
    private var activeAVPlayerWouldPlainRemux: Bool {
        let activeURL = curURL ?? url
        let isDV = StreamRanking.isDolbyVision(curHint ?? sourceHint ?? "")
        return !isDV
            && VortXRemuxHLSServer.deliveryEnabled
            && PlayerEngineRouter.shouldPlainRemux(url: activeURL)
    }

    /// Origin available before AVPlayer's initial synchronous mount. A nonzero engine resume is synchronous;
    /// when only the account can answer, nil keeps the AV surface unmounted until `onAppear` resolves it.
    private var initialAVResumeOrigin: Double? {
        let activeMeta = curMeta ?? meta
        return RemuxResumePolicy.surfaceOrigin(
            isLive: engineSurfaceUsesActiveTuple ? curIsLive : initialLiveMode,
            activeOrigin: avSurfaceResumeOrigin, resolvedResume: resumeSeconds,
            startFromZero: startFromZero, launchOffset: trackerResume == nil ? startAtSeconds : trackerLaunchOffset,
            engineResume: activeMeta.flatMap { core.engineResumeSeconds(for: $0) }
        ) ?? (activeMeta == nil ? 0 : nil)
    }

    /// The raw routing computation, mirroring PlayerScreen.routedToAVPlayer. Consulted only for the pre-onAppear
    /// renders and once to seed `engineLatch`; never re-consulted mid-playback, so a Settings / RemoteConfig
    /// refresh cannot flip the engine live. Routes on the RAW (un-proxied) launch URL: torrents and loopback
    /// URLs always stay on libmpv (the router enforces this), and Dolby Vision in an AVPlayer-playable
    /// container / remote HLS auto-routes to AVPlayer for true DV passthrough, AirPlay, and Picture in
    /// Picture. The DV flag comes from the launching stream's quality text (`sourceHint`).
    private var routedToAVPlayer: Bool {
        // A yt-direct adaptive pair NEEDS libmpv (the audio sidecar rides mpv --audio-files; AVPlayer
        // would play the video-only stream silent), so it bypasses AVPlayer routing entirely.
        if audioSidecarURL != nil { return false }
        // V2 (trailerClientResolverV2): the resolver's HLS-master fallback hands a googlevideo manifest as the
        // trailer URL with NO sidecar, and router rule (4) below would divert any remote .m3u8 to AVPlayer,
        // which replays it under its own UA (googlevideo 403s a UA that does not match the minting client) and
        // bypasses the mpv trailer pipeline. So under the flag pin EVERY trailer to libmpv (identical to what
        // rule (5) already picks for today's mp4 trailer URLs). Inert when the flag is off. Mirrors
        // PlayerScreen.routedToAVPlayer on iOS/macOS.
        if isTrailer, YouTubeDirectResolver.isV2Enabled { return false }
        // Hard invariant: a trailer manifest must NEVER reach the router's AVPlayer HLS diversion. Debug-only.
        assert(!(isTrailer && PlayerEngineRouter.isHLS(url)),
               "trailer manifest must route to libmpv, never AVPlayer")
        let loopback = PlayerEngineRouter.isLoopbackURL(url) && !PlayerEngineRouter.isLocalNNTPURL(url)
        let isDV = StreamRanking.isDolbyVision(sourceHint ?? "")
        // tvOS: DVDisplaySupport.isCapable is constant true (the Apple TV negotiates DV over HDMI), so the DV
        // mandate's remux lane engages for DV MKVs here too. Stable across renders (no engine flip mid-play).
        // The live delivery flag gates rule (4b)'s Matroska half: with the HLS delivery lane rolled back a
        // plain MKV stays on libmpv instead of attempting an AVPlayer mount the engine could not remux.
        let chosen = PlayerEngineRouter.engine(for: url, isTorrent: torrent || loopback, isDolbyVision: isDV,
                                               dvDisplayCapable: DVDisplaySupport.isCapable,
                                               plainRemuxDelivery: VortXRemuxHLSServer.deliveryEnabled)
        // [dv] routing probe: first line of the DV trail (route -> mount -> classify -> fallback -> demote).
        // With the engineLatch this fires only on the pre-onAppear renders plus the single seed, so the
        // exported log gets the route trail once per stream instead of once per body pass (#76 b163 flood).
        // AVPlayer on a DV source is the true-DV lane (VideoToolbox); mpv here means HDR10 tone-map.
        let candidacy = PlayerEngineRouter.dvRemuxCandidacy(url)
        // The file name is an identifier in practice (a release name names the title), and this line goes to
        // BOTH the opt-in probe log and, via DVRouteBreadcrumb, the always-on diagnostics.log. Its iOS twin
        // in PlayerScreen.routedToAVPlayer already redacts it; this one did not, which is the whole reason
        // "the sink will catch it" is not a plan.
        // The dvRemux field carries the VALUE and its SOURCE (user toggle / remote fleet value / display
        // default / explicit AVPlayer pick). A DV title landing on mpv used to be diagnosed by elimination,
        // which is how a stray user Off went three hours unnoticed; the line now says which rule decided it.
        let routeLine = "route file=\(VXProbeRedaction.identityToken(url.lastPathComponent)) isDV=\(isDV) dvDisplayCapable=\(DVDisplaySupport.isCapable) candidate=\(candidacy.candidate) [\(candidacy.reason)] container=\(PlayerEngineRouter.isAVPlayerContainer(url)) \(PlayerEngineRouter.dvRemuxRouteDescription(dvDisplayCapable: DVDisplaySupport.isCapable)) -> engine=\(chosen.rawValue)"
        // ONE emitter (b210). This used to be a `VXProbe.log` immediately followed by the breadcrumb, and
        // since DiagnosticsLog mirrors into the SAME probe file when probing is on, every pre-latch render
        // pass wrote the identical text to the export twice (diag-21: the decision logged 3-4x per load).
        // The breadcrumb alone already reaches both channels, and it deduplicates.
        DVRouteBreadcrumb.log(routeLine)
        return chosen == .avfoundation
    }

    private var activeNativeLease: UsenetNodeClient.OperationLease? {
        if let pendingAdvance, pendingAdvance.issued { return pendingAdvance.debridRef?.nativeUsenetLease }
        if curURL == nil { return debridRef?.nativeUsenetLease }
        return curDebridRef?.nativeUsenetLease
    }

    private func bindNativeSurface() {
        coordinator.nativePlaybackLease = activeNativeLease
    }

    /// The video surface: the AVFoundation engine when routed there, otherwise libmpv. Both bind to the same
    /// Coordinator and feed the same `handleProperty`, so the surrounding chrome drives either unchanged. This
    /// mirrors `PlayerScreen.playerSurface` on iOS / macOS.
    @ViewBuilder private var playerSurface: some View {
        let _ = bindNativeSurface()
        if avToMPVHandoff != nil || avToMPVHandoffBlocked {
            Color.black.ignoresSafeArea()
        } else if useAetherEngine {
            aetherSurface
        } else if useAVPlayerEngine {
            if let resumeOrigin = initialAVResumeOrigin {
                AVPlayerEngineView(coordinator: coordinator)
                    // AVFoundation and the remux server apply required headers themselves. A loopback proxy
                    // would hide the original container from remux routing and defeat the resume-origin mount.
                    .play(engineSurfacePlayback.url, headers: engineSurfacePlayback.headers,
                          isDolbyVision: StreamRanking.isDolbyVision(
                            engineSurfaceUsesActiveTuple ? (curHint ?? sourceHint ?? "") : (sourceHint ?? "")))
                    .live(engineSurfaceUsesActiveTuple ? curIsLive : initialLiveMode)
                    .resumeOrigin(resumeOrigin)
                    .initiallyPaused(enginePauseForSurface(engine: .avPlayer))
                    .onPropertyChange { _, name, data, token in handleProperty(name, data, loadToken: token) }
                    .ignoresSafeArea()
            } else {
                Color.black.ignoresSafeArea()
            }
        } else {
            MPVMetalPlayerView(coordinator: coordinator)
                .play(mpvSurfacePlayback.url, headers: mpvSurfacePlayback.headers,
                      audioSidecar: mpvSurfacePlayback.audioSidecar,
                      isDolbyVision: mpvSurfacePlayback.isDolbyVision)
                .live(mpvSurfacePlayback.live)
                .startOrigin(mpvSurfacePlayback.url.scheme == "vortx-plex" ? (avSurfaceResumeOrigin ?? resumeSeconds) : nil)
                .initiallyPaused(enginePauseForSurface(engine: .libmpv))
                .onPropertyChange { _, name, data, token in handleProperty(name, data, loadToken: token) }
                .onAppear {
                    coordinator.player?.isFullPlayerPresentation = true
                }
                .ignoresSafeArea()
        }
    }

    /// Whether the active player engine is AVFoundation (so the chrome can hide the rows AVPlayer has no
    /// equivalent for: audio sync (setAudioDelay), audio output mode, and the hardware-decoding toggle).
    /// External add-on subtitles and trickplay frame capture DO work on AVPlayer, so those rows stay shown.
    private var isAVPlayerActive: Bool { coordinator.player is AVPlayerEngineController }

    /// Whether the mounted engine is AetherEngine, whose failures hand the source to libmpv (`demoteAetherToMPV`).
    private var isAetherEngineActive: Bool {
        #if VORTX_AETHER_ENGINE
        return coordinator.player is AetherEngineController
        #else
        return false
        #endif
    }

    // MARK: - Property handling (shared by both engines via the MPVProperty event bus)

    private func terminalRoute(for loadToken: PlayerLoadToken?) -> EpisodePlaybackIdentity.TerminalEventRoute {
        EpisodePlaybackIdentity.terminalEventRoute(
            callbackToken: loadToken, activeToken: coordinator.player?.activeLoadToken,
            committedToken: committedLoadToken,
            pendingToken: pendingAdvance?.loadToken, pendingIssued: pendingAdvance?.issued == true,
            supersededToken: supersededAdvance?.pending.loadToken,
            supersededIssued: supersededAdvance?.pending.issued == true,
            switchingEpisode: switchingEpisode
        )
    }

    private func terminalAction(for loadToken: PlayerLoadToken?,
                                kind: EpisodePlaybackIdentity.TerminalEventKind)
        -> EpisodePlaybackIdentity.TerminalEventAction {
        EpisodePlaybackIdentity.terminalEventAction(
            route: terminalRoute(for: loadToken), kind: kind
        )
    }

    private func callbackBelongsToCommittedMedia(_ loadToken: PlayerLoadToken?) -> Bool {
        guard let loadToken, let committedLoadToken else { return false }
        return loadToken == committedLoadToken
            && loadToken == coordinator.player?.activeLoadToken
    }

    private func beginAssetSanityAttemptIfNeeded(
        loadToken: PlayerLoadToken,
        requestedResumeOrigin: Double
    ) {
        guard loadToken == coordinator.player?.activeLoadToken,
              assetSanityAttempt.owner != loadToken else { return }
        assetSanityAttempt.begin(owner: loadToken)
        if trackerResume != nil {
            trackerAttempt.bind(loadToken, generation: (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0)
        }
        terminalRetiredAssetSanityOwner = nil
        assetSanityTrackListToken = nil
        assetSanityRequestedResume = max(0, requestedResumeOrigin)
        assetSanityDeferredStartToken = nil
        assetSanityStartEffectsToken = nil
        cancelAssetSanityObservationDeadline()
    }

    private func assetSanityExpectedRuntimeSeconds(for metadata: PlaybackMeta? = nil) -> Double? {
        guard let m = metadata ?? curMeta,
              let loaded = core.metaDetails?.meta,
              loaded.id == m.libraryId,
              let seconds = loaded.runtimeSeconds,
              seconds > 0 else { return nil }
        return seconds
    }

    private struct WatchPlaybackLoad: Equatable {
        let token: PlayerLoadToken
        let duration: Double
    }

    private var jellyfinWatchLoad: WatchPlaybackLoad? {
        guard curSourceStream?.mediaServerLinkedFile == true, watchPartyScenePhase == .active,
              !leftPlayback, !isCurrentLiveStream, watchPartyModel?.connected != true,
              hasStartedPlaying, !loadFailed, !isTrailer, downloadedPlayback == nil, !persistenceBlockedForExit,
              !switchingEpisode, !hasUncommittedIssuedMedia, pendingAdvance == nil,
              let load = coordinator.player?.activeLoadToken, committedLoadToken == load,
              assetSanityAttempt.isAccepted(owner: load), let seconds = automaticHistoryDuration(owner: load),
              seconds.isFinite, seconds > 0 else { return nil }
        return WatchPlaybackLoad(token: load, duration: seconds)
    }

    @MainActor private func syncJellyfinWatchIfNeeded() async {
        guard let load = jellyfinWatchLoad, let stream = curSourceStream, let route = curURL, let meta = curMeta,
              let lifetime = coordinator.player?.captureSubtitleContributionLoad(for: load.token) else { return }
        let target = playbackMutationTarget
        await JellyfinWatchPlayback.run(target: target, stream: stream, route: route, meta: meta, duration: load.duration,
            loadCurrent: { lifetime.isCurrent }, current: {
                jellyfinWatchLoad == load && curMeta == meta && curURL == route && playbackMutationTarget == target
                    && curSourceStream?.mediaServerSelectionID == stream.mediaServerSelectionID
            }, position: { currentTime })
    }

    /// Read the duration of the same player item whose history we would update.
    private func automaticHistoryDuration(owner: PlayerLoadToken?) -> Double? {
        if let owner, owner == exitAcceptedLoadToken { return exitAcceptedHistoryDuration }
        let isOnlineTitle = curMeta != nil && !isCurrentLiveStream && !isTrailer
            && downloadedPlayback == nil && !(curURL ?? url).isFileURL
        guard isOnlineTitle else { return duration }
        guard let owner, owner == coordinator.player?.activeLoadToken else { return nil }
        let mountGeneration = (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0
        let observedDuration = completionEvidence.observedDuration(owner: owner, mountGeneration: mountGeneration)
        guard ShortTitlePlaybackPolicy.allowsAutomaticHistory(
            durationSeconds: observedDuration,
            expectedRuntimeSeconds: assetSanityExpectedRuntimeSeconds(),
            isOnlineTitle: isOnlineTitle
        ) else { return nil }
        return observedDuration
    }

    private func assetSanityEvidence(
        loadToken: PlayerLoadToken,
        metadata: PlaybackMeta? = nil
    ) -> EpisodicAssetSanityPolicy.Evidence {
        let player = coordinator.player
        let summary = player?.mediaSummary()
        let engineDuration = player?.editionDurationSeconds() ?? 0
        // Pending properties must not borrow the outgoing episode's duration, tracks, or metadata.
        let pending = pendingAdvance.flatMap { $0.issued && $0.loadToken == loadToken ? $0 : nil }
        let observedMetadata = pending?.meta ?? metadata ?? curMeta
        let observedDuration = pending.map { $0.deferredDuration ?? engineDuration }
            ?? (duration > 0 ? duration : engineDuration)
        return .init(
            isLibMPV: !(player is AVPlayerEngineController),
            season: observedMetadata?.season,
            episode: observedMetadata?.episode,
            isLive: isCurrentLiveStream,
            isTrailer: isTrailer,
            claimedResolutionRank: curSourceStream.map(StreamRanking.resolutionRank) ?? 0,
            actualWidth: summary?.width ?? (pending == nil ? videoWidth : 0),
            actualHeight: summary?.height ?? (pending == nil ? videoHeight : 0),
            framesPerSecond: player?.containerFrameRate() ?? 0,
            durationSeconds: observedDuration,
            trackListObserved: pending?.deferredTrackList ?? (assetSanityTrackListToken == loadToken),
            audioTrackCount: pending == nil ? audioTracks.count : (player?.tracks(ofType: "audio").count ?? 0),
            expectedRuntimeSeconds: assetSanityExpectedRuntimeSeconds(for: observedMetadata)
        )
    }

    private func audioAllowsEffects(_ loadToken: PlayerLoadToken) -> Bool {
        currentPickWasExplicit || (!decodedQualityGateApplies && pendingAdvance == nil)
            || incomingAudioInventory.permitsCommit(owner: loadToken)
    }

    /// The offered time belongs to the old cut. Wait for this file's source
    /// duration, including AV remuxes whose player clock can start at zero.
    private var trackerLaunchOffset: Double {
        guard trackerResume != nil else { return startAtSeconds ?? 0 }
        return trackerAttempt.applied ?? 0
    }

    private func applyTrackerResume(owner: PlayerLoadToken, duration: Double) {
        guard let trackerResume, let player = coordinator.player, player.activeLoadToken == owner,
              assetSanityDeferredStartToken == owner, pendingAdvance == nil, hasStartedPlaying,
              !isCurrentLiveStream, !isTrailer, downloadedPlayback == nil else { return }
        // If the attempt was replaced, or this source cannot seek, protect existing
        // local progress without replaying the original percentage on the successor.
        let local = trackerAttempt.protectsLocal ? trackerResume.currentLocal(for: curMeta) : nil
        let generation = (player as? AVPlayerEngineController)?.currentItemGeneration
        let target = isSeekable && permitsDecoderResumeSeek
            ? trackerAttempt.consume(trackerResume, owner: owner, generation: generation ?? 0,
                                     meta: curMeta, duration: duration)
            : nil
        let floor = max(local ?? 0, target ?? 0)
        if floor > (suppressedResumeFloor ?? 0), let media = resumeMediaIdentity(for: owner) {
            suppressedResumeFloor = floor
            retiredResumePersistenceFloor = .init(media: media, seconds: floor)
        }
        guard let target else { return }
        assetSanityRequestedResume = target
        currentTime = target
        resumeSeconds = target
        lastSaved = target
        inFlightSeekTarget = target
        inFlightSeekIssuedAt = Date().timeIntervalSinceReferenceDate
        appliedResume = true
        // The controller maps source time into the current AV window or remounts
        // at the requested source time. Never seek the raw playlist directly.
        player.seekForResume(to: target)
        if (player as? AVPlayerEngineController)?.currentItemGeneration != generation { return }
        armPostFrameResumeSeekWatchdog(target: target, owner: owner)
    }

    private func publishAssetSanityStartEffectsIfNeeded(
        loadToken: PlayerLoadToken,
        position: Double
    ) {
        guard audioAllowsEffects(loadToken) else { return }
        // Keep delayed asset acceptance on the same exact deferred-start/active-owner transaction.
        // Delayed acceptance must also reveal; keep this before the existing one-shot effects latch.
        if pendingAdvance == nil, assetSanityDeferredStartToken == loadToken,
           assetSanityAttempt.isAccepted(owner: loadToken) {
            firstFrameCover.acceptStart(callbackOwner: loadToken,
                activeOwner: coordinator.player?.activeLoadToken,
                mountGeneration: (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0,
                media: firstFrameCoverMedia, accepted: true,
                contextCurrent: !leftPlayback && playbackMutationTarget.stillOwnsCurrentContext(core: core))
        }
        guard assetSanityAttempt.isAccepted(owner: loadToken),
              assetSanityStartEffectsToken != loadToken,
              !leftPlayback, playbackMutationTarget.stillOwnsCurrentContext(core: core),
              let historyDuration = automaticHistoryDuration(owner: loadToken) else { return }
        assetSanityStartEffectsToken = loadToken
        applyTrackerResume(owner: loadToken, duration: historyDuration)
        if pendingAdvance == nil, assetSanityDeferredStartToken == loadToken,
           coordinator.player?.activeLoadToken == loadToken, let meta = curMeta {
            _ = PlaybackTitleQueue.shared.acceptStarted(playbackQueueToken, meta: meta)
        }
        rememberAcceptedSeriesChoice()
        localTrickplayCaptureBreaker.reset()
        if !isCurrentLiveStream, pendingAdvance == nil, let m = curMeta, let u = curURL {
            let ref = curDebridRef
            let rawTorrent = curIsTorrent ? curSourceStream : nil
            LastStreamStore.record(libraryId: m.libraryId, entry: .init(
                videoId: m.videoId, url: u.absoluteString, title: curTitle,
                season: m.season, episode: m.episode, name: m.name,
                poster: m.poster, type: m.type, qualityText: curHint,
                // The playing release group, so a Continue-Watching resume's prev/next keeps the SAME release
                // across episodes. tvOS skipped this defaulted argument, which left the cross-launch memory the
                // readers in HomeView/DetailView already consult permanently nil on Apple TV while the iOS twin
                // wrote it; every launch therefore started binge continuity from scratch (diag-21). Safe here
                // only because this whole record is fenced behind `pendingAdvance == nil` above, so it can never
                // pair an old URL with a new episode's group.
                bingeGroup: curBinge,
                torrent: curIsTorrent, savedAt: Date(), headers: curHeaders,
                debridService: ref?.service.rawValue,
                debridOrigin: InstalledDebridAccess.shared.playbackSlot(for: ref?.installedServiceID),
                infoHash: curIsTorrent ? rawTorrent?.infoHash : ref?.infoHash,
                debridFileId: ref?.fileId, debridTorrentId: ref?.torrentId,
                fileIdx: curIsTorrent ? rawTorrent?.fileIdx : ref?.fileIdx,
                linkSavedAt: ref != nil ? Date() : nil),
                profileID: ProfileStore.shared.activeID)
            if let played = curSourceStream, played.isUsenet {
                if UsenetReleaseMemory.shared.releaseOutcomes {
                    if let player = coordinator.player as? AVPlayerEngineController, player.activeLoadToken == loadToken,
                       player.playbackStartEvidence.renderedVideoFrame {
                        UsenetReleaseMemory.shared.recordFirstFrame(playbackURL: u.absoluteString,
                                                                   nzbURLs: played.usenetURLs, fileIdx: played.fileIdx)
                    }
                } else {
                    UsenetReleaseMemory.shared.recordPlayed(nzbURLs: played.usenetURLs, postHash: nil)
                }
            }
        }
        if !isCurrentLiveStream, let m = curMeta {
            ScrobbleCoordinator.shared.playbackStarted(
                m, position: position, duration: historyDuration,
                sessionToken: playbackSessionID
            )
        }
        publishAcceptedDurationSideEffectsIfNeeded(
            loadToken: loadToken, durationSeconds: historyDuration
        )
    }

    private func publishAcceptedDurationSideEffectsIfNeeded(
        loadToken: PlayerLoadToken?,
        durationSeconds: Double
    ) {
        if let loadToken, !audioAllowsEffects(loadToken) { return }
        let acceptedOwner = assetSanityAttempt.isAccepted(owner: loadToken) ? loadToken : nil
        guard EpisodicAssetSanityPolicy.canPublishDurationSideEffects(
            callbackOwner: loadToken,
            acceptedOwner: acceptedOwner,
            durationSeconds: durationSeconds
        ), automaticHistoryDuration(owner: loadToken) != nil else { return }
        if let m = curMeta {
            scrubThumbnails.configureCommunity(
                imdbId: m.libraryId, season: m.season, episode: m.episode,
                duration: durationSeconds, isRealDuration: true
            )
        }
        refreshSubFingerprint(force: true)
        fetchPooledSubtitles()
        fetchSkipTimestamps()
    }

    private func cancelAssetSanityObservationDeadline() {
        assetSanityObservationTask?.cancel()
        assetSanityObservationTask = nil
        assetSanityObservationToken = nil
    }

    private func armAssetSanityObservationDeadlineIfNeeded(
        loadToken: PlayerLoadToken
    ) {
        guard assetSanityObservationToken != loadToken,
              assetSanityDeferredStartToken == loadToken else { return }
        cancelAssetSanityObservationDeadline()
        assetSanityObservationToken = loadToken
        assetSanityObservationTask = Task { @MainActor in
            try? await Task.sleep(
                for: .seconds(EpisodicAssetSanityPolicy.incompleteEvidenceGraceSeconds)
            )
            guard !Task.isCancelled,
                  assetSanityObservationToken == loadToken else { return }
            guard loadToken == coordinator.player?.activeLoadToken,
                  (loadToken == committedLoadToken ||
                   (pendingAdvance?.issued == true && pendingAdvance?.loadToken == loadToken)),
                  assetSanityDeferredStartToken == loadToken else {
                cancelAssetSanityObservationDeadline()
                return
            }
            DiagnosticsLog.log(
                "player",
                "asset sanity telemetry incomplete after bounded observation; accepting exact load"
            )
            _ = acceptIncompleteAssetSanityIfCurrent(
                loadToken: loadToken,
                position: assetSanityDeferredStartPosition
            )
        }
    }

    @discardableResult
    private func acceptIncompleteAssetSanityIfCurrent(
        loadToken: PlayerLoadToken,
        position: Double
    ) -> Bool {
        guard audioAllowsEffects(loadToken) else { return false }
        guard loadToken == coordinator.player?.activeLoadToken,
              (loadToken == committedLoadToken ||
               (pendingAdvance?.issued == true && pendingAdvance?.loadToken == loadToken)) else { return false }
        // Preflight the parked advance before accepting or mutating anything. A delayed grace callback for
        // the old committed item must not alter start/watchdog state while a newer advance owns the surface.
        if let pending = pendingAdvance {
            guard pending.generation == episodeSwitchGeneration,
                  AppleRemuxRecoveryPolicy.canAcceptDeferredEvidence(
                    ownerCurrent: PlayerLoadProvenanceState.canCommit(
                    callbackToken: loadToken,
                    activeToken: coordinator.player?.activeLoadToken,
                    pendingToken: pending.loadToken
                    ),
                    pendingAdvanceExists: true,
                    callbackMatchesPending: true
                  ) else { return false }
        }
        // A late duration/track receipt may now prove a mismatch. Recheck it before accepting missing data.
        let latest = assetSanityAttempt.evaluate(owner: loadToken, evidence: assetSanityEvidence(loadToken: loadToken))
        if latest == .rejected || latest == .settled(.reject) {
            cancelAssetSanityObservationDeadline()
            handleRejectedEpisodicAsset(loadToken: loadToken)
            return false
        }
        let outcome = assetSanityAttempt.acceptIncompleteEvidence(owner: loadToken)
        switch outcome {
        case .accepted, .settled(.accept):
            cancelAssetSanityObservationDeadline()
            if latest == .accepted || outcome == .accepted,
               hopIfBelowQualityFloor(loadToken: loadToken, metadata: nil) {
                return false
            }
            if pendingAdvance != nil {
                recheckParkedAssetAfterTelemetry(loadToken: loadToken)
                return pendingAdvance == nil && committedLoadToken == loadToken && hasStartedPlaying
            }
            // Pending binge validation can hold `hasStartedPlaying` at false while evidence is incomplete.
            // Bounded acceptance proves the frame is usable, so retire the no-frame watchdogs or a healthy
            // 4K fallback can later be misclassified and hopped as if it never started.
            hasStartedPlaying = true
            loadTimeout?.cancel(); loadTimeout = nil
            recoveryDeadline?.cancel(); recoveryDeadline = nil
            avStartWatchdog?.cancel(); avStartWatchdog = nil
            publishAssetSanityStartEffectsIfNeeded(
                loadToken: loadToken, position: position
            )
            return true
        case .rejected, .settled(.reject):
            cancelAssetSanityObservationDeadline()
            return false
        case .stale, .waiting, .settled(.wait):
            return false
        }
    }

    @discardableResult
    private func settleAssetSanityIfPossible(
        loadToken: PlayerLoadToken,
        position: Double,
        metadata: PlaybackMeta? = nil,
        publishStartEffects: Bool = true
    ) -> Bool {
        guard audioAllowsEffects(loadToken) else {
            recheckParkedAssetAfterTelemetry(loadToken: loadToken)
            return false
        }
        guard loadToken == coordinator.player?.activeLoadToken,
              (loadToken == committedLoadToken ||
               (pendingAdvance?.issued == true && pendingAdvance?.loadToken == loadToken)) else { return false }
        let outcome = assetSanityAttempt.evaluate(
            owner: loadToken,
            evidence: assetSanityEvidence(loadToken: loadToken, metadata: metadata),
            awaitingPicture: decodedQualityGateApplies
                && seriesStickyKey.flatMap { SeriesSourceSticky.currentSnapshot(for: $0).resolution } != nil
        )
        switch outcome {
        case .stale:
            return false
        case .waiting, .settled(.wait):
            armAssetSanityObservationDeadlineIfNeeded(loadToken: loadToken)
            return true
        case .accepted, .settled(.accept):
            cancelAssetSanityObservationDeadline()
            if outcome == .accepted, hopIfBelowQualityFloor(loadToken: loadToken, metadata: metadata) {
                return false
            }
            if publishStartEffects, pendingAdvance == nil {
                publishAssetSanityStartEffectsIfNeeded(
                    loadToken: loadToken, position: position
                )
            }
            return true
        case .rejected:
            cancelAssetSanityObservationDeadline()
            handleRejectedEpisodicAsset(loadToken: loadToken)
            return false
        case .settled(.reject):
            cancelAssetSanityObservationDeadline()
            return false
        }
    }

    /// Re-enter the single first-frame transaction after exact pending telemetry arrives. The original
    /// rendered-frame token is required; duration or tracks alone can never manufacture playback success.
    private func recheckParkedAssetAfterTelemetry(loadToken: PlayerLoadToken?) {
        guard let loadToken, coordinator.player?.activeLoadToken == loadToken,
              assetSanityDeferredStartToken == loadToken,
              !hasStartedPlaying, !leftPlayback, playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return }
        if pendingAdvance == nil {
            guard decodedQualityGateApplies, incomingAudioInventory.owner == loadToken else { return }
        } else {
            guard let pending = pendingAdvance, pending.issued, !pending.terminal,
                  pending.generation == episodeSwitchGeneration, pending.loadToken == loadToken else { return }
        }
        handleProperty(MPVProperty.timePos,
                       PlayerTimePositionEvent(seconds: assetSanityDeferredStartPosition, loadToken: loadToken),
                       loadToken: loadToken)
    }

    /// Player teardown on disappear. Kept out of the view's modifier chain so the type checker
    /// checks it on its own instead of as part of one very large expression.
    private func handlePlayerDisappear() {
        sourceRanking.retire()
        stopGameController()
        invalidateWatchParty()
        embeddedContributionLoad?.retire(); embeddedContributionLoad = nil
        embeddedContributionTask?.cancel(); embeddedContributionTask = nil
        invalidateSubtitleAlignmentPresentation()
        TVPlaybackIdleTimer.release(playbackIdleTimerOwner)
        cancelEmptySourceRecovery()
        let integrityOwner = exitAcceptedLoadToken ?? coordinator.player?.activeLoadToken
        let assetSanityAccepted = assetSanityAttempt.isAccepted(owner: integrityOwner)
        FullscreenPlaybackGate.shared.playerDidDisappear(progressUploadHoldToken)
        RecentPlayback.shared.record(.closed, screen: progressUploadHoldToken)
        core.setPlayerActive(false)   // balance the onAppear +1; re-enables the In-Library re-decode
        VortXSyncManager.shared.releasePlaybackProgressUploads(
            owner: progressUploadHoldToken, settle: NativeForegroundSyncPolicy.PushQueue.playbackReleaseSettle)
        LoopbackPlaybackAssertion.end()   // #130: release the loopback-playback background assertion
        nextVideo.stop()
        invalidateNextEpisodePreparation(reason: "player view disappeared", keepPersistedPick: true)
        invalidateLocalTrickplayCapture()
        cancelAssetSanityObservationDeadline()
        hideTask?.cancel(); loadTimeout?.cancel(); recoveryDeadline?.cancel(); autoRetryTask?.cancel(); skipFetchTask?.cancel(); stallWatchdog?.cancel(); avStartWatchdog?.cancel(); avPostReplacementFirstFrameDeadline?.cancel(); libmpvResumeWatchdog?.cancel(); clearPostFrameResumeSeekWatchdog(); avToMPVHandoffTask?.cancel(); engineNoteTask?.cancel(); trickplayCaptureTimer?.cancel(); sleepTask?.cancel(); terminalAdvanceDeadlineTask?.cancel()
        cancelTerminalFinalityRefresh()
        cancelDirectResumeInventoryRefresh()
        invalidateEpisodeResolution()
        // Community trickplay: contribute this device's captured frames as a shared sprite-sheet
        // (first-writer-wins, background, gated; no-op if the community already had a set). Both engines
        // capture frames now (AVPlayer via AVPlayerItemVideoOutput). Independent of the engine-teardown rules below.
        if assetSanityAccepted, automaticHistoryDuration(owner: integrityOwner) != nil {
            scrubThumbnails.finishAndUploadIfNeeded(srcHeight: videoHeight)
        }
        NowPlayingCenter.clear()   // #157: drop the system Now Playing card + its transport targets on close
        if !downloadHandoffProgressFlushed {
            flushExitProgress(integrityOwner: integrityOwner, assetSanityAccepted: assetSanityAccepted)
        }
        exitAcceptedLoadToken = nil
        exitAcceptedHistoryDuration = nil
        // The engine is NOT torn down here: RootView presents the player with `.id(req.id)`, so any
        // path that mints a fresh PlaybackRequest id rebuilds the player → onDisappear → would
        // destroy an engine that's about to be reused. (In-player source picks go through switchStream
        // in place and never rebuild, but tearing the engine down on every disappear is still wrong.)
        // Teardown happens only on genuine exits (see leavePlayback()), which onClose routes through.
        // App-backgrounding is deliberately NOT a teardown trigger: tvOS suspends the app AND the
        // embedded server together, the same player stays mounted, and returning to .active resumes
        // on the same engine - closing it on .background would kill background-resume without
        // preventing any leak (an app the system kills while suspended takes the server, and every
        // engine with it, down too). In-session leaks are covered by the switch / advance / exit paths.
    }

    /// The exit progress flush, kept out of the large onDisappear closure so the type checker
    /// checks it on its own.
    private func flushExitProgress(integrityOwner: PlayerLoadToken?, assetSanityAccepted: Bool) {
        if terminalRewindGate.permitsExitProgressFlush {
            saveProgress(
                at: currentTime, thenSyncEngine: true, acceptedOwner: integrityOwner
            )   // exit flush: save, THEN pull the engine's library fresh (no-op for live)
        }
        // R9: same floor guard the periodic (:562) and saveProgress paths use. A suppressed DV-remux resume
        // restarted playback at 0, so this final flush must not regress the ENGINE resume point below where
        // the viewer actually was. saveProgress(at:) just above already cleared the floor if playback passed it.
        // Attribution gate (binge-desync fix): only write to the engine Player when it is loaded for the
        // episode curMeta names. After a binge advance whose engine re-point could not be confirmed, this
        // skips the wrong-episode flush; the correct-identity account write (saveProgress above) still lands.
        guard let position = admittedProgressPosition(currentTime, owner: integrityOwner),
              let historyDuration = automaticHistoryDuration(owner: integrityOwner) else { return }
        var clearsResumeFloor = true
        if let floor: Double = suppressedResumeFloor { clearsResumeFloor = position >= floor }
        let playingVideoID: String? = curMeta?.videoId
        let engineOwnsEpisode: Bool = enginePlayerVideoId == playingVideoID
        if terminalRewindGate.permitsExitProgressFlush,
           assetSanityAccepted, !isCurrentLiveStream, engineOwnsEpisode, clearsResumeFloor, curSourceStream?.mediaServerResumeID == nil {
            core.reportProgress(timeSeconds: position, durationSeconds: historyDuration,
                                target: playbackMutationTarget)   // flush final position (never for live)
        }
    }

    /// Whether the decoded quality floor guards the current pick (`gatesDecodedQuality`).
    private var decodedQualityGateApplies: Bool {
        recoveringWatchedRelease || EpisodicAssetSanityPolicy.gatesDecodedQuality(
            explicitPick: currentPickWasExplicit, resume: currentPlaybackIsResume,
            inPlayerAdvance: currentEpisodeIsInPlayerAdvance
        )
    }

    /// Check the accepted decoder evidence before publishing this file as the next episode.
    /// Only an eligible, untried source can replace it. A second downgrade needs a viewer choice.
    private func hopIfBelowQualityFloor(loadToken: PlayerLoadToken, metadata: PlaybackMeta?) -> Bool {
        guard loadToken == coordinator.player?.activeLoadToken, downloadedPlayback == nil,
              !leftPlayback, playbackMutationTarget.stillOwnsCurrentContext(core: core),
              let key = seriesStickyKey else { return false }
        let choice = SeriesSourceSticky.currentSnapshot(for: key)
        let floor = max(choice.resolution ?? 0, choice.measuredResolution ?? 0)
        let evidence = assetSanityEvidence(loadToken: loadToken, metadata: metadata)
        guard EpisodicAssetSanityPolicy.qualityVerdict(
            evidence: evidence, floor: floor, automatic: decodedQualityGateApplies,
            minimumHeight: choice.displayedHeight
        ) == .reject else { return false }
        let hasAlternative = !qualityFloorHopUsed && nextUntriedStream() != nil
        let decoded = EpisodicAssetSanityPolicy.decodedResolutionClass(
            width: evidence.actualWidth, height: evidence.actualHeight
        )
        DiagnosticsLog.log("binge", "decoded quality below floor decoded=\(decoded) floor=\(floor) alternative=\(hasAlternative)")
        // A rejected frame must not backfill history, reveal the cover or act as an accepted exit.
        assetSanityAttempt.invalidate()
        assetSanityDeferredStartToken = nil
        invalidateLocalTrickplayCapture()
        cancelAssetSanityObservationDeadline()
        loadTimeout?.cancel()
        recoveryDeadline?.cancel(); recoveryDeadline = nil
        hasStartedPlaying = false
        if case .hop(let requestedResume) = EpisodicAssetSanityPolicy.recovery(
            explicitPick: currentPickWasExplicit,
            continueWatching: currentPlaybackIsResume,
            hasAlternative: hasAlternative,
            originalResumeSeconds: assetSanityRequestedResume
        ) {
            qualityFloorHopUsed = true
            let viewerWasPaused = playbackDeadlineClock.isPaused
            currentTime = 0
            resumeIsMidPlayRecovery = false
            resumeSeconds = requestedResume
            if hopToNextSource(
                reason: "decoded picture below the chosen quality",
                resumeOverride: requestedResume,
                allowBeyondFailureBudget: true
            ) {
                if viewerWasPaused { coordinator.player?.pause() }
                return true
            }
        }
        // A refused replacement may already have retired this load.
        guard coordinator.player?.activeLoadToken == loadToken else { return true }
        coordinator.player?.pause()
        pendingAdvance?.terminal = true
        if pendingAdvance != nil { uncommittedIdentityBlocked = true }
        loadErrorMsg = "This stream plays below the previous episode’s resolution. Choose another source."
        presentTerminalLoadFailure()
        return true
    }

    private func handleRejectedEpisodicAsset(loadToken: PlayerLoadToken) {
        guard loadToken == coordinator.player?.activeLoadToken,
              assetSanityAttempt.isRejected(owner: loadToken) else { return }
        let originalResume = assetSanityRequestedResume
        let hasAlternative = nextUntriedStream() != nil
        let viewerWasPaused = isPaused
        DiagnosticsLog.log(
            "player",
            "rejected mismatched asset token=\(loadToken) originalResume=\(Int(originalResume))s alternative=\(hasAlternative)"
        )
        loadTimeout?.cancel()
        recoveryDeadline?.cancel()
        recoveryDeadline = nil
        invalidateLocalTrickplayCapture()
        assetSanityDeferredStartToken = nil
        cancelAssetSanityObservationDeadline()
        switch EpisodicAssetSanityPolicy.recovery(
            explicitPick: currentPickWasExplicit,
            continueWatching: currentPlaybackIsResume,
            hasAlternative: hasAlternative,
            originalResumeSeconds: originalResume
        ) {
        case .hop(let requestedResume):
            hasStartedPlaying = false
            currentTime = 0
            resumeSeconds = requestedResume
            resumeIsMidPlayRecovery = false   // the ORIGINAL stored resume, not a play head: keep the near-end guard
            if hopToNextSource(
                reason: "source returned a short audio-less preview",
                resumeOverride: requestedResume,
                allowBeyondFailureBudget: true
            ) {
                // AVPlayer resets a new logical URL to play. Restore only a genuine viewer pause,
                // after admission, so both engines preserve intent without pausing a playing replacement.
                if viewerWasPaused { coordinator.player?.pause() }
                return
            }
        case .showMismatch:
            break
        }
        // A successful hop synchronously replaces the rejected file. Do not force pause before it:
        // libmpv retains pause across loadfile, and its pause echo can become incoming episode intent.
        // Only a terminal mismatch should leave the rejected asset held on screen.
        coordinator.player?.pause()
        loadErrorMsg = "This source returned a stream that does not match the selected title."
        presentTerminalLoadFailure()
    }

    private func handleProperty(_ name: String, _ data: Any?, loadToken: PlayerLoadToken? = nil) {
        guard !loadFailed else { return }   // terminal UI owns the parked source until an accepted Retry
        if isAetherEngineActive, let loadToken, loadToken == coordinator.player?.activeLoadToken {
            aetherProgressOwner = loadToken
        }
        // A requested Aether seek position is not rendered progress or completion evidence.
        if isAetherEngineActive, name == MPVProperty.timePos,
           let event = data as? PlayerTimePositionEvent,
           event.loadToken == coordinator.player?.activeLoadToken, !event.transportSettled {
            completionEvidence.invalidateSettledPosition(owner: event.loadToken)
            watchedDwell.reset()
            return
        }
        if let loadToken, let transfer = engineSurfaceTransfer,
           transfer.accepts(observedOwner: loadToken, activeOwner: coordinator.player?.activeLoadToken,
                            currentContext: resumeSurfaceContext(engine: isAVPlayerActive ? .avPlayer : .libmpv)) {
            recoveryPauseOwner = nil
            bindIncomingTransportIntent(to: loadToken)
            if enginePauseForSurface(engine: isAVPlayerActive ? .avPlayer : .libmpv) {
                recoveryPauseOwner = loadToken
                recoveryPauseTarget = resumeSeconds ?? currentTime
                recoveryPauseIntent = true
                coordinator.player?.pause()
            }
            engineSurfaceTransfer = nil
        }
        if loadToken == recoveryPauseOwner, loadToken == coordinator.player?.activeLoadToken,
           name == MPVProperty.timePos, recoveryPauseIntent, !appliedResume {
            maybeResume()
        }
        if let loadToken, loadToken == recoveryPauseOwner,
           loadToken == coordinator.player?.activeLoadToken,
           name == MPVProperty.timePos, let event = data as? PlayerTimePositionEvent,
           event.loadToken == loadToken, event.transportSettled,
           abs(event.seconds - recoveryPauseTarget) <= 2 {
            recoveryPauseOwner = nil
            if recoveryPauseIntent { coordinator.player?.pause() }
        }
        if let loadToken, loadToken == coordinator.player?.activeLoadToken {
            adoptResumeSurfaceIfCurrent(loadToken: loadToken)
            firstFrameCover.bind(owner: loadToken,
                mountGeneration: (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0,
                media: firstFrameCoverMedia)
            // AV callbacks are generation-fenced by the engine; mpv uses a fresh token per mount.
            completionEvidence.begin(owner: loadToken,
                                     mountGeneration: (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0)
            beginAssetSanityAttemptIfNeeded(
                loadToken: loadToken,
                requestedResumeOrigin: avSurfaceResumeOrigin
                    ?? (hasStartedPlaying ? currentTime : (resumeSeconds ?? 0))
            )
            if name == MPVProperty.duration, let seconds = data as? Double {
                completionEvidence.recordDuration(seconds, owner: loadToken)
                if pendingAdvance?.issued != true, supersededAdvance == nil,
                   automaticHistoryDuration(owner: loadToken) != nil,
                   let source = TrickplayCaptureSource(player: coordinator.player, loadToken: loadToken) {
                    scrubThumbnails.observeNativeCaptureDuration(seconds, source: source)
                }
            } else if name == MPVProperty.timePos, let event = data as? PlayerTimePositionEvent,
                      event.loadToken == loadToken {
                completionEvidence.recordPosition(
                    event.seconds, owner: loadToken, transportSettled: event.transportSettled)
            }
        }
        if pendingAdvance == nil, supersededAdvance == nil,
           let loadToken, loadToken == coordinator.player?.activeLoadToken {
            committedLoadToken = loadToken
        }
        if name == MPVProperty.duration, let value = data as? Double,
           !callbackBelongsToCommittedMedia(loadToken) {
            if pendingAdvance?.issued == true, loadToken == pendingAdvance?.loadToken {
                pendingAdvance?.deferredDuration = value
                recheckParkedAssetAfterTelemetry(loadToken: loadToken)
            } else if supersededAdvance?.pending.issued == true,
                      loadToken == supersededAdvance?.pending.loadToken {
                supersededAdvance?.pending.deferredDuration = value
            }
            return
        }
        if name == MPVProperty.trackList, !callbackBelongsToCommittedMedia(loadToken) {
            if pendingAdvance?.issued == true, loadToken == pendingAdvance?.loadToken {
                pendingAdvance?.deferredTrackList = true
                recheckParkedAssetAfterTelemetry(loadToken: loadToken)
            } else if supersededAdvance?.pending.issued == true,
                      loadToken == supersededAdvance?.pending.loadToken {
                supersededAdvance?.pending.deferredTrackList = true
            }
            return
        }
        switch name {
        case MPVProperty.pausedForCache:
            if let loadToken, loadToken != coordinator.player?.activeLoadToken { return }
            if let b = data as? Bool {
                if b { watchedDwell.reset() }
                let startedBuffering = b && !buffering
                buffering = b
                if startedBuffering {
                    recordRapidBufferingStartIfEligible()
                }
            }
        case MPVProperty.pause:
            if let loadToken, loadToken != coordinator.player?.activeLoadToken { return }
            if let paused = data as? Bool, paused { watchedDwell.reset() }
            // play()/pause() emit MPVProperty.pause optimistically and the KVO echo then arrives with the same
            // value, so gate every side effect on a real change: the scrobble pause/resume, saveProgress and
            // reportProgress must fire once per press, not twice (this also collapses the pre-existing KVO
            // double-fire). The idle timer instead belongs to viewer intent: startup/rebuffering and
            // AV-to-MPV teardown may report pause=true even though the viewer still wants playback.
            refreshPlaybackIdleTimer()
            if let b = data as? Bool, b != isPaused {
                isPaused = b
                if b {
                    localNNTPStallRecovery.suspend()
                    if let loadToken {
                        suspendAVPostReplacementFirstFrameDeadlineIfOwned(by: loadToken)
                    }
                    resetRapidBufferingRecovery(reason: "user pause")
                    // EOF may have already admitted the next episode. Carry this late user pause into that
                    // replacement rather than letting its default-playing controller restart the series.
                    if playbackDeadlineClock.isPaused, let pending = pendingAdvance {
                        queueIncomingTransportIntent(paused: true)
                        if let token = pending.loadToken { bindIncomingTransportIntent(to: token) }
                    }
                } else if let loadToken {
                    resumeAVPostReplacementFirstFrameDeadlineIfOwned(by: loadToken)
                }
                // Playing again holds progress-only sync uploads until the next pause or close.
                if !b { VortXSyncManager.shared.holdPlaybackProgressUploads(owner: progressUploadHoldToken) }
                // #157: reflect play/pause on the system card AT ONCE. The play head stops ticking while
                // paused, so without this the published rate would stay at "playing" and the Control Center
                // clock would keep running against a frozen picture.
                refreshNowPlaying(force: true)
                // External sync (Trakt) live scrobble pause/resume, ADDED ALONGSIDE the existing persistence
                // below (which is unchanged). Fail-soft + gated inside the coordinator; a no-op with empty
                // creds. SIMKL has no live scrobble, so it is skipped by capability.
                if callbackBelongsToCommittedMedia(loadToken),
                   assetSanityAttempt.isAccepted(owner: loadToken),
                   let historyDuration = automaticHistoryDuration(owner: loadToken),
                   !isCurrentLiveStream, let m = curMeta {
                    let pos = max(currentTime, suppressedResumeFloor ?? 0)
                    if b { ScrobbleCoordinator.shared.playbackPaused(m, position: pos, duration: historyDuration, sessionToken: playbackSessionID) }
                    else { ScrobbleCoordinator.shared.playbackResumed(m, position: pos, duration: historyDuration, sessionToken: playbackSessionID) }
                }
                if b {
                    saveProgress(at: currentTime)   // persist on pause
                    // Keep the ENGINE's library copy in step too (same floor rule as the 20s tick).
                    // The engine previously only heard the throttled tick + the exit flush, so its
                    // copy could lag far behind the account writes - and any engine-side push (the
                    // watched/unwatched toggle, a sync) then resurrected that stale position over
                    // the newer account value (the "unmarked watched, an old scrub position came
                    // back" report). Engine dispatches are ordered, so this can never race backward.
                    if assetSanityAttempt.isAccepted(owner: loadToken),
                       let position = admittedProgressPosition(currentTime, owner: loadToken),
                       let historyDuration = automaticHistoryDuration(owner: loadToken),
                       !isCurrentLiveStream, enginePlayerVideoId == curMeta?.videoId, curSourceStream?.mediaServerResumeID == nil,
                       suppressedResumeFloor == nil || position >= (suppressedResumeFloor ?? 0) {
                        core.reportProgress(timeSeconds: position, durationSeconds: historyDuration,
                                            target: playbackMutationTarget)
                    }
                    // The engine writes position ticks at most every 30 s; make this one durable now.
                    core.flushNativeProgress()
                    // A pause uploads the progress held while playing once it has lasted the pause settle
                    // (held again on play, above, so a short pause uploads nothing).
                    VortXSyncManager.shared.releasePlaybackProgressUploads(
                        owner: progressUploadHoldToken, settle: NativeForegroundSyncPolicy.PushQueue.playbackPauseSettle)
                } else if pendingBoundaryAdvanceAfterPlay {
                    pendingBoundaryAdvanceAfterPlay = false
                    autoAdvance()
                }
            }
            // A duplicate false echo may release one deferred foreground request; the helper still
            // requires the exact load and an unpaused user clock. Scrobbles remain change-gated above.
            if let b = data as? Bool, !b { resumeDeferredForegroundMountRevalidation() }
        case MPVProperty.timePos:
            if let event = data as? PlayerTimePositionEvent,
               PlayerLoadProvenanceState.accepts(
                callbackToken: event.loadToken,
                activeToken: coordinator.player?.activeLoadToken
               ) {
                let d = event.seconds
                updateWatchedDwell(with: event)
                guard d.isFinite, d >= 0 else { return }
                // Recovery retains the last settled position; the UI can still show raw seek targets.
                if event.positionSettled {
                    lastRawTimePos = d
                    lastRawTimePosOwner = event.loadToken
                    lastRawTimePosMountGeneration = (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0
                }
                // An optimistic target may already have cleared the UI snap guard. Resume completion
                // must also be checked independently when the later settled sample arrives.
                if event.transportSettled, let target = postFrameResumeSeekWatchdogTarget,
                   postFrameResumeSeekWatchdogOwner == event.loadToken,
                   abs(d - target) <= inFlightSeekSnapRadius {
                    settlePostFrameResumeSeekIfOwned(target: target, loadToken: event.loadToken)
                }
                if pendingAdvance?.issued != true, supersededAdvance == nil {
                    committedLoadToken = event.loadToken
                }
                let supersededTick = supersededAdvance?.pending.issued == true
                    && event.loadToken == supersededAdvance?.pending.loadToken
                if supersededTick { return }
                let avStartEvidence = (coordinator.player as? AVPlayerEngineController)?.playbackStartEvidence
                if pendingAdvance?.issued == true,
                   event.loadToken == pendingAdvance?.loadToken,
                   ApplePlaybackStartPolicy.shouldIgnoreIssuedAdvanceTick(
                    positionSeconds: d,
                    positionSettled: event.transportSettled,
                    avPlayerEvidence: avStartEvidence
                   ) { return }
                // Publish-at-first-frame guard: a tick of the OUTGOING file during an advance's resolve
                // window (the incoming load has NOT been handed to the player yet, so the previous episode
                // is still the one rendering) must not be mistaken for the incoming episode's first frame.
                // Skip only the start-of-playback block; the normal tick handling below still runs, and its
                // attribution reads (`curMeta`) still name the outgoing episode - exactly what is playing.
                let outgoingResolveTick = pendingAdvance != nil && pendingAdvance?.issued != true
                if ApplePlaybackStartPolicy.hasStarted(
                    positionSeconds: d,
                    positionSettled: event.transportSettled,
                    avPlayerEvidence: avStartEvidence),
                   !hasStartedPlaying, !outgoingResolveTick {            // playback actually began
                    if let pending = pendingAdvance {
                        guard pending.generation == episodeSwitchGeneration,
                              PlayerLoadProvenanceState.canCommit(
                            callbackToken: event.loadToken,
                            activeToken: coordinator.player?.activeLoadToken,
                            pendingToken: pending.loadToken
                        ) else { return }
                    }
                    let startupResume = resumeSeconds.map {
                        String(format: "%.3f", $0)
                    } ?? "nil"
                    DiagnosticsLog.log(
                        "playback",
                        String(
                            format: "first frame position=%.3fs lane=%@ resume=%@ autoSkip=%@",
                            d,
                            coordinator.player?.diagnosticLane ?? "unknown",
                            startupResume,
                            autoSkipDelaySeconds > 0 ? "on" : "off"
                        )
                    )
                    assetSanityDeferredStartToken = event.loadToken
                    assetSanityDeferredStartPosition = d
                    guard admitIncomingEpisodeAudio(loadToken: event.loadToken) else { return }
                    hasStartedPlaying = true
                    rearmAVStallWatchdogItemGenerationIfOwned(by: event.loadToken)
                    cancelAVPostReplacementFirstFrameDeadlineIfOwned(by: event.loadToken)
                    applyIncomingTransportIntentIfOwned(by: event.loadToken)
                    // A real frame from the same-source fallback completes its recovery obligation. Clearing
                    // this before any later callbacks makes a retired watchdog inert for this source.
                    directAVNoFrameRecovery = nil
                    libmpvStartupNudgeIssued = false
                    firstFrameRenderedAt = ProcessInfo.processInfo.systemUptime
                    RecentPlayback.shared.record(.started, screen: progressUploadHoldToken)
                    // Deferred libmpv resume seek: the pipeline is now warm (first frame rendered), so this lands
                    // as an ordinary scrub instead of the cold pre-first-frame seek that wedged video output.
                    // AVPlayer never stashes one (its resume is a pre-mount remux origin), so this is a no-op there.
                    if let t = pendingLibmpvResumeSeek {
                        pendingLibmpvResumeSeek = nil
                        if permitsDecoderResumeSeek {
                            coordinator.player?.seekForResume(to: t)
                            armPostFrameResumeSeekWatchdog(target: t, owner: event.loadToken)
                        } else {
                            reconcileUnavailableResume(target: t, actualPosition: d, owner: event.loadToken)
                        }
                    }
                    // FIRST-FRAME COMMIT (binge-desync fix): the incoming episode's file actually rendered,
                    // so publish the advance NOW, before anything below (the LastStreamStore record, the
                    // scrobble start) reads curMeta. enginePlayerVideoId was already re-pointed at
                    // engine-load time; publishing curMeta here is what OPENS its `==` gates (the pause
                    // persist, the ~20s periodic tick, and the exit flush all compare against curMeta), so
                    // the engine writes, the display identity, and the stream store all move as one.
                    let deferredDuration = pendingAdvance?.deferredDuration
                    let deferredTrackList = pendingAdvance?.deferredTrackList == true
                    let pendingAdvanceMetadata = pendingAdvance?.meta
                    let validatingPendingAdvance = pendingAdvanceMetadata != nil
                    // Validate while the incoming identity is still parked. A short audio-less preview can
                    // render one frame; committing first made the decoy current before mismatch recovery.
                    assetSanityDeferredStartToken = event.loadToken
                    assetSanityDeferredStartPosition = d
                    guard settleAssetSanityIfPossible(
                        loadToken: event.loadToken,
                        position: d,
                        metadata: pendingAdvanceMetadata,
                        publishStartEffects: !validatingPendingAdvance
                    ) else { return }
                    if validatingPendingAdvance {
                        guard assetSanityAttempt.isAccepted(owner: event.loadToken) else {
                            hasStartedPlaying = false
                            return
                        }
                        guard commitPendingAdvanceOnFirstFrame(loadToken: event.loadToken) else { return }
                        publishAssetSanityStartEffectsIfNeeded(
                            loadToken: event.loadToken, position: d
                        )
                    }
                    if let deferredDuration {
                        handleProperty(MPVProperty.duration, deferredDuration, loadToken: event.loadToken)
                    }
                    if deferredTrackList {
                        handleProperty(MPVProperty.trackList, nil, loadToken: event.loadToken)
                    }
                    if let m = curMeta {
                        onPlaybackIdentityCommitted(m)
                    }
                    loadTimeout?.cancel(); recoveryDeadline?.cancel(); recoveryDeadline = nil; loadFailed = false
                    avStartWatchdog?.cancel(); avStartWatchdog = nil   // a playable frame arrived: cancel the AVPlayer fallback
                    libmpvResumeWatchdog?.cancel(); libmpvResumeWatchdog = nil   // the deferred resume landed on a warm pipeline: cancel its safety net
                    // [dv] time-to-first-frame for the watchdog trail (one-shot: armedAt self-clears). Only
                    // the remux lane logs it; the mpv lane / plain AVPlayer starts are not the diag target.
                    if let armed = avWatchdogArmedAt {
                        avWatchdogArmedAt = nil
                        if (coordinator.player as? AVPlayerEngineController)?.isRemuxMounted == true {
                            DiagnosticsLog.log("dv", String(format: "remux first frame in %.1fs (start watchdog disarmed)", Date().timeIntervalSince(armed)))
                        }
                    }
                    autoRetryCount = 0
                    // The old mount can render while a provider URL is being refreshed. Its first frame
                    // cannot cancel the resolver (or the user's joined engine switch) in this shared slot.
                    if !nativeDebridFreshLinkRecovery.freshLinkInFlight {
                        reconnecting = false
                        autoRetryTask?.cancel()
                    }
                    applyDefaultVolume()            // D5: start at the user's saved "Default volume" (the launch mount begins at 100%)
                    if let mounted = coordinator.player as? MPVMetalViewController,
                       mounted.activeLoadToken == event.loadToken,
                       StreamRanking.isDolbyVision(curHint ?? "") {
                        showEngineNote("Source tagged Dolby Vision. Playing on VortX Player.")
                    }
                    // #157: register this playback with the system. Until this landed the Apple TV held an
                    // active .playback audio session while telling the OS nothing was playing, so the Control
                    // Center Now Playing card was empty and no system-level transport reached the player.
                    // Wired ONCE per playback at first frame (the same moment iOS wires it); the position and
                    // state then ride the ordinary tick / pause handlers below. Seeks go through the engine
                    // RELATIVE/ABSOLUTE calls so they always act on the LIVE position, never a captured one.
                    NowPlayingCenter.wireCommands(
                        play: { viewerPlay(shareWithParty: true) },
                        pause: { viewerPause(shareWithParty: true) },
                        togglePause: { viewerToggle() },
                        seekBy: { delta in seek(delta) },
                        seekTo: { position in issueSeek(to: position, reason: "system-seek") },
                        stepSeconds: seekStepSeconds,
                        canScrub: NowPlayingPolicy.allowsScrubbing(duration: duration, isLive: isCurrentLiveStream))
                    refreshNowPlaying(at: d, force: true)   // publish the card immediately, not on the next tick
                    fetchPooledSubtitles()          // community-subtitle pool (P2/P3), fail-soft + gated
                    uploadEmbeddedSubtitlesIfNeeded()   // best-effort pooling of the file's own text tracks (P4)
                    // Add-on subtitles were fetched only from the `duration` event, which a debrid direct-HTTP
                    // MKV frequently never delivers, so the panel's "From add-ons" section stayed empty for
                    // exactly that content. Fetch at playback start too (key-latched, so at most one real
                    // fetch runs); the duration-event call remains for streams that deliver it first.
                    fetchAddonSubtitles()
                }
                // Seek-in-flight guard (see the state declaration): drop stale pre-seek ticks so they
                // cannot clobber the freshly committed position; everything downstream of a tick
                // (progress saves, watched-at-90%, skip spans) waits with it. The RAW position is recorded
                // first so the post-first-frame resume watchdog can still see the real playhead.
                if let target = inFlightSeekTarget {
                    let landedNearTarget = abs(d - target) <= inFlightSeekSnapRadius
                    if landedNearTarget
                        || Date().timeIntervalSinceReferenceDate - inFlightSeekIssuedAt > inFlightSeekSettleWindow {
                        inFlightSeekTarget = nil   // settled near the target, or the window expired: trust ticks again
                        if landedNearTarget && event.transportSettled {
                            // The deferred resume obligation is complete. Retire its watchdog now, while
                            // the landed tick still proves the target, so a later user seek backward cannot
                            // make the old target look failed when the 12-second task wakes.
                            settlePostFrameResumeSeekIfOwned(
                                target: target,
                                loadToken: event.loadToken
                            )
                        }
                    } else {
                        return
                    }
                }
                currentTime = d
                if assetSanityDeferredStartToken == event.loadToken,
                   !assetSanityAttempt.isAccepted(owner: event.loadToken),
                   !assetSanityAttempt.isRejected(owner: event.loadToken),
                   !settleAssetSanityIfPossible(
                    loadToken: event.loadToken, position: d
                   ) {
                    return
                }
                maybeLogFrameDropReceipt()
                // Durationless-stream fallback (the "watch position never saved / no resume on some
                // debrid MKVs" report): many debrid direct-HTTP MKVs never DELIVER mpv's `duration`
                // EVENT, yet the property itself reads fine (the subtitle-fingerprint path already
                // relies on that). Everything downstream keys off `duration > 0` - the resume seek,
                // the ~20s progress saves, watched-at-90%, Up Next - so those streams lost their watch
                // position entirely and always restarted from 0. Poll the engine each (coalesced) tick
                // until a real value lands and route it through the same handling as the event; one C
                // property read at ~2-4 Hz, and it stops the moment duration is known. The AVPlayer
                // engine returns 0 here (it delivers its duration event reliably), so this is mpv-only.
                if completionEvidence.observedDuration(owner: event.loadToken) == nil,
                   !isCurrentLiveStream,
                   let engineDur = coordinator.player?.editionDurationSeconds(), engineDur.isFinite, engineDur > 0 {
                    handleProperty(MPVProperty.duration, engineDur, loadToken: event.loadToken)
                    guard event.loadToken == coordinator.player?.activeLoadToken else { return }
                }
                let assetSanityAccepted = assetSanityAttempt.isAccepted(owner: event.loadToken)
                let historyDuration = automaticHistoryDuration(owner: event.loadToken)
                if hasStartedPlaying, assetSanityAccepted, historyDuration != nil,
                   pendingAdvance == nil, supersededAdvance == nil {
                    if assetSanityStartEffectsToken != event.loadToken,
                       assetSanityDeferredStartToken == event.loadToken {
                        // Duration or matching title metadata can arrive after the first frame.
                        publishAssetSanityStartEffectsIfNeeded(
                            loadToken: event.loadToken, position: assetSanityDeferredStartPosition
                        )
                    } else if observedAudioLanguage == nil, incomingEpisodeChoice == nil, !leftPlayback,
                              metadataRetry.shouldRetryAudio(owner: event.loadToken, now: ProcessInfo.processInfo.systemUptime),
                              playbackMutationTarget.stillOwnsCurrentContext(core: core) {
                        rememberAcceptedSeriesChoice()
                    }
                }
                updateCurrentSkip(at: d)
                // #157: keep the system Now Playing card's clock honest. Self-throttling, so this is a couple
                // of pushes a second at most, not one per 4 Hz tick (the system extrapolates the play head
                // from the last elapsed+rate pair it was given). A duration that only lands mid-playback
                // (durationless debrid MKVs) also turns the system's position controls on at that moment.
                refreshNowPlaying()
                NowPlayingCenter.setScrubbingEnabled(
                    NowPlayingPolicy.allowsScrubbing(duration: duration, isLive: isCurrentLiveStream))
                // Ensure the community key is provisioned off meta.runtime the moment the behind-playback
                // meta lands (idempotent; no-op once keyed), so capture starts even without a duration event.
                if assetSanityAccepted { configureCommunityTrickplayProvisional() }
                maybeCaptureLocalTrickplay(at: d)
                // Live: no progress is persisted (saveProgress no-ops) and nothing is reported
                // to the engine - a live stream has no meaningful watch position.
                if assetSanityAccepted, !isCurrentLiveStream, let historyDuration,
                   (lastSaved < 0 || abs(d - lastSaved) >= 20 || pendingAetherSeekProgressOwner == event.loadToken) {   // persist ~every 20s
                    pendingAetherSeekProgressOwner = nil
                    lastSaved = d
                    saveProgress(at: d)
                    // Attribution gate (binge-desync fix): this ~20s periodic tick is the highest-frequency
                    // engine writer, so it must honor the same identity gate as the pause-persist (:641) and
                    // exit-flush (:504) sites. Only write to the engine Player when it is loaded for the
                    // episode curMeta names; after a binge advance whose re-point could not be confirmed, a
                    // missed re-point degrades to no engine write (the account write from saveProgress still
                    // lands) rather than clobbering the previous episode's position with a fresh mtime.
                    // Same floor as saveProgress: a remux replay that restarted at 0 (suppressed resume) must
                    // not regress the ENGINE library's resume point either, until playback passes it.
                    if enginePlayerVideoId == curMeta?.videoId, curSourceStream?.mediaServerResumeID == nil,
                       suppressedResumeFloor == nil || d >= (suppressedResumeFloor ?? 0) {
                        core.reportProgress(timeSeconds: d, durationSeconds: historyDuration,
                                            target: playbackMutationTarget)   // engine progress
                    }
                }
                // ~60s in → the user is really watching this: auto-add to the Library (D8) + send the anon
                // fleet watch ping (D9), once per playback. Idempotent + gated (D8 setting + per-profile dedup;
                // D9 MoatConsent + per-title/day dedup); skipped for live and ad-hoc plays.
                if assetSanityAccepted, historyDuration != nil, !autoAddedThisPlayback,
                   !isCurrentLiveStream, d >= 60, let m = curMeta {
                    autoAddedThisPlayback = true
                    LibraryAutoAdd.addIfNeeded(meta: m, core: core, enabled: autoAddLibrary,
                                               target: playbackMutationTarget)
                    // Resolve a tmdb:… hub/catalog id to its tt identity first (fire-and-forget on a cache
                    // miss) so those plays feed the pool too; a tt id still pings inline. Never blocks.
                    WatchSignalClient.pingResolvingTMDB(contentId: m.libraryId, type: m.type, seriesHint: m.season != nil)
                }
                // Prefetch + rank the next episode once we're clearly committed to this one: past the halfway
                // mark when the duration is known, or after ~2 min of playback when it ISN'T. Many debrid MKVs
                // (the 4K remuxes the owner watches) never emit mpv's `duration` event, so the duration>0
                // triggers alone never fired for them and the next episode never prewarmed - the "next episode
                // used to prefetch/prewarm, now it cold-starts" regression. preload/warm are idempotent per ep.
                if assetSanityAccepted,
                   NextEpisodePreloadPolicy.isCommitted(position: d, duration: duration) {
                    preloadNextIfNeeded()
                }
                updateNextVideo(position: d, accepted: assetSanityAccepted)
                // Wake the provider (ranged read of the preloaded source) only in the final six minutes.
                if assetSanityAccepted,
                   NextEpisodePreloadPolicy.isTransportWarmEligible(
                    position: d,
                    duration: duration
                   ) {
                    warmNextIfReady()
                    keepPreparedTorrentWarmIfDue()
                    refreshPreparedTransportIfDue()
                    armBingePrefetchIfEligible(position: d)
                }
            }
        case MPVProperty.seekable:
            guard let loadToken, loadToken == coordinator.player?.activeLoadToken else { return }
            if let value = data as? Bool { isSeekable = value }
        case MPVProperty.videoParamsSigPeak:
            if let p = data as? Double { isHDR = p > 1.0 }
        case MPVProperty.videoParamsGamma:
            refreshMetadataFacts(loadToken: loadToken)
        case MPVProperty.duration:
            if let d = data as? Double {
                if d != duration || !d.isFinite || d <= 0 { watchedDwell.reset() }
                duration = d
                retireUnusableSkipLookupDuration(loadToken: loadToken, durationSeconds: d)
                maybeResume(); refreshSkipSegments(); fetchSkipTimestamps(); fetchAddonSubtitles()
                // Re-apply the persisted aspect-ratio pick on every (re)load, the same iOS does (aspect
                // parity: a tvOS pick previously reset to Fit on the next source or episode).
                if !appliedSize, d > 0 {
                    appliedSize = true
                    coordinator.player?.setVideoSize(videoSize)
                }
                // The real duration sharpens the community trickplay key and subtitle release fingerprint,
                // but only after the exact load has passed asset sanity. A rejected short preview can share the
                // episode's local cache key, so publishing its duration here would poison the replacement load.
                publishAcceptedDurationSideEffectsIfNeeded(
                    loadToken: loadToken, durationSeconds: d
                )
                if let loadToken,
                   assetSanityDeferredStartToken == loadToken,
                   !settleAssetSanityIfPossible(
                    loadToken: loadToken,
                    position: assetSanityDeferredStartPosition
                   ) {
                    return
                }
            }
        case MPVProperty.demuxerCacheTime:
            // Buffered-ahead edge (absolute seconds) for the YouTube-style grey scrubber band. Fail-soft:
            // ignore non-finite / behind-playhead values so the band never jumps backward or breaks.
            if let d = data as? Double, d.isFinite, d >= currentTime { bufferedTime = d }
        case "vortx-owned-subtitle-state":
            guard callbackBelongsToCommittedMedia(loadToken) else { return }
            refreshTracks()
            if showOptions { refreshPanelRowsPreservingAccessibilityFocus() }
        case MPVProperty.trackList:
            refreshTracks()
            if let loadToken, callbackBelongsToCommittedMedia(loadToken) {
                assetSanityTrackListToken = loadToken
            }
            let summary = coordinator.player?.mediaSummary()
            videoWidth = summary?.width ?? 0; videoHeight = summary?.height ?? 0; audioCodec = summary?.audioCodec ?? ""
            audioChannels = summary?.audioChannels ?? 0
            refreshMetadataFacts(loadToken: loadToken)
            // Gap A (#76): on AVPlayer, chapters() is [] at readyToPlay (loadChapters is async) and the engine
            // re-emits trackList once they resolve, so re-pull skip candidates + scrubber chapter marks here.
            // On libmpv chapters() is already synchronous at duration, so this is a cheap no-op re-run there.
            refreshSkipSegments()
            let firstAutomaticTrackPass = !appliedAutoTracks
            if firstAutomaticTrackPass, !(audioTracks.isEmpty && subtitleTracks.isEmpty) {
                appliedAutoTracks = true
                let langs = subtitleTracks.map { langName($0.lang) }.joined(separator: ",")
                VXProbe.log("subs", "subs available n=\(subtitleTracks.count) langs=\(langs)")
            }
            // AVPlayer and mpv may publish audio and subtitle topology in separate events. Defaults remain
            // one-shot, while recovery choices are retried on every owned track-list publication until the
            // matching media type can act; this prevents audio-first delivery from consuming a subtitle pick.
            if firstAutomaticTrackPass || pendingAudioReapply != nil || pendingSubtitleReapply != nil {
                autoSelectTracks(applyAutomaticSelections: firstAutomaticTrackPass)
            }
            if let loadToken,
               assetSanityDeferredStartToken == loadToken,
               !settleAssetSanityIfPossible(
                loadToken: loadToken,
                position: assetSanityDeferredStartPosition
               ) {
                return
            }
        case MPVProperty.endFileError:
            switch terminalAction(for: loadToken, kind: .error) {
            case .handleCommitted:
                break
            case .handlePending:
                pendingAdvance?.terminal = true
                uncommittedIdentityBlocked = true
            case .markSupersededTerminal:
                supersededAdvance?.pending.terminal = true
                uncommittedIdentityBlocked = true
                return
            case .ignoreOutgoingError, .ignoreStale:
                return
            case .persistOutgoingCompletionOnly:
                return
            }
            if let exhaustion = data as? SeekEOFRecoveryExhaustion,
               handleExhaustedSeekEOFRecovery(exhaustion, loadToken: loadToken) { return }
            // The remux failure and AVFoundation's resulting item failure can arrive separately.
            // Once this exact empty load is waiting for alternatives, a second error must not
            // reopen its dead URL through the ordinary decoder-demotion path.
            if let owner = emptySourceRecoveryOwner, owner == currentEmptySourceRecoveryOwner {
                return
            }
            // Stale event from the just-dismounted AVPlayer engine after a user engine switch / demote: a KVO
            // .failed queued on the main thread can land AFTER the surface swap. Swallow it (and DON'T cancel
            // the fresh mpv load's watchdog) when the AV engine is no longer the mounted one, so it never burns
            // the retry budget, hops sources, or kills the load timeout while the user's chosen mpv engine is
            // loading fine. Mirrors iOS PlayerScreen's avDemotedAt grace.
            // W2-A item 3a: `endFileError` is a SHARED channel (AVPlayerEngine emits on it, so does libmpv), so
            // the two conditions above cannot separate the outgoing engine's stale error from the INCOMING
            // engine's own fast, honest failure - and eating the latter costs the whole post-demote timeout on a
            // url libmpv already rejected. Only an event PROVEN to come from a different load than the dismounted
            // AVPlayer's escapes the grace. Untagged events, or a demote whose outgoing token we never captured,
            // keep today's swallow: that is the fail-open direction this grace was added for.
            let provenFromIncomingEngine: Bool = {
                guard let loadToken, let outgoing = demotedEngineLoadToken else { return false }
                return loadToken != outgoing
            }()
            if let t = engineSwitchedAt, Date().timeIntervalSince(t) < 2,
               !(coordinator.player is AVPlayerEngineController),
               !provenFromIncomingEngine {
                DiagnosticsLog.log("dv", "endFileError swallowed stage=outgoing-stale class=\(safeFailureClass((data as? String) ?? ""))")
                break
            }
            if provenFromIncomingEngine, let t = engineSwitchedAt, Date().timeIntervalSince(t) < 2 {
                DiagnosticsLog.log(
                    "dv",
                    "endFileError inside the post-switch grace but from the INCOMING engine's own load "
                        + "(not the dismounted AVPlayer) -> handled class=\(safeFailureClass((data as? String) ?? ""))")
            }
            if !isAVPlayerActive, !hasStartedPlaying,
               let recovery = directAVNoFrameRecovery,
               recovery.url == (curURL ?? url),
               recovery.episodeGeneration == episodeSwitchGeneration,
               recovery.sourceGeneration == sourceSwitchGeneration,
               recovery.resumeGeneration == resumeRetryGeneration,
               recovery.mpvLoadToken == loadToken,
               loadToken == coordinator.player?.activeLoadToken {
                loadTimeout?.cancel()
                directAVNoFrameRecovery = nil
                DiagnosticsLog.log(
                    "playback",
                    "fallback attempt=\(recovery.attemptID) stage=mpv-terminal outcome=no-first-frame")
                // A viewer-selected source and a saved Continue-Watching source retain their established
                // in-place / one-time re-resolution policy. Automatic playback otherwise hops immediately:
                // the AV and MPV attempts already consumed this source's one bounded opportunity.
                if recoverCurrentNativeDebridLink(reason: "fallback MPV produced no frame") {
                    return
                }
                if currentPickWasExplicit {
                    loadErrorMsg = "This source didn't produce playable media. Choose another source."
                    presentTerminalLoadFailure()
                    return
                }
                if hopToNextSource(reason: "fallback MPV produced no frame") { return }
                if loadErrorMsg.isEmpty { loadErrorMsg = "This source did not produce playable media." }
                presentTerminalLoadFailure()
                return
            }
            if finalTransportFallback.takeFallback(failedOwner: loadToken, hasStartedPlaying: hasStartedPlaying) {
                // The prepared final URL did not open (expired, refused): reopen the add-on link once before
                // the ordinary retry and hop ladder spends any of its budget.
                DiagnosticsLog.log("binge", "final transport open failed; reopening the add-on link")
                retryLoad(resetAutoRetries: false)
                return
            }
            loadTimeout?.cancel()
            if !hasStartedPlaying {
                let failureMessage = (data as? String) ?? ""
                // A strict low-resolution, audio-less, non-DV classification is not a decoder fallback case.
                // It is the wrong asset behind a DV-ranked source, so preserve the typed reason and move the
                // existing automatic path to another source instead of reopening the same preview in libmpv.
                if DVPlaybackPolicy.isSourceCapabilityMismatch(failureMessage) {
                    handleLoadFailure(failureMessage)
                    return
                }
                // #76: an AVPlayer item failure before playback started (e.g. a Profile 7 DV remux or a
                // Matroska AVFoundation cannot demux) demotes to libmpv IN PLACE: flipping `avEngineFailed`
                // re-renders `playerSurface` to the mpv surface on the SAME view, which re-loads the stream.
                // This is the true last resort the owner asked for, replacing the heavyweight forceMPV window
                // rebuild for the common case. Genuine mpv failures fall through to the existing recovery.
                // The engine consumes one exact CoreMedia -12927 on a healthy DV mount and mounts its explicit
                // HDR-only recovery item before it emits endFileError. Reaching this chrome edge therefore
                // means recovery was unavailable or already failed, so demotion is final and loop-free.
                // A terminal zero-packet source (the remux pre-scan proved EOF before any timestamped
                // base-video packet) can never produce a frame on libmpv either: it is the same dead bytes,
                // not a decoder problem. Hop to the next source instead of burning a demote on a second
                // engine that is guaranteed to fail the same way.
                if !hasStartedPlaying, RemuxFirstPacketFailure.isTerminalZeroPacket(failureMessage) {
                    DiagnosticsLog.log("dv", "endFileError terminal zero-packet source -> hop instead of demote class=\(safeFailureClass(failureMessage))")
                    recoverEmptySourceAfterSettlement()
                    return
                }
                if demoteAVPlayerToMPV() { return }
                if demoteAetherToMPV(reason: failureMessage) { return }
                handleLoadFailure((data as? String) ?? "")
            } else if isAetherEngineActive {
                // A mid-play AetherEngine failure replays the same source on libmpv at the play head.
                let midPlayAetherFailureMessage = (data as? String) ?? "-"
                if demoteAetherToMPV(reason: midPlayAetherFailureMessage) { return }
                if !isCurrentLiveStream { handleMidPlayFailure(midPlayAetherFailureMessage, loadToken: loadToken) }
            } else if isAVPlayerActive {
                // #76 residual: a MID-PLAY AVPlayer failure. The audio-over-black watchdog is the canonical
                // emitter here (native DV that plays Atmos over a black screen: the audio clock advances
                // timePos, so hasStartedPlaying flipped and the start watchdog disarmed long ago), and a
                // genuine mid-play item .failed / failed-to-play-to-end lands here too (previously it was
                // silently IGNORED and the session just died on a frozen frame). Demote to libmpv in place,
                // exactly like the pre-start path: mpv re-opens the same stream with an honest HDR10 picture
                // and decoded audio. Mirrors iOS PlayerScreen, which already demotes mid-play. Genuine mpv
                // mid-play errors are untouched (isAVPlayerActive is false): the stall recovery owns those.
                let midPlayAVFailureMessage = (data as? String) ?? "-"
                // A terminal zero-packet source is provably empty end to end, so a hop beats retrying the
                // same dead bytes on libmpv even here. hasStartedPlaying is already true whenever this
                // branch runs in practice, so the guard rarely fires; it stays for parity with the pre-start
                // branch above and to fail safe if that invariant ever loosens.
                if !hasStartedPlaying, RemuxFirstPacketFailure.isTerminalZeroPacket(midPlayAVFailureMessage) {
                    DiagnosticsLog.log("dv", "endFileError terminal zero-packet source (mid-play branch) -> hop instead of demote class=\(safeFailureClass(midPlayAVFailureMessage))")
                    if hopToNextSource(reason: "remux terminal zero-packet source") { return }
                    if loadErrorMsg.isEmpty { loadErrorMsg = "This source did not produce playable media." }
                    presentTerminalLoadFailure()
                    return
                }
                // Buffered-retirement gate (Beta 26 workstream B3): a mid-play item failure that still
                // holds a real loaded cushion is frequently a transient mount fault rather than dead
                // bytes, and the demote below reopens the SAME url through libmpv anyway. ONE
                // same-engine reload at the playhead is strictly cheaper and keeps native DV alive when
                // the retry succeeds. The one-shot flag resets only after a minute of stable progress,
                // so a genuinely dead source cannot loop here.
                let bufferedAheadAtFailure = max(0, bufferedTime - currentTime)
                if !midPlayBufferedReloadUsed, firstFrameRenderedAt != nil,
                   PlayerMidPlaybackStallPolicy.prefersBufferedReloadBeforeRetirement(
                       bufferedAheadSeconds: bufferedAheadAtFailure) {
                    midPlayBufferedReloadUsed = true
                    DiagnosticsLog.log("player", "mid-play AV failure with \(Int(bufferedAheadAtFailure))s buffered -> one same-engine reload before any demote")
                    reloadAtPlayhead()
                    return
                }
                DiagnosticsLog.log("dv", "mid-play AVPlayer endFileError class=\(safeFailureClass(midPlayAVFailureMessage)) -> demote to libmpv in place")
                if demoteAVPlayerToMPV() { return }
                // The demotion was not issued (already demoted, or no surface to swap to), so this failure is
                // still nobody's - which is exactly the unowned state the branch below exists to end. Hand it
                // to the same mid-play ladder rather than leaving the session frozen on its last frame.
                if !isCurrentLiveStream { handleMidPlayFailure((data as? String) ?? "", loadToken: loadToken) }
            } else if !isCurrentLiveStream {
                handleMidPlayFailure((data as? String) ?? "", loadToken: loadToken)
            }
        case MPVProperty.endFileEof:
            if let owner = emptySourceRecoveryOwner, owner == currentEmptySourceRecoveryOwner {
                return
            }
            if let loadToken, rejectPrematureEOFIfNeeded(loadToken: loadToken,
                seekEOF: data as? SeekEOFRecoveryExhaustion) { return }
            let terminalEOFAction = terminalAction(for: loadToken, kind: .eof)
            // A terminal action that persists a completion or parks a superseded terminal cannot advance or
            // exit here: it waits on the requested next target to resolve. NEVER trust that resolve to be
            // bounded (diag-22). This pure policy names exactly those routes; the branches below enforce it by
            // arming the bounded EOF fallback so the session advances-or-exits either way.
            let armsTerminalDeadline =
                EpisodePlaybackIdentity.terminalActionRequiresBoundedDeadline(terminalEOFAction)
            let completionOnly: Bool
            switch terminalEOFAction {
            case .handleCommitted:
                completionOnly = false
            case .handlePending:
                if retryBufferedInputIfNeeded(owner: loadToken) { return }
                pendingAdvance?.terminal = true
                uncommittedIdentityBlocked = true
                loadTimeout?.cancel()
                handleLoadFailure("Episode ended before its first frame")
                return
            case .markSupersededTerminal:
                supersededAdvance?.pending.terminal = true
                uncommittedIdentityBlocked = true
                if armsTerminalDeadline { armTerminalAdvanceDeadline(reason: "superseded terminal EOF") }
                return
            case .persistOutgoingCompletionOnly:
                completionOnly = true
            case .ignoreOutgoingError, .ignoreStale:
                return
            }
            if !completionOnly, let loadToken {
                guard EpisodicAssetSanityPolicy.canAcceptIncompleteEvidenceAtEOF(
                    callbackOwner: loadToken,
                    deferredFirstFrameOwner: assetSanityDeferredStartToken,
                    hasStartedPlaying: hasStartedPlaying
                ) else {
                    loadTimeout?.cancel()
                    handleLoadFailure("Media ended before its first frame")
                    return
                }
                guard settleAssetSanityIfPossible(
                    loadToken: loadToken, position: currentTime
                ) else {
                    return
                }
                if !assetSanityAttempt.isAccepted(owner: loadToken) {
                    guard acceptIncompleteAssetSanityIfCurrent(
                        loadToken: loadToken, position: currentTime
                    ) else { return }
                }
            }
            if !completionOnly, handleLiveStreamEOF() { break }
            guard let historyDuration = automaticHistoryDuration(owner: loadToken) else {
                if armsTerminalDeadline { armTerminalAdvanceDeadline(reason: "EOF while next target resolving") }
                if !completionOnly { leavePlayback() }
                return
            }
            if !markedWatched, let m = curMeta {
                markedWatched = true
                core.markPlaybackWatched(
                    m, target: playbackMutationTarget, sessionToken: playbackSessionID, allowEngineWrite: EpisodePlaybackIdentity.engineWritesAllowed(
                        boundVideoID: isEpisodePlaybackContext ? enginePlayerVideoId : m.videoId,
                        displayedVideoID: m.videoId
                    )
                )
            }
            // External sync (Trakt/SIMKL): scrobble STOP at end-of-file (a completion). Additive + fail-soft +
            // gated + once-latched inside the coordinator (dedupes against the watched record above), no-op with
            // empty creds. Fired for the finishing episode before any in-place advance opens a new session.
            if !isCurrentLiveStream, let m = curMeta { ScrobbleCoordinator.shared.playbackStopped(m, position: max(currentTime, suppressedResumeFloor ?? 0), duration: historyDuration, sessionToken: playbackSessionID) }
            if completionOnly {
                // Route was .outgoingCommittedWhileResolving: the outgoing completion is now persisted +
                // scrobbled, but we cannot advance or exit while the requested next target resolves. Arm the
                // bounded fallback instead of trusting that resolve to land (diag-22: a dead TorBox hung this
                // ~15 min). If the next source resolves in time, its load clears the flag and cancels this.
                if armsTerminalDeadline { armTerminalAdvanceDeadline(reason: "persist-completion, next target resolving") }
                return
            }
            if downloadedPlayback != nil, let loadToken,
               let progress = completionEvidence.settledProgress(owner: loadToken),
               DownloadRecord.permitsDownloadedAdvance(position: progress.position, duration: progress.duration) {
                downloadedAdvanceEOF = (
                    loadToken, (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0)
            }
            if isPaused {
                pendingBoundaryAdvanceAfterPlay = true
                DiagnosticsLog.log("player", "EOF completion parked until explicit play")
                return
            }
            autoAdvance()                                // episode finished → play next, else exit
        default: break
        }
    }

    // MARK: - Remote handling (all input arrives here from the UIKit catcher)

    private func handlePlayerKeyboardAction(_ action: PlayerKeyboardAction, isRepeat: Bool) -> Bool {
        guard !leftPlayback, !showWatchParty else { return false }
        if action == .back {
            if !isRepeat { handlePress(.menu) }
            return true
        }
        if action == .playPause {
            // Keep the TV's Play/Pause behavior for the idle prompt and playback failure.
            guard !showOptions, !showStreamQR, !refinding else { return false }
            if !isRepeat { handlePress(.playPause) }
            return true
        }
        guard acceptsPlayerCommand() else { return false }
        if isRepeat && !action.repeats { return true }
        switch action {
        case .subtitles:
            guard togglePreferredSubtitle() else { return false }
        case .audioMenu:
            guard !audioTracks.isEmpty else { return false }
            openPanel(.audio)
        case .subtitleMenu:
            openPanel(.subtitles)
        case .playbackInfo:
            togglePlaybackInfo()
        case .cycleAspect:
            setVideoSize(PlayerKeyboardAspect.next(after: coordinator.player?.videoSizeMode ?? videoSize))
            flashControls()
        case .slower, .faster:
            guard !isCurrentLiveStream,
                  let value = PlayerKeyboardSpeed.next(from: playSpeed, action: action, presets: playbackSpeeds)
            else { return false }
            setPlaybackSpeed(value)
            flashControls()
        case .seekBackward, .seekForward:
            guard isSeekable, !isCurrentLiveStream, duration.isFinite, duration > 0 else { return false }
            seek(action == .seekBackward ? -seekStepSeconds : seekStepSeconds)
        case .previousEpisode, .nextEpisode:
            guard downloadedPlayback == nil else { return false }
            let available = episodeControlAvailability
            if action == .previousEpisode {
                guard available.previous else { return false }
                requestManualEpisodeNavigation(.previous)
            } else {
                guard available.next else { return false }
                requestManualEpisodeNavigation(.next)
            }
        case .skipSegment:
            guard let segment = skipPillSegment else { return false }
            skipTo(segment)
        case .playPause, .back, .volumeUp, .volumeDown, .mute, .fullScreen:
            return false
        }
        noteInteraction()
        return true
    }

    /// When a keyboard or controller command may act: playback has started and nothing else has the remote.
    /// `withPanel` lets a controller's panel buttons act over an open panel, to move on from it or close it.
    private func acceptsPlayerCommand(withPanel: Bool = false) -> Bool {
        hasStartedPlaying && !loadFailed && !refinding && (withPanel || !showOptions) && !showStreamQR &&
            !stillWatching && !scrubbing && !switchingEpisode && pendingAdvance == nil &&
            supersededAdvance == nil && !hasUncommittedIssuedMedia &&
            coordinator.player?.activeLoadToken != nil
    }

    /// Every Siri Remote press arrives here first. tvOS also turns a game controller's Menu (and on some pads
    /// Options) press into a remote press, which would act a second time after the pad button already did; that
    /// copy is dropped. With the controller switch off nothing is read and every press goes straight through.
    private func handleRemotePress(_ type: UIPress.PressType) {
        let press: PlayerControllerRemotePress
        switch type {
        case .select: press = .select
        case .menu: press = .menu
        case .playPause: press = .playPause
        default: press = .direction
        }
        guard controllerEcho.admitsRemotePress(press, controllerEnabled: gameController.isEnabled,
                                               padMenuButtonDown: PlayerControllerPad.menuButtonDown(),
                                               now: ProcessInfo.processInfo.systemUptime) else { return }
        handlePress(type)
    }

    // MARK: - Game controller (the buttons the focus engine leaves to the player)

    private func startGameController() {
        gameController.onAction = { handleControllerAction($0) }
        gameController.start()
    }

    private func stopGameController() {
        gameController.stop()
        gameController.onAction = nil
    }

    /// One controller action (ControllerActionTable, player context). A, B and the D-pad never arrive here on
    /// Apple TV: the focus engine sends them as remote presses. Everything else runs a command the player already
    /// has, with the same checks as the keyboard and the remote.
    private func handleControllerAction(_ event: ControllerInputEvent) {
        guard !leftPlayback, !showWatchParty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard controllerEcho.admitsPadAction(event.button, now: now) else { return }
        noteInteraction()   // any controller press is presence, like a remote press
        switch PlayerControllerCommand.command(for: event, on: .appleTV) {
        case .keyboard(let action):
            _ = handlePlayerKeyboardAction(action, isRepeat: event.isRepeat)
        case .skip(let steps):
            guard acceptsPlayerCommand(), isSeekable, !isCurrentLiveStream, duration.isFinite, duration > 0 else { return }
            let delta = seekStepSeconds * Double(steps)
            // With the bar hidden the time pill shows the skip, as for the remote's left and right.
            if controlsHidden { hiddenSeek(delta) } else { seek(delta) }
        case .shoulder(let direction):
            controllerShoulder(direction, isRepeat: event.isRepeat)
        case .panel(let target):
            guard !event.isRepeat else { return }
            controllerPanel(target)
        case .none:
            break
        }
    }

    /// LB and RB: the previous or next chapter like a disc player, else the previous or next episode.
    private func controllerShoulder(_ direction: ControllerShoulder.Direction, isRepeat: Bool) {
        guard !isRepeat, acceptsPlayerCommand() else { return }
        let episodes = downloadedPlayback == nil ? episodeControlAvailability : (previous: false, next: false)
        let chapters = isSeekable && hasChapters ? (coordinator.player?.editionChapters() ?? []).map(\.start) : []
        switch ControllerShoulder.resolve(direction: direction, position: currentTime, chapters: chapters,
                                          hasPreviousEpisode: episodes.previous, hasNextEpisode: episodes.next,
                                          isLive: isCurrentLiveStream) {
        case .chapter(let seconds):
            issueSeek(to: seconds, reason: "chapter")
            flashControls()
        case .episode:
            _ = handlePlayerKeyboardAction(direction == .previous ? .previousEpisode : .nextEpisode, isRepeat: false)
        case .none:
            break
        }
    }

    /// X moves from Subtitles to Audio to closed, Y opens and closes Sources. Never over another panel or tool.
    private func controllerPanel(_ target: PlayerControllerPanel) {
        guard acceptsPlayerCommand(withPanel: true), timingLinePicker == nil, subtitleTiming.earTool == nil else { return }
        switch PlayerControllerPanels.step(for: target, showing: controllerShowing,
                                           hasAudioChoices: !audioTracks.isEmpty, hasOtherSources: canOpenSources) {
        case .openSubtitles: openPanel(.subtitles)
        case .openAudio: openPanel(.audio)
        case .openSources: openPanel(.sources)
        case .close: closePanel()
        case .openInfo: togglePlaybackInfo()
        case .none: break
        }
    }

    /// The open panel as the controller's panel buttons see it. A settings page inside a panel counts as it.
    private var controllerShowing: PlayerControllerShowing {
        guard showOptions else { return .nothing }
        switch panelKind {
        case .subtitles, .subtitleSettings, .secondarySubtitles, .subtitleLanguage: return .subtitles
        case .audio, .audioSettings: return .audio
        case .sources, .sourceAudio: return .sources
        default: return .other
        }
    }

    private func handlePress(_ type: UIPress.PressType) {
        guard !showWatchParty else { return } // reject a queued catcher callback before dismantle
        noteInteraction()   // any remote press is presence: re-arm the "Still watching?" idle guard
        if stillWatching {
            switch type {
            case .leftArrow:  stillWatchingWantsStop = false        // focus Continue
            case .rightArrow: stillWatchingWantsStop = true         // focus Stop
            case .select:     if stillWatchingWantsStop { stopStillWatching() } else { continueStillWatching() }
            case .playPause:  continueStillWatching()               // Play/Pause = keep watching
            case .menu:       continueStillWatching()               // Back proves presence: dismiss + resume, never a surprise exit
            default: break
            }
            return
        }
        if showStreamQR {
            if type == .menu || type == .select || type == .playPause { showStreamQR = false }
            return
        }
        if refinding {
            // A re-find is settling fresh sources: only Back cancels it (returns to the details page).
            if type == .menu { refindTask?.cancel(); refinding = false; saveProgress(at: currentTime); leavePlayback() }
            return
        }
        if loadFailed {
            switch type {
            case .menu: saveProgress(at: currentTime); leavePlayback()
            case .select:
                if failedEpisodeResolutionTarget != nil {
                    leavePlayback()
                } else if sourcesExhausted {
                    // Every known source has been tried (or there were none): re-query the add-ons for FRESH
                    // links instead of reopening a panel of already-dead sources.
                    refindSourcesAndRetry()
                } else if !currentSourceGroups.isEmpty {     // jump straight to another (still-untried) source
                    playbackDeadlineClock.setPaused(false, now: ProcessInfo.processInfo.systemUptime)
                    withAnimation { loadFailed = false }
                    openPanel(.sources)
                } else { retryPlaybackByUser() }
            case .playPause: retryPlaybackByUser()
            default: break
            }
            return
        }
        if subtitleTiming.earTool != nil {
            handleEarBarPress(type)
            return
        }
        if showOptions {
            if timingLinePicker != nil {
                handleLinePickerPress(type)
                return
            }
            switch type {
            case .menu:
                switch panelKind {                       // Back from a settings sub-panel returns to its list
                case .audioSettings:    openPanel(.audio)
                case .subtitleSettings: openPanel(.subtitles)
                case .secondarySubtitles: openPanel(.subtitles, preferredAccessibilityID: "subtitles.secondary")
                case .subtitleLanguage: openPanel(.subtitles)
                case .sourceAudio:      openPanel(.sources, preferredAccessibilityID: "sources.audio")
                case .engine:           openPanel(.playerSettings)
                case .sleep:            openPanel(.playerSettings)
                case .queueItem:        openPanel(.queue)
                case .queue:            openPanel(.playerSettings)
                default:                closePanel()
                }
            case .upArrow: moveOption(-1)
            case .downArrow: moveOption(1)
            case .select: activateOption()
            // Left/Right adjust a focused Start/End row in the skip editor (the only panel that uses
            // horizontal input); every other panel ignores it, so the default no-op is unchanged.
            case .leftArrow:  if let f = focusedSkipField { adjustSkipTime(f, -1) }
            case .rightArrow: if let f = focusedSkipField { adjustSkipTime(f, 1) }
            default: break
            }
            return
        }
        if controlsHidden {
            // Neither hidden prompt consumes Up. Reveal before inspecting their episode inventory.
            if type == .upArrow {
                showControls()
                return
            }
            // Up Next band visible: it owns Left/Right/Select/Down (pick + activate + dismiss) so they
            // never fall through to the seek-while-hidden nudge below. Menu (exit), Play/Pause, and Up
            // still behave normally, so the band never traps the remote.
            if upNextRemaining != nil || isCreditsUpNext {
                switch type {
                case .leftArrow:  upNextWantsCredits = false; return   // focus Play Now
                case .rightArrow: upNextWantsCredits = true;  return   // focus Watch Credits
                case .select:
                    if upNextWantsCredits { watchCredits() } else { requestManualEpisodeNavigation(.next) }
                    return
                case .downArrow:  watchCredits(); return      // dismiss, keep watching
                default: break                                        // menu / playPause / up fall through
                }
            }
            // The visible X is a second action on the skip pill. The UIKit catcher owns physical focus, so
            // mirror the two SwiftUI buttons here: Right focuses Cancel, Left returns to Skip, and Select
            // activates the focused action. With no countdown (Settings = Off), normal hidden seeking remains.
            if let seg = skipPillSegment, autoSkipRemaining(for: seg) != nil {
                switch type {
                case .leftArrow:
                    skipPillFocusedCancel = false
                    return
                case .rightArrow:
                    skipPillFocusedCancel = true
                    return
                case .select:
                    if skipPillFocusedCancel { cancelAutomaticSkip(seg) } else { skipTo(seg) }
                    return
                default: break
                }
            }
            switch type {
            case .menu:
                // Back consumes a visible skip pill (hide it, keep playing); it exits only when no
                // transient prompt is up - the same dismiss-not-exit precedent as the Up Next band.
                if let seg = skipPillSegment { cancelAutomaticSkip(seg) }
                else { saveProgress(at: currentTime); leavePlayback() }
            case .playPause: toggle()
            case .select:
                if let seg = skipPillSegment { skipTo(seg) } else { showControls() }   // pill up → skip, else reveal
            // Netflix-style seek-while-hidden: Left/Right nudge -/+10s directly, with a brief time pill,
            // WITHOUT revealing the whole control bar. Up/Down (and any other press) still reveal it.
            case .leftArrow: hiddenSeek(-seekStepSeconds)
            case .rightArrow: hiddenSeek(seekStepSeconds)
            default: showControls()                       // up/down + any swipe reveals the bar
            }
            return
        }
        // Control bar is shown: 2D navigation. Up/down moves between rows (close ↔ scrubber ↔ buttons);
        // left/right seeks on the scrubber or moves within the button row.
        switch type {
        case .menu:
            // Back/Menu dismisses the visible control bar first; pressing Menu while hidden exits playback.
            if scrubbing { cancelScrub() } else { withAnimation { showInfo = false } }
        case .playPause: toggle()
        case .select: activate(selected)
        case .leftArrow: horizontal(-1)
        case .rightArrow: horizontal(1)
        case .upArrow: vertical(-1)
        case .downArrow: vertical(1)
        default: break
        }
    }

    /// True for an IMDb tt####### title, the same gate the iOS control-bar uses to offer the skip editor.
    /// The decision lives in `SkipEditPolicy` so BOTH chromes share it and it is unit-tested: it keys on
    /// CONTENT liveness (`isCurrentLiveStream`, meta type), never on the player's duration/seekability, so a
    /// Dolby-Vision remux (which reports an indefinite/non-seekable HLS to AVPlayer) still offers the editor.
    /// Live streams and non-tt ids (e.g. add-on/Kitsu ids) are excluded: the worker keys off imdb:S:E, so a
    /// non-tt id has nothing to submit against.
    private var canEditSkip: Bool {
        guard let m = curMeta else { return false }
        return SkipEditPolicy.canEdit(isLiveContent: isCurrentLiveStream, contentId: m.libraryId)
    }

    /// The SYNTHESIZED runtime (source seconds) for a skip submission when the engine has not emitted a
    /// finite `duration` (the DV-remux INDEFINITE edge). Reuses the loaded meta's human runtime, the same
    /// value the provisional trickplay key uses, and only when it is THIS title's meta. nil when unknown.
    private var skipSubmissionFallbackRuntimeSeconds: Double? {
        guard let m = curMeta, let loaded = core.metaDetails?.meta, loaded.id == m.libraryId,
              let secs = loaded.runtimeSeconds, secs > 0 else { return nil }
        return secs
    }

    /// The bottom transport row in remote left/right order. `.close` (top bar) and `.scrub` (the seek
    /// bar) are separate rows above this one; up/down moves between the three.
    private var buttonRow: [Control] {
        // Remote left/right order mirrors the on-screen left→right layout (controlBar): the left
        // settings cluster (gear, party, aspect, speed, sources, quality), then the centre transport, then
        // the right track cluster (audio, subs, chat, skip, episodes, chapters). Keeping this in step with the
        // visual order is what makes d-pad focus land where the eye expects.
        let episodeControls = episodeControlAvailability
        var c: [Control] = [.settings]
        if canOpenWatchParty { c.append(.watchParty) }
        c.append(contentsOf: [.aspect, .playback])
        if canOpenSources { c.append(.sources) }
        if hasQualityOptions { c.append(.quality) }
        c.append(.restart)
        c.append(.back)
        if episodeControls.previous { c.append(.prev) }
        c.append(.play)
        if episodeControls.next { c.append(.next) }
        c.append(.fwd)
        if !audioTracks.isEmpty { c.append(.audio) }
        c.append(.subs)
        if playerChatTicket != nil { c.append(.partyChat) }
        if canEditSkip { c.append(.skipEdit) }
        if isEpisodePlaybackContext { c.append(.episodes) }
        if hasChapters { c.append(.chapters) }
        return c
    }

    /// Left/right seeks on the scrubber and moves between controls on the current row. Left
    /// from the time label goes back to the bar beside it.
    private func horizontal(_ d: Int) {
        switch selected {
        case .scrub: scrubBy(d)
        case .close:
            flashControls()
        case .timeLabel:
            if d < 0, PlayerTVBarRow.leftOfTimeLabel == .scrub { selected = .scrub }
            flashControls()
        default:
            let row = buttonRow
            let i = row.firstIndex(of: selected) ?? 0
            selected = row[max(0, min(row.count - 1, i + d))]
            lastButton = selected
            flashControls()
        }
    }

    /// Up/down moves between the three rows: close (top) ↔ scrubber ↔ buttons (bottom). A direction
    /// press while scrubbing commits the pending seek first. This makes "Down from the Back button drops
    /// into the controls" work, replacing the old flat left/right-only list.
    private func vertical(_ d: Int) {
        commitScrubIfNeeded()
        // Live has no scrubber row (it shows a LIVE indicator instead), so up/down skips straight between the
        // close button and the transport row. The time label beside the bar is its own stop between Close and
        // the bar, so Left and Right on the bar keep seeking (PlayerTVBarRow).
        let row: PlayerTVBarRow
        switch selected {
        case .close: row = .close
        case .timeLabel: row = .timeLabel
        case .scrub: row = .scrub
        default: row = .buttons
        }
        switch PlayerTVBarRow.vertical(from: row, direction: d, live: isCurrentLiveStream,
                                       labelShown: timeLabelShown) {
        case .close: selected = .close
        case .timeLabel: selected = .timeLabel
        case .scrub: selected = .scrub
        case .buttons: if row != .buttons { selected = buttonRow.contains(lastButton) ? lastButton : .play }
        }
        flashControls()
    }

    /// The time label has a value to show: not live, and the duration is known.
    private var timeLabelShown: Bool { !isCurrentLiveStream && duration.isFinite && duration > 0 }

    private var timeLabelMode: PlayerTimeLabelCore.Mode { PlayerTimeLabelCore.parseTimeLabelMode(timeLabelModeRaw) }

    /// The label's credits input: the resolved skip segments (only credits count).
    private var timeLabelSegments: [PlayerTimeLabelCore.Segment] {
        skipSegments.map { PlayerTimeLabelCore.Segment(kind: $0.kind.rawValue, start: $0.start) }
    }

    private func activate(_ c: Control) {
        switch c {
        case .close:   saveProgress(at: currentTime); leavePlayback()
        case .watchParty: openWatchPartyPanel()
        case .partyChat:
            if let ticket = playerChatTicket { partyLobby.toggleChat(ticket) }
            flashControls()
        case .timeLabel: if timeLabelShown { PlayerTimeChrome.cycleMode() }; flashControls()
        case .scrub:   scrubbing ? commitScrub() : toggle()
        case .restart: restart()
        case .back:    seek(-seekStepSeconds)
        case .fwd:     seek(seekStepSeconds)
        case .play:    toggle()
        case .prev:    requestManualEpisodeNavigation(.previous)
        case .next:    requestManualEpisodeNavigation(.next)
        case .audio:    openPanel(.audio)
        case .subs:     openPanel(.subtitles)
        case .aspect:   openPanel(.aspect)
        case .playback: openPanel(.playback)
        case .episodes: openPanel(.episodes)
        case .chapters: openPanel(.chapters)
        case .sources:  openPanel(.sources)
        case .quality:  openPanel(.quality)
        case .settings: openPanel(.playerSettings)
        case .skipEdit: openSkipEditor()
        }
    }

    /// Seed the skip editor from the current playhead and open its panel. Reset on every open so a fresh
    /// segment never inherits stale times / type / result from a prior submission, matching the iOS bar.
    private func openSkipEditor() {
        DiagnosticsLog.log("skip", SkipEditPolicy.visibilityDiagnostic(
            canEdit: canEditSkip, isLiveContent: isCurrentLiveStream,
            hasSubmittableId: (curMeta.map { SkipEditPolicy.isSubmittableContentId($0.libraryId) } ?? false),
            engine: coordinator.player?.diagnosticLane ?? "unknown"))
        let snapped = (currentTime * 2).rounded() / 2
        skipEditStart = max(0, snapped)
        skipEditEnd = min(snapped + 30, duration > 0 ? duration : snapped + 60)
        skipEditType = .intro
        guard let load = coordinator.player?.activeLoadToken, let meta = curMeta else { return }
        skipEditor = .init(meta: meta, load: load, session: playbackSessionID,
                           sourceGeneration: sourceSwitchGeneration, episodeGeneration: episodeSwitchGeneration)
        skipEditReport = nil
        skipEditSubmitting = false
        skipEditStep = 10
        skipEditorIntroEndMs = nil
        openPanel(.skipEditor)
        if let editor = skipEditor, let owner = skipFetchOwner {
            refreshRecordedIntroEnd(for: editor, owner: owner)
        }
    }

    /// The loaded source currently on screen (its playable URL matches what mpv is playing), used to
    /// label the stats overlay with the release name and file size. Nil for a direct-resume link with
    /// no matching loaded source.
    private var currentStream: CoreStream? {
        curSourceStream ?? currentSourceGroups.flatMap(\.streams).first { playableURL(for: $0) == curURL }
    }

    /// Source rows prepended to the live stats: release name + size. The raw filename is omitted here
    /// (the fixed-width overlay can't hold it); the iOS Playback Info list shows it in full.
    private var sourceStatRows: [(String, String)] {
        guard let s = currentStream else { return [] }
        var rows: [(String, String)] = []
        let release = String(sourceLabel(s).prefix(40))
        if !release.isEmpty { rows.append(("Source", release)) }
        if let size = StreamRanking.sizeText(s) { rows.append(("Size", size)) }
        return rows
    }

    /// A low-rate receipt for the user-visible frame-drop counter and its likely causes. The snapshot reads
    /// a handful of mpv properties, so do it once per 30 seconds rather than on the four-Hz player clock.
    /// AVPlayer leaves the mpv-only snapshot empty and therefore emits nothing here.
    private func maybeLogFrameDropReceipt() {
        let now = ProcessInfo.processInfo.systemUptime
        guard lastFrameDropReceiptAt == 0 || now - lastFrameDropReceiptAt >= 30 else { return }
        guard let player = coordinator.player else { return }
        let receipt = player.playbackDiagnostics()
        guard receipt.hasValues else { return }
        lastFrameDropReceiptAt = now
        let count = receipt.frameDropCount ?? 0
        // `frameDropCount` is mpv's raw output-drop counter. The presentation receipt intentionally excludes
        // unsettled renderer/display-switch drops from its scored total, so log both values. Cache state is
        // sampled only at this receipt and is never used to assign a cause to the preceding interval.
        let rawOutputDelta = count >= lastFrameDropCount ? count - lastFrameDropCount : count
        let settledOutputDelta = receipt.framePresentation?.frameDropsSinceReceipt ?? rawOutputDelta
        let cacheStateAtReceipt: String
        if receipt.pausedForCache == true || receipt.cacheUnderrun == true {
            cacheStateAtReceipt = "starved"
        } else if receipt.pausedForCache == nil && receipt.cacheUnderrun == nil {
            cacheStateAtReceipt = "unavailable"
        } else {
            cacheStateAtReceipt = "not-starved"
        }
        lastFrameDropCount = count
        func intText(_ value: Int?) -> String { value.map(String.init) ?? "na" }
        func boolText(_ value: Bool?) -> String {
            value.map { $0 ? "true" : "false" } ?? "na"
        }
        func doubleText(_ value: Double?, decimals: Int = 3) -> String {
            guard let value else { return "na" }
            return String(format: "%.*f", decimals, value)
        }
        let presentationText: String = {
            guard let frame = receipt.framePresentation else { return "" }
            let vo: String
            if let passes = frame.voPasses {
                vo = String(
                    format: "%d/%.2f/%.2f/%@",
                    passes.count, passes.averageMilliseconds,
                    passes.peakMilliseconds, passes.slowest ?? "na"
                )
            } else {
                vo = "pending"
            }
            return String(
                format: " fp=g%llu gate=%@ cscale=%@ priorCscale=%@ drawableAcquire=%d/%d drawableAcquireWaitMs=%.2f/%.2f presentCallback=unavailable-tvos decoderDelta30s=%d sub=%@/%@ cues=%d/%.1fpm vo=%@",
                frame.generation, frame.mitigationGate,
                frame.activeCscale ?? "na",
                frame.mitigationPriorCscale ?? "na",
                frame.drawableRequests, frame.drawableNil,
                frame.drawableWaitAverageMilliseconds,
                frame.drawableWaitMaximumMilliseconds,
                frame.decoderDropsSinceReceipt, frame.subtitleSource,
                frame.subtitleCodec ?? "na", frame.subtitleCueCount,
                frame.subtitleCuesPerMinute, vo
            )
        }()
        VXProbe.log(
            "perf",
            "libmpv outputDrop=\(count) rawOutputDelta30s=\(rawOutputDelta) settledOutputDelta30s=\(settledOutputDelta) cacheStateAtReceipt=\(cacheStateAtReceipt) decoderDrop=\(intText(receipt.decoderFrameDropCount)) mistimed=\(intText(receipt.mistimedFrameCount)) voDelayed=\(intText(receipt.delayedFrameCount)) avsync=\(doubleText(receipt.avSync)) totalAvsyncChange=\(doubleText(receipt.totalAVSyncChange)) pausedForCache=\(boolText(receipt.pausedForCache)) cacheUnderrun=\(boolText(receipt.cacheUnderrun)) cacheIdle=\(boolText(receipt.cacheIdle)) cacheFill=\(intText(receipt.cacheBufferingPercent)) cacheSeconds=\(doubleText(receipt.cacheDuration, decimals: 1)) hwdec=\(receipt.hardwareDecoder ?? "na") vfFps=\(doubleText(receipt.estimatedVideoFPS)) containerFps=\(doubleText(receipt.containerFPS)) displayFps=\(doubleText(receipt.displayFPS)) videoSync=\(receipt.videoSyncMode ?? "na") videoSpeedCorrection=\(doubleText(receipt.videoSpeedCorrection, decimals: 6)) audioSpeedCorrection=\(doubleText(receipt.audioSpeedCorrection, decimals: 6)) ao=\(receipt.audioOutput ?? "na") uiBuffering=\(buffering ? "true" : "false") statsOverlay=\(showStats ? "visible" : "hidden") trickplayCaptureInFlight=\(localTrickplayCaptureInFlight ? "true" : "false") trickplayCaptureIntervalS=\(Int(Self.trickplayCaptureIntervalSecs)) trickplayCaptureAttempts=\(trickplayCaptureAttemptsSinceReceipt) trickplayCaptureCompleted=\(trickplayCaptureCompletionsSinceReceipt) trickplayCaptureNil=\(trickplayCaptureNilSinceReceipt) trickplayContribution=\(scrubThumbnails.isCommunityUploadInFlight ? "active" : "idle") preload=\(preloadTask == nil ? "idle" : "active") warm=\(warmNextTask == nil ? "idle" : "active")\(presentationText)"
        )
        trickplayCaptureAttemptsSinceReceipt = 0
        trickplayCaptureCompletionsSinceReceipt = 0
        trickplayCaptureNilSinceReceipt = 0
    }

    /// Live playback numbers, top-left, refreshed every second while visible.
    private var statsOverlay: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(statsRows, id: \.0) { row in
                HStack(spacing: 12) {
                    Text(row.0).foregroundStyle(Theme.Palette.textTertiary)
                    Spacer(minLength: 8)
                    Text(row.1).foregroundStyle(Theme.Palette.textPrimary)
                }
            }
        }
        .font(.system(size: 20, design: .monospaced))
        .padding(Theme.Space.md)
        .frame(width: 440)
        // Compact non-interactive stats notice: warm glass container (field-weight fill keeps the
        // monospace numbers legible over bright video). The number text stays opaque; glass is the
        // container background only.
        .vortxGlass(in: RoundedRectangle(cornerRadius: 12, style: .continuous),
                    fillAlpha: VortXGlass.fieldFillAlpha, shadow: .toast)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(Theme.Space.xl)
        .task(id: showStats) {
            while showStats, !Task.isCancelled {
                statsRows = sourceStatRows + (coordinator.player?.playbackStats() ?? [])
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    // MARK: - Control bar

    /// Resolution / HDR / audio summary under the title, read live from mpv.
    private func refreshMetadataFacts(loadToken: PlayerLoadToken?) {
        guard let loadToken, loadToken == coordinator.player?.activeLoadToken,
              callbackBelongsToCommittedMedia(loadToken) else { return }
        metadataPills = (coordinator.player?.playbackMetadataFacts() ?? PlaybackMetadataFacts()).pills
    }

    /// Clear produced AVPlayer audio facts at every physical-load boundary. A following track-list event
    /// republishes truth from the newly mounted engine; until then the chrome must show no prior engine's
    /// codec or channel count, especially during an AVPlayer-to-libmpv demotion.
    private func clearCachedAudioOutputTruth() {
        audioCodec = ""
        audioChannels = 0
        metadataPills = []
    }

    private var controlBar: some View {
        let episodeControls = episodeControlAvailability
        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: Theme.Space.lg) {
                ctrlButton(.close, "chevron.left")
                Spacer(minLength: Theme.Space.lg)
                VStack(alignment: .trailing, spacing: 6) {
                    if showPlayerClock {
                        TVPlayerClock()
                    }
                    if !curTitle.isEmpty {
                        Text(displayTitle).font(Theme.Typography.sectionTitle)
                            .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
                    }
                    if !metadataPills.isEmpty {
                        PlaybackMetadataPills(pills: metadataPills).font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textSecondary)
                    }
                }
                .shadow(color: .black.opacity(0.9), radius: 2, y: 1)
            }
            .padding(.horizontal, 60).padding(.top, 50)

            Spacer()

            VStack(spacing: Theme.Space.lg) {
                if isCurrentLiveStream {
                    // Live: no seekable scrubber (there's no fixed duration to scrub within), just a
                    // LIVE indicator. The user pauses/resumes; there's nothing to seek to. The `.scrub`
                    // control row is unreachable for live (see vertical()), so this stays presentation-only.
                    liveIndicator
                } else {
                    trickplayControls
                }
                ZStack {
                    HStack(spacing: Theme.Space.md) {
                        ctrlButton(.restart, "arrow.counterclockwise")
                        ctrlButton(.back, "gobackward.\(seekStep)")
                        if episodeControls.previous { ctrlButton(.prev, "backward.end.fill") }
                        ctrlButton(.play, isPaused ? "play.fill" : "pause.fill", big: true)
                        if episodeControls.next { ctrlButton(.next, "forward.end.fill") }
                        ctrlButton(.fwd, "goforward.\(seekStep)")
                    }
                    // Left cluster: the gear plus the "how it plays" controls (aspect, speed, source and
                    // quality switching). Grouping them here unclutters the right side, which was
                    // crowding the centre transport so the skip and audio buttons overlapped.
                    HStack(spacing: Theme.Space.md) {
                        ctrlButton(.settings, "gearshape.fill")
                        if canOpenWatchParty { ctrlButton(.watchParty, "person.2.fill") }
                        ctrlButton(.aspect, "aspectratio")
                        ctrlButton(.playback, "speedometer")
                        if canOpenSources { ctrlButton(.sources, "rectangle.2.swap") }
                        if hasQualityOptions { ctrlButton(.quality, "4k.tv") }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Right cluster: the "what plays" controls - audio/subtitle tracks and navigation.
                    HStack(spacing: Theme.Space.md) {
                        if !audioTracks.isEmpty { ctrlButton(.audio, "waveform") }
                        ctrlButton(.subs, "captions.bubble")
                        if playerChatTicket != nil {
                            ctrlButton(.partyChat, partyLobby.chatExpanded ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
                        }
                        if canEditSkip { ctrlButton(.skipEdit, "checkmark.bubble") }
                        if isEpisodePlaybackContext { ctrlButton(.episodes, "list.bullet") }
                        if hasChapters { ctrlButton(.chapters, "list.bullet.below.rectangle") }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .padding(.horizontal, 60).padding(.bottom, 50)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: CaptionTransportHeight.self, value: geometry.size.height)
                }
            }
            .onPreferenceChange(CaptionTransportHeight.self) { captionTransportHeight = $0 }
            .background(VortXPlayerBackdrop(platform: .television))
        }
        .transition(.opacity)
    }

    /// Seekable ember bar with a knob. When the scrubber row is focused it thickens; while scrubbing it
    /// shows the preview playhead (the not-yet-committed target). Left/right move the preview and the seek
    /// commits shortly after the last move (see scrubBy / commitScrub), so it works like a YouTube scrubber.
    private var scrubber: some View {
        let focused = (selected == .scrub)
        let shown = scrubbing ? scrubTarget : currentTime
        return GeometryReader { geo in
            let frac = duration > 0 ? min(1, max(0, shown / duration)) : 0
            let w = geo.size.width
            let barH: CGFloat = focused ? 10 : 6
            let knob: CGFloat = focused ? 28 : 18
            ZStack(alignment: .leading) {
                // Track + played fill in the viewer's chosen seek-bar style (classic/wave/heartbeat/…).
                // Only the visual swaps; the knob, chapter ticks, and scrub logic below are unchanged.
                SeekBarTrack(style: SeekBarStyle.current, progress: frac,
                             accent: Theme.Palette.accent,
                             track: Theme.Palette.textPrimary.opacity(0.22),
                             buffered: duration > 0 ? min(1, max(0, bufferedTime / duration)) : 0,
                             animated: showInfo && !showOptions && !loadFailed
                                 && !isPaused && !scrubbing && !accessibilityReduceMotion)
                    .frame(width: w, height: focused ? 24 : 16)
                // Chapter boundary ticks along the bar (decorative; the knob still reads over them).
                ForEach(chapterFractions, id: \.self) { f in
                    Capsule().fill(.white.opacity(0.5)).frame(width: 2, height: barH).offset(x: w * f)
                }
                Circle().fill(Theme.Palette.accent).frame(width: knob, height: knob)
                    .overlay(Circle().stroke(Theme.Palette.canvas, lineWidth: focused ? 3 : 0))
                    .shadow(color: Theme.Palette.accent.opacity(0.6), radius: focused ? 10 : 6)
                    .offset(x: max(0, w * frac - knob / 2))
            }
            .frame(maxHeight: .infinity, alignment: .center)
            .animation(accessibilityReduceMotion ? nil : .easeOut(duration: 0.15), value: focused)
            // Linear so consecutive scrub steps blend into one continuous glide instead of each easing
            // out and stuttering against the next; slightly longer when not scrubbing so the play head
            // drifts smoothly between the position updates.
            .animation(
                accessibilityReduceMotion ? nil : (scrubbing ? .linear(duration: 0.16) : .linear(duration: 0.28)),
                value: frac
            )
        }
        .frame(height: 28)
    }

    /// The Live position indicator shown in place of the scrubber: a red dot + "LIVE", and a running
    /// elapsed timer so the user can still see playback is advancing. Mirrors PlayerScreen.liveIndicator.
    private var liveIndicator: some View {
        HStack(spacing: Theme.Space.md) {
            HStack(spacing: 9) {
                Circle().fill(Theme.Palette.danger).frame(width: 12, height: 12)
                Text("LIVE").font(.callout.weight(.heavy)).foregroundStyle(Theme.Palette.textPrimary).tracking(1.5)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            // Glass LIVE pill: the danger dot + label stay opaque (status colour); glass is the
            // container only. Flat shadow so it reads inline within the transport chrome.
            .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.pillFillAlpha, shadow: .flat)
            Spacer(minLength: 0)
            if currentTime > 0 {
                Text(timeString(currentTime)).font(.callout.monospacedDigit())
                    .foregroundStyle(.white)
                    .vortxPlayerTimeLabelProtection()
            }
        }
        .frame(height: 28)
    }

    /// Circular control, highlighted (ember fill + lift) when it is the selected control. Visual only;
    /// activation is driven by the remote handler, not a tap.
    private func ctrlButton(_ c: Control, _ icon: String, big: Bool = false) -> some View {
        let sel = (selected == c)
        let d: CGFloat = big ? 92 : 64
        return Image(systemName: icon)
            .font(.system(size: big ? 38 : 26, weight: .semibold))
            .foregroundStyle(.white)
            .vortxGlassInk()
            .frame(width: d, height: d)
            .background { ctrlButtonBackground(sel) }
            .scaleEffect(accessibilityReduceMotion ? 1.0 : (sel ? 1.12 : 1.0))
            .animation(accessibilityReduceMotion ? nil : .easeOut(duration: 0.18), value: sel)
    }

    @ViewBuilder private func ctrlButtonBackground(_ selected: Bool) -> some View {
        Color.clear
            .vortxGlass(in: Circle(), fillAlpha: VortXGlass.discFillAlpha, shadow: .disc, role: .chrome)
            .vortxGlassActive(selected, tint: Theme.Palette.playerGlassAccent, in: Circle())
    }

    // MARK: - Options panel (audio / subtitles / episodes), driven by optionRow

    /// Tags a skip-editor row so the remote handler knows a focused Start/End row takes Left/Right to
    /// adjust the time (every other panel ignores Left/Right). nil for all non-editor rows.
    private enum SkipField { case start, end }

    private struct OptionRow: Identifiable {
        let id: String
        let accessibilityID: String
        let explicitAccessibilityID: String?
        let label: String
        var detail: String = ""        // right-aligned secondary text (e.g. current value)
        var isSelected: Bool = false
        var isHeader: Bool = false     // section header, not focusable, skipped in navigation
        var isStatus: Bool = false     // a Timing status line: drawn as text, never capitalised, never focused
        var isEnabled: Bool = true
        var skipField: SkipField? = nil   // non-nil only on the skip editor's Start/End rows
        var sourceBadges: PlayerSourceBadges?
        var action: () -> Void = {}

        init(
            accessibilityID: String? = nil,
            label: String,
            detail: String = "",
            isSelected: Bool = false,
            isHeader: Bool = false,
            isStatus: Bool = false,
            isEnabled: Bool = true,
            skipField: SkipField? = nil,
            sourceBadges: PlayerSourceBadges? = nil,
            action: @escaping () -> Void = {}
        ) {
            let identity = accessibilityID ?? "row.\(UUID().uuidString)"
            self.id = identity
            self.accessibilityID = identity
            self.explicitAccessibilityID = accessibilityID
            self.label = label
            self.detail = detail
            self.isSelected = isSelected
            self.isHeader = isHeader
            self.isStatus = isStatus
            self.isEnabled = isEnabled
            self.skipField = skipField
            self.sourceBadges = sourceBadges
            self.action = action
        }

        func replacingAccessibilityID(_ identity: String) -> OptionRow {
            OptionRow(
                accessibilityID: identity,
                label: label,
                detail: detail,
                isSelected: isSelected,
                isHeader: isHeader,
                isStatus: isStatus,
                isEnabled: isEnabled,
                skipField: skipField,
                sourceBadges: sourceBadges,
                action: action
            )
        }
    }

    /// Localize a display label whose English text is only known at runtime (e.g. a `SubtitleStyle` preset
    /// name). The English string doubles as the catalog key, so it resolves through `Localizable.xcstrings`
    /// and falls back to itself when no translation exists.
    private static func l10n(_ key: String) -> String { String(localized: LocalizedStringResource(stringLiteral: key)) }

    private var audioPresetRows: [OptionRow] {
        let engine = coordinator.player as? MPVMetalViewController
        let load = engine?.activeLoadToken, session = playbackSessionID, viewer = playbackMutationTarget
        var rows = [OptionRow(accessibilityID: "audio.preset.header",
                              label: String(localized: "Audio preset · this session"), isHeader: true)]
        for preset in PlayerSessionAudioPreset.allCases {
            let unavailable = engine?.sessionAudioPresetUnavailableReason(for: preset)
                ?? (engine == nil ? PlayerSessionAudioPresetState.unavailableNote(on: isAetherEngineActive ? .aetherEngine : (isAVPlayerActive ? .avPlayer : .vortxPlayer)) : nil)
            rows.append(OptionRow(
                accessibilityID: "audio.preset.\(preset.rawValue)",
                label: Self.l10n(preset.label),
                detail: Self.l10n(unavailable ?? engine?.sessionAudioPresetDetail(for: preset) ?? preset.detail),
                isSelected: engine?.sessionAudioPreset.selected == preset,
                isEnabled: unavailable == nil
            ) { [weak engine] in
                guard !leftPlayback, !switchingEpisode, playbackSessionID == session, playbackMutationTarget == viewer,
                      viewer.stillOwnsCurrentContext(core: core),
                      let current = coordinator.player as? MPVMetalViewController, current === engine,
                      current.activeLoadToken == load else { return }
                current.setSessionAudioPreset(preset)
            })
        }
        if let message = engine?.sessionAudioPreset.message {
            rows.append(OptionRow(accessibilityID: "audio.preset.status",
                                  label: Self.l10n(message), isEnabled: false))
        }
        rows.append(contentsOf: savedAudioPresetRows)
        return rows
    }

    private var savedAudioPresetRows: [OptionRow] {
        let viewer = playbackMutationTarget, session = playbackSessionID
        let choices = SavedPlayerAudioPreset.choices(viewer: viewer, core: core) {
            guard !leftPlayback, !switchingEpisode, !isTrailer, hasStartedPlaying,
                  playbackSessionID == session, playbackMutationTarget == viewer,
                  pendingAdvance == nil, supersededAdvance == nil, !hasUncommittedIssuedMedia,
                  let current = coordinator.player as? MPVMetalViewController,
                  let load = current.activeLoadToken, assetSanityAttempt.isAccepted(owner: load) else { return nil }
            return current
        }.map { choice in
            OptionRow(accessibilityID: "audio.preset.local.\(choice.intent.rawValue)",
                      label: choice.label, detail: choice.detail, isEnabled: choice.enabled) { choice.perform() }
        }
        guard !choices.isEmpty else { return [] }
        return [OptionRow(accessibilityID: "audio.preset.local.header",
                          label: String(localized: "Saved preset · this device"), isHeader: true)] + choices
    }

    /// mpv marks both subtitle slots selected. Only the primary belongs in the main
    /// language picker and in the semantic choice carried through an engine change.
    private var primarySubtitleTrack: MPVTrack? {
        if let player = coordinator.player, player.supportsSecondarySubtitles {
            let primary = player.primarySubtitleID
            return subtitleTracks.first { primary >= 0 && $0.id == primary && $0.isSelectable }
        }
        return subtitleTracks.first { $0.selected && $0.isSelectable }
    }

    private func secondarySubtitleRows(forMenu: Bool) -> [OptionRow] {
        guard let player = coordinator.player, player.supportsSecondarySubtitles,
              let load = player.activeLoadToken else { return [] }
        let owner = playbackMutationTarget, session = playbackSessionID
        // A missing primary can stay queued for a late track list. Only block active
        // work, and invalidate this snapshot if the restore request changes.
        let restoring = pendingSubtitleReapply
        let isCurrent = { [weak player] in
            guard let player else { return false }
            return !leftPlayback && !loadFailed && !switchingEpisode && !hasUncommittedIssuedMedia
                && playbackSessionID == session && playbackMutationTarget == owner
                && owner.stillOwnsCurrentContext(core: core) && player === coordinator.player
                && player.activeLoadToken == load && player.supportsSecondarySubtitles
                && subtitleLoadingURL == nil && subtitleAlignmentPresentation == nil
                && pendingSubtitleReapply == restoring && player.alignedExternalSubtitle == nil
        }
        guard isCurrent() else { return [] }
        let secondary = player.secondarySubtitleID
        let groups = Dictionary(grouping: subtitleTracks, by: \.id)
        let tracks = subtitleTracks.filter { $0.id >= 0 && $0.isSelectable && groups[$0.id]?.count == 1 }
        if forMenu {
            guard tracks.count >= 2 || secondary >= 0 else { return [] }
            let language = tracks.first { $0.id == secondary }.map { langName($0.lang.isEmpty ? "und" : $0.lang) }
            return [OptionRow(accessibilityID: "subtitles.secondary", label: String(localized: "Second subtitle"),
                              detail: language.map { "\($0) ›" } ?? "›") {
                if isCurrent() { openPanel(.secondarySubtitles) }
            }]
        }

        // Rows are snapshots. A late sidecar can reorder the list or replace an ID.
        // Do not let a stale press change another file, slot or viewer.
        func choose(_ track: MPVTrack?) {
            let id = track?.id ?? -1
            guard isCurrent(), let player = coordinator.player, id != player.secondarySubtitleID else { return }
            if let track {
                let now = player.audioAndSubtitleTracks().subtitles.filter { $0.id == track.id }
                guard now == [track], track.id != player.primarySubtitleID else { return }
            }
            invalidateSubtitleAlignmentPresentation()
            suppressRapidBufferingRecovery(reason: "user second subtitle")
            player.setSecondarySubtitleTrack(id)
            refreshTracksSoon()
        }
        var rows = [OptionRow(accessibilityID: "subtitles.secondary.off", label: String(localized: "Off"),
                              isSelected: secondary < 0) { choose(nil) }]
        let primary = player.primarySubtitleID
        for track in tracks where track.id != primary {
            rows.append(OptionRow(accessibilityID: "subtitles.secondary.track.\(track.id)",
                                  label: track.label, detail: "#\(track.id)", isSelected: track.id == secondary) {
                choose(track)
            })
        }
        return rows
    }

    /// Rows for the currently-open panel only, never mixed. Tracks are grouped by language; a "Settings"
    /// row drills into a dedicated sub-panel (sync / size / colour for subtitles, sync for audio).
    private var optionRows: [OptionRow] {
        switch panelKind {
        case .queue:
            return playbackQueueRows
        case .queueItem:
            guard let id = queueSelectedEntryID,
                  let entry = PlaybackTitleQueue.shared.upcoming.first(where: { $0.id == id }) else {
                return [OptionRow(label: "This queued item is no longer available", isHeader: true)]
            }
            return [
                OptionRow(label: entry.candidate.title, detail: entry.candidate.episodeLabel ?? "", isHeader: true),
                OptionRow(label: "Move up") { PlaybackTitleQueue.shared.move(id, by: -1) },
                OptionRow(label: "Move down") { PlaybackTitleQueue.shared.move(id, by: 1) },
                OptionRow(label: "Remove") { PlaybackTitleQueue.shared.remove(id); openPanel(.queue) }
            ]
        case .audio:
            let viewer = playbackMutationTarget
            let offered = audioTracks, owner = coordinator.player?.activeLoadToken
            var rows = groupedTrackRows(audioTracks) { id in
                selectPlaybackAudio(id, offered: offered, owner: owner, viewer: viewer)
            }
            // Keep the drill-in reachable on AVPlayer so its unsupported session presets are explicit.
            // Track selection itself remains unchanged on both engines.
            rows.append(OptionRow(label: String(localized: "Audio Settings"), detail: "›") { openPanel(.audioSettings) })
            return rows
        case .audioSettings:
            // AVPlayer exposes no equivalent preset DSP or manual sync/output route.
            if isAVPlayerActive {
                return [OptionRow(label: String(localized: "Audio sync isn't available on AVPlayer"), isHeader: true)] + audioPresetRows
            }
            var rows: [OptionRow] = []
            if let edit = PlayerAudioDelayControl(player: coordinator.player, viewer: playbackMutationTarget,
                                                  revision: audioDelayRevision) {
                let now = String(format: "%+.1fs", edit.seconds)
                rows.append(OptionRow(label: edit.title, isHeader: true))
                rows.append(OptionRow(label: String(localized: "Earlier  −0.1s"), detail: now) { adjustAudioDelay(edit, .earlier) })
                rows.append(OptionRow(label: String(localized: "Later  +0.1s"), detail: now) { adjustAudioDelay(edit, .later) })
                if edit.canReset {
                    rows.append(OptionRow(label: String(localized: "Reset")) { adjustAudioDelay(edit, .reset) })
                }
            }
            // Output mode, mirrored from Settings so it is reachable mid-playback (iOS parity: the iOS
            // player ships the same section). Applies live; mpv re-opens the audio output on the change.
            if coordinator.player is MPVMetalViewController {
                let mode = AudioOutputMode.current
                rows.append(OptionRow(label: String(localized: "Output"), isHeader: true))
                for m in AudioOutputMode.allCases {
                    rows.append(OptionRow(label: m.label, isSelected: m == mode) {
                        coordinator.player?.setAudioOutputMode(m)
                    })
                }
            } else {
                rows.append(OptionRow(label: String(localized: "Audio output is managed by the system"), isHeader: true))
            }
            rows.append(contentsOf: audioPresetRows)
            return rows
        case .subtitles:
            let aligned = coordinator.player?.alignedExternalSubtitle
            let primary = primarySubtitleTrack
            // Settings and the optional second track come before Off and the primary languages.
            // Each language row drills into `.subtitleLanguage`, which lists every sub in that language
            // across embedded + add-on + community sources, so a title with dozens of subs no longer
            // forces one endless flat scroll.
            var rows = [OptionRow(label: String(localized: "Subtitle Settings"), detail: "›") { openPanel(.subtitleSettings) }]
            rows += secondarySubtitleRows(forMenu: true)
            rows.append(OptionRow(
                label: String(localized: "Off"),
                isSelected: aligned == nil && primary == nil
            ) {
                selectPrimarySubtitleTrack(-1, language: "off")
            })
            let siblings = availableShareCaptions
            if !siblings.isEmpty {
                let recommended = NetworkShareCaptionSelection.preferred(siblings, preferences: .current)
                rows.append(OptionRow(label: String(localized: "From this folder"), isHeader: true))
                for choice in siblings {
                    rows.append(OptionRow(label: choice.label,
                        detail: choice == recommended ? String(localized: "Recommended") : "") { selectShareCaption(choice) })
                }
            }
            // External subtitles from the installed subtitle add-ons. Work on BOTH engines now: libmpv sub-adds
            // the downloaded file (it joins the embedded list above); AVPlayer parses it and renders the cues
            // over the video itself. When the opt-in "only preferred languages" toggle is on, non-preferred
            // languages are hidden (unknown-language subs always kept so the list never empties).
            let availableAddon = TrackSelector.keepingPreferredSubtitleLanguages(
                addonSubs.filter { (!addedSubURLs.contains($0.url) || isAetherEngineActive) }, language: { $0.lang })
            // Community-pooled subtitles (P2): other users' extracted subs for this title. Same opt-in
            // preferred-language filter as the add-on rows above.
            let availablePooled = TrackSelector.keepingPreferredSubtitleLanguages(
                pooledSubs.filter { (!addedPooledIDs.contains($0.id) || isAetherEngineActive) }, language: { $0.lang })
            // Union of every language offered by ANY source, each with its total count.
            var languageCounts: [String: Int] = [:]
            for t in subtitleTracks { languageCounts[subtitleLanguageKey(t.lang), default: 0] += 1 }
            for s in availableAddon { languageCounts[subtitleLanguageKey(s.lang), default: 0] += 1 }
            for s in availablePooled { languageCounts[subtitleLanguageKey(s.lang), default: 0] += 1 }
            for code in languageCounts.keys.sorted(by: { langName($0) < langName($1) }) {
                let count = languageCounts[code] ?? 0
                let hasSelection = aligned.map { subtitleLanguageKey($0.lang) == code }
                    ?? (primary.map { subtitleLanguageKey($0.lang) == code } ?? false)
                rows.append(OptionRow(label: langName(code), detail: "\(count) ›", isSelected: hasSelection) {
                    subtitleLanguageCode = code
                    openPanel(.subtitleLanguage)
                })
            }
            if languageCounts.isEmpty && siblings.isEmpty {
                rows.append(OptionRow(label: String(localized: "No subtitles available"), isHeader: true))
            }
            // tvOS has no file picker, so own subtitle files are added on another device (design S6).
            rows.append(OptionRow(label: SubtitleTimingContract.I_OWN_FILES_TV.text, isHeader: true, isStatus: true))
            return rows
        case .secondarySubtitles:
            return secondarySubtitleRows(forMenu: false)
        case .subtitleLanguage:
            guard let code = subtitleLanguageCode else { return [] }
            let primary = primarySubtitleTrack
            let aligned = coordinator.player?.alignedExternalSubtitle
            var rows: [OptionRow] = []
            // Embedded tracks in this language first (a sub-added external file also lands here on libmpv).
            let embedded = subtitleTracks.filter { subtitleLanguageKey($0.lang) == code }
            if !embedded.isEmpty {
                rows.append(OptionRow(label: String(localized: "Embedded"), isHeader: true))
                for (i, t) in embedded.enumerated() {
                    rows.append(OptionRow(
                        label: t.title.isEmpty ? "Track \(i + 1)" : t.title,
                        detail: t.unavailableReason ?? "",
                        isSelected: aligned == nil && t.isSelectable && t.id == primary?.id,
                        isEnabled: t.isSelectable
                    ) {
                        guard t.isSelectable else { return }
                        selectPrimarySubtitleTrack(t.id, language: langName(t.lang))
                    })
                }
            }
            let languageAddon = TrackSelector.keepingPreferredSubtitleLanguages(
                addonSubs.filter { (!addedSubURLs.contains($0.url) || isAetherEngineActive) && subtitleLanguageKey($0.lang) == code },
                language: { $0.lang })
            if !languageAddon.isEmpty {
                rows.append(OptionRow(label: String(localized: "From add-ons"), isHeader: true))
                for sub in languageAddon.prefix(60) {
                    let loading = subtitleLoadingURL == sub.url
                    let source = subtitleTiming.fitBadge(SubtitleTimingCoordinator.addonKey(url: sub.url))
                        ?? String(localized: "Add-on")
                    rows.append(OptionRow(label: sub.displayTitle,
                                          detail: loading ? String(localized: "Loading…") : source,
                                          isSelected: selectedAetherExternalSubtitle?.url == sub.url) {
                        selectAddonSubtitle(sub)
                    })
                }
            }
            let languagePooled = TrackSelector.keepingPreferredSubtitleLanguages(
                pooledSubs.filter { (!addedPooledIDs.contains($0.id) || isAetherEngineActive) && subtitleLanguageKey($0.lang) == code },
                language: { $0.lang })
            if !languagePooled.isEmpty {
                rows.append(OptionRow(label: String(localized: "Community"), isHeader: true))
                for sub in languagePooled.prefix(60) {
                    let loading = subtitleLoadingURL == sub.url.absoluteString
                    let source = subtitleTiming.fitBadge(SubtitleTimingCoordinator.poolKey(id: String(sub.id)))
                        ?? String(localized: "Community")
                    rows.append(OptionRow(label: pooledLabel(sub),
                                          detail: loading ? String(localized: "Loading…") : source,
                                          isSelected: selectedAetherExternalSubtitle?.url == sub.url.absoluteString) {
                        selectPrimaryPooledSubtitle(sub)
                    })
                }
            }
            return rows
        case .subtitleSettings:
            var rows: [OptionRow] = subtitleTimingRows()
            rows += seriesSubtitleRows()
            rows.append(OptionRow(label: String(localized: "Font"), isHeader: true))
            for f in SubtitleStyle.fonts { rows.append(OptionRow(label: Self.l10n(f.label), isSelected: subFont == f.id) { setSubtitleFont(f.id) }) }
            rows.append(OptionRow(label: String(localized: "Size"), isHeader: true))
            for s in SubtitleStyle.sizes { rows.append(OptionRow(label: Self.l10n(s.label), isSelected: subSize == s.id) { setSubtitleSize(s.id) }) }
            let scalePct = "\(Int((SubtitleStyle.safeScale(subSizeScale) * 100).rounded()))%"
            rows.append(OptionRow(label: String(localized: "Smaller  −"), detail: scalePct) { adjustSubScale(-1) })
            rows.append(OptionRow(label: String(localized: "Bigger  +"), detail: scalePct) { adjustSubScale(1) })
            rows.append(OptionRow(label: String(localized: "Colour"), isHeader: true))
            for c in SubtitleStyle.colors { rows.append(OptionRow(label: Self.l10n(c.label), isSelected: subColor == c.id) { setSubtitleColor(c.id) }) }
            rows.append(OptionRow(label: String(localized: "Brightness"), isHeader: true))
            for b in SubtitleStyle.brightnessLevels { rows.append(OptionRow(label: b.label, isSelected: subBrightness == b.id) { setSubtitleBrightness(b.id) }) }
            rows.append(OptionRow(label: String(localized: "Background"), isHeader: true))
            for b in SubtitleStyle.backgrounds { rows.append(OptionRow(label: Self.l10n(b.label), isSelected: subBackground == b.id) { setSubtitleBackground(b.id) }) }
            let _ = subtitleLookRevision
            if let menu = SubtitleAppearanceActions() {
                for group in menu.groups {
                    rows.append(OptionRow(label: group.title, isHeader: true))
                    for item in group.choices {
                        rows.append(OptionRow(label: item.title, isSelected: item.selected) {
                            applySubtitleAppearance(menu, item.action)
                        })
                    }
                }
                rows.append(OptionRow(label: String(localized: "Saved styles"), isHeader: true))
                for item in menu.saved {
                    rows.append(OptionRow(label: item.title, isSelected: item.selected) {
                        applySubtitleAppearance(menu, item.action)
                    })
                }
                rows.append(OptionRow(label: SubtitleAppearanceActions.limits, isHeader: true, isStatus: true))
            }
            return rows
        case .aspect:
            // Live mode wins while mounted (the engine's state is authoritative); the persisted pick is the
            // fallback for the brief mount gap and the value the next load re-applies (iOS parity).
            let mode = coordinator.player?.videoSizeMode ?? videoSize
            return [
                OptionRow(label: "Fit  ·  default", isSelected: mode == "original") { setVideoSize("original") },
                OptionRow(label: "Fill  ·  crop to screen", isSelected: mode == "fill" || mode == "zoom") { setVideoSize("fill") },
                OptionRow(label: "Stretch  ·  fill, distort", isSelected: mode == "stretch") { setVideoSize("stretch") },
            ]
        case .playback:
            var rows: [OptionRow] = [OptionRow(label: "Speed", isHeader: true)]
            for s in playbackSpeeds {
                rows.append(OptionRow(label: s == 1.0 ? "Normal  ·  1×" : "\(s.formatted())×",
                                      isSelected: abs(playSpeed - s) < 0.01) {
                    setPlaybackSpeed(s)
                })
            }
            return rows
        case .playerSettings:
            return playerSettingsRows()
        case .engine:
            return engineRows()
        case .sleep:
            return sleepRows()
        case .skipEditor:
            return skipEditorRows()
        case .episodes:
            var rows = [OptionRow(label: "Refresh episode list") {
                if episodeInventoryUnavailable, let current = curMeta {
                    refreshTerminalSeriesInventory(for: current)
                } else {
                    hydrateDirectResumeSeriesInventory(force: true)
                }
            }]
            if allEpisodes.isEmpty {
                rows.append(OptionRow(label: directResumeInventoryRefreshPending
                    ? "Loading episodes…" : "Episode list unavailable. Try refreshing.", isHeader: true))
            }
            rows += allEpisodes.map { ep in
                OptionRow(label: "E\(ep.episodeNumber)  ·  \(ep.episodeTitle)", isSelected: ep.id == curMeta?.videoId) {
                    // Re-picking the CURRENT episode (an immediate replay of the one that just finished) keeps the
                    // same ScrobbleCoordinator session key, so without a fresh per-playback token the scrobble start
                    // is suppressed as a same-session re-entry (startSent still latched) and the replay never
                    // scrobbles. Mint a new token so the coordinator opens a fresh session. A DIFFERENT episode
                    // changes the key and resets the latches on its own, so it needs no re-mint here.
                    if ep.id == curMeta?.videoId { playbackSessionID = UUID().uuidString }
                    play(episode: ep)
                }
            }
            return rows
        case .chapters:
            let chs = coordinator.player?.editionChapters() ?? []
            if chs.isEmpty { return [OptionRow(label: "No chapters", isHeader: true)] }
            // Current chapter = the last one starting at or before the play head; selecting seeks to it.
            let currentIdx = chs.lastIndex { $0.start <= currentTime + 0.5 }
            return chs.enumerated().map { i, ch in
                OptionRow(label: ch.title.isEmpty ? "Chapter \(i + 1)" : ch.title,
                          detail: timeString(ch.start), isSelected: i == currentIdx) {
                    issueSeek(to: ch.start, reason: "chapter")
                }
            }
        case .sources:
            return sourceRows()
        case .sourceAudio:
            return audioLanguageFilterRows()
        case .quality:
            // Best playable stream per distinct resolution (4K / 1080p / …), best-first, mirroring the
            // iOS in-player quality picker. Picking one switches the stream in place at the same spot.
            let groups = sourcePanelGroups
            let revision = DebridKeys.shared.revision
            let prepared = sourceRanking.prepared(for: groups, target: sourcePanelTarget, revision: revision)
            if prepared == nil, sourceRanking.isPreparing {
                return [preparingSourcesRow, OptionRow(accessibilityID: "quality.close", label: "Close") { closePanel() }]
            }
            let opts = prepared?.quality ?? []
            guard let target = sourcePanelTarget, opts.count > 1 else {
                return [OptionRow(label: opts.isEmpty ? "No quality available" : "Only one quality available", isHeader: true),
                        OptionRow(accessibilityID: "quality.close", label: "Close") { closePanel() }]
            }
            let owner = EpisodeSourceOwner(core: core, account: account)
            return opts.compactMap { opt in
                // Ranking keeps the first equal winner. Capture that exact origin before displaying it.
                guard let group = groups.first(where: { $0.streams.contains(opt.stream) }) else { return nil }
                let row = TVSourcePanelPolicy.Row(target: target, owner: owner, revision: revision,
                    origin: SourceOrigin(id: group.id, addon: group.addon), stream: opt.stream)
                return OptionRow(accessibilityID: "quality.\(opt.label)", label: opt.label,
                    detail: StreamRanking.sourceDetail(opt.stream).size ?? "",
                    isSelected: playableURL(for: opt.stream) == curURL) {
                    resolveAndSwitchStream(row)
                }
            }
        }
    }

    /// Group tracks by language so multiple same-language tracks read clearly (e.g. an "English" header
    /// with two variants), instead of a flat list of identical "English" rows.
    private func groupedTrackRows(_ tracks: [MPVTrack], select: @escaping (Int) -> Void) -> [OptionRow] {
        let groups = Dictionary(grouping: tracks) { $0.lang.isEmpty ? "und" : $0.lang.lowercased() }
        var rows: [OptionRow] = []
        for code in groups.keys.sorted(by: { langName($0) < langName($1) }) {
            guard let ts = groups[code] else { continue }   // defensive; key comes from groups.keys so always present (mirrors iOS)
            if ts.count == 1 {
                let t = ts[0]
                let detail = [
                    t.title.isEmpty ? nil : t.title,
                    t.unavailableReason
                ].compactMap { $0 }.joined(separator: " · ")
                rows.append(OptionRow(
                    label: langName(code),
                    detail: detail,
                    isSelected: t.isSelectable && t.selected,
                    isEnabled: t.isSelectable
                ) {
                    guard t.isSelectable else { return }
                    select(t.id)
                })
            } else {
                rows.append(OptionRow(label: langName(code), isHeader: true))
                for (i, t) in ts.enumerated() {
                    rows.append(OptionRow(
                        label: t.title.isEmpty ? "Track \(i + 1)" : t.title,
                        detail: t.unavailableReason ?? "",
                        isSelected: t.isSelectable && t.selected,
                        isEnabled: t.isSelectable
                    ) {
                        guard t.isSelectable else { return }
                        select(t.id)
                    })
                }
            }
        }
        return rows
    }

    private func langName(_ code: String) -> String {
        // Delegate to the shared helper so tvOS shows FULL names (English/French/Italian) and handles
        // 3-letter ISO 639-2 codes (eng/fre/ita) and region-tagged codes (pt-BR) gracefully, matching iOS/Mac.
        fullLanguageName(code)
    }

    /// Canonical key for the per-language subtitle groups: lowercase, with 3-letter ISO 639-2 codes folded
    /// to their 2-letter base (eng -> en) so embedded, add-on and community subs share one language row.
    /// Empty / und / unknown all fold to "und" (one "Unknown" bucket), mirroring `groupedTrackRows`.
    private func subtitleLanguageKey(_ code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespaces).lowercased()
        guard !trimmed.isEmpty, trimmed != "und", trimmed != "unknown" else { return "und" }
        if Locale.current.localizedString(forLanguageCode: trimmed) != nil { return trimmed }
        if let base = Locale(identifier: trimmed).language.languageCode?.identifier, base != trimmed {
            return base
        }
        return trimmed
    }

    // MARK: - Skip-segment editor panel (tvOS)

    /// The skip editor's rows. Type section (intro / recap / outro / preview), Start + End time rows
    /// (Left/Right adjust, Select snaps to the playhead), then a Submit row that reflects in-flight /
    /// success / error / already-submitted state. A previously-submitted type shows a check in its row.
    private func skipEditorRows() -> [OptionRow] {
        guard let m = curMeta, let editor = skipEditor, ownsSkipEditor(editor) else {
            return [OptionRow(label: "Reopen the editor for this source.", isHeader: true, isStatus: true),
                    OptionRow(label: "Close") { closePanel() }]
        }
        let edit = skipSubmission(m)
        let key = skipSubmitKey(m, type: skipEditType)
        let already = skipEditSubmittedKeys.contains(key)
        let segLen = max(0, skipEditEnd - skipEditStart)

        var rows: [OptionRow] = [OptionRow(label: "Type", isHeader: true)]
        for t in SkipDBSubmitView.SegmentType.available(in: m.type) {
            let tKey = skipSubmitKey(m, type: t)
            rows.append(OptionRow(label: t.label, detail: skipEditSubmittedKeys.contains(tKey) ? "submitted" : "",
                                  isSelected: skipEditType == t, isEnabled: !skipEditSubmitting) {
                guard !skipEditSubmitting, skipEditType != t else { return }
                skipEditType = t
                skipEditReport = nil
            })
        }

        rows.append(OptionRow(label: "Times", isHeader: true))
        rows.append(OptionRow(label: "Start", detail: timeString(skipEditStart), isEnabled: !skipEditSubmitting,
                              skipField: .start) {
            guard !skipEditSubmitting else { return }
            skipEditStart = max(0, (currentTime * 2).rounded() / 2)
            skipEditReport = nil
        })
        rows.append(OptionRow(label: "End", detail: timeString(skipEditEnd), isEnabled: !skipEditSubmitting,
                              skipField: .end) {
            guard !skipEditSubmitting else { return }
            skipEditEnd = max((currentTime * 2).rounded() / 2, skipEditStart + 0.5)
            skipEditReport = nil
        })
        rows.append(OptionRow(label: "Length", detail: String(format: "%.1fs", segLen), isHeader: true))

        if !skipEditSubmitting, skipEditReport == nil, let owner = skipFetchOwner, owner == currentSkipLookupOwner,
           let timestamp = skipEditorIntroEndMs, edit.suggestedIntroEnd(timestampMs: timestamp) != nil {
            let detail = String(format: "%d:%02d.%03d", timestamp / 60_000, timestamp / 1000 % 60, timestamp % 1000)
            rows.append(OptionRow(accessibilityID: "skip.useRecordedEnd", label: "Use recorded intro end", detail: detail) {
                refreshRecordedIntroEnd(for: editor, owner: owner, applying: (edit, timestamp))
            })
        }
        if let report = skipEditReport {
            for receipt in report.receipts {
                rows.append(OptionRow(label: receipt.line, isHeader: true, isStatus: true))
            }
            rows.append(OptionRow(accessibilityID: "skip.confirm", label: "Done") { closePanel() })
        } else if let issue = edit.issue {
            rows.append(OptionRow(label: issue, isHeader: true, isStatus: true))
        } else {
            rows.append(OptionRow(label: editor.destinations.summary(for: edit), isHeader: true, isStatus: true))
            let action = already ? "Resubmit" : "Submit"
            let label = skipEditSubmitting ? "Submitting…" : "\(action) \(skipEditType.label.lowercased())"
            rows.append(OptionRow(accessibilityID: "skip.confirm", label: label) {
                submitSkipEditor(meta: m, editor: editor)
            })
        }
        return rows
    }

    /// imdb:S:E:type key for the "already submitted" check, matching the iOS editor's key shape.
    private func skipSubmitKey(_ m: PlaybackMeta, type: SkipDBSubmitView.SegmentType) -> String {
        "\(m.libraryId):\(m.season ?? 0):\(m.episode ?? 0):\(type.rawValue)"
    }

    /// Adjust the focused Start/End row by one accelerating step, reusing the scrubber's press-repeat ramp
    /// (fine 10s taps, growing to 75s on a hold) so crossing a long film takes a few presses, not dozens.
    /// Clamped so Start stays >= 0 and End stays > Start; both within the file duration when it is known.
    private func adjustSkipTime(_ field: SkipField, _ dir: Int) {
        guard !skipEditSubmitting, let editor = skipEditor, ownsSkipEditor(editor) else { return }
        let now = Date().timeIntervalSinceReferenceDate
        if now - skipEditLastAdjustAt < 0.4, dir == skipEditLastDir {
            skipEditStep = min(skipEditStep + 6, 75)
        } else {
            skipEditStep = 10   // a pause, or a direction reversal, resets to fine steps so it does not overshoot
        }
        skipEditLastAdjustAt = now
        skipEditLastDir = dir
        let upper = duration > 0 ? duration : .greatestFiniteMagnitude
        let delta = Double(dir) * skipEditStep
        switch field {
        case .start:
            skipEditStart = min(max(0, skipEditStart + delta), max(0, min(upper, skipEditEnd) - 0.5))
        case .end:
            skipEditEnd = min(max(skipEditStart + 0.5, skipEditEnd + delta), upper)
        }
        skipEditReport = nil
        // Preview the new boundary under the playhead so the user sees where it lands, like the scrubber.
        let target = field == .start ? skipEditStart : skipEditEnd
        cancelPendingLibmpvResumeForUserSeek()
        coordinator.player?.seek(to: target)
        currentTime = target
        if showOptions { refreshPanelRowsPreservingAccessibilityFocus() }   // refresh the time readout in place
        scheduleHide()
    }

    /// The optional hint is read again on Select. A changed timestamp needs another explicit selection.
    private func refreshRecordedIntroEnd(for editor: SkipDBClient.Editor, owner: SkipLookupRequestOwner<PlayerLoadToken>,
                                         applying offer: (draft: SkipEditPolicy.Submission, timestampMs: Int)? = nil) {
        guard let attempt = skipFetchAttempt else { return }
        Task { @MainActor in
            @MainActor func current() -> Bool {
                guard showOptions, panelKind == .skipEditor, !skipEditSubmitting, skipEditReport == nil,
                      ownsSkipEditor(editor), skipFetchAttempt == attempt, skipFetchOwner == owner,
                      currentSkipLookupOwner == owner else { return false }
                guard let offer else { return true }
                return skipEditorIntroEndMs == offer.timestampMs && skipSubmission(editor.meta) == offer.draft
            }
            guard current() else { return }
            let latest = await SkipTimestampService.cachedIntroEnd(for: owner)
            guard current() else { return }
            skipEditorIntroEndMs = latest
            if let offer, latest == offer.timestampMs, let end = offer.draft.suggestedIntroEnd(timestampMs: latest) {
                skipEditEnd = end
            }
            let focusedOffer = panelRows.indices.contains(optionRow) && panelRows[optionRow].explicitAccessibilityID == "skip.useRecordedEnd"
            refreshPanelRowsPreservingAccessibilityFocus()
            if focusedOffer, !panelRows.contains(where: { $0.explicitAccessibilityID == "skip.useRecordedEnd" }),
               let end = panelRows.firstIndex(where: { $0.skipField == .end }) {
                optionRow = end
            }
        }
    }

    private func ownsSkipEditor(_ editor: SkipDBClient.Editor) -> Bool {
        skipEditor?.id == editor.id && !leftPlayback && !isCurrentLiveStream && !isTrailer
            && !hasUncommittedIssuedMedia && !persistenceBlockedForExit && pendingAdvance == nil && supersededAdvance == nil
            && assetSanityAttempt.isAccepted(owner: editor.load)
            && curMeta == editor.meta && playbackMutationTarget.stillOwnsCurrentContext(core: core)
            && editor.owns(load: coordinator.player?.activeLoadToken, session: playbackSessionID,
                           sourceGeneration: sourceSwitchGeneration, episodeGeneration: episodeSwitchGeneration)
    }

    private func skipSubmission(_ meta: PlaybackMeta) -> SkipEditPolicy.Submission {
        let launch = downloadedPlayback == nil ? self.meta : nil
        let row = SkipEditPolicy.CatalogueEpisode(
            seriesId: launch?.type.lowercased() == "series" ? launch?.libraryId : nil,
            videoId: meta.videoId, rows: episodes, refreshed: authoritativeSeriesEpisodes
        ) { ($0.id, $0.season, $0.episode) }
        return .init(mediaType: meta.type, imdbId: meta.libraryId, videoId: meta.videoId,
              saved: downloadedPlayback != nil, declaredSeason: meta.season, episode: meta.episode,
              kind: skipEditType.rawValue, startSeconds: skipEditStart, endSeconds: skipEditEnd,
              durationMs: SkipEditPolicy.submissionDurationMs(playerDurationSeconds: duration,
                  fallbackRuntimeSeconds: skipSubmissionFallbackRuntimeSeconds), catalogueEpisode: row)
    }

    private func submitSkipEditor(meta: PlaybackMeta, editor: SkipDBClient.Editor) {
        let current: @MainActor () -> Bool = { showOptions && panelKind == .skipEditor && ownsSkipEditor(editor) }
        let edit = skipSubmission(meta)
        guard !skipEditSubmitting, skipEditReport == nil, current(), edit.issue == nil else { return }
        let cut = duration
        let key = skipSubmitKey(meta, type: skipEditType)
        // Each provider invalidates its accepted edit independently of the primary receipt.
        skipEditorIntroEndMs = nil
        skipEditSubmitting = true
        refreshPanelRowsPreservingAccessibilityFocus()
        Task { @MainActor in
            let report = await SkipDBClient.submit(edit, to: editor.destinations, current: {
                current() && edit.retainsCatalogueEpisode(skipSubmission(editor.meta))
            }, lookupDuration: cut)
            guard current() else { return }
            if report.stored {
                skipEditSubmittedKeys.insert(key)
                invalidateSkipLookup()
                fetchSkipTimestamps()
            }
            skipEditReport = report
            skipEditSubmitting = false
            refreshPanelRowsPreservingAccessibilityFocus()
        }
    }

    // MARK: - Source switching (swap to another loaded source without leaving the player)

    private var isEpisodePlaybackContext: Bool {
        let target = pendingAdvance?.meta ?? curMeta ?? meta
        if let target, EpisodePlaybackIdentity.isEpisodicContext(
            type: target.type, season: target.season, episode: target.episode,
            videoID: target.videoId
        ) { return true }
        return pendingAdvance != nil || !episodes.isEmpty
    }

    private var sourceTargetMeta: PlaybackMeta? { pendingAdvance?.meta ?? curMeta }
    @State private var isolatedEpisodeSources: [String: WatchedRelease.Panel] = [:]
    @State private var isolatedEpisodeSourceOwner: EpisodeSourceOwner?
    @State private var directResumeSourceTask: Task<Void, Never>?
    @State private var directResumeSourceGeneration = UUID()
    @State private var sourcePanelRequest: TVSourcePanelPolicy.Target?
    @State private var preparedSourceRequest: TVSourcePanelPolicy.Target?

    private func retainEpisodeSources(_ groups: [CoreStreamSourceGroup], titleID: String, videoID: String,
                                      resume: WatchedRelease.Panel? = nil, owner: EpisodeSourceOwner, refreshing: Bool = false) {
        guard owner.isCurrent else { return }
        let stillCurrent = isolatedEpisodeSourceOwner?.isCurrent == true
        let media = pendingAdvance?.meta ?? curMeta
        let sameMount = refreshing && media?.libraryId == titleID && media?.videoId == videoID
        let prior: WatchedRelease.Panel?
        if !sameMount {
            prior = nil
        } else if let existing = isolatedEpisodeSources[videoID] {
            prior = stillCurrent ? existing : nil
        } else {
            prior = playbackMutationTarget.stillOwnsCurrentContext(core: core) ? resume : nil
        }
        let ref = pendingAdvance == nil ? curDebridRef : pendingAdvance?.debridRef
        let panel = WatchedRelease.episodePanel(
            titleID: titleID, videoID: videoID, groups: groups, previous: prior,
            stream: curSourceStream, url: curURL, resolvedHash: ref?.infoHash ?? currentTorrentHash,
            profile: ProfileStore.shared.activeID?.uuidString, installation: mountedInstallation)
        isolatedEpisodeSources = stillCurrent ? isolatedEpisodeSources.filter { $0.key == curMeta?.videoId } : [:]
        isolatedEpisodeSources[videoID] = panel
        isolatedEpisodeSourceOwner = owner
        refreshSourceOptionCounts()
        refreshOpenSourcePanel()
    }

    private func episodeHint(for meta: PlaybackMeta?) -> DebridEpisode? {
        guard isEpisodePlaybackContext, let season = meta?.season, season >= 0,
              let episode = meta?.episode, episode > 0 else { return nil }
        return DebridEpisode(season: season, episode: episode)
    }

    /// Episode panels and failover use only the explicitly targeted stream id. Movies retain the resident
    /// fallback because their engine request has no sibling episode slots to leak across.
    private var currentSourceGroups: [CoreStreamSourceGroup] {
        guard downloadedPlayback == nil else { return [] }
        if isEpisodePlaybackContext, let id = sourceTargetMeta?.videoId {
            if let owned = isolatedEpisodeSources[id] {
                return owned.titleID == sourceTargetMeta?.libraryId && isolatedEpisodeSourceOwner?.isCurrent == true ? owned.groups : []
            }
            return core.streamGroups(forStreamId: id)
        }
        if let id = sourceTargetMeta?.videoId {
            let scoped = core.streamGroups(forStreamId: id)
            if !scoped.isEmpty { return scoped }
        }
        return core.streamGroups()
    }

    /// A covered detail page can still own the shared slot. Never offer its fallback rows
    /// as manual choices for a different title, including when only one result exists.
    private var sourcePanelGroups: [CoreStreamSourceGroup] {
        guard downloadedPlayback == nil, let target = sourcePanelTarget else { return [] }
        if isEpisodePlaybackContext, let owned = isolatedEpisodeSources[target.videoID] {
            guard owned.titleID == target.titleID, isolatedEpisodeSourceOwner?.isCurrent == true else { return [] }
            return owned.groups
        }
        guard core.metaDetails?.selectedMetaID == target.titleID else { return [] }
        return core.streamGroups(forStreamId: target.videoID)
    }

    private func playableURL(for stream: CoreStream, episode: Bool? = nil) -> URL? {
        EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
            isUsenet: stream.isUsenet, resolvedURL: nil,
            fallbackURL: stream.playableURL(isEpisode: episode ?? isEpisodePlaybackContext)
        )
    }

    /// The add-on NAME that supplied `stream` - the app-owned identity `StreamRanking` matches a pin, the
    /// sticky record and the provider-health penalty on (`manifest.name`), as opposed to `engineAddonBase`'s
    /// base URL, which the engine uses for attribution. nil when the stream is not in the loaded groups
    /// (a pasted link, or a Continue-Watching resume whose sources have not arrived yet).
    private func addonName(for stream: CoreStream) -> String? {
        currentSourceGroups.first { $0.streams.contains(stream) }?.addon
    }

    private func engineAddonBase(for stream: CoreStream,
                                 groups: [CoreStreamSourceGroup]? = nil) -> String? {
        WatchedRelease.engineBase(for: stream, groups: (groups ?? currentSourceGroups),
                                  profile: ProfileStore.shared.activeID?.uuidString ?? "",
                                  selectedInstallation: mountedInstallation)
    }

    private func knownCachedHash(for stream: CoreStream) -> Set<String>? {
        guard stream.isTorrent, let hash = stream.infoHash?.lowercased(), debridCachedHashes.contains(hash) else { return nil }
        return [hash]
    }

    private func resolvedEpisodeRef(for stream: CoreStream, userInitiated: Bool,
                                    meta: PlaybackMeta?) async -> DebridPlaybackRef? {
        let hint = episodeHint(for: meta)
        if isEpisodePlaybackContext, stream.url == nil, hint == nil { return nil }
        return await DebridCoordinator.shared.resolvedPlaybackRef(
            for: stream, episode: hint, confirmedCachedHashes: knownCachedHash(for: stream),
            providerEvidence: debridProviders?.evidence(for: stream), permitsProviderCreate: userInitiated)
    }

    @discardableResult
    private func bindEngine(to stream: CoreStream, meta: PlaybackMeta,
                            resolvedURL: URL? = nil,
                            groups: [CoreStreamSourceGroup]? = nil) -> String? {
        guard let base = engineAddonBase(for: stream, groups: groups) else { return nil }
        guard isEpisodePlaybackContext else {
            return core.loadEnginePlayer(for: stream, sourceGroupID: base) ? meta.videoId : nil
        }
        let succeeded = core.loadEnginePlayer(
            for: stream, videoId: meta.videoId, libraryId: meta.libraryId,
            base: base, resolvedURL: resolvedURL
        )
        return EpisodePlaybackIdentity.boundVideoID(
            requestedVideoID: meta.videoId, bindingSucceeded: succeeded
        )
    }

    private var sourcePanelTarget: TVSourcePanelPolicy.Target? {
        guard let target = sourceTargetMeta, !target.libraryId.isEmpty, !target.videoId.isEmpty else { return nil }
        return .init(titleID: target.libraryId, videoID: target.videoId,
                     sourceGeneration: sourceSwitchGeneration, episodeGeneration: episodeSwitchGeneration)
    }

    /// Drawing, the remote cursor and the gamepad must agree even before the first result.
    private var canOpenSources: Bool {
        TVSourcePanelPolicy.canOpen(playable: altSourceCount, hasOnlineTitle: sourcePanelTarget != nil
            && downloadedPlayback == nil && !isTrailer && !isCurrentLiveStream && !(curURL ?? url).isFileURL)
    }

    private func refreshOpenSourcePanel() {
        if showOptions && (panelKind == .sources || panelKind == .quality) {
            refreshPanelRowsPreservingAccessibilityFocus()
        }
    }

    private func sourcePanelProgress(for target: TVSourcePanelPolicy.Target) -> (retained: Bool, loaded: Int, total: Int) {
        if isEpisodePlaybackContext, let owned = isolatedEpisodeSources[target.videoID],
           owned.titleID == target.titleID, isolatedEpisodeSourceOwner?.isCurrent == true {
            return (true, 0, 0)
        }
        guard core.metaDetails?.selectedMetaID == target.titleID else { return (false, 0, 0) }
        let progress = core.streamLoadProgress(forStreamId: target.videoID)
        return (false, progress.loaded, progress.total)
    }

    private func requestMissingEpisodeSources() {
        guard isEpisodePlaybackContext, let current = sourceTargetMeta, let target = sourcePanelTarget,
              !leftPlayback, !refinding, !loadFailed, downloadedPlayback == nil,
              !isTrailer, !isCurrentLiveStream, !(curURL ?? url).isFileURL else { return }
        let progress = sourcePanelProgress(for: target)
        guard TVSourcePanelPolicy.needsLookup(target: target, requested: sourcePanelRequest,
                  hasGroups: progress.retained || !sourcePanelGroups.isEmpty, registered: progress.total,
                  ownedByAdvance: pendingAdvance != nil || preparedSourceRequest == target) else { return }
        hydrateEpisodeSourcesForPlayerUI(current)
    }

    @State private var hasQualityOptions: Bool = false

    private var preparingSourcesRow: OptionRow {
        OptionRow(accessibilityID: "sources.preparing", label: "Finding sources…", isHeader: true, isStatus: true)
    }

    private func clearSourceOptionCounts() {
        sourceRanking.retire()
        setSourceOptionCounts(playable: 0, quality: false)
    }

    private func setSourceOptionCounts(playable: Int, quality: Bool) {
        altSourceCount = playable
        hasQualityOptions = quality
        guard !quality, selected == .quality || lastButton == .quality else { return }
        let fallback: Control = canOpenSources ? .sources : .playback
        if selected == .quality { selected = fallback }
        if lastButton == .quality { lastButton = fallback }
    }

    /// Keep URL admission and the visible button gates on the player actor. Prepare both
    /// ranked lists once, off the input path, as soon as the first sources arrive.
    private func refreshSourceOptionCounts() {
        guard !Task.isCancelled else { return }
        let groups = sourcePanelGroups
        guard !leftPlayback, let target = sourcePanelTarget, !groups.isEmpty,
              playbackMutationTarget.stillOwnsCurrentContext(core: core) else {
            clearSourceOptionCounts()
            return
        }
        let revision = DebridKeys.shared.revision
        let episode = isEpisodePlaybackContext
        let request = TVPlayerSourceRanking.Request(
            target: target, revision: revision, groups: groups, scoring: sourcePanelScoring()
        ) { playableURL(for: $0, episode: episode) != nil }
        let accepted = sourceRanking.update(request, owner: EpisodeSourceOwner(core: core, account: account)) { ready in
            guard !self.leftPlayback, self.sourcePanelTarget == target else { return }
            if ready { self.refreshSourceOptionCounts() }
            else { self.clearSourceOptionCounts() }
            self.refreshOpenSourcePanel()
        }
        setSourceOptionCounts(playable: accepted ? request.playableCount : 0, quality: sourceRanking.offersQuality)
    }

    /// The file carries embedded chapter markers (beyond the implicit whole-file chapter), so the Chapters
    /// navigator is worth offering. Same mpv chapter-list the skip-intro detector reads, but from the CACHED
    /// count that `refreshSkipSegments` already fetches: the live form ran 1 + 2N synchronous
    /// `mpv_get_property` calls on the main thread on every body pass.
    private var hasChapters: Bool { chapterCount > 1 }

    /// The full list stays on the detail page. The prepared rows retain provider order
    /// and contain at most five per provider, sixty total.
    private func sourceRows() -> [OptionRow] {
        var count = 0
        let target = sourcePanelTarget
        let groups = sourcePanelGroups
        var rows: [OptionRow] = []
        let pending = target.map { key in
            if preparedSourceRequest == key || (sourcePanelRequest == key && directResumeSourceTask != nil) { return true }
            let progress = sourcePanelProgress(for: key)
            if progress.retained { return false }
            return pendingAdvance != nil || progress.loaded < progress.total
        } ?? false
        if let status = TVSourcePanelPolicy.status(playable: altSourceCount, pending: pending) {
            rows.append(OptionRow(accessibilityID: "sources.status", label: status, isHeader: true, isStatus: true))
        }
        guard let target, !groups.isEmpty, altSourceCount > 0 else {
            rows.append(OptionRow(accessibilityID: "sources.close", label: "Close") { closePanel() })
            return rows
        }
        let owner = EpisodeSourceOwner(core: core, account: account)
        let revision = DebridKeys.shared.revision
        let badgeStyle = PlayerSourceBadges.Style()
        var groupCount = 0
        if hasQualityOptions {
            rows.append(OptionRow(accessibilityID: "sources.quality", label: "Quality", detail: "›") {
                openPanel(.quality)
            })
        }
        rows.append(OptionRow(accessibilityID: "sources.audio", label: "Audio", detail: "›") {
            openPanel(.sourceAudio)
        })
        rows.append(OptionRow(accessibilityID: "sources.heading", label: "Sources", isHeader: true))
        guard let prepared = sourceRanking.prepared(for: groups, target: target, revision: revision) else {
            if sourceRanking.isPreparing { rows.append(preparingSourcesRow) }
            return rows
        }
        for group in prepared.sources {
            let groupIdentity = VXProbeRedaction.identityToken(group.id)
            groupCount += 1
            rows.append(OptionRow(
                accessibilityID: "sources.group.\(groupIdentity)",
                label: SourceBadgeSample.title(group.addon, fallback: "Group \(groupCount)"),
                isHeader: true
            ))
            for stream in group.streams {
                count += 1
                let info = StreamRanking.sourceRowDetail(stream)
                let name = SourceBadgeSample.title(stream.name, fallback: "Source \(count)")
                let facts = StreamRanking.displayedRowFacts(stream, debridCached: nil)
                let badges = PlayerSourceBadges(style: badgeStyle, name: name, facts: facts)
                let row = TVSourcePanelPolicy.Row(target: target, owner: owner, revision: revision,
                    origin: SourceOrigin(id: group.id, addon: group.addon), stream: stream)
                rows.append(OptionRow(
                    accessibilityID: "sources.stream.\(groupIdentity).\(VXProbeRedaction.identityToken(stream.id))",
                    label: "\(info.tags)   \(name)",
                    detail: info.size ?? "",
                    isSelected: playableURL(for: stream) == curURL,
                    sourceBadges: badges
                ) {
                    resolveAndSwitchStream(row)
                })
            }
        }
        return rows
    }

    private func sourcePanelScoring() -> StreamRanking.PanelScoring {
        let audio = TrackPreferences.$audioLanguagesOverride.withValue(sessionAudioLanguages) {
            TrackPreferences.current.audioLanguages
        }
        return .init(source: SourcePreferences.reading, sourceAudio: audio,
                     qualityAudio: TrackPreferences.current.audioLanguages, releases: UsenetReleaseMemory.shared.snapshot())
    }

    /// The in-player source panel's session audio-language filter (iOS parity, #204): an "Audio" header with
    /// "Auto" + the curated language list. Selecting a language sets `sessionAudioLanguages`, which re-ranks
    /// the rows built above so releases carrying that audio float up.
    private func audioLanguageFilterRows() -> [OptionRow] {
        var rs: [OptionRow] = [OptionRow(
            accessibilityID: "source-audio.heading",
            label: String(localized: "Audio"),
            isHeader: true
        )]
        rs.append(OptionRow(
            accessibilityID: "source-audio.auto",
            label: String(localized: "Auto"),
            isSelected: sessionAudioLanguages == nil
        ) {
            sessionAudioLanguages = nil
            openPanel(.sources, preferredAccessibilityID: "sources.audio")
        })
        for lang in TrackPreferences.commonLanguages {
            rs.append(OptionRow(
                accessibilityID: "source-audio.language.\(lang.id)",
                label: lang.label,
                isSelected: sessionAudioLanguages == [lang.id]
            ) {
                sessionAudioLanguages = [lang.id]
                openPanel(.sources, preferredAccessibilityID: "sources.audio")
            })
        }
        return rs
    }

    /// The gear panel: player-wide settings that aren't tied to one media kind. Handoff to an
    /// installed external player (direct/debrid URLs only; a torrent's local-server URL dies when
    /// this app suspends), the decoder choice, and the info/QR rows that used to crowd Playback.
    private func setVideoSize(_ mode: String) {
        videoSize = mode
        coordinator.player?.setVideoSize(mode)
    }

    private func setPlaybackSpeed(_ value: Double) {
        playSpeed = value
        coordinator.player?.setSpeed(value)
    }

    private func togglePlaybackInfo() {
        showStats.toggle()
        withAnimation { showOptions = false }
    }

    private var liveProgrammeOffer: LiveProgrammePlayback? {
        guard ownsLivePresentation(), !leftPlayback, isCurrentLiveStream, watchPartyModel == nil,
              !isTrailer, downloadedPlayback == nil, !ProfileStore.shared.needsPicker,
              playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return nil }
        return LiveProgrammePlayback(navigation: liveNavigation, player: coordinator.player as? AVPlayerEngineController,
                                     meta: curMeta, source: curSourceStream, initial: initialSourceStream,
                                     url: curURL, delayed: delayedLiveMount)
    }

    private func seekLiveProgramme(_ offer: LiveProgrammePlayback) {
        guard !liveSeekPending, showOptions, panelKind == .playerSettings, acceptsPlayerCommand(withPanel: true) else { return }
        liveSeekPending = true
        Task { @MainActor in
            defer { liveSeekPending = false }
            let accepted = await offer.seek {
                guard showOptions, panelKind == .playerSettings, acceptsPlayerCommand(withPanel: true) else { return nil }
                return liveProgrammeOffer
            }
            guard showOptions, panelKind == .playerSettings, ownsLivePresentation(), liveNavigation?.isCurrent == true,
                  coordinator.player?.activeLoadToken == offer.mount.load else { return }
            if accepted {
                delayedLiveMount = offer.programme == nil ? nil : offer.mount
                closePanel()
            } else {
                showEngineNote(String(localized: "The live window changed or seeking is unavailable."))
            }
        }
    }

    private func openLiveChannel(_ station: LiveGuideChannel) {
        guard let navigation = liveNavigation, ownsLivePresentation(), !leftPlayback,
              showOptions, panelKind == .playerSettings, acceptsPlayerCommand(withPanel: true),
              !ProfileStore.shared.needsPicker, playbackMutationTarget.stillOwnsCurrentContext(core: core),
              isCurrentLiveStream, !isTrailer, downloadedPlayback == nil, watchPartyModel == nil,
              curMeta?.type == navigation.steps.current.type, curMeta?.videoId == navigation.steps.current.id,
              curMeta?.libraryId == navigation.steps.current.id else { return }
        if !navigation.open(station, leave: { showOptions = false; leavePlayback() }) {
            showEngineNote(String(localized: "The channel list has changed. Open Live TV to choose a channel."))
        }
    }

    private struct PictureInPictureRequest: Equatable {
        let load: PlayerLoadToken
        let item: UInt64
        let command: AVPlayerPictureInPictureCommand

        var entering: Bool {
            if case .start = command { return true }
            return false
        }
    }

    private func allowsPictureInPictureInput(_ url: URL, hint: String?) -> Bool {
        guard TVPictureInPictureInput.supports(url),
              url.pathComponents.count < 3 || streamingServerTorrentHash(of: url) == nil else { return false }
        // Direct native files may have no remux record. An explicit P7 hint
        // can withhold entry but is never sufficient to enable it.
        return hint?.range(of: #"(?:^|[^a-z0-9])(?:dv(?:he|h1|p)?|dovip?|dolby[ ._-]?vision|profile|p)[ ._-]?0?7(?:[ ._-]?(?:fel|mel))?(?:[^a-z0-9]|$)"#,
                           options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// Options are snapshots. Revalidate the physical item and AVKit attachment
    /// at each remote press, including retries that retain the logical load.
    private func pictureInPictureRequest(for player: any PlayerEngine) -> PictureInPictureRequest? {
        guard coordinator.player === player, let load = player.activeLoadToken,
              !leftPlayback, !loadFailed, hasStartedPlaying, !switchingEpisode,
              pendingAdvance == nil, supersededAdvance == nil, !hasUncommittedIssuedMedia,
              avToMPVHandoff == nil, !avToMPVHandoffBlocked,
              pictureInPictureViewerUnlocked, playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return nil }
        var state: AVPlayerPictureInPictureState
        let item: UInt64
        if let direct = player as? AVPlayerEngineController {
            guard let available = direct.tvPictureInPictureState else { return nil }
            state = available
            item = direct.currentItemGeneration
        } else {
            #if VORTX_AETHER_ENGINE
            guard let aether = player as? AetherEngineController else { return nil }
            state = aether.pictureInPicture.state
            item = state.generation
            #else
            return nil
            #endif
        }
        if !state.isActive, activeNativeLease != nil || !allowsPictureInPictureInput(curURL ?? url, hint: curHint ?? sourceHint) {
            return nil
        }
        guard let command = state.isActive ? state.requestStop() : state.requestStart() else { return nil }
        return .init(load: load, item: item, command: command)
    }

    private func pictureInPictureRow() -> OptionRow? {
        guard let player = coordinator.player, let request = pictureInPictureRequest(for: player) else { return nil }
        let source = sourceSwitchGeneration, episode = episodeSwitchGeneration
        let label = request.entering ? String(localized: "Enter Picture in Picture") : String(localized: "Exit Picture in Picture")
        return OptionRow(accessibilityID: "player.pictureInPicture", label: label) { [self, weak player] in
            guard let player, source == sourceSwitchGeneration, episode == episodeSwitchGeneration,
                  request == pictureInPictureRequest(for: player) else { return }
            let accepted: Bool
            if let direct = player as? AVPlayerEngineController {
                accepted = request.entering ? direct.startPictureInPicture() : direct.stopPictureInPicture()
            } else {
                #if VORTX_AETHER_ENGINE
                guard let driver = (player as? AetherEngineController)?.pictureInPicture else { return }
                accepted = request.entering ? driver.startPictureInPicture() : driver.stopPictureInPicture()
                #else
                return
                #endif
            }
            // AVKit restores this same mounted presentation. Only the settings
            // panel closes, leaving the native layer and playback owner intact.
            if accepted { closePanel() }
            else { refreshPanelRowsPreservingAccessibilityFocus() }
        }
    }

    private var pictureInPictureViewerUnlocked: Bool {
        !ProfileStore.shared.needsPicker && ProfileStore.shared.pickerPresentation().pinChallenge == nil
    }

    private func reconcilePictureInPictureViewer() {
        // The same visible account and profile can receive an entirely new grant.
        guard !leftPlayback, playbackMutationTarget.stillOwnsCurrentContext(core: core) else {
            retirePictureInPictureForViewerChange()
            return
        }
        guard pictureInPictureViewerUnlocked else {
            retirePictureInPictureForViewerChange(pickerOnly: true)
            return
        }
        // Unlock only permits a fresh attachment. It never replays a start.
        guard let suspended = pictureInPicturePickerSuspended else { return }
        pictureInPicturePickerSuspended = nil
        guard coordinator.player?.activeLoadToken == suspended else { return }
        (coordinator.player as? AVPlayerEngineController)?.reconcileTVPictureInPicture()
        #if VORTX_AETHER_ENGINE
        (coordinator.player as? AetherEngineController)?.reconcileTVPictureInPicture()
        #endif
    }

    private func retirePictureInPictureForViewerChange(pickerOnly: Bool = false) {
        pictureInPicturePickerSuspended = pickerOnly ? coordinator.player?.activeLoadToken : nil
        (coordinator.player as? AVPlayerEngineController)?.retireTVPictureInPicture()
        #if VORTX_AETHER_ENGINE
        (coordinator.player as? AetherEngineController)?.pictureInPicture.invalidate()
        #endif
    }

    private func playerSettingsRows() -> [OptionRow] {
        var rows: [OptionRow] = []
        if let row = pictureInPictureRow() { rows.append(row) }
        if isCurrentLiveStream, !isTrailer, watchPartyModel == nil {
            if let offer = liveProgrammeOffer {
                rows.append(OptionRow(label: offer.label, detail: offer.programme?.title ?? "") { seekLiveProgramme(offer) })
            } else {
                rows.append(OptionRow(label: String(localized: "Programme restart unavailable for this source"), isEnabled: false))
            }
        }
        if isCurrentLiveStream, let navigation = liveNavigation, navigation.isCurrent, watchPartyModel == nil,
           navigation.steps.previous != nil || navigation.steps.next != nil {
            rows.append(OptionRow(label: String(localized: "Live TV · Choose source"), isHeader: true))
            if let previous = navigation.steps.previous {
                rows.append(OptionRow(label: String(localized: "Previous channel"), detail: previous.name) { openLiveChannel(previous) })
            }
            if let next = navigation.steps.next {
                rows.append(OptionRow(label: String(localized: "Next channel"), detail: next.name) { openLiveChannel(next) })
            }
        }
        if !isTrailer {
            rows.append(OptionRow(label: "Playback queue", detail: "\(PlaybackTitleQueue.shared.count)  ›") { openPanel(.queue) })
            if canOpenWatchParty {
                rows.append(OptionRow(label: "Watch Party", detail: "›") { openWatchPartyPanel() })
            }
        }
        // Handoff only when the URL is self-contained. A header-gated stream needs specific request
        // headers (it is either playing through our embedded /proxy/ on a loopback URL, or as a
        // bare CDN URL whose headers live on mpv); an external player gets neither and cannot
        // replay it, so it would just fail. Hide handoff in that case.
        let handoffEligible = !isTorrentPlayback && (curHeaders?.isEmpty ?? true)
        if handoffEligible, downloadedPlayback == nil, let url = curURL, url.user == nil, url.password == nil,
           SourcePlayerChoicePolicy.canHandOffExternally(url: url, isTorrent: false,
               isUsenet: curDebridRef?.nativeUsenetLease != nil, requestHeaders: curHeaders) {
            let players = ExternalPlayers.menu()
            if !players.isEmpty {
                rows.append(OptionRow(label: "Play in", isHeader: true))
                if let caption = selectedInfuseCaption, players.contains(where: { $0.scheme == "infuse" }) {
                    let site = caption.proof.url.host ?? "the public site"
                    rows.append(OptionRow(label: "Only the separate send option shares the selected WebVTT address from \(site). Infuse fetches it independently.",
                                          isHeader: true, isStatus: true))
                } else if let notice = InfuseDeepLink.captionNotice(selected: captureSubtitleChoice() != .off) {
                    rows.append(OptionRow(label: notice, isHeader: true, isStatus: true))
                }
                let viewer = playbackMutationTarget, load = coordinator.player?.activeLoadToken
                let source = sourceSwitchGeneration, episode = episodeSwitchGeneration
                let current: @MainActor @Sendable () -> Bool = {
                    !leftPlayback && load != nil && coordinator.player?.activeLoadToken == load &&
                        curURL == url && sourceSwitchGeneration == source && episodeSwitchGeneration == episode &&
                        playbackMutationTarget == viewer && viewer.stillOwnsCurrentContext(core: core)
                }
                for player in players {
                    let open: @MainActor (InfuseSelectedCaption?) -> Void = { caption in
                        guard current() else { return }
                        let route = UUID()
                        externalRouteGeneration = route
                        let stillSelected: @MainActor @Sendable () -> Bool = {
                            current() && (caption == nil || (player.scheme == "infuse" && externalRouteGeneration == route
                                && selectedInfuseCaption?.id == caption?.id))
                        }
                        Task { @MainActor in
                            guard stillSelected() else { return }
                            let released = await caption?.release(consent: true, current: stillSelected)
                            guard stillSelected() else { return }
                            guard caption == nil || released != nil else {
                                showEngineNote("The public subtitle changed or expired. Choose Infuse alone to send only the video.")
                                return
                            }
                            ExternalPlayers.open(url, in: player, metadata: curMeta, startSeconds: currentTime,
                                                 durationSeconds: duration > 0 ? duration : skipSubmissionFallbackRuntimeSeconds,
                                                 subtitle: released, isCurrent: stillSelected) { launched in
                                guard current(), stillSelected() else { return }
                                guard launched else {
                                    showEngineNote("Could not open the other player. Playback stays in VortX.")
                                    return
                                }
                                saveProgress(at: currentTime)
                                viewerPause()
                            }
                        }
                        withAnimation { showOptions = false }
                    }
                    rows.append(OptionRow(label: player.name, detail: "›") { open(nil) })
                    if player.scheme == "infuse", infuseCaptionScope != nil {
                        if let caption = selectedInfuseCaption {
                            rows.append(OptionRow(label: "Send video and selected public subtitles to Infuse") { open(caption) })
                        }
                        rows.append(OptionRow(label: "Preview public WebVTT or SRT in VortX") {
                            guard current() else { return }
                            showOptions = false
                            previewInfuseCaption()
                        })
                    }
                }
            }
        }
        // Decoder toggle is libmpv-only: AVPlayer always decodes in hardware and setHardwareDecoding is a
        // no-op there, so hide the Hardware/Software rows when the AVFoundation engine is active (#76).
        if coordinator.player is MPVMetalViewController {
            rows.append(OptionRow(label: "Decoder", isHeader: true))
            let hw = coordinator.player?.hardwareDecoding ?? true
            let hardwareDetail = (coordinator.player as? MPVMetalViewController)?
                .hardwareDecoderSettingDetail ?? "recommended"
            rows.append(OptionRow(label: "Hardware", detail: hardwareDetail, isSelected: hw) {
                coordinator.player?.setHardwareDecoding(true)
            })
            rows.append(OptionRow(label: "Software  ·  if video misbehaves", isSelected: !hw) {
                coordinator.player?.setHardwareDecoding(false)
            })
        }
        // Player engine picker (P3, #76): reachable only when AVPlayer is a real option for this stream (DV /
        // HLS / debrid; never torrents or a yt-direct sidecar pair). Lets the viewer flip libmpv <-> AVPlayer
        // mid-title for true Dolby Vision (AVPlayer) or wider format / libass subtitle support (libmpv).
        if canUseAVPlayerEngine || canUseAetherEngine || isAetherEngineActive {
            let engineName = isAetherEngineActive ? "AetherEngine" : (isAVPlayerActive ? "AVPlayer" : "VortX Player")
            rows.append(OptionRow(label: "Playback", isHeader: true))
            rows.append(OptionRow(label: "Player engine",
                                  detail: "\(engineName)  ·  ›") {
                openPanel(.engine)
            })
        }
        // Sleep timer (parity with iOS/Mac): drill-in mirrors the "Player engine" row above. The detail
        // reflects the current arm state so the viewer sees it without opening the sub-panel.
        rows.append(OptionRow(label: "Sleep", isHeader: true))
        let sleepDetail = sleepAtEpisodeEnd ? "End of episode  ·  ›"
            : sleepMinutes.map { "\($0) min  ·  ›" } ?? "Off  ·  ›"
        rows.append(OptionRow(label: "Sleep timer", detail: sleepDetail) { openPanel(.sleep) })
        rows.append(OptionRow(label: String(localized: "Keyboard shortcuts"), isHeader: true))
        rows.append(OptionRow(label: String(localized: "Space or K: play/pause · J/L: seek · C: subtitles"), isHeader: true))
        rows.append(OptionRow(label: String(localized: "P/N: previous/next episode · S: skip · Esc: back"), isHeader: true))
        rows.append(OptionRow(label: String(localized: "A: audio menu · T: subtitle menu · I: playback info"), isHeader: true))
        rows.append(OptionRow(label: String(localized: "V: cycle aspect ratio · [ / ]: playback speed"), isHeader: true))
        rows.append(OptionRow(label: "Info", isHeader: true))
        rows.append(OptionRow(label: showStats ? "Hide playback info" : "Show playback info",
                              isSelected: showStats) {
            togglePlaybackInfo()
        })
        if shareLink != nil {
            rows.append(OptionRow(label: isTorrentPlayback ? "Magnet link  ·  QR for your phone"
                                                           : "Stream link  ·  QR for your phone") {
                withAnimation { showOptions = false }
                showStreamQR = true
            })
        }
        return rows
    }

    /// The Player Engine picker rows (P3, #76): flip libmpv <-> AVPlayer mid-title. The AVPlayer row appears
    /// only when it is a valid engine for this stream (guarded by the caller via `canUseAVPlayerEngine`).
    private func engineRows() -> [OptionRow] {
        let onAV = isAVPlayerActive
        let onAether = isAetherEngineActive
        var rows: [OptionRow] = []
        rows.append(OptionRow(label: "VortX Player  ·  all formats, styled subtitles", isSelected: !onAV && !onAether) {
            switchPlayerEngine(toAVPlayer: false)
        })
        if onAether || canUseAetherEngine {
            rows.append(OptionRow(label: "AetherEngine",
                                  detail: onAether || aetherEngineSwitchReady ? "" :
                    ((pendingAdvance != nil || supersededAdvance != nil || hasUncommittedIssuedMedia)
                        ? "waiting for playback transition" : "waiting for source recovery"),
                                  isSelected: onAether, isEnabled: onAether || aetherEngineSwitchReady) {
                switchPlayerEngine(toAVPlayer: false, toAether: true)
            })
        }
        if canUseAVPlayerEngine {
            rows.append(OptionRow(label: "AVPlayer  ·  Dolby Vision, HLS", isSelected: onAV) {
                switchPlayerEngine(toAVPlayer: true)
            })
        }
        return rows
    }

    /// The Sleep Timer picker rows (parity with iOS/Mac): Off, a set of timed auto-pauses, and, for a series
    /// with a next episode, "End of episode" (stop at the current item's end instead of auto-advancing).
    /// Option set matches the shipped iOS/Mac picker exactly so the two chromes stay in parity.
    private func sleepRows() -> [OptionRow] {
        var rows: [OptionRow] = [OptionRow(label: "Off", isSelected: sleepMinutes == nil && !sleepAtEpisodeEnd) {
            armSleep(minutes: nil, atEpisodeEnd: false)
        }]
        for m in [15, 30, 45, 60, 90] {
            rows.append(OptionRow(label: "\(m) minutes", isSelected: sleepMinutes == m && !sleepAtEpisodeEnd) {
                armSleep(minutes: m, atEpisodeEnd: false)
            })
        }
        // Only meaningful for a series with a next episode; it stops the auto-advance at the end of this one.
        if hasNextEpisode {
            rows.append(OptionRow(label: "End of episode", isSelected: sleepAtEpisodeEnd) {
                armSleep(minutes: nil, atEpisodeEnd: true)
            })
        }
        return rows
    }

    /// (Re)arm the sleep timer. `minutes` runs a timed auto-pause; `atEpisodeEnd` lets the current episode
    /// finish then stops (no auto-advance, handled in `autoAdvance`). Both nil/false = off. Cancels any prior
    /// timer. Transport input never touches this task, so only "Off"/re-arm (or a dismiss) cancels it. Mirrors
    /// PlayerScreen.armSleep; the timed pause reuses the existing togglePause path.
    private func armSleep(minutes: Int?, atEpisodeEnd: Bool) {
        sleepTask?.cancel(); sleepTask = nil
        sleepAtEpisodeEnd = atEpisodeEnd
        sleepMinutes = minutes
        guard let minutes else { return }
        let seconds = Double(minutes) * 60
        sleepTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            // Detach the player before pausing. A host heartbeat must never undo this timer.
            watchPartySleepHold = true
            if watchPartyModel != nil { invalidateWatchParty() }
            if !isPaused { viewerPause() }   // an armed sleep timer is a deliberate playback hold
            showEngineNote("Sleep timer: playback paused.")
            sleepMinutes = nil
        }
    }

    /// When the user has chosen a default external player (Settings → Play in), hand the launch stream
    /// straight to it instead of the built-in player, mirroring iOS. Only direct/debrid remote streams
    /// are eligible: torrents and header-gated streams play through our embedded server, whose loopback
    /// URL an external app can't replay. Trailers also stay native so their resolver path retains the
    /// in-app YouTube fallback. If the chosen app isn't actually installed the open() no-ops and the
    /// built-in player just keeps playing, so a missing app never strands the user on a dead screen.
    private func maybeRouteToDefaultExternalPlayer() {
        guard downloadedPlayback == nil, let player = ExternalPlayers.defaultPlayer(),
              !isTrailer,
              !isTorrentPlayback, (curHeaders?.isEmpty ?? true),
              let u = curURL, let host = u.host, host != "127.0.0.1", host != "localhost", host != "::1"
        else { return }
        ExternalPlayers.open(u, in: player, metadata: curMeta, startSeconds: resumeSeconds,
                            durationSeconds: skipSubmissionFallbackRuntimeSeconds)
    }

    /// A concise one-line label for a source: the first line of its name, else its description.
    private func sourceLabel(_ s: CoreStream) -> String {
        SourcePresentationPolicy.label(name: s.name, description: s.description)
    }

    /// Hand a stream to mpv, routing header-gated HTTP streams through the embedded server's
    /// proxy when it can (the official-Stremio path that makes picky CDNs like ok.ru play). The
    /// server applies the headers and rewrites the HLS playlist, so mpv fetches plain loopback
    /// and needs no headers of its own; everything else loads directly with mpv-applied headers.
    /// Values and header names are intentionally never emitted: both can carry credentials or caller data.
    private func safeHeaderReceipt(_ headers: [String: String]?) -> String {
        let values = headers ?? [:]
        // Providers control these keys. Bound classification before allocating a normalised set.
        let names = Set(values.keys.prefix(32).map { $0.prefix(64).lowercased() })
        return "count=\(min(values.count, 32)) hasRange=\(names.contains("range")) hasReferer=\(names.contains("referer")) hasUserAgent=\(names.contains("user-agent"))"
    }

    /// Failure text can originate in a provider, a remote server, AVFoundation, or libmpv. Keep the exportable
    /// source-hop record useful without accidentally emitting an upstream URL, filename, title, or response
    /// body carried inside that text.
    private func safeFailureClass(_ reason: String) -> String {
        let normalized = String(reason.prefix(512)).lowercased()
        if normalized.contains("zero-packet") { return "zero-packet" }
        if normalized.contains("no frame") { return "no-first-frame" }
        if normalized.contains("timeout") { return "timeout" }
        if normalized.contains("cancel") { return "cancelled" }
        if normalized.contains("remux") { return "remux" }
        if normalized.contains("resume") { return "resume" }
        if normalized.contains("stall") { return "stall" }
        return "other"
    }

    @discardableResult
    private func loadIntoPlayer(_ url: URL, headers: [String: String]?, live: Bool,
                                reusing loadToken: PlayerLoadToken? = nil,
                                contentHint: String? = nil,
                                resumeOrigin: Double? = nil,
                                preservingAbandonedResume: Bool = false,
                                recoveryOwner: PlayerLoadToken? = nil,
                                audioRecoveryOwner: PlayerLoadToken? = nil,
                                preparedRemux: VortXPreparedRemuxAttachment? = nil,
                                expectedPreparedRemuxOwner: VortXPreparedRemuxOwnerIdentity? = nil,
                                finalTransport: URL? = nil,
                                nativeSource: UsenetNodeClient.PlaybackSource = .mounted) -> PlayerLoadToken? {
        guard nativeSource.admits(url, mounted: activeNativeLease) else { return nil }
        // Every accepted source/rebind path funnels through this load command. Retire position telemetry from
        // the outgoing decoder while preserving per-media cancel/completion memory in the policy state.
        AutoSkipCountdownPolicy.invalidatePending(state: &autoSkipCountdown, position: currentTime)
        currentSkip = nil
        // Commit deferred-resume retirement only after native admission below. Refused loads retain
        // the current seek's deadline; both engines enqueue their callbacks on the main queue, so
        // an accepted load still retires it before any new-token event can reach this view.
        // Keep the yt-direct audio sidecar ONLY when reloading the launch URL itself (a trailer retry);
        // any other target (episode/source switch) is a normal content stream and must load sidecar-free.
        let sidecar = (url == self.url) ? audioSidecarURL : nil
        // Tell the libmpv lane whether the stream being loaded is Dolby Vision (same flag the engine router
        // uses) so a DV file that lands on libmpv (a DV torrent, or a DV MKV the remux lane could not run)
        // drives the Apple TV into DV display mode instead of HDR10. Use curHint (the CURRENTLY-playing stream's
        // signature, updated on every switch + binge auto-advance BEFORE this runs), NOT the immutable launch
        // sourceHint, so switching to a non-DV source clears DV mode and switching to a DV source engages it.
        coordinator.player?.contentIsDolbyVision = StreamRanking.isDolbyVision(
            contentHint ?? curHint ?? sourceHint ?? ""
        )
        // Real DV-profile evidence only ever survives from demoteAVPlayerToMPV's Coordinator handoff into a
        // FRESH mpv controller at makeController time, never through this function. Every load THIS
        // function issues targets an already-configured engine instance directly, so any evidence already
        // sitting on it belongs to a DIFFERENT prior source (or, in the demote-reissue race where curURL
        // changed underneath it, the WRONG url) and must not leak forward into this load. Mirrors iOS
        // PlayerScreen.loadIntoPlayer.
        if let mpv = coordinator.player as? MPVMetalViewController {
            mpv.dolbyVisionFallbackInfo = .unknown
        }
        guard let player = coordinator.player else { return nil }
        if let owner = player.activeLoadToken { adoptResumeSurfaceIfCurrent(loadToken: owner) }
        let retiringOwner = recoveryOwner ?? player.activeLoadToken
        clearCachedAudioOutputTruth()
        let requestedResumeOrigin = live ? 0 : (
            resumeOrigin ?? avSurfaceResumeOrigin ?? (hasStartedPlaying ? currentTime : (resumeSeconds ?? 0))
        )
        avSurfaceResumeOrigin = requestedResumeOrigin
        player.configureResumeOrigin(seconds: requestedResumeOrigin)
        // Revalidate the exact episode/source owner and the live engine route immediately before the existing
        // AVPlayer load. If the viewer enabled the Mac engine or changed engines since preloading, retire the
        // local candidate and execute the ordinary cold load exactly once.
        if let preparedRemux {
            let mountIsOnDevice: Bool
            if case .onDevice = VortXExternalEngine.shared.mountPlan {
                mountIsOnDevice = true
            } else {
                mountIsOnDevice = false
            }
            let admission = expectedPreparedRemuxOwner.map {
                VortXPreparedRemuxCallerPolicy.admission(
                    actualOwner: preparedRemux.ownerIdentity,
                    expectedOwner: $0,
                    avPlayerActive: player is AVPlayerEngineController,
                    mountIsOnDevice: mountIsOnDevice
                )
            } ?? .abandonAndColdLoad
            if admission == .configure,
               let avPlayer = player as? AVPlayerEngineController,
               let expectedPreparedRemuxOwner {
                _ = avPlayer.configurePreparedRemuxForNextLoad(
                    preparedRemux.handle,
                    ownerIdentity: expectedPreparedRemuxOwner
                )
            } else {
                preparedRemux.abandon(reason: "tvOS admission owner or engine mismatch")
            }
        }
        coordinator.prepareNativeLoad(url, lease: nativeSource.lease(mounted: activeNativeLease), on: player)
        #if VORTX_AETHER_ENGINE
        (player as? AetherEngineController)?.prepareAudioDelayRecovery(from: audioRecoveryOwner)
        #endif
        let capturedRecoveryPause = (player as? MPVMetalViewController)?.requestedPauseIntent
            ?? playbackDeadlineClock.isPaused
        let bufferedInput = nextVideo.openingInput(matching: finalTransport)
        (player as? AVPlayerEngineController)?.nextVideoRemuxInput = bufferedInput
        let candidateToken: PlayerLoadToken
        // AVFoundation and the remux server consume the raw URL + headers. Only libmpv needs the embedded
        // proxy's server-side header injection and playlist rewriting.
        let route: String
        if player is AVPlayerEngineController {
            route = "avplayer"
            candidateToken = player.loadFile(
                url, headers: headers, live: live, audioSidecar: sidecar,
                reusing: loadToken
            )
        } else if let local = bufferedInput?.takeForAether(active: isAetherEngineActive, source: url,
                                                          headers: headers, live: live, audioSidecar: sidecar) {
            route = "aether-buffered"
            candidateToken = player.loadFile(
                local, headers: nil, live: live, audioSidecar: sidecar,
                reusing: loadToken
            )
        } else if let finalTransport, headers?.isEmpty ?? true, let mpv = player as? MPVMetalViewController {
            // The prepared next episode's final media URL (PreparedTransportPolicy): libmpv opens it directly
            // instead of replaying the add-on resolve and redirect. curURL stays the add-on link.
            route = "libmpv-final"
            mpv.configureFinalTransport(addonURL: url)
            candidateToken = player.loadFile(
                finalTransport, headers: nil, live: live, audioSidecar: sidecar,
                reusing: loadToken
            )
        } else if let h = headers, !h.isEmpty, let proxied = StremioServer.proxiedURL(for: url, headers: h) {
            route = isAetherEngineActive ? "aether-proxy" : "libmpv-proxy"
            candidateToken = player.loadFile(
                proxied, headers: nil, live: live, audioSidecar: sidecar,
                reusing: loadToken
            )
        } else {
            route = isAetherEngineActive ? "aether" : "libmpv-direct"
            candidateToken = player.loadFile(
                url, headers: headers, live: live, audioSidecar: sidecar,
                reusing: loadToken
            )
        }
        let issuedToken = candidateToken == player.activeLoadToken ? candidateToken : nil
        if issuedToken != nil { RecentPlayback.shared.record(.load, screen: progressUploadHoldToken) }
        // A source can be accepted before curURL is published. Keep PiP on
        // a refused switch, and detach it immediately on an ineligible load.
        if issuedToken != nil, let direct = player as? AVPlayerEngineController,
           !allowsPictureInPictureInput(url, hint: contentHint ?? curHint ?? sourceHint) {
            direct.retireTVPictureInPicture()
        }
        DiagnosticsLog.log(
            "playback",
            "source attempt route=\(route) headers=\(safeHeaderReceipt(headers)) issued=\(issuedToken != nil) hop=\(sourceHops)"
        )
        if let issuedToken {
            let opensFinalTransport = route == "libmpv-final" || bufferedInput?.adopted == true
            nextVideo.didLoad(opensFinalTransport ? finalTransport : nil)
            // Only the load that opened a final URL may fall back to the add-on link, once.
            if opensFinalTransport {
                finalTransportFallback.arm(owner: issuedToken)
            } else {
                finalTransportFallback.clear()
            }
        }
        if issuedToken != nil {
            // A real new load took: no longer frozen on the previous session's final frame. Retire the bounded
            // terminal (EOF) fallback - the fresh load's own start watchdog / load timeout owns recovery now. A
            // REFUSED load (issuedToken == nil) leaves the old mount in place, so the freeze stays covered.
            eofFrozenAtTerminal = false
            terminalAdvanceDeadlineTask?.cancel()
            terminalAdvanceDeadlineTask = nil
        }
        if let issuedToken {
            cancelEmptySourceRecovery()
            let coverMetadata = pendingAdvance?.meta ?? curMeta ?? meta
            firstFrameCover.bind(owner: issuedToken,
                mountGeneration: (player as? AVPlayerEngineController)?.currentItemGeneration ?? 0,
                media: .init(libraryID: coverMetadata?.libraryId, videoID: coverMetadata?.videoId))
            // Same-source recovery retains the latest viewer pause across the new file's startup.
            recoveryPauseIntent = capturedRecoveryPause
            recoveryPauseTarget = requestedResumeOrigin
            recoveryPauseOwner = preservingAbandonedResume && recoveryPauseIntent ? issuedToken : nil
            if recoveryPauseOwner != nil { player.pause() }
            foregroundMountRevalidation.clear()
            clearPostFrameResumeSeekWatchdog()
            abandonedResumeRecovery = DeferredResumeSeekReconciliationPolicy.afterAdmission(
                current: abandonedResumeRecovery, retiringOwner: retiringOwner, acceptedOwner: issuedToken,
                preservingSourceChain: preservingAbandonedResume, recoveryOriginSeconds: requestedResumeOrigin
            )
            pendingResumeSurfaceTransfer = nil
            retiredResumePersistenceFloor = DeferredResumeSeekReconciliationPolicy.retirementAfterMediaAdmission(
                current: retiredResumePersistenceFloor, admittedMedia: resumeMediaIdentity(pendingAdvance?.meta ?? curMeta)
            )
            terminalRetiredAssetSanityOwner = nil
            resetRawPosition(owner: issuedToken)
            isSeekable = true
            beginAssetSanityAttemptIfNeeded(
                loadToken: issuedToken,
                requestedResumeOrigin: requestedResumeOrigin
            )
            bindIncomingTransportIntent(to: issuedToken)
        }
        if pendingAdvance != nil {
            pendingAdvance?.loadToken = issuedToken
            pendingAdvance?.issued = issuedToken != nil
            if issuedToken != nil {
                pendingAdvance?.terminal = false
                pendingAdvance?.deferredDuration = nil
                pendingAdvance?.deferredTrackList = false
                supersededAdvance = nil
                admitEpisodeResolutionIfCurrent()
            }
        } else if let issuedToken {
            committedLoadToken = issuedToken
        }
        return issuedToken
    }

    private func admitsSourcePanelRow(_ row: TVSourcePanelPolicy.Row, claimedGeneration: Int? = nil) -> Bool {
        !leftPlayback && row.admits(current: sourcePanelTarget, revision: DebridKeys.shared.revision,
            claimedGeneration: claimedGeneration, groups: sourcePanelGroups)
    }

    /// The same displayed row must authorise both the paid resolver request and the resulting mount.
    private func resolveAndSwitchStream(_ row: TVSourcePanelPolicy.Row) {
        guard admitsSourcePanelRow(row), let target = sourceTargetMeta else { return }
        let stream = row.stream
        if loadFailed {
            playbackDeadlineClock.setPaused(false, now: ProcessInfo.processInfo.systemUptime)
        }
        sourceResolutionTask?.cancel()
        sourceResolutionTask = nil
        sourceSwitchGeneration &+= 1
        let generation = sourceSwitchGeneration
        let replacementOwner: EpisodeResolutionOwner?
        if let pending = pendingAdvance, !pending.issued {
            let owner = EpisodeResolutionOwner(
                episodeGeneration: pending.generation,
                sourceGeneration: generation,
                videoID: pending.meta.videoId
            )
            armEpisodeResolutionDeadline(owner: owner)
            replacementOwner = owner
        } else {
            replacementOwner = nil
        }
        let resolutionTask = Task { @MainActor in
            guard !Task.isCancelled, admitsSourcePanelRow(row, claimedGeneration: generation) else { return }
            let ref = await resolvedEpisodeRef(for: stream, userInitiated: true, meta: target)
            guard !Task.isCancelled, admitsSourcePanelRow(row, claimedGeneration: generation) else {
                ref?.nativeUsenetLease?.close()
                return
            }
            guard let newURL = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
                isUsenet: stream.isUsenet, resolvedURL: ref?.url,
                fallbackURL: knownCachedHash(for: stream) == nil ? playableURL(for: stream) : nil
            ) else {
                if let replacementOwner {
                    failEpisodeResolutionIfCurrent(
                        owner: replacementOwner,
                        message: "That source did not resolve a playable episode file."
                    )
                }
                return
            }
            if !switchStream(
                to: stream, url: newURL, debridRef: ref,
                targetMeta: target, userInitiated: true,
                sourceGenerationAlreadyClaimed: true, addon: row.origin.addon, selectedBase: row.origin.id
            ) { ref?.nativeUsenetLease?.close() }
        }
        sourceResolutionTask = resolutionTask
        if replacementOwner != nil {
            episodeResolutionTask = resolutionTask
        }
    }

    private func resetRuntimeForIssuedSourceSwitch(
        userInitiated: Bool,
        preservingSubtitleChoice: SubtitleChoice? = nil,
        preservingAudioChoice: PlayerRecoveryAudioChoice? = nil
    ) {
        engineSurfaceTransfer = nil
        clearCachedAudioOutputTruth()
        avToMPVHandoffTask?.cancel()
        avToMPVHandoff = nil
        avToMPVHandoffBlocked = false
        currentPickWasExplicit = userInitiated
        seriesItemAnchored = false
        currentPlaybackIsResume = false
        directAVNoFrameRecovery = nil
        libmpvStartupNudgeIssued = false
        bufferGraceUsed = 0; lastBufferedAtWatchdog = -1
        resetRapidBufferingRecovery(reason: "issued source switch")
        localNNTPStallRecovery = .init()
        localNNTPShortResume = nil
        sourceHops = 0; exhaustedURLs = []
        nativeDebridFreshLinkRecovery.reset()
        if userInitiated {
            qualityFloorHopUsed = false
            failedEpisodeResolutionTarget = nil
            // The mounted controller already accepted this load. Keep its engine; only an
            // explicit engine switch may recreate the surface with a different controller.
            recoveryDeadline?.cancel(); recoveryDeadline = nil
            // The viewer picked this mount themselves: a fresh source gets a fresh mid-play budget. The
            // automatic lane deliberately does NOT reset here - `hopToNextSource` clears it only once its
            // switch is actually issued, so a hop that is refused keeps counting toward the overlay.
            midPlayRecoveryCount = 0
        }
        torrentWarmupsUsed = 0; torrentStatus = nil; stallRecoveries = 0
        appliedResume = false
        // The incoming load owns its own resume provenance; switchStream re-states it (carriedPlayHead) right
        // after this reset, so a stale marker can never survive into a load that resumes from a stored offset.
        resumeIsMidPlayRecovery = false
        bufferedTime = 0
        buffering = true; hasStartedPlaying = false; appliedAutoTracks = false
        isHDR = false
        autoAddonSubTried = false; userPickedSubtitle = preservingSubtitleChoice != nil
        addonSubsResolveTried = false; appliedVolume = false; appliedSize = false; loadErrorMsg = ""
        pendingSubtitleReapply = preservingSubtitleChoice
        pendingAudioReapply = preservingAudioChoice
        suppressedResumeFloor = nil
        inFlightSeekTarget = nil; pendingLibmpvResumeSeek = nil
        clearPostFrameResumeSeekWatchdog()
        watchedDwell.reset()
        autoRetryCount = 0; reconnecting = false; autoRetryTask?.cancel()
        subFingerprint = nil; subFingerprintKey = ""; pooledSubs = []
        invalidateSubtitlePresentationForReplacement()
        subtitlePoolRequests.invalidate(); subtitleLoadingURL = nil
        embeddedContributionTask?.cancel(); embeddedContributionTask = nil
        addedPooledIDs = []; embeddedUploadDone = false
        langContributeDone = false
    }

    @discardableResult
    private func switchStream(to stream: CoreStream, url newURL: URL,
                              debridRef: DebridPlaybackRef? = nil,
                              targetMeta: PlaybackMeta? = nil,
                              userInitiated: Bool = true,
                              resumeOverride: Double? = nil,
                              sourceGenerationAlreadyClaimed: Bool = false,
                              addon: String? = nil, selectedBase: String? = nil,
                              preservingSubtitleChoice: SubtitleChoice? = nil,
                              preservingAudioChoice: PlayerRecoveryAudioChoice? = nil) -> Bool {
        let edition = ServerEditionPlayback.shared.switching(from: curSourceStream, to: stream, route: newURL,
            target: playbackMutationTarget, explicit: userInitiated || pendingAdvance != nil)
        guard edition != .refuse else { return false }
        if userInitiated { WatchPartyLobby.shared.sources.manualPick(videoID: curMeta?.videoId) }
        guard newURL != curURL else {
            if let pending = pendingAdvance, !pending.issued,
               pending.meta.videoId != curMeta?.videoId {
                invalidateEpisodeResolution()
                pendingAdvance = nil
                if restoreSupersededAdvance() { return false }
                switchingEpisode = false; reconnecting = false
                loadErrorMsg = "That episode resolved to the current episode's file."
                presentTerminalLoadFailure()
                return false
            }
            if userInitiated { closePanel() }
            return false
        }
        // A source replacement keeps the same media identity but cannot inherit a partially observed
        // countdown from the old decoder/position stream. Preserve cancel/completion memory while fencing
        // the pending decision; the new source will re-enter through the normal position callback.
        AutoSkipCountdownPolicy.invalidatePending(state: &autoSkipCountdown, position: currentTime)
        currentSkip = nil
        // Continuity, binge-group and account ranking were snapshotted from the source being replaced.
        // Cancel that preparation so the next player tick ranks against the source that actually won.
        invalidateNextEpisodePreparation(reason: "source switch")
        if !sourceGenerationAlreadyClaimed {
            sourceResolutionTask?.cancel()
            sourceResolutionTask = nil
            sourceSwitchGeneration &+= 1
        }
        resumeRetryGeneration &+= 1
        // closePanel forces the control bar up and teleports the highlight; right for a manual
        // pick, hostile when an automatic hop fires while the viewer is browsing a panel.
        if userInitiated { closePanel() }
        // Cleanly destroy the torrent engine we're leaving BEFORE starting the next source, so
        // engines never pile up on the embedded server (the regression that bloated its RSS and
        // took it offline). A hop into another torrent is fine now that the old one is closed.
        let oldHash = currentTorrentHash
        // `currentTime` is deliberately optimistic while a Continue Watching seek is unresolved.  A fresh
        // source must start from decoder-confirmed media, not repeat a speculative 15-minute cold-range
        // request.  Preserve that requested offset only as the persistence floor until real playback catches up.
        let previousMedia = resumeMediaIdentity(curMeta)
        let nextMedia = resumeMediaIdentity(pendingAdvance?.meta ?? targetMeta ?? curMeta)
        let sameEpisode = previousMedia != nil && previousMedia == nextMedia
        let unresolvedResumeTarget = sameEpisode ? inFlightSeekTarget : nil
        let confirmed = confirmedRawPosition(owner: coordinator.player?.activeLoadToken)
        let confirmedCarry = confirmed.isFinite ? confirmed : nil
        let carryFloor = DeferredResumeSeekReconciliationPolicy.persistenceFloorForSourceReplacement(
            currentFloor: unresolvedResumeTarget.map { max(suppressedResumeFloor ?? 0, $0) } ?? suppressedResumeFloor,
            previousMedia: previousMedia, nextMedia: nextMedia
        )
        let resume = edition == .restart ? 0 : unresolvedResumeTarget != nil
            ? (confirmedCarry ?? 0)
            : (resumeOverride ?? (hasStartedPlaying ? currentTime : (resumeSeconds ?? 0)))
        // Is `resume` a LIVE PLAY HEAD rather than a stored library offset? Captured HERE, before the reset
        // below clears both inputs. True for a mid-title switch (currentTime) and for the hop a mid-play
        // failure spawns (which cleared `hasStartedPlaying` before calling, so only the marker still says so).
        // Carried into `resumeIsMidPlayRecovery` after the reset so maybeResume keeps a near-the-credits
        // position instead of restarting the title.
        let carriedPlayHead = edition != .restart && (hasStartedPlaying || resumeIsMidPlayRecovery)
        // A source switch DURING a pending advance (the auto-hop lane when the incoming episode's first
        // source is dead) swaps WHICH FILE will first-frame, not which episode: keep the pending record
        // pointed at the live URL (and issued - this loads synchronously below) so the first-frame commit
        // and a foreground reconcile both act on the file actually in the player.
        let priorPending = pendingAdvance
        if pendingAdvance != nil {
            pendingAdvance?.url = newURL
            pendingAdvance?.debridRef = debridRef
            pendingAdvance?.issued = false
            pendingAdvance?.loadToken = nil
        }
        let nextIsTorrent = debridRef == nil && stream.isTorrent
        let target = targetMeta ?? sourceTargetMeta
        let nextIsLive = isLiveMeta(target) && !nextIsTorrent
        // Keep curHint (the "what is playing now" signature) in step with the switched-to source, so BOTH source
        // continuity ranking (which already updates curBinge here) and the libmpv DV display-mode flag (set from
        // curHint in loadIntoPlayer) track the CURRENT source, not the launch source. A different rip can differ
        // in Dolby Vision and quality, so a manual switch to a non-DV source must clear DV mode and vice versa.
        let nextHint = StreamRanking.signature(stream)
        let nextHeaders = debridRef == nil ? stream.requestHeaders : nil
        // The explicit viewer clock is authoritative: an old failed engine's pause flag is not user intent.
        let viewerWasPaused = playbackDeadlineClock.isPaused
        let issuedToken = loadIntoPlayer(
            newURL, headers: nextHeaders, live: nextIsLive, contentHint: nextHint,
            resumeOrigin: resume,
            nativeSource: .incoming(debridRef?.nativeUsenetLease)
        )
        if pendingAdvance != nil {
            guard let issuedToken else {
                if let priorPending, priorPending.issued, !priorPending.terminal,
                   priorPending.loadToken == coordinator.player?.activeLoadToken {
                    pendingAdvance = priorPending
                    switchingEpisode = true; reconnecting = true
                    return false
                }
                invalidateEpisodeResolution()
                pendingAdvance = nil
                if restoreSupersededAdvance() { return false }
                switchingEpisode = false
                loadErrorMsg = "The player could not issue this episode."
                presentTerminalLoadFailure()
                return false
            }
            pendingAdvance?.loadToken = issuedToken
            pendingAdvance?.issued = true
        } else if issuedToken == nil {
            return false
        }
        if let issuedToken {
            queueIncomingTransportIntent(paused: viewerWasPaused)
            bindIncomingTransportIntent(to: issuedToken)
            // Suppress autoplay before first frame as well; the token-bound intent handles later ready echoes.
            if viewerWasPaused { coordinator.player?.pause() }
        }
        if debridRef == nil { prepareTorrent(stream) }
        resetRuntimeForIssuedSourceSwitch(
            userInitiated: userInitiated,
            preservingSubtitleChoice: preservingSubtitleChoice,
            preservingAudioChoice: preservingAudioChoice
        )
        if edition != .restart, let carryFloor {
            suppressedResumeFloor = carryFloor
            lastSaved = max(lastSaved, carryFloor)
        }
        curURL = newURL
        curDebridRef = debridRef
        curSourceStream = ServerEditionPlayback.shared.launch(stream, meta: pendingAdvance?.meta ?? target ?? curMeta)
        mountedInstallation = selectedBase.flatMap {
            PlaybackInstallation.token(for: $0, profile: ProfileStore.shared.activeID?.uuidString ?? "")
        }
        recoveringWatchedRelease = !userInitiated
        curIsTorrent = nextIsTorrent
        curIsLive = nextIsLive
        curBinge = stream.behaviorHints?.bingeGroup
        let acceptedSubtitleTimingScope = subtitleTimingScope(
            for: pendingAdvance?.meta ?? target ?? curMeta,
            stream: stream
        )
        if pendingAdvance != nil {
            pendingAdvance?.subtitleTimingScope = acceptedSubtitleTimingScope
            startPendingSubtitleTimingLoad()
        } else {
            acceptSubtitleTimingReplacement(scope: acceptedSubtitleTimingScope)
        }
        // REMEMBER A MANUAL PICK (diag-21). `curBinge` above is in-session only and, being add-on-authored text
        // worth +2500, loses to the cached (+8000) and source-type (15000) terms on the very next rank - so the
        // viewer re-picked the same provider every single episode. Record the choice durably here, the one place
        // a picked stream and its add-on are both in hand. Only MANUAL picks: on tvOS `userInitiated` is exactly
        // that (the two callers are the sources and quality panels; `hopToNextSource` passes false and auto-next
        // never reaches switchStream), and recording an auto-hop would teach the store the failure, not the taste.
        manualSourceToRemember = userInitiated ? (addon, curBinge) : nil
        if userInitiated {
            observedAudioLanguage = nil
            pendingAutomaticAudioLanguage = nil
            incomingEpisodeChoice = nil
        }
        curHint = nextHint
        curHeaders = nextHeaders
        if let oldHash, oldHash != stream.infoHash?.lowercased() { closeTorrent(hash: oldHash) }
        invalidateLocalTrickplayCapture()
        if pendingAdvance == nil {
            scrubThumbnails.configure(localCacheKey: trickplayLocalCacheKey)
            lastLocalTrickplayCapture = -1000
            configureCommunityTrickplayProvisional()
        }
        if edition == .restart { currentTime = 0; duration = 0; lastSaved = -1 }
        resumeSeconds = resume
        resumeIsMidPlayRecovery = carriedPlayHead
        if let target {
            enginePlayerVideoId = bindEngine(
                to: stream, meta: target, resolvedURL: debridRef?.url
            )
        }
        startLoadTimeout()
        // Re-arm the next-episode preload against the source that JUST won. The invalidation at the top of
        // switchStream cancelled the preparation snapshotted from the OUTGOING source; kicking preload here -
        // AFTER the sticky record + curHint/curBinge are updated above, so it warms the NEW preference, not
        // the old one - stops a late source re-pick (or an automatic failover hop) from leaving the seamless
        // lane cold until the next halfway tick. Fail-open: preloadNextIfNeeded no-ops unless we are already
        // past the preload commit gate, so an early re-pick simply warms on the normal halfway tick instead.
        preloadNextIfNeeded()
        return true
    }

    /// The best playable stream not yet tried (and failed) for this video. Goes through
    /// StreamRanking.best so the pick honours the user's source-type order, the add-on-order
    /// toggle, and the continuity / binge hints, exactly like the original auto-pick did.
    private func nextUntriedStream() -> CoreStream? {
        guard BadSourceAutoRetrySetting.isEnabled() else { return nil }
        // This synchronous recovery path never resolves a debrid hash. A cached hash's fallback
        // URL would open the local torrent engine, even if the same row just played over HTTPS.
        let mountedInstant = currentTorrentHash == nil && (currentStream?.isTorrent != true || curIsTorrent == false)
        guard let key = seriesStickyKey, let origin = mountedOrigin, seriesItemAnchored || decodedQualityGateApplies,
              playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return nil }
        let choice = SeriesSourceSticky.currentSnapshot(for: key)
        guard origin.installation == choice.installation, currentStream?.behaviorHints?.bingeGroup == choice.bingeGroup,
              let proof = EpisodeSourceOwner(core: core, account: account).watchedRelease(choice) else { return nil }
        let keepInstant = choice.keepsInstantSource || mountedInstant
        let target = pendingAdvance?.meta ?? curMeta
        let eligible = proof.groups(currentSourceGroups, directOnly: true, advancing: pendingAdvance != nil) { s in
            guard s != curSourceStream, !languageRejectedStreams.contains(s.id),
                  WatchedRelease.matchesEpisode(s, season: target?.season, episode: target?.episode),
                  !StreamRanking.continuityLanguageMismatch(s, desired: choice.audioLanguage),
                  let url = playableURL(for: s) else { return false }
            return url != curURL && !exhaustedURLs.contains(url)
        }
        let remaining = StreamRanking.automaticEpisodeGroups(
            eligible, qualityFloor: choice.resolution, keepInstantSource: keepInstant, allowDebridResolution: false
        )
        // QUALITY-DROP CAP (auto path): never plunge more than one resolution tier below the best CACHED
        // option that exists (the "picked/expected 4K, silently got 480p" report). Prefer candidates within
        // one tier of the best cached resolution; fall back to the unfiltered ranking only when the cap
        // leaves nothing untried, so a title whose only remaining sources are low-res still plays.
        let cachedRes = StreamRanking.bestCachedResolution(remaining, debridCachedHashes: debridCachedHashes)
        if cachedRes > 0 {
            let floorStep = StreamRanking.resolutionTierStep(cachedRes) - 1
            let capped = remaining.map { group in
                CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: group.streams.filter { s in
                    StreamRanking.resolutionTierStep(StreamRanking.resolutionRank(s)) >= floorStep
                })
            }
            if let hit = failoverPick(capped, choice: choice, keepInstant: keepInstant) { return hit }
        }
        return failoverPick(remaining, choice: choice, keepInstant: keepInstant)
    }

    /// Rank only the same-installation, same-release rows admitted by the current mount.
    private func failoverPick(_ groups: [CoreStreamSourceGroup], choice: SeriesSourceSticky.Snapshot,
                              keepInstant: Bool) -> CoreStream? {
        return StreamRanking.rankedCandidates(
            groups, continuity: curHint, binge: curBinge, pin: sourcePin,
            sticky: choice.source, stickyAuthoritative: false, preserveChosenRelease: true,
            desiredAudioLanguage: choice.audioLanguage, qualityFloor: choice.resolution,
            keepInstantSource: keepInstant, strictEpisode: true,
            providerPenalty: { ProviderHealth.penaltyActive(addonName: $0) },
            debridCachedHashes: debridCachedHashes
        ).first
    }

    private var currentEmptySourceRecoveryOwner: EmptySourceRecoveryOwner<PlayerLoadToken>? {
        guard !leftPlayback, !loadFailed, let target = sourceTargetMeta,
              let token = coordinator.player?.activeLoadToken else { return nil }
        return EmptySourceRecoveryOwner(
            episodeGeneration: episodeSwitchGeneration, sourceGeneration: sourceSwitchGeneration,
            videoID: target.videoId, failedURL: curURL ?? url, loadToken: token)
    }

    private func cancelEmptySourceRecovery() {
        emptySourceRecoveryTask?.cancel()
        emptySourceRecoveryTask = nil
        emptySourceRecoveryOwner = nil
    }

    /// The next episode's providers can still be responding when a prepared URL proves empty.
    /// Wait only for that failed load's source generation; never demote/retry the same empty bytes.
    private func recoverEmptySourceAfterSettlement() {
        guard BadSourceAutoRetrySetting.isEnabled(), let owner = currentEmptySourceRecoveryOwner else {
            loadErrorMsg = "This source did not produce playable media."
            presentTerminalLoadFailure()
            return
        }
        guard emptySourceRecoveryOwner != owner else { return }
        cancelEmptySourceRecovery()
        exhaustedURLs.insert(owner.failedURL)
        emptySourceRecoveryOwner = owner
        // This source has conclusively ended without media. Its no-frame/retry timers must not
        // demote or reload the same bytes while this bounded alternative-source owner is active.
        loadTimeout?.cancel(); loadTimeout = nil
        avStartWatchdog?.cancel(); avStartWatchdog = nil
        autoRetryTask?.cancel(); autoRetryTask = nil
        cancelAVPostReplacementFirstFrameDeadlineIfOwned(by: owner.loadToken)
        buffering = true
        reconnecting = true
        DiagnosticsLog.log("player", "empty-source recovery awaiting alternatives for exact load")
        emptySourceRecoveryTask = Task { @MainActor in
            defer {
                if emptySourceRecoveryOwner == owner {
                    emptySourceRecoveryOwner = nil
                    emptySourceRecoveryTask = nil
                }
            }
            let startedAt = playbackDeadlineNow
            while !Task.isCancelled {
                let elapsed = playbackDeadlineNow - startedAt
                let progress = core.streamLoadProgress(forStreamId: owner.videoID)
                let settled = StreamRanking.resolveSettled(
                    currentSourceGroups, loaded: progress.loaded, total: progress.total,
                    secondsSinceRequestStart: elapsed, rememberedQuality: curHint)
                let decision = EmptySourceRecoveryPolicy.decision(
                    owner: owner, current: currentEmptySourceRecoveryOwner,
                    cancelled: Task.isCancelled, viewerPaused: playbackDeadlineClock.isPaused,
                    hasHopBudget: BadSourceAutoRetrySetting.isEnabled() && sourceHops < maxSourceHops,
                    candidateAvailable: nextUntriedStream() != nil, sourcesSettled: settled,
                    deadlineExpired: elapsed >= StreamRanking.completeSetDeadline)
                switch decision {
                case .stale:
                    return
                case .hop:
                    if hopToNextSource(reason: "remux terminal zero-packet source") { return }
                    fallthrough
                case .terminal:
                    DiagnosticsLog.log("player", "empty-source recovery exhausted alternatives or admission refused")
                    loadErrorMsg = "This source did not produce playable media. Choose another source or re-find sources."
                    presentTerminalLoadFailure()
                    return
                case .wait:
                    do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                }
            }
        }
    }

    /// The playing source is dead (its retry, stall, or warm-up budget ran out): mark it
    /// exhausted and hop to the next-best untried source automatically. Returns false when the
    /// hop budget is spent or nothing untried remains; the caller then shows the error overlay.
    @discardableResult
    private func hopToNextSource(
        reason: String,
        resumeOverride: Double? = nil,
        allowBeyondFailureBudget: Bool = false
    ) -> Bool {
        guard downloadedPlayback == nil else { return false }
        // FIX I: a TRAILER never fails over to the engine's content streams. The trailer request carries no
        // content stream of its own; nextUntriedStream() would return whatever the engine last loaded for
        // this (or a still-resident) title, so a dead /yt route would silently play the actual/random movie.
        // Instead show the load-error overlay ("Trailer unavailable") and stop. Return true so the caller
        // treats the failure as handled and does not also paint its own (content-stream) error message.
        if isTrailer {
            // #95: before dead-ending, hand the trailer to the YouTube app (the SAME id the in-app path
            // played, so the user's trailer-language preference carries over). Attempted at most once per
            // playback (a stall watchdog can re-fire this guard); only when the open fails (no YouTube app
            // installed) or no YouTube id exists does the "Trailer unavailable" note show. On a successful
            // hand-off the dead player is torn down through leavePlayback() (stop() before dismiss, the
            // straddle rule), so returning from the YouTube app lands on the detail page, not a dead player.
            if let yt = trailerYouTubeID, !triedYouTubeAppRescue {
                triedYouTubeAppRescue = true
                YouTubeAppOpener.openTrailer(youTubeID: yt) { opened in
                    if opened {
                        DiagnosticsLog.log("player", "trailer served by the YouTube app (in-app load failed: \(reason)) id=\(yt)")
                        leavePlayback()
                    } else {
                        DiagnosticsLog.log("player", "trailer load failed (\(reason)); YouTube app unavailable, showing the note")
                        loadErrorMsg = "Trailer unavailable."
                        presentTerminalLoadFailure()
                    }
                }
                return true
            }
            DiagnosticsLog.log("player", "trailer load failed (\(reason)); not hopping to content streams")
            loadErrorMsg = "Trailer unavailable."
            presentTerminalLoadFailure()
            return true
        }
        // The playing source is being abandoned for FAILURE, whatever the caller's reason: this is the one
        // choke point every failure lane funnels through (start timeout, load failure, stall exhaustion,
        // torrent warm-up exhaustion, a gone resume source). Remember the PROVIDER, not just the URL:
        // `exhaustedURLs` is keyed by exact URL and is wiped on every source switch and every episode advance,
        // so a provider that true-stalled on episode N was fully re-eligible on N+1 - and, answering fastest,
        // was re-picked (diag-21). Recorded HERE rather than at the failure sites so a source that recovers in
        // place is never demoted; the penalty decays on its own and is a demotion, never an exclusion.
        // DELIBERATELY BEFORE the hop-budget guard below: the penalty is a verdict on the SOURCE, not on
        // whether we still have a hop left to spend. A source that just died with the budget exhausted is
        // exactly as guilty as one that died with hops to spare, and the penalty is a decaying demotion (never
        // an exclusion), so booking it on the way to the error overlay is the point, not a leak.
        if let dying = currentStream, let dyingAddon = addonName(for: dying) {
            ProviderHealth.noteFailure(addonName: dyingAddon)
        }
        guard allowBeyondFailureBudget || sourceHops < maxSourceHops else {
            DiagnosticsLog.log("player", "source hop unavailable: budget exhausted")
            return false
        }
        guard let stream = nextUntriedStream() else {
            DiagnosticsLog.log("player", "source hop unavailable: no untried playable candidate")
            return false
        }
        guard let newURL = playableURL(for: stream) else {
            DiagnosticsLog.log("player", "source hop unavailable: candidate URL unresolved")
            return false
        }
        // switchStream clears the budget (it doubles as the manual-pick path) and resumes at
        // currentTime; snapshot both around the call so the hop keeps its own bookkeeping and a
        // pre-start failure keeps the original resume offset.
        var tried = exhaustedURLs
        if let dead = curURL { tried.insert(dead) }
        let hops = sourceHops + 1
        let resume = recoveryResumeTarget(confirmedPositionOverride: resumeOverride)
        // A hop is an automatic replacement of the same title, not a new viewer choice. Preserve the explicit
        // subtitle intent before switchStream resets per-load state; autoSelectTracks re-applies it on the new
        // mount instead of silently returning to language preferences.
        let subtitleChoice = userPickedSubtitle ? captureSubtitleChoice() : nil
        let audioChoice = captureSelectedAudioChoice()
        DiagnosticsLog.log(
            "player",
            "source hop \(hops)/\(maxSourceHops) reason=\(safeFailureClass(reason)) next=candidate"
        )
        guard let key = seriesStickyKey else { return false }
        let recoveryChoice = SeriesSourceSticky.currentSnapshot(for: key)
        guard let selectedBase = WatchedRelease.engineBase(
            for: stream, groups: currentSourceGroups, profile: recoveryChoice.profile,
            selectedInstallation: recoveryChoice.installation
        ) else { return false }
        guard switchStream(
            to: stream, url: newURL, targetMeta: sourceTargetMeta,
            userInitiated: false, resumeOverride: resume, selectedBase: selectedBase,
            preservingSubtitleChoice: subtitleChoice,
            preservingAudioChoice: audioChoice
        ) else {
            DiagnosticsLog.log(
                "player",
                "source hop not issued reason=\(safeFailureClass(reason)); keeping failure bookkeeping unchanged"
            )
            return false
        }
        incomingEpisodeChoice = recoveryChoice
        exhaustedURLs = tried
        sourceHops = hops
        resumeSeconds = resume
        midPlayRecoveryCount = 0   // a DIFFERENT source is a different mount: it earns its own mid-play budget
        return true
    }

    /// The RemoteConfig kill switch for the terminal-failure "Re-find sources" action (backend-first mandate).
    /// Baked ON, so a device that cannot reach RemoteConfig behaves exactly as today.
    private var refindEnabled: Bool {
        RemoteConfig.snapshot.isFeatureOn("refindSources", default: RemoteConfigDefaults.featureRefindSources)
    }

    /// Terminal-failure "Re-find sources": every known source has been tried and none worked, so re-query the
    /// add-ons FRESH for this exact title/episode (engine Unload -> Load, not an eq_update no-op) and, once
    /// fresh sources settle, retry playback on the best untried one. This is offered ONLY from the terminal
    /// load-error overlay (playback already stopped), never mid-play, so the warmed next-episode lane is never
    /// disturbed. Resets the tried-source budget so the re-queried set gets a clean set of attempts.
    private func refindSourcesAndRetry() {
        guard downloadedPlayback == nil else { retryPlaybackByUser(); return }
        playbackDeadlineClock.setPaused(false, now: ProcessInfo.processInfo.systemUptime)
        guard refindEnabled, !isTrailer, let m = curMeta else { retryPlaybackByUser(); return }
        refindTask?.cancel()
        episodeRefindAttempt = nil
        sourceHops = 0
        exhaustedURLs = []
        loadErrorMsg = ""
        refinding = true
        withAnimation { loadFailed = false }
        DiagnosticsLog.log("player", "re-find sources requested (\(m.type):\(VXProbeRedaction.identityToken(m.videoId)))")
        if isEpisodePlaybackContext {
            let owner = EpisodeSourceOwner(core: core, account: account)
            let attempt = UUID()
            episodeRefindAttempt = attempt
            let generation = sourceSwitchGeneration
            let episodeGeneration = episodeSwitchGeneration
            let choice = SeriesSourceSticky.snapshot(for: m.libraryId)
            let deadline = ProcessInfo.processInfo.systemUptime + SourceSettlementPolicy.maximumWait
            refindTask = Task { @MainActor in
                defer {
                    let action = EpisodeRefindCompletionPolicy.action(attempt: attempt, active: episodeRefindAttempt,
                        sameMediaGeneration: sourceSwitchGeneration == generation && episodeSwitchGeneration == episodeGeneration,
                        sameTarget: curMeta?.videoId == m.videoId, exited: leftPlayback, cancelled: Task.isCancelled)
                    if action != .ignore {
                        episodeRefindAttempt = nil
                        let abandoned = refinding
                        refinding = false
                        if abandoned && action == .restoreFailure { presentTerminalLoadFailure() }
                    }
                }
                @MainActor func admitted() -> Bool {
                    owner.isCurrent && !leftPlayback && refinding && curMeta?.videoId == m.videoId
                        && episodeRefindAttempt == attempt
                        && sourceSwitchGeneration == generation && episodeSwitchGeneration == episodeGeneration
                        && SeriesSourceSticky.admits(choice)
                }
                guard let groups = await EpisodeSourceCollection.collect(seriesID: m.libraryId, videoID: m.videoId,
                    season: m.season, episode: m.episode, title: m.name,
                    providers: owner.providers(seriesID: m.libraryId, videoID: m.videoId), wantedAddon: choice.addon, deadline: deadline,
                    isSignedIn: VortXSyncManager.shared.isSignedIn, isCurrent: admitted), admitted() else { return }
                retainEpisodeSources(groups, titleID: m.libraryId, videoID: m.videoId, owner: owner)
                refinding = false
                if !hopToNextSource(reason: "re-find fresh episode sources", allowBeyondFailureBudget: true) {
                    if hasManualAlternative(in: groups) { openPanel(.sources) }
                    else { presentTerminalLoadFailure() }
                }
            }
            return
        }
        core.refindSources(type: m.type, id: m.libraryId, streamType: m.type, streamId: m.videoId)
        let videoId = m.videoId
        let generation = sourceSwitchGeneration
        let episodeGeneration = episodeSwitchGeneration
        refindTask = Task { @MainActor in
            let startedAt = Date()
            while !Task.isCancelled {
                // Bail if a navigation/teardown changed the target or the re-find was cancelled out from under us.
                guard !leftPlayback, refinding, curMeta?.videoId == videoId,
                      generation == sourceSwitchGeneration, episodeGeneration == episodeSwitchGeneration,
                      playbackMutationTarget.stillOwnsCurrentContext(core: core) else { refinding = false; return }
                let elapsed = Date().timeIntervalSince(startedAt)
                let groups = core.streamGroups(forStreamId: videoId)
                let progress = core.streamLoadProgress(forStreamId: videoId)
                let settled = StreamRanking.resolveSettled(
                    groups, loaded: progress.loaded, total: progress.total,
                    secondsSinceRequestStart: elapsed, rememberedQuality: curHint
                )
                if settled, hasManualAlternative(in: groups) {
                    refinding = false
                    openPanel(.sources)
                    return
                }
                if elapsed >= StreamRanking.completeSetDeadline {
                    refinding = false
                    // Nothing fresh turned up within the settle deadline: fall back to the terminal overlay.
                    presentTerminalLoadFailure()
                    return
                }
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
        }
    }

    /// Nudge subtitle sync by `delta` seconds (rounded to 0.1); keeps the panel open to repeat.
    private func adjustSubDelay(_ delta: Double) {
        bindSubtitleTiming()
        subtitleTiming.nudge(delta)
        VXProbe.log("subs", "subtitle timing step=\(String(format: "%+.1f", delta))s")
    }

    private func adjustAudioDelay(_ edit: PlayerAudioDelayControl, _ step: PlayerAudioDelayControl.Step) {
        guard !leftPlayback, acceptsPlayerCommand(withPanel: true),
              edit.issue(step, player: coordinator.player, viewer: playbackMutationTarget,
                         core: core, revision: audioDelayRevision) else { return }
        audioDelayRevision &+= 1
    }
    /// Apply the persisted "Default volume" (D5) to the live engine at playback start. The launch mount begins
    /// at the engine's default (100%), so this restores the user's chosen level; re-armed on source switch /
    /// reload (which re-mount the engine). Idempotent per load. tvOS has no in-player volume/mute control, so
    /// this only sets the starting level and never touches mute. SAME `stremiox.playerVolume` key as iOS/Mac.
    private func applyDefaultVolume() {
        guard !appliedVolume else { return }
        appliedVolume = true
        coordinator.player?.setVolume(playerVolume)
    }
    // In-player style tweaks also stick to the active profile (Settings does the same). The profile
    // capture is DEBOUNCED: pressing Bigger five times fast must not encode + persist the whole roster
    // five times on the main thread (the subtitle-settings lag), only once, 0.7s after the last press.
    @State private var stylePrefsSaveTask: Task<Void, Never>?
    private func schedulePlaybackPrefsSave() {
        stylePrefsSaveTask?.cancel()
        stylePrefsSaveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            ProfileStore.shared.capturePlayback()
        }
    }
    private func applySubtitleAppearance(_ menu: SubtitleAppearanceActions, _ action: SubtitleAppearanceActions.Action) {
        guard menu.perform(action) else { return }
        subtitleLookRevision &+= 1
        coordinator.player?.applySubtitleStyle()
    }
    private func setSubtitleFont(_ id: String) {
        subFont = id; coordinator.player?.applySubtitleStyle(); schedulePlaybackPrefsSave()
    }
    private func setSubtitleSize(_ id: String) {
        subSize = id; coordinator.player?.applySubtitleStyle(); schedulePlaybackPrefsSave()
    }
    private func adjustSubScale(_ direction: Int) {
        let next = SubtitleStyle.safeScale(subSizeScale) + Double(direction) * SubtitleStyle.sizeScaleStep
        let clamped = min(max(next, SubtitleStyle.sizeScaleRange.lowerBound), SubtitleStyle.sizeScaleRange.upperBound)
        subSizeScale = (clamped * 100).rounded() / 100
        coordinator.player?.applySubtitleStyle()
        schedulePlaybackPrefsSave()
        if showOptions { refreshPanelRowsPreservingAccessibilityFocus() }   // refresh the % readout in place
    }
    private func setSubtitleColor(_ id: String) {
        subColor = id; coordinator.player?.applySubtitleStyle(); schedulePlaybackPrefsSave()
    }
    private func setSubtitleBrightness(_ id: String) {
        subBrightness = id; coordinator.player?.applySubtitleStyle(); schedulePlaybackPrefsSave()
    }
    private func setSubtitleBackground(_ id: String) {
        subBackground = id; coordinator.player?.applySubtitleStyle(); schedulePlaybackPrefsSave()
    }

    /// True while a subtitle panel is open (the language menu or one language's sub list), so async
    /// subtitle arrivals (add-on fetch, pooled downloads) refresh the open panel instead of only the
    /// flat list that used to be the single subtitles surface.
    private var panelShowsSubtitleList: Bool { panelKind == .subtitles || panelKind == .subtitleLanguage || panelKind == .secondarySubtitles }

    private var panelTitle: String {
        switch panelKind {
        case .audio:            return "Audio"
        case .audioSettings:    return "Audio Settings"
        case .subtitles:        return "Subtitles"
        case .subtitleSettings: return "Subtitle Settings"
        case .secondarySubtitles: return "Second Subtitle"
        case .subtitleLanguage: return langName(subtitleLanguageCode ?? "und")
        case .aspect:           return "Aspect Ratio"
        case .playback:         return "Playback"
        case .episodes:         return "Episodes"
        case .chapters:         return "Chapters"
        case .sources:          return "Sources"
        case .sourceAudio:      return "Audio"
        case .quality:          return "Quality"
        case .playerSettings:   return "Player Settings"
        case .engine:           return "Player Engine"
        case .sleep:            return "Sleep Timer"
        case .skipEditor:       return "Edit Skip Segment"
        case .queue, .queueItem: return "Playback Queue"
        }
    }

    private var optionsPanel: some View {
        let rows = panelRows
        return HStack(spacing: 0) {
            Spacer()
            VStack(alignment: .leading, spacing: 0) {
                if let picker = timingLinePicker {
                    // "Match a line I heard" in place of the Timing page's rows (design S3).
                    let pause: @MainActor () -> Void = { toggleForLineTool() }
                    let pick: @MainActor (Int) -> Void = { subtitleTiming.compareLine($0, from: picker.presentation) }
                    let reveal: @MainActor (Bool) -> Void = { subtitleTiming.revealLines(earlier: $0) }
                    let hint = SubtitleLinePickerRemote.searchHint(picker)
                    SubtitleLinePickerView(picker: picker, onPause: pause, onPick: pick, onReveal: reveal,
                                           onResolve: finishTimingComparison)
                        .padding(.horizontal, Theme.Space.xl).padding(.top, Theme.Space.xl)
                        .padding(.bottom, hint == nil ? Theme.Space.xl : Theme.Space.sm)
                    if let hint {
                        lineSearchHint(hint)
                            .padding(.horizontal, Theme.Space.xl).padding(.bottom, Theme.Space.xl)
                    }
                } else {
                    Text(panelTitle)
                        .font(Theme.Typography.sectionTitle).foregroundStyle(Theme.Palette.textPrimary)
                        .padding(.horizontal, Theme.Space.xl).padding(.top, Theme.Space.xl).padding(.bottom, Theme.Space.sm)
                    ScrollViewReader { proxy in
                        ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                                if row.isStatus {
                                    Text(row.label)
                                        .font(Theme.Typography.body)
                                        .foregroundStyle(Theme.Palette.textSecondary)
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .padding(.horizontal, Theme.Space.lg).padding(.vertical, Theme.Space.xs)
                                        .id(i)
                                } else if row.isHeader {
                                    Text(row.label.uppercased())
                                        .font(Theme.Typography.eyebrow).tracking(1)
                                        .foregroundStyle(Theme.Palette.textTertiary)
                                        .padding(.horizontal, Theme.Space.lg).padding(.top, Theme.Space.md).padding(.bottom, 2)
                                        .id(i)
                                } else {
                                    HStack {
                                        if let badges = row.sourceBadges, badges.palette != nil {
                                            badges.line
                                                .foregroundStyle(i == optionRow ? .white : Theme.Palette.textPrimary)
                                                .environment(\.sourceBadgeHighlighted, i == optionRow)
                                        } else {
                                            Text(row.label).lineLimit(1)
                                                .foregroundStyle(i == optionRow ? .white : Theme.Palette.textPrimary)
                                        }
                                        Spacer()
                                        if row.isSelected {
                                            Image(systemName: "checkmark")
                                                .foregroundStyle(i == optionRow ? .white : Theme.Palette.accent)
                                        } else if !row.detail.isEmpty, row.sourceBadges?.palette == nil {
                                            Text(row.detail)
                                                .foregroundStyle(i == optionRow ? .white : Theme.Palette.textSecondary)
                                        }
                                    }
                                    .padding(.horizontal, Theme.Space.lg).padding(.vertical, Theme.Space.sm)
                                    .vortxGlassActive(i == optionRow, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                                    .opacity(row.isEnabled ? 1 : 0.55)
                                    .id(i)
                                }
                            }
                        }
                        .padding(Theme.Space.lg)
                    }
                    .onChange(of: optionRow) {
                        if accessibilityReduceMotion {
                            proxy.scrollTo(optionRow, anchor: .center)
                        } else {
                            withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(optionRow, anchor: .center) }
                        }
                    }
                    }
                }
            }
            .frame(width: 760)
            .frame(maxHeight: .infinity)
            // High-alpha side panel glass that stays legible over bright moving video. Docked to the
            // trailing edge so its shadow is thrown inward, grounding the right-edge slide-in.
            .vortxGlassPanel(in: Rectangle(), dockedTo: .trailing)
        }
        .ignoresSafeArea()
        .transition(accessibilityReduceMotion ? .identity : .move(edge: .trailing))
        .task(id: showOptions) {
            // Backstop: rebuild the cached rows of WHATEVER panel is open, ~1 Hz, so no async
            // completion can leave a stale row. Sources/episodes keep arriving after the panel opens
            // (add-ons answer at their own pace; direct-resume loads meta in the background), and the
            // other panels read state that lands asynchronously too (a subtitle download callback
            // clearing "Loading…", late add-on subtitles, a track list the engine fills in). Call
            // sites still refresh instantly where they can; this loop is the catch-all for the ones
            // that cannot, so a missed or wrongly-guarded refresh can never strand a row (the tvOS twin
            // of iOS PlayerScreen's refreshSoon, which already rebuilds the open panel on its tick).
            //
            // Sources and Episodes still wait for an engine revision. Quality follows its existing
            // refresh cadence, but identical inputs reuse the same prepared winners.
            var seenRevision = -1
            while showOptions, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard showOptions, !Task.isCancelled else { return }
                if (panelKind == .sources || panelKind == .quality) && sourceRanking.ownerExpired {
                    clearSourceOptionCounts()
                } else if panelKind == .sources || panelKind == .episodes {
                    guard core.revision != seenRevision else { continue }
                    seenRevision = core.revision
                    refreshSourceOptionCounts()   // same gate, same tick: late sources move the button gates too
                } else if panelKind == .quality {
                    refreshSourceOptionCounts()
                }
                refreshPanelRowsPreservingAccessibilityFocus()
            }
        }
    }

    private func stabilizedOptionRows(_ rows: [OptionRow], for kind: PanelKind) -> [OptionRow] {
        let candidates = rows.map {
            TVPlayerAccessibilityRowIdentityPolicy.Candidate(
                explicitID: $0.explicitAccessibilityID,
                label: $0.label,
                isHeader: $0.isHeader
            )
        }
        let identities = TVPlayerAccessibilityRowIdentityPolicy.identities(
            panelKey: kind.rawValue,
            rows: candidates
        )
        return zip(rows, identities).map { row, identity in
            row.replacingAccessibilityID(identity)
        }
    }

    /// Rebuild an asynchronously changing panel without moving assistive focus. The old implementation kept
    /// only `optionRow`, so inserting a subtitle or source above it silently focused a different action. Stable
    /// semantic identity lets the row move while VoiceOver and the custom visual cursor stay on the same action.
    private func refreshPanelRowsPreservingAccessibilityFocus() {
        let previousID = panelRows.indices.contains(optionRow)
            ? panelRows[optionRow].accessibilityID
            : nil
        let refreshed = stabilizedOptionRows(optionRows, for: panelKind)
        let fallback = refreshed.indices.first(where: {
            !refreshed[$0].isHeader && refreshed[$0].isEnabled
        }) ?? 0
        let focus = rankingFocus.refresh(previousID: previousID,
            preparing: refreshed.contains { $0.accessibilityID == "sources.preparing" },
            wasPreparing: panelRows.contains { $0.accessibilityID == "sources.preparing" },
            selectedID: refreshed.first { $0.isSelected && $0.isEnabled }?.accessibilityID)
        let restored = TVPlayerAccessibilityRowIdentityPolicy.restoredFocusIndex(
            previousID: focus,
            identities: refreshed.map(\.accessibilityID),
            fallback: fallback
        )
        panelRows = refreshed
        optionRow = restored
    }

    private func moveOption(_ d: Int) {
        let rows = panelRows
        let selectable = rows.indices.filter {
            !rows[$0].isHeader && rows[$0].isEnabled
        }
        guard !selectable.isEmpty else { return }
        let cur = selectable.firstIndex(of: optionRow) ?? 0
        rankingFocus.clear()
        optionRow = selectable[max(0, min(selectable.count - 1, cur + d))]
    }
    private func activateOption() {
        let rows = panelRows
        guard optionRow >= 0,
              optionRow < rows.count,
              !rows[optionRow].isHeader,
              rows[optionRow].isEnabled else { return }
        let activatedPanel = panelKind
        rows[optionRow].action()
        // Selection state may have changed (speed, tracks, aspect, stats); one
        // recompute per press keeps the checkmarks honest.
        if activatedPanel == panelKind, panelKind == .sources || panelKind == .quality { refreshSourceOptionCounts() }
        if showOptions { refreshPanelRowsPreservingAccessibilityFocus() }
    }

    /// The skip-editor Start/End field under the cursor, or nil when the highlighted row is not a time
    /// row (or the panel is not the editor). Drives whether Left/Right adjusts a time vs. does nothing.
    private var focusedSkipField: SkipField? {
        guard panelKind == .skipEditor else { return nil }
        let rows = panelRows
        guard optionRow >= 0, optionRow < rows.count else { return nil }
        return rows[optionRow].skipField
    }

    private func openPanel(_ kind: PanelKind, preferredAccessibilityID: String? = nil) {
        panelKind = kind
        refreshTracks()
        if kind == .sources || kind == .quality { refreshSourceOptionCounts() }
        scheduleHide()   // loop won't hide while showOptions; this just keeps the deadline fresh
        // Explicit opening retries only failed installed sources; successful (including empty) and
        // in-flight source/key receipts remain latched. Newly installed sources join independently.
        if kind == .subtitles, preferredAccessibilityID != "subtitles.secondary" {
            fetchAddonSubtitles(retryFailures: true)
        }
        if kind == .sources { requestMissingEpisodeSources() }
        panelRows = stabilizedOptionRows(optionRows, for: kind)
        rankingFocus.open(preparing: panelRows.contains { $0.accessibilityID == "sources.preparing" },
                          preferredID: preferredAccessibilityID)
        // Single-choice panels open on the current selection; the mixed settings panel opens
        // at the top (its decoder radio would otherwise swallow the seed and skip "Play in").
        let seedOnSelection = kind != .playerSettings
        optionRow = preferredAccessibilityID.flatMap { identity in
            panelRows.firstIndex { $0.accessibilityID == identity && !$0.isHeader && $0.isEnabled }
        } ?? (seedOnSelection
            ? panelRows.firstIndex { $0.isSelected && $0.isEnabled }
            : nil)
            ?? panelRows.firstIndex { !$0.isHeader && $0.isEnabled } ?? 0
        withAnimation(accessibilityReduceMotion ? nil : .easeOut(duration: 0.2)) { showOptions = true }
    }
    private func closePanel() {
        withAnimation(accessibilityReduceMotion ? nil : .easeOut(duration: 0.2)) { showOptions = false }
        showInfo = true; selected = .play; scheduleHide()
    }

    private func refreshTracks() {
        let tracks = coordinator.player?.audioAndSubtitleTracks()
        let audio = tracks?.audio ?? []
        let subtitles = tracks?.subtitles ?? []
        if audioTracks != audio {
            audioTracks = audio
            metadataRetry.audioTracksChanged()
        }
        if subtitleTracks != subtitles { subtitleTracks = subtitles }
    }
    private func refreshTracksSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            refreshTracks()
            // panelRows is a SNAPSHOT (the f874120 sources-panel perf fix), so an async completion that
            // changes track state (an add-on subtitle finishing its download, an engine re-read) must
            // rebuild an OPEN panel or its rows go stale: the clicked add-on row otherwise says
            // "Loading…" forever, success or failure (the stuck-on-loading report). Mirrors iOS
            // PlayerScreen.refreshSoon, which has always rebuilt the open panel here. The sources /
            // episodes panels additionally keep their own 1 Hz refresher.
            if showOptions { refreshPanelRowsPreservingAccessibilityFocus() }
        }
    }

    /// Reflect a track choice in the panel IMMEDIATELY, before mpv confirms on the next refreshTracksSoon re-read
    /// (a ~0.25s round trip), so the checkmark moves on tap instead of a beat later. id = the chosen track
    /// (-1 = subtitles off). refreshTracksSoon reconciles from mpv's real track-list right after.
    private func optimisticSelect(type: String, id: Int) {
        func remap(_ tracks: [MPVTrack]) -> [MPVTrack] {
            tracks.map {
                MPVTrack(
                    id: $0.id,
                    type: $0.type,
                    title: $0.title,
                    lang: $0.lang,
                    selected: $0.isSelectable && $0.id == id,
                    forced: $0.forced,
                    unavailableReason: $0.unavailableReason)
            }
        }
        if type == "audio" { audioTracks = remap(audioTracks) } else { subtitleTracks = remap(subtitleTracks) }
        if showOptions { refreshPanelRowsPreservingAccessibilityFocus() }
    }

    /// Auto-pick defaults once per load, while retaining explicit recovery intent across staged track-list events.
    private func autoSelectTracks(applyAutomaticSelections: Bool = true) {
        let preferences = TrackPreferences.$audioLanguagesOverride.withValue(
            incomingEpisodeChoice?.audioLanguage.map { [$0] } ?? TrackPreferences.audioLanguagesOverride
        ) {
            TrackPreferences.current
        }
        let pick = TrackSelector.select(audio: audioTracks, subtitles: subtitleTracks, preferences: preferences)
        let remuxOwnsInitialAudio =
            (coordinator.player as? AVPlayerEngineController)?.isRemuxMounted == true
        let automaticAudio = TrackSelector.automaticAudioSelection(
            pick.audio,
            remuxOwnsInitialSelection: remuxOwnsInitialAudio)
        if let pendingAudioReapply {
            switch AppleTrackRecoveryPolicy.audioAction(
                choice: pendingAudioReapply,
                tracks: audioTracks,
                automaticID: automaticAudio
            ) {
            case .retain:
                break
            case let .reapply(id):
                issuedAudio = .init(owner: coordinator.player?.activeLoadToken,
                                    track: audioTracks.first { $0.id == id })
                self.pendingAudioReapply = nil
                coordinator.player?.setAudioTrack(id)
                DiagnosticsLog.log("audio", "re-applied recovery audio choice")
            case let .automatic(id):
                self.pendingAudioReapply = nil
                coordinator.player?.setAudioTrack(id)
                DiagnosticsLog.log("audio", "recovery audio unavailable; applied automatic fallback")
            }
        } else if applyAutomaticSelections, let automaticAudio,
                  issuedAudio?.currentID(owner: coordinator.player?.activeLoadToken, tracks: audioTracks) == nil {
            pendingAutomaticAudioLanguage = audioTracks.first(where: { $0.id == automaticAudio })?.lang
            coordinator.player?.setAudioTrack(automaticAudio)
        }
        // Mandated check 8: an explicit in-session subtitle pick captured before an engine switch must SURVIVE
        // the switch. Re-apply it instead of the preference-derived auto pick, which would otherwise override
        // an explicit Off / language choice on the fresh mount. Only fall back to TrackSelector when there was
        // no explicit pick.
        if userPickedSubtitle {
            if let choice = pendingSubtitleReapply {
                let pooledChoiceAvailable: Bool
                if case let .pooled(id) = choice,
                   let pooled = pooledSubs.first(where: { $0.id == id }) {
                    pooledChoiceAvailable = subtitleLoadingURL == nil
                        && communityContentKey == pooled.contentKey
                        && MoatConsent.contributeAndConsume
                        && VortXSyncManager.shared.isSignedIn
                } else {
                    pooledChoiceAvailable = false
                }
                switch AppleTrackRecoveryPolicy.subtitleAction(
                    choice: choice,
                    tracks: subtitleTracks,
                    pooledChoiceAvailable: pooledChoiceAvailable
                ) {
                case .retain:
                    break
                case let .selectEmbedded(id):
                    // The timing is reset to the track's own before it is selected, as for a viewer's pick.
                    noteEmbeddedSubtitleTiming(id)
                    coordinator.player?.setSubtitleTrack(id)
                    DiagnosticsLog.log("subs", "re-applied explicit embedded pick across engine switch")
                    pendingSubtitleReapply = nil
                case .applyImmediately:
                    reapplySubtitleChoice(choice)
                    pendingSubtitleReapply = nil
                }
            }
            // else: an explicit pick with no snapshot to restore; leave the engine's current selection.
        } else if applyAutomaticSelections {
            // Decided once, as the track list arrives and before the forward cache fills. The series memory (the
            // viewer's last explicit On/Off for this show) wins over the global policy; libmpv holds the chosen
            // track selected and only switches visibility, so a later On never reselects a demuxer stream.
            // A shown track's timing is reset before it is selected, so its first cue never carries an older delay.
            let decision = subtitleLoadDecision(preferences)
            if decision.visible { noteEmbeddedSubtitleTiming(decision.track) }
            coordinator.player?.applySubtitleDecision(track: decision.track, visible: decision.visible)
            let s = decision.visible ? decision.track : -1
            let lang = s < 0 ? "off" : (subtitleTracks.first { $0.id == s }.map { langName($0.lang) } ?? "\(s)")
            VXProbe.event("subs", "subs selected \(lang) (auto)")
            DiagnosticsLog.log("subs", "load decision source=\(decision.source.rawValue) track=\(decision.track) visible=\(decision.visible) external=\(decision.external)")
        }
        contributeContainerLanguagesIfNeeded()   // pool the file's REAL track langs (provenance "container")
        refreshTracksSoon()
        // The container had no track in the preferred language chain (subs stayed off): try the add-on list.
        // Either completion point can land first (tracks vs the add-on fetch), so both call this; the guards
        // + the one-shot latch inside make the double call safe. No-op when userPickedSubtitle is set.
        autoSelectAddonSubtitleIfNeeded()
    }

    /// Snapshot the viewer's CURRENT explicit subtitle selection so a following engine switch can re-apply it
    /// (mandated check 8). Off when no track is selected; otherwise an add-on / pooled external sub (matched
    /// back by language against the added set) or an embedded track (by lang/title).
    private var selectedAetherExternalSubtitle: (url: String, title: String, lang: String)? {
        #if VORTX_AETHER_ENGINE
        (coordinator.player as? AetherEngineController)?.currentExternalSubtitle
        #else
        nil
        #endif
    }
    private func captureSubtitleChoice() -> SubtitleChoice {
        if infusePreviewTracks.selected(in: coordinator.player) { return .off }
        if let selected = selectedAetherExternalSubtitle {
            if let pooled = pooledSubs.first(where: { $0.url.absoluteString == selected.url }) { return .pooled(id: pooled.id) }
            return .external(url: selected.url, title: selected.title, lang: selected.lang)
        }
        if let aligned = coordinator.player?.alignedExternalSubtitle {
            return .external(url: aligned.url, title: aligned.title, lang: aligned.lang)
        }
        guard let sel = primarySubtitleTrack else { return .off }
        let selLang = sel.lang.lowercased()
        if let ext = addonSubs.first(where: { addedSubURLs.contains($0.url) && $0.lang.lowercased() == selLang }) {
            return .external(url: ext.url, title: ext.displayTitle, lang: ext.lang)
        }
        if let p = pooledSubs.first(where: { addedPooledIDs.contains($0.id) && $0.lang.lowercased() == selLang }) {
            return .pooled(id: p.id)
        }
        return .embedded(lang: sel.lang, title: sel.title)
    }

    /// Capture only the semantic attributes shared by unrelated mounts. The raw audio id is intentionally never
    /// carried across a recovery because each engine rebuild assigns its own id space.
    private func captureSelectedAudioChoice() -> PlayerRecoveryAudioChoice? {
        if let pendingAudioReapply { return pendingAudioReapply }
        guard let selected = audioTracks.first(where: { $0.selected && $0.isSelectable }) else { return nil }
        return PlayerRecoveryAudioChoice(language: selected.lang, title: selected.title)
    }

    /// Same-title automatic replacements recreate both engines' track id spaces.  Preserve semantic choices
    /// before the old controller disappears, then consume them once on the replacement track list.
    private func captureRecoverySelections() {
        pendingAudioReapply = captureSelectedAudioChoice()
        pendingSubtitleReapply = userPickedSubtitle ? captureSubtitleChoice() : nil
    }

    private func queueIncomingTransportIntent(paused: Bool) {
        pendingTransportIntent = PendingTransportIntent(
            paused: paused,
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration,
            loadToken: nil
        )
    }

    private func enginePauseForSurface(engine: DeferredResumeSeekReconciliationPolicy.Engine) -> Bool {
        engineSurfaceTransfer?.startsPaused(
            requestedPause: playbackDeadlineClock.isPaused,
            currentContext: resumeSurfaceContext(engine: engine), playbackExited: leftPlayback
        ) ?? false
    }

    private func bindIncomingTransportIntent(to loadToken: PlayerLoadToken) {
        guard var intent = pendingTransportIntent,
              intent.episodeGeneration == episodeSwitchGeneration,
              intent.sourceGeneration == sourceSwitchGeneration else { return }
        intent.loadToken = loadToken
        pendingTransportIntent = intent
    }

    private func applyIncomingTransportIntentIfOwned(by loadToken: PlayerLoadToken) {
        guard let intent = pendingTransportIntent,
              intent.episodeGeneration == episodeSwitchGeneration,
              intent.sourceGeneration == sourceSwitchGeneration,
              intent.loadToken == loadToken,
              coordinator.player?.activeLoadToken == loadToken else { return }
        pendingTransportIntent = nil
        if intent.paused { coordinator.player?.pause() }
        else { coordinator.player?.play() }
        DiagnosticsLog.log("player", "applied replacement transport intent paused=\(intent.paused)")
    }

    /// Re-apply a captured subtitle choice on the NEW engine after a switch. Track id spaces differ per engine,
    /// so an embedded pick matches by lang/title (Off if it can't be found, never a different auto pick), and
    /// an external / pooled pick is re-added by URL / pool id (both engines auto-select the added track). Off and
    /// an embedded pick reach the timing coordinator before the player selects, as a viewer's pick does.
    private func reapplySubtitleChoice(_ choice: SubtitleChoice) {
        switch choice {
        case .off:
            noteEmbeddedSubtitleTiming(-1)
            coordinator.player?.setSubtitleTrack(-1)
        case let .embedded(lang, title):
            let l = lang.lowercased(), t = title.lowercased()
            let match = subtitleTracks.first {
                $0.isSelectable
                    && $0.lang.lowercased() == l
                    && $0.title.lowercased() == t
            } ?? subtitleTracks.first {
                $0.isSelectable && $0.lang.lowercased() == l
            }
            let id = match?.id ?? -1
            noteEmbeddedSubtitleTiming(id)
            coordinator.player?.setSubtitleTrack(id)
        case let .external(urlStr, _, _):
            if let file = subtitleLoadDecision(TrackPreferences.current).forcedFile {
                // A new mount can reuse a download URL for another role or installation. Let the
                // current inventory restore this series choice, even if its listing arrives later.
                coordinator.player?.applySubtitleDecision(track: -1, visible: false)
                if file.installation != nil {
                    userPickedSubtitle = false
                    autoAddonSubTried = false
                }
                return
            }
            // Re-enter the installed-source guarded-byte route, so the timing coordinator mounts it again.
            if let source = addonSubs.first(where: { $0.url == urlStr }) {
                selectAddonSubtitle(source)
            } else {
                bindSubtitleTiming()
                subtitleTiming.subtitleEnded()
            }
        case let .pooled(id):
            if let sub = pooledSubs.first(where: { $0.id == id }) { selectPooledSubtitle(sub) }
        }
        DiagnosticsLog.log("subs", "re-applied explicit pick across engine switch")
    }

    // MARK: - Load failure

    private var loadErrorOverlay: some View {
        ZStack {
            Theme.Palette.canvas.opacity(0.94).ignoresSafeArea()
            VStack(spacing: Theme.Space.md) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 60)).foregroundStyle(Theme.Palette.danger)
                Text(sourceHops > 0 ? "Tried \(sourceHops + 1) sources, none worked" : "This source didn't load")
                    .font(Theme.Typography.sectionTitle).foregroundStyle(Theme.Palette.textPrimary)
                Text(loadErrorMsg.isEmpty
                     ? "It may still be downloading on your source, offline, or an unsupported link."
                     : "It may be unavailable, offline, or unsupported.  (\(loadErrorMsg))")
                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 900)
                // When every known source has been tried, Select re-queries the add-ons for fresh links
                // instead of reopening a panel of dead sources; otherwise it opens the source picker.
                Text(failedEpisodeResolutionTarget != nil
                    ? "Select = back to choose a source    ·    Play/Pause = retry"
                    : sourcesExhausted
                     ? "Select = re-find sources    ·    Play/Pause = retry    ·    Menu = back"
                     : "Select = choose another source    ·    Play/Pause = retry    ·    Menu = back")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textTertiary).padding(.top, Theme.Space.xs)
            }
            .padding(Theme.Space.screenEdge)
        }
        .transition(.opacity)
    }

    /// True when the terminal-failure overlay's Select should re-find (every known source tried) rather than
    /// open the source picker. Gated by the RemoteConfig kill switch and never for a trailer (FIX I).
    private var sourcesExhausted: Bool {
        refindEnabled && !isTrailer && !hasManualAlternative(in: currentSourceGroups)
    }

    private func hasManualAlternative(in groups: [CoreStreamSourceGroup]) -> Bool {
        groups.contains { group in
            group.streams.contains { stream in
                guard let candidate = playableURL(for: stream) else { return false }
                return candidate != curURL && !exhaustedURLs.contains(candidate)
            }
        }
    }

    /// Shown while a terminal-failure "Re-find sources" settles fresh sources before retrying playback.
    private var refindingOverlay: some View {
        ZStack {
            Theme.Palette.canvas.opacity(0.94).ignoresSafeArea()
            VStack(spacing: Theme.Space.md) {
                ProgressView().tint(Theme.Palette.accent)
                Text("Finding fresh sources…")
                    .font(Theme.Typography.sectionTitle).foregroundStyle(Theme.Palette.textPrimary)
                Text("Re-querying your add-ons for this title. Menu = back")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textTertiary)
            }
            .padding(Theme.Space.screenEdge)
        }
        .transition(.opacity)
    }

    /// Clear rapid-buffering edges at every semantic boundary. The optional retained budget is exclusively for
    /// the automatic same-source recovery, so the next proved burst promotes to the existing bounded hop.
    private func resetRapidBufferingRecovery(
        reason: String,
        preservingProgressBudget: Bool = false,
        clearingSuppression: Bool = true
    ) {
        rapidBufferingRecovery.reset(preservingProgressBudget: preservingProgressBudget)
        if clearingSuppression { rapidBufferingSuppressedUntilUptime = 0 }
        DiagnosticsLog.log("player", "rapid-buffer reset reason=\(reason) retain=\(preservingProgressBudget)")
    }

    /// Track changes and seeks can initiate a legitimate demux refill after their immediate callback has already
    /// completed. Suppress an entire detector window, rather than relying on the shorter-lived in-flight seek bit.
    private func suppressRapidBufferingRecovery(reason: String) {
        localNNTPStallRecovery.suspend()
        let now = ProcessInfo.processInfo.systemUptime
        rapidBufferingRecovery.reset()
        rapidBufferingSuppressedUntilUptime = max(
            rapidBufferingSuppressedUntilUptime,
            PlayerRapidBufferingRecoveryState.suppressionDeadline(from: now)
        )
        DiagnosticsLog.log("player", "rapid-buffer suppress reason=\(reason) until=\(Int(rapidBufferingSuppressedUntilUptime))")
    }

    /// Admit only on-demand, post-first-frame cache starts. A seek or fresh track list may legitimately refill
    /// the cache and must never be confused with a source that cannot sustain delivery.
    private func recordRapidBufferingStartIfEligible() {
        let now = ProcessInfo.processInfo.systemUptime
        guard hasStartedPlaying,
              !leftPlayback, !scrubbing, !playbackDeadlineClock.isPaused, pendingAdvance == nil,
              firstFrameRenderedAt != nil,
              coordinator.player is MPVMetalViewController,
              !isPaused,
              !loadFailed,
              !isCurrentLiveStream,
              duration > 0,
              inFlightSeekTarget == nil,
              pendingLibmpvResumeSeek == nil,
              !PlayerRapidBufferingRecoveryState.isSuppressed(
                  now: now,
                  until: rapidBufferingSuppressedUntilUptime
              ),
              !switchingEpisode else { return }

        let action = rapidBufferingRecovery.recordBufferingStart(at: now)
        if LocalNNTPBufferPolicy.isLocalNNTP(curURL ?? url),
           let owner = coordinator.player?.activeLoadToken {
            switch action {
            case .none: return
            case .reloadSameSource, .hopSource:
                recoverFromLocalNNTPStarvation(
                    owner: owner, reloadSameSource: !localNNTPStallRecovery.reloadUsed)
                return
            }
        }
        switch action {
        case .none:
            return
        case .reloadSameSource:
            DiagnosticsLog.log("player", "rapid-buffer burst 6/12s -> same-source reload at \(Int(currentTime))s")
            resetRapidBufferingRecovery(
                reason: "rapid same-source recovery",
                preservingProgressBudget: true,
                clearingSuppression: false
            )
            reloadAtPlayhead()
        case .hopSource:
            let resume = recoveryResumeTarget()
            DiagnosticsLog.log("player", "rapid-buffer burst repeated before stable progress -> source hop at \(Int(resume))s")
            resetRapidBufferingRecovery(reason: "rapid source hop")
            if !hopToNextSource(reason: "rapid cache starvation", resumeOverride: resume) {
                loadErrorMsg = "Playback kept running out of buffered data on this source."
                presentTerminalLoadFailure()
            }
        }
    }

    /// Watch for a hard stall after the first frame. Buffering is deliberately observable: AVPlayer can
    /// remain in its waiting state indefinitely (root-cause report section 1), so the visible spinner must
    /// still have a bounded recovery owner instead of the old `!buffering` exemption resetting the counter
    /// forever. Live/paused/failed/pre-first-frame states remain excluded via `PlayerMidPlaybackStallPolicy`,
    /// the SAME shared policy `PlayerScreen` already uses on iOS/macOS (ports it here identically).
    private func startStallWatchdog() {
        stallWatchdog?.cancel()
        avStallWatchdogItemGeneration = (coordinator.player as? AVPlayerEngineController)?
            .currentItemGeneration
        lastObservedTime = -1
        stalledTicks = 0
        stallStableProgressTicks = 0
        localNNTPStallRecovery.suspend()
        stallWatchdog = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(
                    for: .seconds(PlayerMidPlaybackStallPolicy.pollIntervalSeconds)
                )
                guard !Task.isCancelled else { return }
                if episodeInventoryUnavailable { localNNTPStallRecovery.suspend(); continue }
                // A terminal freeze - the play head parked on the FINAL frame at EOF while the next target
                // resolves - reports paused-for-cache=true (mapped to `buffering`), so the normal buffering-
                // aware stand-down just below would wait on it forever (diag-22). It is NOT a mid-stream
                // rebuffer: treat it as recoverable regardless of buffering and drive it into the SAME bounded
                // advance-or-exit as the LAYER-1 deadline (idempotent, so the two can never double-fire).
                let atEOFFrozen = TerminalPlaybackWatchdogPolicy.eofFreezeIsRecoverable(
                    atEOF: eofFrozenAtTerminal, currentTime: currentTime, duration: duration,
                    hasStartedPlaying: hasStartedPlaying, loadFailed: loadFailed
                )

                if atEOFFrozen {
                    localNNTPStallRecovery.suspend()
                    if lastObservedTime >= 0, abs(currentTime - lastObservedTime) < 0.25 {
                        stalledTicks += 1
                        if stalledTicks >= PlayerMidPlaybackStallPolicy.ordinaryRecoveryTicks {
                            stalledTicks = 0
                            resolveTerminalAdvanceOrExit(reason: "stall watchdog at EOF")
                        }
                    } else {
                        stalledTicks = 0
                    }
                    lastObservedTime = currentTime
                    continue
                }

                guard !leftPlayback, !scrubbing, !switchingEpisode, pendingAdvance == nil,
                      inFlightSeekTarget == nil,
                      PlayerMidPlaybackStallPolicy.shouldObserve(
                    hasStartedPlaying: hasStartedPlaying,
                    isPaused: isPaused || playbackDeadlineClock.isPaused,
                    loadFailed: loadFailed,
                    isLive: isCurrentLiveStream,
                    duration: duration,
                    buffering: buffering,
                    deferredResumeInFlight: postFrameResumeSeekWatchdogTarget != nil
                        && postFrameResumeSeekWatchdogOwner == coordinator.player?.activeLoadToken
                ) else {
                    // Mirrors iOS PlayerScreen.startStallWatchdog: -1 is the sentinel "not observing yet",
                    // not the last real position. Stamping currentTime here would let the FIRST tick after
                    // observation resumes compare against a position from an unobserved gap (paused,
                    // buffering-exempt, pre-first-frame) instead of skipping that tick, which could count a
                    // pause/resume as a stall or as stable progress it never actually measured.
                    lastObservedTime = -1
                    stalledTicks = 0
                    stallStableProgressTicks = 0
                    localNNTPStallRecovery.suspend()
                    continue
                }

                if LocalNNTPBufferPolicy.isLocalNNTP(curURL ?? url),
                   let mpv = coordinator.player as? MPVMetalViewController,
                   let owner = mpv.activeLoadToken {
                    let action = localNNTPStallRecovery.observe(
                        owner: owner, sample: mpv.localNNTPPlaybackSample(owner: owner),
                        now: ProcessInfo.processInfo.systemUptime)
                    if action != .generalWatchdog {
                        lastObservedTime = -1; stalledTicks = 0; stallStableProgressTicks = 0
                        switch action {
                        case .reload:
                            recoverFromLocalNNTPStarvation(owner: owner, reloadSameSource: true)
                        case .failover:
                            recoverFromLocalNNTPStarvation(owner: owner, reloadSameSource: false)
                        case .wait, .generalWatchdog:
                            break
                        }
                        continue
                    }
                } else {
                    localNNTPStallRecovery.suspend()
                }

                if lastObservedTime < 0 {
                    // Just resumed observing: no prior position to compare against, so this tick is neither
                    // a stall nor progress. Mirrors iOS PlayerScreen.
                    stalledTicks = 0
                    stallStableProgressTicks = 0
                } else if abs(currentTime - lastObservedTime) < 0.25 {
                    stallStableProgressTicks = 0
                    stalledTicks += 1
                    if stalledTicks >= PlayerMidPlaybackStallPolicy.recoveryTickThreshold(
                        buffering: buffering
                    ) {
                        let ticksAtRecovery = stalledTicks
                        stalledTicks = 0
                        recoverFromStall(stalledTicksAtRecovery: ticksAtRecovery)
                    }
                } else {
                    stalledTicks = 0
                    stallStableProgressTicks += 1
                    if stallStableProgressTicks >= PlayerMidPlaybackStallPolicy.stableProgressTicksToResetRecoveryBudget {
                        // Rapid starvation owns a separate one-reload budget.  It must renew after the same
                        // stable window even when the ordinary freeze lane never spent a recovery.
                        rapidBufferingRecovery.resetAfterStableProgress()
                        DiagnosticsLog.log("player", "rapid-buffer reset after stable progress")
                    }
                    if PlayerMidPlaybackStallPolicy.shouldResetRecoveryBudget(
                        recoveries: stallRecoveries,
                        stableProgressTicks: stallStableProgressTicks
                    ) {
                        stallRecoveries = 0
                        stallStableProgressTicks = 0
                        stallNudgesIssued = 0
                        midPlayBufferedReloadUsed = false
                    }
                    if stallStableProgressTicks >= PlayerMidPlaybackStallPolicy.stableProgressTicksToResetRecoveryBudget {
                        stallStableProgressTicks = 0
                    }
                }
                lastObservedTime = currentTime
            }
        }
    }

    /// A normal source switch, episode advance, foreground re-issue, or manual switch back to AVPlayer all
    /// create a new exact AVPlayer item while retaining the outer SwiftUI view and its watchdog task. Refresh
    /// the captured generation only when the first frame's load token is still the controller's active token.
    /// That makes the newly rendered item recoverable while a late tick from the retired item stays fenced out.
    private func rearmAVStallWatchdogItemGenerationIfOwned(by loadToken: PlayerLoadToken) {
        guard let avPlayer = coordinator.player as? AVPlayerEngineController else {
            avStallWatchdogItemGeneration = nil
            return
        }
        guard PlayerLoadProvenanceState.accepts(
            callbackToken: loadToken,
            activeToken: avPlayer.activeLoadToken
        ) else { return }
        avStallWatchdogItemGeneration = avPlayer.currentItemGeneration
    }

    private func armAVPostReplacementFirstFrameDeadline(
        loadToken: PlayerLoadToken,
        itemGeneration: UInt64
    ) {
        avPostReplacementFirstFrameDeadline?.cancel()
        let owner = AVPostReplacementFirstFrameDeadlineOwner(
            loadToken: loadToken,
            itemGeneration: itemGeneration
        )
        avPostReplacementFirstFrameDeadlineOwner = owner
        avPostReplacementFirstFrameDeadline = Task { @MainActor in
            try? await Task.sleep(for: .seconds(avPostReplacementFirstFrameDeadlineSeconds))
            guard !Task.isCancelled else { return }
            guard avPostReplacementFirstFrameDeadlineOwner?.loadToken == owner.loadToken,
                  avPostReplacementFirstFrameDeadlineOwner?.itemGeneration == owner.itemGeneration else { return }
            // A user pause suspends this one-shot timer. The matching play callback re-arms a fresh,
            // bounded window only when this exact AVPlayer item is still active.
            if isPaused {
                avPostReplacementFirstFrameDeadline = nil
                return
            }
            guard !hasStartedPlaying,
                  !loadFailed,
                  let avPlayer = coordinator.player as? AVPlayerEngineController,
                  PlayerLoadProvenanceState.accepts(
                    callbackToken: owner.loadToken,
                    activeToken: avPlayer.activeLoadToken
                  ),
                  avPlayer.currentItemGeneration == owner.itemGeneration else { return }
            avPostReplacementFirstFrameDeadline = nil
            avPostReplacementFirstFrameDeadlineOwner = nil
            DiagnosticsLog.log("player", "AVPlayer replacement produced no frame within \(Int(avPostReplacementFirstFrameDeadlineSeconds))s generation=\(owner.itemGeneration)")
            if !hopToNextSource(reason: "AVPlayer replacement produced no frame") {
                loadErrorMsg = "Playback did not recover on this source."
                presentTerminalLoadFailure()
            }
        }
    }

    /// Suspending retains the exact replacement owner but retires its one-shot task. A paused user must
    /// never be moved to another source merely because the fresh AVPlayer item has not rendered yet.
    private func suspendAVPostReplacementFirstFrameDeadlineIfOwned(by loadToken: PlayerLoadToken) {
        guard let owner = avPostReplacementFirstFrameDeadlineOwner,
              owner.loadToken == loadToken,
              let avPlayer = coordinator.player as? AVPlayerEngineController,
              PlayerLoadProvenanceState.accepts(
                callbackToken: loadToken,
                activeToken: avPlayer.activeLoadToken
              ),
              avPlayer.currentItemGeneration == owner.itemGeneration else { return }
        avPostReplacementFirstFrameDeadline?.cancel()
        avPostReplacementFirstFrameDeadline = nil
    }

    /// Resume begins a new bounded first-frame observation only for the suspended AVPlayer replacement that
    /// still owns the active load and item generation. A source or episode transition makes the old owner inert.
    private func resumeAVPostReplacementFirstFrameDeadlineIfOwned(by loadToken: PlayerLoadToken) {
        guard !isPaused,
              !hasStartedPlaying,
              !loadFailed,
              let owner = avPostReplacementFirstFrameDeadlineOwner,
              owner.loadToken == loadToken,
              let avPlayer = coordinator.player as? AVPlayerEngineController,
              PlayerLoadProvenanceState.accepts(
                callbackToken: loadToken,
                activeToken: avPlayer.activeLoadToken
              ),
              avPlayer.currentItemGeneration == owner.itemGeneration else { return }
        armAVPostReplacementFirstFrameDeadline(
            loadToken: owner.loadToken,
            itemGeneration: owner.itemGeneration
        )
    }

    private func cancelAVPostReplacementFirstFrameDeadlineIfOwned(by loadToken: PlayerLoadToken) {
        guard let owner = avPostReplacementFirstFrameDeadlineOwner,
              owner.loadToken == loadToken,
              let avPlayer = coordinator.player as? AVPlayerEngineController,
              avPlayer.currentItemGeneration == owner.itemGeneration else { return }
        avPostReplacementFirstFrameDeadline?.cancel()
        avPostReplacementFirstFrameDeadline = nil
        avPostReplacementFirstFrameDeadlineOwner = nil
    }

    /// Arm the bounded terminal (EOF) fallback. The outgoing episode reached true end-of-file but the EOF
    /// handler cannot advance or exit yet because the requested next target is still resolving. NEVER trust
    /// that resolve to be bounded (diag-22: a dead TorBox left an episode frozen ~15 min on its final frame).
    /// Also raises `eofFrozenAtTerminal`, which un-blinds the stall watchdog (it otherwise stands down while
    /// mpv reports paused-for-cache on the final frame). Retired on any real new load (`loadIntoPlayer`) or
    /// exit (`leavePlayback`); re-arming is safe (it cancels any prior deadline first).
    private func armTerminalAdvanceDeadline(reason: String) {
        eofFrozenAtTerminal = true
        terminalAdvanceDeadlineTask?.cancel()
        terminalAdvanceDeadlineTask = nil
        if hasOwnedEpisodeResolutionDeadline {
            DiagnosticsLog.log("player", "EOF terminal deadline delegated to current bounded episode resolver")
            return
        }
        DiagnosticsLog.log("player", "EOF terminal deadline armed (\(reason)); bounded \(Int(Self.terminalAdvanceDeadlineSeconds))s advance-or-exit")
        terminalAdvanceDeadlineTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(Self.terminalAdvanceDeadlineSeconds))
            guard !Task.isCancelled else { return }
            resolveTerminalAdvanceOrExit(reason: "bounded EOF deadline")
        }
    }

    /// Fail-safe resolution of a frozen terminal (EOF). A genuine advance issues its next load through
    /// `loadIntoPlayer`, which clears `eofFrozenAtTerminal` and cancels the deadline, so reaching here proves
    /// the requested next target never became playable within the bounded window. Clean-exit exactly like the
    /// last-episode finish path: the outgoing episode is already marked watched + scrobbled (persist-completion
    /// ran before the return that armed this), so Continue Watching rolls forward to the next episode and the
    /// viewer lands back on the detail page. Idempotent - the `eofFrozenAtTerminal` latch plus the
    /// `leftPlayback` guard make a second caller a no-op - so the LAYER-1 deadline and the LAYER-2 stall
    /// watchdog can both drive it without racing.
    private func resolveTerminalAdvanceOrExit(reason: String) {
        guard eofFrozenAtTerminal, !leftPlayback else { return }
        guard !hasOwnedEpisodeResolutionDeadline else { return }
        eofFrozenAtTerminal = false
        terminalAdvanceDeadlineTask?.cancel()
        terminalAdvanceDeadlineTask = nil
        if pendingAdvance?.issued == true {
            // Defensive: a next load is already in flight; its own start watchdog / load timeout owns recovery.
            return
        }
        DiagnosticsLog.log("player", "EOF terminal fallback (\(reason)): next source unresolved within \(Int(Self.terminalAdvanceDeadlineSeconds))s -> clean exit")
        saveProgress(at: currentTime)
        leavePlayback()
    }

    /// The URL to (re)mount for the CURRENTLY playing source. Normally that is exactly what is already
    /// loaded - but a loopback mount can go stale WITHOUT the source changing: the in-process engine server
    /// is stopped on background and rebinds a FRESH ephemeral port on every foreground start, while
    /// `CoreStream.playableURL` builds its loopback URL from `StremioServer.base` AT CALL TIME. After one
    /// background cycle the stored `curURL` therefore names a port nothing is listening on, and every reload
    /// path that replayed it verbatim re-failed forever (diag-21). Re-deriving here self-heals that.
    ///
    /// Deliberately narrow, and FAIL-OPEN in every other case (MIS-260731-03 - a control that cannot prove
    /// its precondition must fall through to today's behavior, never to a new dead end):
    ///  - `StremioServer.isCustom` means the viewer pointed the app at their own remote server; its base must
    ///    never be rewritten under a playing stream.
    ///  - Both the current and the re-derived URL must be loopback AND share the same path, so this can only
    ///    ever move the AUTHORITY of one identical route. A header-gated stream keeps its raw URL in `curURL`
    ///    (`loadIntoPlayer` re-derives the `/proxy/` wrapper on every load, so that lane already self-heals),
    ///    and swapping a proxied URL for a raw one here would strip the server-side header injection.
    /// Returns `curURL` untouched (nil included) whenever it cannot prove a better mount, so callers keep
    /// their existing `curURL ?? url` shape and no control flow changes.
    private func liveMountURL() -> URL? {
        guard let current = curURL, !StremioServer.isCustom, isLoopback(current),
              let stream = currentStream,
              let derived = playableURL(for: stream),
              isLoopback(derived), derived != current,
              derived.path == current.path else { return curURL }
        DiagnosticsLog.log("player", "mount re-derived: the embedded server moved port under the playing source")
        return derived
    }

    /// A raw torrent mount is served by the local engine, so a changed loopback port proves the old engine
    /// endpoint disappeared. Reissue its idempotent create before the replacement player opens the new route.
    /// `prepareTorrent` is intentionally asynchronous because server configuration/create cannot be awaited by
    /// the synchronous load call; the existing torrent warm-up and retry owners remain responsible for startup.
    /// Direct add-on URLs and native-debrid links do not own a local engine and are strict no-ops here.
    private func prepareRawTorrentAfterLoopbackRebind(from previous: URL?, to replacement: URL?) {
        guard curDebridRef == nil,
              let stream = curSourceStream,
              stream.url == nil,
              let previous, let replacement,
              isLoopback(previous), isLoopback(replacement),
              previous.port != replacement.port,
              streamingServerTorrentHash(of: previous) == streamingServerTorrentHash(of: replacement),
              streamingServerTorrentHash(of: replacement) != nil else { return }
        DiagnosticsLog.log("torrent", "loopback authority changed under raw torrent; creating engine before replacement load")
        prepareTorrent(stream)
    }

    /// A URL served by this device's own streaming server. Host-based, NOT port-based: the port is exactly
    /// what drifts across a background cycle, so comparing it is what went stale in the first place.
    private func isLoopback(_ u: URL) -> Bool {
        guard let host = u.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    /// FOREGROUND MOUNT REVALIDATION (diag-21). Backgrounding is deliberately NOT a teardown (see
    /// `onDisappear`), so the same engine stays mounted across a suspension - but what it is mounted ON can
    /// die underneath it: the embedded server restarts on a fresh port, and a debrid link expires. Nothing
    /// revalidated either, so the dead mount surfaced ~18 seconds later through the stall watchdog, which
    /// then replayed the SAME dead URL verbatim and looped ("Reconnecting…  (n/2)") until the viewer re-picked
    /// a source by hand. Heal it here instead, before the mpv seam's `enterForeground` play() hits a dead socket.
    ///
    /// This is a re-mount of the SAME source, never a failover: `sourceHops` and `exhaustedURLs` stay untouched,
    /// so it neither shows the "Source failed, trying another…" banner nor burns the hop budget the viewer needs
    /// for a genuinely dead source. Every branch that cannot prove a better mount returns and leaves exactly
    /// today's behavior in place (MIS-260731-03).
    private func revalidateMountOnForeground(suspendedFor seconds: TimeInterval,
                                             playHeadAtSuspension stamp: Double?) {
        guard hasStartedPlaying, !loadFailed, !leftPlayback, pendingAdvance == nil else { return }
        guard let owner = coordinator.player?.activeLoadToken else { return }
        guard !isPaused, !playbackDeadlineClock.isPaused else {
            foregroundMountRevalidation.deferUntilPlay(owner: owner, suspendedFor: seconds,
                                                       playHeadAtSuspension: stamp)
            return
        }
        foregroundMountRevalidation.clear()
        // DEMONSTRABLY HEALTHY playback is left alone. A suspended player keeps its audio running, so a play
        // head that MOVED across the suspension proves the mount survived it - and re-minting a live debrid
        // link then costs the viewer a reload plus a re-seek of a stream that was fine, and makes the
        // double-recovery race routine (the in-flight re-resolve the identity guard silently drops). Every
        // signal must agree, and with no stamp nothing is proven, so the unprovable case keeps the
        // revalidation below exactly as it is (MIS-260731-03).
        if let stamp, !isPaused, !buffering, !reconnecting,
           currentTime - stamp >= healthyForegroundProgressSeconds {
            DiagnosticsLog.log(
                "player",
                "foreground: playback kept running across the \(Int(seconds))s suspension (+\(Int(currentTime - stamp))s), mount left alone"
            )
            return
        }
        let resume = recoveryResumeTarget()   // keep saved progress separate from an abandoned resume
        if let ref = curDebridRef, !ref.infoHash.isEmpty {
            guard seconds >= mountRevalidationSuspensionSeconds else { return }
            // `retryResumeSameSource()` reloads at `resumeSeconds`, which still holds the ORIGIN of this load
            // rather than the play head (it was only ever called before the first frame). Move it first, or a
            // proactive re-mount would restart the episode where it began.
            resumeSeconds = resume
            resumeIsMidPlayRecovery = true   // a live play head carried across the re-mount, not a stored offset
            resumeSourceReresolved = false
            nativeDebridFreshLinkRecovery.reset()   // one proactive fresh link per suspension
            if recoverCurrentNativeDebridLink(reason: "foreground") {
                DiagnosticsLog.log("player", "foreground: re-resolving the debrid mount after \(Int(seconds))s suspended")
            }
            return
        }
        healLoopbackMountOnForeground(allowRecheck: true)
    }

    private func resumeDeferredForegroundMountRevalidation() {
        guard let request = foregroundMountRevalidation.consume(
            owner: coordinator.player?.activeLoadToken,
            isPaused: isPaused || playbackDeadlineClock.isPaused
        ) else { return }
        revalidateMountOnForeground(suspendedFor: request.suspendedFor,
                                    playHeadAtSuspension: request.playHeadAtSuspension)
    }

    /// The loopback half of the foreground revalidation, split out so the ONE delayed re-check below can re-run
    /// exactly it and nothing else.
    ///
    /// The re-check is what makes this lane reachable at all: `VortxNativeServer.stopOnBackground()` clears
    /// `publishedPort`, and the restart happens at scenePhase `.active`, which lands AFTER
    /// `willEnterForeground`. At first call `StremioServer.base` therefore still names the dead port, so the
    /// re-derived URL is either nil or identical to the stale one and the heal proves nothing. One re-check
    /// past the restart sees the republished port. Bounded to a single re-arm per foreground - a watcher, not
    /// a poll - and every path still returns to today's behavior when it cannot prove a better mount.
    private func healLoopbackMountOnForeground(allowRecheck: Bool) {
        guard hasStartedPlaying, !loadFailed, !leftPlayback, pendingAdvance == nil else { return }
        guard let owner = coordinator.player?.activeLoadToken else { return }
        guard !isPaused, !playbackDeadlineClock.isPaused else {
            foregroundMountRevalidation.deferUntilPlay(owner: owner, suspendedFor: 0,
                                                       playHeadAtSuspension: nil)
            return
        }
        guard let healed = liveMountURL(), healed != curURL else {
            guard allowRecheck, !foregroundMountRecheckArmed else { return }
            foregroundMountRecheckArmed = true
            DispatchQueue.main.asyncAfter(deadline: .now() + foregroundMountRecheckDelay) {
                guard coordinator.player?.activeLoadToken == owner else { return }
                healLoopbackMountOnForeground(allowRecheck: false)
            }
            return
        }
        DiagnosticsLog.log("player", "foreground: embedded server moved port, re-mounting the same source in place")
        let previousURL = curURL
        curURL = healed
        prepareRawTorrentAfterLoopbackRebind(from: previousURL, to: healed)
        let resume = recoveryResumeTarget()   // keep saved progress separate from an abandoned resume
        resumeSeconds = resume
        resumeIsMidPlayRecovery = true   // a live play head carried across the re-mount, not a stored offset
        // Preserve explicit in-session audio and subtitle picks across the same-source re-mount, exactly as an
        // engine switch does. Track IDs are mount-local, so audio carries its semantic language/title identity;
        // the subtitle snapshot carries its explicit Off/language/external choice. Without these snapshots the
        // fresh mount silently replaces manual choices with preference-derived automatic selection.
        pendingAudioReapply = captureSelectedAudioChoice()
        pendingSubtitleReapply = userPickedSubtitle ? captureSubtitleChoice() : nil
        appliedResume = false; appliedAutoTracks = false; autoAddonSubTried = false
        addonSubsResolveTried = false; pendingLibmpvResumeSeek = nil
        buffering = true
        hasStartedPlaying = false
        let issuedToken = loadIntoPlayer(curURL ?? url, headers: curHeaders, live: isCurrentLiveStream,
                                         resumeOrigin: resume, preservingAbandonedResume: true,
                                         audioRecoveryOwner: owner)
        // Arm the watchdog ONLY for a load the engine actually took. A refused load leaves the OLD mount in
        // place, so a watchdog armed over it would declare a source dead 30s later and hop off it for nothing,
        // and the cleared flags above would strand the viewer on a spinner nothing owns. Put the playing state
        // back instead and let the stall watchdog - the owner this whole lane exists to pre-empt - have it, which
        // is exactly today's behavior (MIS-260731-03). `curURL` deliberately keeps the healed value: the old port
        // is provably dead, so the next reload down any path should use the re-derived one.
        guard issuedToken != nil else {
            DiagnosticsLog.log("player", "foreground re-mount was not issued; restoring the playing state")
            hasStartedPlaying = true
            buffering = false
            reconnecting = false
            appliedResume = true
            // The OLD mount is still live and still carries the viewer's pick, so drop the snapshot: re-applying
            // it would re-add an external subtitle that was never removed (a duplicate row in the picker).
            pendingAudioReapply = nil
            pendingSubtitleReapply = nil
            return
        }
        // The load was issued, so this is a FRESH mount that carries no external subtitles: drop the added-set
        // tracking so the picker is honest and the reapply above can re-add cleanly (same clear, same reason, as
        // switchPlayerEngine). Deliberately after the guard - the refused-load branch keeps the OLD mount alive,
        // and its rows are still real.
        addedSubURLs = []; addedPooledIDs = []
        startLoadTimeout()
    }

    /// Both local article-starvation detectors share one same-source retry. The existing hop
    /// transaction retains episode identity, manual media selections, resume, and exhausted URLs.
    private func recoverFromLocalNNTPStarvation(owner: PlayerLoadToken, reloadSameSource: Bool) {
        guard !leftPlayback, !isPaused, !playbackDeadlineClock.isPaused, !scrubbing,
              !switchingEpisode, pendingAdvance == nil, inFlightSeekTarget == nil,
              hasStartedPlaying, !loadFailed,
              LocalNNTPBufferPolicy.isLocalNNTP(curURL ?? url),
              let mpv = coordinator.player as? MPVMetalViewController,
              mpv.activeLoadToken == owner,
              let sample = mpv.localNNTPPlaybackSample(owner: owner),
              sample.playbackRequested, sample.seekSettled else {
            localNNTPStallRecovery.suspend()
            return
        }
        let resume = recoveryResumeTarget()
        if reloadSameSource, stallRecoveries < 3 {
            localNNTPStallRecovery.recordSameSourceReload()
            stallRecoveries += 1
            stallStableProgressTicks = 0; stallNudgesIssued = 0
            DiagnosticsLog.log("player", "local NNTP: proven starvation; one same-source retry")
            if reloadAtPlayhead() {
                armLocalNNTPShortResume(target: resume)
                return
            }
            // reloadAtPlayhead restored the old mount on command rejection. It is still a proven
            // starved route, so proceed to the bounded hop instead of repeating the refused command.
        }
        DiagnosticsLog.log("player", "local NNTP: starvation retry unavailable or repeated; failing over")
        if hopToNextSource(reason: "local NNTP repeated starvation", resumeOverride: resume) {
            armLocalNNTPShortResume(target: resume)
            return
        }
        loadErrorMsg = "Playback kept buffering on this source."
        presentTerminalLoadFailure()
    }

    /// Bind the opening-seconds exception only after an accepted replacement. Ordinary saved
    /// resumes retain maybeResume's five-second cutoff; a different load cannot consume this one.
    private func armLocalNNTPShortResume(target: Double) {
        guard target.isFinite, target > 0, target <= 5,
              let owner = coordinator.player?.activeLoadToken else { return }
        localNNTPShortResume = (owner, target)
        resumeSeconds = target
        resumeIsMidPlayRecovery = true
        appliedResume = false
        if let floor = DeferredResumeFloorPolicy.armedFloor(targetSeconds: target, allowShortResume: true) {
            suppressedResumeFloor = max(suppressedResumeFloor ?? 0, floor)
            lastSaved = max(lastSaved, suppressedResumeFloor ?? floor)
        }
    }

    private func recoverFromStall(stalledTicksAtRecovery: Int) {
        if let avPlayer = coordinator.player as? AVPlayerEngineController,
           let expectedItemGeneration = avStallWatchdogItemGeneration {
            let action = avPlayer.recoverFreshItemForProvenSurfaceStall(
                expectedItemGeneration: expectedItemGeneration,
                surfaceStalled: true
            )
            switch action {
            case .retain(let reason):
                // The first frozen sample intentionally only establishes the engine-owned producer baseline.
                // Keep observing this item. In particular, AVPlayer's ordinary rebuffering must never fall
                // through to reloadAtPlayhead(), which destroys a healthy remux and looks like a restart.
                DiagnosticsLog.log("player", "AVPlayer stall retained reason=\(String(describing: reason)) generation=\(expectedItemGeneration)")
                return
            case .replaceFreshItem:
                // The engine transaction retains the mounted producer, source-time origin, transport intent,
                // DV signalling, and semantic media selections. Re-arm only the surface-owned first-frame
                // state for its NEW exact item generation; do not call the legacy player re-load path.
                let replacementItemGeneration = avPlayer.currentItemGeneration
                avStallWatchdogItemGeneration = replacementItemGeneration
                buffering = true
                hasStartedPlaying = false
                firstFrameRenderedAt = nil
                appliedResume = true
                appliedAutoTracks = true
                if let replacementLoadToken = avPlayer.activeLoadToken {
                    armAVPostReplacementFirstFrameDeadline(
                        loadToken: replacementLoadToken,
                        itemGeneration: replacementItemGeneration
                    )
                }
                DiagnosticsLog.log("player", "AVPlayer proven surface stall replaced fresh item generation=\(replacementItemGeneration)")
                return
            case .terminal(let proof):
                DiagnosticsLog.log("player", "AVPlayer stall terminal proof=\(String(describing: proof))")
                if !hopToNextSource(reason: "AVPlayer terminal stall") {
                    loadErrorMsg = "Playback stopped on this source."
                    presentTerminalLoadFailure()
                }
                return
            }
        }
        guard stallRecoveries < 3 else {
            // Repeated stalls on the same source: stop reloading and let the viewer
            // pick another source from the error overlay.
            // Repeated stalls on one source: hop to another at the current position,
            // falling back to the error overlay once candidates run out.
            DiagnosticsLog.log("player", "stall recovery exhausted")
            if hopToNextSource(reason: "stall budget exhausted") { return }
            loadErrorMsg = "Playback kept stalling on this source."
            presentTerminalLoadFailure()
            return
        }
        // Seek-nudge tier (Beta 26 workstream B2): a stall whose demuxer still holds a real cushion is
        // usually a wedged decode pipeline rather than dead bytes. A tiny same-item seek re-kicks the
        // engine without paying the reload cost (fresh spool, subtitle re-OCR, first-frame wait). Two
        // nudges max per stall episode, never charged to the reload budget; beyond that the proven
        // reload ladder takes over unchanged.
        let bufferedAhead = max(0, bufferedTime - currentTime)
        let stallOpenSeconds = Double(stalledTicksAtRecovery) * PlayerMidPlaybackStallPolicy.pollIntervalSeconds
        if PlayerMidPlaybackStallPolicy.shouldSeekNudge(
            stallOpenSeconds: stallOpenSeconds,
            bufferedAheadSeconds: bufferedAhead,
            nudgesIssued: stallNudgesIssued
        ) {
            stallNudgesIssued += 1
            plog.info("mid-playback stall, seek-nudge \(stallNudgesIssued) at \(currentTime, privacy: .public)")
            DiagnosticsLog.log("player", "stall seek-nudge \(stallNudgesIssued)/\(PlayerMidPlaybackStallPolicy.maxSeekNudgesPerStallEpisode) at \(Int(currentTime))s buffered=\(Int(bufferedAhead))s")
            coordinator.player?.seek(to: currentTime + 0.25)
            return
        }
        stallNudgesIssued = 0
        stallRecoveries += 1
        plog.info("mid-playback stall, reloading at \(currentTime, privacy: .public)")
        DiagnosticsLog.log("player", "mid-playback stall \(stallRecoveries), reloading at \(Int(currentTime))s")
        reloadAtPlayhead()
    }

    private func resumeMediaIdentity(_ metadata: PlaybackMeta?) -> DeferredResumeSeekReconciliationPolicy.MediaIdentity? {
        guard let metadata else { return nil }
        return .init(libraryID: metadata.libraryId, videoID: metadata.videoId)
    }

    private func resumeMediaIdentity(for owner: PlayerLoadToken?) -> DeferredResumeSeekReconciliationPolicy.MediaIdentity? {
        guard let owner else { return nil }
        if let pending = pendingAdvance, pending.issued, pending.loadToken == owner {
            return resumeMediaIdentity(pending.meta)
        }
        guard committedLoadToken == owner || assetSanityAttempt.owner == owner else { return nil }
        return resumeMediaIdentity(curMeta)
    }

    private func resumeSurfaceContext(engine: DeferredResumeSeekReconciliationPolicy.Engine)
        -> DeferredResumeSeekReconciliationPolicy.SurfaceContext {
        let metadata = pendingAdvance?.meta ?? curMeta
        return .init(episodeGeneration: episodeSwitchGeneration, sourceGeneration: sourceSwitchGeneration,
                     resumeGeneration: resumeRetryGeneration, libraryID: metadata?.libraryId,
                     videoID: metadata?.videoId, sourceURL: curURL ?? url, headers: curHeaders,
                     isLive: isCurrentLiveStream, engine: engine)
    }

    private func updateWatchedDwell(with event: PlayerTimePositionEvent) {
        guard !markedWatched, let m = curMeta,
              event.loadToken == coordinator.player?.activeLoadToken,
              committedLoadToken == event.loadToken,
              let historyDuration = automaticHistoryDuration(owner: event.loadToken),
              pendingAdvance == nil, supersededAdvance == nil else {
            watchedDwell.reset()
            return
        }
        let watched = watchedDwell.observe(
            context: .init(owner: event.loadToken, libraryID: m.libraryId, videoID: m.videoId,
                           episodeGeneration: episodeSwitchGeneration,
                           sourceGeneration: sourceSwitchGeneration,
                           seekGeneration: event.mpvSeekSettlement?.generation),
            time: ProcessInfo.processInfo.systemUptime, position: event.seconds,
            duration: historyDuration, rate: playSpeed,
            eligible: assetSanityAttempt.isAccepted(owner: event.loadToken)
                && hasStartedPlaying && event.positionSettled
                && !isCurrentLiveStream && !scrubbing && !isPaused && !buffering
        )
        if watched {
            markedWatched = true
            core.markPlaybackWatched(
                m, target: playbackMutationTarget, sessionToken: playbackSessionID, allowEngineWrite: EpisodePlaybackIdentity.engineWritesAllowed(
                    boundVideoID: isEpisodePlaybackContext ? enginePlayerVideoId : m.videoId,
                    displayedVideoID: m.videoId
                )
            )
        }
    }

    private func resetRawPosition(owner: PlayerLoadToken) {
        watchedDwell.reset()
        lastRawTimePos = -1
        lastRawTimePosOwner = owner
        lastRawTimePosMountGeneration = (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0
    }

    private func confirmedRawPosition(owner: PlayerLoadToken?) -> Double {
        DeferredResumeSeekReconciliationPolicy.confirmedPosition(
            seconds: lastRawTimePos, positionOwner: lastRawTimePosOwner, currentOwner: owner,
            positionMountGeneration: lastRawTimePosMountGeneration,
            currentMountGeneration: (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0
        )
    }

    private func adoptResumeSurfaceIfCurrent(loadToken: PlayerLoadToken) {
        guard loadToken == coordinator.player?.activeLoadToken else { return }
        let engine: DeferredResumeSeekReconciliationPolicy.Engine = isAVPlayerActive ? .avPlayer : .libmpv
        if let carried = DeferredResumeSeekReconciliationPolicy.consumeSurfaceTransfer(
            pending: &pendingResumeSurfaceTransfer, observedOwner: loadToken,
            activeOwner: coordinator.player?.activeLoadToken, context: resumeSurfaceContext(engine: engine)
        ) {
            abandonedResumeRecovery = carried
        }
        let mountGeneration = (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0
        if lastRawTimePosOwner != loadToken || lastRawTimePosMountGeneration != mountGeneration {
            resetRawPosition(owner: loadToken)
        }
    }

    private func prepareResumeSurfaceTransfer(engine: DeferredResumeSeekReconciliationPolicy.Engine, origin: Double) {
        pendingResumeSurfaceTransfer = DeferredResumeSeekReconciliationPolicy.surfaceTransfer(
            current: abandonedResumeRecovery, retiringOwner: coordinator.player?.activeLoadToken,
            context: resumeSurfaceContext(engine: engine), recoveryOriginSeconds: origin
        )
    }

    /// Transport recovery and saved progress have separate authority after an unavailable resume.
    private func recoveryResumeTarget(confirmedPositionOverride: Double? = nil) -> Double {
        if let confirmedPositionOverride, confirmedPositionOverride.isFinite, confirmedPositionOverride >= 0 {
            return confirmedPositionOverride   // proven premature EOF evidence, not the saved floor
        }
        if let failedResumeSeekRetry, failedResumeSeekRetry.owner == coordinator.player?.activeLoadToken {
            return failedResumeSeekRetry.target   // exact terminal resume intent, not an older saved floor
        }
        let owner = coordinator.player?.activeLoadToken ?? terminalRetiredAssetSanityOwner
        let target = RetryResumeTargetPolicy.target(
            isLive: isCurrentLiveStream, hasStartedPlaying: hasStartedPlaying, currentTimeSeconds: currentTime,
            activeRequestedResumeSeconds: resumeIsMidPlayRecovery ? resumeSeconds
                : (assetSanityAttempt.owner == owner ? assetSanityRequestedResume : nil),
            fallbackResumeSeconds: resumeSeconds ?? 0,
            persistenceFloorSeconds: DeferredResumeSeekReconciliationPolicy.recoveryEligibleFloor(
                currentFloor: suppressedResumeFloor, retirement: retiredResumePersistenceFloor,
                currentMedia: resumeMediaIdentity(for: owner)
            )
        )
        return DeferredResumeSeekReconciliationPolicy.recoveryOrigin(
            presentationSeconds: target, confirmedPositionSeconds: confirmedRawPosition(owner: owner),
            abandonment: abandonedResumeRecovery?.decision,
            abandonmentOwnerIsCurrent: abandonedResumeRecovery?.owner == owner
        )
    }

    /// The shared mid-play same-engine reload: replays the current mount at the live play head. Used by
    /// the stall ladder and by the buffered-retirement gate ahead of an AVPlayer-to-libmpv demote (B3).
    @discardableResult
    private func reloadAtPlayhead() -> Bool {
        let audioRecoveryOwner = coordinator.player?.activeLoadToken
        let recoveryToken = coordinator.player is AVPlayerEngineController
            ? coordinator.player?.activeLoadToken : nil
        let recoveryOrigin = recoveryResumeTarget()
        // A refused load leaves the old controller alive. Keep enough surface state to make that controller
        // authoritative again rather than exposing a permanent spinner over a still-playing mount.
        let previousResumeSeconds = resumeSeconds
        let previousResumeIsMidPlayRecovery = resumeIsMidPlayRecovery
        let previousAppliedResume = appliedResume
        let previousAppliedAutoTracks = appliedAutoTracks
        let previousAutoAddonSubTried = autoAddonSubTried
        let previousAddonSubsResolveTried = addonSubsResolveTried
        let previousUserPickedSubtitle = userPickedSubtitle
        let previousPendingSubtitleReapply = pendingSubtitleReapply
        let previousPendingAudioReapply = pendingAudioReapply
        let previousPendingLibmpvResumeSeek = pendingLibmpvResumeSeek
        let previousBuffering = buffering
        let previousHasStartedPlaying = hasStartedPlaying
        let previousFirstFrameRenderedAt = firstFrameRenderedAt
        let previousURL = curURL
        // Same-title automatic recovery must retain the viewer's explicit subtitle intent. libmpv creates a
        // fresh mount here (unlike AVPlayer's token reuse), so clearing this flag used to turn an explicit Off
        // or language selection back into the preference-derived automatic selection after every stall.
        let subtitleChoice = userPickedSubtitle ? captureSubtitleChoice() : nil
        let audioChoice = captureSelectedAudioChoice()
        resumeSeconds = recoveryOrigin
        resumeIsMidPlayRecovery = true   // the live play head of the stalled mount, not a stored offset
        appliedResume = false; appliedAutoTracks = false; autoAddonSubTried = false; addonSubsResolveTried = false
        if recoveryToken == nil {
            userPickedSubtitle = subtitleChoice != nil
        }
        pendingSubtitleReapply = subtitleChoice
        pendingAudioReapply = audioChoice
        // An ordinary reload must not inherit stale edges, but it must retain whether the rapid lane already
        // spent its one same-source reload so a fresh burst still escalates instead of looping.
        resetRapidBufferingRecovery(
            reason: "ordinary same-source reload",
            preservingProgressBudget: true,
            clearingSuppression: false
        )
        pendingLibmpvResumeSeek = nil   // reloading the same source at a fresh mount: drop any deferred resume seek
        buffering = true
        hasStartedPlaying = false
        // The stalled mount already had a first frame; this reload earns its own. Without clearing it,
        // elapsedSinceFirstFrame (the playback-diagnostics receipt) keeps measuring from the ORIGINAL,
        // now-stale first frame across the reload instead of the fresh one this recovery is about to render.
        // Mirrors iOS PlayerScreen.recoverFromStall.
        firstFrameRenderedAt = nil
        let mountPreviousURL = curURL
        let replacementURL = liveMountURL()
        prepareRawTorrentAfterLoopbackRebind(from: mountPreviousURL, to: replacementURL)
        curURL = replacementURL   // self-heal a drifted embedded-server port before replaying the mount
        let issuedToken = loadIntoPlayer(curURL ?? url, headers: curHeaders, live: isCurrentLiveStream,
                                         reusing: recoveryToken, resumeOrigin: recoveryOrigin,
                                         preservingAbandonedResume: true, audioRecoveryOwner: audioRecoveryOwner)
        guard issuedToken != nil else {
            // The old mount remains authoritative if the replacement was refused, including its external
            // subtitle rows. Restore every live-state bit changed above; dropping only the subtitle snapshot
            // left the old controller playing beneath a spinner with first-frame logic permanently disarmed.
            resumeSeconds = previousResumeSeconds
            resumeIsMidPlayRecovery = previousResumeIsMidPlayRecovery
            appliedResume = previousAppliedResume
            appliedAutoTracks = previousAppliedAutoTracks
            autoAddonSubTried = previousAutoAddonSubTried
            addonSubsResolveTried = previousAddonSubsResolveTried
            userPickedSubtitle = previousUserPickedSubtitle
            pendingSubtitleReapply = previousPendingSubtitleReapply
            pendingAudioReapply = previousPendingAudioReapply
            pendingLibmpvResumeSeek = previousPendingLibmpvResumeSeek
            buffering = previousBuffering
            hasStartedPlaying = previousHasStartedPlaying
            firstFrameRenderedAt = previousFirstFrameRenderedAt
            curURL = previousURL
            return false
        }
        // A newly accepted libmpv mount does not own external subtitle rows from the retired controller. Clear
        // bookkeeping only now, never before an accepted load, so a refused recovery cannot duplicate rows.
        if recoveryToken == nil { addedSubURLs = []; addedPooledIDs = [] }
        startLoadTimeout()
        return true
    }

    /// REQ-260721-78 option A (surface side): the ONE way this view publishes a terminal load
    /// failure. On a terminal native-HLS Dolby Vision failure the old code set `loadFailed` and left
    /// the AV controller live, so a delayed `preferredDisplayCriteria` completion could still switch
    /// the display mode, attach the item, and start playback BEHIND the terminal overlay. Retire the
    /// engine synchronously FIRST (stop() invalidates the load token, advances the item generation,
    /// cancels the native pre-attach task and criteria work, and tears down item/remux/observers),
    /// and only then publish: every completion minted before this moment fails the engine's
    /// ownership gate and is inert, while loadFile() rebuilds everything, so the overlay's Retry
    /// still works. Native engine only (see TerminalLoadFailurePolicy: libmpv's stop() destroys the
    /// core, which would turn Retry into a dead end, and libmpv parks no deferred display work).
    /// Idempotent: stop() and a repeated publication are both safe, so every terminal branch and a
    /// later dismissal can each call this. Same shape as the debrid-crash straddle root cause
    /// (stop-before-dismiss): engine down first, then the surface state change.
    private func presentTerminalLoadFailure() {
        RecentPlayback.shared.record(.failed, screen: progressUploadHoldToken)
        pendingAdvance?.debridRef?.nativeUsenetLease?.close()
        curDebridRef?.nativeUsenetLease?.close()
        cancelEmptySourceRecovery()
        buffering = false
        reconnecting = false
        TerminalLoadFailurePolicy.presentTerminal(
            retire: {
                guard TerminalLoadFailurePolicy.shouldRetireBeforePublish(
                    engineIsNative: coordinator.player is AVPlayerEngineController) else { return }
                if let owner = coordinator.player?.activeLoadToken, assetSanityAttempt.owner == owner {
                    abandonedResumeRecovery = DeferredResumeSeekReconciliationPolicy.afterAdmission(
                        current: abandonedResumeRecovery, retiringOwner: owner, acceptedOwner: owner,
                        preservingSourceChain: true, recoveryOriginSeconds: recoveryResumeTarget()
                    )
                    terminalRetiredAssetSanityOwner = owner
                }
                DiagnosticsLog.log("player", "terminal failure: retiring AVPlayer engine before the overlay (option A)")
                coordinator.player?.stop()
            },
            publish: { withAnimation { loadFailed = true } }
        )
    }

    /// The ordinary 30s start budget. Every caller uses this one except the post-demote mpv leg.
    private func startLoadTimeout() { startLoadTimeout(seconds: 30) }

    /// User transport alone owns this clock; a ready item's initial pause notification does not.
    private var playbackDeadlineNow: Double {
        playbackDeadlineClock.value(at: ProcessInfo.processInfo.systemUptime)
    }

    /// Transient engine pauses must not let the TV sleep during a handoff or buffering. Explicit
    /// viewer pauses and terminal failures do; late callbacks after disappearance cannot reacquire it.
    private func refreshPlaybackIdleTimer() {
        TVPlaybackIdleTimer.update(playbackIdleTimerOwner,
            preventIdle: !leftPlayback && !loadFailed && !playbackDeadlineClock.isPaused)
    }

    private func viewerPause(shareWithParty: Bool = false) {
        watchedDwell.reset()
        // Teardown can temporarily leave no controller; the replacement still owes this input.
        localNNTPStallRecovery.suspend()
        recoveryPauseIntent = true
        playbackDeadlineClock.setPaused(true, now: ProcessInfo.processInfo.systemUptime)
        refreshPlaybackIdleTimer()
        updateIncomingPauseIntent(true)
        coordinator.player?.pause()
        if shareWithParty { shareWatchPartyControl("pause", at: currentTime) }
    }

    private func viewerPlay(shareWithParty: Bool = false) {
        recoveryPauseIntent = false
        playbackDeadlineClock.setPaused(false, now: ProcessInfo.processInfo.systemUptime)
        refreshPlaybackIdleTimer()
        updateIncomingPauseIntent(false)
        coordinator.player?.play()
        if shareWithParty { shareWatchPartyControl("play", at: currentTime) }
    }

    private func updateIncomingPauseIntent(_ paused: Bool) {
        guard var intent = pendingTransportIntent,
              intent.episodeGeneration == episodeSwitchGeneration,
              intent.sourceGeneration == sourceSwitchGeneration else { return }
        intent.paused = paused
        pendingTransportIntent = intent
    }

    private func retryPlaybackByUser() {
        playbackDeadlineClock.setPaused(false, now: ProcessInfo.processInfo.systemUptime)
        if let target = failedEpisodeResolutionTarget {
            play(episode: target, origin: .retry)
            return
        }
        localNNTPStallRecovery = .init()
        localNNTPShortResume = nil
        let resumeRetry = failedResumeSeekRetry.flatMap {
            $0.owner == coordinator.player?.activeLoadToken ? $0 : nil
        }
        retryLoad()
        if let resumeRetry, let acceptedOwner = coordinator.player?.activeLoadToken,
           acceptedOwner != resumeRetry.owner {
            failedResumeSeekRetry = nil
            viewerPlay()   // release only the accepted replacement from terminal parking
            if resumeRetry.target <= 5 { armLocalNNTPShortResume(target: resumeRetry.target) }
        }
        refreshPlaybackIdleTimer()
    }

    private func viewerToggle() {
        if playbackDeadlineClock.isPaused { viewerPlay(shareWithParty: true) }
        else { viewerPause(shareWithParty: true) }
    }

    /// Keep the existing recovery budget, but do not spend it while the viewer chose to pause.
    private func waitForPlaybackTime(_ seconds: Double) async -> Bool {
        let deadline = playbackDeadlineNow + seconds
        while !Task.isCancelled {
            let remaining = deadline - playbackDeadlineNow
            if remaining <= 0, !playbackDeadlineClock.isPaused { return true }
            do {
                try await Task.sleep(for: .seconds(min(0.25, max(0.05, remaining))))
            } catch { return false }
        }
        return false
    }


    /// `seconds` is the ordinary 30s start budget for every caller except the post-demote mpv leg, which passes
    /// the shorter `avPostDemoteStartTimeoutSeconds` (W2-A item 3b). Everything else about the timer - the
    /// generation/token ownership guards and the handleStartTimeout ladder it falls into - is identical.
    private func startLoadTimeout(seconds: Double) {
        loadTimeout?.cancel()
        startRecoveryDeadline()   // first call arms the overall cap; later calls (hops) leave it running
        startAVStartWatchdog()    // AVPlayer-only fast fallback to libmpv when it mounts but never plays
        lastBufferedAtWatchdog = bufferedTime   // snapshot the buffered edge so the fire path can tell if bytes moved
        let capturedEpisodeGeneration = episodeSwitchGeneration
        let capturedSourceGeneration = sourceSwitchGeneration
        let capturedResumeGeneration = resumeRetryGeneration
        let capturedLoadToken = coordinator.player?.activeLoadToken
        loadTimeout = Task { @MainActor in
            guard await waitForPlaybackTime(seconds) else { return }
            // A cancelled watchdog (superseded by a hop / reload / new load) must NOT fire: Task.sleep throws
            // CancellationError on cancel and `try?` swallows it, so without this guard the cancelled timer runs
            // handleStartTimeout immediately, and each hop arms+cancels the next, cascading through every source
            // in milliseconds ("Tried N sources") over a source that was actually still loading.
            guard !Task.isCancelled, !hasStartedPlaying, !loadFailed,
                  ApplePlaybackStartPolicy.loadTimeoutOwnerIsCurrent(
                      capturedEpisodeGeneration: capturedEpisodeGeneration,
                      currentEpisodeGeneration: episodeSwitchGeneration,
                      capturedSourceGeneration: capturedSourceGeneration,
                      currentSourceGeneration: sourceSwitchGeneration,
                      capturedResumeGeneration: capturedResumeGeneration,
                      currentResumeGeneration: resumeRetryGeneration,
                      capturedLoadToken: capturedLoadToken,
                      currentLoadToken: coordinator.player?.activeLoadToken) else { return }
            handleStartTimeout()
        }
    }

    /// The 30s start-watchdog fired without playback beginning. Decide between EXTEND (bytes still
    /// arriving on a slow big source), WARM (a cold torrent), HONOR (retry an explicit pick in place), or
    /// HOP (the auto path), preserving every existing recovery path:
    ///  - A cold torrent still warms up (mpv never errors a peerless torrent).
    ///  - A big 4K first-buffer that is genuinely progressing (the demuxer-cache edge advanced since the
    ///    watchdog armed) EXTENDS instead of hopping, bounded by `maxBufferGraceExtensions` and the
    ///    overall recovery deadline, so a 4K remux on slow debrid isn't declared dead mid-fill.
    ///  - An EXPLICIT pick (a user-chosen source/quality) is retried IN PLACE, never silently swapped for
    ///    a different lower-quality source; once its grace is spent it surfaces a clear "not ready" error.
    ///  - Only the AUTO path (Watch Now / resume) hops to another source.
    private func handleStartTimeout() {
        let directFallbackDecision = TVDirectAVStartRecoveryPolicy.fallbackTimedOut(
            recoveryRecorded: directAVNoFrameRecovery != nil,
            sourceStillCurrent: directAVNoFrameRecovery?.url == (curURL ?? url)
                && directAVNoFrameRecovery?.episodeGeneration == episodeSwitchGeneration
                && directAVNoFrameRecovery?.sourceGeneration == sourceSwitchGeneration
                && directAVNoFrameRecovery?.resumeGeneration == resumeRetryGeneration
                && directAVNoFrameRecovery?.mpvLoadToken == coordinator.player?.activeLoadToken,
            fallbackIsLibMPV: !isAVPlayerActive,
            firstFrameRendered: hasStartedPlaying
        )
        if directFallbackDecision == .hop {
            let recovery = directAVNoFrameRecovery
            let attemptID = recovery?.attemptID ?? "none"
            directAVNoFrameRecovery = nil
            DiagnosticsLog.log(
                "playback",
                "source attempt route=libmpv-after-avplayer attempt=\(attemptID) outcome=no-first-frame"
            )
            // A fallback watchdog is still part of the viewer's original request. Preserve the
            // established explicit-pick and Continue Watching recovery contracts before an
            // automatic route spends the source-hop budget. In particular, Continue Watching
            // gets its one same-source re-resolution through `handleLoadFailure`.
            if recoverCurrentNativeDebridLink(reason: "direct AVPlayer and libmpv produced no frame") {
                return
            }
            if currentPickWasExplicit {
                loadErrorMsg = "This source didn't produce playable media. Choose another source."
                presentTerminalLoadFailure()
                return
            }
            if hopToNextSource(reason: "direct AVPlayer and libmpv produced no frame") { return }
            if loadErrorMsg.isEmpty { loadErrorMsg = "This source did not produce playable media." }
            presentTerminalLoadFailure()
            return
        }
        if isTorrentPlayback { warmUpTorrent(); return }   // a peerless torrent never errors; warm it up
        let avController = coordinator.player as? AVPlayerEngineController
        if ApplePlaybackStartPolicy.genericLoadTimeoutDefersToRemuxWatchdog(
            avPlayerActive: avController != nil,
            remuxPendingOrMounted: avController?.remuxStartupSignal.pendingOrMounted == true
        ) {
            DiagnosticsLog.log(
                "dv",
                "generic load timeout deferred to exact-owner progress-aware remux watchdog")
            return
        }
        // Bytes still arriving on a slow (typically 4K remux) first-buffer: extend rather than give up.
        if bufferGraceUsed < maxBufferGraceExtensions, bufferedTime > lastBufferedAtWatchdog + 0.25 {
            bufferGraceUsed += 1
            reconnecting = true
            buffering = true
            lastBufferedAtWatchdog = bufferedTime
            loadTimeout?.cancel()
            let capturedEpisodeGeneration = episodeSwitchGeneration
            let capturedSourceGeneration = sourceSwitchGeneration
            let capturedResumeGeneration = resumeRetryGeneration
            let capturedLoadToken = coordinator.player?.activeLoadToken
            loadTimeout = Task { @MainActor in
                guard await waitForPlaybackTime(20) else { return }
                guard !Task.isCancelled, !hasStartedPlaying, !loadFailed,
                      ApplePlaybackStartPolicy.loadTimeoutOwnerIsCurrent(
                          capturedEpisodeGeneration: capturedEpisodeGeneration,
                          currentEpisodeGeneration: episodeSwitchGeneration,
                          capturedSourceGeneration: capturedSourceGeneration,
                          currentSourceGeneration: sourceSwitchGeneration,
                          capturedResumeGeneration: capturedResumeGeneration,
                          currentResumeGeneration: resumeRetryGeneration,
                          capturedLoadToken: capturedLoadToken,
                          currentLoadToken: coordinator.player?.activeLoadToken) else { return }
                handleStartTimeout()
            }
            return
        }
        if retryBufferedInputIfNeeded(owner: coordinator.player?.activeLoadToken) { return }
        // AetherEngine never started this source: give the same source to libmpv before any retry or hop.
        if demoteAetherToMPV(reason: "start timeout") { return }
        // Honor an explicit user pick: retry the SAME source in place instead of hopping to a different,
        // possibly lower-quality, source. Once the grace is spent, surface a clear error, not a silent drop.
        if currentPickWasExplicit {
            if bufferGraceUsed < maxBufferGraceExtensions, BadSourceAutoRetrySetting.isEnabled() {
                bufferGraceUsed += 1
                reconnecting = true
                retryLoad(resetAutoRetries: false)
                return
            }
            reconnecting = false
            if loadErrorMsg.isEmpty { loadErrorMsg = "This source isn't ready (still downloading on your debrid, or slow). Choose another source." }
            presentTerminalLoadFailure()
            return
        }
        // Auto path (Watch Now / resume): hop to the next-best untried source (quality-drop-capped inside).
        if hopToNextSource(reason: "load timeout") { return }
        if loadErrorMsg.isEmpty { loadErrorMsg = "Timed out, the source never started." }
        presentTerminalLoadFailure()
    }

    /// Demote the active AVFoundation engine to libmpv IN PLACE (the #76 fallback). Tears the AVPlayer
    /// engine down NOW (cancels its periodic time observer + KVO) before flipping `avEngineFailed`, so no
    /// stray timePos tick can land in the surface-swap window and set hasStartedPlaying (which would
    /// suppress a later genuine libmpv failure). SwiftUI's dismantleUIView also calls stop(); it is
    /// idempotent, so the double-stop is safe. Returns true when it actually demoted (caller should bail),
    /// false when AVPlayer is not the active engine and the caller should run its normal failure path.
    @discardableResult
    private func demoteAVPlayerToMPV() -> Bool {
        // Consume the one-shot dead-input evidence FIRST, before the guard: a refused demote must not leave a
        // stale true behind for the next one. See `demoteFollowedDeadInput`.
        let followedDeadInput = demoteFollowedDeadInput
        demoteFollowedDeadInput = false
        guard useAVPlayerEngine,
              let retiringAVPlayer = coordinator.player as? AVPlayerEngineController else { return false }
        if let owner = retiringAVPlayer.activeLoadToken { adoptResumeSurfaceIfCurrent(loadToken: owner) }
        let desiredPaused = playbackDeadlineClock.isPaused
        captureRecoverySelections()
        queueIncomingTransportIntent(paused: desiredPaused)
        resetRapidBufferingRecovery(reason: "engine demote")
        resumeRetryGeneration &+= 1
        let reissueEpisodeGeneration = episodeSwitchGeneration
        let reissueSourceGeneration = sourceSwitchGeneration
        let reissueMediaGeneration = resumeRetryGeneration
        if let owner = retiringAVPlayer.activeLoadToken {
            engineSurfaceTransfer = .init(retiringOwner: owner, context: resumeSurfaceContext(engine: .libmpv))
        }
        if !hasStartedPlaying {
            directAVNoFrameRecovery = DirectAVNoFrameRecovery(
                url: curURL ?? url,
                episodeGeneration: episodeSwitchGeneration,
                sourceGeneration: sourceSwitchGeneration,
                resumeGeneration: resumeRetryGeneration,
                attemptID: UUID().uuidString,
                mpvLoadToken: nil
            )
        }
        let fallbackAttemptID = directAVNoFrameRecovery?.attemptID ?? UUID().uuidString
        let followedDirectNoFrame = directAVNoFrameRecovery != nil
        avStartWatchdog?.cancel(); avStartWatchdog = nil
        loadTimeout?.cancel(); loadTimeout = nil
        libmpvResumeWatchdog?.cancel(); libmpvResumeWatchdog = nil   // fresh mount incoming: retire any deferred-resume safety net
        clearPostFrameResumeSeekWatchdog()
        let engineRequestedResume =
            retiringAVPlayer.pendingRequestedSourcePositionSeconds.map { local in
                retiringAVPlayer.multipartPlayback?.position(local) ?? local
            }
        // Real DV-profile evidence from the outgoing AVPlayer's own remux parse (#148), captured for the
        // SAME reason as engineRequestedResume above: stop() below tears the remux session down, so this
        // MUST read before it. Feeds the fresh mpv mount's pre-probe colour fallback via the Coordinator
        // (MPVMetalPlayerView.makeController copies it onto the new controller). Mirrors iOS PlayerScreen.
        coordinator.dolbyVisionFallbackInfo =
            retiringAVPlayer.dolbyVisionFallbackInfo
        // Engine of origin for the 2s post-switch grace (W2-A item 3a). Captured BEFORE stop(), which clears the
        // engine's active token: this is the exact load whose queued .failed the grace exists to swallow.
        demotedEngineLoadToken = retiringAVPlayer.activeLoadToken
        // Always-on [dv] breadcrumb: the demotion edge, recorded in the exportable log (the VXProbe lines
        // around it are gated off in user builds). After this line the session is libmpv = HDR10 tone-map
        // + decoded multichannel PCM; true DV/Atmos for this play is over.
        DiagnosticsLog.log("playback", "fallback attempt=\(fallbackAttemptID) stage=av-retire route=avplayer")
        invalidateNextEpisodePreparation(reason: "AV-to-mpv handoff")
        engineSwitchedAt = Date()   // grace window swallows a stale KVO .failed from the outgoing AV engine
        // SILENT demote. Flipping `avEngineFailed` re-renders `playerSurface` to the mpv surface on the SAME
        // view, which re-loads the SAME stream URL (initialPlayback.url) on libmpv. It does NOT increment
        // `sourceHops` and never calls `hopToNextSource`, so this is not a failover attempt and the
        // "Source failed, trying another (N/4)" banner (gated on `sourceHops > 0`) never shows. libmpv just
        // tone-maps a DV link to HDR10, an acceptable fallback, so no toast is surfaced.
        // Re-arm the load state + start watchdog for the libmpv re-load. Without this the mpv re-open after the
        // AVPlayer->mpv demote runs with NO start watchdog, so a stalled mpv re-open never fails over or surfaces
        // an error (mirrors iOS PlayerScreen.demoteAVPlayerToMPV).
        // Capture recovery authority BEFORE stop clears the retiring token. A deliberate seek retires the
        // abandonment in its input handler; an engine's old automatic resume transaction cannot revive it.
        let reconcileResume: Double?
        if let engineRequestedResume, abandonedResumeRecovery?.owner != retiringAVPlayer.activeLoadToken {
            if retiredResumePersistenceFloor == nil { suppressedResumeFloor = nil }
            reconcileResume = engineRequestedResume
        } else {
            reconcileResume = recoveryResumeTarget()
        }
        prepareResumeSurfaceTransfer(engine: .libmpv, origin: reconcileResume ?? 0)
        let quiescence = retiringAVPlayer.stopForMPVFallback()
        clearCachedAudioOutputTruth()
        // Same provenance question switchStream asks, captured before the flags below clear the answer: a
        // mid-play demote carries the live play head, a pre-start one carries the stored offset unchanged.
        // `engineRequestedResume` is deliberately NOT part of that answer, even though the VALUE selection
        // above prefers it: pre-first-sample the intent's sourceSeconds IS the stored library offset (the
        // engine reports the remux timeline origin, AVPlayerEngine.swift), and an intent survives an
        // intent-bearing remount (HDR fallback, audio replacement). Counting it here would stamp a fresh
        // Continue-Watching launch's STORED offset as a live play head on a pre-start demote, and maybeResume
        // would then bypass its near-end guard and auto-resume a fresh play straight into the credits.
        let carriedPlayHead = hasStartedPlaying || resumeIsMidPlayRecovery
        hasStartedPlaying = false; buffering = true; appliedVolume = false; appliedSize = false; appliedResume = false; loadErrorMsg = ""
        // The outgoing AVPlayer mount already had a first frame (or never got one); either way this fresh
        // mpv mount earns its own. Without clearing it, elapsedSinceFirstFrame keeps measuring from the
        // OUTGOING engine's stale timestamp instead of the incoming mpv leg's. Mirrors iOS PlayerScreen.
        firstFrameRenderedAt = nil
        invalidateSubtitlePresentationForReplacement()
        subtitleLoadingURL = nil   // self-heal: an in-flight subtitle load died with the AVPlayer engine; a stranded latch would gate every later pick
        inFlightSeekTarget = nil   // any seek in flight died with the AVPlayer engine; mpv's fresh ticks are authoritative
        pendingLibmpvResumeSeek = nil   // fresh mpv mount: any deferred resume seek from the outgoing engine is stale
        // Carry the live position into the mpv re-load UNCONDITIONALLY (maybeResume reads resumeSeconds once
        // duration lands; appliedResume was re-armed above). Pre-start this is an exact no-op (reconcileResume
        // IS resumeSeconds). It matters for the MID-PLAY demotes (the audio-over-black watchdog, a mid-play
        // .failed) on the LAUNCH url: the curURL!=url branch below never runs there, so without this the mpv
        // re-open would rewind to the original launch offset instead of where the failure struck.
        resumeSeconds = reconcileResume
        resumeIsMidPlayRecovery = carriedPlayHead
        let handoff = AVToMPVHandoff(
            url: curURL ?? url,
            episodeGeneration: reissueEpisodeGeneration,
            sourceGeneration: reissueSourceGeneration,
            resumeGeneration: reissueMediaGeneration,
            attemptID: fallbackAttemptID
        )
        avToMPVHandoff = handoff
        avToMPVHandoffTask?.cancel()
        avToMPVHandoffTask = Task { @MainActor in
            let quiescent = await quiescence.wait(timeout: .seconds(2))
            guard !Task.isCancelled,
                  !leftPlayback,
                  avToMPVHandoff == handoff,
                  handoff.episodeGeneration == episodeSwitchGeneration,
                  handoff.sourceGeneration == sourceSwitchGeneration,
                  handoff.resumeGeneration == resumeRetryGeneration,
                  handoff.url == (curURL ?? url) else { return }
            guard VortXRemuxHandoffPolicy.canMountMPV(
                routeStillCurrent: true,
                producerQuiescent: quiescent
            ) else {
                avToMPVHandoff = nil
                avToMPVHandoffBlocked = true
                directAVNoFrameRecovery = nil
                loadErrorMsg = "Playback cleanup did not complete. Try another source."
                DiagnosticsLog.log("playback", "fallback attempt=\(handoff.attemptID) stage=teardown outcome=timeout")
                presentTerminalLoadFailure()
                return
            }
            bufferGraceUsed = 0; lastBufferedAtWatchdog = -1; bufferedTime = 0
            avToMPVHandoff = nil
            RecentPlayback.shared.record(.load, screen: progressUploadHoldToken)
            avEngineFailed = true
            engineSwitchedAt = Date()
            DiagnosticsLog.log("playback", "fallback attempt=\(handoff.attemptID) stage=teardown outcome=ack next=mpv-mount")
            let mounted = await awaitReplacementMPVMount(for: handoff)
            guard !Task.isCancelled,
                  !leftPlayback,
                  avToMPVHandoff == nil,
                  !avToMPVHandoffBlocked,
                  handoff.episodeGeneration == episodeSwitchGeneration,
                  handoff.sourceGeneration == sourceSwitchGeneration,
                  handoff.resumeGeneration == resumeRetryGeneration,
                  handoff.url == (curURL ?? url),
                  let mounted,
                  coordinator.player === mounted.controller else { return }
            let mpv = mounted.controller
            let mpvToken = mounted.token
            guard mpv.activeLoadToken == mpvToken else {
                avToMPVHandoffBlocked = true
                loadErrorMsg = "The replacement player did not start."
                presentTerminalLoadFailure()
                return
            }
            adoptResumeSurfaceIfCurrent(loadToken: mpvToken)
            // Read the current selection at the admitted continuation, not when teardown began; a speed
            // change during the AV handoff must win and a failed/superseded mount must remain inert.
            mpv.setSpeed(playSpeed)
            if let recovery = directAVNoFrameRecovery,
               recovery.url == handoff.url,
               recovery.episodeGeneration == handoff.episodeGeneration,
               recovery.sourceGeneration == handoff.sourceGeneration,
               recovery.resumeGeneration == handoff.resumeGeneration {
                directAVNoFrameRecovery = DirectAVNoFrameRecovery(
                    url: recovery.url,
                    episodeGeneration: recovery.episodeGeneration,
                    sourceGeneration: recovery.sourceGeneration,
                    resumeGeneration: recovery.resumeGeneration,
                    attemptID: recovery.attemptID,
                    mpvLoadToken: mpvToken)
            }
            if followedDeadInput {
                startLoadTimeout(seconds: avPostDemoteStartTimeoutSeconds)
            } else if followedDirectNoFrame {
                startLoadTimeout(seconds: directAVFallbackMPVStartTimeoutSeconds)
            } else {
                startLoadTimeout()
            }
            DiagnosticsLog.log("playback", "fallback attempt=\(handoff.attemptID) stage=mpv-load outcome=issued")
        }
        return true
    }

    /// SwiftUI construction has no synchronous completion callback. Poll the actual coordinator identity for a
    /// bounded interval instead of assuming a display-frame delay is a mount receipt.
    private func awaitReplacementMPVMount(
        for handoff: AVToMPVHandoff
    ) async -> (controller: MPVMetalViewController, token: PlayerLoadToken)? {
        let deadline = ContinuousClock.now + .seconds(2)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            guard !leftPlayback,
                  avToMPVHandoff == nil,
                  !avToMPVHandoffBlocked,
                  handoff.episodeGeneration == episodeSwitchGeneration,
                  handoff.sourceGeneration == sourceSwitchGeneration,
                  handoff.resumeGeneration == resumeRetryGeneration,
                  handoff.url == (curURL ?? url) else { return nil }
            if let controller = coordinator.player as? MPVMetalViewController,
               let token = controller.activeLoadToken {
                return (controller, token)
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        avToMPVHandoffBlocked = true
        loadErrorMsg = "The replacement player did not start."
        presentTerminalLoadFailure()
        return nil
    }

    /// Retire every AV remux producer before the Aether surface can open the same source.
    /// Uses the same bounded receipt and black-surface barrier as the existing MPV handoff.
    private func switchAVPlayerToAether() {
        #if VORTX_AETHER_ENGINE
        guard aetherEngineSwitchReady,
              let retiring = coordinator.player as? AVPlayerEngineController,
              let retiringOwner = retiring.activeLoadToken else { return }
        adoptResumeSurfaceIfCurrent(loadToken: retiringOwner)
        captureRecoverySelections()
        queueIncomingTransportIntent(paused: playbackDeadlineClock.isPaused)
        let carriedPlayHead = hasStartedPlaying || resumeIsMidPlayRecovery
        resetRapidBufferingRecovery(reason: "AV-to-Aether handoff")
        resumeRetryGeneration &+= 1
        let handoff = AVToMPVHandoff(
            url: curURL ?? url,
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration,
            resumeGeneration: resumeRetryGeneration,
            attemptID: UUID().uuidString
        )
        let resume = recoveryResumeTarget()
        engineSurfaceTransfer = .init(retiringOwner: retiringOwner, context: resumeSurfaceContext(engine: .libmpv))
        prepareResumeSurfaceTransfer(engine: .libmpv, origin: resume)
        demotedEngineLoadToken = retiringOwner
        invalidateNextEpisodePreparation(reason: "AV-to-Aether handoff")
        directAVNoFrameRecovery = nil
        avStartWatchdog?.cancel(); avStartWatchdog = nil
        loadTimeout?.cancel(); loadTimeout = nil
        libmpvResumeWatchdog?.cancel(); libmpvResumeWatchdog = nil
        clearPostFrameResumeSeekWatchdog()
        let quiescence = retiring.stopForMPVFallback()
        clearCachedAudioOutputTruth()
        avToMPVHandoff = handoff
        avToMPVHandoffTask?.cancel()
        avToMPVHandoffTask = Task { @MainActor in
            let quiescent = await quiescence.wait(timeout: .seconds(2))
            guard !Task.isCancelled, pendingAdvance == nil, supersededAdvance == nil, !hasUncommittedIssuedMedia, !leftPlayback,
                  avToMPVHandoff == handoff,
                  handoff.episodeGeneration == episodeSwitchGeneration,
                  handoff.sourceGeneration == sourceSwitchGeneration,
                  handoff.resumeGeneration == resumeRetryGeneration,
                  handoff.url == (curURL ?? url) else { return }
            guard VortXRemuxHandoffPolicy.canMountMPV(routeStillCurrent: true, producerQuiescent: quiescent),
                  canUseAetherEngine, !nativeDebridFreshLinkRecovery.freshLinkInFlight,
                  !reconnecting, autoRetryTask == nil else {
                avToMPVHandoff = nil
                avToMPVHandoffBlocked = true
                loadErrorMsg = "Playback could not switch safely. Try another source."
                presentTerminalLoadFailure()
                return
            }
            // Supply the active source and origin before releasing the black-surface barrier.
            engineSurfaceURLOverride = handoff.url
            engineSurfaceHeadersOverride = curHeaders
            engineSurfaceUsesActiveTuple = true
            avSurfaceResumeOrigin = resume
            appliedSize = false; appliedVolume = false; appliedAutoTracks = false; appliedResume = false
            resumeSeconds = resume
            resumeIsMidPlayRecovery = carriedPlayHead
            inFlightSeekTarget = nil
            addedSubURLs = []; addedPooledIDs = []
            invalidateSubtitlePresentationForReplacement()
            subtitleLoadingURL = nil
            hasStartedPlaying = false; buffering = true; loadErrorMsg = ""
            firstFrameRenderedAt = nil; pendingLibmpvResumeSeek = nil
            bufferGraceUsed = 0; lastBufferedAtWatchdog = -1; bufferedTime = 0
            engineSwitchedAt = Date()
            RecentPlayback.shared.record(.load, screen: progressUploadHoldToken)
            aetherLatch = true
            aetherEngineFailed = false
            engineLatch = false
            manualEngineAVPlayer = nil
            avEngineFailed = false
            avToMPVHandoff = nil
            let mounted = await awaitReplacementAetherMount(for: handoff)
            guard !Task.isCancelled, pendingAdvance == nil, supersededAdvance == nil, !hasUncommittedIssuedMedia, !leftPlayback, useAetherEngine,
                  avToMPVHandoff == nil, !avToMPVHandoffBlocked,
                  handoff.episodeGeneration == episodeSwitchGeneration,
                  handoff.sourceGeneration == sourceSwitchGeneration,
                  handoff.resumeGeneration == resumeRetryGeneration,
                  handoff.url == (curURL ?? url),
                  let mounted, coordinator.player === mounted.controller,
                  mounted.controller.activeLoadToken == mounted.token,
                  mounted.token != retiringOwner else { return }
            adoptResumeSurfaceIfCurrent(loadToken: mounted.token)
            mounted.controller.setSpeed(playSpeed)
            startLoadTimeout()
            // Aether consumes the captured origin at mount; no duplicate post-mount seek.
        }
        #endif
    }

    #if VORTX_AETHER_ENGINE
    private func awaitReplacementAetherMount(
        for handoff: AVToMPVHandoff
    ) async -> (controller: AetherEngineController, token: PlayerLoadToken)? {
        let deadline = ContinuousClock.now + .seconds(2)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            guard !leftPlayback, pendingAdvance == nil, supersededAdvance == nil, !hasUncommittedIssuedMedia, useAetherEngine,
                  avToMPVHandoff == nil, !avToMPVHandoffBlocked,
                  handoff.episodeGeneration == episodeSwitchGeneration,
                  handoff.sourceGeneration == sourceSwitchGeneration,
                  handoff.resumeGeneration == resumeRetryGeneration,
                  handoff.url == (curURL ?? url) else { return nil }
            if let controller = coordinator.player as? AetherEngineController,
               let token = controller.activeLoadToken {
                return (controller, token)
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        // Cancellation can end the polling loop during its sleep. A stale task
        // must not publish a timeout into a newer source, route or exited player.
        guard !Task.isCancelled, pendingAdvance == nil, supersededAdvance == nil, !hasUncommittedIssuedMedia, !leftPlayback, useAetherEngine,
              avToMPVHandoff == nil, !avToMPVHandoffBlocked,
              handoff.episodeGeneration == episodeSwitchGeneration,
              handoff.sourceGeneration == sourceSwitchGeneration,
              handoff.resumeGeneration == resumeRetryGeneration,
              handoff.url == (curURL ?? url) else { return nil }
        avToMPVHandoffBlocked = true
        loadErrorMsg = "The replacement player did not start."
        presentTerminalLoadFailure()
        return nil
    }
    #endif

    /// User-invoked mid-title engine swap entry point. When the active native-debrid mount is reconnecting, a
    /// fresh provider URL is acquired before either surface is constructed. Healthy switches retain their
    /// current URL and never make a provider request.
    private func switchPlayerEngine(toAVPlayer: Bool, toAether: Bool = false) {
        guard avToMPVHandoff == nil, !avToMPVHandoffBlocked else {
            withAnimation { showOptions = false }; return
        }
        if toAether {
            if isAetherEngineActive { withAnimation { showOptions = false }; return }
            guard !toAVPlayer, aetherEngineSwitchReady else { withAnimation { showOptions = false }; return }
        }
        if toAVPlayer, !canUseAVPlayerEngine {
            showEngineNote("This source can only play on the built-in (libmpv) engine.")
            withAnimation { showOptions = false }; return
        }
        if nativeDebridFreshLinkRecovery.freshLinkInFlight {
            _ = nativeDebridFreshLinkRecovery.joinEngineSwitch(toAVPlayer)
            DiagnosticsLog.log("player", "user engine switch joined native-debrid fresh-link recovery")
            withAnimation { showOptions = false }
            return
        }
        guard toAether || toAVPlayer != isAVPlayerActive || isAetherEngineActive else {
            withAnimation { showOptions = false }; return
        }
        if let owner = coordinator.player?.activeLoadToken { adoptResumeSurfaceIfCurrent(loadToken: owner) }
        let needsFreshNativeDebridLink = reconnecting || autoRetryTask != nil
        if needsFreshNativeDebridLink,
           recoverCurrentNativeDebridLink(reason: "engine switch", requestedEngine: toAVPlayer) {
            withAnimation { showOptions = false }
            return
        }
        performPlayerEngineSwitch(toAVPlayer: toAVPlayer, toAether: toAether)
    }

    /// User-invoked mid-title engine swap (P3, #76). Generalizes `demoteAVPlayerToMPV` into a bidirectional,
    /// user-driven switch: tears the live engine down synchronously (straddle invariant) BEFORE flipping the
    /// manual override so `playerSurface` re-renders the other engine on the SAME view, carries the live
    /// position, and re-arms the one-shot latches so tracks / size / resume re-apply on the fresh mount. Speed
    /// and subtitle sync are re-applied once the new engine's controller mounts. Track choices re-derive from
    /// `TrackPreferences` via the automatic trackList -> `TrackSelector` flow (engine id spaces differ by
    /// design; matching is by lang/title). No-op when already on the requested engine.
    private func performPlayerEngineSwitch(
        toAVPlayer: Bool,
        preservingNativeDebridRecoveryGeneration: Bool = false,
        toAether: Bool = false
    ) {
        guard avToMPVHandoff == nil, !avToMPVHandoffBlocked else {
            withAnimation { showOptions = false }; return
        }
        if toAether {
            if isAetherEngineActive { withAnimation { showOptions = false }; return }
            guard !toAVPlayer, aetherEngineSwitchReady else { withAnimation { showOptions = false }; return }
        }
        guard toAether || toAVPlayer != isAVPlayerActive || isAetherEngineActive else {
            withAnimation { showOptions = false }; return
        }
        if let owner = coordinator.player?.activeLoadToken { adoptResumeSurfaceIfCurrent(loadToken: owner) }
        if !toAVPlayer, !toAether, isAetherEngineActive {
            _ = demoteAetherToMPV(reason: "viewer picked VortX Player", notify: false)
            withAnimation { showOptions = false }
            return
        }
        if toAether, coordinator.player is AVPlayerEngineController {
            switchAVPlayerToAether()
            withAnimation { showOptions = false }
            return
        }
        if !toAVPlayer, !toAether, coordinator.player is AVPlayerEngineController {
            _ = demoteAVPlayerToMPV()
            withAnimation { showOptions = false }
            return
        }
        // Re-validate against the ACTIVE source before committing: the picker row is gated by
        // canUseAVPlayerEngine, but stand down defensively if the active stream can't play on AVPlayer (a
        // non-DV MKV, or a mid-session switch to a torrent) so we never feed a dead URL into AVPlayer.
        if toAVPlayer, !canUseAVPlayerEngine {
            showEngineNote("This source can only play on the built-in (libmpv) engine.")
            withAnimation { showOptions = false }; return
        }
        resetRapidBufferingRecovery(reason: "user engine switch")
        let desiredPaused = playbackDeadlineClock.isPaused
        captureRecoverySelections()
        queueIncomingTransportIntent(paused: desiredPaused)
        DiagnosticsLog.log("player", "user engine switch -> \(toAether ? "AetherEngine" : (toAVPlayer ? "AVPlayer" : "libmpv")) (mid-title, carry position)")
        if !preservingNativeDebridRecoveryGeneration {
            resumeRetryGeneration &+= 1
        }
        let reissueEpisodeGeneration = episodeSwitchGeneration
        let reissueSourceGeneration = sourceSwitchGeneration
        let reissueMediaGeneration = resumeRetryGeneration
        let reissuePendingVideoID = pendingAdvance?.meta.videoId
        if let retiringOwner = coordinator.player?.activeLoadToken {
            engineSurfaceTransfer = .init(retiringOwner: retiringOwner,
                context: resumeSurfaceContext(engine: toAVPlayer ? .avPlayer : .libmpv))
        }
        avStartWatchdog?.cancel(); avStartWatchdog = nil
        libmpvResumeWatchdog?.cancel(); libmpvResumeWatchdog = nil   // fresh mount incoming: retire any deferred-resume safety net
        clearPostFrameResumeSeekWatchdog()
        // The saved floor continues protecting persistence, but an abandoned automatic seek is not an
        // eligible playback destination for this same-source surface replacement.
        let reconcileResume: Double? = recoveryResumeTarget()
        // Provenance of that value, captured before the reset below clears `hasStartedPlaying` (see switchStream).
        let carriedPlayHead = hasStartedPlaying || resumeIsMidPlayRecovery
        // Engine of origin for the grace window below (W2-A item 3a). Captured before stop() clears it, and for
        // WHICHEVER engine is outgoing here: leaving a stale token from an earlier demote in place would make the
        // grace treat this switch's own stale error as "from the incoming engine" and stop swallowing it.
        demotedEngineLoadToken = coordinator.player?.activeLoadToken
        prepareResumeSurfaceTransfer(engine: toAVPlayer ? .avPlayer : .libmpv, origin: reconcileResume ?? 0)
        coordinator.player?.stop()          // straddle invariant: old engine fully down before the surface swap
        nextVideo.didLoad(nil)
        finalTransportFallback.clear()
        clearCachedAudioOutputTruth()
        engineSurfaceURLOverride = curURL ?? url
        engineSurfaceHeadersOverride = curHeaders
        engineSurfaceUsesActiveTuple = true
        avSurfaceResumeOrigin = reconcileResume
        RecentPlayback.shared.record(.load, screen: progressUploadHoldToken)
        aetherLatch = toAether
        if toAether {
            aetherEngineFailed = false
            // An Aether failure must uncover libmpv, not the outgoing AV route.
            engineLatch = false
        }
        manualEngineAVPlayer = toAether ? nil : toAVPlayer
        avEngineFailed = false              // a manual pick gets a fresh chance even after a prior demote
        engineSwitchedAt = Date()           // grace window swallows a stale event from the outgoing engine
        hasStartedPlaying = false; buffering = true; appliedVolume = false; appliedSize = false; appliedResume = false
        appliedAutoTracks = false; loadErrorMsg = ""
        // Mirrors demoteAVPlayerToMPV: the outgoing engine's first frame belongs to a mount this session is
        // leaving, so elapsedSinceFirstFrame must not keep measuring from it once the new engine mounts.
        firstFrameRenderedAt = nil
        invalidateSubtitlePresentationForReplacement()
        subtitleLoadingURL = nil   // self-heal: an in-flight subtitle load died with the old engine; a stranded latch would gate every later pick
        // The new engine loads no external subtitles yet: drop the added-set tracking so the picker is honest
        // and the subtitle reapply can re-add cleanly.
        addedSubURLs = []; addedPooledIDs = []
        inFlightSeekTarget = nil
        pendingLibmpvResumeSeek = nil   // fresh mount on the new engine: drop any deferred resume seek from the old one
        resumeSeconds = reconcileResume
        resumeIsMidPlayRecovery = carriedPlayHead
        startLoadTimeout()
        if toAVPlayer { startAVStartWatchdog() }   // arm the AV no-frame demote on the new mount
        // Ordinary replacements already mount the active tuple. Only a pending episode needs an explicit
        // issued load to rebind its pending-token transaction to the newly constructed controller.
        if let cu = curURL, pendingAdvance?.issued == true {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                guard (toAether ? useAetherEngine : (!useAetherEngine && manualEngineAVPlayer == toAVPlayer)), !Task.isCancelled, curURL == cu,
                      reissueEpisodeGeneration == episodeSwitchGeneration,
                      reissueSourceGeneration == sourceSwitchGeneration,
                      reissueMediaGeneration == resumeRetryGeneration,
                      reissuePendingVideoID == pendingAdvance?.meta.videoId else { return }
                appliedResume = false; pendingLibmpvResumeSeek = nil
                loadIntoPlayer(cu, headers: curHeaders, live: curIsLive,
                               resumeOrigin: reconcileResume, preservingAbandonedResume: true)
            }
        }
        // Re-apply speed once the new engine's controller is mounted (next render).
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            guard (toAether ? useAetherEngine : (!useAetherEngine && manualEngineAVPlayer == toAVPlayer)), !Task.isCancelled,
                  reissueEpisodeGeneration == episodeSwitchGeneration,
                  reissueSourceGeneration == sourceSwitchGeneration,
                  reissueMediaGeneration == resumeRetryGeneration,
                  reissuePendingVideoID == pendingAdvance?.meta.videoId else { return }
            if abs(playSpeed - 1.0) > 0.01 { coordinator.player?.setSpeed(playSpeed) }
        }
        withAnimation { showOptions = false }
    }

    /// AetherEngine could not open or keep playing this source: replay the SAME source on libmpv in place,
    /// carrying the position, instead of hopping to another source. One way for the rest of this playback,
    /// like the AVPlayer demote, so a failure cannot bounce between engines. Mirrors
    /// `performPlayerEngineSwitch(toAVPlayer: false)`: the old engine is fully down before the surface swaps,
    /// and the one-shot latches, watchdog and speed re-arm for the fresh libmpv mount. Returns false when
    /// AetherEngine is not the mounted engine, so the caller runs its ordinary failure path.
    @discardableResult
    private func demoteAetherToMPV(reason: String, notify: Bool = true) -> Bool {
        #if VORTX_AETHER_ENGINE
        guard coordinator.player is AetherEngineController, !aetherEngineFailed else { return false }
        if let owner = coordinator.player?.activeLoadToken { adoptResumeSurfaceIfCurrent(loadToken: owner) }
        resetRapidBufferingRecovery(reason: "AetherEngine fallback")
        let desiredPaused = playbackDeadlineClock.isPaused
        captureRecoverySelections()
        queueIncomingTransportIntent(paused: desiredPaused)
        DiagnosticsLog.log("player", "AetherEngine fallback -> libmpv (same source, carry position) class=\(safeFailureClass(reason))")
        resumeRetryGeneration &+= 1
        let reissueEpisodeGeneration = episodeSwitchGeneration
        let reissueSourceGeneration = sourceSwitchGeneration
        let reissueMediaGeneration = resumeRetryGeneration
        let reissuePendingVideoID = pendingAdvance?.meta.videoId
        if let retiringOwner = coordinator.player?.activeLoadToken {
            engineSurfaceTransfer = .init(retiringOwner: retiringOwner, context: resumeSurfaceContext(engine: .libmpv))
        }
        libmpvResumeWatchdog?.cancel(); libmpvResumeWatchdog = nil
        clearPostFrameResumeSeekWatchdog()
        let reconcileResume: Double? = recoveryResumeTarget()
        let carriedPlayHead = hasStartedPlaying || resumeIsMidPlayRecovery
        demotedEngineLoadToken = coordinator.player?.activeLoadToken
        prepareResumeSurfaceTransfer(engine: .libmpv, origin: reconcileResume ?? 0)
        coordinator.player?.stop()          // straddle invariant: old engine fully down before the surface swap
        nextVideo.didLoad(nil)
        finalTransportFallback.clear()
        clearCachedAudioOutputTruth()
        engineSurfaceURLOverride = curURL ?? url
        engineSurfaceHeadersOverride = curHeaders
        engineSurfaceUsesActiveTuple = true
        avSurfaceResumeOrigin = reconcileResume
        RecentPlayback.shared.record(.load, screen: progressUploadHoldToken)
        aetherEngineFailed = true           // useAetherEngine now reads false: playerSurface mounts libmpv
        engineSwitchedAt = Date()           // grace window swallows a stale event from the outgoing engine
        hasStartedPlaying = false; buffering = true; appliedVolume = false; appliedSize = false; appliedResume = false
        appliedAutoTracks = false; loadErrorMsg = ""
        firstFrameRenderedAt = nil
        invalidateSubtitlePresentationForReplacement()
        subtitleLoadingURL = nil
        addedSubURLs = []; addedPooledIDs = []
        inFlightSeekTarget = nil
        pendingLibmpvResumeSeek = nil
        resumeSeconds = reconcileResume
        resumeIsMidPlayRecovery = carriedPlayHead
        startLoadTimeout()
        if notify {
            showEngineNote(String(localized: "AetherEngine couldn't play this source, so VortX Player took over."))
        }
        // A pending episode needs an explicit issued load to rebind its pending-token transaction to the new
        // controller; ordinary replacements already mount the active tuple.
        if let cu = curURL, pendingAdvance?.issued == true {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                guard aetherEngineFailed, !Task.isCancelled, curURL == cu,
                      reissueEpisodeGeneration == episodeSwitchGeneration,
                      reissueSourceGeneration == sourceSwitchGeneration,
                      reissueMediaGeneration == resumeRetryGeneration,
                      reissuePendingVideoID == pendingAdvance?.meta.videoId else { return }
                appliedResume = false; pendingLibmpvResumeSeek = nil
                loadIntoPlayer(cu, headers: curHeaders, live: curIsLive,
                               resumeOrigin: reconcileResume, preservingAbandonedResume: true)
            }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            guard aetherEngineFailed, !Task.isCancelled,
                  reissueEpisodeGeneration == episodeSwitchGeneration,
                  reissueSourceGeneration == sourceSwitchGeneration,
                  reissueMediaGeneration == resumeRetryGeneration,
                  reissuePendingVideoID == pendingAdvance?.meta.videoId else { return }
            if abs(playSpeed - 1.0) > 0.01 { coordinator.player?.setSpeed(playSpeed) }
        }
        return true
        #else
        return false
        #endif
    }

    /// Show a brief player toast and auto-clear it. Used to surface the AVPlayer->libmpv fallback reason.
    private func showEngineNote(_ text: String) {
        engineNote = text
        engineNoteTask?.cancel()
        engineNoteTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            engineNote = nil
        }
    }

    /// Key community trickplay EARLY off a PROVISIONAL duration from the title's `meta.runtime`, so capture
    /// begins at the first positive timePos even when mpv never emits its `duration` event (a debrid
    /// direct-HTTP MKV frequently doesn't). Fail-soft + idempotent: no-op without a tt id or a parseable
    /// runtime; the real mpv duration later re-keys the exact bucket and unblocks uploads. Mirrors the
    /// duration-event call's identity (libraryId + season/episode).
    private func configureCommunityTrickplayProvisional() {
        guard let m = curMeta else { return }
        if duration.isFinite, duration > 0 {
            guard let historyDuration = automaticHistoryDuration(owner: coordinator.player?.activeLoadToken) else { return }
            scrubThumbnails.configureCommunity(imdbId: m.libraryId, season: m.season, episode: m.episode,
                                               duration: historyDuration, isRealDuration: true)
            return
        }
        // The loaded meta carries the human runtime; use it only when it is THIS title's meta.
        if let loaded = core.metaDetails?.meta, loaded.id == m.libraryId,
           let secs = loaded.runtimeSeconds, secs > 0 {
            // A tmdb-keyed hub play often carries its imdb id in the loaded meta for free
            // (behaviorHints.defaultVideoId = "tt…" / "tt…:s:e"); prefer it so the store skips its
            // network resolve. The store resolves any remaining tmdb id itself.
            let freeTT = m.libraryId.hasPrefix("tt") ? nil : CommunityTrickplay.ttPrefix(loaded.behaviorHints?.defaultVideoId)
            scrubThumbnails.configureCommunity(imdbId: freeTT ?? m.libraryId, season: m.season, episode: m.episode,
                                               duration: secs, isRealDuration: false)
            return
        }
        // The engine's metaDetails can be nil or holding ANOTHER title at play time (a hub detail ->
        // add-on detail -> play replaces it, or the load raced), which silently killed the provisional
        // key on tvOS too: whole sessions captured frames that never became eligible to upload. Port the
        // iOS self-heal: log the miss, then one-shot the runtime (movie then series) and key
        // provisionally. A tmdb-keyed play resolves its tt id FIRST (Cinemeta only speaks imdb), and the
        // resolver caches the mapping for the store's own keying. mpv's real `duration` still re-keys.
        let key = "\(m.libraryId)|\(m.videoId)"
        guard let claim = trickplayRuntimeGate.begin(key: key, now: Date.timeIntervalSinceReferenceDate) else { return }
        trickplayRuntimeTask?.cancel()
        VXProbe.log("tp", "provisional key MISS (tvOS): playing=\(VXProbeRedaction.identityToken(m.libraryId)) metaDetails=\(VXProbeRedaction.identityToken(core.metaDetails?.meta?.id)) (fetching runtime)")
        trickplayRuntimeTask = Task { @MainActor in
            var succeeded = false
            defer { trickplayRuntimeGate.finish(claim, now: Date.timeIntervalSinceReferenceDate, succeeded: succeeded) }
            var ttId = m.libraryId
            if !ttId.hasPrefix("tt") {
                guard ttId.lowercased().hasPrefix("tmdb"),
                      let tt = await CommunityTrickplay.resolveIMDbID(rawId: m.libraryId, seriesHint: m.season != nil) else {
                    VXProbe.log("tp", "provisional key MISS stays (tvOS): unresolvable id \(VXProbeRedaction.identityToken(m.libraryId))")
                    return
                }
                ttId = tt
            }
            var secs = await Self.cinemetaRuntimeSeconds(kind: "movie", id: ttId)
            if secs <= 0 { secs = await Self.cinemetaRuntimeSeconds(kind: "series", id: ttId) }
            guard secs > 0 else {
                VXProbe.log("tp", "provisional key MISS stays (tvOS): no cinemeta runtime for \(VXProbeRedaction.identityToken(ttId))")
                return
            }
            guard !Task.isCancelled, !leftPlayback, duration <= 0,
                  curMeta?.libraryId == m.libraryId, curMeta?.videoId == m.videoId else { return }
            succeeded = true
            scrubThumbnails.configureCommunity(imdbId: ttId, season: m.season, episode: m.episode,
                                               duration: secs, isRealDuration: false)
        }
    }

    /// One-shot Cinemeta runtime for the provisional trickplay key when the engine meta is unavailable or
    /// mismatched at play time (tvOS twin of PlayerScreen.cinemetaRuntimeSeconds). Returns 0 on any miss.
    private static func cinemetaRuntimeSeconds(kind: String, id: String) async -> Double {
        guard let url = URL(string: "https://v3-cinemeta.strem.io/meta/\(kind)/\(id).json"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let meta = obj["meta"] as? [String: Any] else { return 0 }
        return parseRuntimeSeconds(meta["runtime"] as? String)
    }

    /// Minimal twin of CoreMeta.runtimeSeconds for a raw Cinemeta runtime string ("92 min", "1h 32m",
    /// "2:05:00"), used by the provisional-key self-heal above.
    private static func parseRuntimeSeconds(_ raw: String?) -> Double {
        guard let r = raw?.lowercased().trimmingCharacters(in: .whitespaces), !r.isEmpty else { return 0 }
        // R23 twin (mirrors PlayerScreen.parseRuntimeSeconds / CoreMeta.runtimeSeconds): the raw string is
        // add-on/Cinemeta-supplied, so compute in Double and cap each field. A garbage value like
        // "3000000000000000:00:00" must yield 0, not trap on Int overflow or poison the trickplay bucket key.
        // A field over 24h (86_400s) is rejected; the total must be finite and positive, clamped to a 24h ceiling.
        let maxSeconds = 86_400.0
        func field(_ rawField: Substring) -> Double? {
            guard let n = Double(rawField.trimmingCharacters(in: .whitespaces)),
                  n.isFinite, n >= 0, n <= maxSeconds else { return nil }
            return n
        }
        func finalize(_ seconds: Double) -> Double {
            guard seconds.isFinite, seconds > 0 else { return 0 }
            return min(seconds, maxSeconds)
        }
        if r.contains(":") {
            let p = r.split(separator: ":").compactMap { field($0) }
            if p.count == 3 { return finalize(p[0] * 3600 + p[1] * 60 + p[2]) }
            if p.count == 2 { return finalize(p[0] * 60 + p[1]) }
        }
        if let hRange = r.range(of: #"\d+\s*h"#, options: .regularExpression) {
            let h = Double(r[hRange].filter(\.isNumber)) ?? 0
            var mins = 0.0
            if let mRange = r.range(of: #"\d+\s*m"#, options: .regularExpression,
                                    range: hRange.upperBound..<r.endIndex) {
                mins = Double(r[mRange].filter(\.isNumber)) ?? 0
            }
            guard h <= maxSeconds, mins <= maxSeconds else { return 0 }
            return finalize(h * 3600 + mins * 60)
        }
        let minutes = Double(r.prefix { $0.isNumber }) ?? 0
        guard minutes <= maxSeconds else { return 0 }
        return finalize(minutes * 60)
    }

    /// libmpv resume START watchdog (safety net; see `libmpvResumeWatchdogSeconds`). maybeResume defers a cold
    /// pre-first-frame libmpv resume seek to the first-frame commit. If that first frame never lands - a slow or
    /// dead source, not the cold-seek wedge the deferral removes - reload the SAME source from 0 with a progress
    /// floor + a note, so the viewer keeps their resume point and can scrub forward on a warm pipeline instead of
    /// staring at a frozen timer. Cancelled the instant the first frame arrives (the timePos handler) or the view
    /// goes away, exactly like avStartWatchdog. No-op if the mount changed or the stash was already cleared.
    private func startLibmpvResumeWatchdog(target: Double) {
        libmpvResumeWatchdog?.cancel()
        guard let armedToken = coordinator.player?.activeLoadToken else { return }
        libmpvResumeWatchdog = Task { @MainActor in
            guard await waitForPlaybackTime(libmpvResumeWatchdogSeconds) else { return }
            guard !Task.isCancelled, !hasStartedPlaying,
                  let currentTarget = pendingLibmpvResumeSeek,
                  coordinator.player?.activeLoadToken == armedToken else { return }
            let sourceStillCurrent = directAVNoFrameRecovery?.url == (curURL ?? url)
                && directAVNoFrameRecovery?.episodeGeneration == episodeSwitchGeneration
                && directAVNoFrameRecovery?.sourceGeneration == sourceSwitchGeneration
            switch TVLibMPVStartupNudgePolicy.decision(
                recoveryRecorded: directAVNoFrameRecovery != nil,
                sourceStillCurrent: sourceStillCurrent,
                firstFrameRendered: hasStartedPlaying,
                nudgeAlreadyIssued: libmpvStartupNudgeIssued
            ) {
            case .cancel:
                break
            case .nudge:
                // Recovery is not a viewer scrub. The normal relative seek now arms an out-of-window
                // cache hold too; use the no-hold resume command at the latest confirmed position instead.
                libmpvStartupNudgeIssued = true
                if let position = coordinator.player?.editionPositionSeconds,
                   position.isFinite, position >= 0 {
                    coordinator.player?.seekForResume(to: position + 0.1)
                }
                DiagnosticsLog.log(
                    "playback",
                    "libmpv cold-resume no-frame -> one no-hold startup nudge; waiting 4s before source hop"
                )
                guard await waitForPlaybackTime(4) else { return }
                guard !Task.isCancelled, !hasStartedPlaying,
                      coordinator.player?.activeLoadToken == armedToken else { return }
                if TVLibMPVStartupNudgePolicy.decision(
                    recoveryRecorded: directAVNoFrameRecovery != nil,
                    sourceStillCurrent: directAVNoFrameRecovery?.url == (curURL ?? url)
                        && directAVNoFrameRecovery?.episodeGeneration == episodeSwitchGeneration
                        && directAVNoFrameRecovery?.sourceGeneration == sourceSwitchGeneration
                        && directAVNoFrameRecovery?.resumeGeneration == resumeRetryGeneration
                        && directAVNoFrameRecovery?.mpvLoadToken == armedToken,
                    firstFrameRendered: hasStartedPlaying,
                    nudgeAlreadyIssued: libmpvStartupNudgeIssued
                ) == .hop {
                    handleStartTimeout()
                    return
                }
                return
            case .hop:
                handleStartTimeout()
                return
            }
            // No first frame within the deadline: abandon the deferred byte-offset seek and reload from the
            // start. Keep a progress floor at the resume point so the stored Continue Watching position is never
            // regressed and the viewer can scrub forward on a warm pipeline. Mirrors the remux `.unreachable`
            // recovery (progress floor + note) plus the existing same-source reload.
            pendingLibmpvResumeSeek = nil
            let floor = duration > 0 ? min(max(0, currentTarget), max(0, duration - 5)) : max(0, currentTarget)
            suppressedResumeFloor = max(suppressedResumeFloor ?? 0, floor)
            abandonedResumeRecovery = .init(owner: armedToken, decision: .init(
                presentationSeconds: 0, persistenceFloorSeconds: suppressedResumeFloor ?? floor
            ))
            if let media = resumeMediaIdentity(for: armedToken) {
                retiredResumePersistenceFloor = .init(media: media, seconds: suppressedResumeFloor ?? floor)
            }
            lastSaved = suppressedResumeFloor ?? floor
            resumeSeconds = nil   // reload from 0, not the offset that never framed
            showEngineNote("That resume point is unavailable for this source. Playing from the earliest available position.")
            DiagnosticsLog.log("playback", "resume watchdog: no first frame in \(Int(libmpvResumeWatchdogSeconds))s, falling back to start")
            retryLoad()
        }
    }

    /// Safety net for the DEFERRED resume seek issued at first frame (the warm-pipeline scrub). On a slow or
    /// non-Range source that absolute seek can leave mpv parked at the pre-seek position indefinitely (the
    /// playhead frozen at ~1s with paused-for-cache false, and the UI's currentTime optimistically pinned to
    /// the target by the in-flight guard). The plain stall ladder answers that with a same-source reload AT THE
    /// SAME OFFSET, which wedges again and re-arms the DV->HDR10 display switch every cycle (the observed
    /// Harry Potter stall loop). If the seek has not landed within 12s, abandon the offset instead: a
    /// +0.1s no-cache-hold seek resumes playback from the last confirmed position rather than adding to a
    /// still-pending absolute target inside the decoder. Presentation reconciles to the first proven engine position while persistence retains
    /// the valid resume floor, because one source's failed seek must not erase Continue Watching progress.
    private func clearPostFrameResumeSeekWatchdog() {
        postFrameResumeSeekWatchdog?.cancel()
        postFrameResumeSeekWatchdog = nil
        postFrameResumeSeekWatchdogTarget = nil
        postFrameResumeSeekWatchdogOwner = nil
    }

    private func retireAbandonedResumeForUserSeek() {
        localNNTPStallRecovery.suspend()
        if let recovery = localNNTPShortResume,
           recovery.owner == coordinator.player?.activeLoadToken,
           suppressedResumeFloor == recovery.target {
            suppressedResumeFloor = nil
        }
        localNNTPShortResume = nil
        if let owner = coordinator.player?.activeLoadToken { adoptResumeSurfaceIfCurrent(loadToken: owner) }
        let pending = pendingResumeSurfaceTransfer
        let transferIsCurrent = pending.map { $0.context == resumeSurfaceContext(engine: $0.context.engine) } == true
        suppressedResumeFloor = DeferredResumeSeekReconciliationPolicy.floorAfterUserSeek(
            currentFloor: suppressedResumeFloor, abandonment: abandonedResumeRecovery,
            currentOwner: coordinator.player?.activeLoadToken ?? (transferIsCurrent ? pending?.retiring.owner : nil)
        )
        let mediaOwner = coordinator.player?.activeLoadToken ?? terminalRetiredAssetSanityOwner
        if retiredResumePersistenceFloor?.media == resumeMediaIdentity(for: mediaOwner),
           retiredResumePersistenceFloor != nil {
            suppressedResumeFloor = nil
        }
        retiredResumePersistenceFloor = nil
        abandonedResumeRecovery = nil   // a new explicit destination supersedes the automatic recovery origin
        pendingResumeSurfaceTransfer = nil
    }

    /// A user seek supersedes a cold-start resume seek. Without clearing the deferred target, the first-frame
    /// callback can apply the old library position after the viewer has explicitly moved elsewhere.
    private func cancelPendingLibmpvResumeForUserSeek() {
        if trackerResume != nil { trackerAttempt.cancel() }
        retireAbandonedResumeForUserSeek()
        let oldTarget = pendingLibmpvResumeSeek ?? postFrameResumeSeekWatchdogTarget
        guard let oldTarget else { return }
        pendingLibmpvResumeSeek = nil
        libmpvResumeWatchdog?.cancel()
        libmpvResumeWatchdog = nil
        if postFrameResumeSeekWatchdogTarget == oldTarget {
            clearPostFrameResumeSeekWatchdog()
        }
        // This marker belongs to the deferred resume seek, not to the user's new seek. The next real tick
        // should therefore be authoritative for the explicit destination and must not be filtered as stale.
        if inFlightSeekTarget == oldTarget { inFlightSeekTarget = nil }
    }

    /// Returns true when input belongs to the outstanding resume transaction. Never changes Play/Pause.
    private func handleDeferredResumeUserSeek(_ intent: DeferredResumeUserSeekPolicy.Intent) -> Bool {
        if trackerResume != nil { trackerAttempt.cancel() }
        watchedDwell.reset()
        let unsettled = postFrameResumeSeekWatchdogOwner == coordinator.player?.activeLoadToken
            ? postFrameResumeSeekWatchdogTarget : nil
        let decision = DeferredResumeUserSeekPolicy.decision(
            intent: intent, pendingTarget: pendingLibmpvResumeSeek, unsettledTarget: unsettled,
            firstFrameRendered: hasStartedPlaying, duration: duration
        )
        switch decision {
        case .normal: return false
        case .ignore: return true
        case .deferred(let target):
            retireAbandonedResumeForUserSeek()
            // Keep the original no-frame deadline; repeated remote taps must not extend it forever.
            pendingLibmpvResumeSeek = target
            resumeSeconds = target
            if let owner = coordinator.player?.activeLoadToken, assetSanityAttempt.owner == owner {
                assetSanityRequestedResume = target
            }
            currentTime = target; lastSaved = target
            suppressedResumeFloor = nil
            inFlightSeekTarget = target
            inFlightSeekIssuedAt = Date().timeIntervalSinceReferenceDate
            DiagnosticsLog.log("playback", "user seek updated deferred resume target=\(target)")
        case .absolute(let target):
            cancelPendingLibmpvResumeForUserSeek()
            resumeSeconds = target
            if let owner = coordinator.player?.activeLoadToken, assetSanityAttempt.owner == owner {
                assetSanityRequestedResume = target
            }
            suppressedResumeFloor = nil
            currentTime = target; lastSaved = target
            inFlightSeekTarget = target
            inFlightSeekIssuedAt = Date().timeIntervalSinceReferenceDate
            coordinator.player?.seek(to: target)
        case .startAtBeginning:
            cancelPendingLibmpvResumeForUserSeek()
            resumeSeconds = 0
            if let owner = coordinator.player?.activeLoadToken, assetSanityAttempt.owner == owner {
                assetSanityRequestedResume = 0
            }
            suppressedResumeFloor = nil
            currentTime = 0; lastSaved = 0
        }
        return true
    }

    private func settlePostFrameResumeSeekIfOwned(target: Double, loadToken: PlayerLoadToken) {
        guard postFrameResumeSeekWatchdogTarget == target,
              postFrameResumeSeekWatchdogOwner == loadToken else { return }
        clearPostFrameResumeSeekWatchdog()
    }

    private var permitsDecoderResumeSeek: Bool {
        DecoderResumeSeekabilityPolicy.permitsSeek(
            avPlayerActive: isAVPlayerActive, firstFrameRendered: hasStartedPlaying,
            runtimeSeekable: isSeekable
        )
    }

    /// Retire the logical target, not just its timer. Same-source recovery uses this exact mount's
    /// confirmed decoder position while Continue Watching retains the last valid saved floor.
    private func reconcileUnavailableResume(target: Double, actualPosition: Double, owner: PlayerLoadToken) {
        guard let reconciliation = DeferredResumeSeekReconciliationPolicy.abandonment(
            targetSeconds: target, actualPositionSeconds: actualPosition,
            landingToleranceSeconds: inFlightSeekSnapRadius,
            watchdogStillOwnsGeneration: coordinator.player?.activeLoadToken == owner
        ) else { return }
        inFlightSeekTarget = nil
        pendingLibmpvResumeSeek = nil
        libmpvResumeWatchdog?.cancel()
        libmpvResumeWatchdog = nil
        clearPostFrameResumeSeekWatchdog()
        abandonedResumeRecovery = .init(owner: owner, decision: reconciliation)
        currentTime = reconciliation.presentationSeconds
        resumeSeconds = reconciliation.presentationSeconds
        resumeIsMidPlayRecovery = false
        suppressedResumeFloor = max(suppressedResumeFloor ?? 0, reconciliation.persistenceFloorSeconds)
        if let media = resumeMediaIdentity(for: owner) {
            retiredResumePersistenceFloor = .init(media: media, seconds: suppressedResumeFloor ?? reconciliation.persistenceFloorSeconds)
        }
        lastSaved = max(lastSaved, reconciliation.persistenceFloorSeconds)
        showEngineNote("That resume point is unavailable for this source. Playing from the earliest available position.")
        if permitsDecoderResumeSeek {
            coordinator.player?.seekForResume(to: reconciliation.presentationSeconds + 0.1)
        }
    }

    private func armPostFrameResumeSeekWatchdog(target: Double, owner: PlayerLoadToken) {
        clearPostFrameResumeSeekWatchdog()
        let nativeTicket = (coordinator.player as? MPVMetalViewController)?
            .resumeSeekRecoveryTicket(target: target, owner: owner)
        postFrameResumeSeekWatchdogTarget = target
        postFrameResumeSeekWatchdogOwner = owner
        postFrameResumeSeekWatchdog = Task { @MainActor in
            guard await waitForPlaybackTime(postFrameResumeSeekWatchdogSeconds) else { return }
            guard !Task.isCancelled, !leftPlayback, !loadFailed, !isPaused,
                  !playbackDeadlineClock.isPaused, !scrubbing, !switchingEpisode, pendingAdvance == nil,
                  postFrameResumeSeekWatchdogTarget == target,
                  postFrameResumeSeekWatchdogOwner == owner,
                  coordinator.player?.activeLoadToken == owner else { return }
            if let nativeTicket {
                guard let mpv = coordinator.player as? MPVMetalViewController,
                      let resume = mpv.failedResumeSeekTarget(
                        ticket: nativeTicket, confirmedPosition: confirmedRawPosition(owner: owner),
                        landingTolerance: inFlightSeekSnapRadius) else { return }
                recoverFromUnsettledResume(target: resume, owner: owner)
                return
            }
            guard !Task.isCancelled,
                  postFrameResumeSeekWatchdogTarget == target,
                  postFrameResumeSeekWatchdogOwner == owner,
                  let reconciliation = DeferredResumeSeekReconciliationPolicy.abandonment(
                    targetSeconds: target,
                    actualPositionSeconds: confirmedRawPosition(owner: owner),
                    landingToleranceSeconds: inFlightSeekSnapRadius,
                    watchdogStillOwnsGeneration: coordinator.player?.activeLoadToken == owner
                  ) else { return }
            DiagnosticsLog.log(
                "playback",
                String(format: "deferred resume seek did not land in %ds (target %.1f, real pos %.1f): reconciling presentation while preserving the resume floor",
                       Int(postFrameResumeSeekWatchdogSeconds), target, reconciliation.presentationSeconds)
            )
            reconcileUnavailableResume(target: target, actualPosition: reconciliation.presentationSeconds, owner: owner)
        }
    }

    private func recoverFromUnsettledResume(target: Double, owner: PlayerLoadToken) {
        guard coordinator.player?.activeLoadToken == owner, !leftPlayback, !loadFailed,
              !isPaused, !playbackDeadlineClock.isPaused, !scrubbing,
              !switchingEpisode, pendingAdvance == nil else { return }
        clearPostFrameResumeSeekWatchdog()
        pendingLibmpvResumeSeek = nil
        inFlightSeekTarget = nil
        if hopToNextSource(reason: "resume seek did not settle", resumeOverride: target) {
            if target <= 5 { armLocalNNTPShortResume(target: target) }
            return
        }
        // Refused/exhausted hop preserves the original source and current episode. Retry
        // retains the requested target, while a delayed old restart cannot play behind the error.
        resumeSeconds = target
        resumeIsMidPlayRecovery = true
        failedResumeSeekRetry = (owner, target)
        abandonedResumeRecovery = nil
        suppressedResumeFloor = max(suppressedResumeFloor ?? 0, target)
        lastSaved = max(lastSaved, target)
        hasStartedPlaying = false
        coordinator.player?.pause()
        loadErrorMsg = "This source could not reach your resume point. Retry or choose another source."
        presentTerminalLoadFailure()
    }

    /// AVPlayer-only START watchdog. AVPlayer can mount and present its chrome yet never produce a playable
    /// frame (no item .failed, no timePos tick), so the only existing guard was the shared 30s loadTimeout,
    /// which the owner saw as ~30s of dead chrome before libmpv finally took over. If AVFoundation is the
    /// active engine and playback still has not begun after avStartWatchdogSeconds, route to the SAME libmpv
    /// fallback the .failed case uses. NOT armed for libmpv (torrents legitimately warm up far longer, which
    /// is what the 30s loadTimeout / torrent warm-up budget cover). Cancelled the moment playback starts
    /// (the timePos handler cancels loadTimeout/recoveryDeadline and clears this) or the view goes away.
    private func startAVStartWatchdog() {
        avStartWatchdog?.cancel()
        guard useAVPlayerEngine, !forceMPV, !avEngineFailed else { return }
        // HLS belongs on AVPlayer (native ABR quality selector; libmpv has no equivalent), and a slow-network
        // HLS start can legitimately take more than the short watchdog to first-frame. Never demote HLS on the
        // no-frame timer: a genuinely-dead HLS link is still recovered by AVPlayer's own .failed path. The
        // watchdog exists only for the DV/remux mount-but-never-frames case, which is never HLS.
        // T16: key the HLS exemption off the CURRENTLY-playing stream, not the immutable launch url, so an
        // in-place switch to an HLS source is exempted and a switch away from one re-arms the watchdog.
        if PlayerEngineRouter.isHLS(curURL ?? url) { return }
        let capturedEpisodeGeneration = episodeSwitchGeneration
        let capturedSourceGeneration = sourceSwitchGeneration
        let capturedResumeGeneration = resumeRetryGeneration
        avWatchdogArmedAt = Date()
        avStartWatchdog = Task { @MainActor in
            // The AVPlayer no-frame safety net (#76 b165/b166/b170, PROGRESS-AWARE since the 0.3.13 field
            // diag). Historically this lane first-framed 0% of the time on 4K debrid DV MKVs because the
            // local HLS master was rejected outright (-1002, the VIDEO-RANGE single-variant filter, now fixed
            // in VortXRemuxHLSServer with a range-unlabeled lifeboat variant). With the master accepted a
            // healthy DV remux DOES reach readyToPlay, but only after classify (3.8-8.2s) + the
            // startup-segment publish, and on a heavy/slow 4K source that whole chain can legitimately exceed
            // ANY fixed wall (the 0.3.13 device diag: still-downloading titles demoted at 20s, losing true DV
            // AND Atmos in one flip). So the remux lane no longer demotes on elapsed time alone: it polls the
            // mount's monotonic progress counters (muxed bytes, published segments, classify/init flips) at
            // ~1 Hz and only demotes on a TRUE stall (nothing moved for avRemuxStallDemoteSeconds) or at a
            // generous hard ceiling (avRemuxStartHardCeilingSeconds) that bounds the spinner for a mount that
            // trickles forever without framing. Local remuxes mount synchronously, but the external-engine path
            // publishes `isRemuxMounted` only after its async open + signalling round trip. Re-read runtime state
            // on every poll and transition when it appears; otherwise a one-shot false sample sends a healthy
            // hosted remux down the direct 10s path and tears it down as segment zero becomes ready.
            // Native/direct AVPlayer keeps the exact short deadline. Only a route expected to remux gets the
            // bounded attach grace above, after which a never-attached route still demotes. The .failed
            // instant-demote path is untouched. A working stream cancels this via the timePos handler.
            let armed = playbackDeadlineNow
            var nativeDecodeClock = AppleAVStartWatchdogPolicy.NativeDecodeClock(
                uptime: ProcessInfo.processInfo.systemUptime, activeTime: armed)
            let surfaceRemuxExpected = activeAVPlayerWouldRemux || activeAVPlayerWouldPlainRemux
            var watchedController = coordinator.player as? AVPlayerEngineController
            var watchedLoadToken = watchedController?.activeLoadToken
            var monitoringRemux = false
            var lastProgressAt = armed
            var last: VortXMKVRemuxStream.MountProgress?
            var lastHoldLogAt = armed
            while true {
                guard await waitForPlaybackTime(0) else { return }
                guard !Task.isCancelled, !hasStartedPlaying, !loadFailed,
                      ApplePlaybackStartPolicy.loadTimeoutOwnerIsCurrent(
                        capturedEpisodeGeneration: capturedEpisodeGeneration,
                        currentEpisodeGeneration: episodeSwitchGeneration,
                        capturedSourceGeneration: capturedSourceGeneration,
                        currentSourceGeneration: sourceSwitchGeneration,
                        capturedResumeGeneration: capturedResumeGeneration,
                        currentResumeGeneration: resumeRetryGeneration,
                        capturedLoadToken: watchedLoadToken,
                        currentLoadToken: (coordinator.player as? AVPlayerEngineController)?.activeLoadToken
                      ) else { return }
                let now = playbackDeadlineNow
                let controller = coordinator.player as? AVPlayerEngineController
                if watchedController == nil, let controller {
                    watchedController = controller
                    watchedLoadToken = controller.activeLoadToken
                }
                if watchedLoadToken == nil { watchedLoadToken = controller?.activeLoadToken }
                let ownerCurrent: Bool
                if let watchedController {
                    ownerCurrent = controller === watchedController
                        && (watchedLoadToken == nil || controller?.activeLoadToken == watchedLoadToken)
                } else {
                    ownerCurrent = true
                }
                let remuxSignal = controller?.remuxStartupSignal
                let mountedNow = remuxSignal?.mounted == true
                let remuxExpectedNow = surfaceRemuxExpected
                    || (remuxSignal?.pendingOrMounted == true)
                let elapsed = (now - armed)
                let nativePhase = controller?.nativeStartupPhase ?? .notRequired
                let nativeDecodeElapsed = nativeDecodeClock.elapsed(
                    phase: nativePhase, uptime: ProcessInfo.processInfo.systemUptime, activeTime: now)
                let awaitingDecision = AppleAVStartWatchdogPolicy.awaitingMountDecision(
                    elapsed: elapsed,
                    ownerCurrent: ownerCurrent,
                    remuxMounted: mountedNow,
                    remuxExpected: remuxExpectedNow,
                    directTimeout: avStartWatchdogSeconds,
                    remuxAttachTimeout: avRemuxAttachWatchdogSeconds,
                    nativePhase: nativePhase,
                    nativeDecodeElapsed: nativeDecodeElapsed
                )
                if awaitingDecision == .cancel { return }
                if !monitoringRemux {
                    switch awaitingDecision {
                    case .cancel:
                        return
                    case .keepWaiting:
                        try? await Task.sleep(for: .milliseconds(250))
                        continue
                    case .monitorRemux:
                        monitoringRemux = true
                        lastProgressAt = now
                        last = controller?.remuxMountProgress
                        DiagnosticsLog.log(
                            "dv",
                            "start watchdog transitioned to progress-aware remux monitoring "
                                + "(attached after \(String(format: "%.1f", elapsed))s)")
                    case .demote:
                        // Before SwiftUI has installed the AV controller there is nothing to demote. This
                        // matches the old fixed path's post-sleep active-engine guard.
                        guard isAVPlayerActive else { return }
                        if ownerCurrent, retryBufferedInputIfNeeded(owner: watchedLoadToken) { return }
                        let reason = remuxExpectedNow
                            ? "expected remux did not attach within \(Int(avRemuxAttachWatchdogSeconds))s"
                            : "direct AVPlayer produced no frame within \(Int(avStartWatchdogSeconds))s"
                        DiagnosticsLog.log(
                            "player",
                            "AVPlayer start watchdog demoting (\(reason)), falling back to libmpv")
                        DiagnosticsLog.log(
                            "playback",
                            "source attempt route=\(remuxExpectedNow ? "avplayer-remux" : "avplayer-direct") "
                                + "outcome=no-first-frame headers=\(safeHeaderReceipt(curHeaders)) next=retire")
                        demoteAVPlayerToMPV()
                        return
                    }
                }
                guard isAVPlayerActive else { return }   // already on libmpv (or torn down): nothing to demote
                if let cur = controller?.remuxMountProgress {
                    // Progress = any monotonic counter moved since the last poll. A FAILED mount never counts
                    // as progress; its demote belongs to the HLS-404 -> .failed path, and if that somehow
                    // never fires the stall window below still bounds it.
                    let progressed = last.map { prev in
                        cur.producedBytes > prev.producedBytes
                            || cur.segmentCount > prev.segmentCount
                            || (cur.initPublished && !prev.initPublished)
                            || (cur.signalingPublished && !prev.signalingPublished)
                            || (cur.ended && !prev.ended)
                            // Input liveness is progress too: during avformat_open_input (a 10s rw_timeout) plus
                            // find_stream_info nothing has been MUXED yet, so the output counters above all sit
                            // at zero while the source is still legitimately opening. Count growing input bytes
                            // so a slow-but-alive open does not accrue the stall window and get demoted blind.
                            || ((cur.inputBytesRead ?? 0) > (prev.inputBytesRead ?? 0))
                    } ?? true
                    if progressed, !cur.failed { lastProgressAt = now }
                    last = cur
                }
                // A producer failure is terminal evidence, not a stalled/progressing sample. Handle it on
                // the first owned poll so a failed remux cannot sit in the old watchdog hold (log13 showed
                // failed=true, produced=0 held for 15s). Dead input hops immediately; a remux/mux failure
                // with input evidence keeps the existing same-source AV -> libmpv fallback.
                if let terminal = last {
                    if terminal.failed, ownerCurrent, retryBufferedInputIfNeeded(owner: watchedLoadToken) { return }
                    switch AppleRemuxRecoveryPolicy.terminalDecision(
                        failed: terminal.failed,
                        inputProvablyDead: terminal.inputProvablyDead,
                        ownerCurrent: ownerCurrent,
                        hasStartedPlaying: hasStartedPlaying
                    ) {
                    case .cancel:
                        break
                    case .hopSource:
                        let inputReceipt = terminal.inputBytesRead.map(String.init) ?? "-"
                        DiagnosticsLog.log(
                            "dv",
                            "remux terminal failure -> source hop (\(terminal.producedBytes)B output, input=\(inputReceipt))"
                        )
                        if hopToNextSource(reason: "remux terminal failure") { return }
                        DiagnosticsLog.log("dv", "remux terminal failure had no source hop; demoting engine")
                        demoteFollowedDeadInput = true
                        demoteAVPlayerToMPV()
                        return
                    case .demoteEngine:
                        DiagnosticsLog.log("dv", "remux terminal failure -> libmpv demote")
                        demoteAVPlayerToMPV()
                        return
                    }
                }
                let stalled = (now - lastProgressAt)
                // W2-A: the input-side receipts ride the same line as the output counters, so the exportable
                // trail shows WHY a stall was called dead (or not) instead of only that it was called.
                let inBytes: String = {
                    guard let bytes = last.flatMap({ $0.inputBytesRead }) else { return "-" }
                    return "\(bytes)"
                }()
                let state = "produced=\(last?.producedBytes ?? -1)B segs=\(last?.segmentCount ?? -1) init=\(last?.initPublished ?? false) classify=\(last?.signalingPublished ?? false) failed=\(last?.failed ?? false) inBytes=\(inBytes) inOpen=\(last?.inputOpened ?? false) inOpening=\(last?.inputOpenInFlight ?? false)"
                // A stall while an input open is still in flight is not a true stall: the source is legitimately
                // blocked inside avformat_open_input / find_stream_info and has produced no output yet. Do not
                // demote on that; the hard ceiling below still bounds a source that stays inOpening forever, so
                // a genuinely dead source always fails soft to libmpv eventually.
                let trueStall = stalled >= avRemuxStallDemoteSeconds && !(last?.inputOpenInFlight ?? false)
                if trueStall || elapsed >= avRemuxStartHardCeilingSeconds {
                    if ownerCurrent, retryBufferedInputIfNeeded(owner: watchedLoadToken) { return }
                    let why = trueStall
                        ? "TRUE STALL, no remux progress for \(Int(stalled))s"
                        : "hard ceiling \(Int(avRemuxStartHardCeilingSeconds))s with no playable frame"
                    // W2-A item 2: a demote is an ENGINE-level fallback that re-loads the SAME url on libmpv. It
                    // is the right answer when AVFoundation cannot demux a healthy source, and the WRONG one when
                    // the shared upstream fetch delivered nothing at all: libmpv cannot help with bytes that were
                    // never sent, so the session pays another full timeout before anything hops. Branch to a
                    // SOURCE-level failure only on the narrow, positively-evidenced case (`inputProvablyDead`:
                    // zero input bytes, no completed open, no open attempt still running). Every other shape -
                    // any input byte, an open that succeeded, a warm retry still in flight, a delivery that
                    // reports no input receipts at all - keeps today's demote. MIS-260731-03: any doubt fails
                    // open, because a hop is strictly more destructive than a demote (it spends one of four
                    // source hops, writes the url into exhaustedURLs and books a provider penalty).
                    // hopToNextSource is the single choke point that already does all of that bookkeeping.
                    let inputDead = stalled >= avRemuxStallDemoteSeconds && last?.inputProvablyDead == true
                    if inputDead {
                        DiagnosticsLog.log(
                            "dv",
                            "remux input dead (no input bytes, no open, none in flight) -> source hop instead of "
                                + "an engine demote (\(state))")
                        if hopToNextSource(reason: "remux input dead") { return }
                        DiagnosticsLog.log(
                            "dv",
                            "remux input dead but no source hop was issued; falling back to the engine demote")
                    }
                    DiagnosticsLog.log("player", "AVPlayer start watchdog demoting (remux mounted=true, \(why), elapsed=\(Int(elapsed))s, \(state)), falling back to libmpv")
                    // The [dv] demote reason for the exportable trail: this is the exact edge that turns a DV
                    // + Atmos session into HDR10 + multichannel PCM, so name it explicitly.
                    DiagnosticsLog.log("dv", "remux demoted: \(why) -> libmpv")
                    // Carry the dead-input verdict INTO the demote: only a leg whose upstream provably delivered
                    // nothing pays the shortened post-demote budget (this is the hop-was-refused fallback, so the
                    // same url is about to be handed to libmpv). Every other demote keeps the full 30s.
                    demoteFollowedDeadInput = inputDead
                    demoteAVPlayerToMPV()
                    return
                }
                // Past the old fixed wall and still holding: say WHY (progress is flowing), every ~10s, so
                // the next device log shows extend-vs-demote decisions instead of a silent gap.
                if elapsed >= avRemuxStartWatchdogSeconds, (now - lastHoldLogAt) >= 10 {
                    lastHoldLogAt = now
                    DiagnosticsLog.log("dv", "start watchdog holding: remux progressing (elapsed=\(Int(elapsed))s, quiet=\(Int(stalled))s, \(state))")
                }
                guard await waitForPlaybackTime(1) else { return }
            }
        }
    }

    /// Arm the overall pre-start recovery cap once per attempt. Idempotent: a hop calls
    /// startLoadTimeout again, but the deadline keeps running so the whole sequence is bounded.
    /// Reset (cancelled to nil) on a deliberate fresh pick and on playback actually starting.
    private func startRecoveryDeadline() {
        guard recoveryDeadline == nil else { return }
        recoveryDeadline = Task { @MainActor in
            guard await waitForPlaybackTime(maxRecoverySeconds) else { return }
            guard !Task.isCancelled, !hasStartedPlaying, !loadFailed else { return }
            DiagnosticsLog.log("player", "recovery deadline \(Int(maxRecoverySeconds))s reached after \(sourceHops) hops, giving up")
            loadTimeout?.cancel(); autoRetryTask?.cancel(); stallWatchdog?.cancel()
            if loadErrorMsg.isEmpty { loadErrorMsg = "Couldn't start playback after trying several sources." }
            presentTerminalLoadFailure()
        }
    }

    /// What another device can actually use: the stream URL for direct and debrid
    /// links, a magnet rebuilt from the info hash for torrents (the local server
    /// URL is meaningless off this Apple TV).
    private var shareLink: String? {
        guard let u = curURL else { return nil }
        if isTorrentPlayback {
            let hash = u.pathComponents.count >= 2 ? u.pathComponents[1] : ""
            guard hash.count == 40 else { return nil }
            return "magnet:?xt=urn:btih:\(hash)"
        }
        return u.absoluteString
    }

    /// Decided by the URL shape alone ({server}:11470/{40-hex-hash}/{idx}), which
    /// every torrent URL has and nothing else does; the launch-path flag can go
    /// stale across engine-resolved episode switches, so it is only recorded, not
    /// trusted here.
    private var isTorrentPlayback: Bool {
        // A torrent mount also carries the file index, so the route must have BOTH components; the hash test
        // itself lives in the shared classifier so this and `currentTorrentHash` cannot drift apart.
        guard let u = curURL, u.pathComponents.count >= 3 else { return false }
        return streamingServerTorrentHash(of: u) != nil
    }

    /// The 40-hex info-hash a streaming-server torrent route carries at `/{hash}/…`, or nil when the URL is not
    /// that shape or is not served by a streaming server this app owns. THE one classifier for "is this mount a
    /// torrent": `isTorrentPlayback` and `currentTorrentHash` both read it, so they cannot disagree again - and
    /// they did, which is how a port drift made `leavePlayback` skip `closeTorrent` and leak the swarm that
    /// `currentTorrentHash`'s own comment warns about.
    ///
    /// Matched by HOST for loopback, not by port. The original concern was a hardcoded 11470 (server.js silently
    /// drifts to 11471-11474 on EADDRINUSE), and following `StremioServer.embeddedPort` fixed that - but the
    /// in-process engine server rebinds a FRESH ephemeral port on every foreground start, so after one background
    /// cycle the LIVE port no longer matches the port baked into a still-mounted torrent URL. That made a
    /// stale-port torrent answer "not a torrent", which skipped `warmUpTorrent()` and drove the dead loopback URL
    /// down the direct-link ladder instead (diag-21). Loopback host + the 40-hex route is the part of the shape
    /// that cannot drift, and nothing but a torrent mount has it. A custom/remote streaming server serves the
    /// same route off its own host and its port never drifts, so that one is still matched exactly.
    private func streamingServerTorrentHash(of u: URL?) -> String? {
        guard let u, u.pathComponents.count >= 2 else { return nil }
        let hash = u.pathComponents[1]
        guard hash.count == 40, hash.allSatisfy(\.isHexDigit) else { return nil }
        if isLoopback(u) { return hash }
        guard let serverBase = URL(string: StremioServer.base),
              u.host == serverBase.host, u.port == serverBase.port else { return nil }
        return hash
    }

    /// What official Stremio does that a bare mpv open does not: wait for the
    /// torrent engine. A cold swarm needs tens of seconds before its first useful
    /// bytes (22s TTFB measured on a WELL-seeded torrent), and early reads come
    /// back truncated, so mpv fails its demux instantly and the quick auto-retries
    /// burn out in seconds. Poll for the selected file's verified prefix while
    /// showing peer count and speed, then hand mpv the URL again.
    private func warmUpTorrent() {
        let base = StremioServer.base
        let isCustom = StremioServer.isCustom
        guard torrentWarmupsUsed < 2, let playback = curURL,
              let warmup = TorrentWarmup(playback: playback, base: base, isCustom: isCustom) else {
            reconnecting = false; torrentStatus = nil
            if hopToNextSource(reason: "torrent warm-up exhausted") { return }
            if loadErrorMsg.isEmpty { loadErrorMsg = "The torrent never started sending data. Try another source." }
            presentTerminalLoadFailure()
            return
        }
        torrentWarmupsUsed += 1
        let round = UUID()
        let target = playbackMutationTarget
        let episode = episodeSwitchGeneration
        let source = sourceSwitchGeneration
        let resume = resumeRetryGeneration
        let token = coordinator.player?.activeLoadToken
        buffering = true
        withAnimation { reconnecting = true }
        torrentStatus = .init(id: round, line: "Starting torrent…")
        loadTimeout?.cancel()
        autoRetryTask?.cancel()
        autoRetryTask = Task { @MainActor in
            defer { if torrentStatus?.id == round { torrentStatus = nil } }
            let current = {
                !Task.isCancelled && torrentStatus?.id == round && !hasStartedPlaying && !loadFailed
                    && !leftPlayback && target == playbackMutationTarget && target.stillOwnsCurrentContext(core: core)
                    && episode == episodeSwitchGeneration && source == sourceSwitchGeneration
                    && resume == resumeRetryGeneration && token == coordinator.player?.activeLoadToken
                    && curURL == playback && StremioServer.base == base && StremioServer.isCustom == isCustom
            }
            let outcome = await warmup.run(selectedEnabled: {
                guard token != nil, curDebridRef == nil, !PlaybackSettings.torrentsDisabled,
                      let stream = curSourceStream, stream.isTorrent, StremioServer.transferStatsBase == base,
                      warmup.matchesSelection(infoHash: stream.infoHash, index: stream.fileIdx) else { return false }
                return RemoteConfig.snapshot.isFeatureOn(TorrentWarmup.feature, default: true)
            }, fromStart: {
                !scrubbing && inFlightSeekTarget == nil && pendingLibmpvResumeSeek == nil
                    && pendingAetherSeekProgressOwner == nil && postFrameResumeSeekWatchdogTarget == nil
                    && recoveryResumeTarget() == 0
            }, current: current) { line in
                torrentStatus = .init(id: round, line: line)
            }
            guard current(), outcome != .retired else { return }
            torrentStatus = nil
            if outcome == .warm || outcome == .retry {
                DiagnosticsLog.log("player", outcome == .warm ? "torrent selected range ready" : "torrent timed retry")
                retryLoad(resetAutoRetries: true)
            } else {
                loadErrorMsg = "The torrent never started sending data. Try another source."
                reconnecting = false
                presentTerminalLoadFailure()
            }
        }
    }

    /// Re-resolve one fresh URL for the active native-debrid source. This is intentionally the sole owner of
    /// same-source provider recovery for pre-play failure, mid-play failure, foreground reconciliation, and a
    /// user engine switch made while a source is reconnecting. It never changes the semantic stream or failure
    /// bookkeeping: source hops and exhausted URLs remain owned by the caller that decides the refresh failed.
    ///
    /// A fresh URL is accepted only when the original episode/source/retry generation, player token, metadata,
    /// provider reference, stream identity, and URL are all still current. A late provider answer after a user
    /// source or engine switch is therefore inert rather than resurrecting stale audio/subtitle/position state.
    @discardableResult
    private func recoverCurrentNativeDebridLink(
        reason: String,
        requestedEngine: Bool? = nil
    ) -> Bool {
        if nativeDebridFreshLinkRecovery.freshLinkInFlight {
            if let requestedEngine {
                _ = nativeDebridFreshLinkRecovery.joinEngineSwitch(requestedEngine)
            }
            return true
        }
        // A pending direct episode owns no provider, even when the preceding episode did.
        if pendingAdvance != nil, pendingAdvance?.debridRef == nil { return false }
        let retryRef = pendingAdvance?.debridRef ?? curDebridRef
        let retryMeta = pendingAdvance?.meta ?? curMeta
        let retrySource = curSourceStream
        guard !nativeDebridFreshLinkRecovery.freshLinkUsed,
              let ref = retryRef else { return false }
        let isUsenetRecovery = ref.usenetRoute != nil && retrySource?.isUsenet == true
        guard !ref.infoHash.isEmpty || isUsenetRecovery else { return false }
        // Do not infer NNTP provenance from a loopback hostname or reuse an outgoing episode's route.
        if isUsenetRecovery, ref.url != curURL { return false }
        let hint = episodeHint(for: retryMeta)
        let retryRequiresSemanticSelection = isEpisodePlaybackContext
        let retryOwner = UsenetLocalResolver.captureNativeOwner()
        let retryRevision = DebridKeys.shared.revision
        let hasExactProviderIDs = ref.service == .torBox && ref.torrentId != nil && ref.fileId != nil
        // Raw fileIdx is not a provider-array selector. Missing semantic identity may try only TorBox's exact
        // provider-ID path; the resolver closes before any re-add if that fast path fails.
        if retryRequiresSemanticSelection, hint == nil, !hasExactProviderIDs { return false }
        resumeRetryGeneration &+= 1
        let generation = resumeRetryGeneration
        let targetVideoID = retryMeta?.videoId
        let retryURL = curURL
        let retryToken = coordinator.player?.activeLoadToken
        let retryEpisodeGeneration = episodeSwitchGeneration
        let retrySourceGeneration = sourceSwitchGeneration
        let resume = recoveryResumeTarget()
        let pausedIntent = playbackDeadlineClock.isPaused
        captureRecoverySelections()
        queueIncomingTransportIntent(paused: pausedIntent)
        guard let recoveryID = nativeDebridFreshLinkRecovery.beginFreshLink(requestedEngine: requestedEngine) else {
            return false
        }
        resumeSourceReresolved = true
        withAnimation { reconnecting = true }
        autoRetryTask?.cancel()
        autoRetryTask = Task { @MainActor in
            // Every return below, including cooperative cancellation and a generation/token ownership fence,
            // must retire only THIS request. Otherwise a late first frame can cancel this task and strand the
            // source forever in an in-flight state that all later recovery/engine-switch attempts merely join.
            defer { _ = nativeDebridFreshLinkRecovery.retireFreshLink(ownedBy: recoveryID) }
            let resolvedRef: DebridPlaybackRef?
            if isUsenetRecovery, let retrySource {
                resolvedRef = try? await DebridCoordinator.shared.recoverUsenetPlayback(
                    for: retrySource, previous: ref, episode: hint
                )
            } else {
                resolvedRef = try? await DebridCoordinator.shared.reresolveOwned(
                    service: ref.service, infoHash: ref.infoHash,
                    torrentId: ref.torrentId, fileId: ref.fileId, fileIdx: ref.fileIdx,
                    episode: hint, requiresSemanticSelection: retryRequiresSemanticSelection,
                    inheritedOwner: retryOwner, expectedRevision: retryRevision, installedServiceID: ref.installedServiceID)
            }
            let ownerCurrent = await retryOwner.isCurrent()
            func abandonReplacement() {
                if resolvedRef?.nativeUsenetLease !== ref.nativeUsenetLease {
                    resolvedRef?.nativeUsenetLease?.close()
                }
            }
            let activeMeta = pendingAdvance?.meta ?? curMeta
            let activeRef = pendingAdvance?.debridRef ?? curDebridRef
            guard !Task.isCancelled, !leftPlayback,
                  EpisodePlaybackIdentity.asyncMediaResultIsCurrent(
                    capturedGeneration: generation, currentGeneration: resumeRetryGeneration,
                    capturedVideoID: targetVideoID, currentVideoID: activeMeta?.videoId
                  ),
                  retryEpisodeGeneration == episodeSwitchGeneration,
                  retrySourceGeneration == sourceSwitchGeneration,
                  coordinator.player?.activeLoadToken == retryToken,
                  activeRef == ref, curURL == retryURL, curSourceStream == retrySource else { abandonReplacement(); return }
            guard let recoveryCompletion = nativeDebridFreshLinkRecovery.finishFreshLink(ownedBy: recoveryID) else {
                abandonReplacement()
                return
            }
            guard ownerCurrent, playbackMutationTarget.stillOwnsCurrentContext(core: core),
                  CredentialScopeRegistry.shared.isCurrent(retryOwner.credential),
                  DebridKeys.shared.revision == retryRevision else {
                abandonReplacement()
                reconnecting = false
                presentTerminalLoadFailure()
                return
            }
            if let freshRef = resolvedRef {
                let fresh = freshRef.url
                DiagnosticsLog.log("player", "native-debrid fresh-link accepted service=\(ref.service) reason=\(safeFailureClass(reason)) generation=\(generation)")
                reconnecting = false
                curURL = fresh
                // A native-debrid URL is a provider-owned transport boundary. The original add-on headers may
                // contain credentials scoped to a different origin, and DebridCoordinator currently returns no
                // provider-scoped replacement headers. Never forward those credentials across this handoff.
                curHeaders = nil
                if pendingAdvance != nil {
                    pendingAdvance?.url = fresh
                    pendingAdvance?.debridRef = freshRef
                } else {
                    curDebridRef = freshRef
                }
                if let target = retryMeta, let source = curSourceStream {
                    enginePlayerVideoId = bindEngine(
                        to: source, meta: target, resolvedURL: fresh
                    )
                }
                resumeSeconds = resume
                if let requestedEngine = recoveryCompletion.requestedEngine,
                   requestedEngine != isAVPlayerActive {
                    // `engineSurfacePlayback` seeds the next SwiftUI controller with this fresh URL. The
                    // actual mount remains owned by the normal switch transaction, which preserves all
                    // stop-before-swap and token fencing guarantees.
                    engineSurfaceURLOverride = fresh
                    engineSurfaceHeadersOverride = curHeaders
                    performPlayerEngineSwitch(
                        toAVPlayer: requestedEngine,
                        preservingNativeDebridRecoveryGeneration: true
                    )
                } else {
                    coordinator.player?.invalidateLoadToken()
                    hasStartedPlaying = false; buffering = true; appliedVolume = false; appliedSize = false
                    appliedResume = false; pendingLibmpvResumeSeek = nil; loadErrorMsg = ""
                    autoRetryCount = 0; bufferGraceUsed = 0; lastBufferedAtWatchdog = -1
                    guard let issuedToken = loadIntoPlayer(fresh, headers: curHeaders, live: curIsLive,
                                                     resumeOrigin: resume, preservingAbandonedResume: true,
                                                     recoveryOwner: retryToken) else {
                        presentTerminalLoadFailure()
                        return
                    }
                    if pendingAdvance != nil { pendingAdvance?.loadToken = issuedToken }
                    startLoadTimeout()
                }
            } else {
                // The source's semantic provider selection is genuinely unavailable. Keep the one-refresh
                // receipt, then let the original caller honor explicit-pick terminal behavior or auto-hop.
                DiagnosticsLog.log("player", "native-debrid fresh-link unavailable service=\(ref.service) reason=\(safeFailureClass(reason)) generation=\(generation)")
                reconnecting = false
                if currentPickWasExplicit && !currentPlaybackIsResume {
                    if loadErrorMsg.isEmpty { loadErrorMsg = "This source didn't load. Choose another source." }
                    presentTerminalLoadFailure()
                } else if !hopToNextSource(reason: "native debrid source unavailable", resumeOverride: resume) {
                    presentTerminalLoadFailure()
                }
            }
        }
        return true
    }

    /// Compatibility spelling retained for source-contract consumers. It delegates to the generalized owner,
    /// so Continue Watching no longer owns a distinct recovery path.
    private func retryResumeSameSource() -> Bool {
        recoverCurrentNativeDebridLink(reason: "resume")
    }

    /// A known early EOF is a source failure, not permission to mark watched or advance. Live/trailer and
    /// unknown-duration semantics are left intact. Mirrors PlayerScreen's ownership-fenced path.
    private func rejectPrematureEOFIfNeeded(loadToken: PlayerLoadToken,
                                            seekEOF: SeekEOFRecoveryExhaustion? = nil) -> Bool {
        guard loadToken == coordinator.player?.activeLoadToken else { return true }
        switch completionEvidence.consumeEOF(owner: loadToken, isLive: isCurrentLiveStream, isTrailer: isTrailer,
                                             knownDurationFallback: seekEOF?.duration) {
        case .allowCompletion:
            return false
        case .ignore:
            return true
        case let .premature(position, duration):
            // This end bypasses autoAdvance. Drop only its queued episode before recovery can replace the load.
            (coordinator.player as? MPVMetalViewController)?.disarmBingePrefetch(owner: loadToken, reason: "premature-eof")
            bingePrefetchArm = nil
            if let seekEOF,
               handleExhaustedSeekEOFRecovery(seekEOF, loadToken: loadToken,
                                             resumeOverride: position) { return true }
            DiagnosticsLog.log("player", "premature EOF rejected position=\(position) duration=\(duration); retaining episode")
            // Use ERROR ownership rules. A requested incoming episode owns its own resolution; an early
            // outgoing EOF cannot mark it watched, replace its target, or authorize another advance.
            switch terminalAction(for: loadToken, kind: .error) {
            case .handleCommitted:
                if hasStartedPlaying {
                    handleMidPlayFailure("Source ended before the episode finished", loadToken: loadToken,
                        resumeOverride: position)
                } else {
                    handleLoadFailure("Source ended before playback started")
                }
            case .handlePending:
                if retryBufferedInputIfNeeded(owner: loadToken) { return true }
                pendingAdvance?.terminal = true
                uncommittedIdentityBlocked = true
                loadTimeout?.cancel()
                handleLoadFailure("Source ended before the episode started")
            case .markSupersededTerminal:
                supersededAdvance?.pending.terminal = true
                uncommittedIdentityBlocked = true
            case .ignoreOutgoingError, .ignoreStale, .persistOutgoingCompletionOnly:
                break
            }
            return true
        }
    }

    /// The engine has already reopened this exact seek once. Retain this episode and resume intent;
    /// do not send the same failed region through the independent startup/mid-play retry ladder again.
    private func handleExhaustedSeekEOFRecovery(_ exhaustion: SeekEOFRecoveryExhaustion,
                                               loadToken: PlayerLoadToken?,
                                               resumeOverride: Double? = nil) -> Bool {
        guard let loadToken, loadToken == coordinator.player?.activeLoadToken else { return false }
        guard case .handleCommitted = terminalAction(for: loadToken, kind: .error) else { return false }
        let action = SeekEOFRecoveryContinuationPolicy.action(exhaustion: exhaustion,
            live: isCurrentLiveStream, trailer: isTrailer,
            explicitPick: currentPickWasExplicit, resumedPlayback: currentPlaybackIsResume)
        guard action != .ordinaryRecovery else { return false }
        // A timeout retains requested transport intent, not a fabricated confirmed-position receipt.
        let resume = resumeOverride.map { recoveryResumeTarget(confirmedPositionOverride: $0) }
            ?? exhaustion.target
        midPlayFailureOwner = loadToken
        resumeSeconds = resume
        resumeIsMidPlayRecovery = true
        hasStartedPlaying = false
        autoRetryTask?.cancel(); autoRetryTask = nil
        loadTimeout?.cancel(); loadTimeout = nil
        recoveryDeadline?.cancel(); recoveryDeadline = nil
        reconnecting = false
        loadErrorMsg = "This source stopped near the seek position. Choose another source or retry."
        DiagnosticsLog.log("player", "seek recovery exhausted; retaining episode and resume intent")
        if action == .tryAlternateSource,
           hopToNextSource(reason: "seek recovery exhausted", resumeOverride: resume) { return true }
        (coordinator.player as? MPVMetalViewController)?.parkAfterExhaustedSeekEOF(exhaustion)
        presentTerminalLoadFailure()
        return true
    }

    /// Preserve the actual play head, reopen the existing bounded recovery ladder, and spend its separate
    /// mid-play budget. First-frame success resets the startup budget, so that alone cannot bound repeated
    /// frame-then-die failures. Exhaustion hops sources for the same episode, then ends on the error overlay.
    private func handleMidPlayFailure(_ failureMessage: String, loadToken: PlayerLoadToken?,
                                      resumeOverride: Double? = nil) {
        // Once per load, and FAIL-CLOSED on a missing token: with no token this cannot tell a second error on
        // the same mount from a first one on a fresh mount, and doing nothing is exactly the pre-wave-1
        // behavior for a mid-play error, so the unprovable case costs no regression.
        guard let failureOwner = loadToken ?? coordinator.player?.activeLoadToken,
              midPlayFailureOwner != failureOwner else { return }
        midPlayFailureOwner = failureOwner
        let resume = recoveryResumeTarget(confirmedPositionOverride: resumeOverride)
        midPlayRecoveryCount += 1
        resumeSeconds = resume
        resumeIsMidPlayRecovery = true   // a live play head, not a stored offset: maybeResume must honor it near the end
        hasStartedPlaying = false
        guard midPlayRecoveryCount <= maxMidPlayRecoveries else {
            DiagnosticsLog.log(
                "player",
                "mid-play endFileError class=\(safeFailureClass(failureMessage)) x\(midPlayRecoveryCount) on one mount -> hop instead of another reload, at \(Int(resume))s"
            )
            loadErrorMsg = failureMessage
            reconnecting = false
            if !hopToNextSource(reason: "mid-play failure budget spent", resumeOverride: resume) {
                presentTerminalLoadFailure()
            }
            return
        }
        DiagnosticsLog.log(
            "player",
            "mid-play endFileError class=\(safeFailureClass(failureMessage)) -> recovery ladder at \(Int(resume))s (\(midPlayRecoveryCount)/\(maxMidPlayRecoveries))"
        )
        handleLoadFailure(failureMessage)
    }

    private func handleLoadFailure(_ msg: String) {
        guard !hasStartedPlaying, !loadFailed else { return }
        loadErrorMsg = msg
        if isTorrentPlayback {
            // The engine simply isn't warm yet; quick mpv retries just burn out.
            warmUpTorrent()
            return
        }
        if isCurrentLiveStream {
            scheduleLiveStreamReconnect(reason: "load failure: \(msg)")
            return
        }
        if DVPlaybackPolicy.isSourceCapabilityMismatch(msg) {
            reconnecting = false
            if recoverCurrentNativeDebridLink(reason: msg) { return }
            if currentPickWasExplicit && !currentPlaybackIsResume {
                presentTerminalLoadFailure()
                return
            }
            if hopToNextSource(reason: msg) { return }
            presentTerminalLoadFailure()
            return
        }
        guard autoRetryCount < maxAutoRetries, BadSourceAutoRetrySetting.isEnabled() else {
            reconnecting = false
            // Honor an explicit user pick: a hard failure after the in-place retries surfaces a clear
            // "choose another source" error instead of silently hopping to a different (often lower-quality)
            // source. Only the auto path (Watch Now) dead-ends this way. A Continue-Watching RESUME is NOT a
            // manual pick: its stored debrid link expires, so a hard failure must fall through to the failover
            // hop + fresh-sources wait below (get the viewer watching) rather than dead-ending on the overlay.
            if recoverCurrentNativeDebridLink(reason: msg) { return }
            if currentPickWasExplicit && !currentPlaybackIsResume {
                if let message = MediaServerResolve.playbackFailure(selected: curSourceStream?.mediaServerPlaybackURL, active: curURL) {
                    loadErrorMsg = message
                } else if loadErrorMsg.isEmpty {
                    loadErrorMsg = "This source didn't load. Choose another source."
                }
                presentTerminalLoadFailure()
                return
            }
            // The single native-debrid fresh-link chance was consumed above. If it could not prove a usable
            // replacement, the existing explicit terminal / auto-hop policy owns the next step.
            if hopToNextSource(reason: "load failed: \(msg)") { return }
            // CW-resume of a debrid/direct stream whose stored link expired (debrid URLs are time-limited):
            // HomeView.directResume kicks off a background reload of the title's streams, but they may not
            // have arrived yet. Wait briefly for them and retry the hop to a FRESH source, rather than
            // dead-ending on the "sources didn't load" overlay. One wait-cycle per playback, non-torrent only.
            if curMeta != nil, !isTorrentPlayback, !awaitedFreshSources, BadSourceAutoRetrySetting.isEnabled() {
                awaitedFreshSources = true
                withAnimation { reconnecting = true }
                autoRetryTask?.cancel()
                let waitGeneration = sourceSwitchGeneration
                let waitEpisode = episodeSwitchGeneration
                let waitMedia = coordinator.player?.activeLoadToken
                autoRetryTask = Task { @MainActor in
                    for _ in 0 ..< 16 {   // up to ~4s for the background stream load to land
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled, !leftPlayback,
                              waitGeneration == sourceSwitchGeneration, waitEpisode == episodeSwitchGeneration,
                              waitMedia == coordinator.player?.activeLoadToken,
                              playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return }
                        guard BadSourceAutoRetrySetting.isEnabled() else { break }
                        if hopToNextSource(reason: "fresh sources after wait") { reconnecting = false; return }
                    }
                    reconnecting = false
                    presentTerminalLoadFailure()
                }
                return
            }
            presentTerminalLoadFailure()
            return
        }
        autoRetryCount += 1
        buffering = true
        withAnimation { reconnecting = true }
        autoRetryTask?.cancel()
        autoRetryTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(autoRetryBackoff))
            guard !Task.isCancelled, !hasStartedPlaying, !loadFailed else { return }
            if !BadSourceAutoRetrySetting.isEnabled() {
                guard !leftPlayback, playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return }
                handleLoadFailure(msg)
                return
            }
            retryLoad(resetAutoRetries: false)
        }
    }

    // A local input failure is not evidence against the selected source. The watchdog
    // and the terminal event share the same one-shot retry before the first frame.
    private func retryBufferedInputIfNeeded(owner: PlayerLoadToken?) -> Bool {
        guard let owner, let player = coordinator.player,
              player is AVPlayerEngineController || player is MPVMetalViewController || isAetherEngineActive,
              player.activeLoadToken == owner,
              finalTransportFallback.takeFallback(failedOwner: owner, hasStartedPlaying: hasStartedPlaying)
        else { return false }
        DiagnosticsLog.log("binge", "buffered video failed, reopening original source")
        retryLoad(resetAutoRetries: false)
        return true
    }

    /// Reload the current stream. Manual retries and fresh loads reset the auto-recovery budget; the
    /// auto-retry path passes `false` so its bounded count keeps counting down toward the overlay.
    private func retryLoad(resetAutoRetries: Bool = true) {
        guard playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return }
        let mountedRef = pendingAdvance == nil ? curDebridRef : pendingAdvance?.debridRef
        if !resetAutoRetries, decodedQualityGateApplies, !isCurrentLiveStream, downloadedPlayback == nil,
           mountedRef == nil, !curIsTorrent, !WatchedRelease.admitsDirectURL(curURL ?? url) {
            reconnecting = false
            loadErrorMsg = "This link expired. Choose a source to continue."
            presentTerminalLoadFailure()
            return
        }
        if mountedRef?.nativeUsenetLease?.isClosed == true {
            loadErrorMsg = "Choose a source to start a new playback session."
            presentTerminalLoadFailure()
            return
        }
        autoRetryTask?.cancel()
        let resume = recoveryResumeTarget()
        let recoveryOwner = coordinator.player?.activeLoadToken ?? terminalRetiredAssetSanityOwner
        let audioChoice = captureSelectedAudioChoice()
        // A second retry can arrive before the first replacement publishes any tracks.
        let subtitleChoice = userPickedSubtitle ? (pendingSubtitleReapply ?? captureSubtitleChoice()) : nil
        let previousURL = curURL
        let replacementURL = liveMountURL()
        prepareRawTorrentAfterLoopbackRebind(from: previousURL, to: replacementURL)
        let issuedToken = loadIntoPlayer(replacementURL ?? url, headers: curHeaders, live: isCurrentLiveStream,
                                         resumeOrigin: resume, preservingAbandonedResume: true,
                                         recoveryOwner: recoveryOwner, audioRecoveryOwner: recoveryOwner)
        guard issuedToken != nil else {
            // No new mount owns these resets or a load timeout. The previous surface, position,
            // selections and first-frame state remain authoritative until a replacement is accepted.
            DiagnosticsLog.log("playback", "retry load refused: retaining current surface")
            return
        }
        if resetAutoRetries { autoRetryCount = 0; reconnecting = false; bufferGraceUsed = 0; lastBufferedAtWatchdog = -1; recoveryDeadline?.cancel(); recoveryDeadline = nil }
        pendingAudioReapply = audioChoice
        pendingSubtitleReapply = subtitleChoice
        userPickedSubtitle = subtitleChoice != nil
        avToMPVHandoffBlocked = false
        withAnimation { loadFailed = false }
        bufferedTime = 0   // reload: clear the buffered-ahead band until the demuxer re-reports
        buffering = true; hasStartedPlaying = false; appliedResume = false; appliedAutoTracks = false; autoAddonSubTried = false; addonSubsResolveTried = false; appliedVolume = false; appliedSize = false; loadErrorMsg = ""; pendingLibmpvResumeSeek = nil
        invalidateSubtitlePresentationForReplacement()
        subtitleLoadingURL = nil   // self-heal: a subtitle load stranded by the old engine must not gate the reload's picks
        curURL = replacementURL   // self-heal a drifted embedded-server port before replaying the mount
        startLoadTimeout()
    }

    /// Live HLS providers sometimes surface a transient playlist reload failure as EOF
    /// instead of an mpv error. For VOD EOF means "finished"; for live streams it means
    /// reconnect to the playlist rather than marking watched and closing the player.
    private func handleLiveStreamEOF() -> Bool {
        guard isCurrentLiveStream else { return false }
        scheduleLiveStreamReconnect(reason: "EOF")
        return true
    }

    private func scheduleLiveStreamReconnect(reason: String) {
        buffering = true
        withAnimation { reconnecting = true }
        plog.info("live stream \(reason, privacy: .public), reconnecting")
        DiagnosticsLog.log("player", "live stream \(reason), reconnecting")
        autoRetryTask?.cancel()
        autoRetryTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.5))
            guard !Task.isCancelled else { return }
            retryLoad(resetAutoRetries: false)
        }
    }

    /// Pull external subtitles for the playing title from the account's subtitle add-ons,
    /// once per episode. Movies query by their id; episodes by id:season:episode.
    private func fetchAddonSubtitles(retryFailures: Bool = false) {
        guard !leftPlayback, let m = curMeta, let player = coordinator.player, let load = player.activeLoadToken,
              let applicationEpoch = LegacyWatchOwnership.captureApplicationEpoch() else { return }
        let target = playbackMutationTarget
        let credential = CredentialScopeRegistry.shared.capture()
        guard target.stillOwnsCurrentContext(core: core) else { return }
        // Some engines expose an additional native-mount lifetime; their retired same-token mount
        // must not publish. Engines without that optional capability still use their real load token.
        let loadLifetime = player.captureSubtitleContributionLoad(for: load)
        let owner = AddonSubtitleFetchOwner(player: ObjectIdentifier(player), load: load, target: target,
            credential: credential, applicationEpoch: applicationEpoch,
            query: .init(type: m.type, libraryID: m.libraryId, videoID: m.videoId))
        if addonSubsOwner != owner || addonSubsLoadLifetime?.isCurrent == false {
            addonSubsOwner = owner; addonSubsLoadLifetime = loadLifetime
            mountedForcedFiles = .init()
            addonSubsRequests.reset(); addonSubsKey = ""
            addonSubsResolution.reset(); addonSubsResolveTried = false
            addonSubs = []; addedSubURLs = []
            refreshAddonSubtitleRows()
        }
        let sources = SubtitleAddonService.installedSources(engine: core.addons, account: account.addons)
        guard !sources.isEmpty else {
            addonSubsRequests.updateSources([]); addonSubs = []
            refreshAddonSubtitleRows()
            return
        }
        guard addonSubsResolution.pending == nil else { return }
        if m.libraryId.lowercased().hasPrefix("tmdb:"),
           CommunityTrickplay.cachedIMDbID(for: m.libraryId) == nil,
           !addonSubsResolveTried {
            addonSubsResolveTried = true
            guard let request = addonSubsResolution.begin(query: owner.query) else { return }
            Task { @MainActor in
                _ = await CommunityTrickplay.resolveIMDbID(rawId: m.libraryId, seriesHint: m.season != nil)
                guard !Task.isCancelled, !leftPlayback, addonSubsOwner == owner, addonSubsResolution.pending == request,
                      player === coordinator.player, player.activeLoadToken == load,
                      loadLifetime?.isCurrent != false, target.stillOwnsCurrentContext(core: core),
                      curMeta?.type == m.type, curMeta?.videoId == m.videoId, curMeta?.libraryId == m.libraryId,
                      CredentialScopeRegistry.shared.isCurrent(credential),
                      LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch) else { return }
                guard addonSubsResolution.finish(request, currentQuery: owner.query) else { return }
                fetchAddonSubtitles(retryFailures: retryFailures)
                fetchPooledSubtitles()
            }
            return
        }
        let effectiveVideoId = SubtitleRequestMetadata.effectiveVideoID(
            libraryID: m.libraryId, videoID: m.videoId,
            cachedIMDbID: CommunityTrickplay.cachedIMDbID(for: m.libraryId))
        let metadata = currentStream?.behaviorHints?.subtitleMetadata ?? .init()
        let key = metadata.resourcePath(type: m.type, videoID: effectiveVideoId)
        if addonSubsKey != key {
            addonSubsKey = key; addonSubsRequests.reset()
            addonSubs = []; addedSubURLs = []
        }
        let request = addonSubsRequests.begin(key: key, sources: sources, retryFailures: retryFailures)
        addonSubs = addonSubsRequests.subtitles
        refreshAddonSubtitleRows()
        guard let request else { return }
        Task { @MainActor in
            let outcome = await SubtitleAddonService.fetchOutcome(sources: request.sources, type: m.type,
                videoId: effectiveVideoId, metadata: metadata)
            guard !Task.isCancelled, !leftPlayback, addonSubsOwner == owner, addonSubsKey == key,
                  player === coordinator.player, player.activeLoadToken == load,
                  loadLifetime?.isCurrent != false, target.stillOwnsCurrentContext(core: core),
                  curMeta?.type == m.type, curMeta?.videoId == m.videoId, curMeta?.libraryId == m.libraryId,
                  (currentStream?.behaviorHints?.subtitleMetadata ?? .init()) == metadata,
                  CredentialScopeRegistry.shared.isCurrent(credential),
                  LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch) else { return }
            let currentSources = SubtitleAddonService.installedSources(engine: core.addons, account: account.addons)
            addonSubsRequests.updateSources(currentSources)
            guard addonSubsRequests.finish(request, outcome: outcome) else { return }
            addonSubs = addonSubsRequests.subtitles
            VXProbe.log("subs", "add-on subtitles listed count=\(addonSubs.count) sources=\(currentSources.count) failed_sources=\(addonSubsRequests.failedSourceCount)")
            refreshAddonSubtitleRows()
            autoSelectAddonSubtitleIfNeeded()
            // A roster that completed while this request ran may introduce a NEW source. Ordinary
            // reconciliation never retries failed sources and stops once all current sources are known.
            fetchAddonSubtitles()
        }
    }

    @discardableResult
    private func selectPlaybackAudio(_ id: Int, offered: [MPVTrack], owner: PlayerLoadToken?,
                                     viewer: PlaybackMutationTarget) -> Bool {
        guard !leftPlayback, viewer == playbackMutationTarget, viewer.stillOwnsCurrentContext(core: core),
              let owner, coordinator.player?.activeLoadToken == owner,
              let row = offered.first(where: { $0.id == id && $0.isSelectable }),
              let track = coordinator.player?.audioAndSubtitleTracks().audio.first(where: {
                  $0.isSelectable && $0.id == id && $0.lang == row.lang && $0.title == row.title
              }) else { return false }
        issuedAudio = .init(owner: owner, track: track)
        pendingAudioReapply = nil
        pendingAutomaticAudioLanguage = nil
        suppressRapidBufferingRecovery(reason: "user audio track")
        optimisticSelect(type: "audio", id: id); coordinator.player?.setAudioTrack(id); refreshTracksSoon()
        rememberSeriesAudio(track.lang, explicit: true)
        return true
    }

    private func selectPrimarySubtitleTrack(_ id: Int, language: String) {
        invalidateSubtitleAlignmentPresentation()
        if let player = coordinator.player, let local = infusePreviewTracks.file(id, on: player) {
            userPickedSubtitle = true
            pendingSubtitleReapply = nil
            bindSubtitleTiming()
            subtitleTiming.didMount(subtitleKey: local.subtitleKey, kind: .file,
                                    url: local.marker.absoluteString, eligible: false, mount: nil)
            player.setSubtitleTrack(id)
            refreshTracksSoon()
            return
        }
        userPickedSubtitle = true
        pendingSubtitleReapply = nil
        suppressRapidBufferingRecovery(reason: id < 0 ? "user subtitle off" : "user embedded subtitle")
        rememberSeriesSubtitle(off: id < 0, track: subtitleTracks.first(where: { $0.id == id }), kind: .embedded)
        optimisticSelect(type: "sub", id: id)
        // The delay is reset to the new track's saved or original timing before the track is selected, so its
        // first cue never shows with the delay of the subtitle before it. Mirror of PlayerScreen.
        noteEmbeddedSubtitleTiming(id)
        coordinator.player?.setSubtitleTrack(id)
        refreshTracksSoon()
        VXProbe.event("subs", "subs selected \(language)")
    }

    private func selectPrimaryPooledSubtitle(_ sub: SubtitlePoolClient.PooledSubtitle) {
        invalidateSubtitleAlignmentPresentation()
        userPickedSubtitle = true
        pendingSubtitleReapply = nil
        suppressRapidBufferingRecovery(reason: "user pooled subtitle")
        seriesSubtitleHold.clear()
        SeriesSubtitleMemory.recordOn(seriesKey: seriesSubtitleMemoryKey ?? "", language: sub.lang, kind: .community, forced: false)
        selectPooledSubtitle(sub)
    }

    /// The series key for the per-profile subtitle memory, nil once this playback no longer owns the active
    /// profile: the store is read through the ACTIVE profile, so a player that outlived a profile or account
    /// switch would otherwise record its pick for, or follow the choice of, another profile. Mirror of PlayerScreen.
    private var seriesSubtitleMemoryKey: String? {
        guard !leftPlayback, playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return nil }
        return seriesStickyKey
    }

    /// The viewer's explicit primary subtitle pick for this show, so the next episode follows it. Series only,
    /// like the source memory; automatic selections never reach this. Mirror of PlayerScreen.
    private func rememberSeriesSubtitle(off: Bool, track: MPVTrack?, kind: SeriesSubtitleChoice.Kind) {
        guard let series = seriesSubtitleMemoryKey else { return }
        seriesSubtitleHold.clear()
        if off {
            SeriesSubtitleMemory.recordOff(seriesKey: series)
        } else if let track, let player = coordinator.player,
                  let file = mountedForcedFiles.forcedFile(track: track.id, series: series, player: player) {
            SeriesSubtitleMemory.recordOn(seriesKey: series, language: file.language, kind: .addon, forced: true,
                                          forcedInstallation: file.installation)
        } else {
            SeriesSubtitleMemory.recordOn(seriesKey: series, language: track?.lang, kind: kind,
                                          forced: track.map { $0.forced || $0.title.lowercased().contains("forced") } ?? false)
        }
    }

    /// Per-series subtitle memory for this show; movies keep the global policy. Mirror of PlayerScreen.
    private func subtitleLoadDecision(_ preferences: TrackPreferences) -> SubtitleLoadDecision {
        SeriesSubtitleContinuity.decide(
            audio: audioTracks, subtitles: subtitleTracks, preferences: preferences,
            memory: seriesSubtitleHold.memory(series: seriesSubtitleMemoryKey, load: coordinator.player?.activeLoadToken,
                current: seriesSubtitleMemoryKey.flatMap { SeriesSubtitleMemory.choice(for: $0) }),
            preferAddonSubtitles: TrackPreferences.prefersAddonSubtitles)
    }

    private func togglePreferredSubtitle() -> Bool {
        guard hasStartedPlaying, !leftPlayback, !loadFailed, !refinding, !showOptions,
              !stillWatching, !showStreamQR, !showWatchParty, !scrubbing,
              pendingAdvance == nil, supersededAdvance == nil, !hasUncommittedIssuedMedia,
              subtitleLoadingURL == nil, pendingSubtitleReapply == nil,
              let player = coordinator.player, player.activeLoadToken != nil else { return false }
        let preferences = TrackPreferences.current
        let tracks = player.tracks(ofType: "sub")
        let activeLanguage = player.alignedExternalSubtitle?.lang ?? selectedAetherExternalSubtitle?.lang
            ?? TrackSelector.primarySubtitleLanguage(
                in: tracks, primaryID: player.supportsSecondarySubtitles ? player.primarySubtitleID : nil)
        let secondaryID = player.secondarySubtitleID
        let primaryCandidates = tracks.filter { $0.id != secondaryID }
        let heldHiddenID = player.hiddenPrimarySubtitleID
        let availableAddon = addonSubs.filter { !addedSubURLs.contains($0.url) || isAetherEngineActive }
        let availablePooled = MoatConsent.contributeAndConsume && VortXSyncManager.shared.isSignedIn
            ? pooledSubs.filter { $0.contentKey == communityContentKey &&
                (!addedPooledIDs.contains($0.id) || isAetherEngineActive) }
            : []
        for language in preferences.subtitleLanguages {
            if let activeLanguage, TrackSelector.matches(activeLanguage, language) {
                selectPrimarySubtitleTrack(-1, language: "off")
                return true
            }
            // The held hidden track turns on with a visibility switch; any other track would write `sid`.
            let loaded = SeriesSubtitleContinuity.toggleOnTrack(
                primaryCandidates, language: language, rejectTerms: preferences.rejectTerms,
                heldHiddenID: heldHiddenID)
            let addon = TrackSelector.preferredSubtitle(in: availableAddon, languages: [language], language: \.lang)
            if let addon, TrackPreferences.prefersAddonSubtitles || loaded == nil {
                selectAddonSubtitle(addon)
                return true
            }
            if let loaded {
                selectPrimarySubtitleTrack(loaded.id, language: langName(loaded.lang))
                return true
            }
            if let sibling = NetworkShareCaptionSelection.preferred(availableShareCaptions,
                    preferences: preferences, language: language) {
                selectShareCaption(sibling)
                return true
            }
            if let pooled = TrackSelector.preferredSubtitle(in: availablePooled, languages: [language], language: \.lang) {
                selectPrimaryPooledSubtitle(pooled)
                return true
            }
        }
        return false
    }

    /// Auto-load an ADD-ON subtitle in the user's preferred language when the container itself has none.
    /// The embedded auto-select (autoSelectTracks) already honors the preference chain for EMBEDDED tracks;
    /// this is the missing half: a title whose file carries no track in the chain used to end "subs selected
    /// off (auto)" even when an installed subtitle add-on had the language. Fires at most once per load
    /// (latched), never overrides an already-selected track or a manual pick, respects the off/forced-only
    /// policies via TrackSelector.wantsExternalSubtitle, and fails soft: a download failure just leaves
    /// subtitles off exactly as before.
    private func autoSelectAddonSubtitleIfNeeded() {
        guard appliedAutoTracks, !autoAddonSubTried, !userPickedSubtitle,
              !(addonSubs.isEmpty && pooledSubs.isEmpty), subtitleLoadingURL == nil else { return }
        // Whether to pull an add-on sub is decided ENTIRELY by wantsExternalSubtitle (does any EMBEDDED track
        // match the preferred language chain). A stale or off-chain embedded selection must NOT short-circuit
        // this: a default English track being auto-selected while the viewer wants Turkish was latching the
        // add-on fetch off, missing the exact case the feature exists for. wantsExternalSubtitle already keeps
        // a real chain match (returns false) and respects the off / forced-only policies.
        let prefs = TrackPreferences.current
        // The series memory overrides the policy here too: a remembered Off never fetches, and a remembered
        // language this file lacks is fetched in exactly that language even where the policy would veto it.
        let decision = subtitleLoadDecision(prefs)
        let external = SeriesSubtitleContinuity.externalLanguages(
            decision.external,
            policyWants: {
                TrackSelector.wantsExternalSubtitle(audio: audioTracks, subtitles: subtitleTracks, preferences: prefs,
                                                    preferAddonSubtitles: TrackPreferences.prefersAddonSubtitles)
            },
            policyLanguages: prefs.subtitleLanguages)
        let installedOnly = external == nil
        let episodeAudio = incomingEpisodeChoice?.audioLanguage
        let languages: [String]
        let pick: AddonSubtitle?
        if let installation = decision.forcedInstallation {
            guard PlayerAutomaticCaptionChoice.enabled else { return }
            languages = []
            pick = PlayerAutomaticCaptionChoice.rememberedForced(in: addonSubs, installation: installation,
                series: seriesSubtitleMemoryKey, rejected: prefs.rejectTerms)
        } else {
            guard let requested = external ?? SeriesSubtitleContinuity.installedDialogueLanguages(
                decision.external, audio: audioTracks, subtitles: subtitleTracks, preferences: prefs,
                episodeAudioLanguage: episodeAudio) else {
                autoAddonSubTried = true
                return
            }
            languages = requested
            pick = TrackSelector.preferredSubtitle(in: addonSubs, languages: languages, language: \.lang)
        }
        if let sub = pick {
            if PlayerAutomaticCaptionChoice.enabled, !isTrailer, !isCurrentLiveStream, downloadedPlayback == nil,
               let owner = addonSubsOwner,
               let player = coordinator.player, let revision = player.subtitleAlignmentRevision {
                let request = UUID(), epoch = subtitlePresentationEpoch, inventory = addonSubs
                let audio = audioTracks, subtitles = subtitleTracks
                automaticCaptionRequest = request
                let apply: @MainActor (AddonSubtitle) -> Void = { chosen in
                    guard automaticCaptionRequest == request, !isTrailer, !isCurrentLiveStream, downloadedPlayback == nil,
                          !installedOnly || (PlayerAutomaticCaptionChoice.enabled && pendingSubtitleReapply == nil &&
                              incomingEpisodeChoice?.audioLanguage == episodeAudio &&
                              PlayerAutomaticCaptionChoice.currentViewer(owner.target, core: core)),
                          !leftPlayback, appliedAutoTracks,
                          owner.target == playbackMutationTarget, addonSubsOwner == owner,
                          addonSubsLoadLifetime?.isCurrent != false, !userPickedSubtitle, !autoAddonSubTried,
                          ObjectIdentifier(player) == owner.player, player === coordinator.player,
                          player.activeLoadToken == owner.load, player.subtitleAlignmentRevision == revision,
                          subtitlePresentationEpoch == epoch, addonSubs == inventory,
                          audioTracks == audio, subtitleTracks == subtitles, subtitleLoadDecision(prefs) == decision,
                          CredentialScopeRegistry.shared.isCurrent(owner.credential),
                          LegacyWatchOwnership.applicationEpochIsCurrent(owner.applicationEpoch) else { return }
                    selectAddonSubtitle(chosen, automatic: true)
                }
                if decision.forcedInstallation != nil { apply(sub); return }
                if PlayerAutomaticCaptionChoice.begin(offers: inventory, fallback: sub,
                    languages: languages, preferences: prefs, target: owner.target, core: core, completion: apply) { return }
                if installedOnly { apply(sub) }
            }
            guard !installedOnly else { return }
            selectAddonSubtitle(sub, automatic: true)
            return
        }
        guard !installedOnly else { return }
        // Tier 2 - community-pooled subtitles, when no add-on had the chain language. Same tolerant match.
        let pooledPick = TrackSelector.preferredSubtitle(in: pooledSubs, languages: languages, language: \.lang)
        if let sub = pooledPick {
            autoAddonSubTried = true
            VXProbe.event("subs", "subs selected \(langName(sub.lang)) (community auto)")
            selectPooledSubtitle(sub, auto: true)   // shared path: moat-gated bytes -> owned automatic selection -> addedPooledIDs
            return
        }
        // No chain match. Latch only once BOTH async lists have arrived (each completion re-calls this), so a
        // pooled list landing after an empty add-on list still gets its turn.
        if !addonSubs.isEmpty && !pooledSubs.isEmpty { autoAddonSubTried = true }
    }

    // MARK: - Community subtitles (pool + sync + embedded upload)

    /// Build the community content key for a supplied metadata identity. The caller can use a staged episode
    /// identity before it is published, while the live property below keeps the existing runtime live gate.
    private func communityContentKey(for targetMeta: PlaybackMeta?) -> String? {
        guard let m = targetMeta, !LiveTypes.contains(m.type) else { return nil }
        // A tmdb-backed play carries a `tmdb:` library id; feeding it straight into contentKey mints a bogus
        // `tt<tmdb-number>` via the bare-digit fallback. Route those through the persistent tmdb->tt resolver
        // cache instead: nil until it resolves (the whole community path no-ops rather than running under a wrong
        // identity), then the correct tt key. fetchAddonSubtitles' post-resolve fetchPooledSubtitles() re-keys it.
        if m.libraryId.lowercased().hasPrefix("tmdb:") {
            guard let tt = CommunityTrickplay.cachedIMDbID(for: m.libraryId) else { return nil }
            return SubtitleReleaseFingerprint.contentKey(imdbId: tt, season: m.season, episode: m.episode)
        }
        return SubtitleReleaseFingerprint.contentKey(imdbId: m.libraryId, season: m.season, episode: m.episode)
    }

    /// The pool content key for the published current media. Runtime live playback keeps the community path
    /// disabled even when its metadata resembles a normal title.
    private var communityContentKey: String? {
        guard !isCurrentLiveStream else { return nil }
        return communityContentKey(for: curMeta)
    }

    /// Stable local timing scope. It requires the actual stream's release description and never falls back to
    /// a URL, title, duration, or display label when that authority is absent.
    private func subtitleTimingScope(for targetMeta: PlaybackMeta?, stream: CoreStream?) -> SubtitleTimingScope? {
        guard let contentKey = communityContentKey(for: targetMeta),
              let stream else { return nil }
        let releaseDescription = StreamRanking.signature(stream)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !releaseDescription.isEmpty,
              releaseDescription.caseInsensitiveCompare("unknown") != .orderedSame else {
            return nil
        }
        let releaseFingerprint = SubtitleReleaseFingerprint.releaseFingerprint(releaseName: releaseDescription)
        return SubtitleTimingScope(contentKey: contentKey, releaseFingerprint: releaseFingerprint)
    }

    /// Establish a local scope when metadata or the actual source becomes authoritative. A late identity fill
    /// may establish a previously nil scope, but it never clears timing or advances the timing generation.
    private func establishSubtitleTimingScopeIfAvailable() {
        guard pendingAdvance == nil else { return }
        guard subtitleTimingScope == nil else { return }
        subtitleTimingScope = subtitleTimingScope(
            for: curMeta,
            stream: curSourceStream ?? currentStream
        )
        subtitleTiming.updateScope(subtitleTimingScope, profile: subtitleTimingProfile)
    }

    /// The active profile the saved subtitle timings belong to.
    private var subtitleTimingProfile: String? { ProfileStore.shared.activeID?.uuidString }

    /// Admit a true source or episode replacement at the accepted-load boundary: a new timing load (rule 6).
    /// Preservation paths do not call this helper, so their timing load and generation remain intact; their
    /// subtitle reaches the coordinator again when it is mounted on the new player.
    private func acceptSubtitleTimingReplacement(
        scope: SubtitleTimingScope?,
        clearNewEngineDelay: Bool = true
    ) {
        offsetCaptureTask?.cancel()
        offsetCaptureTask = nil
        subtitleTimingGeneration &+= 1
        subtitleTimingScope = scope
        bindSubtitleTiming()
        subtitleTiming.didLoad(scope: scope, profile: subtitleTimingProfile, resetsDelay: clearNewEngineDelay)
    }

    /// A replacement staged behind a pending episode advance: the playing subtitle's timing ends and the delay
    /// returns to zero now; the staged scope arrives with the commit.
    private func startPendingSubtitleTimingLoad() {
        bindSubtitleTiming()
        subtitleTiming.didLoad(scope: nil, profile: subtitleTimingProfile, resetsDelay: true)
    }

    /// Points the timing coordinator at the current player: its mounted and verdict events, and the effect
    /// handler below. Cheap when the player is unchanged, so every timing entry point calls it first.
    private func bindSubtitleTiming() {
        guard let player = coordinator.player else { return }
        let timing = subtitleTiming
        let sink: PlayerSubtitleTimingSink = { event in timing.didReceive(event) }
        player.subtitleTimingSink = sink
        subtitleTiming.bind(subtitleTimingPort(for: player), player: player)
    }

    /// The timing coordinator's effect handler, and the only place this surface writes the subtitle delay.
    /// libmpv confirms its zero write and runs the automatic attempt; an external file always has a delay, an
    /// embedded track has one where the player says so (AVPlayer has none); a player without a confirmed reset
    /// reports its plain zero write as done.
    private func subtitleTimingPort(for player: any PlayerEngine) -> SubtitleTimingPlayerPort {
        let canCheck = player is MPVMetalViewController
        let delayAvailable: @MainActor (SubtitleMountKind) -> Bool = { kind in
            kind.isExternal || player.subtitleDelayAvailable
        }
        let cancelAttempt: @MainActor () -> Void = {
            guard let request = subtitleTimingAttemptRequest else { return }
            subtitleTimingAttemptRequest = nil
            player.cancelAutomaticSubtitleAlignment(ifRequestGeneration: request)
        }
        let resetDelay: @MainActor (@escaping SubtitleTimingDone) -> Void = { done in
            if canCheck {
                player.resetSubtitleDelay(completion: done)
            } else {
                player.setSubDelay(0)
                done(true)
            }
        }
        let applyDelay: @MainActor (Double) -> Void = { seconds in
            player.setSubDelay(seconds)
        }
        let reselect: @MainActor (SubtitleMountID) -> Bool = { id in
            if player.reselectMountedSubtitle(id) { return true }
            guard id.base == .original else { return false }
            // The original file stays the selected track under a drawn correction; a zero write retires it.
            player.setSubDelay(0)
            return true
        }
        let adoptOriginal: @MainActor (String, SubtitleMountID) -> Void = { url, id in
            player.adoptMountedSubtitle(url: url, as: id)
        }
        let postCommunity: @MainActor (Double) -> Void = { seconds in
            captureSubOffset(seconds)
        }
        let retainedReference: @MainActor () -> PlayerSubtitleReferenceSnapshot? = {
            player.retainedSubtitleReference
        }
        return SubtitleTimingPlayerPort(canCheck: canCheck, postsCommunity: true, delayAvailable: delayAvailable,
                                        cancelAttempt: cancelAttempt, resetDelay: resetDelay, applyDelay: applyDelay,
                                        reselect: reselect, adoptOriginal: adoptOriginal, postCommunity: postCommunity,
                                        retainedReference: retainedReference)
    }

    /// Mounts the current pick's prepared timing files (its engine corrected file, a frame rate fix) for the
    /// timing coordinator. libmpv only: elsewhere nil, so the frame rate fix is not offered and a saved one is
    /// not restored. Every mount keeps the pick's own fences: the same player, load and presentation.
    private func subtitleTimingPreparedMount(player: any PlayerEngine, title: String, lang: String,
                                             permits: @escaping @MainActor () -> Bool) -> SubtitleTimingPreparedMountAction? {
        guard player is MPVMetalViewController else { return nil }
        let prepare: SubtitleTimingPreparedMountAction = { file, id, done in
            guard player === coordinator.player, permits() else {
                done(nil)
                return
            }
            _ = player.mountPreparedLocalSubtitle(file, mount: id, title: title, lang: lang, sourcePermit: nil, completion: done)
        }
        return prepare
    }

    /// Puts a prepared external subtitle on screen for the timing coordinator. With an attempt number the
    /// player mounts the original file, reports it mounted, then runs the automatic attempt. Without one,
    /// libmpv mounts the original file and never aligns; the other players have one local mount and take it.
    /// Without an attempt nothing may retime the file: AVPlayer aligns on its own whenever it holds an owner
    /// and reports no verdict, so it is handed none. Aether never aligns and keeps its owner for its renderer.
    private func mountTimedLocalSubtitle(
        _ source: PlayerLocalSubtitleSource,
        subtitleKey: String,
        title: String,
        lang: String,
        owner: PlayerSubtitleAlignmentOwner?,
        load: PlayerLoadToken,
        player: any PlayerEngine,
        attempt: Int?,
        completion: @escaping (PlayerExternalSubtitleSelectionResult) -> Void
    ) -> UInt64? {
        let alignmentOwner: PlayerSubtitleAlignmentOwner? = attempt == nil && player is AVPlayerEngineController
            ? nil : owner
        if attempt != nil || !(player is MPVMetalViewController) {
            // The coordinator's own delay reset (and Back to automatic's reselect) run between the pick and this
            // mount and move the alignment revision. The pick's fences are its player, load and presentation,
            // which the caller checked, so each run is admitted at the revision the player has now.
            guard let revision = player.subtitleAlignmentRevision else {
                completion(.superseded)
                return nil
            }
            let request = player.selectLocalExternalSubtitleAutomatically(source,
                title: title, lang: lang, owner: alignmentOwner,
                expectedLoad: load, expectedRevision: revision, completion: completion)
            subtitleTimingAttemptRequest = attempt == nil ? nil : request
            return request
        }
        guard source.permitsUse(), let prepared = source.preparedNativeSubtitle(),
              let file = subtitleTiming.makeLocalFile(prepared.data, format: prepared.format) else {
            completion(.failed)
            return nil
        }
        let finish = SubtitleTimingCompletion(completion)
        let mounted: @MainActor @Sendable (Int?) -> Void = { track in
            finish.run(track == nil ? .failed : .selectedWithoutAlignment)
        }
        return player.mountPreparedLocalSubtitle(file, mount: SubtitleMountID(subtitleKey: subtitleKey, base: .original),
            title: title, lang: lang, sourcePermit: source.permitsUse, completion: mounted)
    }

    /// The loading row ends once the file is on screen, before its automatic attempt has finished.
    private func releaseSubtitleLoading(_ marker: String) {
        guard subtitleLoadingURL == marker else { return }
        subtitleLoadingURL = nil
        refreshAddonSubtitleRows()
    }

    /// An embedded pick, an automatic embedded choice or Off reaches the timing coordinator (rules 1 and 6).
    private func noteEmbeddedSubtitleTiming(_ id: Int) {
        bindSubtitleTiming()
        guard id >= 0, let track = subtitleTracks.first(where: { $0.id == id }) else {
            subtitleTiming.subtitleEnded()
            return
        }
        let subtitleKey = SubtitleTimingCoordinator.embeddedKey(language: track.lang, title: track.title)
        subtitleTiming.didMount(subtitleKey: subtitleKey, kind: .embedded, url: nil, mount: nil)
    }

    private func seriesSubtitleRows() -> [OptionRow] {
        let target = playbackMutationTarget
        guard let series = seriesSubtitleMemoryKey, let load = coordinator.player?.activeLoadToken,
              let offer = core.seriesSubtitleOffer(series: series, target: target) else { return [] }
        var result = [OptionRow(label: "This series across devices", isHeader: true)]
        for action in offer.choice.actions {
            let item = offer.choice.row(action)
            result.append(OptionRow(accessibilityID: "seriesSubtitle.\(action.rawValue)", label: item.label, detail: item.detail) {
                Task { @MainActor in
                    let note = await core.performSeriesSubtitleAction(action, offer: offer, holdForCurrentLoad: { original in
                        seriesSubtitleHold.freeze(original, series: series, load: load)
                    }) {
                        playbackMutationTarget == target && coordinator.player?.activeLoadToken == load
                            && seriesSubtitleMemoryKey == series
                    }
                    guard let note, playbackMutationTarget == target, coordinator.player?.activeLoadToken == load,
                          seriesSubtitleMemoryKey == series else { return }
                    showEngineNote(note)
                    if showOptions, panelKind == .subtitleSettings { refreshPanelRowsPreservingAccessibilityFocus() }
                }
            })
        }
        return result
    }

    /// The subtitle Timing page: the machine's status lines, drawn as status rows, and its rows (design 5.10).
    private func subtitleTimingRows() -> [OptionRow] {
        bindSubtitleTiming()
        var rows: [OptionRow] = [OptionRow(label: SubtitleTimingContract.H_TIMING.text, isHeader: true)]
        let page = subtitleTiming.page()
        for line in page.lines { rows.append(timingStatusRow(line)) }
        for row in page.rows {
            rows.append(OptionRow(accessibilityID: "timing.\(row.rawValue)", label: row.copy.text,
                                  detail: subtitleTiming.detail(for: row)) {
                switch row {
                case .line:
                    subtitleTiming.openLineTool(paused: isPaused, positionMs: subtitleTimingPositionMs)
                case .tap:
                    closePanel()   // the ear bar sits over the picture, never inside the panel (design S3)
                    subtitleTiming.openEarTool(form: .remote)
                default:
                    if let step = row.stepSeconds { adjustSubDelay(step) } else { subtitleTiming.perform(row) }
                }
            })
            // The frame rate list opens under its row: Off, then the six ratios (design 5.10, R_RATIO).
            guard row == .ratio else { continue }
            for choice in subtitleTiming.ratioChoices() {
                rows.append(OptionRow(accessibilityID: "timing.\(choice.id)", label: choice.label,
                                      isSelected: choice.selected) { subtitleTiming.chooseRatio(choice.ratio) })
            }
        }
        return rows
    }

    /// A Timing status line (design 5.10): read only and skipped by focus like a header, but drawn as plain
    /// text, never capitalised, up to two lines.
    private func timingStatusRow(_ line: SubtitleTimingLine) -> OptionRow {
        OptionRow(accessibilityID: "timing.status.\(line.id)", label: line.text, isHeader: true, isStatus: true)
    }

    /// The line picker, shown in place of the Timing page's rows while it is open (design S3).
    private var timingLinePicker: SubtitleLinePicker? {
        panelKind == .subtitleSettings ? subtitleTiming.linePicker : nil
    }

    /// The live position for the hand tools: the engine's own, else the last reported time.
    private var subtitleTimingPositionMs: Int64 {
        let live = coordinator.player?.editionPositionSeconds ?? 0
        return SubtitleTimingCoordinator.positionMs(seconds: live > 0 ? live : currentTime)
    }

    /// The line picker's Pause control, also on the remote's play and pause key. A pause made here is the
    /// tool's own, so a pick after it resumes playback; it never pauses by itself.
    private func toggleForLineTool() {
        if !playbackDeadlineClock.isPaused {
            subtitleTiming.playbackPaused(atMs: subtitleTimingPositionMs, byTool: true)
        }
        viewerToggle()
    }

    private func pickTimingLine(_ index: Int) {
        guard let picker = timingLinePicker else { return }
        subtitleTiming.compareLine(index, from: picker.presentation)
    }

    private func finishTimingComparison(_ id: UUID, _ apply: Bool) {
        let allowed = apply && acceptsPlayerCommand(withPanel: true) && !leftPlayback &&
            playbackMutationTarget.stillOwnsCurrentContext(core: core) && playbackDeadlineClock.isPaused
        if subtitleTiming.finishComparison(id, apply: allowed) { viewerToggle() }
    }

    /// Up and Down move through the lines, Select picks the one in focus (or pauses while the picker waits for
    /// a pause), Left types a search on the system keyboard once the lines are listed, and Back clears a search
    /// before it returns to the Timing page with no change (`SubtitleLinePickerRemote`).
    private func handleLinePickerPress(_ type: UIPress.PressType) {
        guard let picker = timingLinePicker, let press = linePickerPress(type) else { return }
        performLinePickerAction(SubtitleLinePickerRemote.action(for: press, in: picker))
    }

    private func linePickerPress(_ type: UIPress.PressType) -> SubtitleLinePickerRemote.Press? {
        switch type {
        case .upArrow: return .up
        case .downArrow: return .down
        case .leftArrow: return .left
        case .rightArrow: return .right
        case .select: return .select
        case .playPause: return .playPause
        case .menu: return .back
        default: return nil
        }
    }

    /// One line picker action, from the remote or from VoiceOver.
    private func performLinePickerAction(_ action: SubtitleLinePickerRemote.Action) {
        switch action {
        case .none: break
        case .moveFocus(let step): subtitleTiming.moveLineFocus(step)
        case .playPause: toggleForLineTool()
        case .pick(let index): pickTimingLine(index)
        case .focusComparison(let id, let apply): subtitleTiming.focusComparison(id, apply: apply)
        case .finishComparison(let id, let apply): finishTimingComparison(id, apply)
        case .openSearch(let words):
            lineSearchEntry = RemoteCatcher.TextEntry(id: UUID(), text: words,
                                                      prompt: SubtitleLinePickerRemote.searchPrompt)
        case .clearSearch: subtitleTiming.searchLines("")
        case .close:
            lineSearchEntry = nil
            subtitleTiming.closeTool(.line)
        }
    }

    /// The words typed so far: the picker lists the lines holding them and keeps the viewer's line while it
    /// matches. Words for a picker that closed meanwhile are dropped.
    private func lineSearchTyped(_ words: String) {
        guard timingLinePicker != nil else { return }
        subtitleTiming.searchLines(words)
    }

    /// The keyboard went away (done, cancelled, or never opened): the next Left opens a new one.
    private func lineSearchEnded(_ id: UUID) {
        if lineSearchEntry?.id == id { lineSearchEntry = nil }
        noteInteraction()
    }

    /// The remote's way into the line search, under the lines: Left opens the keyboard. VoiceOver reads the
    /// search control in the picker's own list instead.
    private func lineSearchHint(_ text: String) -> some View {
        HStack(spacing: Theme.Space.xs) {
            Image(systemName: "chevron.left")
            Text(text)
        }
        .font(Theme.Typography.label)
        .foregroundStyle(Theme.Palette.textTertiary)
        .accessibilityHidden(true)
    }

    /// One control: Select marks, twice, then answers "Which came first?" with Left and Right choosing. Back
    /// closes the bar with no change; play and pause still work and cancel a mark waiting for its pair.
    private func handleEarBarPress(_ type: UIPress.PressType) {
        guard let ear = subtitleTiming.earTool else { return }
        switch type {
        case .menu: subtitleTiming.closeTool(.ear)
        case .playPause: viewerToggle()
        case .leftArrow: subtitleTiming.moveEarAnswer(-1)
        case .rightArrow: subtitleTiming.moveEarAnswer(1)
        case .select:
            if ear.awaitsAnswer { subtitleTiming.earAnswer(ear.focusedAnswer) } else { subtitleTiming.earPress(.mark) }
        default: break
        }
    }

    /// Clear only the request whose presentation UUID still owns the shared loading row.
    private func clearAddonSubtitlePreparation(presentationID: UUID, url: String) -> Bool {
        guard subtitleAlignmentPresentation?.id == presentationID else { return false }
        // Do not cancel the source permit after a successful mount; the engine owns its revision lifetime.
        addonSubtitlePreparationTask = nil
        subtitleAlignmentPresentation = nil
        if subtitleLoadingURL == url { subtitleLoadingURL = nil }
        return true
    }

    private func refreshAddonSubtitleRows() {
        if showOptions, panelShowsSubtitleList { refreshPanelRowsPreservingAccessibilityFocus() }
    }

    private var availableShareCaptions: [NetworkShareSubtitle] {
        guard curMeta == nil, let shareCaptions,
              shareCaptions.permits(curURL ?? url, target: playbackMutationTarget) else { return [] }
        return shareCaptions.choices
    }

    private func selectShareCaption(_ choice: NetworkShareSubtitle) {
        guard let shareCaptions, availableShareCaptions.contains(choice), let player = coordinator.player else { return }
        bindSubtitleTiming()
        invalidateSubtitleAlignmentPresentation()
        guard let pick = NetworkShareCaptionSelection(captions: shareCaptions, player: player,
                                                       target: playbackMutationTarget) else {
            subtitleTiming.viewerFileNotice(SubtitleTimingContract.N_FILE_UNREADABLE)
            return
        }
        userPickedSubtitle = true
        pendingSubtitleReapply = nil
        subtitlePoolRequests.invalidate()
        let request = pick.presentation
        subtitlePresentationEpoch = request.id
        subtitleAlignmentPresentation = request
        subtitleLoadingURL = request.url
        addonSubtitlePreparationTask = pick.start(choice, timing: subtitleTiming, presented: {
            player === coordinator.player && subtitlePresentationEpoch == request.id &&
                curMeta == nil && shareCaptions.permits(curURL ?? url, target: playbackMutationTarget)
        }, mount: { source, key, title, done in
            mountTimedLocalSubtitle(source, subtitleKey: key, title: title, lang: choice.language ?? "", owner: pick.owner,
                                    load: pick.load, player: player, attempt: nil, completion: done)
        }, registered: { generation in
            if subtitleAlignmentPresentation?.id == request.id { subtitleAlignmentPresentation?.requestGeneration = generation }
        }, finished: {
            if clearAddonSubtitlePreparation(presentationID: request.id, url: request.url) { refreshAddonSubtitleRows() }
        })
    }

    private func startAddonSubtitlePreparation(
        _ subtitle: AddonSubtitle,
        presentation: SubtitleAlignmentPresentationRequest,
        player: any PlayerEngine,
        load: PlayerLoadToken,
        loadLifetime: SubtitlePoolClient.ContributionLoad,
        revision: UInt64,
        target: PlaybackMutationTarget,
        owner: PlayerSubtitleAlignmentOwner?,
        videoID: String?,
        credential: CredentialScopeRegistry.Capture,
        applicationEpoch: UUID,
        failure: (@MainActor () -> Void)?,
        onPrepared: @escaping @MainActor (PlayerLocalSubtitleSource,
            SubtitleEmbeddedExtractor.TimingWindowCancellation) -> Void
    ) {
        let cancellation = presentation.preparationCancellation
        let permit = AddonSubtitleFileClient.FreshnessPermit(for: subtitle) {
            !cancellation.isCancelled && loadLifetime.isCurrent
                && CredentialScopeRegistry.shared.isCurrent(credential)
                && LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch)
        }
        let task = Task { @MainActor in
            do {
                let file = try await AddonSubtitleFileClient.fetch(subtitle, permit: permit)
                let current = !cancellation.isCancelled
                    && subtitleAlignmentPresentation?.id == presentation.id
                    && subtitlePresentationEpoch == presentation.id
                    && subtitleLoadingURL == subtitle.url
                    && player === coordinator.player
                    && player.activeLoadToken == load
                    && loadLifetime.isCurrent
                    && player.subtitleAlignmentRevision == revision
                    && target.stillOwnsCurrentContext(core: core)
                    && curMeta?.videoId == videoID
                    && CredentialScopeRegistry.shared.isCurrent(credential)
                    && LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch)
                    && (owner.map { $0.applicationEpoch == applicationEpoch && $0.account == credential } ?? true)
                guard current else {
                    presentation.preparationCancellation.cancel()
                    if clearAddonSubtitlePreparation(presentationID: presentation.id, url: subtitle.url) {
                        refreshAddonSubtitleRows()
                    }
                    return
                }
                guard let source = PlayerLocalSubtitleSource.installedAddon(file) else {
                    presentation.preparationCancellation.cancel()
                    guard clearAddonSubtitlePreparation(presentationID: presentation.id, url: subtitle.url) else { return }
                    failure?()
                    refreshAddonSubtitleRows()
                    return
                }
                addonSubtitlePreparationTask = nil
                onPrepared(source, cancellation)
            } catch {
                guard subtitleAlignmentPresentation?.id == presentation.id else { return }
                let current = !cancellation.isCancelled
                    && subtitlePresentationEpoch == presentation.id
                    && subtitleLoadingURL == subtitle.url
                    && player === coordinator.player
                    && player.activeLoadToken == load
                    && loadLifetime.isCurrent
                    && player.subtitleAlignmentRevision == revision
                    && target.stillOwnsCurrentContext(core: core)
                    && curMeta?.videoId == videoID
                    && CredentialScopeRegistry.shared.isCurrent(credential)
                    && LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch)
                    && (owner.map { $0.applicationEpoch == applicationEpoch && $0.account == credential } ?? true)
                if !current { presentation.preparationCancellation.cancel() }
                guard clearAddonSubtitlePreparation(presentationID: presentation.id, url: subtitle.url) else { return }
                if current { failure?() }
                refreshAddonSubtitleRows()
            }
        }
        addonSubtitlePreparationTask = task
    }

    /// Retire only the pending presentation and original engine request. Same-URL successor work is never cleared.
    private func invalidateSubtitleAlignmentPresentation() {
        addonSubtitlePreparationTask?.cancel()
        addonSubtitlePreparationTask = nil
        guard let original = subtitleAlignmentPresentation else { return }
        original.preparationCancellation.cancel()
        subtitleAlignmentPresentation = nil
        subtitlePresentationEpoch = UUID()
        if subtitleLoadingURL == original.url { subtitleLoadingURL = nil }
        if let request = original.requestGeneration {
            original.player?.cancelAutomaticSubtitleAlignment(ifRequestGeneration: request)
        }
    }

    private func invalidateSubtitlePresentationForReplacement() {
        embeddedContributionLoad?.retire(); embeddedContributionLoad = nil
        embeddedContributionTask?.cancel(); embeddedContributionTask = nil
        invalidateSubtitleAlignmentPresentation()
        subtitlePresentationEpoch = UUID()
        subtitlePoolRequests.invalidate()
        subtitleLoadingURL = nil
    }

    /// Normal manual and preferred-language picks share the same original selection transaction.
    /// Capture owner/load/presentation before alignment or ordinary mounting can change the primary.
    private func selectAddonSubtitle(_ sub: AddonSubtitle, automatic: Bool = false) {
        if automatic {
            guard !autoAddonSubTried, !userPickedSubtitle, subtitleLoadingURL == nil else { return }
        } else {
            invalidateSubtitleAlignmentPresentation()
        }
        guard subtitleLoadingURL == nil, let player = coordinator.player,
              let load = player.activeLoadToken else { return }
        bindSubtitleTiming()
        let subtitleKey = SubtitleTimingCoordinator.addonKey(url: sub.url)
        let restoringForced = automatic && AutomaticCaptionChoice.isForced(sub.releaseName, explicit: sub.forced)
        let target = playbackMutationTarget
        guard target.stillOwnsCurrentContext(core: core) else {
            if !automatic {
                showEngineNote(PlayerExternalSubtitleSelectionResult.failed.failureMessage ?? String(localized: "Subtitle failed to load"))
            }
            return
        }
        guard let loadLifetime = player.captureSubtitleContributionLoad(for: load),
              let revision = player.subtitleAlignmentRevision,
              let applicationEpoch = LegacyWatchOwnership.captureApplicationEpoch() else {
            if !automatic {
                showEngineNote(PlayerExternalSubtitleSelectionResult.failed.failureMessage ?? String(localized: "Subtitle failed to load"))
            }
            return
        }
        let credential = CredentialScopeRegistry.shared.capture()
        let owner = PlayerSubtitleAlignmentOwner.capture(core: core, target: target)
        guard !(player is MPVMetalViewController) || owner != nil,
              owner.map({ $0.applicationEpoch == applicationEpoch && $0.account == credential }) ?? true else {
            if !automatic {
                showEngineNote(PlayerExternalSubtitleSelectionResult.failed.failureMessage ?? String(localized: "Subtitle failed to load"))
            }
            return
        }
        if automatic {
            autoAddonSubTried = true
        } else {
            userPickedSubtitle = true
            pendingSubtitleReapply = nil
            seriesSubtitleHold.clear()
            let series = seriesSubtitleMemoryKey
            SeriesSubtitleMemory.recordOn(seriesKey: series ?? "", language: sub.lang, kind: .addon,
                forced: AutomaticCaptionChoice.isForced(sub.releaseName, explicit: sub.forced),
                forcedInstallation: PlayerAutomaticCaptionChoice.forcedInstallation(sub, series: series))
        }
        let video = curMeta?.videoId
        let presentation = SubtitleAlignmentPresentationRequest(player: player, url: sub.url,
            selectsRequestedFile: true)
        subtitlePresentationEpoch = presentation.id
        subtitleAlignmentPresentation = presentation
        if restoringForced { subtitlePoolRequests.invalidateSelection() }
        else { subtitlePoolRequests.invalidate() }
        if !automatic { suppressRapidBufferingRecovery(reason: "user external subtitle") }
        subtitleLoadingURL = sub.url
        refreshAddonSubtitleRows()
        // Assigned, not a ternary: Xcode 26 infers `automatic ? nil : { ... }` as a non-isolated closure and
        // rejects its conversion to the main-actor parameter.
        var failure: (@MainActor () -> Void)?
        if !automatic {
            failure = {
                self.showEngineNote(PlayerExternalSubtitleSelectionResult.failed.failureMessage ?? String(localized: "Subtitle failed to load"))
            }
        }
        startAddonSubtitlePreparation(sub, presentation: presentation, player: player, load: load,
            loadLifetime: loadLifetime, revision: revision, target: target, owner: owner,
            videoID: video, credential: credential, applicationEpoch: applicationEpoch,
            failure: failure) { source, cancellation in
                let marker = sub.url
                // The first run belongs to this pick's preparation; a later run (back to automatic) needs only
                // this pick to still own the player, the load and the subtitle presentation.
                let mount: SubtitleTimingMountAction = { attempt, done in
                    guard player === self.coordinator.player,
                          self.permitsSubtitlePublication(loadToken: load, videoID: video,
                            presentationID: presentation.id) else {
                        done(false)
                        return
                    }
                    let request = self.mountTimedLocalSubtitle(source, subtitleKey: subtitleKey,
                        title: sub.displayTitle, lang: sub.lang, owner: owner, load: load,
                        player: player, attempt: attempt) { result in
                        let firstRun = self.subtitleAlignmentPresentation?.id == presentation.id
                        let mayPublish = !cancellation.isCancelled
                            && player === self.coordinator.player
                            && self.permitsSubtitlePublication(loadToken: load, videoID: video,
                                presentationID: presentation.id)
                            && loadLifetime.isCurrent
                            && target.stillOwnsCurrentContext(core: self.core)
                            && CredentialScopeRegistry.shared.isCurrent(credential)
                            && LegacyWatchOwnership.applicationEpochIsCurrent(applicationEpoch)
                            && (owner.map { LegacyWatchOwnership.applicationEpochIsCurrent($0.applicationEpoch) && $0.account == credential } ?? true)
                        if firstRun {
                            _ = self.clearAddonSubtitlePreparation(presentationID: presentation.id, url: sub.url)
                        }
                        guard mayPublish else { done(false); self.refreshAddonSubtitleRows(); return }
                        done(result.succeeded)
                        if case .selectedWithoutAlignment = result {
                            self.addedSubURLs.insert(sub.url)
                            if !restoringForced {
                                self.subtitlePoolRequests.invalidate()
                                self.fetchPooledSubtitles()
                            }
                        }
                        // Successful UI completion does not revoke the source permit held by the engine.
                        if firstRun, !automatic, let message = result.failureMessage {
                            self.showEngineNote(message)
                        }
                        self.refreshAddonSubtitleRows()
                    }
                    if self.subtitleAlignmentPresentation?.id == presentation.id {
                        self.subtitleAlignmentPresentation?.requestGeneration = request
                        self.addonSubtitlePreparationTask = nil
                    }
                }
                let mounted: @MainActor () -> Void = {
                    if player === self.coordinator.player, loadLifetime.isCurrent {
                        self.mountedForcedFiles.record(sub, identity: source.identityURL, key: subtitleKey,
                            series: self.seriesSubtitleMemoryKey, player: player, lifetime: loadLifetime)
                    }
                    self.releaseSubtitleLoading(marker)
                }
                let permits: @MainActor () -> Bool = {
                    self.permitsSubtitlePublication(loadToken: load, videoID: video, presentationID: presentation.id)
                }
                let prepare = self.subtitleTimingPreparedMount(player: player, title: sub.displayTitle, lang: sub.lang,
                                                               permits: permits)
                let candidates: SubtitleCandidateProvider = {
                    guard !restoringForced else { return [] }
                    return SubtitleTimingGates.candidates(failedKey: subtitleKey, language: sub.lang, addon: self.addonSubs,
                        pooled: self.pooledSubs, communityContentKey: self.communityContentKey, player: player, load: load)
                }
                self.subtitleTiming.didMount(subtitleKey: subtitleKey, kind: .addon,
                    url: source.identityURL.absoluteString, mount: mount, onMounted: mounted,
                    prepare: prepare, cues: source.subtitleTimingCues, language: sub.lang, candidates: candidates)
            }
    }

    private var infuseCaptionScope: InfuseSelectedCaption.Scope? {
        guard !leftPlayback, !switchingEpisode, !isTrailer, !isTorrentPlayback,
              !hasUncommittedIssuedMedia, pendingAdvance == nil, supersededAdvance == nil,
              hasStartedPlaying, !curIsLive, audioSidecarURL == nil, downloadedPlayback == nil,
              curDebridRef == nil, curSourceStream?.mediaServerPlaybackURL == nil, curHeaders?.isEmpty ?? true,
              let load = coordinator.player?.activeLoadToken, assetSanityAttempt.isAccepted(owner: load),
              playbackMutationTarget.stillOwnsCurrentContext(core: core),
              !ProfileStore.shared.needsPicker, ProfileStore.shared.pickerPresentation().pinChallenge == nil,
              let profile = ProfileStore.shared.active, !profile.isKids, !ProfileStore.activeIsKids(),
              case .native(let binding?) = playbackMutationTarget, binding.profileID == profile.id,
              let stream = curURL, stream.scheme == "https", stream.query == nil,
              ReceiverURLPolicy.permits(stream) else { return nil }
        return .init(viewer: playbackMutationTarget, session: playbackSessionID, source: sourceSwitchGeneration,
                     episode: episodeSwitchGeneration, video: curMeta?.videoId, stream: stream, load: load)
    }

    private var selectedInfuseCaption: InfuseSelectedCaption? {
        guard let caption = infuseCaption, caption.scope == infuseCaptionScope,
              caption.presentation == subtitlePresentationEpoch, subtitleLoadingURL == nil,
              pendingSubtitleReapply == nil, let player = coordinator.player,
              caption.selected(in: player) else { return nil }
        return caption
    }

    private func previewInfuseCaption() {
        guard let scope = infuseCaptionScope, let player = coordinator.player,
              let owner = PlayerSubtitleAlignmentOwner.capture(core: core, target: scope.viewer) else { return }
        let previous = subtitlePresentationEpoch, route = UUID()
        externalRouteGeneration = route
        infuseCaptionRequest = InfuseCaptionPicker.request(scope: scope, player: player, timing: subtitleTiming,
            owner: owner, current: { pending in
                externalRouteGeneration == route && scope == infuseCaptionScope
                    && player === coordinator.player && player.secondarySubtitleID < 0
                    && pendingSubtitleReapply == nil && subtitlePresentationEpoch == (pending ?? previous)
                    && (pending != nil || subtitleLoadingURL == nil)
            }, begin: { presentation in
                bindSubtitleTiming()
                invalidateSubtitleAlignmentPresentation()
                subtitlePoolRequests.invalidate()
                infuseCaption = nil
                userPickedSubtitle = true
                subtitleAlignmentPresentation = presentation
                subtitlePresentationEpoch = presentation.id
                subtitleLoadingURL = presentation.url
            }, register: { id, generation in
                if subtitleAlignmentPresentation?.id == id {
                    subtitleAlignmentPresentation?.requestGeneration = generation
                }
            }, finish: { id, selected in
                guard subtitlePresentationEpoch == id, subtitleAlignmentPresentation?.id == id else { return }
                subtitleAlignmentPresentation = nil
                subtitleLoadingURL = nil
                guard scope == infuseCaptionScope, player === coordinator.player else { return }
                infuseCaption = selected
                if let selected { infusePreviewTracks.remember(selected, on: player) }
                let message = selectedInfuseCaption != nil
                    ? "Public subtitles selected. Open Play in to send them to Infuse."
                    : (selected == nil ? "Could not select those subtitles. Playback stays in VortX."
                                      : "Subtitles selected for local playback.")
                showEngineNote(message)
                refreshTracksSoon()
            })
    }

    private func permitsSubtitlePublication(loadToken: PlayerLoadToken?, videoID: String?,
                                            presentationID: UUID) -> Bool {
        guard subtitlePresentationEpoch == presentationID,
              let loadToken, coordinator.player?.activeLoadToken == loadToken else { return false }
        return curMeta?.videoId == videoID
    }

    /// The release name for the fingerprint: the playing stream's display name / release text.
    private var communityReleaseName: String? {
        if let s = currentStream { return sourceLabel(s) }
        return curTitle.isEmpty ? nil : curTitle
    }

    /// Build (or rebuild) the one release fingerprint for this playback session, keyed on the active URL so a
    /// source switch recomputes it. `force` rebuilds even when the key is unchanged (e.g. once the real
    /// duration/fps land). Kept consistent so fetch/upload/offset all agree.
    private func refreshSubFingerprint(force: Bool = false) {
        let key = (curURL ?? url).absoluteString
        if !force, key == subFingerprintKey, subFingerprint != nil { return }
        subFingerprintKey = key
        let fps = coordinator.player?.containerFrameRate() ?? 0
        let dur = coordinator.player?.editionDurationSeconds() ?? duration
        subFingerprint = SubtitleReleaseFingerprint.releaseFingerprint(
            frameRate: fps > 0 ? fps : nil,
            durationSecs: dur > 0 ? dur : nil,
            releaseName: communityReleaseName)
    }

    /// P2/P3: fetch pooled community subtitles + the learned sync offset for this title, then (P3) seed the
    /// offset onto the player once. Gated + fail-soft inside the client. De-duped per content key + fingerprint.
    private func fetchPooledSubtitles() {
        guard assetSanityAttempt.isAccepted(
            owner: coordinator.player?.activeLoadToken
        ) else { return }
        guard let contentKey = communityContentKey else { return }
        establishSubtitleTimingScopeIfAvailable()
        refreshSubFingerprint()
        let fp = subFingerprint
        let poolTimingScope = SubtitleTimingScope(contentKey: contentKey, releaseFingerprint: fp)
        let capturedTimingGeneration = subtitleTimingGeneration
        let key = "\(contentKey)#\(fp ?? "")"
        guard let requestID = subtitlePoolRequests.beginFetch(dedupeKey: key) else { return }
        Task { @MainActor in
            // SERVE moat gate: the pooled-subtitle READ is login-only on the worker (no VortX sign-in -> empty
            // list, the pool "shows nothing" bug). Thread the real account flag like SourceIndexClient does, so a
            // signed-in device stamps X-VX-Moat and the worker serves the pool.
            let signedIn = VortXSyncManager.shared.isSignedIn
            let publicationFence = SubtitlePoolClient.PublicationFence(contentKey: contentKey)
            let result = await SubtitlePoolClient.fetchPooled(contentKey: contentKey, lang: nil, fingerprint: fp,
                                                              isSignedIn: signedIn)
            let mayPublish = publicationFence.permits(
                currentContentKey: communityContentKey,
                isSignedIn: VortXSyncManager.shared.isSignedIn
            )
            guard mayPublish else {
                subtitlePoolRequests.finishFetch(requestID, published: false)
                return
            }
            guard subtitlePoolRequests.finishFetch(requestID, published: true) else { return }
            pooledSubs = result.subs
            VXProbe.log("subs", "subs pooled n=\(result.subs.count)")
            if pendingSubtitleReapply != nil {
                autoSelectTracks(applyAutomaticSelections: false)
            }
            // The pooled list can land AFTER autoSelectTracks already ran (and after an empty add-on list): give
            // the language-chain auto-select its turn on these candidates too (guards above keep it safe).
            autoSelectAddonSubtitleIfNeeded()
            // P3 seed: offer the community-learned offset to the timing coordinator, which shows it only where no
            // automatic correction applies (held while checking, ignored after a correction; rule 3).
            let timingGenerationMatches = capturedTimingGeneration == subtitleTimingGeneration
            if let poolTimingScope,
               poolTimingScope == SubtitleTimingScope(
                   contentKey: communityContentKey,
                   releaseFingerprint: subFingerprint
               ),
               timingGenerationMatches,
               let offsetMs = result.offsetMs,
               offsetMs != 0 {
                bindSubtitleTiming()
                subtitleTiming.communityShiftArrived(ms: offsetMs)
                VXProbe.log("subs", "community timing offered offset=\(offsetMs)ms")
            }
            if showOptions, panelShowsSubtitleList { refreshPanelRowsPreservingAccessibilityFocus() }
        }
    }

    /// P2: load a pooled subtitle into the player. Every community pick takes the automatic path, so the timing
    /// coordinator checks and corrects a manual pick too (design section 7). `auto`: a background
    /// language-chain pick (autoSelectAddonSubtitleIfNeeded tier 2), which stays quiet on failure.
    private func selectPooledSubtitle(_ sub: SubtitlePoolClient.PooledSubtitle, auto: Bool = false) {
        if !auto {
            invalidateSubtitleAlignmentPresentation()
        }
        selectAutomaticPooledSubtitle(sub, reportFailure: !auto)
    }

    /// Preferred-language pool selection preserves the exact pre-download decision. The pool
    /// supplies immutable authorized bytes; the engine captures its real reference before raw mounting.
    private func selectAutomaticPooledSubtitle(_ sub: SubtitlePoolClient.PooledSubtitle, reportFailure: Bool = false) {
        guard subtitleLoadingURL == nil, communityContentKey == sub.contentKey,
              MoatConsent.contributeAndConsume, VortXSyncManager.shared.isSignedIn,
              let player = coordinator.player, let load = player.activeLoadToken else { return }
        bindSubtitleTiming()
        let subtitleKey = SubtitleTimingCoordinator.poolKey(id: String(sub.id))
        guard let revision = player.subtitleAlignmentRevision else { return }
        let owner = PlayerSubtitleAlignmentOwner.capture(core: core, target: playbackMutationTarget)
        guard !(player is MPVMetalViewController) || owner != nil else { return }
        let marker = sub.url.absoluteString
        let video = curMeta?.videoId
        let presentation = SubtitleAlignmentPresentationRequest(player: player, url: marker,
            selectsRequestedFile: true)
        let admission = PooledSubtitleSelectionPolicy.Admission(engine: ObjectIdentifier(player), load: load,
            revision: revision, presentation: presentation.id)
        let fence = SubtitlePoolClient.PublicationFence(contentKey: sub.contentKey)
        subtitlePresentationEpoch = presentation.id
        subtitleAlignmentPresentation = presentation
        subtitlePoolRequests.invalidate()
        let download = subtitlePoolRequests.beginDownload()
        subtitleLoadingURL = marker
        if showOptions, panelShowsSubtitleList { refreshPanelRowsPreservingAccessibilityFocus() }
        Task { @MainActor in
            let data = await SubtitlePoolClient.downloadData(sub,
                isSignedIn: VortXSyncManager.shared.isSignedIn)
            guard subtitleAlignmentPresentation?.id == presentation.id,
                  subtitlePoolRequests.ownsDownload(download) else {
                _ = subtitlePoolRequests.finishDownload(download)
                return
            }
            let current = admission.permits(engine: ObjectIdentifier(coordinator.player ?? player),
                load: coordinator.player?.activeLoadToken, revision: player.subtitleAlignmentRevision,
                presentation: subtitlePresentationEpoch)
                && player === coordinator.player
                && curMeta?.videoId == video
                && playbackMutationTarget.stillOwnsCurrentContext(core: core)
                && (owner.map { LegacyWatchOwnership.applicationEpochIsCurrent($0.applicationEpoch) } ?? true)
                && fence.permits(currentContentKey: communityContentKey,
                    isSignedIn: VortXSyncManager.shared.isSignedIn)
            guard current, let data,
                  let source = PlayerLocalSubtitleSource(data: data, format: sub.format,
                    identityURL: sub.url, permitsUse: {
                        // Load/content and native owner are checked separately by the engine. This
                        // thread-safe fence preserves the original session/consent generations there.
                        fence.permits(currentContentKey: sub.contentKey, isSignedIn: true)
                    }) else {
                if subtitlePoolRequests.finishDownload(download) {
                    subtitleAlignmentPresentation = nil
                    subtitleLoadingURL = nil
                    if reportFailure, current {
                        showEngineNote(PlayerExternalSubtitleSelectionResult.failed.failureMessage ?? String(localized: "Subtitle failed to load"))
                    }
                    if showOptions, panelShowsSubtitleList { refreshPanelRowsPreservingAccessibilityFocus() }
                }
                return // Manual current failures report once; automatic fallback and superseded requests stay quiet.
            }
            guard let external = subtitlePoolRequests.beginExternal(after: download) else { return }
            // As for add-on picks: the first run finishes this pick's download request; a later run (back to
            // automatic) needs only this pick to still own the player, the load and the subtitle presentation.
            let mount: SubtitleTimingMountAction = { attempt, done in
                guard player === coordinator.player,
                      permitsSubtitlePublication(loadToken: load, videoID: video, presentationID: presentation.id) else {
                    done(false)
                    return
                }
                let request = mountTimedLocalSubtitle(source, subtitleKey: subtitleKey, title: pooledLabel(sub),
                    lang: sub.lang, owner: owner, load: load, player: player,
                    attempt: attempt) { result in
                    let firstRun = subtitleAlignmentPresentation?.id == presentation.id
                    if firstRun {
                        guard subtitlePoolRequests.finishExternal(external) else { done(false); return }
                        subtitleAlignmentPresentation = nil
                        if subtitleLoadingURL == marker { subtitleLoadingURL = nil }
                    }
                    guard player === coordinator.player,
                          permitsSubtitlePublication(loadToken: load, videoID: video, presentationID: presentation.id),
                          playbackMutationTarget.stillOwnsCurrentContext(core: core),
                          owner.map({ LegacyWatchOwnership.applicationEpochIsCurrent($0.applicationEpoch) }) ?? true,
                          fence.permits(currentContentKey: communityContentKey,
                            isSignedIn: VortXSyncManager.shared.isSignedIn) else {
                        done(false)
                        if showOptions, panelShowsSubtitleList { refreshPanelRowsPreservingAccessibilityFocus() }
                        return
                    }
                    done(result.succeeded)
                    if result.succeeded {
                        addedPooledIDs.insert(sub.id)
                    } else if firstRun, reportFailure, case .failed = result {
                        showEngineNote(result.failureMessage ?? String(localized: "Subtitle failed to load"))
                    }
                    if showOptions, panelShowsSubtitleList { refreshPanelRowsPreservingAccessibilityFocus() }
                }
                if subtitleAlignmentPresentation?.id == presentation.id {
                    subtitleAlignmentPresentation?.requestGeneration = request
                }
            }
            let mounted: @MainActor () -> Void = { releaseSubtitleLoading(marker) }
            let permits: @MainActor () -> Bool = {
                permitsSubtitlePublication(loadToken: load, videoID: video, presentationID: presentation.id)
            }
            let prepare = subtitleTimingPreparedMount(player: player, title: pooledLabel(sub), lang: sub.lang,
                                                      permits: permits)
            let candidates: SubtitleCandidateProvider = {
                SubtitleTimingGates.candidates(failedKey: subtitleKey, language: sub.lang, addon: addonSubs,
                    pooled: pooledSubs, communityContentKey: communityContentKey, player: player, load: load)
            }
            subtitleTiming.didMount(subtitleKey: subtitleKey, kind: .pool, url: source.identityURL.absoluteString,
                                    mount: mount, onMounted: mounted, prepare: prepare, cues: source.subtitleTimingCues,
                                    language: sub.lang, candidates: candidates)
        }
    }

    /// The label for a pooled subtitle row: the language name. NO add-on wording (framing rule) - pooled subs
    /// are just "subtitles" with a subtle community provenance shown in the row detail.
    private func pooledLabel(_ sub: SubtitlePoolClient.PooledSubtitle) -> String { langName(sub.lang) }

    /// P3 capture: debounce a hand timing the timing machine allows to be shared (a plain value on the original
    /// file, H2), then submit it to the pool. Gated + fail-soft inside the client.
    private func captureSubOffset(_ seconds: Double) {
        guard !infusePreviewTracks.selected(in: coordinator.player) else { return }
        guard let capturedContentKey = communityContentKey,
              let capturedFingerprint = subFingerprint else { return }
        guard let capturedTimingScope = SubtitleTimingScope(
                  contentKey: capturedContentKey,
                  releaseFingerprint: capturedFingerprint
              ) else { return }
        offsetCaptureTask?.cancel()
        guard seconds.isFinite, abs(seconds) <= SubtitleTimingContract.HAND_MAX_ABS_S else { return }
        let capturedTimingGeneration = subtitleTimingGeneration
        offsetCaptureTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled,
                  capturedTimingGeneration == subtitleTimingGeneration,
                  capturedTimingScope == SubtitleTimingScope(
                      contentKey: communityContentKey,
                      releaseFingerprint: subFingerprint
                  ) else { return }
            let offsetMs = Int((seconds * 1000).rounded())
            await SubtitlePoolClient.postOffset(contentKey: capturedContentKey, lang: "",
                                                fingerprint: capturedFingerprint, offsetMs: offsetMs)
        }
    }

    /// P4: extract the file's own embedded TEXT subtitle tracks off-main and upload each to the pool so users
    /// on a different rip benefit. Best-effort, once per session, never blocks playback; ignores failures.
    /// Donation has separate 64 MiB file / 128 MiB cumulative read / 8-second cooperative budgets.
    /// It contributes only after complete EOF; larger or interrupted work is silently omitted.
    /// LOCAL FILES (finished downloads) ONLY: extraction demuxes the whole container, so on a streamed play it
    /// re-downloaded the entire file next to the player - the Apple TV "remux builds up frame drops and
    /// distorted audio" regression, stacking a further never-cancelled full-file read on every restart and
    /// episode switch. The extractor hard-refuses remote inputs too; checking here skips spawning the task.
    private func uploadEmbeddedSubtitlesIfNeeded() {
        guard !embeddedUploadDone, playbackMutationTarget.stillOwnsCurrentContext(core: core),
              let player = coordinator.player, let token = player.activeLoadToken,
              let originalLoad = player.captureSubtitleContributionLoad(for: token),
              let contentKey = communityContentKey,
              let permit = SubtitlePoolClient.contributionPermit(contentKey: contentKey,
                load: originalLoad) else { return }
        let inputStr = (curURL ?? url).absoluteString
        guard SubtitleEmbeddedExtractor.isLocalFileInput(inputStr) else { return }
        embeddedUploadDone = true
        refreshSubFingerprint()
        let fp = subFingerprint
        let cancellation = SubtitleEmbeddedExtractor.TimingWindowCancellation()
        embeddedContributionTask?.cancel()
        embeddedContributionLoad = originalLoad
        embeddedContributionTask = Task.detached(priority: .utility) {
            await withTaskCancellationHandler {
                guard !Task.isCancelled, permit.isCurrent else { return }
                let tracks = SubtitleEmbeddedExtractor.extractContributionText(input: inputStr,
                    maximumTextBytes: permit.maximumTextBytes, cancellation: cancellation,
                    permitsUse: { permit.isCurrent })
                for track in tracks where track.cueCount > 0 {
                    guard !Task.isCancelled, permit.isCurrent else { return }
                    await SubtitlePoolClient.upload(contentKey: contentKey, lang: track.lang, fingerprint: fp,
                        origin: "embedded", format: track.format, text: track.srt, permit: permit)
                }
            } onCancel: {
                cancellation.cancel()
            }
        }
    }

    /// Contribute the file's REAL audio + subtitle track languages to the community language index with
    /// provenance "container" -- the strongest signal, since these come from libmpv's own track list rather
    /// than a parsed release name. Fires once per session on every play (incl. Continue-Watching / card
    /// resumes that never open the detail view). Resolves a `tmdb:` library id to its `tt` id first so
    /// tmdb-only titles are not dropped. Fail-soft: an unresolvable tmdb id contributes nothing.
    private func contributeContainerLanguagesIfNeeded() {
        guard !langContributeDone, LanguageIndexClient.isEnabled else { return }
        let audio = audioTracks.map { $0.lang }.filter { !$0.isEmpty }
        let subs = subtitleTracks.map { $0.lang }.filter { !$0.isEmpty }
        guard !audio.isEmpty || !subs.isEmpty else { return }
        langContributeDone = true

        // A tmdb-backed play carries a `tmdb:` library id. communityContentKey is now tmdb-safe, but it only
        // reads the resolver CACHE and returns nil on a miss. The language index wants the strongest signal even
        // for a title seen for the first time, so resolve tmdb -> tt HERE (cache, then network) and only fall
        // through to the direct communityContentKey for real tt / other ids.
        if let m = curMeta, !isCurrentLiveStream, m.libraryId.lowercased().hasPrefix("tmdb:") {
            let rawId = m.libraryId
            let season = m.season, episode = m.episode
            Task.detached(priority: .utility) {
                let tt: String?
                if let cached = CommunityTrickplay.cachedIMDbID(for: rawId) {
                    tt = cached
                } else {
                    tt = await CommunityTrickplay.resolveIMDbID(rawId: rawId, seriesHint: season != nil)
                }
                guard let tt, let contentKey = SubtitleReleaseFingerprint.contentKey(imdbId: tt, season: season, episode: episode) else { return }
                await LanguageIndexClient.contribute(contentKey: contentKey, audioLangs: audio,
                                                     subLangs: subs, provenance: "container")
            }
            return
        }
        if let contentKey = communityContentKey {
            Task.detached(priority: .utility) {
                await LanguageIndexClient.contribute(contentKey: contentKey, audioLangs: audio,
                                                     subLangs: subs, provenance: "container")
            }
            return
        }
        langContributeDone = false   // no resolvable id yet; allow a later retry once tracks/meta firm up
    }

    private var isCurrentLiveStream: Bool { curIsLive && !isTorrentPlayback }
    private var initialLiveMode: Bool { !torrent && isLiveMeta(meta) }

    // MARK: - System Now Playing (#157)

    /// What the Apple TV Control Center card / system transport should show for what is playing RIGHT NOW.
    /// Built from the LIVE identity (`curTitle` / `curMeta`), never the immutable launch props, so a binge
    /// advance or an in-player source hop re-publishes the new episode instead of leaving the card on the
    /// outgoing one. Series carry the show name + season/episode separately; a movie leaves them nil.
    private var nowPlayingItem: NowPlayingItem {
        let m = curMeta ?? meta
        let isSeries = m?.usesSeriesLifecycle == true
        let displayTitle = curTitle.isEmpty ? (m?.name ?? title) : curTitle
        return NowPlayingItem(title: displayTitle,
                              showName: isSeries ? m?.name : nil,
                              season: isSeries ? m?.season : nil,
                              episode: isSeries ? m?.episode : nil,
                              artworkURL: m?.poster,
                              isLive: isCurrentLiveStream)
    }

    /// Push the current position / state to the system Now Playing surface. Cheap and self-throttling
    /// (`NowPlayingPolicy.refreshInterval`), so it is safe on the 4 Hz tick; `force` is for the moments the
    /// system cannot extrapolate, i.e. right after a committed seek.
    ///
    /// Engine-agnostic by construction: it reads only the chrome's own `currentTime` / `duration` /
    /// `isPaused`, which BOTH engines drive through the same property stream, so libmpv and AVPlayer (incl.
    /// the Dolby Vision remux lane) publish identically with no engine branch here.
    ///
    /// `at` overrides the published position for the ONE caller that runs before `currentTime` has been
    /// assigned this tick's value: the first-frame publish. Without it a resumed title publishes 0 and is
    /// only corrected on the next tick, so the card would briefly show the start of a film resumed at 40
    /// minutes.
    private func refreshNowPlaying(at elapsed: Double? = nil, force: Bool = false) {
        guard hasStartedPlaying else { return }
        NowPlayingCenter.update(item: nowPlayingItem,
                                elapsed: elapsed ?? currentTime,
                                duration: duration,
                                paused: isPaused,
                                speed: playSpeed,
                                force: force)
    }

    /// The first load's URL/headers, proxied through the embedded server when the launch stream
    /// declares request headers (same routing as loadIntoPlayer, applied to the initial play).
    private var initialPlayback: (url: URL, headers: [String: String]?) {
        if let h = headers, !h.isEmpty, let proxied = StremioServer.proxiedURL(for: url, headers: h) {
            return (proxied, nil)
        }
        return (url, headers)
    }

    /// The launch tuple remains the normal initial surface input. A user-driven engine replacement may supply
    /// the active tuple first, notably after a native-debrid fresh-link recovery, so the new controller never
    /// opens a URL whose failure already triggered the recovery.
    private var engineSurfacePlayback: (url: URL, headers: [String: String]?) {
        if engineSurfaceUsesActiveTuple {
            return (engineSurfaceURLOverride ?? url, engineSurfaceHeadersOverride)
        }
        return (url, headers)
    }

    /// A fallback surface receives the live source before its controller is constructed. Mounting the immutable
    /// launch tuple first can produce a frame for a previous episode and disarm the wrong watchdog.
    private var mpvSurfacePlayback: (url: URL, headers: [String: String]?, audioSidecar: URL?, live: Bool, isDolbyVision: Bool) {
        let useActiveTuple = avEngineFailed || engineSurfaceUsesActiveTuple
        let activeURL = useActiveTuple ? (curURL ?? url) : url
        let activeHeaders = useActiveTuple ? curHeaders : headers
        let input: (url: URL, headers: [String: String]?)
        if let activeHeaders, !activeHeaders.isEmpty,
           let proxied = StremioServer.proxiedURL(for: activeURL, headers: activeHeaders) {
            input = (proxied, nil)
        } else {
            input = (activeURL, activeHeaders)
        }
        return (
            input.url,
            input.headers,
            activeURL == url ? audioSidecarURL : nil,
            useActiveTuple ? curIsLive : initialLiveMode,
            StreamRanking.isDolbyVision(useActiveTuple ? (curHint ?? sourceHint ?? "") : (sourceHint ?? ""))
        )
    }

    /// Live content carries the live meta types; everything else keeps VOD behavior. The
    /// id-scheme heuristic (any id the skip service can't parse = live) would misclassify
    /// VOD from add-ons with custom id schemes, trapping whole drama catalogs in the live
    /// EOF-reconnect loop so episodes could never finish or auto-advance.
    private func isLiveMeta(_ meta: PlaybackMeta?) -> Bool {
        guard let type = meta?.type else { return false }
        return LiveTypes.contains(type)   // shared definition of "live" (tv / channel / events)
    }

    // MARK: - Skip intro / outro (chapter-derived; AniSkip crowd-sourced timings can feed the same model later)

    private var autoSkipMediaIdentity: String {
        if let m = curMeta ?? meta {
            return "media:\(m.libraryId):\(m.videoId)"
        }
        return "title:\(curTitle)"
    }

    private func refreshAutoSkipSettings() {
        let stored = AutoSkipSettings.delaySeconds()
        guard stored != autoSkipDelaySeconds else { return }
        autoSkipDelaySeconds = stored
        skipPillFocusedCancel = false
        AutoSkipCountdownPolicy.invalidatePending(state: &autoSkipCountdown, position: currentTime)
        // Off removes only the automatic countdown. The segment remains available for an immediate manual
        // Skip action, matching the existing recap/credits behavior and avoiding a stale prompt transition.
        updateCurrentSkip(at: currentTime)
    }

    private func autoSkipRemaining(for segment: SkipSegment) -> Double? {
        guard watchPartyModel?.isFollowing != true, autoSkipDelaySeconds > 0,
              !autoSkipCountdown.isSuppressed(for: segment),
              autoSkipCountdown.activeSegment == AutoSkipSegmentKey(segment: segment) else { return nil }
        return max(0, autoSkipDelaySeconds - autoSkipCountdown.accruedPlaybackSeconds)
    }

    private func cancelAutomaticSkip(_ segment: SkipSegment) {
        guard skipPillSegment == segment else { return }
        AutoSkipCountdownPolicy.cancel(state: &autoSkipCountdown, segment: segment)
        skipPillDismissedSegment = segment
        skipPillFocusedCancel = false
        DiagnosticsLog.log("playback", "automatic skip cancelled kind=\(segment.kind.rawValue) start=\(segment.start)")
    }

    /// The Up Next band owns the credits corner; Watch Credits cancels that segment's automatic seek too.
    private func watchCredits() {
        guard hasStartedPlaying, !loadFailed else { return }
        if let segment = currentSkip, segment.kind == .credits {
            AutoSkipCountdownPolicy.cancel(state: &autoSkipCountdown, segment: segment)
        }
        upNextSuppressed = true
    }

    /// The skip segment the playhead is currently inside, if any. Gated on `hasStartedPlaying` so a stale
    /// segment from the previous file never flashes during a load.
    /// Recompute the active skip span for a playhead value, assigning only on change
    /// so the player body re-renders when the pill appears/disappears, not per tick.
    private func updateCurrentSkip(at time: Double) {
        let skip = hasStartedPlaying ? skipSegments.first { $0.contains(time) } : nil
        let promptAvailable = controlsHidden && !showOptions && !stillWatching && !loadFailed
            && (skip?.kind == .credits || upNextRemaining == nil)
        let decision = AutoSkipCountdownPolicy.advance(
            state: &autoSkipCountdown,
            mediaID: autoSkipMediaIdentity,
            segment: watchPartyModel?.isFollowing == true ? nil : skip,
            position: time,
            duration: duration,
            playbackActive: hasStartedPlaying && !isPaused && !buffering && promptAvailable
                && (skip?.kind != .credits || !upNextSuppressed),
            delaySeconds: autoSkipDelaySeconds
        )
        if case .skip(_, let target, _) = decision, let skip {
            DiagnosticsLog.log(
                "playback",
                String(
                    format: "automatic skip kind=%@ start=%.3fs end=%.3fs observed=%.3fs",
                    skip.kind.rawValue,
                    skip.start,
                    target,
                    time
                )
            )
            issueSeek(to: target, reason: "automatic-skip")
            currentTime = target
            skipPillFocusedCancel = false
            if currentSkip != nil { currentSkip = nil }
            return
        }
        if skip != currentSkip {
            currentSkip = skip
            skipPillFocusedCancel = false
        }
        if let dismissed = skipPillDismissedSegment {
            let insideDismissedSpan = time.isFinite && time >= dismissed.start && time < dismissed.end
            let dismissedKey = skipPillSegmentKey(dismissed)
            let sameResolvedSpan = dismissedKey != nil && skipPillSegmentKey(skip) == dismissedKey
            let temporaryRequestGap = skip == nil && skipLookupRefreshing
            if !insideDismissedSpan || (!sameResolvedSpan && !temporaryRequestGap) {
                skipPillDismissedSegment = nil
            }
        }
    }

    /// Re-resolve skip spans from every available layer (named chapters + crowd timestamps), once the
    /// file's duration is known. The resolver's sanity guards keep any one bad span from mis-skipping.
    private func refreshSkipSegments() {
        let chapters = coordinator.player?.editionChapters() ?? []
        chapterCount = chapters.count   // the Chapters button reads this instead of re-fetching per body pass
        let chapterCandidates = SkipSegments.chapterCandidates(chapters: chapters, duration: duration)
        skipSegments = SegmentResolver.resolve(chapterCandidates + apiSkipCandidates, duration: duration)
        chapterFractions = ChapterMarks.fractions(chapters: chapters, duration: duration)
        updateCurrentSkip(at: currentTime)
    }

    /// Pull crowd-sourced intro/credits spans for the current title (disk-cached, non-blocking): the
    /// pill simply appears once the result lands, normally well before the intro is reached.
    private var currentSkipLookupOwner: SkipLookupRequestOwner<PlayerLoadToken>? {
        guard let m = curMeta, pendingAdvance == nil,
              !isTrailer, !isCurrentLiveStream,
              let loadToken = coordinator.player?.activeLoadToken,
              assetSanityAttempt.isAccepted(owner: loadToken) else { return nil }
        return SkipLookupRequestOwner(libraryId: m.libraryId, videoId: m.videoId, type: m.type,
                                      saved: downloadedPlayback != nil, season: m.season, episode: m.episode,
                                      durationSeconds: duration, sourceGeneration: sourceSwitchGeneration,
                                      loadToken: loadToken)
    }

    private func invalidateSkipLookup() {
        skipFetchTask?.cancel()
        skipFetchTask = nil
        skipFetchOwner = nil
        skipFetchAttempt = nil
        skipEditorIntroEndMs = nil
        if showOptions, panelKind == .skipEditor { refreshPanelRowsPreservingAccessibilityFocus() }
        // This flag records a temporary request-data gap, not a candidate usable for display/seek.
        skipLookupRefreshing = skipPillDismissedSegment != nil
        apiSkipCandidates = []
        refreshSkipSegments()
    }

    private func retireUnusableSkipLookupDuration(loadToken: PlayerLoadToken?, durationSeconds: Double) {
        guard let loadToken, loadToken == coordinator.player?.activeLoadToken,
              pendingAdvance == nil, assetSanityAttempt.isAccepted(owner: loadToken),
              SkipLookupRequestOwner<PlayerLoadToken>.usableMilliseconds(durationSeconds) == nil else { return }
        invalidateSkipLookup()
    }

    private func fetchSkipTimestamps() {
        let contentIdentity = autoSkipMediaIdentity
        if contentIdentity != skipFetchContentIdentity {
            skipFetchContentIdentity = contentIdentity
            skipPillDismissedSegment = nil
            skipLookupRefreshing = false
        }
        AutoSkipCountdownPolicy.bindMedia(&autoSkipCountdown, mediaID: contentIdentity)
        guard let owner = currentSkipLookupOwner else {
            invalidateSkipLookup()
            return
        }
        guard owner.shouldStart(replacing: skipFetchOwner,
                                previousTaskIsCancelled: skipFetchTask?.isCancelled ?? true) else { return }
        invalidateSkipLookup()
        let attempt = UUID()
        skipFetchOwner = owner
        skipFetchAttempt = attempt
        skipFetchTask = Task { @MainActor in
            var completed = false
            defer {
                if !completed, skipFetchAttempt == attempt { invalidateSkipLookup() }
            }
            let found = await SkipTimestampService.candidates(
                imdbId: owner.metaId, season: owner.season, episode: owner.episode,
                durationSeconds: owner.durationSeconds
            )
            guard skipFetchAttempt == attempt, skipFetchOwner == owner,
                  owner.canPublish(current: currentSkipLookupOwner, isCancelled: Task.isCancelled) else { return }
            apiSkipCandidates = found
            skipLookupRefreshing = false
            refreshSkipSegments()
            if showOptions, panelKind == .skipEditor, let editor = skipEditor {
                refreshRecordedIntroEnd(for: editor, owner: owner)
            }
            completed = true
        }
    }

    /// Jump past a skip segment to its end, updating the playhead so the pill clears immediately.
    private func skipTo(_ segment: SkipSegment) {
        guard skipPillSegment == segment, segment.contains(currentTime) else { return }
        AutoSkipCountdownPolicy.complete(state: &autoSkipCountdown, segment: segment)
        skipPillFocusedCancel = false
        issueSeek(to: segment.end, reason: "skip")
        currentTime = segment.end
    }

    /// Seek by `delta` seconds while the chrome is HIDDEN, without revealing the control bar. A direct
    /// relative seek plus a brief cumulative time pill, so quick Left/Right nudges don't force the whole
    /// bar up (the competitor-parity "seek-while-hidden"). No media yet (duration 0) falls back to reveal.
    private func hiddenSeek(_ delta: Double) {
        guard duration > 0 else { showControls(); return }
        seek(delta)
        withAnimation { hiddenSeekDelta = (hiddenSeekDelta ?? 0) + delta }   // accumulate rapid presses
        hiddenSeekTask?.cancel()
        hiddenSeekTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.9))
            guard !Task.isCancelled else { return }
            withAnimation { hiddenSeekDelta = nil }
        }
    }

    /// The seek-amount pill shown bottom-center while seeking with the chrome hidden (mirrors skipPill).
    private func hiddenSeekPill(_ delta: Double) -> some View {
        let s = Int(delta)
        return VStack {
            Spacer()
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: s >= 0 ? "goforward" : "gobackward")
                Text(s >= 0 ? "+\(s)s" : "\(s)s").fontWeight(.semibold).monospacedDigit()
            }
            .padding(.horizontal, Theme.Space.xl).padding(.vertical, Theme.Space.md)
            .foregroundStyle(Theme.Palette.textPrimary)
            // Floating seek feedback over the video: warm toast glass (legible field-weight fill + soft toast
            // shadow), Liquid Glass on tvOS 26, opaque warm fallback under Reduce Transparency. A compact
            // non-interactive notice, like the stats overlay.
            .vortxGlassToast(in: Capsule())
            .padding(.bottom, Theme.Space.screenEdge * 3)
        }
        .transition(.opacity)
    }

    /// The skip pill actually on screen right now - one source of truth shared by the body render
    /// and the remote handler: chrome hidden, a segment active, the Up Next band not owning the
    /// corner, and not Back-dismissed for this segment.
    /// Match dismissal to the countdown's existing full-span identity, not a start-only UI key.
    /// Check representability before using the existing non-failable millisecond-key initializer.
    private func skipPillSegmentKey(_ segment: SkipSegment?) -> AutoSkipSegmentKey? {
        guard let segment, segment.start.isFinite, segment.end.isFinite,
              Int(exactly: (segment.start * 1000).rounded()) != nil,
              Int(exactly: (segment.end * 1000).rounded()) != nil else { return nil }
        return AutoSkipSegmentKey(segment: segment)
    }

    private var skipPillSegment: SkipSegment? {
        guard hasStartedPlaying, !loadFailed, controlsHidden, let seg = currentSkip,
              upNextRemaining == nil, !isCreditsUpNext,
              let key = skipPillSegmentKey(seg),
              key != skipPillSegmentKey(skipPillDismissedSegment),
              !autoSkipCountdown.isSuppressed(for: seg) else { return nil }
        return seg
    }

    /// The "Skip Intro / Skip Outro" pill, bottom-trailing. Shown only while watching (controls hidden);
    /// pressing Select skips it (see `handlePress`).
    private func skipPill(_ segment: SkipSegment) -> some View {
        let interactionMediaID = autoSkipMediaIdentity
        let interactionEpoch = autoSkipCountdown.epoch
        let interactionSource = sourceSwitchGeneration
        let interactionEpisode = episodeSwitchGeneration
        return VStack {
            Spacer()
            HStack {
                Spacer()
                HStack(spacing: Theme.Space.xs) {
                    Button {
                        // Timing may improve between touch-down and release. Manual Skip follows
                        // the current marker for this file independently of the automatic timer.
                        guard autoSkipMediaIdentity == interactionMediaID,
                              sourceSwitchGeneration == interactionSource,
                              episodeSwitchGeneration == interactionEpisode,
                              let latest = skipPillSegment, latest.kind == segment.kind else { return }
                        skipTo(latest)
                    } label: {
                        HStack(spacing: Theme.Space.sm) {
                            Image(systemName: "forward.fill").foregroundStyle(Theme.Palette.accent)
                            if let remaining = autoSkipRemaining(for: segment) {
                                Text(segment.countdownLabel(remaining: remaining))
                                    .fontWeight(.semibold).monospacedDigit()
                            } else {
                                Text(segment.label).fontWeight(.semibold)
                            }
                        }
                        .padding(.leading, Theme.Space.xl).padding(.vertical, Theme.Space.md)
                        .padding(.trailing, Theme.Space.sm)
                        // Glass ember skip pill (mockup .skippill): warm glass with an ember hairline and ember
                        // glyph, upgrading to Liquid Glass on tvOS 26. Ink label, ember icon.
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .vortxGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous),
                                    fillAlpha: VortXGlass.barFillAlpha, shadow: .pill)
                        .overlay {
                            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                                .strokeBorder(Theme.Palette.accent.opacity(0.5), lineWidth: 1)
                        }
                    }
                    .vortxSelfFocusButton()
                    .accessibilityLabel(segment.skipNowLabel)
                    .accessibilityHint(SkipSegment.skipHint)

                    if autoSkipRemaining(for: segment) != nil {
                        Button {
                            guard AutoSkipCountdownPolicy.isCurrent(
                                state: autoSkipCountdown, mediaID: interactionMediaID,
                                segment: segment, epoch: interactionEpoch
                            ) else { return }
                            cancelAutomaticSkip(segment)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(Theme.Palette.textPrimary)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                                .overlay {
                                    Circle().stroke(
                                        Theme.Palette.accent,
                                        lineWidth: skipPillFocusedCancel ? 2 : 0
                                    )
                                }
                        }
                        .vortxSelfFocusButton()
                        .accessibilityLabel(segment.cancelLabel)
                        .accessibilityHint(SkipSegment.cancelHint)
                    }
                }
                .padding(Theme.Space.screenEdge * 1.5)
            }
        }
        .transition(.opacity)
    }

    /// End-of-episode Up Next card (controls hidden): next episode + countdown + Play Now / Watch Credits.
    /// The remote drives it directly via handlePress (Left/Right pick, Select activates), so there is no
    /// SwiftUI @FocusState here - `upNextWantsCredits` is the highlighted button.
    private var upNextBand: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                HStack(spacing: 28) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("UP NEXT").font(.caption.weight(.bold)).tracking(2)
                            .foregroundStyle(Theme.Palette.textTertiary)
                        if let label = nextEpisodeLabel {
                            Text(label).font(.title3.weight(.semibold))
                                .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
                        }
                        if let segment = currentSkip, segment.kind == .credits,
                           let remaining = autoSkipRemaining(for: segment) {
                            Text("Skipping credits in \(max(1, Int(remaining.rounded(.up))))s")
                                .font(.callout).foregroundStyle(Theme.Palette.textSecondary)
                        } else if let r = upNextRemaining {
                            Text("Playing in \(String(r))s").font(.callout).foregroundStyle(Theme.Palette.textSecondary)
                        }
                    }
                    upNextButton("Play Now", systemImage: "play.fill", highlighted: !upNextWantsCredits)
                    upNextButton("Watch Credits", systemImage: nil, highlighted: upNextWantsCredits)
                }
                .padding(.horizontal, 32).padding(.vertical, 22)
                .frame(maxWidth: 820, alignment: .leading)
                // Floating Up Next card on the warm card glass, matching the iOS end-of-episode card.
                .vortxGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous),
                            fillAlpha: VortXGlass.cardFillAlpha, shadow: .card)
                .padding(Theme.Space.screenEdge * 1.5)
            }
        }
        .transition(accessibilityReduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
        .animation(accessibilityReduceMotion ? nil : .easeOut(duration: 0.15), value: upNextWantsCredits)
    }

    private func upNextButton(_ title: LocalizedStringKey, systemImage: String?, highlighted: Bool) -> some View {
        playbackPromptButton(title, systemImage: systemImage, highlighted: highlighted,
                             horizontalPadding: 24, verticalPadding: 13)
    }

    /// Shared rendering for the remote-driven playback prompts. Keep their intentional layout
    /// differences at the callers; colour, typography, glass and focus treatment have one owner.
    private func playbackPromptButton(_ title: LocalizedStringKey, systemImage: String?, highlighted: Bool,
                                      horizontalPadding: CGFloat, verticalPadding: CGFloat) -> some View {
        HStack(spacing: 8) {
            if let img = systemImage { Image(systemName: img) }
            Text(title).lineLimit(1)
        }
        .font(.headline.weight(.semibold))
        .foregroundStyle(highlighted ? .white : Theme.Palette.textPrimary)
        .padding(.horizontal, horizontalPadding).padding(.vertical, verticalPadding)
        // Highlighted (Play Now / focused) stays a prominent solid-ember pill for 10-foot legibility;
        // the idle pill (Watch Credits) rides the warm glass. The opaque accent layer sits above the
        // glass so, when highlighted, it reads as solid ember rather than tinted glass.
        .vortxGlassControl(in: Capsule(), active: highlighted)
        .scaleEffect(accessibilityReduceMotion ? 1.0 : (highlighted ? 1.06 : 1.0))
        .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: - Episode navigation (series only; launch and loaded metadata share one ordered view)

    private var navigationEpisodeSource: [CoreVideo] {
        guard !episodes.isEmpty else { return loadedEpisodes }
        return loadedEpisodes.count > episodes.count ? loadedEpisodes : episodes
    }

    private var episodeSnapshot: AppleEpisodeNavigationOrder<CoreVideo>.Snapshot {
        episodeOrder.snapshot(navigationEpisodeSource, sorted: { $0.orderedBySeasonEpisode }) {
            AppleManualEpisodeNavigationCandidate(id: $0.id, season: $0.season, episode: $0.episode)
        }
    }

    private var allEpisodes: [CoreVideo] { episodeSnapshot.ordered }

    private var terminalEpisodeSource: [CoreVideo] {
        authoritativeSeriesEpisodes?.rows ?? (episodes.isEmpty ? loadedEpisodes : episodes)
    }

    private var terminalInventoryAuthority: AppleCWSeriesInventory.Authority {
        authoritativeSeriesEpisodes == nil ? seriesInventoryAuthority : .authoritativeFullSeries
    }

    private func terminalRefreshTarget(for m: PlaybackMeta) -> AppleCWTerminalRefreshTarget {
        AppleCWTerminalRefreshTarget(
            libraryID: m.libraryId,
            videoID: m.videoId,
            sessionID: playbackSessionID,
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration,
            resumeGeneration: resumeRetryGeneration,
            loadOwner: coordinator.player?.activeLoadToken.map { String(describing: $0) }
        )
    }

    private func terminalRefreshTargetIsCurrent(
        _ captured: AppleCWTerminalRefreshTarget,
        loadToken: PlayerLoadToken
    ) -> Bool {
        guard !leftPlayback, let current = curMeta,
              current.libraryId == captured.libraryID,
              current.videoId == captured.videoID,
              AppleCWTerminalRefreshFence.accepts(
                  captured: captured, current: terminalRefreshTarget(for: current)
              ) else { return false }
        guard coordinator.player?.activeLoadToken == loadToken else { return false }
        return true
    }

    private var terminalFinalityRefreshUsed: Bool {
        guard let captured = terminalFinalityRefreshTarget, let current = curMeta else { return false }
        return AppleCWTerminalRefreshFence.accepts(
            captured: captured, current: terminalRefreshTarget(for: current)
        )
    }

    /// Cancel only this player's bridge refresh generation. SwiftUI may tear down this view after a
    /// replacement player has started a newer request against the same title, so the captured generation
    /// must be retained through teardown and passed to CoreBridge rather than using global cancellation.
    private func cancelTerminalFinalityRefresh() {
        terminalFinalityRefreshTask?.cancel()
        terminalFinalityRefreshTask = nil
        if let generation = terminalFinalityRefreshGeneration {
            core.cancelAppleCWMetaRefresh(generation: generation)
        }
        terminalFinalityRefreshGeneration = nil
        terminalFinalityRefreshTarget = nil
    }

    /// A direct Continue Watching launch is allowed to upgrade its navigation inventory only from this
    /// refresh's exact settled title response. In particular, `core.metaDetails` is a shared slot and may
    /// still contain a covered detail page, so it is never read as authority here.
    private func hydrateDirectResumeMetadataForPlayerUI() {
        guard startedFromResume, let current = curMeta else { return }
        if isEpisodePlaybackContext {
            hydrateEpisodeSourcesForPlayerUI(current)
            return
        }
        // Movie source hydration is unchanged. Series inventory remains the separate request-owned
        // authoritative refresh below, never this shared detail slot.
        core.loadMeta(
            type: current.type, id: current.libraryId,
            streamType: current.type, streamId: current.videoId
        )
    }

    private func hydrateEpisodeSourcesForPlayerUI(_ current: PlaybackMeta) {
        guard let target = sourcePanelTarget, target.videoID == current.videoId else { return }
        sourcePanelRequest = target
        directResumeSourceTask?.cancel()
        let generation = UUID()
        directResumeSourceGeneration = generation
        let owner = EpisodeSourceOwner(core: core, account: account)
        let mediaGeneration = sourceSwitchGeneration, episodeGeneration = episodeSwitchGeneration
        let choice = SeriesSourceSticky.snapshot(for: current.libraryId)
        let deadline = ProcessInfo.processInfo.systemUptime + SourceSettlementPolicy.maximumWait
        let resume: WatchedRelease.Panel?
        if startedFromResume, downloadedPlayback == nil, pendingAdvance == nil,
           curMeta?.libraryId == current.libraryId, curMeta?.videoId == current.videoId,
           curSourceStream == initialSourceStream, isolatedEpisodeSources[current.videoId] == nil,
           owner.isCurrent, playbackMutationTarget.stillOwnsCurrentContext(core: core) {
            resume = WatchedRelease.resumeEvidence(
                titleID: current.libraryId, videoID: current.videoId, scopedGroups: core.streamGroups(forStreamId: current.videoId),
                stream: curSourceStream, url: curURL, resolvedHash: curDebridRef?.infoHash ?? currentTorrentHash,
                profile: ProfileStore.shared.activeID?.uuidString, installation: mountedInstallation, installed: owner.installed)
        } else {
            resume = nil
        }
        directResumeSourceTask = Task { @MainActor in
            defer {
                if directResumeSourceGeneration == generation {
                    directResumeSourceTask = nil
                    if !leftPlayback && sourcePanelTarget == target { refreshOpenSourcePanel() }
                }
            }
            @MainActor func admitted() -> Bool {
                owner.isCurrent && !leftPlayback && directResumeSourceGeneration == generation
                    && sourceSwitchGeneration == mediaGeneration && episodeSwitchGeneration == episodeGeneration
                    && sourceTargetMeta?.videoId == current.videoId && SeriesSourceSticky.admits(choice)
            }
            guard let groups = await EpisodeSourceCollection.collect(seriesID: current.libraryId, videoID: current.videoId,
                season: current.season, episode: current.episode, title: current.name,
                providers: owner.providers(seriesID: current.libraryId, videoID: current.videoId), wantedAddon: choice.addon, deadline: deadline,
                isSignedIn: VortXSyncManager.shared.isSignedIn, isCurrent: admitted), admitted() else { return }
            if !groups.isEmpty {
                retainEpisodeSources(groups, titleID: current.libraryId, videoID: current.videoId,
                                     resume: resume, owner: owner, refreshing: true)
            }
        }
    }

    private func hydrateDirectResumeSeriesInventory(force: Bool = false) {
        guard downloadedPlayback == nil else { return }
        guard (startedFromResume || force), isEpisodePlaybackContext, let launchMeta = curMeta else { return }
        cancelDirectResumeInventoryRefresh()
        directResumeInventoryRefreshTask = Task { @MainActor in
            // The player surface may appear before its physical load token is published. Wait behind
            // playback rather than delaying startup, then bind the request to that exact load.
            for _ in 0..<40 {
                guard !Task.isCancelled, !leftPlayback,
                      let current = curMeta,
                      current.libraryId == launchMeta.libraryId,
                      current.videoId == launchMeta.videoId else { return }
                guard let loadToken = coordinator.player?.activeLoadToken else {
                    try? await Task.sleep(for: .milliseconds(250))
                    continue
                }
                let target = terminalRefreshTarget(for: current)
                guard terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
                directResumeInventoryRefreshTarget = target
                let requestGeneration = core.beginAppleCWAuthoritativeMetaRefresh(
                    type: current.type, id: current.libraryId,
                    streamType: current.type, streamId: current.videoId, navigationOnly: true
                )
                directResumeInventoryRefreshGeneration = requestGeneration
                directResumeInventoryRefreshPending = true
                defer {
                    if directResumeInventoryRefreshGeneration == requestGeneration {
                        directResumeInventoryRefreshPending = false
                    }
                }
                for attempt in 0..<16 {
                    guard !Task.isCancelled,
                          terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
                    let receipt = AppleCWMetaRefreshReceipt(
                        requestGeneration: core.appleCWMetaRefreshReceipt?.requestGeneration,
                        selectedMetaID: core.appleCWMetaRefreshReceipt?.selectedMetaID,
                        loadedMetaID: core.appleCWMetaRefreshReceipt?.loadedMetaID,
                        settled: core.appleCWMetaRefreshReceipt?.settled == true,
                        requestedStreamID: core.appleCWMetaRefreshReceipt?.requestedStreamID
                    )
                    if AppleCWMetaRefreshAuthorityPolicy.accepts(
                        receipt, forRequestGeneration: requestGeneration,
                        expectedLibraryID: current.libraryId, expectedStreamID: current.videoId,
                        allowCanonicalNavigationID: true
                    ), let loaded = core.appleCWMetaRefreshDetails?.appleCWNavigationMeta(
                        for: current.libraryId, streamID: current.videoId
                    ), let candidate = EpisodePlaybackIdentity.appleCWAuthoritativeBackfill(
                        from: loaded.videos ?? [],
                        replacing: episodes.isEmpty ? loadedEpisodes : episodes
                    ) {
                        guard !Task.isCancelled,
                              terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
                        loadedEpisodes = candidate
                        authoritativeSeriesEpisodes = (loaded.id, loaded.type, candidate)
                        if showOptions { refreshPanelRowsPreservingAccessibilityFocus() }
                        plog.info("episode inventory refreshed behind direct resume: \(candidate.count)")
                        return
                    }
                    guard attempt < 15 else { return }
                    try? await Task.sleep(for: .milliseconds(250))
                }
                return
            }
        }
    }

    private func cancelDirectResumeInventoryRefresh() {
        clearPendingManualEpisodeNavigation(reason: "inventory refresh cancelled")
        directResumeInventoryRefreshTask?.cancel()
        directResumeInventoryRefreshTask = nil
        if let generation = directResumeInventoryRefreshGeneration {
            core.cancelAppleCWMetaRefresh(generation: generation)
        }
        directResumeInventoryRefreshGeneration = nil
        directResumeInventoryRefreshTarget = nil
        directResumeInventoryRefreshPending = false
    }

    private var terminalRefreshResult: AppleCWSeriesRefreshResult {
        if terminalInventoryAuthority == .authoritativeFullSeries,
           EpisodePlaybackIdentity.appleCWSeriesInventory(
               from: terminalEpisodeSource,
               authority: .authoritativeFullSeries
           ) != nil {
            return .completedWithFullInventory
        }
        return terminalFinalityRefreshUsed ? .completedWithoutFullInventory : .notAttempted
    }

    private func terminalSeriesDecision(for m: PlaybackMeta) -> AppleCWSeriesTerminalDecision {
        EpisodePlaybackIdentity.appleCWTerminalDecision(
            currentVideoID: m.videoId,
            episodes: terminalEpisodeSource,
            authority: terminalInventoryAuthority,
            refresh: terminalRefreshResult
        )
    }

    private func refreshTerminalSeriesInventory(for m: PlaybackMeta) {
        guard downloadedPlayback == nil else { return }
        guard let loadToken = coordinator.player?.activeLoadToken else { return }
        let target = terminalRefreshTarget(for: m)
        guard terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
        cancelDirectResumeInventoryRefresh()
        cancelTerminalFinalityRefresh()
        terminalFinalityRefreshTarget = target
        let requestGeneration = core.beginAppleCWAuthoritativeMetaRefresh(
            type: m.type, id: m.libraryId, streamType: m.type, streamId: m.videoId, navigationOnly: true
        )
        terminalFinalityRefreshGeneration = requestGeneration
        terminalFinalityRefreshTask = Task { @MainActor in
            guard !Task.isCancelled,
                  terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
            var candidate: (id: String, type: String, rows: [CoreVideo])?
            for attempt in 0..<16 {
                guard !Task.isCancelled,
                      terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
                let receipt = AppleCWMetaRefreshReceipt(
                    requestGeneration: core.appleCWMetaRefreshReceipt?.requestGeneration,
                    selectedMetaID: core.appleCWMetaRefreshReceipt?.selectedMetaID,
                    loadedMetaID: core.appleCWMetaRefreshReceipt?.loadedMetaID,
                    settled: core.appleCWMetaRefreshReceipt?.settled == true,
                    requestedStreamID: core.appleCWMetaRefreshReceipt?.requestedStreamID
                )
                if AppleCWMetaRefreshAuthorityPolicy.accepts(
                    receipt, forRequestGeneration: requestGeneration, expectedLibraryID: m.libraryId,
                    expectedStreamID: m.videoId, allowCanonicalNavigationID: true
                ), let loaded = core.appleCWMetaRefreshDetails?.appleCWNavigationMeta(
                    for: m.libraryId, streamID: m.videoId
                ),
                   let vids = loaded.videos, !vids.isEmpty {
                    candidate = (loaded.id, loaded.type, vids)
                    break
                }
                guard attempt < 15 else { break }
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled,
                      terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
            }
            guard !Task.isCancelled,
                  terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
            if let candidate,
               let accepted = EpisodePlaybackIdentity.appleCWAuthoritativeBackfill(
                   from: candidate.rows,
                   replacing: episodes.isEmpty ? loadedEpisodes : episodes
               ) {
                guard !Task.isCancelled,
                      terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
                loadedEpisodes = accepted
                authoritativeSeriesEpisodes = (candidate.id, candidate.type, accepted)
            }
            guard !Task.isCancelled,
                  terminalRefreshTargetIsCurrent(target, loadToken: loadToken) else { return }
            autoAdvance()
        }
    }

    private var manualEpisodeNavigationInventory: [AppleManualEpisodeNavigationCandidate] {
        episodeSnapshot.navigation
    }

    /// Each direction resolves against the current metadata and exact ordered inventory.
    private var episodeControlAvailability: (previous: Bool, next: Bool) {
        guard isEpisodePlaybackContext else { return (false, false) }
        if directResumeInventoryRefreshPending { return (true, true) }
        guard let m = curMeta else { return (false, false) }
        let inventory = manualEpisodeNavigationInventory
        guard let index = AppleManualEpisodeNavigationPolicy.currentIndex(
            currentID: m.videoId,
            currentSeason: m.season,
            currentEpisode: m.episode,
            inventory: inventory
        ) else { return (false, false) }
        return (index > 0, index + 1 < inventory.count)
    }

    private var episodeIndex: Int? {
        guard let m = curMeta else { return nil }
        return AppleManualEpisodeNavigationPolicy.currentIndex(
            currentID: m.videoId,
            currentSeason: m.season,
            currentEpisode: m.episode,
            inventory: manualEpisodeNavigationInventory
        )
    }
    private var hasNextEpisode: Bool { episodeIndex.map { $0 + 1 < allEpisodes.count } ?? false }

    /// The `CoreVideo` for the episode currently playing, resolved from the loaded episode list.
    /// Matches on the engine video id first (canonical), falling back to season+episode for direct
    /// resumes whose `curMeta.videoId` predates the freshly loaded list. Nil for movies / live.
    private var currentEpisodeVideo: CoreVideo? {
        guard let m = curMeta, m.usesSeriesLifecycle else { return nil }
        if let v = allEpisodes.first(where: { $0.id == m.videoId }) { return v }
        guard let s = m.season, let e = m.episode else { return nil }
        return allEpisodes.first { $0.season == s && $0.episode == e }
    }

    /// Top-right label text. Appends the episode title to the launch title when a *distinct* one
    /// is known (the model's `episodeTitle` falls back to a generic "Episode N", which we suppress
    /// to avoid noise). `play(episode:)` already bakes the title into `curTitle`, so guard against
    /// duplicating it there. Movies / live / title-less episodes show `curTitle` unchanged.
    private var displayTitle: String {
        guard let v = currentEpisodeVideo,
              let t = v.title, !t.isEmpty,           // a real episode title, not the "Episode N" fallback
              !curTitle.contains(t)                  // don't double-append (play(episode:) already added it)
        else { return curTitle }
        return "\(curTitle) · \(t)"
    }

    private func requestManualEpisodeNavigation(_ direction: AppleManualEpisodeNavigationIntent.Direction) {
        guard isEpisodePlaybackContext, !leftPlayback, let m = curMeta else { return }
        let intent = AppleManualEpisodeNavigationIntent(
            direction: direction,
            sessionID: playbackSessionID,
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration,
            loadOwner: coordinator.player?.activeLoadToken.map { String(describing: $0) }
        )
        switch AppleManualEpisodeNavigationPolicy.decision(
            intent: intent,
            sessionID: playbackSessionID,
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration,
            loadOwner: coordinator.player?.activeLoadToken.map { String(describing: $0) },
            currentID: m.videoId,
            currentSeason: m.season,
            currentEpisode: m.episode,
            inventory: manualEpisodeNavigationInventory,
            inventoryRefreshPending: directResumeInventoryRefreshPending
        ) {
        case .navigate(let target):
            guard let episode = allEpisodes.first(where: { $0.id == target }) else {
                clearPendingManualEpisodeNavigation(reason: "accepted episode target missing")
                return
            }
            clearPendingManualEpisodeNavigation(reason: "manual target available")
            play(episode: episode)
            return
        case .waitForInventory:
            pendingManualEpisodeNavigation = intent
            plog.info("manual episode navigation queued direction=\(direction == .next ? "next" : "previous")")
        default:
            clearPendingManualEpisodeNavigation(reason: "accepted episode boundary")
        }
    }

    private func consumePendingManualEpisodeNavigationIfReady() {
        guard let intent = pendingManualEpisodeNavigation, let m = curMeta else { return }
        let activeLoadOwner = coordinator.player?.activeLoadToken.map { String(describing: $0) }
        guard AppleManualEpisodeNavigationPolicy.owns(
            intent,
            sessionID: playbackSessionID,
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration,
            loadOwner: activeLoadOwner
        ) else {
            clearPendingManualEpisodeNavigation(reason: "newer playback load")
            return
        }
        switch AppleManualEpisodeNavigationPolicy.decision(
            intent: intent,
            sessionID: playbackSessionID,
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration,
            loadOwner: activeLoadOwner,
            currentID: m.videoId,
            currentSeason: m.season,
            currentEpisode: m.episode,
            inventory: manualEpisodeNavigationInventory,
            inventoryRefreshPending: directResumeInventoryRefreshPending
        ) {
        case .navigate(let target):
            guard let episode = allEpisodes.first(where: { $0.id == target }) else {
                clearPendingManualEpisodeNavigation(reason: "accepted episode target missing")
                return
            }
            pendingManualEpisodeNavigation = nil
            plog.info("manual episode navigation consumed target=\(target)")
            play(episode: episode)
        case .waitForInventory:
            return
        default:
            clearPendingManualEpisodeNavigation(reason: "accepted episode boundary")
        }
    }

    private func clearPendingManualEpisodeNavigation(reason: String) {
        guard pendingManualEpisodeNavigation != nil else { return }
        pendingManualEpisodeNavigation = nil
        plog.info("manual episode navigation cleared reason=\(reason)")
    }

    /// Automatic boundary advance must remain a no-op until a real successor is already known. It must not
    /// create the manual inventory intent, because a late inventory refresh after EOF cannot start playback.
    @discardableResult
    private func playNext() -> Bool {
        guard let i = episodeIndex, i + 1 < allEpisodes.count else { return false }
        return play(episode: allEpisodes[i + 1], origin: .automatic)
    }

    private func playPrevious() {
        if let i = episodeIndex, i > 0 { play(episode: allEpisodes[i - 1]) }
    }

    /// Seconds left until auto-advance, when the Up Next band should be on screen: a next episode queued,
    /// a real runtime, the play head in the final stretch, and the user hasn't chosen to watch the credits.
    private var upNextRemaining: Int? {
        guard hasStartedPlaying, !loadFailed, !upNextSuppressed,
              duration > 60, currentTime > 0 else { return nil }
        let remaining = duration - currentTime
        guard remaining > 0, remaining <= 20 else { return nil }
        guard hasNextEpisode else { return nil }
        return Int(remaining.rounded(.up))
    }
    /// Show the Up Next band IN PLACE of the credits Skip pill: the moment the play head enters a
    /// credits segment (the same detection that drove the old Skip-Credits pill) and a next episode
    /// exists, the band owns the bottom-right corner so the two never fight for it (the band used to
    /// only appear in the last 20s, surfacing "after the credits were gone"). The last episode (no
    /// next) keeps its plain Skip pill. Its countdown line still appears only inside the last-20s window.
    private var isCreditsUpNext: Bool {
        hasStartedPlaying && !loadFailed && currentSkip?.kind == .credits
            && !upNextSuppressed && duration > 60 && hasNextEpisode
    }
    /// Label of the episode that plays next, for the Up Next band.
    private var nextEpisodeLabel: String? {
        guard let i = episodeIndex, i + 1 < allEpisodes.count else { return nil }
        let e = allEpisodes[i + 1]
        return "E\(e.episodeNumber) · \(e.episodeTitle)"
    }

    /// Auto-advance when an episode ends: next episode if there is one, otherwise leave the player.
    /// Only the hand-off to playNext opens an armed libmpv prefetch; every other way out of an episode's end
    /// removes the appended entry before keep-open goes off (BingePrefetchHandoff.swift).
    private func autoAdvance() {
        guard !autoAdvanceDecision() else { return }
        (coordinator.player as? MPVMetalViewController)?.disarmBingePrefetch(owner: nil, reason: "end-without-advance")
    }

    /// True only when it hands the end to playNext.
    private func autoAdvanceDecision() -> Bool {
        guard automaticHistoryDuration(owner: coordinator.player?.activeLoadToken) != nil else {
            leavePlayback()
            return false
        }
        if sleepAtEpisodeEnd {
            // Sleep timer set to "End of episode": this episode finished, so stop here instead of
            // auto-advancing. It is already marked watched (endFileEof), so Continue Watching rolls
            // forward on its own; do NOT finishedWatching (that would clear the whole series). Mirrors
            // PlayerScreen's endFileEof sleep-end branch.
            sleepAtEpisodeEnd = false
            saveProgress(at: currentTime)
            leavePlayback()
            return false
        }
        if upNextSuppressed {
            // User chose Watch Credits: play through to the end, then stop here instead of auto-jumping.
            // The episode is marked watched, so Continue Watching rolls forward on its own.
            saveProgress(at: currentTime)
            leavePlayback()
            return false
        }
        if let meta = curMeta, PlaybackTitleQueue.shared.ownsActive(playbackQueueToken, meta: meta) {
            if stillWatchingPromptEnabled,
               PlaybackTitleQueue.shared.shouldConfirmAdvance(playbackQueueToken, meta: meta,
                                                             after: stillWatchingAfterEpisodes) {
                pendingStillWatchingQueue = true
                presentStillWatching()
            } else if PlaybackTitleQueue.shared.completed(playbackQueueToken, meta: meta) {
                leavePlayback()
            }
            return false
        }
        if downloadedPlayback != nil, isEpisodePlaybackContext {
            let mountGeneration = (coordinator.player as? AVPlayerEngineController)?.currentItemGeneration ?? 0
            let eligibleEOF = downloadedAdvanceEOF.map {
                $0.owner == coordinator.player?.activeLoadToken && $0.mountGeneration == mountGeneration
            } ?? false
            finishDownloadedEpisode(eligibleEOF: eligibleEOF)
            return false
        }
        if hasNextEpisode {
            // "Still watching?" binge guard: after N back-to-back auto-advances with zero remote input,
            // pause at this boundary and ask instead of rolling straight on (Continue resumes the roll).
            consecutiveAutoAdvances += 1
            if stillWatchingPromptEnabled, consecutiveAutoAdvances >= max(1, stillWatchingAfterEpisodes) {
                presentStillWatching(pendingAdvance: true)
            } else {
                return playNext()
            }
            return false
        }
        guard let m = curMeta else {
            saveProgress(at: currentTime)
            leavePlayback()
            return false
        }
        if isEpisodePlaybackContext {
            let decision = terminalSeriesDecision(for: m)
            if decision == .refresh, !terminalFinalityRefreshUsed {
                refreshTerminalSeriesInventory(for: m)
                return false
            }
            guard AppleCWSeriesTerminalPolicy.canExitPlayer(
                currentID: m.videoId,
                inventory: EpisodePlaybackIdentity.appleCWSeriesInventory(
                    from: terminalEpisodeSource, authority: terminalInventoryAuthority),
                refreshAttempted: terminalRefreshResult == .completedWithFullInventory
            ) else {
                presentUnavailableEpisodeInventory()
                return false
            }
        } else if terminalRewindGate.issueTerminalRewind() {
            core.finishedWatching(libraryId: m.libraryId, target: playbackMutationTarget)
        }
        // A movie/explicit owner rewind owns the final state. Do not write a stale end-position
        // TimeChanged/progress flush after it; series no-successor state remains engine/account-owned.
        if terminalRewindGate.permitsExitProgressFlush { saveProgress(at: currentTime) }
        leavePlayback()   // terminal: free the engine, then dismiss
        return false
    }

    private func presentUnavailableEpisodeInventory() {
        episodeInventoryUnavailable = true
        buffering = false
        coordinator.player?.pause()
        saveProgress(at: currentTime)
        openPanel(.episodes)
        DiagnosticsLog.log("binge", "episode ended without usable inventory; retained player with explicit refresh action")
    }

    private func episodeSwitchIsCurrent(generation: Int, sourceGeneration: Int,
                                        videoID: String, choice: SeriesSourceSticky.Snapshot?) -> Bool {
        !Task.isCancelled && !leftPlayback && SeriesSourceSticky.admits(choice)
            && generation == episodeSwitchGeneration
            && sourceGeneration == sourceSwitchGeneration
            && pendingAdvance?.generation == generation
            && pendingAdvance?.meta.videoId == videoID
    }

    private var currentEpisodeResolutionOwner: EpisodeResolutionOwner? {
        guard let pending = pendingAdvance else { return nil }
        return EpisodeResolutionOwner(
            episodeGeneration: episodeSwitchGeneration,
            sourceGeneration: sourceSwitchGeneration,
            videoID: pending.meta.videoId
        )
    }

    private var hasOwnedEpisodeResolutionDeadline: Bool {
        EpisodeResolutionBudget.protectsPendingResolution(
            deadlineScheduled: episodeResolutionDeadlineTask != nil, owner: episodeResolutionOwner,
            currentOwner: currentEpisodeResolutionOwner, admitted: episodeResolutionAdmitted, exited: leftPlayback)
    }

    private func armEpisodeResolutionDeadline(owner: EpisodeResolutionOwner, budget suppliedBudget: EpisodeResolutionBudget? = nil) {
        let budget = suppliedBudget ?? EpisodeResolutionBudget(episodeID: owner.videoID,
            origin: .manual, now: ProcessInfo.processInfo.systemUptime)
        episodeResolutionTask?.cancel()
        episodeResolutionDeadlineTask?.cancel()
        episodeResolutionOwner = owner
        episodeResolutionAdmitted = false
        episodeResolutionDeadlineTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(0, budget.deadline - ProcessInfo.processInfo.systemUptime)))
            guard !Task.isCancelled else { return }
            let decision = EpisodeResolutionDeadlinePolicy.decision(
                captured: owner,
                current: currentEpisodeResolutionOwner,
                pendingVideoID: pendingAdvance?.meta.videoId,
                admitted: episodeResolutionAdmitted,
                exited: leftPlayback
            )
            guard decision == .timeOut else { return }
            episodeResolutionTask?.cancel()
            episodeResolutionTask = nil
            episodeResolutionDeadlineTask = nil
            episodeResolutionOwner = nil
            episodeResolutionAdmitted = false
            eofFrozenAtTerminal = false
            terminalAdvanceDeadlineTask?.cancel(); terminalAdvanceDeadlineTask = nil
            pendingAdvance = nil
            if restoreSupersededAdvance() { return }
            switchingEpisode = false
            reconnecting = false
            buffering = false
            loadErrorMsg = "No playable source resolved within \(Int(Self.episodeResolutionDeadlineSeconds)) seconds."
            DiagnosticsLog.log(
                "binge",
                "episode resolve deadline reached before player admission for \(VXProbeRedaction.identityToken(owner.videoID)) origin=\(budget.origin.rawValue) elapsed=\(Int(budget.elapsed(at: ProcessInfo.processInfo.systemUptime)))s"
            )
            presentTerminalLoadFailure()
        }
    }

    private func failEpisodeResolutionIfCurrent(
        owner: EpisodeResolutionOwner,
        message: String
    ) {
        guard owner == currentEpisodeResolutionOwner,
              !episodeResolutionAdmitted else { return }
        episodeResolutionDeadlineTask?.cancel()
        episodeResolutionTask = nil
        episodeResolutionDeadlineTask = nil
        episodeResolutionOwner = nil
        episodeResolutionAdmitted = false
        pendingAdvance = nil
        if restoreSupersededAdvance() { return }
        switchingEpisode = false
        reconnecting = false
        buffering = false
        loadErrorMsg = message
        presentTerminalLoadFailure()
    }

    /// Player admission and deadline retirement happen in the same MainActor turn as the exact
    /// active load-token publication. A deadline can therefore never race a successfully issued load.
    private func admitEpisodeResolutionIfCurrent() {
        guard let owner = episodeResolutionOwner,
              owner == currentEpisodeResolutionOwner else { return }
        episodeResolutionAdmitted = true
        failedEpisodeResolutionTarget = nil
        episodeResolutionDeadlineTask?.cancel()
        episodeResolutionDeadlineTask = nil
    }

    private func invalidateEpisodeResolution() {
        clearPendingManualEpisodeNavigation(reason: "episode resolution cancelled")
        episodeResolutionTask?.cancel()
        episodeResolutionDeadlineTask?.cancel()
        episodeResolutionTask = nil
        episodeResolutionDeadlineTask = nil
        episodeResolutionOwner = nil
        episodeResolutionAdmitted = false
    }

    private func currentEpisodeSourceSnapshot() -> EpisodeSourceSnapshot {
        let stream = curSourceStream
        return EpisodeSourceSnapshot(
            url: curURL, headers: curHeaders, stream: stream, debridRef: curDebridRef,
            hint: curHint, binge: curBinge, isTorrent: curIsTorrent, isLive: curIsLive,
            engineVideoID: enginePlayerVideoId,
            engineAddonBase: stream.flatMap { engineAddonBase(for: $0, groups: mountedSourceEvidence) },
            resumeSeconds: resumeSeconds
        )
    }

    private func restoreEpisodeSourceSnapshot(_ source: EpisodeSourceSnapshot,
                                              for pending: PendingEpisodeAdvance) {
        curURL = source.url
        curHeaders = source.headers
        curSourceStream = source.stream
        mountedInstallation = source.engineAddonBase.flatMap {
            PlaybackInstallation.token(for: $0, profile: ProfileStore.shared.activeID?.uuidString ?? "")
        }
        curDebridRef = source.debridRef
        curHint = source.hint
        curBinge = source.binge
        curIsTorrent = source.isTorrent
        curIsLive = source.isLive
        resumeSeconds = source.resumeSeconds
        // A snapshot resume is a STORED offset, never a live play head, so retire the recovery marker with it:
        // this restore is reachable with the marker still set (handleMidPlayFailure -> hopToNextSource ->
        // switchStream bails before its own clear), and leaving it true lets maybeResume skip the near-end guard.
        resumeIsMidPlayRecovery = false
        if let stream = source.stream {
            let succeeded = core.loadEnginePlayer(
                for: stream, videoId: pending.meta.videoId, libraryId: pending.meta.libraryId,
                base: source.engineAddonBase, resolvedURL: source.debridRef?.url
            )
            enginePlayerVideoId = EpisodePlaybackIdentity.boundVideoID(
                requestedVideoID: pending.meta.videoId, bindingSucceeded: succeeded
            )
        } else {
            enginePlayerVideoId = source.engineVideoID
        }
    }

    @discardableResult
    private func restoreSupersededAdvance() -> Bool {
        guard let superseded = supersededAdvance,
              !superseded.pending.terminal,
              PlayerLoadProvenanceState.accepts(
                callbackToken: superseded.pending.loadToken,
                activeToken: coordinator.player?.activeLoadToken
              ) else {
            supersededAdvance = nil
            return false
        }
        var restored = superseded.pending
        restored.generation = episodeSwitchGeneration
        pendingAdvance = restored
        failedEpisodeResolutionTarget = nil
        pendingAdvance?.generation = episodeSwitchGeneration
        restoreEpisodeSourceSnapshot(superseded.source, for: restored)
        supersededAdvance = nil
        switchingEpisode = true
        reconnecting = true
        buffering = true
        return true
    }

    /// Reset physical-load runtime only after the replacement command has produced an exact active token.
    /// While an episode is merely resolving, every flag below still describes the outgoing file and must
    /// remain intact for its callbacks, engine routing, persistence, and subtitle publication fences.
    private func resetRuntimeForIssuedEpisode() {
        clearCachedAudioOutputTruth()
        clearPostFrameResumeSeekWatchdog()
        buffering = true; hasStartedPlaying = false; appliedResume = false
        loadFailed = false; resumeSeconds = nil
        // A DIFFERENT episode resumes from ITS stored offset, so the near-end guard applies again.
        resumeIsMidPlayRecovery = false
        appliedAutoTracks = false; autoAddonSubTried = false; userPickedSubtitle = false
        addonSubsResolveTried = false; appliedVolume = false; appliedSize = false
        inFlightSeekTarget = nil; pendingLibmpvResumeSeek = nil
        watchedDwell.reset()
        suppressedResumeFloor = nil
        // Retain the engine that accepted the incoming episode. Clearing fallback here
        // would unmount that controller and reopen AVPlayer with the launch episode.
        currentPickWasExplicit = false; seriesItemAnchored = false; bufferGraceUsed = 0; lastBufferedAtWatchdog = -1
        currentPlaybackIsResume = false; resumeSourceReresolved = false
        mountedInstallation = nil
        recoveringWatchedRelease = false
        qualityFloorHopUsed = false
        nativeDebridFreshLinkRecovery.reset()
        directAVNoFrameRecovery = nil
        libmpvStartupNudgeIssued = false
        subFingerprint = nil; subFingerprintKey = ""; pooledSubs = []
        invalidateSubtitlePresentationForReplacement()
        subtitlePoolRequests.invalidate(); subtitleLoadingURL = nil
        embeddedContributionTask?.cancel(); embeddedContributionTask = nil
        addedPooledIDs = []; embeddedUploadDone = false
        markedWatched = false
        autoAddedThisPlayback = false
        upNextSuppressed = false; upNextWantsCredits = false
        sourceHops = 0; exhaustedURLs = []
        recoveryDeadline?.cancel(); recoveryDeadline = nil
        midPlayRecoveryCount = 0; midPlayFailureOwner = nil
        stallRecoveries = 0; stallStableProgressTicks = 0; stalledTicks = 0; stallNudgesIssued = 0
        midPlayBufferedReloadUsed = false; lastObservedTime = -1
        resetRapidBufferingRecovery(reason: "accepted episode issue")
        localNNTPStallRecovery = .init()
        localNNTPShortResume = nil
        pendingAudioReapply = nil; pendingSubtitleReapply = nil
        pendingTransportIntent = nil
        pendingBoundaryAdvanceAfterPlay = false
    }

    /// Device-local resume for an already-prepared episode. The optional Stremio
    /// two-way mirror is deliberately excluded because it can require a remote
    /// library fetch and must not delay an admitted warm source.
    private func localPreparedResumeOffset(for meta: PlaybackMeta) -> Double {
        // Every native viewer has their own history, including viewers sharing Main's add-ons.
        if core.usesNativeProfileState { return core.engineResumeSeconds(for: meta) ?? 0 }
        if !ProfileStore.shared.activeUsesEngineHistory {
            return ProfileStore.shared.resumeOffset(for: meta)
        }
        return core.engineResumeSeconds(for: meta)
            ?? CoreBridge.shared.engineResumeSecondsByLibraryId(for: meta)
            ?? 0
    }

    /// Switch to another episode in place: flush progress, resolve an isolated episode-owned set,
    /// then reload mpv. If the next episode was prepared in the background, it issues its
    /// already-ranked best source without another source or debrid resolution. The single live player still
    /// mounts and decodes that source here.
    @discardableResult
    private func play(episode v: CoreVideo, retryingAudio: Bool = false,
                      origin: EpisodeResolutionBudget.Origin = .manual) -> Bool {
        episodeInventoryUnavailable = false
        playbackDeadlineClock.setPaused(false, now: ProcessInfo.processInfo.systemUptime)
        guard let m = curMeta, !leftPlayback else { return false }
        // Another episode reached in place is a binge pick; a retry or audio restart of this one keeps its scope.
        let advancesEpisode = v.id != m.videoId
        cancelDirectResumeInventoryRefresh()
        clearPendingManualEpisodeNavigation(reason: "episode replacement")
        // A repeated Prev/Next press while this exact target is resolving is reentry, not supersession. curMeta
        // deliberately remains on the outgoing episode until first frame, so recomputing the neighbour otherwise
        // selects the same target and cancels/restarts its slow resolve forever. A genuinely different episode
        // still falls through and supersedes as before.
        if let pending = pendingAdvance,
           pending.meta.videoId == v.id,
           !pending.terminal {
            DiagnosticsLog.log(
                "binge",
                "episode reentry ignored target=\(VXProbeRedaction.identityToken(v.id)); pending resolution retained"
            )
            return true
        }
        failedEpisodeResolutionTarget = v
        let ownsRelease = ownsWatchedRelease
        guard ownsRelease, origin != .automatic || WatchedRelease.isSuccessor(
            v.id, after: m.videoId, in: allEpisodes.map { ($0.id, $0.season, $0.episode) }
        ) else {
            DiagnosticsLog.log("binge", "episode advance declined reason=" + (ownsRelease ? "successor" : "release"))
            loadErrorMsg = "Go back and select a source for this episode."
            presentTerminalLoadFailure()
            return false
        }
        let choice = continuityChoice
        if languageRejectedEpisodeID != v.id || !retryingAudio {
            languageRejectedEpisodeID = v.id
            languageRejectedStreams = []
        }
        let rejectedStreams = languageRejectedStreams
        incomingEpisodeChoice = choice
        manualSourceToRemember = nil
        let preserveQualityHop = retryingAudio && qualityFloorHopUsed
        // A ranked hash is not a prepared torrent. Its tracker-bearing lease and measured warm
        // must both still belong to this target before the preparation is suspended for adoption.
        let preparedEpisode: PreloadedEpisode?
        // A value older than thirty minutes (a long pause, a sleeping box) is never consumed: the advance
        // resolves cold, as on iPhone, instead of opening a link that may have expired.
        if let pre = preloaded, pre.episodeID == v.id,
           !PreparedEpisodeAttemptPolicy.preparedValueIsFresh(preparedAt: pre.preparedAt, now: Date()) {
            DiagnosticsLog.log("binge", "next prepare stale at advance target=\(VXProbeRedaction.identityToken(v.id)); resolving cold")
        }
        if let pre = preloaded, pre.episodeID == v.id, preloaded?.choice == choice,
           PreparedEpisodeAttemptPolicy.preparedValueIsFresh(preparedAt: pre.preparedAt, now: Date()),
           pre.generation == preloadGeneration, preloadedSourceOwner?.isCurrent == true,
           preloadedSourceOwner?.watchedRelease(choice)?.admitsPrepared(pre.stream, url: pre.url, base: pre.addonBase) == true,
           !pre.isRawTorrent || (choice?.keepsInstantSource != true && pre.torrentWarmed
                && preloadTorrentLease?.target == NextEpisodePreloadPolicy.Target(episodeID: v.id, generation: pre.generation)
                && preloadTorrentLease?.canStartRangeWarmup == true) {
            preparedEpisode = pre
        } else {
            preparedEpisode = nil
        }
        let buffered = nextVideo.take(preparedEpisode.map {
            .init(episode: $0.episodeID, generation: $0.generation, source: $0.url)
        })
        // An early Next refuses an unwarmed raw-torrent preparation and resolves cold, which usually ranks the same
        // hash first. Hold that engine through the cold resolve, under the generation this advance claims below
        // (no return in between), so the invalidation does not remove a swarm the cold pick is about to reuse.
        holdRefusedPreparedTorrent(RefusedTorrentRetention.retainedHash(
            preparedEpisodeID: preparedEpisode == nil ? preloaded?.episodeID : nil, targetEpisodeID: v.id,
            sameChoice: preloaded?.choice == choice, isRawTorrent: preloaded?.isRawTorrent == true,
            keepsInstantSource: choice?.keepsInstantSource == true, hash: preloaded?.stream.infoHash
        ), generation: episodeSwitchGeneration &+ 1,
           consumedRawTorrentHash: preparedEpisode?.isRawTorrent == true ? preparedEpisode?.stream.infoHash : nil)
        // The old episode's producer and ranged warm read no longer own the player. Preserve only the engine
        // behind the exact prepared target being consumed below; every stale completion is generation-fenced.
        if preparedEpisode != nil {
            suspendNextEpisodePreparationForAdmission(reason: "episode switch")
        } else {
            invalidateNextEpisodePreparation(reason: "episode switch", keepPersistedPick: true)
        }
        if let pending = pendingAdvance, pending.issued {
            supersededAdvance = SupersededEpisodeAdvance(
                pending: pending, source: currentEpisodeSourceSnapshot()
            )
        }
        switchingEpisode = true
        episodeSwitchGeneration &+= 1
        let episodeGeneration = episodeSwitchGeneration
        resumeRetryGeneration &+= 1
        sourceResolutionTask?.cancel()
        sourceResolutionTask = nil
        sourceSwitchGeneration &+= 1
        let sourceGeneration = sourceSwitchGeneration
        autoRetryTask?.cancel()
        saveProgress(at: currentTime)
        // Snapshot the engine we're leaving so a DIFFERENT-hash next source can free it - but only
        // ONCE the real next hash is known, never speculatively here. Destroying a SAME-hash engine
        // is the harmful case (a season-pack torrent shares one infoHash across every episode, just a
        // different file index; recreate is a harmless no-op since the server is first-create-wins, but
        // destroy-then-recreate leaves warm-up seeing 0 peers / 0 bytes). So the close moves to wherever
        // the next stream is resolved:
        //   • PRELOAD path: the next stream is known synchronously below → close right there if its hash
        //     differs. A same-hash preload (manual ep switch on a season pack) keeps the live engine.
        //   • ENGINE-resolved FALLBACK (manual nav with no preload - episodes panel, Prev, an early Next):
        //     the hash isn't known until the async resolve, so we do NOT pre-close; the fallback closes
        //     the old engine after it resolves a different-hash stream, mirroring switchStream's guard.
        // A genuinely different-hash old engine is still always freed (the resolved-stream close below,
        // or leavePlayback() on a real exit), so nothing piles up.
        let leavingHash = currentTorrentHash
        withAnimation { showOptions = false }
        let newMeta = PlaybackMeta(libraryId: m.libraryId, videoId: v.id, type: "series",
                                   name: m.name, poster: m.poster, season: v.season, episode: v.episode)
        // PUBLISH-AT-FIRST-FRAME (binge-desync fix): do NOT advance curMeta/curTitle here. The old
        // optimistic publish put the label, the episode selector, the watched marker, and every engine/
        // account attribution read on the NEW episode while the player still held (or was still resolving)
        // the OLD file - and an advance interrupted across a background boundary stranded them there
        // forever. The advance is parked in `pendingAdvance` and published atomically at the incoming
        // file's first frame (timePos handler); until then every surface keeps naming the OUTGOING
        // episode, which is what is actually rendering, and the spinner line says what is loading.
        pendingAdvance = PendingEpisodeAdvance(
            meta: newMeta,
            title: "\(m.name) · S\(v.season ?? 0)E\(v.episodeNumber) · \(v.episodeTitle)",
            generation: episodeGeneration)
        let resolutionOwner = EpisodeResolutionOwner(
            episodeGeneration: episodeGeneration,
            sourceGeneration: sourceGeneration,
            videoID: v.id
        )
        let resolutionBudget = EpisodeResolutionBudget(episodeID: v.id,
            origin: retryingAudio ? .languageRecovery : origin, now: ProcessInfo.processInfo.systemUptime)
        let sourceOwner = EpisodeSourceOwner(core: core, account: account)
        armEpisodeResolutionDeadline(owner: resolutionOwner, budget: resolutionBudget)
        DiagnosticsLog.log("binge", "episode resolve begin target=\(VXProbeRedaction.identityToken(v.id)) origin=\(resolutionBudget.origin.rawValue) budget=\(Int(Self.episodeResolutionDeadlineSeconds))s prepared=\(preparedEpisode != nil)")
        showInfo = true; selected = .play; flashControls()

        // The preload already fetched and ranked this episode across every add-on → play it now.
        if let pre = preparedEpisode {
            guard EpisodePlaybackIdentity.canIssueEpisodeSwitch(
                currentVideoID: curMeta?.videoId, targetVideoID: v.id,
                currentURL: curURL, targetURL: pre.url
            ) else {
                discardPreparedEpisode(pre, reason: "episode admission rejected duplicate media")
                pendingAdvance = nil
                if restoreSupersededAdvance() { return false }
                switchingEpisode = false; reconnecting = false
                loadErrorMsg = "That episode resolved to the current episode's file."
                presentTerminalLoadFailure()
                return false
            }
            episodeResolutionTask = Task { @MainActor in
                guard episodeSwitchIsCurrent(
                    generation: episodeGeneration, sourceGeneration: sourceGeneration,
                    videoID: v.id, choice: choice
                ), resolutionBudget.canAdmit(at: ProcessInfo.processInfo.systemUptime) else {
                    discardPreparedEpisode(pre, reason: "episode admission became stale or expired")
                    return
                }
                guard sourceOwner.isCurrent, preloadedSourceOwner?.isCurrent == true,
                      sourceOwner.watchedRelease(choice)?.admitsPrepared(pre.stream, url: pre.url, base: pre.addonBase) == true else {
                    discardPreparedEpisode(pre, reason: "prepared source owner retired")
                    return
                }
                // Reuse only the bounded alternatives from the same episode and owner. The full panel
                // may arrive after the first frame, too late to recover a mislabeled prepared winner.
                let baseID = pre.addonBase ?? "prepared"
                let siblings = pre.alternatives.filter { $0.id == baseID }.flatMap(\.streams)
                let winner = CoreStreamSourceGroup(id: baseID, addon: pre.addon ?? choice?.addon ?? "",
                                                   streams: [pre.stream] + siblings)
                let preparedGroups = [winner] + pre.alternatives.filter { $0.id != baseID }
                retainEpisodeSources(preparedGroups, titleID: m.libraryId, videoID: v.id, owner: sourceOwner)
                // The prepared source must issue immediately. Only device-local resume authorities are read
                // here; optional two-way Stremio sync can perform a network fetch and must never put that fetch
                // back in front of an already-warm player command.
                let resolvedResume = localPreparedResumeOffset(for: newMeta)
                guard episodeSwitchIsCurrent(
                    generation: episodeGeneration, sourceGeneration: sourceGeneration,
                    videoID: v.id, choice: choice
                ), resolutionBudget.canAdmit(at: ProcessInfo.processInfo.systemUptime) else {
                    discardPreparedEpisode(pre, reason: "episode admission became stale or expired before issue")
                    return
                }
                DiagnosticsLog.log("binge", "auto-next PRELOAD: wanted binge=\(curBinge ?? "nil") got=\(pre.bingeGroup ?? "nil") name=\(pre.stream.name?.prefix(60) ?? "")")
                pendingAdvance?.url = pre.url
                pendingAdvance?.debridRef = pre.debridRef
                pendingAdvance?.subtitleTimingScope = subtitleTimingScope(
                    for: newMeta,
                    stream: pre.stream
                )
                let base = pre.addonBase.flatMap { URL(string: $0)?.scheme == nil ? nil : $0 }
                let expectedPreparedRemuxOwner = VortXPreparedRemuxOwnerIdentity(
                    mediaID: v.id,
                    generation: UInt64(max(0, pre.generation)),
                    sourceSignature: pre.signature
                )
                // The final media URL the warm captured, for exactly this episode and add-on link and still
                // fresh. libmpv opens it instead of replaying the add-on redirect; nil opens the add-on link.
                let adoptTransport = {
                    PreparedTransportPolicy.adoptedURL(
                        pre.transport, episodeID: v.id, sourceURL: pre.url,
                        enabled: RemoteConfig.snapshot.isFeatureOn(PreparedTransportPolicy.remoteConfigKey,
                                                                   default: PreparedTransportPolicy.bakedDefault),
                        now: Date()
                    )
                }
                // A prefetch armed for this episode and link opens exactly the URL it froze: any other URL would
                // make mpv drop the open it already made. Only while mpv can still adopt that open and a frozen
                // final URL is inside the transport age limit.
                let useBuffer = (coordinator.player is MPVMetalViewController
                    || (isAetherEngineActive && pre.preparedRemux == nil)
                    || (pre.preparedRemux == nil && (coordinator.player as? AVPlayerEngineController)?
                        .acceptsBufferedVideo(pre.url, stream: pre.stream) == true))
                    && RemoteConfig.snapshot.isFeatureOn(PreparedTransportPolicy.remoteConfigKey,
                                                          default: PreparedTransportPolicy.bakedDefault)
                let mounted = useBuffer ? nextVideo.open(buffered, episode: v.id, source: pre.url) : nil
                let finalTransport = mounted ?? BingePrefetchArmRecord.advanceTransport(
                    bingePrefetchArm, reusableURL: (coordinator.player as? MPVMetalViewController)?.bingePrefetchReusableURL,
                    episodeID: v.id, sourceURL: pre.url, now: Date(), adopt: adoptTransport)
                bingePrefetchArm = nil
                if let transport = pre.transport {
                    DiagnosticsLog.log("binge", "preload transport target=\(VXProbeRedaction.identityToken(v.id)) adopt=\(finalTransport != nil ? "final" : "addon") host=\(transport.host)")
                }
                guard let issuedToken = loadIntoPlayer(
                    pre.url, headers: pre.stream.requestHeaders,
                    live: isLiveMeta(newMeta) && !(pre.debridRef == nil && pre.stream.isTorrent),
                    contentHint: pre.signature, resumeOrigin: resolvedResume,
                    preparedRemux: pre.preparedRemux,
                    expectedPreparedRemuxOwner: expectedPreparedRemuxOwner,
                    finalTransport: finalTransport,
                    nativeSource: .incoming(pre.debridRef?.nativeUsenetLease)
                ) else {
                    nextVideo.discardOpening()
                    discardPreparedEpisode(pre, reason: "player rejected prepared episode command")
                    if episodeSwitchIsCurrent(
                        generation: episodeGeneration, sourceGeneration: sourceGeneration,
                        videoID: v.id, choice: choice
                    ) {
                        pendingAdvance = nil
                        if restoreSupersededAdvance() { return }
                        switchingEpisode = false
                        loadErrorMsg = "The player could not issue this episode."
                        presentTerminalLoadFailure()
                    }
                    return
                }
                guard episodeSwitchIsCurrent(
                    generation: episodeGeneration, sourceGeneration: sourceGeneration,
                    videoID: v.id, choice: choice
                ) else {
                    discardPreparedEpisode(pre, reason: "prepared command lost admission ownership")
                    return
                }
                // The exact engine accepted the replacement. Only now publish source state and retire the
                // superseded physical source, so a command failure leaves E3 fully recoverable.
                let preparedTorrentAdopted = consumePreparedEpisode(pre)
                let rawTorrent = pre.debridRef == nil && pre.stream.url == nil
                    && pre.stream.infoHash?.isEmpty == false
                if PreparedTorrentAdmissionPolicy.shouldIssuePlaybackCreate(
                    rawTorrent: rawTorrent,
                    leaseAdopted: preparedTorrentAdopted
                ) {
                    prepareTorrent(pre.stream)
                }
                resetRuntimeForIssuedEpisode()
                if preserveQualityHop { qualityFloorHopUsed = true }
                resumeSeconds = resolvedResume
                curHint = pre.signature
                curBinge = pre.bingeGroup
                curSourceStream = pre.stream
                mountedInstallation = choice?.installation
                curIsTorrent = pre.debridRef == nil && pre.stream.isTorrent
                curHeaders = pre.stream.requestHeaders
                curIsLive = isLiveMeta(newMeta) && !curIsTorrent
                curURL = pre.url
                curDebridRef = pre.debridRef
                startPendingSubtitleTimingLoad()
                torrentWarmupsUsed = 0; torrentStatus = nil; stallRecoveries = 0
                if let oldHash = leavingHash, oldHash != pre.stream.infoHash?.lowercased() {
                    closeTorrent(hash: oldHash)
                }
                let succeeded = core.loadEnginePlayer(
                    for: pre.stream, videoId: v.id, libraryId: m.libraryId, base: base,
                    resolvedURL: pre.debridRef?.url
                )
                enginePlayerVideoId = EpisodePlaybackIdentity.boundVideoID(
                    requestedVideoID: v.id, bindingSucceeded: succeeded
                )
                invalidateLocalTrickplayCapture()
                currentTime = 0; duration = 0; bufferedTime = 0; lastSaved = -1
                pendingAdvance?.loadToken = issuedToken
                pendingAdvance?.issued = true
                if advancesEpisode { currentEpisodeIsInPlayerAdvance = true }
                if resumeAfterLanguageRetry {
                    resumeAfterLanguageRetry = false
                    coordinator.player?.play()
                }
                startLoadTimeout()
                // Fill the in-player alternatives after issuing the prepared winner, without touching the
                // covered detail page. First-frame commit may clear pendingAdvance while this fetch runs.
                @MainActor func preparedSourcesCurrent() -> Bool {
                    sourceOwner.isCurrent && !leftPlayback && SeriesSourceSticky.admits(choice)
                        && episodeGeneration == episodeSwitchGeneration && sourceGeneration == sourceSwitchGeneration
                        && (pendingAdvance?.meta.videoId == v.id || curMeta?.videoId == v.id)
                }
                let preparedTarget = sourcePanelTarget
                preparedSourceRequest = preparedTarget
                defer {
                    if preparedSourceRequest == preparedTarget {
                        preparedSourceRequest = nil
                        if !leftPlayback && sourcePanelTarget == preparedTarget { refreshOpenSourcePanel() }
                    }
                }
                if let groups = await EpisodeSourceCollection.collect(seriesID: m.libraryId, videoID: v.id,
                    season: v.season, episode: v.episode, title: m.name,
                    providers: sourceOwner.providers(seriesID: m.libraryId, videoID: v.id), wantedAddon: choice?.addon,
                    deadline: resolutionBudget.startedAt + NextEpisodePreparationBudget.sourceWindow(wantedAddon: choice?.addon, ordinary: SourceSettlementPolicy.maximumWait),
                    isSignedIn: VortXSyncManager.shared.isSignedIn, isCurrent: preparedSourcesCurrent),
                   preparedSourcesCurrent(), !groups.isEmpty {
                    retainEpisodeSources(groups, titleID: m.libraryId, videoID: v.id, owner: sourceOwner, refreshing: true)
                }
            }
            return true
        }

        episodeResolutionTask = Task { @MainActor in
            // Whatever ends this resolve without issuing the held hash releases it; a later advance owns its own.
            defer { releaseRefusedPreparedTorrent(keeping: nil, generation: episodeGeneration) }
            guard episodeSwitchIsCurrent(
                generation: episodeGeneration, sourceGeneration: sourceGeneration,
                videoID: v.id, choice: choice
            ) else { return }
            @MainActor func admitted() -> Bool {
                sourceOwner.isCurrent && episodeSwitchIsCurrent(
                    generation: episodeGeneration, sourceGeneration: sourceGeneration,
                    videoID: v.id, choice: choice
                )
            }
            let wantedAddon = choice?.addon
            guard let settledGroups = await EpisodeSourceCollection.collect(seriesID: m.libraryId, videoID: v.id,
                season: v.season, episode: v.episode, title: m.name,
                providers: sourceOwner.providers(seriesID: m.libraryId, videoID: v.id), wantedAddon: wantedAddon,
                deadline: resolutionBudget.startedAt + NextEpisodePreparationBudget.sourceWindow(wantedAddon: wantedAddon, ordinary: SourceSettlementPolicy.maximumWait),
                isSignedIn: VortXSyncManager.shared.isSignedIn, isCurrent: admitted), admitted() else { return }
            retainEpisodeSources(settledGroups, titleID: m.libraryId, videoID: v.id, owner: sourceOwner)
            let groups = sourceOwner.automaticGroups(settledGroups, choice: choice,
                                                     season: v.season, episode: v.episode,
                                                     cachedHashes: debridCachedHashes, directOnly: false)
            resolution: do {
                    // Same sticky + provider-health terms the preload ranks with, so the fallback lane cannot
                    // quietly pick a different provider than the preload would have for the same episode. This
                    // is an ADVANCE: preserve the manually chosen release before generic quality scoring,
                    // retaining alternate sources after it for failure/missing-release fallback.
                    // Keep this in lockstep with resolvePreloadedEpisode.
                    let candidates = StreamRanking.rankedCandidates(
                        groups, continuity: curHint, binge: curBinge, pin: sourcePin,
                        sticky: choice?.source, stickyAuthoritative: false,
                        preserveChosenRelease: true,
                        desiredAudioLanguage: choice?.audioLanguage,
                        qualityFloor: choice?.resolution,
                        keepInstantSource: choice?.keepsInstantSource == true,
                        strictEpisode: true,
                        providerPenalty: { ProviderHealth.penaltyActive(addonName: $0) },
                        debridCachedHashes: debridCachedHashes
                    ).filter { !rejectedStreams.contains($0.id) }
                    let hint = episodeHint(for: newMeta)
                    var selected: (stream: CoreStream, url: URL, ref: DebridPlaybackRef?)?
                    for (index, candidate) in candidates.enumerated() {
                        guard let legDeadline = EpisodeResolutionBudget.candidateLegDeadline(
                            overallDeadline: resolutionBudget.candidateDeadline, now: ProcessInfo.processInfo.systemUptime,
                            isUsenet: candidate.isUsenet, remainingCandidates: candidates.count - index) else { break }
                        let ref: DebridPlaybackRef?
                        let confirmed = knownCachedHash(for: candidate)
                        let evidence = debridProviders?.evidence(for: candidate)
                        if candidate.url == nil, hint == nil {
                            ref = nil
                        } else {
                            ref = await BoundedPreloadWorkPool.valueBeforeDeadline(legDeadline) {
                                await DebridCoordinator.shared.resolvedPlaybackRef(
                                    for: candidate, episode: hint, confirmedCachedHashes: confirmed,
                                    waitForLocalUsenetNode: candidate.isUsenet,
                                    usenetResolveTimeout: .seconds(max(0, legDeadline - ProcessInfo.processInfo.systemUptime)),
                                    providerEvidence: evidence, permitsProviderCreate: resolutionBudget.origin == .manual && index == 0
                                )
                            } ?? nil
                            guard admitted(), resolutionBudget.canAdmit(at: ProcessInfo.processInfo.systemUptime) else {
                                ref?.nativeUsenetLease?.close()
                                return
                            }
                        }
                        // A cache probe is only a hint. Never let failed debrid resolution
                        // fall through to the raw hash URL during an instant-source advance.
                        if choice?.keepsInstantSource == true, candidate.isTorrent, ref == nil { continue }
                        if confirmed != nil, ref == nil { continue }
                        if let url = EpisodePlaybackIdentity.resolvedEpisodeMediaURL(
                            isUsenet: candidate.isUsenet, resolvedURL: ref?.url,
                            fallbackURL: candidate.playableURL(isEpisode: true)
                        ) {
                            selected = (candidate, url, ref)
                            break
                        }
                    }
                    guard let selected else { break resolution }
                    let s = selected.stream
                    let u = selected.url
                    guard EpisodePlaybackIdentity.canIssueEpisodeSwitch(
                        currentVideoID: curMeta?.videoId, targetVideoID: v.id,
                        currentURL: curURL, targetURL: u
                    ) else {
                        pendingAdvance = nil
                        if restoreSupersededAdvance() { return }
                        switchingEpisode = false; reconnecting = false
                        loadErrorMsg = "That episode resolved to the current episode's file."
                        presentTerminalLoadFailure()
                        return
                    }
                    guard let resolvedResume = await BoundedPreloadWorkPool.valueBeforeDeadline(resolutionBudget.admissionDeadline, operation: {
                        await account.resumeOffset(for: newMeta)
                    }) else { return }
                    guard admitted(), resolutionBudget.canAdmit(at: ProcessInfo.processInfo.systemUptime) else { return }
                    DiagnosticsLog.log("binge", "auto-next selected desiredAudio=\(choice?.audioLanguage ?? "unknown") wantedAddon=\(VXProbeRedaction.identityToken(choice?.addon ?? "")) wantedRelease=\(VXProbeRedaction.identityToken(choice?.bingeGroup ?? "")) gotRelease=\(VXProbeRedaction.identityToken(s.behaviorHints?.bingeGroup ?? ""))")
                    pendingAdvance?.url = u
                    pendingAdvance?.debridRef = selected.ref
                    guard selected.ref != nil || WatchedRelease.admitsDirectURL(u) else { break resolution }
                    let nextHint = StreamRanking.signature(s)
                    let nextHeaders = selected.ref == nil ? s.requestHeaders : nil
                    let nextIsTorrent = selected.ref == nil && s.isTorrent
                    let nextIsLive = isLiveMeta(newMeta) && !nextIsTorrent
                    guard let issuedToken = loadIntoPlayer(
                        u, headers: nextHeaders, live: nextIsLive,
                        contentHint: nextHint, resumeOrigin: resolvedResume,
                        nativeSource: .incoming(selected.ref?.nativeUsenetLease)
                    ) else {
                        if episodeSwitchIsCurrent(
                            generation: episodeGeneration, sourceGeneration: sourceGeneration,
                            videoID: v.id, choice: choice
                        ) {
                            pendingAdvance = nil
                            if restoreSupersededAdvance() { return }
                            switchingEpisode = false
                            loadErrorMsg = "The player could not issue this episode."
                            presentTerminalLoadFailure()
                        }
                        return
                    }
                    guard episodeSwitchIsCurrent(
                        generation: episodeGeneration, sourceGeneration: sourceGeneration,
                        videoID: v.id, choice: choice
                    ) else { return }
                    if selected.ref == nil { prepareTorrent(s) }
                    resetRuntimeForIssuedEpisode()
                    if preserveQualityHop { qualityFloorHopUsed = true }
                    resumeSeconds = resolvedResume
                    curBinge = s.behaviorHints?.bingeGroup
                    curHint = nextHint
                    curSourceStream = s
                    mountedInstallation = choice?.installation
                    curHeaders = nextHeaders
                    curURL = u
                    curDebridRef = selected.ref
                    curIsTorrent = nextIsTorrent
                    curIsLive = nextIsLive
                    pendingAdvance?.subtitleTimingScope = subtitleTimingScope(
                        for: newMeta,
                        stream: s
                    )
                    startPendingSubtitleTimingLoad()
                    if let oldHash = leavingHash, oldHash != s.infoHash?.lowercased() {
                        closeTorrent(hash: oldHash)
                    }
                    releaseRefusedPreparedTorrent(
                        keeping: selected.ref == nil && s.isTorrent ? s.infoHash : nil,
                        generation: episodeGeneration
                    )
                    invalidateLocalTrickplayCapture()
                    let succeeded = engineAddonBase(for: s, groups: groups).map {
                        core.loadEnginePlayer(for: s, videoId: v.id, libraryId: m.libraryId,
                                              base: $0, resolvedURL: selected.ref?.url)
                    } ?? false
                    enginePlayerVideoId = EpisodePlaybackIdentity.boundVideoID(
                        requestedVideoID: v.id, bindingSucceeded: succeeded
                    )
                    currentTime = 0; duration = 0; bufferedTime = 0; lastSaved = -1
                    pendingAdvance?.loadToken = issuedToken
                    pendingAdvance?.issued = true
                    if advancesEpisode { currentEpisodeIsInPlayerAdvance = true }
                    if resumeAfterLanguageRetry {
                        resumeAfterLanguageRetry = false
                        coordinator.player?.play()
                    }
                    startLoadTimeout()
                    return
            }
            guard episodeSwitchIsCurrent(
                generation: episodeGeneration, sourceGeneration: sourceGeneration,
                videoID: v.id, choice: choice
            ) else { return }
            pendingAdvance = nil
            if restoreSupersededAdvance() { return }
            loadErrorMsg = "No playable source found for this episode."
            // The advance never ISSUED a load (no source resolved), so the player still coherently holds
            // the OUTGOING episode and every pointer still names it: cancel the pending advance outright.
            // (An advance whose ISSUED load then fails keeps its pendingAdvance, so the error overlay's
            // Retry reloads the incoming URL and a success still commits the right episode.)
            presentTerminalLoadFailure()
            switchingEpisode = false   // fallback resolve gave up: re-arm so the user can retry
        }
        return true
    }

    /// FIRST-FRAME COMMIT of a binge advance (the single publish point of the unified current-episode
    /// identity). Called from the timePos handler the moment the incoming file produces a frame:
    /// publishes the display identity (curMeta/curTitle) that play(episode:) parked, which in the same
    /// breath OPENS the enginePlayerVideoId `==` gates (re-pointed at engine-load time) and lets the
    /// LastStreamStore record that follows capture a matching (videoId, url) pair. No-op outside an
    /// advance, so launch playback, source switches, and stall reloads are untouched.
    @discardableResult
    private func commitPendingAdvanceOnFirstFrame(loadToken: PlayerLoadToken) -> Bool {
        guard let pending = pendingAdvance,
              !pending.terminal,
              currentPickWasExplicit || SeriesSourceSticky.admits(incomingEpisodeChoice),
              currentPickWasExplicit || incomingEpisodeChoice?.audioLanguage == nil
                || incomingAudioInventory.permitsCommit(owner: loadToken),
              pending.generation == episodeSwitchGeneration,
              PlayerLoadProvenanceState.canCommit(
                callbackToken: loadToken,
                activeToken: coordinator.player?.activeLoadToken,
                pendingToken: pending.loadToken
              ) else { return false }
        let acceptedSubtitleTimingScope = pending.subtitleTimingScope
        pendingAdvance = nil
        supersededAdvance = nil
        committedLoadToken = loadToken
        uncommittedIdentityBlocked = false
        curMeta = pending.meta
        curTitle = pending.title
        curDebridRef = pending.debridRef
        acceptSubtitleTimingReplacement(scope: acceptedSubtitleTimingScope, clearNewEngineDelay: false)
        // The caller replays deferredTrackList only after this scope is accepted.
        switchingEpisode = false
        playbackSessionID = UUID().uuidString
        if EpisodeTrickplayIdentityPolicy.shouldRekey(committedPendingAdvance: true) {
            scrubThumbnails.configure(localCacheKey: trickplayLocalCacheKey)
            lastLocalTrickplayCapture = -1000
            invalidateLocalTrickplayCapture()
            configureCommunityTrickplayProvisional()
        }
        // Code-level invariant (the extractable check; the app has no unit-test bundle): at commit, the
        // published episode IS the episode of the file that just first-framed - pending.url was kept in
        // step with curURL by play(episode:) and switchStream, so a mismatch here means a code path
        // moved curURL without telling the pending advance. Debug builds trap; user builds log.
        assert(pending.url == nil || pending.url == curURL,
               "binge-advance commit: published episode's media (\(pending.url?.lastPathComponent ?? "nil")) != loaded media (\(curURL?.lastPathComponent ?? "nil"))")
        if let u = pending.url, u != curURL {
            DiagnosticsLog.log("binge", "COMMIT MISMATCH: pending url \(VXProbeRedaction.identityToken(u.lastPathComponent)) != curURL \(VXProbeRedaction.identityToken(curURL?.lastPathComponent))")
        }
        DiagnosticsLog.log("binge", "advance committed at first frame -> \(VXProbeRedaction.identityToken(pending.meta.videoId)) (label/selector/store/engine-gate now agree)")
        return true
    }

    /// FOREGROUND RECONCILE of an interrupted binge advance. Outside an advance the published episode and
    /// the loaded file agree BY CONSTRUCTION (publish happens only at the incoming file's first frame), so
    /// there is nothing to re-derive here for normal playback - the mpv seam's enterForeground already
    /// restores decode + play state. The ONE state a background boundary can strand is an advance whose
    /// incoming load was ISSUED but never first-framed (the suspension killed the half-open connection, or
    /// tvOS froze the process mid-load): the chrome correctly still shows the OUTGOING episode plus the
    /// loading line, but the load itself may be dead. Re-issue the pending URL so the advance completes
    /// (and commits at ITS first frame) instead of hanging on a dead half-load. An advance whose load was
    /// never issued needs nothing: its resolve Task resumes with the app and either issues (-> first frame
    /// -> commit) or errors out (pendingAdvance cleared). Presentation NEVER moves here - the display is
    /// only ever advanced by the first-frame commit.
    private func reconcileAdvanceOnForeground() {
        guard let pending = pendingAdvance, pending.issued, !hasStartedPlaying, !loadFailed,
              let u = pending.url else { return }
        DiagnosticsLog.log("binge", "foreground reconcile: re-issuing interrupted advance load for \(VXProbeRedaction.identityToken(pending.meta.videoId))")
        buffering = true
        guard let loadToken = loadIntoPlayer(u, headers: curHeaders, live: curIsLive) else { return }
        pendingAdvance?.loadToken = loadToken
        startLoadTimeout()
    }

    // MARK: - Next-episode preparation (settled winner plus network and torrent-engine warm-up)

    /// The next episode's best stream, resolved in the background mid-episode. Fetched over the
    /// add-on HTTP protocol directly so the engine's `meta_details` (which the screen behind the
    /// player still shows) is never disturbed.
    private struct PreloadedEpisode {
        let episodeID: String
        let generation: Int
        let stream: CoreStream
        let selection: EpisodePreparationSelection
        var url: URL { selection.url }
        let debridRef: DebridPlaybackRef?
        let signature: String
        let bingeGroup: String?
        let addonBase: String?
        let preparedResumeOrigin: Double
        let addon: String?
        let alternatives: [CoreStreamSourceGroup]
        var isRawTorrent: Bool { debridRef == nil && stream.isTorrent }
        let choice: SeriesSourceSticky.Snapshot?
        var preparedRemux: VortXPreparedRemuxAttachment?
        /// Wall-clock time the value became ready. Past thirty minutes it is never consumed
        /// (`PreparedEpisodeAttemptPolicy.preparedValueIsFresh`): uptime stops while the box sleeps.
        let preparedAt: Date
        /// A raw torrent whose head warm was admitted (fast and complete enough to keep).
        var torrentWarmed = false
        /// Its one near-credits keep warm has been issued.
        var torrentKeptWarm = false
        /// The one retry of a transport warm that a busy server (or a first 403) refused.
        var warmRefusalRetry = PreparedEpisodeRewarmPolicy.RetryBudget()
        /// The warm in flight is the second probe of a 403.
        var warmConfirmsForbidden = false
        /// The final media URL a warm of `url` was redirected to (PreparedTransportPolicy). In memory only.
        var transport: PreparedTransport?
        /// When the head warm was last issued, so the near-credits refresh never repeats a warm in flight.
        var warmIssuedAt: Date?
        /// The one near-credits refresh of the final URL has been considered.
        var transportRefreshed = false
        /// That refresh's read has not answered yet, so the final URL may still change.
        var transportRefreshInFlight = false
    }

    private struct PreloadResolution: Sendable {
        let stream: CoreStream
        let selection: EpisodePreparationSelection
        var url: URL { selection.url }
        let debridRef: DebridPlaybackRef?
        let addonBase: String?
        let addon: String?
        let alternatives: [CoreStreamSourceGroup]
        let streamCount: Int
        let bingeStreamCount: Int
    }

    private struct PreloadAuxiliarySnapshot {
        let torbox: [CoreStream]
        let sourceIndex: [CoreStream]
        let mediaServers: [CoreStreamSourceGroup]
        let settlement: SourceSettlementDecision
    }

    /// Kick off one owned preload attempt. The pure policy turns the four-Hz player clock into at most three
    /// ordinary attempts plus one last credits attempt, so failure never becomes a fetch storm.
    private func preloadNextIfNeeded() {
        guard downloadedPlayback == nil else { return }
        guard !switchingEpisode, !leftPlayback,
              let i = episodeIndex, i + 1 < allEpisodes.count else { return }
        let next = allEpisodes[i + 1]
        var preloadTarget = NextEpisodePreloadPolicy.Target(
            episodeID: next.id, generation: preloadGeneration
        )
        if let owned = preloadPolicy.target, owned != preloadTarget {
            invalidateNextEpisodePreparation(reason: "next episode changed")
            preloadTarget = .init(episodeID: next.id, generation: preloadGeneration)
        }
        // A value older than thirty minutes (a long pause, a sleeping box) is dropped here and prepared again
        // once in the final six minutes. Its Up next pick stays: a debrid pick can still be re-minted at the press.
        if let held = preloaded, held.episodeID == next.id, held.generation == preloadTarget.generation,
           (!PreparedEpisodeAttemptPolicy.preparedValueIsFresh(preparedAt: held.preparedAt, now: Date())
                || PreparedEpisodeAttemptPolicy.needsNewSelection(
                    preparedAt: held.preparedAt, now: Date(), position: currentTime, duration: duration)),
           preloadPolicy.preparedValueExpired(for: preloadTarget) {
            let age = Int(Date().timeIntervalSince(held.preparedAt))
            DiagnosticsLog.log("binge", "next prepare stale target=\(VXProbeRedaction.identityToken(next.id)) age=\(age)s; preparing again in the final six minutes")
            discardPreparedEpisode(held, reason: "prepared value expires before advance", keepPersistedPick: true)
        }
        var evaluated = preloadPolicy
        guard let attempt = evaluated.evaluate(
            target: preloadTarget,
            position: currentTime,
            duration: duration,
            now: ProcessInfo.processInfo.systemUptime
        ) else {
            if evaluated != preloadPolicy { preloadPolicy = evaluated }
            return
        }
        let sourceOwner = EpisodeSourceOwner(core: core, account: account)
        guard sourceOwner.isCurrent else { return }
        guard ownsWatchedRelease, WatchedRelease.isSuccessor(
            next.id, after: curMeta?.videoId, in: allEpisodes.map { ($0.id, $0.season, $0.episode) }
        ) else { return }
        preloadPolicy = evaluated

        let providers = sourceOwner.providers(seriesID: (curMeta ?? meta)?.libraryId, videoID: next.id)
        // Snapshot the main-actor @State continuity hints here (on the main actor) so the background
        // Task never reads them off-main; the heavy fetch + ranking stays off-main and only the @State
        // writes hop back to the main actor.
        let hint = curHint
        let binge = curBinge
        let pin = sourcePin                     // snapshot on-main; the background rank uses it (#15)
        let choice = continuityChoice
        let sticky = choice?.source
        let nextID = next.id
        let nextSeason = next.season
        let currentMeta = curMeta ?? meta
        // The Kids content guard runs inside the ranking below; the Up next pick records which guard it passed.
        let kidsAtRank = ProfileStore.activeIsKids()
        let nextTitle = currentMeta.map { "\($0.name) · S\(next.season ?? 0)E\(next.episodeNumber) · \(next.episodeTitle)" }
        let identityRoles = SourceIndexIdentity.Roles(
            catalogID: currentMeta?.libraryId,
            defaultVideoID: nil,
            currentVideoID: next.id,
            kind: .series
        )
        let titleID = SourceIndexIdentity.resolve(identityRoles).titleID
        let target = SourceIndexIdentity.publicationTarget(
            identityRoles,
            season: next.season,
            episode: next.episode
        )
        let mediaTarget = SourceIndexIdentity.mediaServerTarget(
            preferring: target,
            metaID: currentMeta?.libraryId ?? titleID,
            videoID: next.id
        )
        AuxiliarySourcePipeline.refresh(
            target: target, torBox: preloadTorboxSearch, sourceIndex: preloadSourceIndex,
            isSignedIn: VortXSyncManager.shared.isSignedIn
        )
        preloadMediaServers.refresh(
            imdb: titleID,
            season: next.season,
            episode: next.episode,
            title: currentMeta?.name,
            publicationTarget: mediaTarget
        )
        let episodeToken = VXProbeRedaction.identityToken(next.id)
        plog.info("preloading next episode \(episodeToken, privacy: .public) from \(providers.count, privacy: .public) add-ons")
        // `evaluate` can preempt a timed-out or halfway owner for a credits attempt. Cancel that owner before
        // replacing its task so its URLSession and debrid work do not continue in parallel.
        preloadTask?.cancel()
        preloadTask = Task(priority: .utility) { @MainActor in
            @MainActor func admitsPreload() -> Bool {
                guard sourceOwner.isCurrent, SeriesSourceSticky.admits(choice),
                      preloadPolicy.accepts(attempt) else { return false }
                let now = ProcessInfo.processInfo.systemUptime
                guard now < attempt.deadline else {
                    _ = preloadPolicy.complete(attempt, success: false, now: now)
                    preloadTask = nil
                    return false
                }
                return true
            }
            guard admitsPreload() else { return }
            async let rawGroups = Self.fetchPreloadSourceGroups(
                providers: providers,
                attemptSequence: attempt.sequence,
                episodeID: nextID,
                wantedAddonName: sticky?.addon,
                deadline: attempt.deadline
            )
            let auxiliary = await awaitPreloadAuxiliarySettlement(
                target: target,
                mediaTarget: mediaTarget,
                deadline: min(
                    attempt.deadline,
                    ProcessInfo.processInfo.systemUptime
                        + NextEpisodePreloadPolicy.addonFetchBudget
                )
            )
            guard admitsPreload() else { return }
            let fetchedRawGroups = await rawGroups
            guard admitsPreload() else { return }
            let torboxAuthorization = SourceIndexIdentity.mergeAuthorization(
                published: preloadTorboxSearch.publishedTarget, page: target
            )
            let sourceIndexAuthorization = SourceIndexIdentity.mergeAuthorization(
                published: preloadSourceIndex.publishedTarget, page: target
            )
            let mediaAuthorization = SourceIndexIdentity.mediaServerMergeAuthorization(
                published: preloadMediaServers.publishedTarget, page: mediaTarget
            )
            var completeGroups = TorBoxSearchSource.merge(
                authorizedBy: torboxAuthorization,
                auxiliary.torbox,
                into: fetchedRawGroups
            )
            completeGroups = SourceIndexServeSource.merge(
                authorizedBy: sourceIndexAuthorization,
                auxiliary.sourceIndex,
                into: completeGroups
            )
            completeGroups = MediaServerSource.merge(
                authorizedBy: mediaAuthorization,
                auxiliary.mediaServers,
                into: completeGroups
            )
            // The merged value below owns the rows needed for this attempt. Drop the preload-only publishers
            // now so thousands of auxiliary rows are not retained for the rest of playback. This point is
            // generation-fenced by accepts(attempt), so a preempted owner cannot clear a replacement attempt.
            if torboxAuthorization != nil {
                preloadTorboxSearch.clearResults()
            }
            if sourceIndexAuthorization != nil {
                preloadSourceIndex.clearResults()
            }
            if mediaAuthorization != nil {
                preloadMediaServers.clearResults()
            }
            let selected = await Self.resolvePreloadedEpisode(
                groups: sourceOwner.automaticGroups(completeGroups, choice: choice, season: next.season, episode: next.episode),
                continuityHint: hint,
                bingeGroup: binge,
                pin: pin,
                sticky: sticky,
                desiredAudioLanguage: choice?.audioLanguage,
                qualityFloor: choice?.resolution,
                keepInstantSource: choice?.keepsInstantSource == true,
                debridCachedHashes: debridCachedHashes,
                attemptDeadline: attempt.deadline,
                diagnosticTarget: episodeToken,
                attemptSequence: attempt.sequence
            )
            guard admitsPreload(), choice == continuityChoice else { return }
            let preparedMeta = selected == nil ? nil : currentMeta.map {
                PlaybackMeta(
                    libraryId: $0.libraryId,
                    videoId: nextID,
                    type: "series",
                    name: $0.name,
                    poster: $0.poster,
                    season: nextSeason,
                    episode: next.episode
                )
            }
            let preparedResumeOrigin = preparedMeta.map {
                localPreparedResumeOffset(for: $0)
            } ?? 0
            let completion = preloadPolicy.complete(
                attempt,
                success: selected.map {
                    sourceOwner.watchedRelease(choice)?.admitsPrepared($0.stream, url: $0.url, base: $0.addonBase) == true
                } ?? false,
                now: ProcessInfo.processInfo.systemUptime
            )
            guard completion != .stale, !Task.isCancelled else { return }
            preloadTask = nil
            DiagnosticsLog.log(
                "binge",
                "preload contributor settlement target=\(episodeToken) decision=\(String(describing: auxiliary.settlement)) groups=\(completeGroups.count)"
            )
            if completion == .ready, let selected {
                let best = selected.stream
                DiagnosticsLog.log(
                    "binge",
                    "preload next ep: desiredAudio=\(choice?.audioLanguage ?? "unknown") wantedAddon=\(VXProbeRedaction.identityToken(choice?.addon ?? "")) wantedRelease=\(VXProbeRedaction.identityToken(choice?.bingeGroup ?? "")) groups=\(completeGroups.count)"
                )
                DiagnosticsLog.log("binge", "preload pick " + BingePickDiagnostics.describe(
                    best, resolvedURL: selected.url, season: nextSeason, episode: next.episode,
                    desiredAudio: choice?.audioLanguage, chosenBingeGroup: choice?.bingeGroup,
                    chosenAddon: choice?.addon, supplyingAddon: selected.addon))
                preloaded?.preparedRemux?.abandon(reason: "replacement tvOS prepared episode")
                preloaded = PreloadedEpisode(
                    episodeID: nextID,
                    generation: attempt.target.generation,
                    stream: best,
                    selection: selected.selection,
                    debridRef: selected.debridRef,
                    signature: StreamRanking.signature(best),
                    bingeGroup: best.behaviorHints?.bingeGroup,
                    addonBase: selected.addonBase,
                    preparedResumeOrigin: preparedResumeOrigin,
                    addon: selected.addon,
                    alternatives: selected.alternatives,
                    choice: choice,
                    preparedRemux: nil,
                    preparedAt: Date()
                )
                preloadedSourceOwner = sourceOwner
                if let ready = preloaded {
                    persistPreparedPick(ready, meta: preparedMeta, originVideoID: currentMeta?.videoId,
                                        title: nextTitle, kidsAtRank: kidsAtRank)
                }
                plog.info("preload ready: \(StreamRanking.qualityLabel(best), privacy: .public) for \(episodeToken, privacy: .public)")
            } else {
                plog.info("preload found nothing for \(episodeToken, privacy: .public); state=\(String(describing: completion), privacy: .public)")
            }
        }
    }

    /// Wait for the three auxiliary contributors registered for this exact episode. Empty and failed requests
    /// are terminal outcomes; a hung contributor is bounded by the same generation-owned batch deadline.
    @MainActor
    private func awaitPreloadAuxiliarySettlement(
        target: SourceIndexIdentity.TargetResolution,
        mediaTarget: SourceIndexIdentity.MediaServerTarget?,
        deadline: TimeInterval
    ) async -> PreloadAuxiliarySnapshot {
        var decision: SourceSettlementDecision = .waiting
        repeat {
            let expired = ProcessInfo.processInfo.systemUptime >= deadline
            decision = SourceSettlementPolicy.decide(
                raw: .terminal,
                auxiliary: [
                    preloadTorboxSearch.settlementState(for: target),
                    preloadSourceIndex.settlementState(for: target),
                    preloadMediaServers.settlementState(for: mediaTarget),
                ],
                deadlineExpired: expired
            )
            if decision.isSettled { break }
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                break
            }
        } while !Task.isCancelled

        return PreloadAuxiliarySnapshot(
            torbox: SourceIndexIdentity.mergeAuthorization(
                published: preloadTorboxSearch.publishedTarget, page: target
            ) != nil
                ? preloadTorboxSearch.streams : [],
            sourceIndex: SourceIndexIdentity.mergeAuthorization(
                published: preloadSourceIndex.publishedTarget, page: target
            ) != nil
                ? preloadSourceIndex.streams : [],
            mediaServers: SourceIndexIdentity.mediaServerMergeAuthorization(
                published: preloadMediaServers.publishedTarget, page: mediaTarget
            ) != nil
                ? preloadMediaServers.groups : [],
            settlement: decision
        )
    }

    /// Fetch every account add-on inside one bounded attempt. Per-provider terminal nil results still advance
    /// the sliding window, while a whole-batch timeout returns the completed subset for deadline settlement.
    private nonisolated static func fetchPreloadSourceGroups(
        providers: [EpisodeSourceProvider],
        attemptSequence: Int,
        episodeID: String,
        wantedAddonName: String?,
        deadline: TimeInterval
    ) async -> [CoreStreamSourceGroup] {
        await EpisodeSourceCollection.rawGroups(providers: providers, episodeID: episodeID,
            wantedAddon: wantedAddonName, deadline: deadline, attemptSequence: attemptSequence)
    }

    /// Rank settled metadata only. The existing account cache may influence
    /// ordering, but cannot authorize a provider call or an early media open.
    private nonisolated static func resolvePreloadedEpisode(
        groups: [CoreStreamSourceGroup],
        continuityHint: String?,
        bingeGroup: String?,
        pin: ResolvedPin?,
        sticky: (addon: String?, bingeGroup: String?)?,
        desiredAudioLanguage: String?,
        qualityFloor: Int?,
        keepInstantSource: Bool,
        debridCachedHashes: Set<String>,
        attemptDeadline: TimeInterval,
        diagnosticTarget: String,
        attemptSequence: Int
    ) async -> PreloadResolution? {
        guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < attemptDeadline else { return nil }

        let allStreams = groups.flatMap(\.streams)
        if let rows = BingePickDiagnostics.chosenAddonRows(groups, chosenAddon: sticky?.addon,
                                                           desiredAudio: desiredAudioLanguage,
                                                           debridCachedHashes: debridCachedHashes) {
            DiagnosticsLog.log("binge", "preload chosen rows target=\(diagnosticTarget) attempt=\(attemptSequence) \(rows)")
        }

        // `sticky` is the source the viewer chose BY HAND for this show and `providerPenalty` demotes an add-on
        // that just failed. Both are what stop the preload drifting to whichever provider answers fastest -
        // the drift the "wanted binge=X got=Y" line has been reporting. Preload of the NEXT episode is an
        // ADVANCE: preserve the chosen release exactly as in `play(episode:)`. The two MUST match so the
        // preload cannot warm a different source than the advance would then pick.
        let candidates = StreamRanking.rankedCandidates(
            groups,
            continuity: continuityHint,
            binge: bingeGroup,
            pin: pin,
            sticky: sticky, stickyAuthoritative: false,
            preserveChosenRelease: true,
            desiredAudioLanguage: desiredAudioLanguage,
            qualityFloor: qualityFloor,
            keepInstantSource: keepInstantSource,
            strictEpisode: true,
            providerPenalty: { ProviderHealth.penaltyActive(addonName: $0) },
            debridCachedHashes: debridCachedHashes
        )

        for candidate in candidates where !StreamRanking.continuityLanguageMismatch(candidate, desired: desiredAudioLanguage) {
            guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < attemptDeadline else { return nil }
            // A blocked winner defers to playback. Do not prepare another release.
            guard let selection = EpisodePreparationSelection(candidate) else { return nil }
            let supplier = BingePickDiagnostics.supplyingAddon(of: candidate, in: groups, chosenAddon: sticky?.addon)
            return PreloadResolution(
                stream: candidate,
                selection: selection,
                debridRef: nil,
                addonBase: groups.first { $0.addon == supplier && $0.streams.contains(candidate) }?.id,
                addon: supplier,
                alternatives: StreamRanking.episodeAlternatives(groups,
                    ranked: candidates.filter { EpisodePreparationSelection($0) != nil }, selected: candidate),
                streamCount: allStreams.count,
                bingeStreamCount: allStreams.filter {
                    $0.behaviorHints?.bingeGroup?.isEmpty == false
                }.count
            )
        }
        return nil
    }

    /// Keep the ready next episode for Continue Watching "Up next" once this player exits, the same record the
    /// iPhone player keeps, so Home starts this exact source instead of resolving the episode cold. Written only
    /// by the player that still owns its profile, for the watched series, under one Kids setting for the whole
    /// ranking, and never for a link that closes with this player. It is metadata only: no transport, engine or
    /// remux outlives the player, so a kept pick costs no memory on Apple TV.
    private func persistPreparedPick(_ ready: PreloadedEpisode, meta: PlaybackMeta?, originVideoID: String?,
                                     title: String?, kidsAtRank: Bool) {
        guard !leftPlayback, playbackMutationTarget.stillOwnsCurrentContext(core: core),
              let meta, let originVideoID, originVideoID != meta.videoId,
              let choice = ready.choice, choice.seriesKey == meta.libraryId,
              kidsAtRank == ProfileStore.activeIsKids(),
              PreparedEpisodePickPolicy.isPersistable(
                  url: ready.url, processOwnedLink: ready.debridRef?.nativeUsenetLease != nil
              ) else { return }
        let ref = ready.debridRef
        let rawTorrent = ready.isRawTorrent
        let file = StreamRanking.episodeFile(ready.stream)
        PreparedEpisodePickStore.record(PreparedEpisodePick(
            seriesID: meta.libraryId, originVideoID: originVideoID,
            videoID: meta.videoId, url: ready.url.absoluteString, title: title ?? meta.name,
            name: meta.name, type: meta.type,
            season: meta.season, episode: meta.episode, poster: meta.poster,
            qualityText: ready.signature, bingeGroup: ready.bingeGroup,
            headers: ready.stream.requestHeaders, torrent: rawTorrent,
            infoHash: rawTorrent ? ready.stream.infoHash : ref?.infoHash,
            fileIdx: rawTorrent ? ready.stream.fileIdx : ref?.fileIdx,
            debridService: ref?.service.rawValue,
            debridOrigin: InstalledDebridAccess.shared.playbackSlot(for: ref?.installedServiceID),
            debridFileId: ref?.fileId, debridTorrentId: ref?.torrentId,
            preparedAt: ready.preparedAt,
            stickyAddon: choice.addon, stickyBingeGroup: choice.bingeGroup,
            stickyAudioLanguage: choice.audioLanguage, stickyResolution: choice.resolution,
            supplyingAddon: ready.addon, watchedClass: choice.watchedClass?.rawValue,
            installation: ready.addonBase.flatMap { PlaybackInstallation.token(for: $0, profile: choice.profile) },
            measuredResolution: choice.measuredResolution, displayedHeight: choice.displayedHeight,
            preparedForKids: kidsAtRank,
            fileEvidence: .init(height: file.height, sourceGrade: file.grade?.rawValue,
                                releaseTeamKey: file.teamKey, numberedFileKey: file.numberedFileKey)
        ), profileID: ProfileStore.shared.activeID)
    }

    /// Retire this series' Up next pick, only under the profile that wrote it and only while this player is up.
    private func removePersistedPreparedPick() {
        guard let key = seriesStickyKey, !leftPlayback,
              playbackMutationTarget.stillOwnsCurrentContext(core: core) else { return }
        PreparedEpisodePickStore.remove(seriesID: key, profileID: ProfileStore.shared.activeID)
    }

    /// Retire every async owner behind the prepared episode. Generation invalidation makes a completion that
    /// was already queued on the main actor harmless. A separately primed torrent is closed when it is no
    /// longer useful; a season-pack hash shared with the playing episode remains alive.
    /// Every in-session reason (source, audio, continuity, owner or engine change) also retires the Up next pick.
    /// Leaving the player and a cold advance keep it, as on iPhone: Home decides at the press whether it still fits.
    private func invalidateNextEpisodePreparation(reason: String, keepPersistedPick: Bool = false) {
        nextVideo.invalidate()
        if !keepPersistedPick { removePersistedPreparedPick() }
        preloadGeneration &+= 1
        preloadTask?.cancel()
        preloadTask = nil
        warmNextTask?.cancel()
        warmNextTask = nil
        preloadPolicy.invalidate()
        preloadTorboxSearch.clearResults()
        preloadSourceIndex.clearResults()
        preloadMediaServers.clearResults()
        abandonPreparedTorrentEngine(fallback: preloaded)
        preloaded?.preparedRemux?.abandon(reason: reason)
        preloadTorrentLease = nil
        preloaded = nil
        warmedID = nil
        VXProbe.log("binge", "next episode preparation invalidated: \(reason)")
    }

    /// Stop every producer while retaining the exact ready value and engine until
    /// the replacement player command is admitted. A rejection can still clean it
    /// up; a successful admission adopts it.
    private func suspendNextEpisodePreparationForAdmission(reason: String) {
        preloadGeneration &+= 1
        preloadTask?.cancel()
        preloadTask = nil
        warmNextTask?.cancel()
        warmNextTask = nil
        preloadPolicy.invalidate()
        warmedID = nil
        VXProbe.log("binge", "next episode preparation suspended: \(reason)")
    }

    @discardableResult
    private func consumePreparedEpisode(_ episode: PreloadedEpisode) -> Bool {
        guard preloaded?.episodeID == episode.episodeID,
              preloaded?.generation == episode.generation else { return false }
        let adopted = preloadTorrentLease?.adopt() == true
        preloadTorrentLease = nil
        preloaded = nil
        warmedID = nil
        // Consumed in session: Up next must never start it a second time, so a failed advance resolves cold.
        removePersistedPreparedPick()
        // `engine=` names the TORRENT-ENGINE lease only, and a lease exists only for a RAW torrent preload
        // (`warmNextIfReady`'s `requiresTorrentPreparation` gate). A debrid or plain-URL preload never creates
        // one, so the old blanket "not-prepared" made every perfectly good debrid preload read as a failure -
        // and this line printing at all already proves the preload was admitted and issued. Report the SOURCE
        // KIND instead, and keep "not-prepared" for the one case it actually means something: a raw torrent
        // whose lease genuinely did not come up. Log text only - the lease semantics and every guard above
        // are unchanged.
        let kind: String
        if adopted { kind = "adopted" }
        else if episode.debridRef != nil { kind = "direct(debrid)" }
        else if episode.stream.url != nil { kind = "direct(url)" }
        else { kind = "not-prepared" }
        VXProbe.log("binge", "prepared episode admitted engine=\(kind)")
        return adopted
    }

    private func discardPreparedEpisode(_ episode: PreloadedEpisode, reason: String, keepPersistedPick: Bool = false) {
        guard preloaded?.episodeID == episode.episodeID,
              preloaded?.generation == episode.generation else { return }
        nextVideo.invalidate()
        if !keepPersistedPick { removePersistedPreparedPick() }
        abandonPreparedTorrentEngine(fallback: episode)
        episode.preparedRemux?.abandon(reason: reason)
        preloadTorrentLease = nil
        preloaded = nil
        warmedID = nil
        VXProbe.log("binge", "prepared episode discarded: \(reason)")
    }

    /// Close both an explicitly prepared lease and a raw-torrent fallback. The
    /// lease keeps the hash alive for a create completion that arrives after
    /// cancellation and will issue a second remove if still abandoned.
    private func abandonPreparedTorrentEngine(fallback: PreloadedEpisode?) {
        let lease = preloadTorrentLease
        _ = lease?.abandon()
        var hashes = Set<String>()
        if let lease { hashes.insert(lease.hash) }
        if fallback?.debridRef == nil,
           let hash = fallback?.stream.infoHash?.lowercased() {
            hashes.insert(hash)
        }
        for hash in RefusedTorrentRetention.removableHashes(
            hashes, current: currentTorrentHash, held: heldRefusedTorrent?.hash
        ) {
            closeTorrent(hash: hash)
        }
    }

    /// Hold a refused same-target raw torrent through the cold resolve (`RefusedTorrentRetention`). A hold left by
    /// an earlier advance is released first, kept only when this advance holds or consumes that same engine.
    private func holdRefusedPreparedTorrent(_ hash: String?, generation: Int, consumedRawTorrentHash: String?) {
        releaseRefusedPreparedTorrent(keeping: hash ?? consumedRawTorrentHash, generation: nil)
        heldRefusedTorrent = hash.map { RefusedTorrentRetention.Hold(hash: $0, generation: generation) }
    }

    /// Release the held engine, keeping it only when `keeping` is that same raw torrent or it is the one playing.
    /// A generation limits the release to the advance that holds it; nil releases any hold.
    private func releaseRefusedPreparedTorrent(keeping pickedRawTorrentHash: String?, generation: Int?) {
        guard let held = heldRefusedTorrent, generation == nil || held.generation == generation else { return }
        heldRefusedTorrent = nil
        if RefusedTorrentRetention.closesHeld(held.hash, keeping: pickedRawTorrentHash, current: currentTorrentHash) {
            closeTorrent(hash: held.hash)
        }
    }

    /// Prefix the libmpv-lane warm reads from the next-episode source. 32 MiB (was 16) so the warmed CDN-edge
    /// window covers what libmpv actually reads at a COLD open of a high-bitrate 4K stream - the container header
    /// PLUS `find_stream_info`'s analyzeduration probe, which on a ~40-80 Mbit/s source runs well past the first
    /// 16 MiB. The AVPlayer/remux lane (DV + debrid) does not use this: it pre-STARTS a real transport
    /// (prepareRemuxTransport) that is adopted at admission, so its jump is already near-instant. The plain
    /// libmpv lane cannot pre-open its demuxer without a second mpv core, which is deliberately not built (a
    /// jetsam-bound tvOS process cannot afford a second 4K pipeline, and a playlist-prefetch mount would bypass
    /// the resume-seek / first-frame-commit / Continue-Watching handoff); warming the edge across the real cold
    /// read window is the lightweight lever that removes most of the remaining gap.
    private static let nextEpisodeLibmpvWarmPrefixBytes = 32 << 20

    /// One ranged read of the chosen next-episode source shortly before the
    /// credits, so the provider has the file hot when auto-advance opens it; the
    /// cold start there is what used to cost 30 to 60 seconds. Torrents start
    /// their peer search at the same moment.
    private func warmNextIfReady() {
        guard NextEpisodePreloadPolicy.isTransportWarmEligible(
            position: currentTime,
            duration: duration
        ) else { return }
        guard var held = preloaded, held.selection.speculativeURL == held.url else { return }
        if warmedID == held.episodeID {
            // A refused warm left one retry behind it; run it once its backoff has passed.
            let now = ProcessInfo.processInfo.systemUptime
            guard let confirmsForbidden = held.warmRefusalRetry.takeDueRetry(now: now) else { return }
            held.warmConfirmsForbidden = confirmsForbidden
            preloaded = held
        }
        let pre = held
        guard preloadedSourceOwner?.isCurrent == true, pre.choice == continuityChoice else {
            invalidateNextEpisodePreparation(reason: "retained warm owner changed")
            return
        }
        let url = pre.url
        let target = NextEpisodePreloadPolicy.Target(
            episodeID: pre.episodeID, generation: preloadGeneration
        )
        guard preloadPolicy.isReady(for: target) else { return }
        warmedID = pre.episodeID
        preloaded?.warmIssuedAt = Date()
        // Cover libmpv's cold open and probe read window, sending the identity libmpv itself will send.
        let request = PlayerMediaRequestIdentity.warmRequest(
            url: url, headers: pre.stream.requestHeaders,
            range: 0...(Self.nextEpisodeLibmpvWarmPrefixBytes - 1), timeout: 60
        )
        let log = plog
        let id = VXProbeRedaction.identityToken(pre.episodeID)
        log.info("warming next episode source for \(id, privacy: .public)")
        warmNextTask?.cancel()
        warmNextTask = Task(priority: .utility) { @MainActor in
            guard !Task.isCancelled, target.generation == preloadGeneration,
                  preloadedSourceOwner?.isCurrent == true, pre.choice == continuityChoice else { return }
            do {
                let requiresTorrentPreparation = pre.isRawTorrent
                // Pick one transport warm-up before doing any network work. A prepared remux freezes the
                // same startup cohort the prefix GET would read, while raw torrents and ordinary direct
                // sources retain the existing bounded prefix warm-up.
                let mountIsOnDevice: Bool
                if case .onDevice = VortXExternalEngine.shared.mountPlan {
                    mountIsOnDevice = true
                } else {
                    mountIsOnDevice = false
                }
                let isDolbyVision = StreamRanking.isDolbyVision(pre.signature)
                let preparedMode = VortXPreparedRemuxCallerPolicy.mode(
                    avPlayerActive: coordinator.player is AVPlayerEngineController,
                    mountIsOnDevice: mountIsOnDevice,
                    rawTorrent: requiresTorrentPreparation,
                    dolbyVision: isDolbyVision,
                    dolbyVisionRemuxEligible: isDolbyVision
                        && PlayerEngineRouter.shouldDVRemux(url: pre.url),
                    plainRemuxEligible: !isDolbyVision
                        && PlayerEngineRouter.shouldPlainRemux(url: pre.url)
                )
                if requiresTorrentPreparation {
                    guard await preparePreloadedTorrent(
                        pre.stream,
                        target: target
                    ) else {
                        throw BoundedRangeWarmup.WarmupError.transport
                    }
                }
                guard !Task.isCancelled, target.generation == preloadGeneration,
                      preloadedSourceOwner?.isCurrent == true, pre.choice == continuityChoice else { return }
                let result: BoundedRangeWarmup.Result?
                let warmStarted = ProcessInfo.processInfo.systemUptime
                if VortXPreparedRemuxCallerPolicy.transportWarmPath(
                    preparedMode: preparedMode
                ) == .prefixRange {
                    let probe = await BoundedRangeWarmup.probe(
                        request, limit: Self.nextEpisodeLibmpvWarmPrefixBytes
                    )
                    DiagnosticsLog.log("binge", "preload warm receipt target=\(id) \(probe.receipt.logFields)")
                    if !requiresTorrentPreparation {
                        recordPreparedTransport(probe.receipt, for: pre, target: target, kind: "prepare")
                    }
                    result = try probe.result.get()
                } else {
                    result = nil
                }
                let warmElapsed = ProcessInfo.processInfo.systemUptime - warmStarted
                try Task.checkCancellation()
                // A raw torrent must prove it opens fast. A short head, or one slower than 8 MiB in 6 s (24 s for
                // this 32 MiB head), would open slowly at the advance, so the value is not kept: the engine is
                // retired once and the credits attempt may prepare the episode again (2026-12-12).
                if requiresTorrentPreparation {
                    let warmedBytes = result?.byteCount ?? 0
                    let elapsedMs = Int((warmElapsed * 1_000).rounded())
                    guard PreparedTorrentAdmissionPolicy.admitsWarm(
                        rawTorrent: true,
                        bytes: warmedBytes,
                        elapsed: warmElapsed,
                        requestedBytes: Self.nextEpisodeLibmpvWarmPrefixBytes
                    ) else {
                        DiagnosticsLog.log("binge", "preload torrent warm refused target=\(id) bytes=\(warmedBytes) elapsedMs=\(elapsedMs)")
                        await MainActor.run { () -> Void in
                            guard target.generation == preloadGeneration,
                                  preloaded?.episodeID == target.episodeID,
                                  preloaded?.generation == target.generation else { return }
                            warmNextTask = nil
                            let reopened = preloadPolicy.warmFailed(for: target)
                            discardPreparedEpisode(pre, reason: "slow raw torrent warm")
                            if reopened { preloadNextIfNeeded() }
                        }
                        return
                    }
                    DiagnosticsLog.log("binge", "preload torrent warm admitted target=\(id) bytes=\(warmedBytes) elapsedMs=\(elapsedMs)")
                    await MainActor.run { () -> Void in
                        guard target.generation == preloadGeneration,
                              preloaded?.episodeID == target.episodeID,
                              preloaded?.generation == target.generation else { return }
                        guard preloadedSourceOwner?.isCurrent == true, pre.choice == continuityChoice else { return }
                        preloaded?.torrentWarmed = true
                    }
                }
                // This transport phase deliberately sits outside the source-selection deadline. It may queue
                // behind the current episode's one producer until the credits, but it creates no AVPlayerItem
                // or decoder. Raw torrents keep only the tracker-aware create lease above.
                let preparedRemux: VortXPreparedRemuxAttachment?
                if let preparedMode,
                   VortXRemuxHandoffPolicy.canRetainPreparedTransport(
                    avRouteActive: coordinator.player is AVPlayerEngineController,
                    handoffPending: avToMPVHandoff != nil,
                    taskCancelled: Task.isCancelled
                   ) {
                    let owner = VortXPreparedRemuxOwnerIdentity(
                        mediaID: pre.episodeID,
                        generation: UInt64(max(0, pre.generation)),
                        sourceSignature: pre.signature
                    )
                    if let handle = await AVPlayerEngineController.prepareRemuxTransport(
                        input: pre.url,
                        headers: pre.stream.requestHeaders,
                        mode: preparedMode,
                        startAtSeconds: pre.preparedResumeOrigin,
                        ownerIdentity: owner
                    ) {
                        preparedRemux = VortXPreparedRemuxAttachment(
                            handle: handle,
                            ownerIdentity: owner
                        )
                    } else {
                        preparedRemux = nil
                    }
                } else {
                    preparedRemux = nil
                }
                try Task.checkCancellation()
                if let result {
                    log.info("warm result for \(id, privacy: .public): status=\(result.statusCode, privacy: .public) bytes=\(result.byteCount, privacy: .public)")
                } else {
                    log.info("warm result for \(id, privacy: .public): prepared-remux transport")
                }
                let retained = await MainActor.run {
                    guard target.generation == preloadGeneration,
                          preloaded?.episodeID == target.episodeID,
                          preloaded?.generation == target.generation,
                          VortXRemuxHandoffPolicy.canRetainPreparedTransport(
                            avRouteActive: coordinator.player is AVPlayerEngineController,
                            handoffPending: avToMPVHandoff != nil,
                            taskCancelled: Task.isCancelled
                          ) else { return false }
                    if let preparedRemux {
                        preloaded?.preparedRemux?.abandon(
                            reason: "replacement tvOS prepared remux"
                        )
                        preloaded?.preparedRemux = preparedRemux
                    }
                    warmNextTask = nil
                    return true
                }
                if !retained {
                    preparedRemux?.abandon(reason: "stale tvOS prepared remux completion")
                }
            } catch {
                guard !Task.isCancelled else { return }
                log.info("warm result for \(id, privacy: .public): failed")
                guard target.generation == preloadGeneration,
                      preloaded?.episodeID == target.episodeID,
                      preloaded?.generation == target.generation else { return }
                warmNextTask = nil
                if pre.isRawTorrent {
                    let reopened = preloadPolicy.warmFailed(for: target)
                    discardPreparedEpisode(pre, reason: "failed raw torrent warm")
                    if reopened { preloadNextIfNeeded() }
                } else if case BoundedRangeWarmup.WarmupError.rangeNotHonored(let status) = error,
                          var held = preloaded {
                    switch held.warmRefusalRetry.refused(statusCode: status,
                                                         confirmingForbidden: pre.warmConfirmsForbidden,
                                                         now: ProcessInfo.processInfo.systemUptime) {
                    case .deadLink:
                        // 404, 410, or a 403 its second probe repeated. Leave selection spent. Only a cold
                        // advance may resolve another URL.
                        discardPreparedEpisode(pre, reason: "dead prepared link")
                    case .retryScheduled(let at):
                        // A busy or failing server (or a first 403) says nothing about the link. Keep the pick
                        // and warm it once more after the backoff (the tick calls warmNextIfReady).
                        preloaded = held
                        let retryIn = Int((at - ProcessInfo.processInfo.systemUptime).rounded())
                        DiagnosticsLog.log("binge", "preload warm transient status=\(status) target=\(id) retryInS=\(retryIn)")
                    case .kept:
                        held.warmConfirmsForbidden = false
                        preloaded = held
                        DiagnosticsLog.log("binge", "preload warm kept status=\(status) target=\(id)")
                    }
                }
                // A timeout or ignored Range cannot disprove a direct link. Leave the pick in place.
            }
        }
    }

    /// A prepared raw torrent's engine holds no demand once its warm read ends, so its peers idle until the
    /// advance opens it. Once inside the near-credits window, read the held pick's head again and a bounded
    /// tail. The head must still meet the measured rate. A failed optional tail never discards the pick.
    private func keepPreparedTorrentWarmIfDue() {
        guard let pre = preloaded, pre.selection.speculativeURL == pre.url,
              PreparedTorrentAdmissionPolicy.keepsWarmNow(
                warmedRawTorrent: pre.torrentWarmed,
                alreadyKeptWarm: pre.torrentKeptWarm,
                position: currentTime,
                duration: duration
              ),
              preloadTorrentLease?.canStartRangeWarmup == true else { return }
        guard preloadedSourceOwner?.isCurrent == true, pre.choice == continuityChoice else {
            invalidateNextEpisodePreparation(reason: "retained keep warm owner changed")
            return
        }
        let target = NextEpisodePreloadPolicy.Target(
            episodeID: pre.episodeID, generation: preloadGeneration
        )
        guard pre.generation == target.generation, preloadPolicy.isReady(for: target) else { return }
        preloaded?.torrentKeptWarm = true
        let headBytes = Self.nextEpisodeLibmpvWarmPrefixBytes
        let request = PlayerMediaRequestIdentity.warmRequest(
            url: pre.url, headers: pre.stream.requestHeaders, range: 0...(headBytes - 1), timeout: 60
        )
        let id = VXProbeRedaction.identityToken(pre.episodeID)
        warmNextTask?.cancel()
        warmNextTask = Task(priority: .utility) { @MainActor in
            guard !Task.isCancelled, target.generation == preloadGeneration,
                  preloadedSourceOwner?.isCurrent == true, pre.choice == continuityChoice else { return }
            let headStarted = ProcessInfo.processInfo.systemUptime
            let head = try? await BoundedRangeWarmup.fetch(request, limit: headBytes)
            let elapsed = ProcessInfo.processInfo.systemUptime - headStarted
            let headMs = Int((elapsed * 1_000).rounded())
            guard !Task.isCancelled, target.generation == preloadGeneration,
                  preloadedSourceOwner?.isCurrent == true, pre.choice == continuityChoice else { return }
            guard PreparedTorrentAdmissionPolicy.admitsWarm(rawTorrent: true,
                bytes: head?.byteCount ?? 0, elapsed: elapsed, requestedBytes: headBytes) else {
                warmNextTask = nil
                discardPreparedEpisode(pre, reason: "raw torrent keep warm refused")
                return
            }
            let headOutcome: String
            var tailOutcome = "skipped"
            var tailMs = 0
            if let head {
                headOutcome = "\(head.byteCount)"
                if let tail = PreparedTorrentAdmissionPolicy.keepWarmTailRange(
                    totalLength: head.totalLength, headBytes: head.byteCount
                ) {
                    let tailStarted = ProcessInfo.processInfo.systemUptime
                    let tailRead = try? await BoundedRangeWarmup.fetch(request, range: tail)
                    tailMs = Int(((ProcessInfo.processInfo.systemUptime - tailStarted) * 1_000).rounded())
                    guard !Task.isCancelled else { return }
                    if let tailRead { tailOutcome = "\(tailRead.byteCount)" } else { tailOutcome = "failed" }
                }
            } else {
                headOutcome = "failed"
            }
            DiagnosticsLog.log("binge", "preload keep warm target=\(id) headBytes=\(headOutcome) headMs=\(headMs) tailBytes=\(tailOutcome) tailMs=\(tailMs)")
            await MainActor.run { () -> Void in
                guard target.generation == preloadGeneration,
                      preloaded?.episodeID == target.episodeID,
                      preloaded?.generation == target.generation else { return }
                warmNextTask = nil
            }
        }
    }

    private func updateNextVideo(position: Double, accepted: Bool) {
        guard let held = preloaded, held.generation == preloadGeneration,
              let owner = preloadedSourceOwner,
              preloadPolicy.isReady(for: .init(episodeID: held.episodeID, generation: held.generation)),
              let choice = held.choice, let meta = curMeta else { return }
        let key = NextVideoPreloader.Key(episode: held.episodeID, generation: held.generation, source: held.url)
        // A transient pause or buffering sample can delay a new read. Only an
        // ownership or policy change revokes a request already sent to the add-on.
        let eligible = accepted && hasStartedPlaying && !buffering && !isPaused && !scrubbing
        nextVideo.update(key, position: position, duration: duration, eligible: eligible,
                         expectedSize: held.stream.behaviorHints?.videoSize, authorized: {
            !loadFailed && !leftPlayback && !isCurrentLiveStream && !switchingEpisode && pendingAdvance == nil
                && !sleepAtEpisodeEnd && !upNextSuppressed && downloadedPlayback == nil
                && (coordinator.player is MPVMetalViewController
                    || (isAetherEngineActive && held.preparedRemux == nil)
                    || (coordinator.player as? AVPlayerEngineController)?.canMountBufferedVideo == true)
                && RemoteConfig.snapshot.isFeatureOn(PreparedTransportPolicy.remoteConfigKey,
                                                      default: PreparedTransportPolicy.bakedDefault)
        }, allow: {
            if let av = coordinator.player as? AVPlayerEngineController {
                guard held.preparedRemux == nil, av.acceptsBufferedVideo(held.url, stream: held.stream) else { return false }
            }
            guard held.debridRef == nil, held.stream.requestHeaders?.isEmpty ?? true,
                  ["mkv", "webm", "mp4", "m4v", "mov"].contains(key.source.pathExtension.lowercased()),
                  EpisodePlaybackIdentity.canIssueEpisodeSwitch(currentVideoID: meta.videoId, targetVideoID: key.episode,
                                                                currentURL: curURL, targetURL: key.source),
                  playbackMutationTarget.stillOwnsCurrentContext(core: core), ownsWatchedRelease,
                  choice == continuityChoice, hasNextEpisode,
                  WatchedRelease.isSuccessor(key.episode, after: meta.videoId,
                                             in: allEpisodes.map { ($0.id, $0.season, $0.episode) }),
                  owner.watchedRelease(choice)?.admitsPrepared(held.stream, url: key.source, base: held.addonBase) == true,
                  !PlaybackTitleQueue.shared.ownsActive(playbackQueueToken, meta: meta),
                  !BingePrefetchArmGate.stillWatchingDue(promptEnabled: stillWatchingPromptEnabled,
                      consecutiveAutoAdvances: consecutiveAutoAdvances, after: stillWatchingAfterEpisodes)
            else { return false }
            return true
        }, current: { owner.isCurrent })
    }

    /// Arms the libmpv prefetch of the held next episode (BingePrefetchHandoff.swift) in the last 150 s, on a
    /// tick whose end would hand off to playNext, once the near-credits refresh can no longer move its URL.
    /// Baked off on Apple TV; the remote switch turns it on.
    private func armBingePrefetchIfEligible(position: Double) {
        guard let mpv = coordinator.player as? MPVMetalViewController, mpv.bingePrefetchCanArm,
              BingePrefetchConfig.isEnabled(platform: .current, feature: { RemoteConfig.snapshot.isFeatureOn($0, default: $1) }),
              PreparedEpisodeAttemptPolicy.isTransportRefreshWindow(position: position, duration: duration),
              hasNextEpisode, let pre = preloaded, warmedID == pre.episodeID,
              pre.selection.speculativeURL == pre.url,
              preloadedSourceOwner?.isCurrent == true, pre.choice == continuityChoice else { return }
        let target = NextEpisodePreloadPolicy.Target(episodeID: pre.episodeID, generation: preloadGeneration)
        let finalEnabled = RemoteConfig.snapshot.isFeatureOn(PreparedTransportPolicy.remoteConfigKey,
                                                             default: PreparedTransportPolicy.bakedDefault)
        let refreshes = finalEnabled && PreparedTransportPolicy.refreshesNearCredits(
            url: pre.url, requestHeaders: pre.stream.requestHeaders, rawTorrent: pre.isRawTorrent)
        let headerless = pre.stream.requestHeaders?.isEmpty ?? true
        // The URL loadIntoPlayer opens: the adopted final URL, the add-on link, or (with headers) the loopback
        // proxy, which the gate refuses.
        let finalTransport = headerless
            ? PreparedTransportPolicy.adoptedURL(pre.transport, episodeID: pre.episodeID, sourceURL: pre.url,
                                                 enabled: finalEnabled, now: Date())
            : nil
        let opened = finalTransport ?? (headerless ? pre.url : StremioServer.proxiedURL(
            for: pre.url, headers: pre.stream.requestHeaders ?? [:]) ?? pre.url)
        // autoAdvanceDecision's own route, one tick ahead (BingeEpisodeEndRoute).
        let endState = BingeEpisodeEndState(
            sleepAtEpisodeEnd: sleepAtEpisodeEnd, upNextSuppressed: upNextSuppressed,
            queueOwnsTitle: curMeta.map { PlaybackTitleQueue.shared.ownsActive(playbackQueueToken, meta: $0) } ?? false,
            downloadedEpisode: downloadedPlayback != nil && isEpisodePlaybackContext,
            nextEpisodeAvailable: hasNextEpisode
        )
        let candidate = BingePrefetchArmCandidate(
            enabled: true,
            libmpvLane: true,
            live: isCurrentLiveStream,
            inArmWindow: true,
            autoplayAdvances: BingeEpisodeEndRoute.route(endState) == .nextEpisode,
            stillWatchingDue: BingePrefetchArmGate.stillWatchingDue(
                promptEnabled: stillWatchingPromptEnabled, consecutiveAutoAdvances: consecutiveAutoAdvances,
                after: stillWatchingAfterEpisodes),
            advanceInFlight: pendingAdvance != nil,
            transportSettled: preloadPolicy.isReady(for: target) && pre.generation == target.generation
                && !pre.transportRefreshInFlight && (!refreshes || pre.transportRefreshed),
            url: opened
        )
        guard BingePrefetchArmGate.hold(candidate) == nil,
              mpv.armBingePrefetch(url: opened, headers: finalTransport == nil ? pre.stream.requestHeaders : nil)
        else { return }
        bingePrefetchArm = BingePrefetchArmRecord(episodeID: pre.episodeID, sourceURL: pre.url,
                                                  finalTransport: finalTransport,
                                                  resolvedAt: finalTransport == nil ? nil : pre.transport?.resolvedAt)
    }

    /// A retained HTTP link is read once more (1 MiB) in the last 150 s, so the final URL the advance may hand
    /// to libmpv is minutes old (`PreparedTransportPolicy`). Skipped while the switch is off, for headered or
    /// local links and raw torrents, and when the last warm or capture is under two minutes old.
    private func refreshPreparedTransportIfDue() {
        guard let pre = preloaded, !pre.transportRefreshed, warmedID == pre.episodeID,
              pre.selection.speculativeURL == pre.url,
              PreparedEpisodeAttemptPolicy.isTransportRefreshWindow(position: currentTime, duration: duration),
              RemoteConfig.snapshot.isFeatureOn(PreparedTransportPolicy.remoteConfigKey,
                                                default: PreparedTransportPolicy.bakedDefault),
              PreparedTransportPolicy.refreshesNearCredits(
                url: pre.url, requestHeaders: pre.stream.requestHeaders, rawTorrent: pre.isRawTorrent
              ) else { return }
        guard preloadedSourceOwner?.isCurrent == true, pre.choice == continuityChoice else { return }
        let target = NextEpisodePreloadPolicy.Target(
            episodeID: pre.episodeID, generation: preloadGeneration
        )
        guard pre.generation == target.generation, preloadPolicy.isReady(for: target) else { return }
        preloaded?.transportRefreshed = true
        guard PreparedTransportPolicy.nearCreditsRefreshDue(
            capturedAt: pre.transport?.resolvedAt ?? pre.warmIssuedAt, now: Date()
        ) else { return }
        let bytes = PreparedTransportPolicy.nearCreditsRefreshBytes
        let request = PlayerMediaRequestIdentity.warmRequest(
            url: pre.url, headers: pre.stream.requestHeaders, range: 0...(bytes - 1), timeout: 30
        )
        let id = VXProbeRedaction.identityToken(pre.episodeID)
        preloaded?.transportRefreshInFlight = true
        Task(priority: .utility) { @MainActor in
            defer {
                if preloaded?.episodeID == pre.episodeID { preloaded?.transportRefreshInFlight = false }
            }
            guard !Task.isCancelled, target.generation == preloadGeneration else { return }
            let probe = await BoundedRangeWarmup.probe(request, limit: bytes)
            DiagnosticsLog.log("binge", "preload warm kind=refresh target=\(id) \(probe.receipt.logFields)")
            recordPreparedTransport(probe.receipt, for: pre, target: target, kind: "refresh")
        }
    }

    /// Keep the final URL a warm of the held pick proved (or forget the old one when it proved none), only
    /// while that exact pick is still held. One release line, host only.
    private func recordPreparedTransport(_ receipt: BoundedRangeWarmup.Receipt, for pre: PreloadedEpisode,
                                         target: NextEpisodePreloadPolicy.Target, kind: String) {
        guard target.generation == preloadGeneration,
              preloaded?.episodeID == target.episodeID,
              preloaded?.generation == target.generation,
              preloaded?.url == pre.url else { return }
        let id = VXProbeRedaction.identityToken(pre.episodeID)
        switch PreparedTransportPolicy.capture(
            sourceURL: pre.url, requestHeaders: pre.stream.requestHeaders,
            videoSize: pre.stream.behaviorHints?.videoSize, receipt: receipt,
            episodeID: pre.episodeID, now: Date()
        ) {
        case .success(let transport):
            preloaded?.transport = transport
            DiagnosticsLog.log("binge", "preload transport kind=\(kind) target=\(id) capture=final host=\(transport.host)")
        case .failure(let reason):
            preloaded?.transport = nil
            DiagnosticsLog.log("binge", "preload transport kind=\(kind) target=\(id) capture=none reason=\(reason.rawValue)")
        }
    }

    /// Prepare the raw-torrent engine under an owned, generation-fenced lease.
    /// Cancellation cannot resurrect a stale engine: an abandoned lease removes
    /// any create that still completes after invalidation.
    private func preparePreloadedTorrent(
        _ stream: CoreStream,
        target: NextEpisodePreloadPolicy.Target
    ) async -> Bool {
        guard !PlaybackSettings.torrentsDisabled else { return false }
        guard stream.url == nil,
              let hash = stream.infoHash?.lowercased(),
              let url = URL(string: "\(StremioServer.base)/\(hash)/create") else {
            return false
        }

        if let old = preloadTorrentLease, old.hash != hash {
            _ = old.abandon()
            for stale in RefusedTorrentRetention.removableHashes(
                [old.hash], current: currentTorrentHash, held: heldRefusedTorrent?.hash
            ) { closeTorrent(hash: stale) }
        }
        let sources = TorrentTrackers.sources(forHash: hash, streamSources: stream.sources)
        let body: [String: Any] = [
            "torrent": ["infoHash": hash],
            "peerSearch": ["sources": sources, "min": 40, "max": 150]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else {
            return false
        }
        let lease = NextEpisodeTorrentPreparationLease(target: target, hash: hash)
        preloadTorrentLease = lease

        await StremioServer.applyServerConfig(maxAttempts: 3)
        guard !Task.isCancelled,
              target.generation == preloadGeneration,
              lease.currentDisposition == .active,
              preloadTorrentLease === lease,
              preloaded?.episodeID == target.episodeID,
              preloaded?.generation == target.generation else {
            _ = lease.abandon()
            if preloadTorrentLease === lease { preloadTorrentLease = nil }
            for stale in RefusedTorrentRetention.removableHashes(
                [hash], current: currentTorrentHash, held: heldRefusedTorrent?.hash
            ) { closeTorrent(hash: stale) }
            return false
        }

        let status: Int
        do {
            status = try await TorrentCreateTransport.shared.create(url: url, jsonBody: data)
        } catch {
            status = 0
        }

        let stillOwned = !Task.isCancelled
            && status / 100 == 2
            && target.generation == preloadGeneration
            && lease.currentDisposition == .active
            && preloadTorrentLease === lease
            && preloaded?.episodeID == target.episodeID
            && preloaded?.generation == target.generation
        if stillOwned {
            _ = lease.markCreateSucceeded()
        } else {
            _ = lease.abandon()
            if preloadTorrentLease === lease { preloadTorrentLease = nil }
            for stale in RefusedTorrentRetention.removableHashes(
                [hash], current: currentTorrentHash, held: heldRefusedTorrent?.hash
            ) { closeTorrent(hash: stale) }
        }
        VXProbe.log(
            "binge",
            "preload torrent prepare status=\(status) owned=\(stillOwned ? "true" : "false")"
        )
        return stillOwned && lease.canStartRangeWarmup
    }

    /// Torrents: ask the embedded server to start fetching peers before playback. No-op for url/debrid.
    private func prepareTorrent(_ stream: CoreStream) {
        guard !PlaybackSettings.torrentsDisabled else { return }
        guard stream.url == nil, let hash = stream.infoHash?.lowercased(),
              let url = URL(string: "\(StremioServer.base)/\(hash)/create") else { return }
        let sources = TorrentTrackers.sources(forHash: hash, streamSources: stream.sources)
        let body: [String: Any] = ["torrent": ["infoHash": hash],
                                   "peerSearch": ["sources": sources, "min": 40, "max": 150]]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        // Guarantee the TV-safe cache + connection cap is applied BEFORE this engine is created: the server
        // reads cacheSize + btMaxConnections at engine-creation time (enginefs.getDefaults), and the boot-time
        // apply can silently miss on a slow cold start -- leaving this engine at the 2 GB default cache + 55
        // connections, which jetsams the whole 2 GB Apple TV under torrent load (the owner's "server crash /
        // hang after finishing one title and opening another" report). A quick (<=3 try) VERIFIED apply here
        // makes every torrent engine start capped, not just when the one-shot boot POST happened to land.
        // No-op on a custom remote server (applyServerConfig returns immediately when isCustom).
        Task {
            await StremioServer.applyServerConfig(maxAttempts: 3)
            do {
                let status = try await TorrentCreateTransport.shared.create(url: url, jsonBody: data)
                if status / 100 != 2 {
                    DiagnosticsLog.log("torrent", "create HTTP \(status) for \(hash.prefix(8))")
                }
            } catch {
                DiagnosticsLog.log("torrent", "create failed for \(hash.prefix(8)): \(error.localizedDescription)")
            }
        }
    }

    /// Tell the embedded server to destroy a torrent engine (GET /{hash}/remove). Each engine
    /// holds peers, sockets, and a growing disk/RAM cache; leaving them running when we switch
    /// source, auto-fail over, advance an episode, or close the player piled them up until the
    /// server's RSS ballooned and it stopped answering (the 0.2.48 "torrents stopped playing,
    /// server went offline" regression). Symmetric with prepareTorrent's create.
    private func closeTorrent(hash: String) {
        let h = hash.lowercased()
        guard h.count == 40, let url = URL(string: "\(StremioServer.base)/\(h)/remove") else { return }
        DiagnosticsLog.log("torrent", "remove engine \(h.prefix(8))")
        URLSession.shared.dataTask(with: url).resume()
    }

    /// The single "user really left playback" exit. Destroys the live torrent engine (no-op for
    /// direct/debrid) right before dismissing, so the engine is freed on a GENUINE exit but never on
    /// a SwiftUI `.id(req.id)` rebuild - onDisappear no longer tears it down (see Fix B). Every real
    /// exit (Back-to-exit, the close button, the terminal auto-advance) routes through here, so no
    /// engine is leaked.
    private func leavePlayback() {
        if downloadedPlayback != nil, leftPlayback { onClose(); return }
        invalidateWatchParty()
        invalidateSubtitlePresentationForReplacement()
        pendingAdvance?.debridRef?.nativeUsenetLease?.close()
        curDebridRef?.nativeUsenetLease?.close()
        failedEpisodeResolutionTarget = nil
        resetRapidBufferingRecovery(reason: "playback exit")
        clearPostFrameResumeSeekWatchdog()
        let exitLoadToken = coordinator.player?.activeLoadToken
        let assetSanityAccepted = assetSanityAttempt.isAccepted(owner: exitLoadToken)
        // Capture under the original load before invalidation retires its settled witness.
        let exitStopPosition = admittedStopPosition(currentTime, owner: exitLoadToken)
        let exitHistoryDuration = automaticHistoryDuration(owner: exitLoadToken)
        cancelTerminalFinalityRefresh()
        cancelDirectResumeInventoryRefresh()
        exitAcceptedLoadToken = assetSanityAccepted ? exitLoadToken : nil
        exitAcceptedHistoryDuration = assetSanityAccepted ? exitHistoryDuration : nil
        leftPlayback = true   // FIRST: a pending EOF last-chance backfill must never resurrect a player the user left
        sourceRanking.retire()
        firstFrameCover.retire()
        cancelEmptySourceRecovery()
        refreshPlaybackIdleTimer()
        refindTask?.cancel(); refindTask = nil; refinding = false   // a settling re-find must not retry into a left player
        directResumeSourceTask?.cancel(); directResumeSourceTask = nil
        directResumeSourceGeneration = UUID()
        subtitleTiming.endPlayback()   // writes a debounced hand timing at once and removes the load's subtitle files
        invalidateEpisodeResolution()
        eofFrozenAtTerminal = false; terminalAdvanceDeadlineTask?.cancel(); terminalAdvanceDeadlineTask = nil
        nextVideo.stop()
        invalidateNextEpisodePreparation(reason: "playback exit", keepPersistedPick: true)
        avToMPVHandoffTask?.cancel()
        invalidateLocalTrickplayCapture()
        cancelAssetSanityObservationDeadline()
        persistenceBlockedForExit = hasUncommittedIssuedMedia
        episodeSwitchGeneration &+= 1
        sourceResolutionTask?.cancel()
        sourceResolutionTask = nil
        sourceSwitchGeneration &+= 1
        resumeRetryGeneration &+= 1
        pendingAdvance = nil
        supersededAdvance = nil
        switchingEpisode = false
        autoRetryTask?.cancel()
        // Aether's settled witness belongs to the active decoder. Flush while that exact
        // owner is still admitted; invalidation below retires it before onDisappear.
        // The later flush fails closed, while this save retains save-then-engine-sync order.
        let isDownloadedHandoff = downloadedSuccessor != nil
        if (isAetherEngineActive || isDownloadedHandoff), !persistenceBlockedForExit {
            flushExitProgress(integrityOwner: exitLoadToken, assetSanityAccepted: assetSanityAccepted)
            downloadHandoffProgressFlushed = isDownloadedHandoff
        }
        coordinator.player?.invalidateLoadToken()
        // External sync (Trakt/SIMKL): scrobble STOP on a genuine user exit (Back / close / terminal
        // auto-advance). Additive + fail-soft + gated + once-latched inside the coordinator; a no-op with
        // empty creds. Near the end this records the watch (deduped against the 90%/EOF record); mid-title it
        // saves a resume/pause point (live scrobble only).
        if !persistenceBlockedForExit, assetSanityAccepted,
           !isCurrentLiveStream, let m = curMeta, let exitStopPosition, let exitHistoryDuration {
            ScrobbleCoordinator.shared.playbackStopped(
                m, position: exitStopPosition, duration: exitHistoryDuration, sessionToken: playbackSessionID
            )
        }
        releaseRefusedPreparedTorrent(keeping: nil, generation: nil)
        if let hash = currentTorrentHash { closeTorrent(hash: hash) }
        // F5: capture whether this session had the DV remux mounted BEFORE stop() nils it. The remux lane and
        // the embedded node server share one jetsam budget, and on a stalled-CDN demote the remux thread + its
        // buffer can linger seconds; after teardown we re-assert the TV-safe server cache cap so the server's
        // footprint is nudged back down. Read via the same cast maybeResume uses.
        let wasRemuxMounted = (coordinator.player as? AVPlayerEngineController)?.isRemuxMounted == true
        // Force the OLD engine to halt decode + network and BEGIN teardown synchronously, right now, instead
        // of leaving it to whenever SwiftUI gets around to dismantle*. This is THE debrid crash fix: a debrid
        // title holds the FULL remote demuxer read-ahead + a 4K decoder, and without this stop() that engine
        // was still alive when the next title's player allocated its own buffers -- two decoding players
        // straddling on a 2 GB Apple TV jetsam-killed the whole device (the owner's "finish/stop, browse, open
        // another -> hang"). stop() is idempotent (guards on a live handle/item) so SwiftUI's later dismantle
        // is a harmless no-op, and this runs ONLY on a genuine exit (Back, close, terminal auto-advance), never
        // on an in-place source/episode switch or an onDisappear rebuild, so normal playback is untouched.
        coordinator.player?.stop()
        // Wipe the configurable on-disk streaming cache for the title that just finished/closed, so a
        // completed movie or episode never leaves its buffer on disk (the owner's clear-on-finish
        // guardrail). No-op when the disk cache is off or empty. This runs ONLY on a genuine exit
        // (Back / close / terminal auto-advance), never on an in-place source/episode switch, and is
        // additive: it does not touch the stop() teardown above.
        DiskCacheSetting.clearCache()
        if wasRemuxMounted { Self.replayServerConfigAfterRemux() }
        if let successor = downloadedSuccessor, let onDownloadedAdvance {
            downloadedSuccessor = nil
            onDownloadedAdvance(successor)
        } else {
            onClose()
        }
    }

    /// F5: after a remux-mounted session tears down, re-assert the TV-safe streaming-server cache cap
    /// (maxAttempts:1, detached) and log the process resident footprint on either side, so a diagnostics
    /// export shows whether the remux lane's teardown actually returned RAM to the shared jetsam budget.
    /// Deliberately does NOT call malloc_zone_pressure_relief (excluded pending on-device evaluation).
    /// Fire-and-forget: applyServerConfig already fails soft, so this never affects the exit path.
    private static func replayServerConfigAfterRemux() {
        Task.detached(priority: .utility) {
            let before = VXProbe.residentMemoryMB()
            let ok = await StremioServer.applyServerConfig(maxAttempts: 1)
            let after = VXProbe.residentMemoryMB()
            let beforeText = before.map { String(format: "%.0f", $0) } ?? "?"
            let afterText = after.map { String(format: "%.0f", $0) } ?? "?"
            DiagnosticsLog.log("server", "post-remux server-config replay ok=\(ok) rssMB \(beforeText) -> \(afterText)")
        }
    }

    /// The 40-hex info-hash of the currently playing torrent, or nil for a direct/debrid stream. Classified by
    /// `streamingServerTorrentHash`, the SAME matcher `isTorrentPlayback` uses: this used to demand an exact
    /// host AND port of its own, so once the in-process server rebound a fresh ephemeral port under a mounted
    /// torrent this answered nil, `leavePlayback` skipped `closeTorrent`, and the swarm (peers/sockets/cache)
    /// leaked across plays - the RSS balloon the embedded path's remove() exists to prevent.
    private var currentTorrentHash: String? { streamingServerTorrentHash(of: curURL) }

    // MARK: - Playback helpers

    /// Seek to the saved position once BOTH the resume offset is fetched and the duration is known.
    /// No-op for live: a live stream's "position" is just elapsed buffer wall-clock, so seeking into a
    /// stored offset is meaningless (and would jump into the past). Mirrors PlayerScreen's live guard.
    private func maybeResume() {
        guard !isCurrentLiveStream else { return }
        var duration = self.duration
        if let owner = recoveryPauseOwner, recoveryPauseIntent,
           let mpv = coordinator.player as? MPVMetalViewController {
            guard let loadedDuration = mpv.durationForPausedRecovery(owner: owner) else { return }
            duration = loadedDuration
        }
        guard !appliedResume, duration > 0, let r = resumeSeconds else { return }
        appliedResume = true
        // One-shot: the marker describes THIS value, and this is the moment it is spent.
        let midPlayRecovery = resumeIsMidPlayRecovery
        resumeIsMidPlayRecovery = false
        // The near-end rule exists for a FRESH play: a stored offset in the credits should start the title at 0
        // rather than drop the viewer into the last few seconds. A mid-play recovery is the opposite case - the
        // value is the live play head of a mount that just died - so applying it there restarted the whole
        // episode for a source that failed eight seconds from the end. The trivial-position floor still applies
        // either way, except an exact-owned local-starvation recovery of the opening seconds.
        let shortResumeAdmitted = TVLocalNNTPShortResumePolicy.admits(
            target: r, duration: duration, ownedTarget: localNNTPShortResume?.target,
            ownerMatches: localNNTPShortResume?.owner == coordinator.player?.activeLoadToken)
        guard r > 5 || shortResumeAdmitted, midPlayRecovery || r < duration - 10 else {
            if coordinator.player?.ownsEditionResumeOrigin(seconds: r) == true {
                coordinator.player?.seek(to: 0) // keep the fresh-play trivial/near-end rule
            }
            DiagnosticsLog.log(
                "playback",
                String(format: "resume decision=no-seek value=%.3fs duration=%.3fs", r, duration)
            )
            return
        }   // ignore trivial / (fresh-play) near-end positions
        if coordinator.player?.ownsEditionResumeOrigin(seconds: r) == true {
            if r >= duration { coordinator.player?.seek(to: 0); return }
            // The mount already received this origin; do not replace its initial positioning.
            suppressedResumeFloor = max(suppressedResumeFloor ?? 0, r)
            return
        }
        // A remux resume is fulfilled before mount by rebuilding from the configured source origin. Do not seek
        // AVPlayer into a forward-only playlist after mount. Verify the achieved keyframe origin instead; only
        // a genuinely unreachable request needs the progress floor and an unavailable notice.
        if let av = coordinator.player as? AVPlayerEngineController,
           let origin = av.achievedRemuxTimelineOriginSeconds {
            let retainedFloor = DeferredResumeSeekReconciliationPolicy.floorAfterAutomaticResume(
                currentFloor: suppressedResumeFloor, abandonment: abandonedResumeRecovery,
                currentOwner: av.activeLoadToken, proposedFloor: nil, retirement: retiredResumePersistenceFloor,
                currentMedia: resumeMediaIdentity(for: av.activeLoadToken)
            )
            // A5 mirror: a carried head at or past this asset's own duration is out of range for THIS stream
            // (a wrong or much shorter replacement), so do not land at the tail. Start from the beginning and
            // let A5b's sanity policy route a true decoy to a working source.
            if r >= duration {
                suppressedResumeFloor = retainedFloor
                currentTime = 0
                lastSaved = 0
                DiagnosticsLog.log("dv", "resume to \(Int(r))s past asset duration \(Int(duration))s; starting from 0")
                return
            }
            switch RemuxResumePolicy.preStartSeek(target: r, origin: origin) {
            case .satisfied:
                suppressedResumeFloor = retainedFloor
                // Never present a landed position past the end of this asset (mirrors the libmpv clamp).
                let landed = min(max(0, origin), max(0, duration - 5))
                currentTime = landed
                lastSaved = landed
                DiagnosticsLog.log("dv", "resume to \(Int(r))s satisfied by remux origin \(Int(origin))s")
            case .hidePreroll:
                // AVPlayerEngine issues the actual corrective local seek (root-cause report section 7); this
                // is only the UI/progress bookkeeping. Once that seek lands, the viewer sees `r`, not `origin`,
                // so report `r` here too - showing `origin` would desync the scrubber from the hidden frames.
                suppressedResumeFloor = retainedFloor
                let landed = min(max(0, r), max(0, duration - 5))
                currentTime = landed
                lastSaved = landed
                DiagnosticsLog.log("dv", "resume to \(Int(r))s hides \(String(format: "%.3f", r - origin))s of keyframe preroll from remux origin \(Int(origin))s")
            case .unreachable:
                let floor = min(max(0, r), max(0, duration - 5))
                suppressedResumeFloor = max(suppressedResumeFloor ?? 0, floor)
                lastSaved = suppressedResumeFloor ?? floor
                showEngineNote("That resume point is unavailable for this source. Playing from the earliest available position.")
                DiagnosticsLog.log("dv", "resume to \(Int(r))s unavailable from remux origin \(Int(origin))s; progress floor retained")
            }
            return
        }
        let resumeLane = coordinator.player?.diagnosticLane ?? "unknown"
        // A5: clamp the carried resume head into THIS stream before seeking. A mid-play source switch hands over
        // the ORIGIN stream's live play head, which can land past the end of a different or much shorter
        // replacement asset (a 19.728s head seeked into an 8.000s decoy). A head at or past this duration is out
        // of range for this stream, so start from the beginning rather than jump to the tail; A5b's sanity policy
        // separately routes a true decoy to a working source. Otherwise clamp to 5s from the end (mirrors
        // scrubCeiling), NOT 10s, which would regress a legitimate near-credits recovery.
        let target = r >= duration ? 0 : min(max(0, r), max(0, duration - 5))
        if !permitsDecoderResumeSeek, let owner = coordinator.player?.activeLoadToken {
            reconcileUnavailableResume(target: target, actualPosition: confirmedRawPosition(owner: owner), owner: owner)
            return
        }
        DiagnosticsLog.log(
            "playback",
            String(format: "resume decision=seek value=%.3fs target=%.3fs duration=%.3fs", r, target, duration)
                + " lane=\(resumeLane) recovery=\(midPlayRecovery ? "Y" : "N")"
        )
        // Defer the seek to the first frame rather than issuing it now: a pre-first-frame absolute seek on a
        // cold libmpv pipeline arms the cache-emptying hold and wedges video output (blank + frozen timer). Once
        // the first frame has rendered the pipeline is warm, so applying it there makes it an ordinary scrub,
        // which is proven to render. The start watchdog recovers the case where that first frame never arrives.
        if let owner = recoveryPauseOwner, owner == coordinator.player?.activeLoadToken,
           recoveryPauseIntent {
            // A paused replacement cannot generate the advancing first frame used by warm
            // resume. The no-hold seek restores its parked frame without changing transport.
            if let mpv = coordinator.player as? MPVMetalViewController {
                guard mpv.seekForPausedRecovery(to: target, owner: owner) else {
                    appliedResume = false
                    resumeIsMidPlayRecovery = midPlayRecovery
                    return
                }
            } else {
                coordinator.player?.seekForResume(to: target)
            }
            recoveryPauseTarget = target
            pendingLibmpvResumeSeek = nil
        } else if shortResumeAdmitted, hasStartedPlaying {
            // Duration may arrive after this replacement's first frame. Its one-shot callback
            // has already run, so issue the warm seek now instead of leaving an unconsumed stash.
            coordinator.player?.seekForResume(to: target)
            if let owner = coordinator.player?.activeLoadToken {
                armPostFrameResumeSeekWatchdog(target: target, owner: owner)
            }
            pendingLibmpvResumeSeek = nil
        } else {
            pendingLibmpvResumeSeek = target
            startLibmpvResumeWatchdog(target: target)
        }
        currentTime = target
        lastSaved = target
        inFlightSeekTarget = target   // same guard as commitScrub: pre-resume ticks near 0 must not clobber the resume point
        inFlightSeekIssuedAt = Date().timeIntervalSinceReferenceDate
    }

    /// Persist the current position to the account library (no-op without a library context). Also a
    /// no-op for live: persisting a live "position" would seed a bogus resume offset / fake Continue
    /// Watching entry the next time the channel opens. Mirrors PlayerScreen's live progress suppression.
    /// `thenSyncEngine` (the EXIT flush only): after this save LANDS on the account API, ask the engine
    /// to reconcile its library copy (CoreBridge.syncLibraryNow). The player writes progress straight to
    /// the API, which the engine cannot see until a library sync - and none ran after playback, so the
    /// Home dashboard's Continue Watching timestamp (and the resume it feeds) stayed at the pre-playback
    /// value until a detail-page load happened to sync. Sequenced INSIDE the save task so the pull can
    /// never race ahead of the write it needs to fetch. Exit-only: the periodic 20s / pause saves must
    /// not each trigger an API library sync.
    private func admittedStopPosition(_ requested: Double, owner: PlayerLoadToken?) -> Double? {
        guard isAetherEngineActive || (owner != nil && owner == aetherProgressOwner) else {
            return max(requested, suppressedResumeFloor ?? 0)
        }
        guard let position = admittedProgressPosition(requested, owner: owner),
              suppressedResumeFloor.map({ position >= $0 }) ?? true else { return nil }
        // A protected resume floor is not rendered progress and cannot imply a watched scrobble.
        return position
    }

    private func admittedProgressPosition(_ requested: Double, owner: PlayerLoadToken?) -> Double? {
        guard isAetherEngineActive || (owner != nil && owner == aetherProgressOwner) else { return requested }
        guard isAetherEngineActive else { return nil }
        return coordinator.player?.admittedProgressPosition(requested, owner: owner)
    }

    private func saveProgress(
        at position: Double,
        thenSyncEngine: Bool = false,
        acceptedOwner: PlayerLoadToken? = nil
    ) {
        let integrityOwner = acceptedOwner ?? coordinator.player?.activeLoadToken
        guard assetSanityAttempt.isAccepted(owner: integrityOwner) else { return }
        guard let position = admittedProgressPosition(position, owner: integrityOwner) else { return }
        guard !isCurrentLiveStream else { return }
        guard !hasUncommittedIssuedMedia, !persistenceBlockedForExit else { return }
        guard let m = curMeta, let historyDuration = automaticHistoryDuration(owner: integrityOwner),
              historyDuration > 0, position >= 0 else { return }
        // A DV-remux play whose resume seek was suppressed (maybeResume) starts from 0: do not let the
        // periodic saves REGRESS the stored resume point below where the viewer actually was. Saves resume
        // once playback passes the old position (or the floor is cleared on the next title).
        if let floor = suppressedResumeFloor {
            if position < floor { return }
            suppressedResumeFloor = nil
        }
        let edition = ServerEditionPlayback.shared.progress(curSourceStream, route: curURL ?? url, meta: m,
            target: playbackMutationTarget, position: position, duration: historyDuration)
        Task {
            await account.saveProgress(for: m, positionSeconds: position, durationSeconds: historyDuration,
                                       target: playbackMutationTarget, edition: edition)
            if thenSyncEngine { await MainActor.run { core.syncLibraryNow() } }
        }
    }

    private func toggle() {
        if loadFailed { retryPlaybackByUser(); return }   // Play/Pause retries a failed source
        viewerToggle()
        showControls()
    }

    /// A9: single logged choke point for an ABSOLUTE seek so the exportable trail shows every jump (reason,
    /// from, to, duration). Relative ±skips stay on `seek(by:)` below to keep their no-cache-hold behavior
    /// (an absolute `seek(to:)` arms the cache hold and empties the forward buffer, which a small hop must
    /// not), but they emit the same line for a complete trail. maybeResume logs its own resume line.
    private func issueSeek(to target: Double, reason: String) {
        #if VORTX_AETHER_ENGINE
        let handlerStart = DispatchTime.now().uptimeNanoseconds
        #endif
        // Retire any countdown accumulated against the old playhead before issuing a user or automatic seek;
        // cancellation/completion memory remains keyed to this media identity in the policy state.
        AutoSkipCountdownPolicy.invalidatePending(state: &autoSkipCountdown, position: currentTime)
        if let visible = currentSkip, !visible.contains(target) { currentSkip = nil }
        subtitleTiming.playbackSeeked()   // the line tool's anchor and the ear tool's presses end here
        let sharesUserSeek = ["restart", "scrub", "skip", "automatic-skip", "chapter", "system-seek"].contains(reason)
        if handleDeferredResumeUserSeek(.absolute(target)) {
            if sharesUserSeek { shareWatchPartyControl("seek", at: target) }
            return
        }
        cancelPendingLibmpvResumeForUserSeek()
        suppressRapidBufferingRecovery(reason: "user seek")
        DiagnosticsLog.log(
            "playback",
            String(format: "seek reason=%@ from=%.3f to=%.3f duration=%.3f", reason, currentTime, target, duration)
        )
        // Skip and chapter jumps land on their boundary; a scrub keeps the fast keyframe seek.
        #if VORTX_AETHER_ENGINE
        (coordinator.player as? AetherEngineController)?.noteSeekInput(reason, since: handlerStart)
        #endif
        if PlayerSeekPrecision.landsExactly(reason: reason) {
            coordinator.player?.seekExactly(to: target)
        } else {
            coordinator.player?.seek(to: target)
        }
        if sharesUserSeek { shareWatchPartyControl("seek", at: target) }
    }

    private func seek(_ delta: Double) {
        AutoSkipCountdownPolicy.invalidatePending(state: &autoSkipCountdown, position: currentTime)
        subtitleTiming.playbackSeeked()
        let partyTarget = currentTime.isFinite && delta.isFinite ? max(0, currentTime + delta) : Double.nan
        if let visible = currentSkip, !visible.contains(partyTarget) { currentSkip = nil }
        if handleDeferredResumeUserSeek(.relative(delta)) {
            shareWatchPartyControl("seek", at: partyTarget)
            flashControls(); return
        }
        cancelPendingLibmpvResumeForUserSeek()
        suppressRapidBufferingRecovery(reason: "user relative seek")
        DiagnosticsLog.log(
            "playback",
            String(format: "seek reason=relative from=%.3f to=%.3f duration=%.3f", currentTime, currentTime + delta, duration)
        )
        coordinator.player?.seek(by: delta)
        shareWatchPartyControl("seek", at: partyTarget)
        flashControls()
    }

    /// Jump back to the very start and keep playing.
    private func restart() {
        commitScrubIfNeeded()
        issueSeek(to: 0, reason: "restart")
        currentTime = 0; lastSaved = 0
        inFlightSeekTarget = 0   // same guard as commitScrub: a stale tick must not undo the restart
        inFlightSeekIssuedAt = Date().timeIntervalSinceReferenceDate
        flashControls()
    }

    // MARK: - Scrub-to-seek (the scrubber row)

    /// Move the preview playhead one step in `dir`. The step grows on rapid or held presses (10s up to
    /// 120s) so you cross a long film in a few presses or a single hold, instead of tapping ±10 a hundred
    /// times. Nothing is actually sought until commit.
    private func scrubBy(_ dir: Int) {
        guard duration > 0 else { return }
        let now = Date().timeIntervalSinceReferenceDate
        if !scrubbing {
            watchedDwell.reset()
            scrubbing = true; scrubTarget = currentTime; scrubStep = 10
        } else if now - lastScrubAt < 0.4 {
            // Gentle LINEAR ramp while holding. The old 1.6x exponential hit the 120s cap in a few
            // repeats, so a brief hold flung the play head by wildly different amounts each press,
            // which is the "jumps randomly" feel. A fixed +6 grows predictably and tops out lower, so
            // a hold glides across the timeline at a controllable, even pace.
            scrubStep = min(scrubStep + 6, 75)
        } else {
            scrubStep = 10                               // paused between presses → back to fine steps
        }
        lastScrubAt = now
        // Clamp an overshoot a few seconds BEFORE the end, never AT it. The accelerating ramp reaches the
        // clamp in a few held presses, and a commit at the exact duration seeks straight into end-of-file:
        // mpv fires EOF, the player treats that as "episode finished" - marks it watched and auto-advances
        // - and the viewer's real progress is wiped (the "scrubbed fast, exited, progress and episode
        // selection gone" report). Landing 5s short shows the actual ending and lets natural playback
        // reach EOF with all the finished semantics intact; a short clip keeps the plain full-range clamp.
        let scrubCeiling = duration > 30 ? duration - 5 : duration
        // The AVPlayer engine owns the forward-only boundary. A target inside the mounted HLS window remains a
        // cheap in-item seek; a target outside it opens a fresh remux at the requested source second. Keeping
        // the preview on the full source timeline is therefore truthful and lets a viewer reach an arbitrary
        // point instead of pinning every long scrub to the first few buffered seconds.
        scrubTarget = min(scrubCeiling, max(0, scrubTarget + Double(dir) * scrubStep))
        showScrubPreview(at: scrubTarget)
        flashControls()
        scheduleScrubCommit()
    }

    /// Commit the seek a beat after the last scrub move, so a hold is one seek at the end, not hundreds.
    private func scheduleScrubCommit() {
        scrubCommit?.cancel()
        scrubCommit = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, scrubbing else { return }
            commitScrub()
        }
    }
    private func commitScrub() {
        scrubCommit?.cancel()
        guard scrubbing else { return }
        scrubbing = false
        issueSeek(to: scrubTarget, reason: "scrub")
        currentTime = scrubTarget; lastSaved = scrubTarget
        inFlightSeekTarget = scrubTarget   // stale pre-seek ticks must not clobber this commit
        inFlightSeekIssuedAt = Date().timeIntervalSinceReferenceDate
        // A commit is exactly when the position jumps by minutes, and `lastSaved = scrubTarget` above
        // suppresses the next throttled tick - so without this the ENGINE's library copy only learned
        // the new position at the exit flush, and an engine-side push (watched toggle, sync) in between
        // resurrected the pre-scrub position. Report the committed position immediately; the account
        // write keeps its pause/20s/exit cadence (network saves are unordered, so fewer is safer there).
        // Attribution gate (binge-desync fix): same identity guard as the tick (:728) and exit flush
        // (:504). A scrub committed during a failed-repoint binge episode must not write the wrong
        // episode's position to the engine with a fresh mtime.
        if isAetherEngineActive {
            pendingAetherSeekProgressOwner = coordinator.player?.activeLoadToken
        } else if curSourceStream?.mediaServerResumeID != nil {
            saveProgress(at: scrubTarget)
        } else if assetSanityAttempt.isAccepted(owner: coordinator.player?.activeLoadToken),
           let historyDuration = automaticHistoryDuration(owner: coordinator.player?.activeLoadToken),
           !isCurrentLiveStream, historyDuration > 0, enginePlayerVideoId == curMeta?.videoId,
           suppressedResumeFloor == nil || scrubTarget >= (suppressedResumeFloor ?? 0) {
            core.reportProgress(timeSeconds: scrubTarget, durationSeconds: historyDuration,
                                target: playbackMutationTarget)
        }
        scrubThumbnails.clear()
        flashControls()
    }
    private func commitScrubIfNeeded() { if scrubbing { commitScrub() } }
    /// Discard the in-progress scrub preview and keep playing where we are (Menu while scrubbing).
    private func cancelScrub() { scrubCommit?.cancel(); scrubbing = false; scrubThumbnails.clear(); flashControls() }

    // MARK: - Watch Party caller ownership

    private var watchPartyCommittedLoad: WatchPartyPlayerLoad? {
        guard watchPartyEnabled, hasStartedPlaying, !leftPlayback, !loadFailed, !reconnecting,
              !switchingEpisode, !stillWatching, pendingAdvance == nil, supersededAdvance == nil,
              !hasUncommittedIssuedMedia, !isTrailer, !isCurrentLiveStream, playSpeed == 1,
              !playbackSessionID.isEmpty, let meta = curMeta, !meta.videoId.isEmpty,
              let load = coordinator.player?.activeLoadToken, callbackBelongsToCommittedMedia(load),
              assetSanityAttempt.isAccepted(owner: load) else { return nil }
        return .init(target: playbackMutationTarget, load: load, session: playbackSessionID, video: meta.videoId,
                     source: sourceSwitchGeneration, episode: episodeSwitchGeneration, native: isAVPlayerActive)
    }

    private var playerChatTicket: UUID? {
        guard partyLobby.chatTicket != nil, !showWatchParty, !showStats, !stillWatching, watchPartyScenePhase == .active,
              canOpenWatchParty, currentWatchPartyContext() != nil else { return nil }
        return partyLobby.playerChatTicket(for: watchPartyOwner.generation, model: watchPartyModel)
    }

    private var canOpenWatchParty: Bool {
        guard watchPartyCommittedLoad != nil, WatchPartyPanelModel.eligibleViewer,
              let auth = VortXSyncManager.shared.captureWatchPartyAuth() else { return false }
        return auth.profileID == ProfileStore.shared.activeID
    }

    private func currentWatchPartyContext() -> WatchPartyClientSession.ApplyContext? {
        // Match the entire accepted load again at admit and at apply, including the interval
        // before SwiftUI delivers a source, route or episode change.
        guard let binding = watchPartyOwner.binding, WatchPartyLobby.shared.foreground,
              watchPartyCommittedLoad == binding.load, WatchPartyPanelModel.eligibleViewer,
              binding.load.target.stillOwnsCurrentContext(core: core),
              VortXSyncManager.shared.isCurrentWatchPartyAuth(binding.auth),
              binding.auth.profileID == ProfileStore.shared.activeID,
              let title = WatchPartyClientSession.canonicalTitleToken(forPlaybackVideoID: binding.load.video) else { return nil }
        return .init(target: binding.load.target, auth: binding.auth, titleToken: title,
                     playbackSessionID: binding.load.session, loadToken: binding.load.load,
                     localOwnerGeneration: binding.generation)
    }

    private func restoreWatchPartyPlayer() {
        guard !watchPartySleepHold else { return }
        if WatchPartyPendingInvite.shared.hasInvite && !showWatchParty { openWatchPartyPanel(); return }
        guard let model = WatchPartyLobby.shared.model, model.connected else { return }
        attachWatchPartyPlayer(model)
    }

    @discardableResult
    private func attachWatchPartyPlayer(_ model: WatchPartyPanelModel) -> Bool {
        guard watchPartyScenePhase == .active, let load = watchPartyCommittedLoad,
              WatchPartyPanelModel.eligibleViewer,
              let auth = VortXSyncManager.shared.captureWatchPartyAuth() else { return false }
        if model.owns(watchPartyOwner.generation), currentWatchPartyContext() != nil { return true }

        // The first remote press must see a complete binding synchronously. Reading several
        // freshly assigned @State properties here can still return the previous render's values.
        if watchPartyOwner.binding != nil || watchPartyModel != nil { detachWatchPartyPlayer() }
        let id = watchPartyOwner.bind(load: load, auth: auth)
        model.attach(id, current: {
                guard watchPartyOwner.generation == id else { return nil }
                return currentWatchPartyContext()
            }, snapshot: {
                guard watchPartyOwner.generation == id else { return nil }
                return currentWatchPartyPlaybackSnapshot()
            }, title: {
                guard watchPartyOwner.generation == id, currentWatchPartyContext() != nil, let metadata = curMeta else { return nil }
                return WatchPartyInviteLink.localTitle(name: metadata.name, season: metadata.season, episode: metadata.episode)
            }, selection: {
                guard watchPartyOwner.generation == id, let meta = curMeta,
                      downloadedPlayback == nil, currentWatchPartyContext() != nil else { return nil }
                let details = core.metaDetails?.meta
                let matching = details?.id == meta.libraryId ? details : nil
                return WatchPartyCatalog.card(meta, overview: matching?.description, artwork: matching?.poster,
                                              stream: curSourceStream)
            }, performControl: { watchPartyOwner.generation == id && applyWatchPartyControl($0) },
               performPhoneControl: { watchPartyOwner.generation == id && applyWatchPartyPhoneCommand($0) },
               phoneTV: { watchPartyOwner.generation == id ? watchPartyPhoneTV() : nil })
        guard watchPartyOwner.generation == id else { return false }
        guard model.owns(id) else {
            watchPartyOwner.reset()
            return false
        }
        watchPartyModel = model
        return true
    }

    private func openWatchPartyPanel() {
        noteInteraction()
        guard canOpenWatchParty, let room = WatchPartyLobby.shared.open(), attachWatchPartyPlayer(room) else {
            if selected == .watchParty {
                flashControls()
                showEngineNote(String(localized: "Watch Party is unavailable for this playback. Try again in a moment."))
            }
            return
        }
        watchPartySleepHold = false
        room.setChatForeground(watchPartyScenePhase == .active)
        cancelScrub()
        // Keep the existing hide/idle loop alive. It already ignores the open panel.
        withAnimation { showOptions = false; showInfo = false; showStreamQR = false; showWatchParty = true }
    }

    private func closeWatchPartyPanel() {
        let returnToShortcut = selected == .watchParty
        watchPartyModel?.closePanel()
        if watchPartyModel?.connected != true { invalidateWatchParty() }
        showWatchParty = false
        if returnToShortcut && canOpenWatchParty {
            selected = .watchParty
            lastButton = .watchParty
        }
        noteInteraction()
        flashControls()
    }

    private func detachWatchPartyPlayer() {
        let old = watchPartyOwner.generation
        let model = watchPartyModel
        let wasPresented = showWatchParty
        watchPartyOwner.reset()
        // Keep RemoteCatcher and the panel mutually exclusive even if a rebind is rejected.
        showWatchParty = false
        watchPartyModel = nil
        if let model, model.owns(old) {
            if wasPresented { model.closePanel() }
            model.detach(old)
        }
    }

    private func invalidateWatchParty() {
        detachWatchPartyPlayer()
        if selected == .watchParty { selected = .play }
        if lastButton == .watchParty { lastButton = .play }
    }

    private func currentWatchPartyPlaybackSnapshot() -> WatchPartyWire.Control? {
        guard let context = currentWatchPartyContext(), currentTime.isFinite,
              currentTime >= 0, currentTime <= 86_400 else { return nil }
        return .init(action: playbackDeadlineClock.isPaused ? "pause" : "play",
                     mediaId: context.titleToken, positionMs: Int64((currentTime * 1_000).rounded()))
    }

    private func shareWatchPartyControl(_ action: String, at position: Double) {
        guard !watchPartyOwner.applyingRemote, watchPartyModel?.owns(watchPartyOwner.generation) == true,
              currentWatchPartyContext() != nil,
              position.isFinite, position >= 0, position <= 86_400 else { return }
        watchPartyModel?.send(action, positionMs: Int64((position * 1_000).rounded()))
    }

    /// Report the engine's confirmed tracks, never the local picker's optimistic checkmarks.
    private func watchPartyPhoneTV() -> WatchPartyPhone.TV? {
        guard watchPartyModel?.isHost == true, let context = currentWatchPartyContext(),
              watchPartyScenePhase == .active, !showWatchParty, !showStats, acceptsPlayerCommand(),
              downloadedPlayback == nil, !watchPartyOwner.applyingRemote, engineSurfaceTransfer == nil,
              subtitleAlignmentPresentation == nil, subtitleLoadingURL == nil, pendingSubtitleReapply == nil,
              currentTime.isFinite, duration.isFinite, currentTime >= 0, currentTime < duration,
              duration <= 86_400, let player = coordinator.player else { return nil }
        let audioOwner = player.activeLoadToken, viewer = playbackMutationTarget
        let tracks = player.audioAndSubtitleTracks()
        let secondary = player.supportsSecondarySubtitles ? player.secondarySubtitleID : -1
        let primary = player.supportsSecondarySubtitles ? player.primarySubtitleID : nil
        let external = player.alignedExternalSubtitle != nil
        let audio = tracks.audio.filter(\.isSelectable).map { track in
            WatchPartyPhone.Track(id: track.id, language: track.lang, title: track.title, selected: track.selected)
        }
        let subtitles = tracks.subtitles.filter { $0.isSelectable && $0.id != secondary }.map { track in
            WatchPartyPhone.Track(id: track.id, language: track.lang, title: track.title,
                                  selected: !external && (primary.map { $0 == track.id } ?? track.selected),
                                  forced: track.forced)
        }
        let state: WatchPartyPhone.TV.State = buffering ? .buffering : (playbackDeadlineClock.isPaused ? .paused : .playing)
        return .init(load: context.localOwnerGeneration, state: state, position: Int64(currentTime * 1_000),
                     duration: Int64(duration * 1_000), audio: audio, subtitles: subtitles,
                     off: !external && !subtitles.contains(where: \.selected)) { [weak player] choice in
            guard let player, player === coordinator.player, currentWatchPartyContext() == context,
                  watchPartyModel?.isHost == true, acceptsPlayerCommand(), !showWatchParty,
                  !watchPartyOwner.applyingRemote, engineSurfaceTransfer == nil else { return false }
            refreshTracks()
            noteInteraction()
            switch choice {
            case .audio(let id):
                guard audioTracks == tracks.audio else { return false }
                return selectPlaybackAudio(id, offered: tracks.audio, owner: audioOwner, viewer: viewer)
            case .subtitle(let id):
                guard subtitleTracks == tracks.subtitles,
                      let track = subtitleTracks.first(where: { $0.id == id && $0.isSelectable }) else { return false }
                selectPrimarySubtitleTrack(id, language: langName(track.lang))
            case .off:
                guard subtitleTracks == tracks.subtitles else { return false }
                selectPrimarySubtitleTrack(-1, language: "off")
            }
            return true
        }
    }

    /// A paired phone uses the same local host controls as the Siri Remote.
    private func applyWatchPartyPhoneCommand(_ command: WatchPartyPhone.Command) -> Bool {
        guard watchPartyModel?.isHost == true, let context = currentWatchPartyContext(),
              !stillWatching, acceptsPlayerCommand(), !watchPartyOwner.applyingRemote, engineSurfaceTransfer == nil,
              let target = command.position(current: currentTime, duration: duration, seekable: isSeekable)
        else { return false }
        noteInteraction()
        switch command {
        case .play:
            viewerPlay(shareWithParty: true)
        case .pause:
            viewerPause(shareWithParty: true)
        case .back10, .forward10:
            watchedDwell.reset()
            issueSeek(to: target, reason: "watch-party")
            guard currentWatchPartyContext()?.localOwnerGeneration == context.localOwnerGeneration else { return false }
            currentTime = target
            inFlightSeekTarget = target
            inFlightSeekIssuedAt = Date().timeIntervalSinceReferenceDate
            shareWatchPartyControl("seek", at: target)
        }
        return true
    }

    /// Called only by the shared one-use admit/apply boundary. No Task or await may enter this
    /// function: the fresh owner check and the explicit existing player choke points are atomic.
    private func applyWatchPartyControl(_ control: WatchPartyWire.Control) -> Bool {
        guard WatchPartyLobby.shared.foreground, let current = currentWatchPartyContext(), current.titleToken == control.mediaId,
              let adjustment = WatchPartyPlaybackAdjustment(control, currentTime: currentTime, duration: duration)
        else { return false }
        watchPartyOwner.applyingRemote = true
        defer { watchPartyOwner.applyingRemote = false }
        if case .seek(let target) = adjustment {
            guard currentWatchPartyContext()?.localOwnerGeneration == current.localOwnerGeneration else { return false }
            watchedDwell.reset()
            issueSeek(to: target, reason: control.action == "seek" ? "watch-party" : "watch-party-sync")
            guard currentWatchPartyContext()?.localOwnerGeneration == current.localOwnerGeneration else { return false }
            currentTime = target
            inFlightSeekTarget = target
            inFlightSeekIssuedAt = Date().timeIntervalSinceReferenceDate
        }
        if control.action == "pause", !playbackDeadlineClock.isPaused {
            guard currentWatchPartyContext()?.localOwnerGeneration == current.localOwnerGeneration else { return false }
            viewerPause()
        }
        if control.action == "play", playbackDeadlineClock.isPaused {
            guard currentWatchPartyContext()?.localOwnerGeneration == current.localOwnerGeneration else { return false }
            viewerPlay()
        }
        return true
    }

    // MARK: - Local trickplay

    private func showScrubPreview(at time: Double) {
        scrubThumbnails.showPreview(time: time) {
            guard HostedPreviewConsent.shared.grant != nil,
                  !leftPlayback, !isCurrentLiveStream, isSeekable,
                  !loadFailed, !reconnecting, !switchingEpisode, hasStartedPlaying, !isTrailer,
                  downloadedPlayback == nil, curDebridRef == nil,
                  !hasUncommittedIssuedMedia, !persistenceBlockedForExit, pendingAdvance == nil, supersededAdvance == nil,
                  let metadata = curMeta, let load = coordinator.player?.activeLoadToken,
                  callbackBelongsToCommittedMedia(load), assetSanityAttempt.isAccepted(owner: load),
                  audioAllowsEffects(load), let source = TrickplayCaptureSource(player: coordinator.player, loadToken: load),
                  let duration = automaticHistoryDuration(owner: load),
                  playbackMutationTarget.stillOwnsCurrentContext(core: core),
                  let edition = curSourceStream?.hostedPreviewEdition(playing: curURL ?? url,
                                                                      isEpisode: isEpisodePlaybackContext) else { return nil }
            return HostedScrubClaim(target: playbackMutationTarget, metadata: metadata, source: source, duration: duration,
                                    edition: edition, playbackSessionID: playbackSessionID,
                                    sourceGeneration: sourceSwitchGeneration,
                                    episodeGeneration: episodeSwitchGeneration)
        }
    }

    private var trickplayLocalCacheKey: String {
        if let m = curMeta { return "v:\(m.libraryId):\(m.videoId)" }
        return "u:\((curURL ?? url).absoluteString)"
    }

    private func invalidateLocalTrickplayCapture() {
        scrubThumbnails.retireHostedPreview()
        trickplayRuntimeTask?.cancel()
        trickplayRuntimeTask = nil
        trickplayRuntimeGate.cancel()
        localTrickplayCaptureGeneration &+= 1
        localTrickplayCaptureInFlight = false
    }

    private func ownsLocalTrickplayCapture(_ generation: UInt64) -> Bool {
        localTrickplayCaptureInFlight
            && localTrickplayCaptureGeneration == generation
    }

    private func maybeCaptureLocalTrickplay(at time: Double) {
        guard !localTrickplayCaptureBreaker.isOpen else { return }
        guard assetSanityAttempt.isAccepted(owner: coordinator.player?.activeLoadToken) else { return }
        guard TrickplayCaptureCadencePolicy.shouldCapture(
            playbackTime: time,
            lastCaptureTime: lastLocalTrickplayCapture,
            intervalSeconds: Self.trickplayCaptureIntervalSecs,
            playbackActive: !buffering && !isPaused,
            isScrubbing: scrubbing,
            captureInFlight: localTrickplayCaptureInFlight
        ) else { return }
        // UHD HDR aggravator (diag-23): a local frame grab is serviced inline on mpv's VO thread inside
        // MetalLayer.nextDrawable (an MPS scale + cmd.commit). On a heavy UHD HDR frame that extends the
        // next drawable wait and can tip the output pipeline into a drop. Skip only the local/community
        // contribution for UHD Dolby Vision, HDR10, and HLG. Remote/provider previews are read separately
        // by ScrubThumbnailsStore and remain available. This stays after the cadence gate so mediaSummary()
        // is read at capture boundaries, never on every timePos tick.
        // A denied UHD capture never advances the success clock. Limit those
        // synchronous media queries separately, always rechecking before a grab.
        let now = ProcessInfo.processInfo.systemUptime
        guard let owner = coordinator.player?.activeLoadToken,
              metadataRetry.shouldCheckPreview(owner: owner, hdr: isHDR, now: now) else { return }
        let captureDecision = currentLocalTrickplayCaptureDecision()
        guard captureDecision.permitsLocalCapture else {
            metadataRetry.previewDenied(owner: owner, hdr: isHDR, now: now)
            return
        }
        // Non-UHD SDR and HDR remain eligible after the ordinary first-frame/display-settle threshold.
        guard TrickplayPresentationReadinessPolicy.isReady(
            elapsedSinceFirstFrame: firstFrameRenderedAt.map { ProcessInfo.processInfo.systemUptime - $0 },
            displaySwitchSettled: HDRDisplayMode.isSwitchSettled,
            isUltraHighDefinitionHDR: captureDecision.isUltraHighDefinitionHDR
        ) else { return }
        captureTrickplayFrame(at: time)
    }

    /// Builds a data-only decision before the local capture call. `isHDR` receives the active transfer-function
    /// result on either engine, and the source hint protects HLS before AVFoundation can expose that result.
    /// The HDR state is reset before a source switch, so a prior HDR title cannot suppress later SDR media.
    private func currentLocalTrickplayCaptureDecision() -> TrickplayLocalCaptureEligibilityPolicy.Decision {
        guard let player = coordinator.player else {
            return TrickplayLocalCaptureEligibilityPolicy.decision(
                .init(isUltraHighDefinition: false, dynamicRange: .unknown)
            )
        }
        let hint = (curHint ?? sourceHint ?? "").lowercased()
        let dynamicRange: TrickplayLocalCaptureEligibilityPolicy.DynamicRange
        if player.contentIsDolbyVision || StreamRanking.isDolbyVision(hint) {
            dynamicRange = .dolbyVision
        } else if hint.contains("hdr10") {
            dynamicRange = .hdr10
        } else if hint.contains("hlg") {
            dynamicRange = .hlg
        } else if isHDR || player.hdrAvailable || hint.contains("hdr") {
            dynamicRange = .hdr
        } else {
            dynamicRange = .unknown
        }
        let summary = player.mediaSummary()
        return TrickplayLocalCaptureEligibilityPolicy.decision(
            .init(
                isUltraHighDefinition: TVOSFramePresentationPolicy.isUltraHighDefinition(
                    width: summary.width, height: summary.height),
                dynamicRange: dynamicRange,
                captureBackend: player is AVPlayerEngineController
                    ? .avPlayerVideoOutput
                    : .libmpvInlineDrawable
            )
        )
    }

    /// The one place a trickplay frame is grabbed (from the timePos tick OR the wall-clock timer). Engine-
    /// agnostic + logged so a silent pool can be traced from a terminal run (which stage refused / nil frame).
    private func captureTrickplayFrame(at time: Double) {
        guard let player = coordinator.player,
              assetSanityAttempt.isAccepted(owner: player.activeLoadToken),
              automaticHistoryDuration(owner: player.activeLoadToken) != nil else { return }
        guard !buffering, !isPaused else { return }
        guard !localTrickplayCaptureInFlight else { return }
        guard let captureSource = TrickplayCaptureSource(player: player, loadToken: player.activeLoadToken) else { return }
        lastLocalTrickplayCapture = time
        localTrickplayCaptureGeneration &+= 1
        let captureGeneration = localTrickplayCaptureGeneration
        localTrickplayCaptureInFlight = true
        trickplayCaptureAttemptsSinceReceipt &+= 1
        let engine = player.diagnosticLane
        // In-flight watchdog: the libmpv capture is serviced on mpv's VO thread inside nextDrawable(); if that
        // thread is momentarily idle the handler may never fire, so release the guard after 3s to avoid a
        // permanent wedge that would silently skip every later capture.
        let watchdog = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled,
                  self.ownsLocalTrickplayCapture(captureGeneration) else { return }
            self.localTrickplayCaptureInFlight = false
            VXProbe.log("tp", "\(engine) capture at \(Int(time))s timed out (tvOS) - releasing guard")
        }
        player.captureFrameJPEGData(maxWidth: 480) { data in
            // MAIN-ACTOR HOP (parity with PlayerScreen; the owner-device zero-contribution fix): the libmpv
            // engine calls this completion on its background capture queue, NOT the main thread, so the
            // @MainActor `localTrickplayCaptureInFlight` reset and `recordCapturedFrameData` (which appends to
            // sessionFrames and fires the community upload) must be hopped onto the main actor here rather than
            // relying on the engine. Otherwise a libmpv play accumulates community frames off-main against
            // main-actor state and can contribute ZERO pool rows. `data` (Data) is Sendable.
            //
            // Engine callbacks can arrive on either queue. Explicitly schedule JPEG processing on a
            // utility queue, then publish only if this capture generation still owns the result.
            guard let data else {
                Task { @MainActor in
                    watchdog.cancel()
                    guard self.ownsLocalTrickplayCapture(captureGeneration) else { return }
                    self.localTrickplayCaptureInFlight = false
                    guard let currentSource = TrickplayCaptureSource(
                        player: self.coordinator.player, loadToken: self.coordinator.player?.activeLoadToken
                    ), currentSource == captureSource,
                       self.assetSanityAttempt.isAccepted(owner: captureSource.loadToken),
                       self.automaticHistoryDuration(owner: captureSource.loadToken) != nil else { return }
                    self.trickplayCaptureCompletionsSinceReceipt &+= 1
                    self.trickplayCaptureNilSinceReceipt &+= 1
                    if self.localTrickplayCaptureBreaker.recordCapture(hadData: false) {
                        VXProbe.log("tp", "local capture breaker OPEN after 3 consecutive nil frames (tvOS); preserving remote/community previews")
                    }
                    VXProbe.log("tp", "\(engine) captureFrameJPEGData returned NIL at \(Int(time))s (tvOS)")
                }
                return
            }
            VXProbe.log("tp", "\(engine) captured \(data.count) bytes at \(Int(time))s (tvOS)")
            DispatchQueue.global(qos: .utility).async {
                let decoded = ScrubThumbnailsStore.decodeCapturedFrame(data, at: time)
                Task { @MainActor in
                    watchdog.cancel()
                    guard self.ownsLocalTrickplayCapture(captureGeneration) else { return }
                    self.localTrickplayCaptureInFlight = false
                    guard let currentSource = TrickplayCaptureSource(
                        player: self.coordinator.player, loadToken: self.coordinator.player?.activeLoadToken
                    ), currentSource == captureSource,
                       self.assetSanityAttempt.isAccepted(owner: captureSource.loadToken),
                       self.automaticHistoryDuration(owner: captureSource.loadToken) != nil else { return }
                    self.trickplayCaptureCompletionsSinceReceipt &+= 1
                    _ = self.localTrickplayCaptureBreaker.recordCapture(hadData: true)
                    guard let decoded else { return }   // decode failed / near-black: already logged off-actor
                    self.scrubThumbnails.recordDecodedFrame(decoded, data: data, at: time,
                                                            captureSource: captureSource)
                }
            }
        }
    }

    /// Wall-clock capture driver (tvOS twin of PlayerScreen.startTrickplayCaptureTimer): a repeating
    /// ten-second eligibility check for both engines. Frame-drop receipts are telemetry only and never
    /// change this cadence.
    private func startTrickplayCaptureTimer() {
        trickplayCaptureTimer?.cancel()
        trickplayCaptureTimer = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.trickplayCaptureIntervalSecs))
                guard !Task.isCancelled else { return }
                guard hasStartedPlaying else { continue }
                guard let player = coordinator.player else { continue }
                let now = player.editionPositionSeconds
                let t = now > 0 ? now : currentTime
                maybeCaptureLocalTrickplay(at: t)
            }
        }
    }

    /// Scrubber row that expands upward to show a trickplay bubble when the user is scrubbing.
    private var trickplayControls: some View {
        let shown = scrubbing ? scrubTarget : currentTime
        let frac = duration > 0 ? min(1, max(0, shown / duration)) : 0
        // Wide enough for the longest side label, "Ends 10:45 PM" in its focused pill. The earlier 130 fit
        // "1:23:45" but clipped the ends-at clock to its first digits (#71).
        let sideWidth: CGFloat = 210
        let spacing = Theme.Space.md
        let bubbleWidth: CGFloat = 480
        let bubbleHeight: CGFloat = 270
        let bubbleVisible = scrubbing
            && scrubThumbnails.previewState != .hidden
        return GeometryReader { geo in
            let scrubWidth = max(1, geo.size.width - sideWidth * 2 - spacing * 2)
            let knobX = sideWidth + spacing + scrubWidth * frac
            ZStack(alignment: .bottomLeading) {
                if scrubbing {
                    if let image = scrubThumbnails.image {
                        trickplayBubble(image, time: shown)
                            .offset(x: min(max(0, knobX - bubbleWidth / 2), max(0, geo.size.width - bubbleWidth)), y: -42)
                            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
                    } else {
                        switch scrubThumbnails.previewState {
                        case .hidden:
                            EmptyView()
                        case .loading:
                            trickplayStatusBubble("Loading previews…")
                                .offset(x: min(max(0, knobX - 110), max(0, geo.size.width - 220)), y: -42)
                        case .ready:
                            EmptyView()
                        case .unavailable:
                            trickplayStatusBubble("Previews unavailable")
                                .offset(x: min(max(0, knobX - 110), max(0, geo.size.width - 220)), y: -42)
                        }
                    }
                }
                HStack(spacing: spacing) {
                    Text(timeString(shown)).font(.callout.monospacedDigit())
                        .foregroundStyle(.white)
                        .vortxPlayerTimeLabelProtection()
                        .frame(width: sideWidth, alignment: .leading)
                    scrubber
                    TVPlayerTimeLabel(mode: timeLabelMode, position: shown, duration: duration, rate: playSpeed,
                                      segments: timeLabelSegments, focused: selected == .timeLabel)
                        .frame(width: sideWidth, alignment: .trailing)
                }
                .frame(maxHeight: .infinity, alignment: .bottom)
            }
            .animation(.easeOut(duration: 0.12), value: scrubThumbnails.previewState)
        }
        .frame(height: bubbleVisible ? bubbleHeight + 26 : 28)
    }

    private func trickplayStatusBubble(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(Theme.Palette.textPrimary)
            .padding(.horizontal, 18)
            .frame(height: 54)
            .vortxGlassInk()
            .vortxGlassToast(in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Theme.Palette.textPrimary.opacity(0.18), lineWidth: 1))
    }

    private func trickplayBubble(_ image: UIImage, time: Double) -> some View {
        VStack(spacing: 6) {
            Image(uiImage: image)
                .resizable().aspectRatio(contentMode: .fit)
                .frame(width: 480, height: 270)
                .background(.black)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text(timeString(time))
                .font(.caption.monospacedDigit())
                .foregroundStyle(Theme.Palette.textPrimary)
        }
        .padding(6)
        .vortxGlassInk()
        .vortxGlassToast(in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .stroke(Theme.Palette.textPrimary.opacity(0.18), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 12, y: 6)
    }

    /// Reveal the bar from a hidden state, selecting Play, and restart the auto-hide timer.
    private func showControls() {
        if controlsHidden {
            selected = .play
            lastButton = .play
        }
        flashControls()
    }
    /// Keep the bar visible and reset the auto-hide timer, without changing the selection.
    private func flashControls() {
        if !showInfo { withAnimation { showInfo = true } }   // no SwiftUI transaction per repeat-press when already shown
        scheduleHide()
    }

    /// Push the auto-hide deadline forward. A single long-lived poll loop (started in
    /// onAppear) does the hiding, so a remote press here is just a Date assignment, not
    /// a Task cancel-and-recreate 6-8 times a second during held-key navigation.
    private func scheduleHide() {
        hideDeadline = Date().addingTimeInterval(Self.controlsAutoHideSeconds)
    }

    /// The one hide loop. Polls twice a second; hides the bar once the deadline passes and no options panel is
    /// open. The bar stays while paused, so the paused picture keeps its time, clock and controls, and while
    /// VoiceOver runs, so a control never vanishes while it is spoken; Back still hides it. Play restarts the
    /// wait through showControls. Cancelled in onDisappear.
    private func startHideLoop() {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                if PlayerBarAutoHide.hides(shown: showInfo, optionsOpen: showOptions, loadFailed: loadFailed,
                                           deadlinePassed: Date() >= hideDeadline, paused: isPaused,
                                           voiceOverRunning: PlayerAssistiveTechnology.voiceOverRunning) {
                    withAnimation { showInfo = false }
                }
                maybePromptStillWatching()   // "Still watching?" idle guard rides the same 2/s poll
            }
        }
    }

    // MARK: - "Still watching?" idle guard

    /// Record any remote interaction: push the idle deadline out and clear the auto-advance streak, so an
    /// attended session never trips the prompt. Cheap (a Date write); called from the top of handlePress.
    private func noteInteraction() {
        idleDeadline = Date().addingTimeInterval(Self.idleWatchTimeout)
        consecutiveAutoAdvances = 0
        PlaybackTitleQueue.shared.noteInteraction(playbackQueueToken)
    }

    /// Fire the timed prompt iff the session looks unattended AND is actually playing. Never interrupts a
    /// paused / buffering / options / failed session; each is re-checked on the next poll tick.
    private func maybePromptStillWatching() {
        guard stillWatchingPromptEnabled else { return }   // disabled: never interrupt an idle session
        guard hasStartedPlaying, !stillWatching else { return }
        guard !isPaused, !showOptions, !showWatchParty, !buffering, !loadFailed else { return }
        guard Date() >= idleDeadline else { return }
        presentStillWatching()
    }

    /// Pause playback (unless at an episode boundary, where the file has already ended) and raise the modal,
    /// hiding the transport underneath. `pendingAdvance` rolls to the next episode if Continue is chosen.
    private func presentStillWatching(pendingAdvance: Bool = false) {
        guard !stillWatching else { return }
        stillWatchingPendingAdvance = pendingAdvance
        stillWatchingWantsStop = false
        // Always pause whatever is on screen so the prompt never plays over a running video (a boundary
        // whose file already ended pauses a no-op; a next episode that already began is stopped). Continue
        // resumes: playNext for a boundary, un-pause for a mid-title hold.
        if !isPaused { viewerPause() }
        withAnimation { showInfo = false; stillWatching = true }
    }

    /// "Continue": re-arm the guard, then resume -- either roll to the pending next episode (binge boundary)
    /// or un-pause the current title.
    private func finishDownloadedEpisode(confirmed: AppleDownloadedPlayback? = nil, eligibleEOF: Bool = false) {
        guard confirmed != nil || !downloadedBoundaryConsumed else { return }
        guard confirmed != nil || eligibleEOF else {
            leavePlayback()
            return
        }
        downloadedBoundaryConsumed = true
        guard let downloadedPlayback, !leftPlayback,
              let meta = curMeta, meta == downloadedPlayback.record.playbackMeta,
              downloadProfileID == ProfileStore.shared.activeID,
              playbackMutationTarget.stillOwnsCurrentContext(core: core) else {
            leavePlayback()
            return
        }
        let next: AppleDownloadedPlayback?
        if let confirmed, confirmed.isSeasonRollover {
            next = confirmed.revalidated()
        } else {
            next = DownloadStore.shared.nextPlayableDownload(after: downloadedPlayback.record)
        }
        guard var successor = next, onDownloadedAdvance != nil else {
            leavePlayback()
            return
        }
        if confirmed == nil {
            consecutiveAutoAdvances += 1
            if stillWatchingPromptEnabled, consecutiveAutoAdvances >= max(1, stillWatchingAfterEpisodes) {
                pendingDownloadedAdvance = successor
                presentStillWatching()
                return
            }
        }
        successor.consecutiveAutoAdvances = consecutiveAutoAdvances
        downloadedSuccessor = successor
        leavePlayback()
    }

    private func continueStillWatching() {
        let advance = stillWatchingPendingAdvance
        stillWatchingPendingAdvance = false
        withAnimation { stillWatching = false }
        noteInteraction()
        if let pending = pendingDownloadedAdvance {
            pendingDownloadedAdvance = nil
            finishDownloadedEpisode(confirmed: pending)
            return
        }
        if pendingStillWatchingQueue {
            pendingStillWatchingQueue = false
            if let meta = curMeta, PlaybackTitleQueue.shared.completed(playbackQueueToken, meta: meta) {
                leavePlayback()
            }
            return
        }
        if advance {
            playNext()
        } else {
            viewerPlay(shareWithParty: true)
            showControls()
        }
    }

    /// "Stop": save progress, then leave the player entirely (mirrors Back / Close).
    private func stopStillWatching() {
        stillWatching = false
        stillWatchingPendingAdvance = false
        pendingStillWatchingQueue = false
        pendingDownloadedAdvance = nil
        saveProgress(at: currentTime)
        leavePlayback()
    }

    private var playbackQueueRows: [OptionRow] {
        let queue = PlaybackTitleQueue.shared
        var rows: [OptionRow] = []
        if let meta = curMeta, let candidate = PlaybackTitleQueuePolicy.Candidate(
            contentID: meta.libraryId, type: meta.type, title: meta.name,
            videoIDHint: meta.type == "series" ? meta.videoId : nil,
            episodeLabel: meta.season.flatMap { season in meta.episode.map { "S\(season)E\($0)" } }
        ) {
            rows.append(OptionRow(label: "Play this item next") { _ = queue.enqueue(candidate, placement: .next) })
            rows.append(OptionRow(label: "Add this item to end") { _ = queue.enqueue(candidate, placement: .last) })
        }
        if let meta = curMeta, queue.ownsActive(playbackQueueToken, meta: meta), !queue.upcoming.isEmpty {
            rows.append(OptionRow(label: "Play next queued title now") {
                if queue.nextManually(playbackQueueToken) { leavePlayback() }
            })
        } else if queue.canStart {
            rows.append(OptionRow(label: "Start queued titles now") {
                if queue.requestNext() { leavePlayback() }
            })
        }
        rows.append(OptionRow(label: "Up next · \(queue.upcoming.count)", isHeader: true))
        rows += queue.upcoming.map { entry in
            OptionRow(label: entry.candidate.title, detail: entry.candidate.episodeLabel ?? "›") {
                queueSelectedEntryID = entry.id
                openPanel(.queueItem)
            }
        }
        if !queue.upcoming.isEmpty { rows.append(OptionRow(label: "Clear upcoming titles") { queue.clearUpcoming() }) }
        return rows
    }

    /// "Still watching?" modal: a dimming scrim plus a centered warm-glass card with Continue / Stop. Raised
    /// after a long unattended stretch so a stream does not play all night; the two pills mirror the Up Next
    /// band's focus styling (highlighted with an accent rim). Left/Right move focus, Select activates.
    private var stillWatchingOverlay: some View {
        ZStack {
            VortXModalShield().ignoresSafeArea()
            VStack(spacing: Theme.Space.md) {
                Text("Still watching?")
                    .font(.title.weight(.bold)).foregroundStyle(Theme.Palette.textPrimary)
                Text("Playback paused after a long stretch with no activity.")
                    .font(.title3).foregroundStyle(Theme.Palette.textSecondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 28) {
                    stillWatchingButton("Continue", systemImage: "play.fill", highlighted: !stillWatchingWantsStop)
                    stillWatchingButton("Stop", systemImage: nil, highlighted: stillWatchingWantsStop)
                }
                .padding(.top, Theme.Space.md)
            }
            .padding(.horizontal, 56).padding(.vertical, 44)
            .frame(maxWidth: 820)
            .vortxGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous),
                        fillAlpha: VortXGlass.cardFillAlpha, shadow: .card)
        }
        .transition(.opacity)
        .animation(.easeOut(duration: 0.15), value: stillWatchingWantsStop)
        .accessibilityElement(children: .contain)
    }

    private func stillWatchingButton(_ title: LocalizedStringKey, systemImage: String?, highlighted: Bool) -> some View {
        playbackPromptButton(title, systemImage: systemImage, highlighted: highlighted,
                             horizontalPadding: 28, verticalPadding: 14)
    }

    // MARK: - Remote-catcher accessibility bridge

    /// The transparent UIKit catcher remains the only physical tvOS focus target, but VoiceOver and Switch
    /// Control need individual semantic targets. These virtual rows mirror the same `selected` / `optionRow`
    /// state and call the same activation functions as the Siri Remote, so accessibility never forks behavior.
    private var remoteAccessibilityItems: [RemoteCatcher.AccessibilityItem] {
        guard !showWatchParty else { return [] }
        if stillWatching {
            return [
                .init(id: "still-watching.continue", label: String(localized: "Continue watching"),
                      hint: String(localized: "Resumes playback"),
                      traits: stillWatchingWantsStop ? .button : [.button, .selected]),
                .init(id: "still-watching.stop", label: String(localized: "Stop watching"),
                      hint: String(localized: "Closes the player"),
                      traits: stillWatchingWantsStop ? [.button, .selected] : .button)
            ]
        }

        if showStreamQR {
            return [
                .init(id: "stream-qr.close", label: "Close stream link",
                      hint: "Returns to the playing video", traits: [.button, .selected])
            ]
        }

        if showOptions, let picker = timingLinePicker {
            // "Match a line I heard" covers the Timing page: VoiceOver reads the picker, not the rows behind it.
            return SubtitleLinePickerRemote.elements(picker).map(lineAccessibilityItem)
        }

        if showOptions {
            var items: [RemoteCatcher.AccessibilityItem] = [
                .init(id: "panel.heading.\(panelTitle)", label: panelTitle, traits: .header, isEnabled: false)
            ]
            items.append(contentsOf: panelRows.map { row in
                let opensSubmenu = row.detail == "›" || row.detail.hasSuffix(" ›")
                let value = row.detail.isEmpty || opensSubmenu ? nil : row.detail
                var traits: UIAccessibilityTraits = row.isStatus ? .staticText : row.isHeader ? .header : .button
                if row.isSelected { traits.insert(.selected) }
                if !row.isEnabled { traits.insert(.notEnabled) }
                return .init(
                    id: "option.\(row.accessibilityID)",
                    label: row.sourceBadges?.spoken ?? row.label,
                    value: row.sourceBadges?.spoken == nil ? value : nil,
                    hint: opensSubmenu ? "Opens submenu" : nil,
                    traits: traits,
                    isEnabled: row.isEnabled && !row.isHeader
                )
            })
            return items
        }

        if controlsHidden, let segment = skipPillSegment {
            var items: [RemoteCatcher.AccessibilityItem] = [
                .init(id: "skip.primary", label: segment.skipNowLabel,
                      hint: SkipSegment.skipHint,
                      traits: skipPillFocusedCancel ? .button : [.button, .selected])
            ]
            if autoSkipRemaining(for: segment) != nil {
                items.append(.init(
                    id: "skip.cancel", label: segment.cancelLabel,
                    hint: SkipSegment.cancelHint,
                    traits: skipPillFocusedCancel ? [.button, .selected] : .button
                ))
            }
            return items
        }

        if controlsHidden, upNextRemaining != nil || isCreditsUpNext {
            return [
                .init(id: "up-next.play", label: String(localized: "Play next episode now"),
                      traits: upNextWantsCredits ? .button : [.button, .selected]),
                .init(id: "up-next.credits", label: String(localized: "Watch Credits"),
                      traits: upNextWantsCredits ? [.button, .selected] : .button)
            ]
        }

        if showInfo {
            var controls: [Control] = [.close]
            if timeLabelShown { controls.append(.timeLabel) }
            if !isCurrentLiveStream { controls.append(.scrub) }
            controls.append(contentsOf: buttonRow)
            // The clock is read, never selected: it leads the list so VoiceOver can say the time first.
            let clock: [RemoteCatcher.AccessibilityItem] = showPlayerClock
                ? [.init(id: "status.clock", label: PlayerTimeChrome.deviceClock(now: Date()).accessibility,
                         traits: .staticText, isEnabled: false)]
                : []
            return clock + controls.map { control in
                var traits: UIAccessibilityTraits = control == .scrub ? .adjustable : .button
                if selected == control { traits.insert(.selected) }
                let hint: String?
                switch control {
                case .scrub: hint = PlayerTimeChrome.control("Swipe up or down to seek")
                case .timeLabel: hint = PlayerTimeChrome.text("LABEL_HINT")
                default: hint = nil
                }
                return .init(
                    id: "control.\(controlAccessibilityID(control))",
                    label: controlAccessibilityLabel(control),
                    value: control == .scrub ? PlayerTimeLabelCore.Words.device.position(
                        timeString(scrubbing ? scrubTarget : currentTime), of: timeString(duration)) : nil,
                    hint: hint,
                    traits: traits,
                    isAdjustable: control == .scrub
                )
            }
        }

        return [
            .init(id: "hidden.show-controls", label: "Show playback controls", traits: .button),
            .init(id: "hidden.play-pause", label: isPaused ? "Resume playback" : "Pause playback", traits: .button)
        ]
    }

    /// One element of the line picker as VoiceOver reads it. Read-only lines are not actions.
    private func lineAccessibilityItem(_ element: SubtitleLinePickerRemote.Element) -> RemoteCatcher.AccessibilityItem {
        var traits: UIAccessibilityTraits
        switch element.role {
        case .heading: traits = .header
        case .text: traits = .staticText
        case .button, .line: traits = .button
        case .search: traits = .searchField
        }
        if element.selected { traits.insert(.selected) }
        let acts = element.role != .heading && element.role != .text
        return .init(id: element.id, label: element.label, value: element.value,
                     hint: element.role == .search ? "Opens the keyboard" : nil, traits: traits, isEnabled: acts)
    }

    private var remoteAccessibilityFocusedID: String? {
        if stillWatching { return stillWatchingWantsStop ? "still-watching.stop" : "still-watching.continue" }
        if showStreamQR { return "stream-qr.close" }
        if showOptions, let picker = timingLinePicker { return SubtitleLinePickerRemote.focusedElement(picker) }
        if showOptions, panelRows.indices.contains(optionRow) {
            return "option.\(panelRows[optionRow].accessibilityID)"
        }
        if controlsHidden, let segment = skipPillSegment {
            if skipPillFocusedCancel, autoSkipRemaining(for: segment) != nil { return "skip.cancel" }
            return "skip.primary"
        }
        if controlsHidden, upNextRemaining != nil || isCreditsUpNext {
            return upNextWantsCredits ? "up-next.credits" : "up-next.play"
        }
        if showInfo { return "control.\(controlAccessibilityID(selected))" }
        return nil
    }

    /// Only transition edges are spoken. `RemoteCatcher` remembers the last non-nil value, preventing the
    /// player's frequent time updates from repeating an announcement while one recovery remains active.
    private var remoteAccessibilityAnnouncement: String? {
        if let pending = pendingAdvance {
            return PlayerTimeLabelCore.Words.device.loading(season: pending.meta.season ?? 0, episode: pending.meta.episode ?? 0)
        }
        if reconnecting { return PlayerTimeChrome.control("Reconnecting playback") }
        if sourceHops > 0, !hasStartedPlaying { return PlayerTimeChrome.control("Source failed. Trying another source") }
        return nil
    }

    private func controlAccessibilityID(_ control: Control) -> String {
        switch control {
        case .close: return "close"
        case .watchParty: return "watch-party"
        case .partyChat: return "party-chat"
        case .timeLabel: return "time-label"
        case .scrub: return "scrub"
        case .restart: return "restart"
        case .back: return "seek-back"
        case .play: return "play-pause"
        case .fwd: return "seek-forward"
        case .audio: return "audio"
        case .subs: return "subtitles"
        case .aspect: return "aspect"
        case .playback: return "playback-speed"
        case .prev: return "previous-episode"
        case .next: return "next-episode"
        case .episodes: return "episodes"
        case .chapters: return "chapters"
        case .sources: return "sources"
        case .quality: return "quality"
        case .settings: return "settings"
        case .skipEdit: return "skip-editor"
        }
    }

    private func controlAccessibilityLabel(_ control: Control) -> String {
        switch control {
        case .close: return PlayerTimeChrome.control("Close player")
        case .watchParty: return PlayerTimeChrome.control("Watch Party")
        case .partyChat: return partyLobby.chatExpanded ? PlayerTimeChrome.control("Hide party chat") : PlayerTimeChrome.control("Show party chat")
        case .timeLabel: return timeLabelAccessibility
        case .scrub: return PlayerTimeChrome.control("Playback position")
        case .restart: return PlayerTimeChrome.control("Restart from beginning")
        case .back: return PlayerTimeChrome.seek(-seekStepSeconds)
        case .play: return isPaused ? PlayerTimeChrome.control("Resume playback") : PlayerTimeChrome.control("Pause playback")
        case .fwd: return PlayerTimeChrome.seek(seekStepSeconds)
        case .audio: return PlayerTimeChrome.control("Audio tracks")
        case .subs: return PlayerTimeChrome.control("Subtitles")
        case .aspect: return PlayerTimeChrome.control("Aspect ratio")
        case .playback: return PlayerTimeChrome.control("Playback speed")
        case .prev: return PlayerTimeChrome.control("Previous episode")
        case .next: return PlayerTimeChrome.control("Next episode")
        case .episodes: return PlayerTimeChrome.control("Episodes")
        case .chapters: return PlayerTimeChrome.control("Chapters")
        case .sources: return PlayerTimeChrome.control("Sources")
        case .quality: return PlayerTimeChrome.control("Quality")
        case .settings: return PlayerTimeChrome.control("Player settings")
        case .skipEdit: return PlayerTimeChrome.control("Edit skip segment")
        }
    }

    private func remoteAccessibilityFocus(_ identity: String) {
        guard !showWatchParty else { return }
        // Delayed accessibility callbacks cannot regain controls hidden by a newer overlay.
        guard remoteAccessibilityItems.contains(where: { $0.id == identity && $0.isEnabled }) else { return }
        if showStreamQR && !stillWatching { return } // The sole QR target is already highlighted.
        if showOptions, let picker = timingLinePicker {
            // VoiceOver on a line moves the remote's focus there, through a search's matches only.
            performLinePickerAction(SubtitleLinePickerRemote.focus(identity, in: picker))
            return
        }
        if identity.hasPrefix("option."),
           let index = panelRows.firstIndex(where: { "option.\($0.accessibilityID)" == identity }),
           !panelRows[index].isHeader, panelRows[index].isEnabled {
            rankingFocus.clear()
            optionRow = index
            return
        }
        if identity == "skip.primary" {
            skipPillFocusedCancel = false
            return
        }
        if identity == "skip.cancel" {
            if let segment = skipPillSegment, autoSkipRemaining(for: segment) != nil {
                skipPillFocusedCancel = true
            }
            return
        }
        if let control = ([Control.close, .timeLabel] + buttonRow + [.scrub]).first(where: {
            "control.\(controlAccessibilityID($0))" == identity
        }) {
            selected = control
            if ![.close, .timeLabel, .scrub].contains(control) { lastButton = control }
        }
        if identity == "still-watching.continue" { stillWatchingWantsStop = false }
        if identity == "still-watching.stop" { stillWatchingWantsStop = true }
        if identity == "up-next.play" { upNextWantsCredits = false }
        if identity == "up-next.credits" { upNextWantsCredits = true }
    }

    private func remoteAccessibilityActivate(_ identity: String) {
        guard !showWatchParty else { return }
        guard remoteAccessibilityItems.contains(where: { $0.id == identity && $0.isEnabled }) else { return }
        noteInteraction()
        if showStreamQR && !stillWatching {
            if identity == "stream-qr.close" { showStreamQR = false }
            return
        }
        if showOptions, let picker = timingLinePicker {
            performLinePickerAction(SubtitleLinePickerRemote.activate(identity, in: picker))
            return
        }
        if identity.hasPrefix("option."),
           let index = panelRows.firstIndex(where: { "option.\($0.accessibilityID)" == identity }) {
            optionRow = index
            activateOption()
            return
        }
        if identity == "skip.primary", let segment = skipPillSegment {
            skipTo(segment)
            return
        }
        if identity == "skip.cancel", let segment = skipPillSegment,
           autoSkipRemaining(for: segment) != nil {
            cancelAutomaticSkip(segment)
            return
        }
        if let control = ([Control.close, .timeLabel] + buttonRow + [.scrub]).first(where: {
            "control.\(controlAccessibilityID($0))" == identity
        }) {
            selected = control
            activate(control)
            return
        }
        switch identity {
        case "hidden.show-controls": showControls()
        case "hidden.play-pause": toggle()
        case "still-watching.continue": continueStillWatching()
        case "still-watching.stop": stopStillWatching()
        case "up-next.play":
            guard controlsHidden, upNextRemaining != nil || isCreditsUpNext else { return }
            requestManualEpisodeNavigation(.next)
        case "up-next.credits":
            guard controlsHidden, upNextRemaining != nil || isCreditsUpNext else { return }
            watchCredits()
        default: break
        }
    }

    private func remoteAccessibilityAdjust(_ identity: String, _ direction: Int) {
        guard !showWatchParty else { return }
        guard remoteAccessibilityItems.contains(where: {
            $0.id == identity && $0.isEnabled && $0.isAdjustable
        }) else { return }
        guard identity == "control.scrub" else { return }
        selected = .scrub
        scrubBy(direction)
    }

    /// What VoiceOver reads for the time label: the label as spoken text, then the credits time when it shows.
    private var timeLabelAccessibility: String {
        guard let label = PlayerTimeChrome.deviceLabel(mode: timeLabelMode, position: scrubbing ? scrubTarget : currentTime,
                                                       duration: duration, rate: playSpeed,
                                                       segments: timeLabelSegments, now: Date()) else {
            return PlayerTimeChrome.text("MODE_TOTAL")
        }
        return [label.accessibility, label.creditsAccessibility].compactMap { $0 }.joined(separator: ", ")
    }

    private func timeString(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let s = Int(t), h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}

// MARK: - Native-focus Watch Party presentation

@MainActor
private final class TVWatchPartyPlaybackOwner: ObservableObject {
    struct Binding {
        let load: WatchPartyPlayerLoad
        let auth: VortXWatchPartyAuthSnapshot
        let generation = UUID()
    }

    private(set) var binding: Binding?
    private var idleGeneration = UUID()
    var generation: UUID { binding?.generation ?? idleGeneration }
    var applyingRemote = false

    func bind(load: WatchPartyPlayerLoad, auth: VortXWatchPartyAuthSnapshot) -> UUID {
        let accepted = Binding(load: load, auth: auth)
        binding = accepted
        return accepted.generation
    }

    func reset() {
        binding = nil
        idleGeneration = UUID()
    }
}

/// This stays in the player's ZStack. Presenting a full-screen cover would trigger the player's
/// existing disappear cleanup; removing only RemoteCatcher lets SwiftUI own focus without that.
struct TVWatchPartyRoomPresentation: View {
    @ObservedObject var model: WatchPartyPanelModel
    let onClose: () -> Void
    var onOpenTitle: (() -> Void)?
    var onChooseSource: (() -> Void)?
    @Environment(\.scenePhase) private var scenePhase
    @State private var showInviteQR = false

    var body: some View {
        ZStack {
            Theme.Palette.canvas.opacity(model.phoneCodeURL != nil || showInviteQR ? 0.94 : 0.5)
                .ignoresSafeArea()
            if scenePhase == .active, let phone = model.phoneCodeURL {
                TVWatchPartyQR(code: phone, pairing: true,
                    seconds: max(0, model.phoneCodeDeadline.timeIntervalSinceNow), onClose: model.stopPhonePairing)
            } else if scenePhase == .active, showInviteQR, let invite = model.inviteURL, model.isAvailable {
                TVWatchPartyQR(code: invite, pairing: false, seconds: min(30, Double(model.inviteSecondsRemaining))) {
                    showInviteQR = false
                }
            } else {
                GeometryReader { viewport in
                    ScrollView {
                        WatchPartyRoomPanel(model: model, onClose: onClose, onRevealInvite: {
                            guard model.isAvailable, model.inviteURL != nil else { return }
                            showInviteQR = true
                        }, onOpenTitle: onOpenTitle, onChooseSource: onChooseSource)
                        .padding(.horizontal, Theme.Space.screenEdge)
                        .padding(.vertical, Theme.Space.lg)
                        .frame(maxWidth: .infinity, minHeight: viewport.size.height)
                    }
                    .focusSection()
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { showInviteQR = false; model.stopPhonePairing() }
        }
        .onChange(of: model.inviteURL) { _, invite in if invite == nil { showInviteQR = false } }
        .onDisappear { model.stopPhonePairing() }
    }
}

/// Keep capability-bearing URLs out of text and accessibility labels. Generate one image
/// per reveal, remove it on Back or background, and never leave a private code on screen.
private struct TVWatchPartyQR: View {
    let code: URL
    let pairing: Bool
    let seconds: TimeInterval
    let onClose: () -> Void
    @State private var image: UIImage?

    var body: some View {
        VStack(spacing: Theme.Space.lg) {
            Text(pairing ? "Pair by phone" : "Private party invite")
                .font(Theme.Typography.sectionTitle)
            if let image {
                Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                    .frame(width: 500, height: 500).padding(36)
                    .background(.white, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
                    .privacySensitive().accessibilityHidden(true)
            } else {
                ProgressView("Preparing code…")
            }
            Text(pairing
                 ? "Scan with your phone, then paste your host’s invite. Review and join on this TV within 2 minutes."
                 : "Scan with your phone to share the invite privately. This code hides after 30 seconds.")
                .font(Theme.Typography.body).multilineTextAlignment(.center).frame(maxWidth: 1_100)
            Button(pairing ? "Cancel pairing" : "Hide code", action: onClose)
                .buttonStyle(ChipButtonStyle())
        }
        .onExitCommand(perform: onClose)
        .task {
            guard let qr = StreamLinkQRView.qrImage(for: code.absoluteString) else { onClose(); return }
            image = qr
            do { try await Task.sleep(nanoseconds: UInt64(min(120, seconds) * 1_000_000_000)) }
            catch { return }
            guard !Task.isCancelled else { return }
            onClose()
        }
    }
}

// MARK: - UIKit remote catcher

/// A focusable UIView that captures every Siri-remote press and forwards it to SwiftUI. This is far more
/// reliable than SwiftUI `@FocusState` + `onMoveCommand` inside a full-screen cover on tvOS.
private struct RemoteCatcher: UIViewControllerRepresentable {
    fileprivate struct AccessibilityItem: Equatable {
        let id: String
        let label: String
        var value: String? = nil
        var hint: String? = nil
        var traits: UIAccessibilityTraits = .button
        var isEnabled: Bool = true
        var isAdjustable: Bool = false
    }

    var onPress: (UIPress.PressType) -> Void
    var onKeyboardAction: (PlayerKeyboardAction, Bool) -> Bool
    var onSwipe: () -> Void
    var accessibilityItems: [AccessibilityItem]
    var accessibilityFocusedID: String?
    var accessibilityAnnouncement: String?
    var onAccessibilityFocus: (String) -> Void
    var onAccessibilityActivate: (String) -> Void
    var onAccessibilityAdjust: (String, Int) -> Void
    var onAccessibilityEscape: () -> Void
    /// A line the viewer types on the system keyboard over the player; nil when none is wanted.
    var textEntry: TextEntry? = nil
    var onTextEntryChange: (String) -> Void = { _ in }
    var onTextEntryEnd: (UUID) -> Void = { _ in }

    /// One keyboard: a new id opens a new one, holding `text` and asking with `prompt`.
    struct TextEntry: Equatable {
        let id: UUID
        let text: String
        let prompt: String
    }

    func makeUIViewController(context: Context) -> CatchVC {
        let vc = CatchVC()
        vc.loadViewIfNeeded()
        update(vc)
        return vc
    }
    func updateUIViewController(_ vc: CatchVC, context: Context) {
        update(vc)
    }

    static func dismantleUIViewController(_ vc: CatchVC, coordinator: ()) {
        vc.retireCallbacks()
    }

    private func update(_ vc: CatchVC) {
        vc.onPress = onPress
        vc.onKeyboardAction = onKeyboardAction
        vc.onSwipe = onSwipe
        vc.onAccessibilityFocus = onAccessibilityFocus
        vc.onAccessibilityActivate = onAccessibilityActivate
        vc.onAccessibilityAdjust = onAccessibilityAdjust
        vc.onAccessibilityEscape = onAccessibilityEscape
        vc.onTextEntryChange = onTextEntryChange
        vc.onTextEntryEnd = onTextEntryEnd
        vc.updateTextEntry(textEntry)
        vc.updateAccessibility(
            items: accessibilityItems,
            focusedID: accessibilityFocusedID,
            announcement: accessibilityAnnouncement
        )
    }

    /// Focusable root view for the catcher controller.
    final class FocusableView: UIView {
        override var canBecomeFocused: Bool { true }
    }

    /// A virtual accessibility control hosted by the transparent catcher. UIKit asks this object to activate,
    /// escape, or adjust; each callback is routed back to the exact SwiftUI state machine the remote uses.
    final class ActionAccessibilityElement: UIAccessibilityElement {
        let stableID: String
        var focusAction: (() -> Void)?
        var activateAction: (() -> Void)?
        var incrementAction: (() -> Void)?
        var decrementAction: (() -> Void)?
        var escapeAction: (() -> Void)?

        init(stableID: String, accessibilityContainer container: Any) {
            self.stableID = stableID
            super.init(accessibilityContainer: container)
        }

        override func accessibilityElementDidBecomeFocused() {
            super.accessibilityElementDidBecomeFocused()
            focusAction?()
        }

        override func accessibilityActivate() -> Bool {
            guard let activateAction else { return false }
            activateAction()
            return true
        }

        override func accessibilityIncrement() { incrementAction?() }
        override func accessibilityDecrement() { decrementAction?() }

        override func accessibilityPerformEscape() -> Bool {
            guard let escapeAction else { return false }
            escapeAction()
            return true
        }
    }

    /// Owns the remote. Its root view is the only focusable; `preferredFocusEnvironments` points at it, so
    /// the focus system always has an explicit target to keep, or pull, focus onto the catcher, even when
    /// a directional press would otherwise move focus to nothing (which left the player deaf to the remote).
    final class CatchVC: UIViewController, UITextFieldDelegate {
        var onPress: ((UIPress.PressType) -> Void)?
        var onKeyboardAction: ((PlayerKeyboardAction, Bool) -> Bool)?
        var onSwipe: (() -> Void)?
        private var capturedKeyboardPresses: [UIPress: UIKeyboardHIDUsage] = [:]
        private var remoteInput = MainThreadHangPolicy.RemoteInput()
        var onAccessibilityFocus: ((String) -> Void)?
        var onAccessibilityActivate: ((String) -> Void)?
        var onAccessibilityAdjust: ((String, Int) -> Void)?
        var onAccessibilityEscape: (() -> Void)?
        private var accessibilityControls: [ActionAccessibilityElement] = []
        private var displayedItems: [AccessibilityItem] = []
        private var requestedAccessibilityFocusID: String?
        private var lastAccessibilityAnnouncement: String?
        var onTextEntryChange: ((String) -> Void)?
        var onTextEntryEnd: ((UUID) -> Void)?
        private var textEntryField: UITextField?
        private var textEntryID: UUID?
        private var textEntryOpen = false
        /// True only while the system keyboard is up: focus may then leave the catcher for the keyboard.
        private var yieldsFocusToTextEntry = false

        override func loadView() { view = FocusableView() }

        override var preferredFocusEnvironments: [UIFocusEnvironment] {
            isViewLoaded ? [view] : super.preferredFocusEnvironments
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            view.isAccessibilityElement = false
            // Swipes on the Siri-remote touch surface are NOT UIPress events, so pressesBegan never sees
            // them. A pan recognizer for indirect (remote) touches wakes the controls on a swipe.
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleSurfaceTouch))
            pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
            view.addGestureRecognizer(pan)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            layoutAccessibilityControls()
        }

        func updateAccessibility(
            items: [AccessibilityItem],
            focusedID: String?,
            announcement: String?
        ) {
            guard isViewLoaded else {
                requestedAccessibilityFocusID = focusedID
                if announcement == nil { lastAccessibilityAnnouncement = nil }
                return
            }

            // Actions dispatch through this controller's current closures. Only
            // rebuild the elements when their actual accessibility data changed.
            if displayedItems != items {
                displayedItems = items
                updateElements(items)
            }

            if requestedAccessibilityFocusID != focusedID {
                requestedAccessibilityFocusID = focusedID
                if let focusedID,
                   let element = accessibilityControls.first(where: { $0.stableID == focusedID }) {
                    UIAccessibility.post(notification: .layoutChanged, argument: element)
                }
            }

            if let announcement, announcement != lastAccessibilityAnnouncement {
                lastAccessibilityAnnouncement = announcement
                UIAccessibility.post(notification: .announcement, argument: announcement)
            } else if announcement == nil {
                lastAccessibilityAnnouncement = nil
            }
        }

        private func updateElements(_ items: [AccessibilityItem]) {
            let previous = Dictionary(uniqueKeysWithValues: accessibilityControls.map { ($0.stableID, $0) })
            // VoiceOver may retain the element it was focused on after a prompt or panel disappears.
            // Retire its callbacks instead of letting a stale control act on the next player state.
            let liveIDs = Set(items.map(\.id))
            for element in accessibilityControls where !liveIDs.contains(element.stableID) {
                element.isAccessibilityElement = false
                element.focusAction = nil
                element.activateAction = nil
                element.incrementAction = nil
                element.decrementAction = nil
                element.escapeAction = nil
            }
            accessibilityControls = items.map { item in
                let element = previous[item.id]
                    ?? ActionAccessibilityElement(stableID: item.id, accessibilityContainer: view as Any)
                element.accessibilityLabel = item.label
                element.accessibilityValue = item.value
                element.accessibilityHint = item.hint
                element.accessibilityTraits = item.traits
                element.isAccessibilityElement = true
                element.focusAction = { [weak self] in self?.onAccessibilityFocus?(item.id) }
                element.activateAction = item.isEnabled ? { [weak self] in
                    self?.onAccessibilityActivate?(item.id)
                } : nil
                element.incrementAction = item.isAdjustable ? { [weak self] in
                    self?.onAccessibilityAdjust?(item.id, 1)
                } : nil
                element.decrementAction = item.isAdjustable ? { [weak self] in
                    self?.onAccessibilityAdjust?(item.id, -1)
                } : nil
                element.escapeAction = { [weak self] in self?.onAccessibilityEscape?() }
                return element
            }
            view.accessibilityElements = accessibilityControls
            layoutAccessibilityControls()
        }

        private func layoutAccessibilityControls() {
            guard !accessibilityControls.isEmpty else { return }
            let sliceHeight = max(1, view.bounds.height / CGFloat(accessibilityControls.count))
            for (index, element) in accessibilityControls.enumerated() {
                element.accessibilityFrameInContainerSpace = CGRect(
                    x: 0,
                    y: CGFloat(index) * sliceHeight,
                    width: view.bounds.width,
                    height: sliceHeight
                )
            }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            acceptsRepeat = true
            setNeedsFocusUpdate(); updateFocusIfNeeded()
        }

        override func viewWillDisappear(_ animated: Bool) {
            acceptsRepeat = false
            stopRepeat()
            super.viewWillDisappear(animated)
        }

        fileprivate func retireCallbacks() {
            acceptsRepeat = false
            stopRepeat()
            onPress = nil
            onKeyboardAction = nil
            // Keep the ownership of pressed keys until their releases arrive.
            onSwipe = nil
            onAccessibilityFocus = nil
            onAccessibilityActivate = nil
            onAccessibilityAdjust = nil
            onAccessibilityEscape = nil
            closeTextEntry()
            onTextEntryChange = nil
            onTextEntryEnd = nil
        }

        // MARK: Text entry

        /// Opens the system keyboard for a new entry and takes down one that is no longer wanted. Runs on every
        /// SwiftUI update, so only a change of entry does anything.
        func updateTextEntry(_ entry: RemoteCatcher.TextEntry?) {
            guard entry?.id != textEntryID else { return }
            closeTextEntry()
            textEntryID = entry?.id
            guard let entry else { return }
            // The press that asked for the keyboard must not repeat: its release goes to the keyboard, never here.
            textEntryOpen = true
            stopRepeat()
            // Present once this SwiftUI update has finished.
            DispatchQueue.main.async { [weak self] in self?.beginTextEntry(entry) }
        }

        private func beginTextEntry(_ entry: RemoteCatcher.TextEntry) {
            guard textEntryOpen, textEntryID == entry.id else { return }   // replaced or closed meanwhile
            guard isViewLoaded, view.window != nil else { finishTextEntry(entry.id, words: nil); return }
            let field = textEntryField ?? makeTextEntryField()
            field.text = entry.text
            field.placeholder = entry.prompt
            field.accessibilityLabel = entry.prompt
            yieldsFocusToTextEntry = true
            if !field.becomeFirstResponder() {
                finishTextEntry(entry.id, words: nil)
            }
        }

        private func closeTextEntry() {
            guard let id = textEntryID else { return }
            finishTextEntry(id, words: nil)
        }

        /// The entry is over (done, cancelled, replaced, or never opened). The last words go first; the end is
        /// reported once, from the run loop, since this can run inside a SwiftUI update. Focus returns to the
        /// catcher.
        private func finishTextEntry(_ id: UUID, words: String?) {
            guard textEntryOpen, textEntryID == id else { return }
            textEntryOpen = false
            yieldsFocusToTextEntry = false
            let change = onTextEntryChange
            let end = onTextEntryEnd
            if let words { change?(words) }
            if textEntryField?.isFirstResponder == true { textEntryField?.resignFirstResponder() }
            DispatchQueue.main.async { [weak self] in
                end?(id)
                self?.setNeedsFocusUpdate()
                self?.updateFocusIfNeeded()
            }
        }

        /// A near-clear field of the catcher's own: the system keyboard edits it. Words are compared as typed.
        private func makeTextEntryField() -> UITextField {
            let field = UITextField(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            field.alpha = 0.01   // a hidden field cannot take the keyboard
            field.isAccessibilityElement = false
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
            field.spellCheckingType = .no
            field.returnKeyType = .search
            field.delegate = self
            field.addTarget(self, action: #selector(textEntryChanged(_:)), for: .editingChanged)
            field.addTarget(self, action: #selector(textEntryEnded(_:)), for: .editingDidEnd)
            view.addSubview(field)
            textEntryField = field
            return field
        }

        @objc private func textEntryChanged(_ field: UITextField) {
            guard textEntryOpen else { return }
            onTextEntryChange?(field.text ?? "")
        }

        @objc private func textEntryEnded(_ field: UITextField) {
            guard let id = textEntryID else { return }
            finishTextEntry(id, words: field.text ?? "")
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            textField.resignFirstResponder()
            return true
        }

        /// Lock focus on the catcher. It is the ONLY focusable while playing and it handles every remote
        /// input itself (hidden state, control-bar navigation, AND the audio/subtitle panel), so it never
        /// needs to yield focus. Without this, a directional press knocks focus to nil and the controls
        /// stop responding until an async re-grab catches up, a race the input never wins under load. The one
        /// exception is the system keyboard the catcher itself opened, for as long as it is up.
        override func shouldUpdateFocus(in context: UIFocusUpdateContext) -> Bool {
            if isViewLoaded, view.window != nil, !yieldsFocusToTextEntry, context.nextFocusedItem !== view {
                return false
            }
            return super.shouldUpdateFocus(in: context)
        }

        /// Swipes both wake the controls AND navigate them: the pan accumulates into
        /// discrete directional presses (one per threshold crossing, dominant axis wins),
        /// so the touch surface moves the selection exactly like the arrow buttons do.
        private var panAccumulator = CGPoint.zero

        @objc private func handleSurfaceTouch(_ g: UIPanGestureRecognizer) {
            switch g.state {
            case .began:
                panAccumulator = .zero
                onSwipe?()
            case .changed:
                let t = g.translation(in: view)
                panAccumulator.x += t.x
                panAccumulator.y += t.y
                g.setTranslation(.zero, in: view)
                let threshold: CGFloat = 300   // a deliberate flick, not a resting thumb
                while abs(panAccumulator.x) >= threshold || abs(panAccumulator.y) >= threshold {
                    if abs(panAccumulator.x) >= abs(panAccumulator.y) {
                        onPress?(panAccumulator.x > 0 ? .rightArrow : .leftArrow)
                        panAccumulator.x -= panAccumulator.x > 0 ? threshold : -threshold
                        panAccumulator.y = 0
                    } else {
                        onPress?(panAccumulator.y > 0 ? .downArrow : .upArrow)
                        panAccumulator.y -= panAccumulator.y > 0 ? threshold : -threshold
                        panAccumulator.x = 0
                    }
                }
            default:
                panAccumulator = .zero
            }
        }

        // Hold an arrow → repeat the press, so you can hold to seek (the scrubber) or scroll a long list.
        // tvOS skips its own key-repeat because we own focus, so we synthesize it: fire once on press,
        // then repeat after a short hold delay until release. A hard cap guards a missed pressesEnded.
        private var repeatTimer: Timer?
        private var repeatType: UIPress.PressType?
        private var repeatCount = 0
        private var repeatGeneration: UUID?
        private var acceptsRepeat = false

        /// Foundation retains its target; the target must not retain the controller. Selector delivery
        /// stays on the main run loop instead of enqueueing a Task for every held-remote tick.
        @MainActor
        private final class RepeatTarget: NSObject {
            weak var owner: CatchVC?
            let generation: UUID

            init(owner: CatchVC, generation: UUID) {
                self.owner = owner
                self.generation = generation
            }

            @objc func fire(_ timer: Timer) {
                guard let owner else { timer.invalidate(); return }
                owner.repeatTick(timer, generation: generation)
            }
        }

        private static func keyboardAction(_ key: UIKey) -> PlayerKeyboardAction? {
            if key.keyCode == .keyboardEscape { return .back }
            if key.keyCode == .keyboardSpacebar { return .playPause }
            switch PlayerKeyboardAction(character: key.charactersIgnoringModifiers) {
            case .fullScreen, .mute: return nil
            case let action: return action
            }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            var unhandled: Set<UIPress> = []
            let modifiers: UIKeyModifierFlags = [.command, .alternate, .control, .shift]
            for press in presses {
                if let key = press.key {
                    guard key.modifierFlags.intersection(modifiers).isEmpty else {
                        unhandled.insert(press)
                        continue
                    }
                    if let action = Self.keyboardAction(key) {
                        let isRepeat = capturedKeyboardPresses.values.contains(key.keyCode)
                        if (isRepeat && !action.repeats) || onKeyboardAction?(action, isRepeat) == true {
                            capturedKeyboardPresses[press] = key.keyCode
                        } else {
                            unhandled.insert(press)
                        }
                        continue
                    }
                }
                let received = ProcessInfo.processInfo.systemUptime
                switch press.type {
                case .select, .menu, .playPause:
                    onPress?(press.type)
                case .upArrow, .downArrow, .leftArrow, .rightArrow:
                    onPress?(press.type)
                    startRepeat(press.type)
                default:
                    unhandled.insert(press)
                    continue
                }
                if press.key == nil, let reason = remoteInput.observe(pressed: press.timestamp,
                    received: received, finished: ProcessInfo.processInfo.systemUptime) {
                    DiagnosticsLog.log("hang", reason)
                }
            }
            if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
        }

        override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let remaining = presses.filter { capturedKeyboardPresses[$0] == nil }
            if !remaining.isEmpty { super.pressesChanged(Set(remaining), with: event) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let remaining = unclaimedPresses(ending: presses)
            if !remaining.isEmpty { super.pressesEnded(remaining, with: event) }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let remaining = unclaimedPresses(ending: presses)
            if !remaining.isEmpty { super.pressesCancelled(remaining, with: event) }
        }

        private func unclaimedPresses(ending presses: Set<UIPress>) -> Set<UIPress> {
            // Forward only releases the focus engine owns. Forwarding a consumed remote Menu release
            // can otherwise send the app to the system Home Screen after the player handles Back.
            let modifiers: UIKeyModifierFlags = [.command, .alternate, .control, .shift]
            return Set(presses.filter { press in
                if capturedKeyboardPresses.removeValue(forKey: press) != nil { return false }
                if let key = press.key,
                   Self.keyboardAction(key) != nil || !key.modifierFlags.intersection(modifiers).isEmpty {
                    return true
                }
                switch press.type {
                case .upArrow, .downArrow, .leftArrow, .rightArrow:
                    stopRepeat()
                    return false
                case .select, .menu, .playPause:
                    return false
                default:
                    return true
                }
            })
        }

        private func startRepeat(_ type: UIPress.PressType) {
            stopRepeat()
            guard acceptsRepeat else { return }
            repeatType = type; repeatCount = 0
            let generation = UUID()
            repeatGeneration = generation
            let target = RepeatTarget(owner: self, generation: generation)
            let timer = Timer(timeInterval: 0.12, target: target,
                              selector: #selector(RepeatTarget.fire(_:)), userInfo: nil, repeats: true)
            timer.fireDate = Date().addingTimeInterval(0.45)              // hold delay before repeats kick in
            repeatTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        private func repeatTick(_ timer: Timer, generation: UUID) {
            guard acceptsRepeat, repeatGeneration == generation,
                  repeatTimer === timer, let type = repeatType else {
                timer.invalidate()
                return
            }
            repeatCount += 1
            if repeatCount > 120 { stopRepeat(); return }                // ~14s safety cap
            onPress?(type)
        }

        private func stopRepeat() {
            // Retire admission before invalidation, so a queued old tick cannot act on a new hold.
            repeatGeneration = nil
            let timer = repeatTimer
            repeatTimer = nil
            repeatType = nil
            timer?.invalidate()
        }

        override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
            super.didUpdateFocus(in: context, with: coordinator)
            // Keep focus on the catcher: if it drifts off (e.g. a directional press moves focus to nil),
            // re-request. preferredFocusEnvironments gives the system an explicit target (our view), so
            // focus returns reliably with no competitor to fight.
            // The system keyboard the catcher opened keeps focus for as long as it is up.
            if isViewLoaded, view.window != nil, !yieldsFocusToTextEntry, (context.nextFocusedItem as? UIView) !== view {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isViewLoaded, self.view.window != nil,
                          !self.yieldsFocusToTextEntry, !self.view.isFocused else { return }
                    self.setNeedsFocusUpdate()
                    self.updateFocusIfNeeded()
                }
            }
        }
    }
}

/// The time beside the Apple TV progress bar: Total, Time left or Ends at at the current playback rate, with the
/// credits time under Ends at when a credits segment lies ahead (PlayerTimeLabelCore). The remote selects it like
/// a button, Up from the bar, so Left and Right on the bar keep seeking, and Select moves it to the next mode. It
/// redraws once a second only while it shows a time of day, so Ends at keeps moving while the picture is paused.
private struct TVPlayerTimeLabel: View {
    let mode: PlayerTimeLabelCore.Mode
    let position: Double
    let duration: Double
    let rate: Double
    let segments: [PlayerTimeLabelCore.Segment]
    let focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if PlayerTimeChrome.needsWallClockTick(mode: mode, showClock: false) {
            TimelineView(.periodic(from: .now, by: 1)) { context in readout(now: context.date) }
        } else {
            readout(now: Date())
        }
    }

    @ViewBuilder private func readout(now: Date) -> some View {
        if let label = PlayerTimeChrome.deviceLabel(mode: mode, position: position, duration: duration, rate: rate,
                                                    segments: segments, now: now) {
            VStack(alignment: .trailing, spacing: 2) {
                // The selected label wears the same solid accent pill as a selected transport disc, the 10-foot
                // focus mark; at rest it keeps the time label protection over bright pictures.
                Text(label.text).font(.callout.monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, focused ? 14 : 0).padding(.vertical, focused ? 4 : 0)
                    .vortxGlassActive(focused, tint: Theme.Palette.playerGlassAccent, in: Capsule())
                    .vortxPlayerTimeLabelProtection()
                    .scaleEffect(reduceMotion || !focused ? 1 : 1.08, anchor: .trailing)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: focused)
                if let credits = label.credits {
                    Text(credits).font(.caption.monospacedDigit())
                        .foregroundStyle(.white)
                        .vortxPlayerTimeLabelProtection()
                }
            }
        }
    }
}

/// The time of day on the Apple TV bar when Settings > Show clock is on, in the device's 12 or 24 hour style.
/// The bar stays up while paused, so the paused picture shows it too. Redraws at each new minute.
private struct TVPlayerClock: View {
    var body: some View {
        TimelineView(.everyMinute) { context in
            let clock = PlayerTimeChrome.deviceClock(now: context.date)
            Text(clock.text).font(.title3.monospacedDigit().weight(.semibold))
                .foregroundStyle(Theme.Palette.textPrimary)
                .accessibilityLabel(clock.accessibility)
        }
    }
}
