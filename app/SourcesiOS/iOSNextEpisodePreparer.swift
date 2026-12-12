import SwiftUI

/// Immutable launch context for one series player's E+1 preparation. `videos` is deliberately a live
/// provider: a Continue Watching launch may mount before series metadata arrives, but the player can ask to
/// warm much later after the authoritative inventory has backfilled. This never dispatches `loadMeta`.
@MainActor
struct iOSNextEpisodePreparationContext {
    let seriesID: String
    let seriesName: String
    let defaultSeason: Int
    let defaultVideoID: String?
    let poster: String?
    let sources: [StreamSource]
    let legacyAddons: [AddonDescriptor]
    let continuity: String?
    let binge: String?
    let pin: ResolvedPin?
    let cachedHashes: Set<String>
    let signedInToVortX: Bool
    let videos: () -> [CoreVideo]
    let resumeOffset: (PlaybackMeta) async -> Double
    /// Owns profile/account/session fencing. It is checked before and after every await which could permit
    /// a stale profile's providers, credentials, or prepared transport to escape into the next player.
    let isCurrent: () -> Bool
}

/// What one bounded range warm of a retained next-episode link proved.
private enum RetainedRangeWarm: Sendable {
    case warmed(BoundedRangeWarmup.Result)
    /// The server answered with a status that is not a range response (a 4xx or 5xx is a dead link).
    case refused(statusCode: Int)
    /// A timeout, a cancellation or a transport error.
    case unconfirmed
}

/// Per-player owner of next-episode provider state. A Detail page owns one with `@StateObject`; a CW launch
/// constructs one inside its launch value. Consequently a stale/cancelled player cannot clear or reuse another
/// player's TorBox/Singularity/media-server publications.
@MainActor
final class iOSNextEpisodePreparer: ObservableObject {
    /// This scope is never shared between warm invocations. Cleanup can be immediate even when a
    /// non-cooperative resolver still holds the cancelled invocation across an await.
    @MainActor private final class AuxiliarySources {
        let torbox = TorBoxSearchSource()
        let sourceIndex = SourceIndexServeSource()
        let mediaServers = MediaServerSource()

        func clear() {
            torbox.clearResults()
            sourceIndex.clearResults()
            mediaServers.clearResults()
        }
    }

    private var attemptOwner = NextEpisodePreparationAttemptOwner()
    private var inFlight: (id: UUID, task: Task<PlayerEpisodeStream?, Never>, auxiliary: AuxiliarySources)?

    deinit { inFlight?.task.cancel() }

    func cancel() {
        inFlight?.task.cancel()
        inFlight?.auxiliary.clear()
        inFlight = nil
        attemptOwner.cancel()
    }

    func warm(_ request: NextEpisodePreparationRequest,
              context: iOSNextEpisodePreparationContext) async -> PlayerEpisodeStream? {
        guard !Task.isCancelled, context.isCurrent() else { return nil }
        // PlayerScreen already admits only one warm at a time. Do not coalesce by episode/retry: a new
        // invocation may carry a different source, remux generation or account even with the same key.
        inFlight?.task.cancel()
        inFlight?.auxiliary.clear()
        let attemptID = attemptOwner.begin()
        let auxiliary = AuxiliarySources()
        let task = Task<PlayerEpisodeStream?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.prepare(request, context: context, attemptID: attemptID, auxiliary: auxiliary)
        }
        inFlight = (attemptID, task, auxiliary)
        // Task is an owned child of this caller for cancellation purposes: PlayerScreen invalidation, cover
        // teardown, or replacement cancels the provider work immediately instead of merely abandoning an
        // unstructured task that continues to warm the old episode in the background.
        let result = await withTaskCancellationHandler(operation: {
            await task.value
        }, onCancel: {
            task.cancel()
            Task { @MainActor in auxiliary.clear() }
        })
        guard attemptOwner.isCurrent(attemptID), !Task.isCancelled, context.isCurrent() else {
            if let lease = result?.torrentPreparationLease {
                retireWarmTorrentEngine(lease, reason: "superseded preparation caller")
            }
            result?.preparedRemux?.abandon(reason: "superseded preparation caller")
            if attemptOwner.finish(attemptID) { inFlight = nil }
            return nil
        }
        if attemptOwner.finish(attemptID) { inFlight = nil }
        return result
    }

    /// Same-source re-warm of the retained next-episode value: the late transport window and the thirty
    /// minute refresh. It never fetches add-ons or ranks candidates, so it cannot pick another source. A
    /// debrid value re-resolves its own stream as the only candidate (and is never downgraded to the swarm
    /// behind it), a raw torrent re-creates its own engine under the refresh lease (the player's same-hash
    /// handoff keeps that engine), and the same link then gets the transport tail of `prepare`. A refused
    /// range warm reports its HTTP status so the player can drop a dead link; a timeout proves nothing. The
    /// near-credits keep warm of a raw torrent (`request.nearCredits`) also reads a bounded tail after the head.
    func rewarm(_ retained: PlayerEpisodeStream,
                request: NextEpisodePreparationRequest,
                context: iOSNextEpisodePreparationContext) async -> PreparedEpisodeRewarm {
        let unconfirmed = PreparedEpisodeRewarm.unconfirmed(failureStatus: nil)
        guard !Task.isCancelled, context.isCurrent(), retained.meta.videoId == request.episodeID,
              request.deadline > ProcessInfo.processInfo.systemUptime else { return unconfirmed }
        // One preparation per player: a rewarm supersedes any held warm exactly as a new warm would.
        inFlight?.task.cancel()
        inFlight?.auxiliary.clear()
        inFlight = nil
        let attemptID = attemptOwner.begin()
        defer { attemptOwner.finish(attemptID) }
        let choice = SeriesSourceSticky.snapshot(for: context.seriesID)
        func admitted() -> Bool {
            !Task.isCancelled && attemptOwner.isCurrent(attemptID) && context.isCurrent()
                && SeriesSourceSticky.admits(choice)
        }
        guard admitted() else { return unconfirmed }
        let stream = retained.stream
        var url = retained.url
        var ref = retained.debridRef
        if retained.debridRef != nil {
            let season = retained.meta.season ?? context.defaultSeason
            let episodeHint = season >= 0 && (retained.meta.episode ?? -1) >= 0
                ? DebridEpisode(season: season, episode: retained.meta.episode ?? 0) : nil
            guard let selected = await iOSResolveRankedEpisodeCandidate([retained.stream], episode: episodeHint,
                waitForLocalUsenetNode: true, deadline: request.deadline, stillCurrent: admitted),
                  admitted(), let resolvedRef = selected.ref else { return unconfirmed }
            url = selected.url
            ref = resolvedRef
        }
        let rawTorrent = ref == nil && stream.url == nil
        var lease: PreparedTorrentEngineLease?
        var retainLease = false
        defer { if let lease, !retainLease { retireWarmTorrentEngine(lease, reason: "rewarm did not retain value") } }
        if rawTorrent {
            guard let prepared = await prepareWarmTorrentEngine(retained.stream, request: request) else {
                return admitted() ? .rejectedTorrent : unconfirmed
            }
            lease = prepared
            guard admitted() else { return unconfirmed }
        }
        let signature = StreamRanking.signature(stream)
        let dolbyVision = StreamRanking.isDolbyVision(signature)
        let remuxMode = VortXPreparedRemuxCallerPolicy.mode(avPlayerActive: request.prepareLocalAVPlayerRemux,
            mountIsOnDevice: request.prepareLocalAVPlayerRemux, rawTorrent: rawTorrent, dolbyVision: dolbyVision,
            dolbyVisionRemuxEligible: dolbyVision && PlayerEngineRouter.shouldDVRemux(url: url),
            plainRemuxEligible: !dolbyVision && PlayerEngineRouter.shouldPlainRemux(url: url))
        // The near-credits refresh of an HTTP link only renews the final URL the advance may open, so it reads
        // 1 MiB; every other re-warm reads the 8 MiB head. Both send libmpv's own identity.
        let warmBytes = request.nearCredits && !rawTorrent
            ? PreparedTransportPolicy.nearCreditsRefreshBytes : Self.warmPrefixBytes
        let snapshot = PlayerMediaRequestIdentity.warmRequest(url: url, headers: stream.requestHeaders,
            range: 0...(warmBytes - 1), timeout: max(1, request.deadline - ProcessInfo.processInfo.systemUptime))
        var attachment: VortXPreparedRemuxAttachment?
        var transport: PreparedTransport?
        if VortXPreparedRemuxCallerPolicy.transportWarmPath(preparedMode: remuxMode) == .prefixRange {
            let headStarted = ProcessInfo.processInfo.systemUptime
            let warmTarget = VXProbeRedaction.identityToken(request.episodeID)
            let warmAttempt = request.attemptSequence
            let warmKind = request.nearCredits && !rawTorrent ? "refresh" : "rewarm"
            let probe: BoundedRangeWarmup.Probe? = await BoundedPreloadWorkPool.valueBeforeDeadline(request.deadline) {
                () async -> BoundedRangeWarmup.Probe in
                let probe = await BoundedRangeWarmup.probe(snapshot, limit: warmBytes)
                DiagnosticsLog.log("binge", "next prepare warm kind=\(warmKind) target=\(warmTarget) attempt=\(warmAttempt) \(probe.receipt.logFields)")
                return probe
            }
            let warm: RetainedRangeWarm?
            switch probe?.result {
            case .success(let head)?: warm = .warmed(head)
            case .failure(.rangeNotHonored(let statusCode))?: warm = .refused(statusCode: statusCode)
            case .failure?: warm = .unconfirmed
            case nil: warm = nil
            }
            let headElapsed = ProcessInfo.processInfo.systemUptime - headStarted
            guard admitted() else { return unconfirmed }
            transport = rawTorrent ? nil
                : capturedTransport(probe, url: url, stream: stream, request: request, kind: warmKind)
            switch warm {
            case .warmed(let head)?:
                guard PreparedTorrentAdmissionPolicy.admitsWarm(rawTorrent: rawTorrent,
                    bytes: head.byteCount, elapsed: headElapsed) else { return .rejectedTorrent }
                if rawTorrent, request.nearCredits {
                    await keepTorrentTailWarm(after: head, headElapsed: headElapsed, of: snapshot, request: request)
                    guard admitted() else { return unconfirmed }
                }
            case .refused(let statusCode)?:
                return rawTorrent ? .rejectedTorrent : .unconfirmed(failureStatus: statusCode)
            case .unconfirmed?, nil:
                return rawTorrent ? .rejectedTorrent : unconfirmed
            }
        } else if let remuxMode {
            let owner = VortXPreparedRemuxOwnerIdentity(mediaID: retained.meta.videoId,
                generation: request.preparedRemuxGeneration, sourceSignature: signature)
            guard let handle = await AVPlayerEngineController.prepareRemuxTransport(input: url,
                headers: stream.requestHeaders, mode: remuxMode, startAtSeconds: retained.resume,
                ownerIdentity: owner) else { return unconfirmed }
            attachment = VortXPreparedRemuxAttachment(handle: handle, ownerIdentity: owner)
        }
        guard admitted() else {
            attachment?.abandon(reason: "iOS rewarm stale after transport readiness")
            return unconfirmed
        }
        retainLease = true
        return .refreshed(PlayerEpisodeStream(stream: stream, url: url, meta: retained.meta, title: retained.title,
            resume: retained.resume, debridRef: ref, engineAddonBase: retained.engineAddonBase,
            preparationRequest: request, torrentPreparationLease: lease, preparedRemux: attachment,
            supplyingAddon: retained.supplyingAddon, preparedAlternatives: retained.preparedAlternatives,
            transport: transport))
    }

    /// The bounded head every next-episode warm reads.
    private static let warmPrefixBytes = 8 * 1_024 * 1_024

    /// The final URL `probe` (the warm of `url`) was redirected to, when `PreparedTransportPolicy` admits it,
    /// bound to this episode and link. One release line says which, by host only.
    private func capturedTransport(_ probe: BoundedRangeWarmup.Probe?, url: URL, stream: CoreStream,
                                   request: NextEpisodePreparationRequest, kind: String) -> PreparedTransport? {
        guard let probe else { return nil }
        let target = VXProbeRedaction.identityToken(request.episodeID)
        switch PreparedTransportPolicy.capture(sourceURL: url, requestHeaders: stream.requestHeaders,
                                               videoSize: stream.behaviorHints?.videoSize, receipt: probe.receipt,
                                               episodeID: request.episodeID, now: Date()) {
        case .success(let transport):
            DiagnosticsLog.log("binge", "next prepare transport kind=\(kind) target=\(target) attempt=\(request.attemptSequence) capture=final host=\(transport.host)")
            return transport
        case .failure(let reason):
            DiagnosticsLog.log("binge", "next prepare transport kind=\(kind) target=\(target) attempt=\(request.attemptSequence) capture=none reason=\(reason.rawValue)")
            return nil
        }
    }

    /// The near-credits keep warm of a retained raw torrent: after the head, one bounded read of the file's
    /// tail, so its peers are connected and the end-of-file container reads are on disk when the advance opens
    /// it. Best effort: the tail read never decides whether the retained value is kept.
    private func keepTorrentTailWarm(after head: BoundedRangeWarmup.Result, headElapsed: TimeInterval,
                                     of headRequest: URLRequest,
                                     request: NextEpisodePreparationRequest) async {
        let tailRequest = headRequest
        let tailOutcome: String
        var tailElapsed: TimeInterval = 0
        if let tail = PreparedTorrentAdmissionPolicy.keepWarmTailRange(totalLength: head.totalLength,
                                                                      headBytes: head.byteCount) {
            let tailStarted = ProcessInfo.processInfo.systemUptime
            let tailBytes: Int? = await BoundedPreloadWorkPool.valueBeforeDeadline(request.deadline) {
                () async -> Int? in
                (try? await BoundedRangeWarmup.fetch(tailRequest, range: tail))?.byteCount
            } ?? nil
            tailElapsed = ProcessInfo.processInfo.systemUptime - tailStarted
            if let tailBytes { tailOutcome = "\(tailBytes)" } else { tailOutcome = "failed" }
        } else {
            tailOutcome = "skipped"
        }
        DiagnosticsLog.log("binge", "next prepare keep warm target=\(VXProbeRedaction.identityToken(request.episodeID)) attempt=\(request.attemptSequence) headBytes=\(head.byteCount) headMs=\(Int((headElapsed * 1_000).rounded())) tailBytes=\(tailOutcome) tailMs=\(Int((tailElapsed * 1_000).rounded()))")
    }

    private func prepare(_ request: NextEpisodePreparationRequest,
                         context: iOSNextEpisodePreparationContext,
                         attemptID: UUID, auxiliary: AuxiliarySources) async -> PlayerEpisodeStream? {
        defer { auxiliary.clear() }
        guard !Task.isCancelled, attemptOwner.isCurrent(attemptID), context.isCurrent(),
              request.deadline > ProcessInfo.processInfo.systemUptime,
              let video = context.videos().first(where: { $0.id == request.episodeID }) else { return nil }
        let choice = SeriesSourceSticky.snapshot(for: context.seriesID)
        let sticky = choice.source
        let sourceOwner = EpisodeSourceOwner(legacySources: context.sources,
                                            legacyAddons: context.legacyAddons,
                                            legacyIsCurrent: { context.isCurrent() })
        func admitted() -> Bool {
            !Task.isCancelled && attemptOwner.isCurrent(attemptID)
                && sourceOwner.isCurrent && context.isCurrent() && SeriesSourceSticky.admits(choice)
        }
        guard admitted() else { return nil }
        // Publications belong to this invocation, including its deferred cancellation cleanup. A held
        // old attempt must never clear a successor that happens to target the same next episode.
        let torbox = auxiliary.torbox
        let sourceIndex = auxiliary.sourceIndex
        let mediaServers = auxiliary.mediaServers
        async let rawGroups = warmFetchEpisodeSourceGroups(providers: sourceOwner.providers(seriesID: context.seriesID, videoID: video.id), request: request,
                                                           wantedAddon: sticky.addon)
        let targetSeason = video.season ?? context.defaultSeason
        let targetEpisode = video.episode
        let roles = SourceIndexIdentity.Roles(catalogID: context.seriesID,
                                              defaultVideoID: context.defaultVideoID,
                                              currentVideoID: video.id, kind: .series)
        let titleID = SourceIndexIdentity.resolve(roles).titleID
        let target = SourceIndexIdentity.publicationTarget(roles, season: targetSeason, episode: targetEpisode)
        let mediaTarget = SourceIndexIdentity.mediaServerTarget(preferring: target, metaID: context.seriesID,
                                                                 videoID: video.id)
        AuxiliarySourcePipeline.refresh(target: target, torBox: torbox, sourceIndex: sourceIndex,
                                        isSignedIn: context.signedInToVortX)
        mediaServers.refresh(imdb: titleID, season: targetSeason, episode: targetEpisode,
                             title: context.seriesName, publicationTarget: mediaTarget)
        let auxiliary = await awaitAuxiliarySettlement(torbox: torbox, sourceIndex: sourceIndex,
                                                       mediaServers: mediaServers,
                                                       target: target, mediaTarget: mediaTarget,
                                                       deadline: min(request.deadline, ProcessInfo.processInfo.systemUptime + NextEpisodePreparationBudget.addonFetchBudget),
                                                       isCurrent: admitted)
        guard admitted() else { return nil }
        var groups = await rawGroups
        guard admitted() else { return nil }
        groups = TorBoxSearchSource.merge(authorizedBy: SourceIndexIdentity.mergeAuthorization(published: torbox.publishedTarget, page: target), auxiliary.torbox, into: groups)
        groups = SourceIndexServeSource.merge(authorizedBy: SourceIndexIdentity.mergeAuthorization(published: sourceIndex.publishedTarget, page: target), auxiliary.sourceIndex, into: groups)
        groups = MediaServerSource.merge(authorizedBy: SourceIndexIdentity.mediaServerMergeAuthorization(published: mediaServers.publishedTarget, page: mediaTarget), auxiliary.mediaServers, into: groups)
        let displayGroups = iOSDisplayGroups(groups)
        if let rows = BingePickDiagnostics.chosenAddonRows(displayGroups, chosenAddon: sticky.addon,
                                                           desiredAudio: choice.audioLanguage,
                                                           debridCachedHashes: context.cachedHashes) {
            DiagnosticsLog.log("binge", "next prepare chosen rows target=\(VXProbeRedaction.identityToken(video.id)) attempt=\(request.attemptSequence) \(rows)")
        }
        let candidates = StreamRanking.rankedCandidates(displayGroups, continuity: context.continuity,
            binge: context.binge, pin: context.pin, sticky: sticky, stickyAuthoritative: false,
            preserveChosenRelease: true, desiredAudioLanguage: choice.audioLanguage, qualityFloor: choice.resolution,
            keepInstantSource: choice.keepsInstantSource, strictEpisode: true,
            providerPenalty: { ProviderHealth.penaltyActive(addonName: $0) }, debridCachedHashes: context.cachedHashes)
            .filter { !StreamRanking.continuityLanguageMismatch($0, desired: choice.audioLanguage) }
        guard !candidates.isEmpty, admitted() else { return nil }
        let episodeHint = targetSeason >= 0 && (targetEpisode ?? -1) >= 0
            ? DebridEpisode(season: targetSeason, episode: targetEpisode ?? 0) : nil
        guard let selected = await iOSResolveRankedEpisodeCandidate(candidates, episode: episodeHint,
            requireInstant: choice.keepsInstantSource, waitForLocalUsenetNode: true, deadline: request.deadline, stillCurrent: admitted), admitted() else { return nil }
        let (best, url, ref) = (selected.stream, selected.url, selected.ref)
        let rawTorrent = ref == nil && best.url == nil
        var lease: PreparedTorrentEngineLease?
        var retainLease = false
        defer { if let lease, !retainLease { retireWarmTorrentEngine(lease, reason: "preparation did not retain winner") } }
        if rawTorrent {
            guard let prepared = await prepareWarmTorrentEngine(best, request: request) else { return nil }
            lease = prepared
            // Register cleanup BEFORE the stale fence. `prepareWarmTorrentEngine` has already retained the
            // engine by this point, so a profile/source switch here must retire it exactly once.
            guard admitted() else { return nil }
        }
        let signature = StreamRanking.signature(best)
        let dolbyVision = StreamRanking.isDolbyVision(signature)
        let remuxMode = VortXPreparedRemuxCallerPolicy.mode(avPlayerActive: request.prepareLocalAVPlayerRemux,
            mountIsOnDevice: request.prepareLocalAVPlayerRemux, rawTorrent: rawTorrent, dolbyVision: dolbyVision,
            dolbyVisionRemuxEligible: dolbyVision && PlayerEngineRouter.shouldDVRemux(url: url),
            plainRemuxEligible: !dolbyVision && PlayerEngineRouter.shouldPlainRemux(url: url))
        let snapshot = PlayerMediaRequestIdentity.warmRequest(url: url, headers: best.requestHeaders,
            range: 0...(Self.warmPrefixBytes - 1), timeout: max(1, request.deadline - ProcessInfo.processInfo.systemUptime))
        let probe: BoundedRangeWarmup.Probe?
        let warmStarted = ProcessInfo.processInfo.systemUptime
        if VortXPreparedRemuxCallerPolicy.transportWarmPath(preparedMode: remuxMode) == .prefixRange {
            let warmTarget = VXProbeRedaction.identityToken(video.id)
            let warmAttempt = request.attemptSequence
            probe = await BoundedPreloadWorkPool.valueBeforeDeadline(request.deadline) {
                () async -> BoundedRangeWarmup.Probe in
                let probe = await BoundedRangeWarmup.probe(snapshot, limit: Self.warmPrefixBytes)
                DiagnosticsLog.log("binge", "next prepare warm kind=prepare target=\(warmTarget) attempt=\(warmAttempt) \(probe.receipt.logFields)")
                return probe
            } ?? nil
        } else { probe = nil }
        let warm = try? probe?.result.get()
        let warmElapsed = ProcessInfo.processInfo.systemUptime - warmStarted
        guard admitted() else { return nil }
        let transport = rawTorrent ? nil
            : capturedTransport(probe, url: url, stream: best, request: request, kind: "prepare")
        // A raw torrent must prove it opens fast: a missing, short or slow head is not kept. The attempt fails
        // into the normal retries and the deferred cleanup retires its engine once. HTTP values are not gated.
        if rawTorrent {
            let warmedBytes = warm?.byteCount ?? 0
            let detail = "target=\(VXProbeRedaction.identityToken(video.id)) attempt=\(request.attemptSequence) bytes=\(warmedBytes) elapsedMs=\(Int((warmElapsed * 1_000).rounded()))"
            guard PreparedTorrentAdmissionPolicy.admitsWarm(rawTorrent: rawTorrent, bytes: warmedBytes, elapsed: warmElapsed) else {
                DiagnosticsLog.log("binge", "next prepare torrent warm refused \(detail)")
                return nil
            }
            DiagnosticsLog.log("binge", "next prepare torrent warm admitted \(detail)")
        }
        let playbackMeta = PlaybackMeta(libraryId: context.seriesID, videoId: video.id, type: "series",
            name: context.seriesName, poster: video.thumbnail ?? context.poster, season: video.season, episode: video.episode)
        // The deadline worker receives only this original owner-isolated callback. Its non-Sendable
        // stored function is read and invoked on MainActor, never transferred to the worker executor.
        let resumeOffset: @MainActor @Sendable (PlaybackMeta) async -> Double = { meta in
            await context.resumeOffset(meta)
        }
        let resume = await BoundedPreloadWorkPool.valueBeforeDeadline(request.deadline) { await resumeOffset(playbackMeta) } ?? 0
        guard admitted() else { return nil }
        var attachment: VortXPreparedRemuxAttachment?
        if let remuxMode {
            let owner = VortXPreparedRemuxOwnerIdentity(mediaID: playbackMeta.videoId,
                generation: request.preparedRemuxGeneration, sourceSignature: signature)
            if let handle = await AVPlayerEngineController.prepareRemuxTransport(input: url, headers: best.requestHeaders,
                mode: remuxMode, startAtSeconds: resume, ownerIdentity: owner) {
                attachment = VortXPreparedRemuxAttachment(handle: handle, ownerIdentity: owner)
                // As above, construct/register the owned attachment before checking staleness. Otherwise a
                // successful handle returned after a profile switch is silently discarded without abandon.
                guard admitted() else {
                    attachment?.abandon(reason: "iOS preparation stale after remux readiness")
                    attachment = nil
                    return nil
                }
            }
        }
        guard admitted() else { attachment?.abandon(reason: "iOS preparation cancelled after transport readiness"); return nil }
        retainLease = true
        return PlayerEpisodeStream(stream: best, url: url, meta: playbackMeta,
            title: "\(context.seriesName)  ·  S\(video.season ?? context.defaultSeason)E\(video.episodeNumber)",
            resume: resume, debridRef: ref, engineAddonBase: iOSEngineAddonBase(for: best, in: displayGroups),
            preparationRequest: request, torrentPreparationLease: lease, preparedRemux: attachment,
            supplyingAddon: BingePickDiagnostics.supplyingAddon(of: best, in: displayGroups, chosenAddon: sticky.addon),
            preparedAlternatives: StreamRanking.episodeAlternatives(displayGroups, ranked: candidates,
                selected: best), transport: transport)
    }

    private struct AuxiliarySnapshot {
        let torbox: [CoreStream]; let sourceIndex: [CoreStream]; let mediaServers: [CoreStreamSourceGroup]
    }
    private func awaitAuxiliarySettlement(torbox: TorBoxSearchSource, sourceIndex: SourceIndexServeSource,
        mediaServers: MediaServerSource, target: SourceIndexIdentity.TargetResolution,
        mediaTarget: SourceIndexIdentity.MediaServerTarget?, deadline: TimeInterval,
        isCurrent: () -> Bool) async -> AuxiliarySnapshot {
        while !Task.isCancelled && isCurrent() {
            let settled = SourceSettlementPolicy.decide(raw: .terminal, auxiliary: [
                torbox.settlementState(for: target), sourceIndex.settlementState(for: target),
                mediaServers.settlementState(for: mediaTarget)], deadlineExpired: ProcessInfo.processInfo.systemUptime >= deadline)
            if settled.isSettled { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return AuxiliarySnapshot(
            torbox: SourceIndexIdentity.mergeAuthorization(published: torbox.publishedTarget, page: target) != nil ? torbox.streams : [],
            sourceIndex: SourceIndexIdentity.mergeAuthorization(published: sourceIndex.publishedTarget, page: target) != nil ? sourceIndex.streams : [],
            mediaServers: SourceIndexIdentity.mediaServerMergeAuthorization(published: mediaServers.publishedTarget, page: mediaTarget) != nil ? mediaServers.groups : [])
    }
}
