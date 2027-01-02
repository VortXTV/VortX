package com.vortx.android.ui.viewmodel

import com.vortx.android.diagnostics.DiagnosticRedaction
import com.vortx.android.diagnostics.DiagnosticsLog
import android.content.Context
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.vortx.android.data.AuthRepository
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.StreamLoadUpdate
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.home.currentContinueWatchingPosition
import com.vortx.android.debrid.ChosenEpisodeUsenet
import com.vortx.android.debrid.ChosenEpisodeTorrent
import com.vortx.android.debrid.CloudLibraryComparison
import com.vortx.android.debrid.CountedTorrentResume
import com.vortx.android.debrid.IndexedTorBoxResume
import com.vortx.android.debrid.LibrarySourceCheck
import com.vortx.android.debrid.cloudLibraryFile
import com.vortx.android.debrid.DebridCoordinator
import com.vortx.android.debrid.DebridFileSelection
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.debrid.ProviderRenewal
import com.vortx.android.debrid.DebridService
import com.vortx.android.debrid.TorrentCacheOrder
import com.vortx.android.debrid.TorrentRoutePlan
import com.vortx.android.debrid.TorrentProbeBatch
import com.vortx.android.debrid.permitsDebrid
import com.vortx.android.debrid.TorrentRoutePreference
import com.vortx.android.debrid.providerPlayIsCurrent
import com.vortx.android.debrid.torrentRouteHash
import com.vortx.android.debrid.TorBoxWaitShownOnRow
import com.vortx.android.debrid.captureProviderGesture
import com.vortx.android.debrid.withProviderPlay
import com.vortx.android.catalog.DetailMetaRecoveryPolicy
import com.vortx.android.catalog.FilmWatchOrders
import com.vortx.android.downloads.DownloadDiscovery
import com.vortx.android.downloads.DownloadManager
import com.vortx.android.downloads.DownloadStore
import com.vortx.android.downloads.RecoveryOffer
import com.vortx.android.downloads.PeerDownload
import com.vortx.android.engine.PeerDownloadOffer
import com.vortx.android.engine.peerAdmission
import com.vortx.android.downloads.ServerDownloadOffer
import com.vortx.android.downloads.ServerDownloads
import com.vortx.android.downloads.DownloadedSeasonBoundaryRefreshFence
import com.vortx.android.downloads.refreshDownloadedSeasonBoundaries
import com.vortx.android.engine.AutomaticAccess
import com.vortx.android.engine.EpisodeDeliveries
import com.vortx.android.engine.FailedReleaseRows
import com.vortx.android.engine.ManualEpisodeTarget
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.engine.NativeSourceSelection
import com.vortx.android.engine.serverEpisode
import com.vortx.android.engine.TvSeriesPlan
import com.vortx.android.engine.WatchedRelease
import com.vortx.android.engine.EpisodePlaybackAccess
import com.vortx.android.engine.automaticEpisode
import com.vortx.android.engine.automaticSuccessor
import com.vortx.android.engine.matchesDirectEpisode
import com.vortx.android.ui.episodes.EpisodeAdvance
import com.vortx.android.engine.SourceDecisions
import com.vortx.android.engine.SourceListModel
import com.vortx.android.engine.SourceListState
import com.vortx.android.engine.SourceFailure
import com.vortx.android.engine.SourceLookupFailed
import com.vortx.android.engine.keepSourceDecorations
import com.vortx.android.ui.components.SourceRetryStage
import com.vortx.android.engine.VortxRankingShadow
import com.vortx.android.engine.PlayerSourceOrder
import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.BingeCandidates
import com.vortx.android.engine.withBingeTransport
import com.vortx.android.player.BadSourceAutoRetrySetting
import com.vortx.android.player.BingeQualityAdmission
import com.vortx.android.integrations.buildMediaRef
import com.vortx.android.skip.skipIdentity
import com.vortx.android.library.WatchlistStore
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.mediaserver.MediaServerLookup
import com.vortx.android.model.AuthState
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaRef
import com.vortx.android.engine.SourceTitleMatch
import com.vortx.android.model.MediaType
import com.vortx.android.home.ReleaseIndicators
import com.vortx.android.home.releasePlaybackKey
import com.vortx.android.notifications.EpisodeNotificationOwner
import com.vortx.android.notifications.NewEpisodeNotifications
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.LanguagePriority
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.model.PreferredEpisode
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.party.PartyRecommendation
import com.vortx.android.party.partyDirectMedia
import com.vortx.android.party.partySelection
import com.vortx.android.party.partyUniqueMatch
import com.vortx.android.model.TrackPreferences
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.person.TMDBPersonClient
import com.vortx.android.player.NextEpisodePreloadPolicy
import com.vortx.android.player.PlaybackBehaviorSettings
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.isPrivateDirectSource
import com.vortx.android.player.PlayerLoadDiagnostics
import com.vortx.android.player.PlayerProgressSnapshot
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.player.PlayerSourceMenu
import com.vortx.android.player.PlayerSourceSwitchCommitGate
import com.vortx.android.player.PlaybackAudioIntent
import com.vortx.android.player.playbackAudioLanguage
import com.vortx.android.player.PlayerSourceSwitchResolution
import com.vortx.android.player.warm.EpisodeRedirectConflicts
import com.vortx.android.player.warm.episodeFileClaim
import com.vortx.android.player.warm.NextVideoPlayback
import com.vortx.android.player.warm.PreparedTransportPolicy
import com.vortx.android.player.warm.SourceWarmer
import com.vortx.android.singularity.SourceIndexClient
import com.vortx.android.singularity.SourceIndexServeSource
import com.vortx.android.trailer.ManualTrailerOffer
import com.vortx.android.trailer.TrailerCoordinator
import com.vortx.android.trailer.catalogueTrailerId
import com.vortx.android.trailer.ManualTrailerAccess
import com.vortx.android.trailer.manualTrailerAccess
import com.vortx.android.trailer.bindTrailerOffer
import com.vortx.android.trailer.sameTrailerChoice
import com.vortx.android.usenet.UsenetPlayedLatch
import com.vortx.android.usenet.UsenetReleaseMemory
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.preshow.PreshowTarget
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.episodes.EpisodeChoiceSnapshot
import com.vortx.android.ui.episodes.shuffleExclusionsOrNull
import com.vortx.android.ui.episodes.episodeBookChanges
import com.vortx.android.ui.randompick.EpisodeShuffleOptions
import com.vortx.android.ui.randompick.RandomEpisodeAccess
import com.vortx.android.ui.randompick.RandomEpisodePickModel
import com.vortx.android.ui.randompick.RandomEpisodePlaybackLease
import com.vortx.android.sources.ResolvedPin
import com.vortx.android.sources.CanonicalContentIdentity
import com.vortx.android.sources.ProviderHealth
import com.vortx.android.sources.SourceObservationOwner
import com.vortx.android.sources.SourceObservations
import com.vortx.android.sources.SeriesSourceSticky
import com.vortx.android.sources.SourcePinOrigin
import com.vortx.android.sources.SourceRequestFence
import com.vortx.android.sources.ShortlistPick
import com.vortx.android.sources.SourceObservation
import com.vortx.android.sources.SourceSettingsRevision
import com.vortx.android.sources.TrackViewer
import com.vortx.android.sources.AnimeReleaseAccess
import com.vortx.android.sources.animeReleaseTarget
import com.vortx.android.sources.animeViewerKey
import com.vortx.android.sources.retainIndexedTorrentEvidence
import com.vortx.android.sources.SourcePinContext
import com.vortx.android.sources.SourcePinScope
import com.vortx.android.sources.SourcePinStore
import com.vortx.android.sources.SourcePreferencesStore
import com.vortx.android.torbox.TorBoxSearchSource
import com.vortx.android.communityjs.CommunityJsProviderSource
import com.vortx.android.ui.UiState
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import java.time.Instant

private data class RandomEpisodePlayTarget(
    val access: RandomEpisodeAccess,
    val detail: MetaDetail,
    val episode: Episode,
    val providerGesture: () -> Boolean,
    val admission: (MetaDetail) -> Boolean,
)

internal data class EpisodeSwitchRollbackTarget(val episodeId: String?, val season: Int?)

/** Rollback is anchored to mounted playback, not an unaccepted predecessor's provisional selection. */
internal fun episodeSwitchRollbackTarget(
    acceptedEpisodeId: String?,
    selectedEpisodeId: String?,
    selectedSeason: Int?,
    videos: List<Episode>,
): EpisodeSwitchRollbackTarget = if (acceptedEpisodeId != null) {
    EpisodeSwitchRollbackTarget(acceptedEpisodeId, videos.firstOrNull { it.id == acceptedEpisodeId }?.season)
} else {
    EpisodeSwitchRollbackTarget(selectedEpisodeId, selectedSeason)
}

internal data class EpisodeSwitchSelectionLease(
    val request: SourceRequestFence.Token,
    val targetEpisodeId: String,
    val previousEpisodeId: String?,
    val previousSeason: Int?,
    private val restoreAcceptedMetadata: () -> Unit = {},
) {
    fun rollbackIfOwned(
        currentRequest: SourceRequestFence.Token?,
        selectedEpisodeId: String?,
        restore: (episodeId: String?, season: Int?) -> Unit,
    ): Boolean {
        if (currentRequest != request || selectedEpisodeId != targetEpisodeId) return false
        // commitAccepted can run before host publication fails. Restore its metadata only while this
        // exact request still owns selection; an older completion must never revert a newer acceptance.
        restoreAcceptedMetadata()
        restore(previousEpisodeId, previousSeason)
        return true
    }
}

/**
 * Immutable identity of a detail next-episode source warm-up.  The source itself is not enough to publish:
 * a cancelled repository call may still complete normally after a profile, source target, or detail owner
 * changes.  Every captured field must still match before this lease can be cached or consumed.
 */
internal data class WarmNextSourceLease(
    val episodeId: String,
    val source: StreamSource,
    val profileId: String,
    val owner: ContinueWatchingOwner,
    val sourceRequest: SourceRequestFence.Token?,
    val prewarmGeneration: Long,
)

internal fun acceptsWarmNextSourceLease(
    lease: WarmNextSourceLease,
    targetEpisodeId: String,
    currentProfileId: String,
    currentOwner: ContinueWatchingOwner,
    currentSourceRequest: SourceRequestFence.Token?,
    currentPrewarmGeneration: Long,
): Boolean = lease.episodeId == targetEpisodeId &&
    lease.profileId == currentProfileId &&
    lease.owner == currentOwner &&
    lease.sourceRequest === currentSourceRequest &&
    lease.prewarmGeneration == currentPrewarmGeneration

/** Bounds the fail-soft external-id mapping before a non-IMDb detail becomes terminally unavailable. */
internal suspend fun <T> boundedDetailRecoveryLookup(
    timeoutMs: Long,
    lookup: suspend () -> T?,
): T? = withTimeoutOrNull(timeoutMs) { lookup() }

internal suspend fun <T> withEpisodeSwitchCancellationRollback(
    rollbackIfOwned: () -> Unit,
    block: suspend () -> T,
): T = try {
    block()
} catch (cancelled: CancellationException) {
    rollbackIfOwned()
    throw cancelled
}

data class EpisodeBrowseAnchor(val videoId: String, val revision: Long, val showSources: Boolean = false)

/** A revoked provider request can cancel its own operation while the player host is still current. */
internal suspend fun <T : Any> resolveOrRetireOnChildCancel(retire: () -> Unit, resolve: suspend () -> T): T? =
    try { resolve() } catch (cancelled: CancellationException) {
        currentCoroutineContext().ensureActive()
        retire()
        null
    }

/** The player takes ownership via clearPlayback. A retired VM still owns only an unconsumed Ready. */
internal fun MutableStateFlow<Playback>.discardUntransferredReady() {
    val ready = value as? Playback.Ready ?: return
    if (compareAndSet(ready, Playback.Idle)) runCatching { ready.playable.playbackLease?.close() }
}

/**
 * A detail mutation belongs to the profile and canonical meta target visible when the viewer tapped.
 * Rebuilding the screen advances [generation], so an old asynchronous completion cannot repaint the
 * newly selected profile.
 */
internal class DetailMutationFence {
    class Lease internal constructor(
        val generation: Long,
        val profileId: String,
        val type: MediaType,
        val id: String,
    )

    private var generation = 0L

    fun begin(detail: MetaDetail, profileId: String): Lease = Lease(generation, profileId, detail.type, detail.id)

    fun invalidate() {
        generation += 1
    }

    fun accepts(lease: Lease): Boolean = lease.generation == generation

    fun canPublish(lease: Lease, currentProfileId: String, current: MetaDetail?): Boolean =
        accepts(lease) &&
            lease.profileId == currentProfileId &&
            current?.type == lease.type &&
            current.id == lease.id
}

/**
 * Owns the permission for a detail-page playback resolver to publish. Coroutine cancellation is
 * cooperative, so invalidating a source target must revoke publication *before* its source fence
 * advances: a resolver which happens to return in that small window is still stale.
 */
internal class PlaybackResolveFence {
    class Lease internal constructor(
        val sourceRequest: SourceRequestFence.Token,
        val attemptGeneration: Long,
        val admission: () -> Boolean,
    ) {
        var repeatSelection: (() -> Boolean)? = null

        /** Ready no longer owns the resolver slot; retain its exact source and action witness. */
        fun readyAdmission(
            sourceIsCurrent: (SourceRequestFence.Token) -> Boolean,
            routeIsCurrent: () -> Boolean,
        ): () -> Boolean = { routeIsCurrent() && admission() && sourceIsCurrent(sourceRequest) }
    }

    var attemptGeneration = 0L
        private set
    @Volatile private var activeLease: Lease? = null
        set(value) {
            field = value
            if (manualUsenet.value !== value) manualUsenet.value = null
        }

    // A Stop button belongs to one manual Watch, even across two taps on the same source.
    private val manualUsenet = MutableStateFlow<Lease?>(null)
    val usenetWait = manualUsenet.asStateFlow()

    fun allowStop(lease: Lease) {
        if (activeLease === lease) manualUsenet.value = lease
    }

    fun stopWaiting(lease: Lease, stop: () -> Unit): Boolean =
        manualUsenet.value === lease && retireIfOwned(lease, stop)

    fun begin(request: SourceRequestFence.Token, admission: () -> Boolean = { true }): Lease =
        Lease(request, ++attemptGeneration, admission).also { activeLease = it }

    // A single Continue action may try several rows. A failed candidate is
    // not the end of the action, and Ready is rechecked by the screen.
    private var continueRows: Pair<SourceRequestFence.Token, Job>? = null

    fun holdContinueRows(request: SourceRequestFence.Token, resolving: Job) {
        // Do not retain the coroutine's result (including the playable URL).
        val finished = Job()
        resolving.invokeOnCompletion { finished.complete() }
        continueRows = request to finished
    }

    suspend fun awaitContinueHandoff(request: SourceRequestFence.Token, playback: StateFlow<Playback>) {
        val held = continueRows?.takeIf { it.first === request } ?: return
        held.second.join()
        if (continueRows === held) playback.first { it !is Playback.Ready }
    }

    // Network callbacks must not evaluate a screen or catalogue admission on the I/O dispatcher.
    fun ownsAttempt(lease: Lease): Boolean = activeLease === lease

    fun accepts(lease: Lease): Boolean = ownsAttempt(lease) && runCatching(lease.admission).getOrDefault(false)

    /** Revokes the active attempt only when it belongs to the target about to be invalidated. */
    fun invalidateForSourceRequest(request: SourceRequestFence.Token): Boolean {
        if (activeLease?.sourceRequest != request) return false
        activeLease = null
        return true
    }

    fun finish(lease: Lease) {
        if (activeLease == lease) activeLease = null
    }

    /** A rejected old result cannot clear a newer attempt, even on the same source token. */
    fun retireIfOwned(lease: Lease, onRetired: () -> Unit): Boolean {
        if (activeLease !== lease) return false
        activeLease = null
        onRetired()
        return true
    }
}

internal fun MetaDetail.episodeForResolve(selectedEpisodeId: String?): Episode? =
    videos.firstOrNull { it.id == selectedEpisodeId }

internal fun MetaDetail.acceptsEpisodeChoice(current: MetaDetail?, episode: Episode): Boolean =
    current === this && type == MediaType.SERIES && videos.isEmpty() &&
        supplementalEpisodes.singleOrNull { it.id == episode.id } == episode

internal fun Episode.debridEpisodeForResolve(): DebridResolver.Episode? {
    if (season < 0 || episode <= 0) return null
    return DebridResolver.Episode(season, episode)
}

// A refresh can replace the visible rows before the collector runs. Only the newest
// pending notification can match those rows. Never replay it to a later Watch request.
internal fun directMovieReplies() =
    MutableSharedFlow<Pair<SourceRequestFence.Token, UiState<List<StreamGroup>>>>(
        extraBufferCapacity = 1,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )

/** Only a complete, ordinary direct-link list can wake an already queued movie before the next draw. */
internal fun StreamLoadUpdate.isDirectMovieReply(poolActive: (String) -> Boolean): Boolean {
    if (!selectionReady || timedOut || selectionOnly || loaded != total || total <= 0 || sourcePublicationId == null) return false
    val group = groups.singleOrNull() ?: return false
    // The repository can still append a pool match after ordinary add-on work is complete.
    if (group.base == SourceIndexClient.GROUP_ID || group.streams.isEmpty() || poolActive(sourcePublicationId)) return false
    return group.streams.all { row ->
        !row.isMediaServer && !row.communityJsTransport && !row.isTorrent && row.infoHash == null &&
            row.archive == null && row.ytId == null && row.externalUrl == null &&
            row.nzbUrl == null && row.nzbUrls.isEmpty() && row.usenetServers.isEmpty() && row.usenetKnownHash == null &&
            row.url?.let { it.startsWith("https://") || it.startsWith("http://") } == true
    }
}

/** The eventual batch still checks visible rows and each installation's live permissions. */
internal fun hasTorrentProbeCandidate(groups: List<StreamGroup>, torBox: List<StreamSource>): Boolean =
    groups.any { group -> group.streams.any { it.torrentRouteHash() != null } } ||
        torBox.any { it.torrentRouteHash() != null }

internal data class DebridCacheEvidence(
    val owner: DebridOwnerToken,
    val credentialRevision: Long,
    val torrentServices: Map<String, DebridService>,
    val usenetUrls: Set<String>,
    val competing: Map<String, Set<DebridService>> = emptyMap(),
    val request: SourceRequestFence.Token? = null,
    val eventRevision: Long = -1,
    val playbackOwner: com.vortx.android.player.PlaybackOwnerToken? = null,
) {
    override fun toString(): String = "DebridCacheEvidence(<transient>)"
    val hashes: Set<String> get() = torrentServices.keys
}

/** Use only a verified, single video in a confirmed transfer. A pack hit alone proves no file. */
private object SourceCacheObservation {
    private val hashPattern = Regex("[0-9A-Fa-f]{40}")

    fun rows(groups: List<StreamGroup>, hits: Map<String, DebridCoordinator.CacheHit>,
             episode: DebridResolver.Episode?): List<Pair<String, Int>>? {
        var remaining = 4096
        val rows = ArrayList<Pair<String, Int>>()
        for (group in groups) {
            if (group.streams.size > remaining) return null
            remaining -= group.streams.size
            for (row in group.streams) {
                if (!row.isTorrent || row.url != null || row.fileIdx != null || row.isYouTubeTrailer) continue
                val hash = row.infoHash?.takeIf { it.length == 40 && hashPattern.matches(it) }?.lowercase() ?: continue
                val hit = hits[hash]?.takeIf { it.service == DebridService.TOR_BOX } ?: continue
                val file = hit.files.singleOrNull() ?: continue
                if (file.id < 0 || file.size <= 0 || file.name.length > 1024 || file.shortName.length > 1024 ||
                    !file.isVideo || DebridFileSelection.pick(hit.files, episode, null, requireEpisodeMatch = true) == null) continue
                val height = StreamRanking.knownResolution(file.shortName.ifEmpty { file.name }) ?: 0
                rows.add(hash to if (height == 4000) 2160 else height)
            }
        }
        return rows
    }
}

internal fun torrentServicesFromCacheHits(
    hits: Map<String, DebridCoordinator.CacheHit>,
): Map<String, DebridService> =
    hits.entries.associate { (hash, hit) -> hash.trim().lowercase() to hit.service }

// A cold Up Next lookup can outlive a background cache probe. Only that
// selected hash may ignore a new observation, and only while the route agrees.
internal fun DebridCacheEvidence?.routeStillCurrent(
    latest: DebridCacheEvidence?, heldHash: String?, owner: DebridOwnerToken, revision: Long, event: Long,
    request: SourceRequestFence.Token, epoch: com.vortx.android.player.PlaybackOwnerToken,
): Boolean {
    if (latest === this) return true
    if (heldHash == null || latest == null || revision < 0) return false
    fun matches(observation: DebridCacheEvidence) = observation.owner == owner &&
        observation.credentialRevision == revision && observation.eventRevision == event &&
        observation.request === request && observation.playbackOwner === epoch
    return matches(latest) && (this == null || matches(this)) &&
        latest.competing[heldHash].orEmpty() == this?.competing?.get(heldHash).orEmpty()
}

internal fun DebridCacheEvidence?.forOwner(
    owner: DebridOwnerToken?,
    credentialRevision: Long,
): DebridCacheEvidence? =
    this?.takeIf {
        owner != null && it.owner == owner && it.credentialRevision == credentialRevision
    }

internal fun currentAssembledBest(
    state: com.vortx.android.engine.SourceListState,
    request: SourceRequestFence.Token?,
): StreamSource? = state.best.takeIf {
    request != null &&
        state.requestGeneration == request.generation &&
        state.streamId == request.targetId
}

/** The remembered row has transport evidence but no historical configured-instance identity. */
internal fun matchingRememberedEpisodeSource(groups: List<StreamGroup>, saved: StreamSource): StreamSource? {
    if (saved.url.isNullOrBlank() && saved.infoHash.isNullOrBlank() && saved.nzbUrl.isNullOrBlank()) return null
    val group = groups.singleOrNull { it.addon == saved.addon || it.streams.any { row -> row.addon == saved.addon } }
        ?: return null
    if (group.base.isBlank() || groups.count { it.sourceInstanceId == group.sourceInstanceId } != 1) return null
    return group.streams.singleOrNull {
        it.id == saved.id && it.addon == saved.addon && it.url == saved.url && it.infoHash == saved.infoHash &&
            it.fileIdx == saved.fileIdx && it.nzbUrl == saved.nzbUrl && it.usenetKnownHash == saved.usenetKnownHash &&
            it.fileMustInclude == saved.fileMustInclude && it.isTorrent == saved.isTorrent
    }
}

/** This hint is for an admitted saved file or a proven successor from the same team only.
 * An unrelated row still follows the ordinary player language check. */
internal fun continueWatchingAudioIntent(
    sameFile: Boolean, watchedTeam: Boolean, dialogue: String?, prefs: com.vortx.android.sources.SourcePrefsSnapshot,
): PlaybackAudioIntent? {
    if ((!sameFile && !watchedTeam) || prefs.preferredAudioOnly) return null
    val wanted = playbackAudioLanguage(dialogue) ?: prefs.audioLanguages.firstNotNullOfOrNull(::playbackAudioLanguage)
    return PlaybackAudioIntent(wanted, PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true, allowOtherMain = true)
}

/** A fallback track never becomes the next episode's preference. An explicit track choice
 * changes the active language and supersedes the inherited one. */
internal fun AutomaticAccess.dialogueForRecord(current: AutomaticAccess, video: Playable, heard: String?): String? {
    if (!sameOwner(current)) return null
    return carriedLanguage(current, video) ?: playbackAudioLanguage(heard)?.takeIf { it == current.language }
}

/** Resolve in the complete response before intersecting with the currently admitted rows.
 * A filter must never break a tie between two releases or two configured installations. */
internal fun currentRememberedSource(
    groups: List<StreamGroup>, saved: LastStreamStore.Record,
    profile: String? = null, raw: List<StreamGroup> = groups, allowFreshMember: Boolean = true,
): StreamSource? {
    val addon = saved.source.addon.takeIf { it.isNotBlank() } ?: return null
    val group = if (saved.installation != null) {
        if (profile == null) return null
        raw.singleOrNull { LastStreamStore.installationKey(it, profile) == saved.installation }
    } else {
        // Older records carry no installation witness. Allow only their exact transport digest.
        raw.singleOrNull { it.addon == addon || it.streams.any { row -> row.addon == addon } }
    } ?: return null
    if (group.base.isBlank() || raw.count { it.sourceInstanceId == group.sourceInstanceId } != 1) return null
    val matches = group.streams.filter { it.addon == addon && saved.sameFile(it) }
    // A provider may publish an expired address alongside its replacement. Never
    // break an ambiguous choice by letting a filter hide a conflicting publication.
    val current = matches.filter { it.currentContinueLink() }
    // File-specific groups are already bound to one exact release. Do not
    // use presentation-only evidence to break a tie between its live links.
    val relistedEpisode = saved.episodeMember != null && current.any { row ->
        row.isUsenet || !WatchedRelease.fileSpecificGroup(saved.source) &&
            (current.size > 1 || group.streams.any { it !== row && it.url != null && it.url == row.url })
    }
    if (allowFreshMember && (saved.movieMember != null || relistedEpisode ||
            current.isEmpty() && (saved.directEpisodeFile || saved.episodeMember != null || saved.hasMovieEvidence))) {
        val shown = groups.singleOrNull { it.base == group.base && it.pinOrigin == group.pinOrigin }
        val member = currentPresentedMember(group, shown, raw, saved, current)
        return member
    }
    val match = matches.singleOrNull() ?: current.firstOrNull() ?: return null
    if (saved.installation != null && (match.sourceInstallation == null || match.nativePlaybackToken.isNullOrBlank()))
        return null
    val shown = groups.singleOrNull { it.base == group.base && it.pinOrigin == group.pinOrigin }?.streams ?: return null
    val link = match.url
    if (!saved.directEpisodeFile || link == null)
        return shown.singleOrNull { it == match && current.size <= 1 }
    // A playback token cannot identify two addresses, even if one address is expired.
    if (!match.isFeatureCandidate || match.liveEvidence || current.any { it.url != link } ||
        raw.any { owner -> owner.streams.any { row ->
            owner !== group && row.url == link &&
                (row.sourceInstallation == null || row.sourceInstallation === match.sourceInstallation) ||
                row.nativePlaybackToken == match.nativePlaybackToken && (owner !== group || row.url != link)
        } })
        return null
    val copies = group.streams.filter { it.url == link }
    if (copies.size == 1) return shown.singleOrNull { it == match }
    // Only equivalent, fully visible copies from this installation count once. Keep
    // every transport flag, file selector, header, service and release check intact.
    if (copies.size != matches.count { it.url == link } || copies.any { !LastStreamStore.sameEpisodeCopy(match, it) } ||
        copies.toSet() != shown.filter { it.url == link }.toSet()) return null
    return shown.firstOrNull { it == match }
}

/** A changed label gets no say in choosing a new release. Use the complete
 * installation first, then recheck the admitted rows and the playback token. */
private fun currentPresentedMember(
    group: StreamGroup, shown: StreamGroup?, raw: List<StreamGroup>, saved: LastStreamStore.Record,
    exact: List<StreamSource>,
): StreamSource? {
    if (shown == null || saved.installation == null) return null
    val before = StreamRanking.episodeSizeBytes(saved.source)
    val candidates = group.streams.filter { row ->
        row.currentContinueLink() && (if (saved.hasMovieEvidence) saved.sameMovieMember(row, onPress = true)
            else saved.samePresentedMember(row))
    }
    // An omitted container cannot break a tie between two explicit video formats.
    if (!saved.hasMovieEvidence && saved.episodeContainer == null &&
        candidates.mapNotNull(LastStreamStore::episodeContainerFor).distinct().size > 1) return null
    val eligible = if (exact.isEmpty()) candidates else candidates.filter { it in exact }
    val match = eligible.minWithOrNull(WatchedRelease.memberOrder<StreamSource>(unavailable = { WatchedRelease.cacheRank(it) > 0 })
        .thenBy { saved.hasMovieEvidence && !saved.sameMovieAddress(it) }
        .thenBy { saved.hasMovieEvidence && (it.title != saved.source.title || it.description != saved.source.description) }
        .thenBy { row ->
        val bytes = StreamRanking.episodeSizeBytes(row)
        if (before == null || bytes == null) Long.MAX_VALUE else kotlin.math.abs(before - bytes)
    }) ?: return null
    fun sameAddress(row: StreamSource) = if (match.isUsenet) row.usenetUrls.any { it in match.usenetUrls }
        else match.url == row.url
    if (raw.any { owner -> owner.streams.any { row ->
        val address = sameAddress(row)
        // Another installation may list this address. Only the saved one
        // can supply the playback token and current viewer's grant.
        address && owner !== group && (row.sourceInstallation === match.sourceInstallation ||
            !saved.hasMovieEvidence && row.sourceInstallation == null) ||
            row.nativePlaybackToken == match.nativePlaybackToken && (!address || !saved.hasMovieEvidence && owner !== group)
    } }) return null
    val copies = group.streams.filter(::sameAddress)
    // A duplicate is not another grant. Only coalesce the same proven
    // file, never a conflicting member hidden under the same address.
    for (copy in copies) {
        if (copy === match) continue
        if (copy.sourceInstallation !== match.sourceInstallation || copy.nativePlaybackToken.isNullOrBlank()) return null
        if (saved.hasMovieEvidence) {
            if (copy !in candidates && (copy.nativePlaybackToken == match.nativePlaybackToken ||
                    !saved.duplicateMovieDisplay(copy))) return null
        } else if (copy.nativePlaybackToken == match.nativePlaybackToken) {
            if (!LastStreamStore.sameEpisodeCopy(match, copy)) return null
        } else if (!saved.samePresentedMember(copy, duplicateBadge = true)) return null
    }
    if (copies.toSet() != shown.streams.filter(::sameAddress).toSet()) return null
    return shown.streams.firstOrNull { it == match }
}

/** A complete response with no live match can be refreshed once. A live row hidden by
 * the viewer's filters or a duplicate installation must never become an auto-pick. */
internal fun missingDirectRelease(saved: LastStreamStore.Record, profile: String, raw: List<StreamGroup>): Boolean {
    if (saved.fileKey == null || saved.installation == null || saved.source.isTorrent ||
        saved.source.infoHash != null || saved.debridService != null) return false
    val installed = raw.filter { LastStreamStore.installationKey(it, profile) == saved.installation }
    return installed.size <= 1 && installed.firstOrNull()?.streams.orEmpty().none {
        it.addon == saved.source.addon && it.currentContinueLink() &&
            (saved.sameFile(it) || saved.hasMovieEvidence && saved.sameMovieMember(it, onPress = true))
    }
}

internal fun LastStreamStore.Record.movieAlternates(
    failed: StreamSource, raw: List<StreamGroup>, visible: List<StreamGroup>, installed: StreamGroup,
    heard: String?, title: String, prefs: com.vortx.android.sources.SourcePrefsSnapshot, blocked: (StreamSource) -> Boolean,
): List<StreamSource> {
    if (!hasMovieEvidence || movieMember == null || !matches(failed) || !installed.base.startsWith("https://") ||
        failed.sourceInstallation == null) return emptyList()
    val watched = failed.videoSize
    val shown = StreamRanking.applyUserFilters(visible, prefs)
        .singleOrNull { it.base == installed.base && it.pinOrigin == installed.pinOrigin }?.streams?.toSet() ?: return emptyList()
    val rows = raw.flatMap { it.streams }
    val urls = rows.groupingBy { it.url }.eachCount()
    val tokens = rows.groupingBy { it.nativePlaybackToken }.eachCount()
    return installed.streams.mapNotNull { row ->
        if (row !in shown || row.sourceInstallation !== failed.sourceInstallation || row.url == failed.url ||
            row.nativePlaybackToken == failed.nativePlaybackToken || urls[row.url] != 1 ||
            tokens[row.nativePlaybackToken] != 1) return@mapNotNull null
        val copy = playingMovieRank(failed, row, title, prefs.isKids) ?: return@mapNotNull null
        if (prefs.isKids && !WatchedRelease.samePickedTeam(failed, row)) return@mapNotNull null
        val voice = WatchedRelease.upNextAudioRank(row, heard, title, prefs)?.takeIf { it < 2 } ?: return@mapNotNull null
        if (blocked(row)) return@mapNotNull null
        Triple(row, copy, voice)
    }.sortedWith(compareBy({ it.second }, { WatchedRelease.copyDistance(it.first.videoSize, watched) }, { it.third }))
        .map { it.first }
}

/** Evidence for an already mounted file, never permission to replay its old delivery. */
internal class DirectRepairOrigin(val installation: String, val hint: LastStreamStore.Record?)

internal fun SourceIndexPublicationBridge.repairOrigin(
    request: SourceRequestFence.Token, failed: StreamSource,
    identify: (List<StreamGroup>) -> LastStreamStore.Record?,
): DirectRepairOrigin? {
    val prior = currentGroups(request) ?: return null
    val hint = identify(prior)
    val profile = request.profileId
    val installation = hint?.installation ?: run {
        if (!permitsResume(request, publicationId(request), prior, failed) ||
            prior.sumOf { group -> group.streams.count {
                it.nativePlaybackToken == failed.nativePlaybackToken || it.url == failed.url
            } } != 1) return null
        val group = prior.singleOrNull { failed in it.streams } ?: return null
        LastStreamStore.installationKey(group, profile) ?: return null
    }
    if (prior.count { LastStreamStore.installationKey(it, profile) == installation } != 1) return null
    return DirectRepairOrigin(installation, hint)
}

internal fun mayRelistPlayingFile(
    before: NativeSourceSelection?, after: NativeSourceSelection?, settingsChanged: Boolean,
    repeated: Boolean, presented: Boolean,
) = !repeated && presented && before?.sameViewer(after) == true && (settingsChanged || !before.sameSource(after))

/** A failed refresh leaves the native publication intact. Only the file actually presented
 * on this mount can have its existing delivery tried again, and only while still admitted. */
internal suspend fun refreshPlayingListing(
    failed: StreamSource, retains: () -> Boolean, read: suspend () -> NativeCatalogRepository.SourceRetryResult?,
): Pair<NativeCatalogRepository.SourceRetryResult?, StreamSource?> {
    val reply = withTimeoutOrNull(NextEpisodePreloadPolicy.WANTED_ADDON_ATTEMPT_TIMEOUT_MS) { read() }
    val retry = failed.takeIf { reply == null && it.currentContinueLink() && retains() }
    return reply to retry
}

internal fun renewedDirectSource(
    saved: LastStreamStore.Record, previous: StreamSource, profile: String,
    visible: List<StreamGroup>, raw: List<StreamGroup>,
): StreamSource? {
    if (saved.fileKey == null || saved.installation == null || !saved.matches(previous)) return null
    return currentRememberedSource(visible, saved, profile, raw, allowFreshMember = false)?.takeIf {
        // Stable addresses can get a new upstream delivery. Require the fresh listing's token.
        it.sourceInstallation === previous.sourceInstallation && it.url != null &&
            it.nativePlaybackToken != previous.nativePlaybackToken && it.currentContinueLink() &&
            it.requestHeaders.isEmpty() && !it.liveEvidence && !it.isTorrent && it.infoHash == null
    }
}

internal fun StreamLoadUpdate.confirmsContinueReply(episode: Episode?, row: StreamSource): Boolean {
    val installation = row.sourceInstallation ?: return false
    if (timedOut || selectionOnly || manualMovieRowsOnly || sourcePublicationId == null ||
        row.nativePlaybackToken.isNullOrBlank() || row.liveEvidence || row.requestHeaders.isNotEmpty() ||
        row.isMediaServer || row.vortxProvider != null || !SourceWarmer.canStageLocally(row) ||
        !row.currentContinueLink()) return false
    if (episode == null) {
        if (installation !in settledMovieSources) return false
    } else {
        val confirmed = settledEpisodeSources[installation] ?: return false
        if (confirmed.id != episode.id || confirmed.season != episode.season ||
            confirmed.episode != episode.episode || !confirmed.mayAutoAdvance()) return false
    }
    return groups.singleOrNull { group -> group.streams.any { it.nativePlaybackToken == row.nativePlaybackToken } }
        ?.streams?.singleOrNull { it.nativePlaybackToken == row.nativePlaybackToken }?.sourceInstallation === installation
}

/** A completed provider can repair its own direct playback, never a rival's. */
internal fun StreamLoadUpdate.confirmsRepair(
    episode: Episode?, failed: StreamSource, key: String, profile: String,
): Boolean {
    val origin = failed.sourceInstallation ?: return false
    val group = groups.singleOrNull { LastStreamStore.installationKey(it, profile) == key } ?: return false
    val row = group.streams.firstOrNull { it.sourceInstallation === origin && it.url != null &&
        it.nativePlaybackToken != failed.nativePlaybackToken && it.addon == failed.addon && SourceWarmer.canStageLocally(it) } ?: return false
    return confirmsContinueReply(episode, row)
}

// The press can precede metadata and provider discovery. Keep the same request
// running past the ordinary deadline only when its actual list has one add-on.
private suspend fun <T : Any> withPublicationDeadline(
    watched: Boolean, soleProvider: (() -> Boolean)?, read: suspend () -> T?,
): T? = withTimeoutOrNull(
    if (watched || soleProvider != null) EpisodeResolutionBudget.OUTER_MS - NextEpisodePreloadPolicy.WANTED_ADDON_RESOLUTION_RESERVE_MS
    else EpisodeResolutionBudget.SOURCE_MS,
) {
    if (watched || soleProvider == null) return@withTimeoutOrNull read()
    val pending = async { read() }
    val early = withTimeoutOrNull(EpisodeResolutionBudget.SOURCE_MS) { pending.await() }
    if (early != null) early
    else if (soleProvider()) pending.await()
    else { pending.cancel(); null }
}

/** First paint and Smart Source readiness can precede a slow matching or duplicate add-on.
 * Bind once, including a press before metadata loads, and share one deadline with list assembly. */
internal suspend fun <T : Any> awaitRememberedPublication(
    requestAtPress: SourceRequestFence.Token?,
    requests: StateFlow<EpisodeSourceSettlement>,
    completed: StateFlow<SourceRequestFence.Token?>,
    owns: (SourceRequestFence.Token) -> Boolean,
    earlyPublication: StateFlow<T>? = null,
    mayStartEarly: (SourceRequestFence.Token, T) -> Boolean = { _, _ -> false },
    mayUseAvailable: ((SourceRequestFence.Token, T) -> Boolean)? = null,
    contributorChanges: Flow<Unit> = kotlinx.coroutines.flow.flowOf(Unit),
    waitForWatched: Boolean = false,
    soleProvider: (() -> Boolean)? = null,
    assemble: suspend (SourceRequestFence.Token) -> T?,
): Pair<SourceRequestFence.Token, T>? = withPublicationDeadline(waitForWatched, soleProvider) {
    val request = requestAtPress ?: requests.first { it.request != null }.request ?: return@withPublicationDeadline null
    if (!owns(request)) return@withPublicationDeadline null
    val rows: Flow<T?> = earlyPublication ?: kotlinx.coroutines.flow.flowOf(null)
    // A silent provider emits nothing. Revisit the current publication after a grace
    // period and on contributor completion, even if the final reply contains no rows.
    val available = kotlinx.coroutines.flow.flow {
        emit(false)
        if (mayUseAvailable != null) {
            delay(7_000)
            contributorChanges.collect { emit(true) }
        }
    }
    val (_, early, partial) = kotlinx.coroutines.flow.combine(requests, completed, rows, available) { active, finished, sample, due ->
        when {
            active.request !== request || !owns(request) -> Triple(true, null, false)
            sample != null && earlyPublication?.value === sample && mayStartEarly(request, sample) -> Triple(true, sample, false)
            finished === request -> Triple(true, null, false)
            due && sample != null && earlyPublication?.value === sample &&
                mayUseAvailable?.invoke(request, sample) == true -> Triple(true, sample, true)
            else -> Triple(false, null, false)
        }
    }.first { it.first }
    if (early != null) return@withPublicationDeadline if (requests.value.request === request && owns(request) &&
        earlyPublication?.value === early &&
        (if (partial) mayUseAvailable?.invoke(request, early) == true else mayStartEarly(request, early))) request to early else null
    fun ready() = requests.value.request === request && completed.value === request && owns(request)
    if (!ready()) return@withPublicationDeadline null
    val publication = assemble(request) ?: return@withPublicationDeadline null
    if (ready()) request to publication else null
}

internal fun bestSourceForCurrentRequest(
    state: com.vortx.android.engine.SourceListState,
    request: SourceRequestFence.Token?,
    currentGroups: List<StreamGroup>,
    rankCurrent: (List<StreamGroup>) -> StreamSource?,
): StreamSource? = currentAssembledBest(state, request) ?: rankCurrent(currentGroups)

/**
 * Read-only display ownership for repository source publications. A revoked context can never regain its
 * pool rows, including when its replayed invalidation beats the first finite update or prepared adoption.
 * The latest ordinary rows remain intact; an invalidation carries no older row snapshot to replace them.
 */
internal class SourceIndexPublicationBridge(
    private val isPoolPublicationCurrent: (String) -> Boolean = { true },
) {
    private data class Publication(
        val request: SourceRequestFence.Token,
        val id: String?,
        val groups: List<StreamGroup>,
        val revoked: Boolean,
    )

    private val poolOrigin = checkNotNull(SourcePinOrigin.local(SourceIndexClient.GROUP_ID))
    private fun pooled(group: StreamGroup) = group.base == SourceIndexClient.GROUP_ID || group.pinOrigin == poolOrigin
    private var publication: Publication? = null
    // One early/replayed event is enough; older contexts are checked against the repository scalar witness.
    private var pendingRevokedId: String? = null

    fun clear() { publication = null }

    fun publicationId(request: SourceRequestFence.Token?): String? =
        publication?.takeIf { it.request === request }?.id

    fun accept(
        request: SourceRequestFence.Token,
        sourcePublicationId: String?,
        groups: List<StreamGroup>,
    ): List<StreamGroup> {
        val revoked = isRevokedId(sourcePublicationId)
        return withoutPool(groups, revoked).also {
            publication = Publication(request, sourcePublicationId, it, revoked)
        }
    }

    /** Records an early/unknown id before checking the current publication. */
    fun revoke(sourcePublicationId: String): SourceRequestFence.Token? {
        pendingRevokedId = sourcePublicationId
        val current = publication?.takeIf { it.id == sourcePublicationId } ?: return null
        publication = current.copy(groups = withoutPool(current.groups, true), revoked = true)
        return current.request
    }

    fun currentGroups(request: SourceRequestFence.Token): List<StreamGroup>? {
        val current = publication?.takeIf { it.request === request } ?: return null
        return refresh(current).also { publication = it }.groups
    }

    fun rebound(request: SourceRequestFence.Token, source: StreamSource, visible: List<StreamGroup>): StreamSource? {
        val raw = currentGroups(request) ?: return null
        return source.reboundDirectSelection(visibleGroups(request, visible), raw)
    }

    fun isRevoked(request: SourceRequestFence.Token?): Boolean {
        val current = publication?.takeIf { it.request === request } ?: return false
        return refresh(current).also { publication = it }.revoked
    }

    /** Also filters an older coalescer publication while its raw-input rebuild is pending. */
    fun visibleGroups(request: SourceRequestFence.Token?, groups: List<StreamGroup>): List<StreamGroup> {
        val current = publication?.takeIf { it.request === request } ?: return groups
        val refreshed = refresh(current).also { publication = it }
        return withoutPool(groups, refreshed.revoked)
    }

    /** Playback must also reject a stale assembly after its row disappeared. A disabled
     * pool cannot vouch for an old pool result, or veto an unrelated installed provider. */
    fun permitsResume(request: SourceRequestFence.Token, expected: String?, groups: List<StreamGroup>,
        source: StreamSource, saved: LastStreamStore.Record? = null): Boolean {
        if (expected == null || publicationId(request) != expected) return false
        val visible = visibleGroups(request, groups)
        val group = visible.singleOrNull { source in it.streams } ?: return false
        if (saved != null && (saved.directEpisodeFile || saved.episodeMember != null || saved.hasMovieEvidence))
            return currentRememberedSource(visible, saved, request.profileId,
                currentGroups(request) ?: return false, allowFreshMember = true) == source
        // Server and optional contributor rows are independently held by the assembly guard.
        if (!pooled(group) && (source.isMediaServer || source.communityJsTransport || group.base.isEmpty()))
            return true
        return currentGroups(request)?.singleOrNull { it.base == group.base && it.pinOrigin == group.pinOrigin }
            ?.streams?.count { it == source } == 1
    }

    // A rebuild started before the first reply can finish after its rows are already on screen.
    // A rebuild that actually saw raw groups can still legitimately filter every row out.
    fun rowsAheadOfAssembly(
        request: SourceRequestFence.Token,
        state: com.vortx.android.engine.SourceListState,
        displayed: List<StreamGroup>?,
    ): List<StreamGroup>? {
        if (state.hadRawGroups || state.groups.isNotEmpty() || displayed.isNullOrEmpty()) return null
        if (currentGroups(request).isNullOrEmpty()) return null
        return visibleGroups(request, displayed)
    }

    /** Freeze the same visible rows and preferences at handoff. Only a menu needs the fallback scan. */
    fun playerQualityOptions(
        request: SourceRequestFence.Token?,
        state: com.vortx.android.engine.SourceListState,
        groups: List<StreamGroup>?,
        prefs: com.vortx.android.sources.SourcePrefsSnapshot? = null,
    ): Lazy<List<Pair<String, StreamSource>>>? {
        request ?: return null
        if (state.requestGeneration == request.generation && state.streamId == request.targetId &&
            state.rankedForAudio(prefs)) {
            // The empty build already captured this request's ranking preferences.
            rowsAheadOfAssembly(request, state, groups)?.let { return state.qualitiesFor(it) }
            if (!isRevoked(request)) return state.playerQualities
        }
        val visible = visibleGroups(request, groups ?: return null)
        val snapshot = prefs ?: StreamRanking.reading()
        // A menu opened during preparation must not wait on a worker holding a lazy lock.
        return lazy(LazyThreadSafetyMode.PUBLICATION) {
            val eligible = if (snapshot.preferredAudioOnly && !state.rankedForAudio(snapshot))
                StreamRanking.applyUserFilters(visible, snapshot) else visible
            StreamRanking.resolutionOptions(eligible, snapshot)
        }
    }

    fun recordDecoration(request: SourceRequestFence.Token, groups: List<StreamGroup>): List<StreamGroup> {
        val current = publication?.takeIf { it.request === request }
        val revoked = current?.let { isRevokedId(it.id) } ?: true
        val visible = withoutPool(groups, revoked)
        if (current != null) publication = current.copy(groups = visible, revoked = revoked)
        return visible
    }

    /** A rank-only language change keeps the repository context, but never crosses profile or target. */
    fun transferRankingRequest(previous: SourceRequestFence.Token?, current: SourceRequestFence.Token) {
        publication = publication?.takeIf {
            it.request === previous && it.request.profileId == current.profileId && it.request.targetId == current.targetId
        }?.let(::refresh)?.copy(request = current)
    }

    private fun isRevokedId(id: String?): Boolean {
        if (id == null) return true
        return pendingRevokedId == id || publication?.takeIf { it.id == id }?.revoked == true ||
            !isPoolPublicationCurrent(id)
    }

    private fun refresh(current: Publication): Publication {
        val revoked = current.revoked || isRevokedId(current.id)
        return current.copy(groups = withoutPool(current.groups, revoked), revoked = revoked)
    }

    private fun withoutPool(groups: List<StreamGroup>, revoked: Boolean): List<StreamGroup> =
        if (revoked && groups.any(::pooled)) {
            groups.filterNot(::pooled)
        } else {
            groups
        }
}

/// Map one ranked stream into the failover candidate that carries both its source identity and, for torrents,
/// the exact provider whose account cache check confirmed the hash. Usenet deliberately carries no torrent
/// provider because its resolve path remains TorBox-only.
internal fun debridCandidateFor(
    source: StreamSource,
    torrentServices: Map<String, DebridService> = emptyMap(),
): DebridCoordinator.DebridCandidate? {
    if (source.url != null) return null
    return when {
        source.isUsenet -> DebridCoordinator.DebridCandidate(
            nzbUrl = source.nzbUrl,
            usenetKnownHash = source.usenetKnownHash,
            fileMustInclude = source.fileMustInclude,
            fileIdx = source.fileIdx,
            source = source,
        )
        !source.infoHash.isNullOrEmpty() -> {
            val hash = source.infoHash.trim().lowercase()
            DebridCoordinator.DebridCandidate(
                infoHash = source.infoHash,
                fileIdx = source.fileIdx,
                source = source,
                confirmedCachedService = torrentServices[hash],
            )
        }
        else -> null
    }
}

/// In-session native-debrid resume provenance. The winning source rides with the provider/file ref so every
/// later playable is rebuilt from that exact source rather than whichever source currently ranks best.
internal data class NativeDebridResumeRef(
    val targetId: String,
    val ref: DebridCoordinator.DebridPlaybackRef,
    val source: StreamSource,
    val url: String,
    val savedAtMs: Long,
) {
    fun playable(
        resolvedUrl: String,
        resumeMs: Long,
        mediaRef: MediaRef?,
        expectedDurationMs: Long,
    ): Playable = Playable(
        url = resolvedUrl,
        title = source.title,
        viaStreamingServer = false,
        isTorrent = false,
        isDolbyVision = StreamRanking.isDolbyVision(source),
        isAtmos = StreamRanking.isAtmos(source),
        startPositionMs = resumeMs,
        mediaRef = mediaRef,
        expectedDurationMs = expectedDurationMs,
        playbackLease = ref.progressiveSession,
    )
}

internal fun nativeDebridResumeRef(
    targetId: String,
    winner: DebridCoordinator.PlayableWinner,
    fallbackSource: StreamSource,
    savedAtMs: Long,
): NativeDebridResumeRef {
    val source = winner.candidate.source ?: fallbackSource
    return NativeDebridResumeRef(
        targetId = targetId,
        ref = winner.ref,
        source = source,
        url = winner.ref.url,
        savedAtMs = savedAtMs,
    )
}

/** A saved, named torrent may use a running ordinal. Bind it to the exact
 * installed member and a complete catalogue prefix before the read-only lookup. */
internal fun LastStreamStore.Record.countedTorrentResume(
    row: StreamSource, detail: MetaDetail, target: Episode,
): CountedTorrentResume? {
    val name = row.filename ?: return null
    val service = debridService ?: return null
    val episode = target.debridEpisodeForResolve() ?: return null
    if (service == DebridService.PREMIUMIZE || mediaType != MediaType.SERIES || detail.type != mediaType ||
        detail.id != mediaId || detail.automaticEpisode(target.id) != target || target.season < 1 ||
        mediaRef?.isSeries != true || mediaRef.season != target.season || mediaRef.episode != target.episode ||
        installation == null || videoKey == null || !sameVideo(target.id) || torrentMember == null ||
        fileKey == null || fileIdx == null || row.indexedTorrentEvidence != fileIdx || row.fileIdx != fileIdx ||
        !source.isTorrent || !row.isTorrent || !sameFile(row) || episodeFileClaim(name, episode) != null ||
        source.title != row.title || source.description != row.description || source.quality != row.quality ||
        service == DebridService.TOR_BOX && ((torrentId ?: 0) <= 0 || (fileId ?: -1) < 0)) return null
    val count = with(WatchedRelease) { name.fileCount(detail.name) } ?: return null
    if (count.season != null || count.compact || count.qualifier != null) return null
    val prefix = detail.videos.filter { it.season in 1 until target.season ||
        it.season == target.season && it.episode <= target.episode }
    if (count.number != prefix.size || prefix.any { !it.hasExplicitSeason || !it.hasExplicitEpisode ||
            it.shuffleBlocked || it.queueBlocked } || prefix.distinctBy { it.id }.size != prefix.size) return null
    val seasons = prefix.groupBy { it.season }
    if (seasons.size != target.season || seasons.values.any { rows ->
            rows.map { it.episode }.sorted() != (1..rows.size).toList()
        }) return null
    val labels = WatchedRelease.Companion.EpisodeLabelCheck(detail, target, presentedFile = name, countedRow = row)
    if (!labels.permitsCaption(row) || !listOfNotNull(row.title, row.description, row.quality).all { labels.agrees(it) })
        return null
    return CountedTorrentResume(row, service, episode, torrentId, fileId)
}

/** An index-only pack row can reopen a file only under its recorded account transfer and file IDs. */
internal fun LastStreamStore.Record.indexedTorBoxResume(
    row: StreamSource, detail: MetaDetail, target: Episode,
): IndexedTorBoxResume? {
    val transfer = torrentId?.takeIf { it > 0 } ?: return null
    val file = fileId?.takeIf { it >= 0 } ?: return null
    val episode = target.debridEpisodeForResolve() ?: return null
    if (debridService != DebridService.TOR_BOX || mediaType != MediaType.SERIES || detail.type != mediaType ||
        detail.id != mediaId || !target.hasExplicitSeason || !target.hasExplicitEpisode ||
        mediaRef?.isSeries != true || mediaRef.season != target.season || mediaRef.episode != target.episode ||
        installation == null || videoKey == null || !sameVideo(target.id) || torrentMember == null ||
        fileIdx == null || row.indexedTorrentEvidence != fileIdx || row.fileIdx != fileIdx ||
        source.title != row.title || source.description != row.description || source.quality != row.quality ||
        !sameFile(row) || !IndexedTorBoxResume.unnamed(row, episode) ||
        !WatchedRelease.permitsPickedMember(row, detail, target)) return null
    return IndexedTorBoxResume(row, transfer, file, episode) { name ->
        WatchedRelease.permitsPickedMember(row.copy(filename = name), detail, target)
    }
}

/** A direct add-on URL cannot spend a provider write. Keep the repository's normal playback checks. */
internal inline fun selectedProviderPlay(source: StreamSource?, capture: () -> (() -> Boolean)?): (() -> Boolean)? {
    if (source == null || source.sourceInstallation == null || source.nativePlaybackToken.isNullOrBlank() ||
        source.isMediaServer || source.vortxProvider != null || !SourceWarmer.canStageLocally(source)) return capture()
    val host = source.url?.let(PlayerLoadDiagnostics::hostOf)?.trimEnd('.') ?: return capture()
    // Classify names syntactically on tap. Leave literals and local endpoints on the original path.
    val suffix = host.substringAfterLast('.')
    if ('.' !in host || ':' in host || suffix.length < 2 || !suffix.all { it in 'a'..'z' } ||
        suffix == "local" || suffix == "localhost" || suffix == "internal" || suffix == "lan" ||
        host == "home.arpa" || host.endsWith(".home.arpa")) return capture()
    return null
}

/** One press can follow automatic source-list changes, never a new manual request.
 * Record each handoff before publishing its settlement so even coalesced changes keep their ancestry. */
internal class ContinueWatchingLookup(initial: SourceRequestFence.Token?, var attempt: Long) {
    var request = initial
        private set
    private var changes = 0L
    var cancelled = false
        private set

    fun cancel() { cancelled = true }

    fun carriesPress(token: SourceRequestFence.Token) =
        !cancelled && request === token && changes > 0L

    fun started(next: SourceRequestFence.Token, replacing: SourceRequestFence.Token?,
        before: NativeSourceSelection?, after: NativeSourceSelection?) {
        if (request == null && next.generation == 1L && replacing == null) {
            request = next
        } else if (replacing != null && replacing === request && next.generation == replacing.generation + 1 &&
            next.targetId == replacing.targetId && next.profileId == replacing.profileId &&
            changedSourceSelection(before, after)) {
            request = next
            changes++
        }
    }

    suspend fun <T : Any> resolve(owns: () -> Boolean, lookup: suspend (relisted: Boolean) -> T?): T? =
        withTimeoutOrNull(EpisodeResolutionBudget.OUTER_MS) {
            while (!cancelled && owns()) {
                val revision = changes
                val result = lookup(revision != 0L)
                if (changes == revision) return@withTimeoutOrNull result.takeUnless { cancelled }
                if (result != null) return@withTimeoutOrNull null
                kotlinx.coroutines.yield()
            }
            null
        }
}

/** A different native mount, account or viewer can never turn the old request into a new tap. */
internal fun changedSourceSelection(before: NativeSourceSelection?, after: NativeSourceSelection?): Boolean =
    before != null && before.sameViewer(after) && !before.sameSource(after)

/** Only a direct row that needs no provider grant can be re-bound. Every selector, file, delivery
 * and installation fact must match. A refreshed token is the only field allowed to change. */
internal fun StreamSource.canRepeatDirectSelection(): Boolean =
    isFeatureCandidate && !liveEvidence && requestHeaders.isEmpty() &&
        url?.let { runCatching { java.net.URI(it).rawUserInfo == null }.getOrDefault(false) } == true &&
        selectedProviderPlay(this) { { false } } == null

internal fun StreamSource.reboundDirectSelection(visible: List<StreamGroup>, raw: List<StreamGroup>): StreamSource? {
    if (!canRepeatDirectSelection()) return null
    val offered = raw.flatMap { it.streams }.filter { it.url == url }
    val row = offered.singleOrNull() ?: return null
    if (row.sourceInstallation !== sourceInstallation || row.nativePlaybackToken.isNullOrBlank() ||
        row.copy(nativePlaybackToken = nativePlaybackToken) != this ||
        raw.any { group -> group.streams.any { it !== row && it.nativePlaybackToken == row.nativePlaybackToken } }) return null
    return visible.flatMap { it.streams }.singleOrNull { it == row }
}

/** Join only a running account observation. Never start a new lookup or cancel its owner. */
internal suspend fun awaitEpisodeCache(pending: Job?, timeoutMs: Long, current: () -> Boolean): Boolean {
    if (pending?.isActive != true || timeoutMs <= 0 || !current()) return false
    return withTimeoutOrNull(timeoutMs) {
        pending.join()
        !pending.isCancelled && current()
    } == true
}

internal suspend fun <T> resolvePlaybackChoice(
    isCurrent: (() -> Boolean)?,
    resolve: suspend () -> T,
): T = if (isCurrent == null) resolve() else withProviderPlay(isCurrent = isCurrent) { resolve() }

/** Only a live tap on a server row can choose a different cut without a remembered preference. */
internal class PlayerSwitchChoice(source: StreamSource, automatic: Boolean, private val gesture: (() -> Boolean)?) {
    private val explicit = source.isMediaServer && !automatic
    fun current() = !explicit || gesture?.invoke() == true

    suspend fun resolve(playAdmission: (() -> Boolean)?, dispatch: suspend (Boolean) -> Result<Playable>) =
        resolvePlaybackChoice(playAdmission) {
            if (current()) dispatch(explicit) else Result.failure(IllegalStateException("Choose a server version to play."))
        }
}

internal suspend fun <T> ownerBoundResult(
    expectedOwner: DebridOwnerToken?,
    currentOwner: () -> DebridOwnerToken?,
    discard: (T) -> Unit = {},
    resolve: suspend () -> Result<T>,
): Result<T> {
    if (currentOwner() != expectedOwner) {
        return Result.failure(DebridResolver.DebridException.OwnerChanged)
    }
    val result = resolve()
    var accepted = false
    try {
        currentCoroutineContext().ensureActive()
        if (currentOwner() != expectedOwner) return Result.failure(DebridResolver.DebridException.OwnerChanged)
        accepted = true
        return result
    } finally {
        if (!accepted) result.getOrNull()?.let { runCatching { discard(it) } }
    }
}

/**
 * Detail's temporary source-language preference. A selected language replaces the saved chain for
 * source ranking only, but the saved [TrackPreferencesStore] value remains untouched. This is
 * deliberately pure so the source list can rerank without a fetch or a persistence write.
 */
internal fun detailSourceAudioLanguages(
    sessionHint: String?,
    savedLanguages: List<String>,
): List<String> = if (sessionHint.isNullOrBlank()) {
    savedLanguages
} else {
    LanguagePriority.normalized(listOf(sessionHint))
}

/** Session-only language intent. It never mutates the detail filter or persisted global preferences. */
internal class PlaybackBingeAudioPreference {
    @Volatile var revision: Long = 0L
        private set
    var language: String? = null
        private set

    private var role = PlaybackAudioIntent.Role.MAIN
    private var selectedVariant: String? = null
    private var unverifiedSelection = false

    fun select(value: String?, role: PlaybackAudioIntent.Role = PlaybackAudioIntent.Role.MAIN) {
        language = com.vortx.android.player.playbackAudioLanguage(value)
        this.role = role
        selectedVariant = com.vortx.android.player.RegionalTrackLanguage.parse(value)?.takeIf { it.base == language && it.tag != language }?.tag
        unverifiedSelection = language == null
        revision++
    }

    fun inherited(verifiedLanguage: String?, stableRelease: Boolean = false): PlaybackAudioIntent? {
        if (stableRelease && role == PlaybackAudioIntent.Role.MAIN) {
            return PlaybackAudioIntent(language ?: verifiedLanguage, role, selectedVariant, requireDecodedMain = true)
        }
        if (verifiedLanguage == null || unverifiedSelection || language != null && language != verifiedLanguage) return null
        return PlaybackAudioIntent(verifiedLanguage, role, selectedVariant)
    }

    fun reset() {
        unverifiedSelection = false
        language = null
        role = PlaybackAudioIntent.Role.MAIN
        selectedVariant = null
        revision++
    }

    fun languages(detailHint: String?, saved: List<String>): List<String> =
        detailSourceAudioLanguages(language ?: detailHint, saved)
}

/// Detail page state: the meta (hero + metadata) and the sources list load independently, mirroring
/// tvOS where the page renders the hero as soon as `meta_details.meta` is ready and the stream
/// groups stream in behind it. Both are [UiState] so a meta-add-on failure and a stream-add-on
/// failure surface separately, exactly as the engine reports them.
///
/// For a series, the sources fan-out is scoped to the RESUME/PLAY target episode from the
/// start (ported from `SourcesTV/DetailView.swift`'s `seriesPrimaryEpisode` -- see [primaryEpisode]),
/// not a bare "first episode" guess, so the hero Watch/Resume button plays the right thing on first
/// load. Watched-state and library mutations dispatch through [repo] and swap [meta] with the
/// engine's freshly re-pulled snapshot, so ticks/progress/the library chip flip live with no
/// separate reload.
internal fun selectedPlaybackStartPosition(nativeEnabled: Boolean, resolved: Long, cached: Long,
                                           explicitOverride: Long? = null, fromStart: Boolean = false): Long = when {
    fromStart -> 0L
    nativeEnabled -> explicitOverride?.coerceAtLeast(0L) ?: resolved.coerceAtLeast(0L)
    cached > 0L -> cached
    else -> resolved
}

/** Player retry offsets and remembered positions do not authorize skipping the edition check. */
internal fun requestedServerStart(userPlay: Boolean, fromStart: Boolean, overrideMs: Long?): Long? = when {
    !userPlay -> null
    fromStart -> 0L
    else -> overrideMs?.takeIf { it >= 0L }
}

class DetailViewModel(
    private val repo: CatalogRepository,
    private val type: MediaType,
    private val id: String,
    appContext: Context,
    private val routeName: String? = null,
    private val initialPreferredEpisode: PreferredEpisode? = null,
    private val continueWatchingAdmission: com.vortx.android.home.ContinueWatchingAdmission? = null,
    private val liveStation: com.vortx.android.iptv.LiveStationSelection? = null,
    private val seriesMix: com.vortx.android.ui.library.SeriesMixLaunch? = null,
    private val queueAdmission: (suspend (MetaDetail) -> Boolean)? = null,
    private val continueWatchingCard: MetaItem? = null,
) : ViewModel() {

    private val app = appContext.applicationContext
    private val lastStreamStore = LastStreamStore(app)

    /// The route identity the screen opened, exposed so a view-local enrichment (More Like This) can key
    /// off the ROUTE id and populate before the engine meta resolves (Apple's `loadSimilarFallback`).
    val routeId: String get() = id
    val routeType: MediaType get() = type
    internal val choosingDownloadSource: Boolean get() = continueWatchingAdmission?.peerTarget != null
    private var continueChoiceConsumed = false
    @Volatile private var titleWithdrawn = false

    internal fun takeContinueSourceChoice(detail: MetaDetail, selected: String?): Boolean {
        if (continueWatchingAdmission?.sourceChoice == null || continueChoiceConsumed ||
            (_meta.value as? UiState.Success)?.data !== detail || selected != _selectedEpisodeId.value ||
            !isRouteAdmissionCurrent() || !continueSourceTarget(continueWatchingAdmission, detail, selected)) return false
        continueChoiceConsumed = true
        return true
    }

    internal val movieFiles = com.vortx.android.engine.MovieFileChooser()

    /// The EFFECTIVE meta/source id: the route [id] first, swapped ONCE by [loadMetaWithRecovery] to a
    /// recovered `tt` when a non-`tt` catalog id (`tmdb:`/`tvdb:`/`kitsu:`) has no add-on meta. Only the
    /// meta load, the reactive meta re-pull, and the source scope read this; the local preference stores
    /// (pins / sticky / downloads / library) keep the stable route [id]. Mirrors Apple's `recoveredIMDbID`.
    @Volatile private var metaId: String = id

    /// One-shot latch for the non-`tt` meta recovery, re-armed by [retryMeta] so Try Again is a genuine
    /// second attempt. Mirrors Apple `metaRecoveryAttempted`.
    @Volatile private var metaRecoveryAttempted = false
    private val detailMutationFence = DetailMutationFence()
    private val detailMutationMutex = Mutex()
    private var seriesOpening: NativeCatalogRepository.SeriesOpening? = null
    private var cachedContinueDetail: MetaDetail? = null
    private val seriesOwner = PlaybackOwnerEpoch.capture()
    private val seriesViewer = seriesAccess()
    private val episodeBookViewer = ProfileStore.sharedOrNull()?.let { store ->
        val roster = store.pickerRoster.value ?: return@let null
        val access = store.preparedPlaybackAccess ?: return@let null
        if (seriesViewer == null) null else com.vortx.android.profile.EpisodeBookViewer(roster, access)
    }

    private fun episodeBookCurrent(): Boolean {
        val store = ProfileStore.sharedOrNull() ?: return false
        return episodeBookViewer?.current(store.pickerRoster.value, store.preparedPlaybackAccess) == true &&
            seriesAccess() != null
    }

    private fun seriesAccess(): Any? {
        val epoch = seriesOwner ?: return null
        if (!PlaybackOwnerEpoch.isCurrent(epoch)) return null
        val store = ProfileStore.sharedOrNull() ?: return null
        val roster = store.pickerRoster.value ?: return null
        return roster.comparisonAccess(store.profiles, store.active, store.needsPicker, roster.activeID)
    }
    private val offlineSeasonBoundaryFence = DownloadedSeasonBoundaryRefreshFence()
    private var offlineSeasonBoundaryRefresh: Job? = null

    // ---- Source-list assembly + debrid orchestration (the assembly + coordinator wave) ----
    //
    // The detail source rows are driven by [SourceListModel]: it folds ALL the lanes (the ranked engine
    // add-on groups + the user's TorBox search results + the community Singularity pool + the media-server
    // direct-play copies) into ONE ranked list through the same [StreamRanking] the app uses, off the render
    // path, coalesced (~4 rebuilds/sec) with an O(1) epoch signature. [DebridCoordinator] drives the play
    // side: cache-check fan-out (badge + rank up account-cached torrents), the multi-candidate failover race
    // (top pick dead -> next cached, honouring the label-authoritative quality gate), and the 20-min
    // fresh-link resume replay. Both were built + build-green in the prior wave; this class makes them live.
    private val debridKeys = DebridKeys(app)
    // The TorBox waits this page began for tapped NZB rows (set up before any play can start).
    private val torBoxWaits = DetailTorBoxWaits()
    private val usenetRoutes = com.vortx.android.usenet.AddonUsenetStore.instance(app)
    private val debrid = DebridCoordinator(DebridResolver(debridKeys), debridKeys, addonRoutes = usenetRoutes)
    private val torbox = TorBoxSearchSource(debridKeys)
    private val singularity = SourceIndexServeSource()
    private val communityJs = CommunityJsProviderSource(app)
    // The ordinary title stores are keyed by media ID alone. A playlist-specific visit
    // has no safe representation there, even when the same ID is already saved.
    internal val titleActionsAllowed = liveStation?.onDemand != true
    private val sourceSticky = SeriesSourceSticky(app)
    private val sourceModel = SourceListModel(viewModelScope,
        sourceSticky = sourceSticky.takeIf { titleActionsAllowed }, comparisonType = type)
    private val sourcePrefs = SourcePreferencesStore(app)
    private val sourcePins = SourcePinStore(app) {
        ProfileStore.sharedOrNull()?.takeIf { it.preparedPlaybackAccess != null }?.activeProfileId
            ?: SourcePinStore.DEFAULT_PROFILE
    }
    private val trackPrefs = TrackPreferencesStore(app)
    private val sourceRequestFence = SourceRequestFence(sourceSticky.currentProfileId())
    private var comparisonAccess: Triple<Long, Any, VortxRankingShadow.Mode>? = null

    private fun currentComparisonAccess(token: SourceRequestFence.Token): Any? {
        if (!VortxRankingShadow.shared.enabled()) return null
        val store = ProfileStore.sharedOrNull() ?: return null
        return store.pickerRoster.value?.comparisonAccess(store.profiles, store.active, store.needsPicker, token.profileId)
    }

    private val sourcePublicationBridge = SourceIndexPublicationBridge(repo::isSourcePoolPublicationCurrent)
    private val _serverProgress = MutableStateFlow<NativeCatalogRepository.ServerProgress?>(null)
    internal val serverProgress = _serverProgress.asStateFlow()
    private var serverRetry: Job? = null
    private var waitingForServerRank: NativeCatalogRepository.ServerProgress? = null

    private val _sourceRetries = MutableStateFlow<Map<SourceFailure, SourceRetryStage>>(emptyMap())
    internal val sourceRetries = _sourceRetries.asStateFlow()
    private var sourceRetry: Job? = null

    internal fun cancelSourceRetry() {
        sourceRetry?.cancel()
        sourceRetry = null
        if (_sourceRetries.value.values.any { it == SourceRetryStage.RUNNING }) {
            _sourceRetries.value = _sourceRetries.value.mapValues { (_, stage) ->
                if (stage == SourceRetryStage.RUNNING) SourceRetryStage.FAILED else stage
            }
        }
    }

    private fun showSourceFailures(publication: String?) {
        _sourceRetries.value = if (choosingDownloadSource || liveStation != null || moviePartyActive?.invoke() == true)
            emptyMap() else (repo as? NativeCatalogRepository)?.sourceFailures(publication).orEmpty()
            .associateWith { SourceRetryStage.FAILED }
    }

    internal fun retrySource(notice: SourceFailure, online: () -> Boolean) {
        val native = repo as? NativeCatalogRepository ?: return
        val request = sourceRequestFence.currentToken() ?: return
        val publication = sourcePublicationBridge.publicationId(request) ?: return
        val viewer = PlaybackOwnerEpoch.capture() ?: return
        val stage = _sourceRetries.value[notice] ?: return
        if (stage == SourceRetryStage.RUNNING) return cancelSourceRetry()
        if (stage == SourceRetryStage.RECOVERED || stage == SourceRetryStage.EMPTY) {
            _sourceRetries.value -= notice
            return
        }
        fun current() = request.targetId == _selectedEpisodeId.value && isRouteAdmissionCurrent() &&
            sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) && PlaybackOwnerEpoch.isCurrent(viewer) &&
            ProfileStore.sharedOrNull()?.let { !it.needsPicker && !it.activeIsKids && it.active?.id == request.profileId } == true
        if (!current() || !online() || sourceRetry?.isActive == true || _playback.value is Playback.Resolving ||
            _playback.value is Playback.Ready || moviePartyActive?.invoke() == true ||
            notice !in native.sourceFailures(publication)) return
        retireAutomaticSourcePick()
        _sourceRetries.value += notice to SourceRetryStage.RUNNING
        sourceRetry = viewModelScope.launch {
            val result = try {
                native.retrySource(publication, notice) { current() && online() }
            } catch (cancelled: CancellationException) {
                currentCoroutineContext().ensureActive()
                null
            }
            if (!current() || sourcePublicationBridge.publicationId(request) != publication) return@launch
            if (result == null) {
                _sourceRetries.value += notice to SourceRetryStage.RETRY_FAILED
                return@launch
            }
            val previous = sourcePublicationBridge.currentGroups(request) ?: return@launch
            val providers = result.groups.filterNot { it.streams.any(StreamSource::isMediaServer) }
            val raw = sourcePublicationBridge.accept(request, publication, keepSourceDecorations(providers, previous))
            sourceModel.setRawGroups(raw)
            if (!sourcesReady) {
                val ctx = lastCtx ?: return@launch
                sourcesReady = true
                _streams.value = UiState.Success(SourceListModel.displayGroups(raw + _serverProgress.value?.groups.orEmpty(), ctx))
            }
            if (_serverProgress.value != null) showServerProgress(native.serverProgress(publication))
            _sourceRetries.value += notice to if (result.added > 0) SourceRetryStage.RECOVERED else SourceRetryStage.EMPTY
        }
    }

    private fun clearServerRequest() {
        cancelSourceRetry()
        _sourceRetries.value = emptyMap()
        serverRetry?.cancel()
        serverRetry = null
        waitingForServerRank = null
        _serverProgress.value = null
    }

    private fun showServerProgress(progress: NativeCatalogRepository.ServerProgress?) {
        val state = sourceModel.state.value
        val request = sourceRequestFence.currentToken()
        val waiting = progress != null && !progress.pending && progress.groups.isNotEmpty() &&
            (state.requestGeneration != request?.generation || !sourceModel.matchesSourceInputs(state))
        waitingForServerRank = progress?.takeIf { waiting }
        _serverProgress.value = if (waiting) progress.copy(pending = true, canRetry = false) else progress
    }

    internal fun retryServer(notice: MediaServerLookup.Notice) {
        val native = repo as? NativeCatalogRepository ?: return
        val request = sourceRequestFence.currentToken() ?: return
        val publication = sourcePublicationBridge.publicationId(request) ?: return
        val before = _serverProgress.value ?: return
        val viewer = PlaybackOwnerEpoch.capture() ?: return
        fun current() = request.targetId == _selectedEpisodeId.value && isRouteAdmissionCurrent() &&
            sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
            sourcePublicationBridge.publicationId(request) == publication && PlaybackOwnerEpoch.isCurrent(viewer)
        if (!current() || !before.canRetry || !notice.canRetry || notice !in before.notices ||
            serverRetry?.isActive == true || _playback.value is Playback.Resolving) return
        retireAutomaticSourcePick()
        _serverProgress.value = before.copy(pending = true, canRetry = false,
            notices = before.notices.map { if (it === notice) MediaServerLookup.Notice(it.name, MediaServerLookup.Stage.WAITING) else it })
        serverRetry = viewModelScope.launch {
            val accepted = try {
                native.retryServer(publication, notice) {
                    sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
                        request.targetId == _selectedEpisodeId.value && PlaybackOwnerEpoch.isCurrent(viewer) &&
                        isRouteAdmissionCurrent()
                }
            }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { null }
            if (!current()) return@launch
            val result = accepted ?: native.serverProgress(publication)
            if (result != null) {
                sourceModel.setMediaServerGroups(result.groups)
                if (!sourcesReady && result.groups.isNotEmpty()) {
                    val ctx = lastCtx ?: return@launch
                    val providers = sourcePublicationBridge.currentGroups(request) ?: return@launch
                    sourcesReady = true
                    _streams.value = UiState.Success(SourceListModel.displayGroups(providers + result.groups, ctx))
                }
            } else sourceModel.setMediaServerGroups(emptyList())
            showServerProgress(result)
        }
    }
    private val sourceSwitchCommitGate = PlayerSourceSwitchCommitGate()
    private var sourceLoadJob: Job? = null
    private var loadedSelection: NativeSourceSelection? = null
    private var pendingContinueLookup: ContinueWatchingLookup? = null
    @Volatile private var soleCardRequest: SourceRequestFence.Token? = null
    private var switching: Job? = null

    private fun sourceSelection() = (repo as? NativeCatalogRepository)?.sourceSelection()

    private fun ownsSourceTarget(request: SourceRequestFence.Token): Boolean =
        sourceSwitchCommitGate.isValid() && seriesOwner?.let(PlaybackOwnerEpoch::isCurrent) == true &&
            sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
            request.targetId == _selectedEpisodeId.value && isRouteAdmissionCurrent() &&
            !isLivePlayback() && liveStation == null && queueAdmission == null && seriesMix == null &&
            !choosingDownloadSource && continueWatchingAdmission?.peerTarget == null && moviePartyActive?.invoke() != true

    // A switch owns the foreground list until the host acknowledges or discards its result.
    // Only then can a context event refresh the list without stealing that pending request.
    private suspend fun protectSwitchSelection() {
        val job = currentCoroutineContext()[Job] ?: return
        if (switching === job) return
        switching = job
        job.invokeOnCompletion {
            viewModelScope.launch {
                // An InstantBinge context can complete just before the parent hands the result to the host.
                kotlinx.coroutines.yield()
                if (switching === job) {
                    switching = null
                    reloadChangedSources()
                }
            }
        }
    }

    private fun reloadChangedSources(): Boolean {
        val request = sourceRequestFence.currentToken() ?: return false
        if (switching != null || _playback.value is Playback.Ready || _playback.value is Playback.Resolving ||
            _meta.value !is UiState.Success || loadedSelection == null || !ownsSourceTarget(request) ||
            !changedSourceSelection(loadedSelection, sourceSelection())) return false
        if (movieCard != null && acceptedMount == null && type == MediaType.MOVIE && metaId == id) {
            // A provisional card still needs the description from its foreground opening.
            movieCard = null
            _meta.value = UiState.Loading
            sourceLoadJob?.cancel()
            profileReloadJob?.cancel()
            profileReloadJob = viewModelScope.launch { loadMetaAndSources(request.profileId) }
            return true
        }
        val previous = sourcePresentation
        // Preserve the file identity before this automatic relist retires its publication.
        acceptedMount?.takeIf { it.relistedOrigin == null && previous?.presentedSource() === it.source &&
            it.source.canRepeatDirectSelection() }?.let { mount ->
            mount.relistedOrigin = sourcePublicationBridge.repairOrigin(request, mount.source) { groups ->
                lastStreamStore.directRetryHint(id, type, mount.playable, mount.source, groups, request.profileId)
            }
        }
        startSourceLoad(request.targetId, replacingSelection = request)
        restorePresentation(previous)
        return true
    }
    private var automaticEpisodeBudget: Pair<SourceRequestFence.Token, EpisodeResolutionBudget>? = null
    private val directMovieReply = directMovieReplies()
    // Only a mounted, manually browsed screen opts in. A queue or Quick Watch needs the
    // description first because an add-on may embed a higher-ranked release there.
    internal var browsingMovie = false
    internal var moviePartyActive: (() -> Boolean)? = null
    private var movieCard: NativeCatalogRepository.MovieCard? = null
    // The detail and the in-player drawer share the order only for this admitted title.
    private val _releaseOrder = MutableStateFlow(false)
    internal val releaseOrder = _releaseOrder.asStateFlow()
    internal val postPlay = (repo as? NativeCatalogRepository)?.takeIf {
        seriesMix == null && liveStation == null && !choosingDownloadSource
    }?.let { com.vortx.android.player.PostPlayCatalog(it) }
    internal fun currentFilmGuide(guide: FilmWatchOrders.Match, viewer: Any?): Boolean {
        val profiles = ProfileStore.sharedOrNull() ?: return false
        val shown = (_meta.value as? UiState.Success)?.data ?: return false
        return viewer != null && profiles.preparedPlaybackAccess === viewer && profiles.active?.isKids == false &&
            routeType == MediaType.MOVIE && shown.type == MediaType.MOVIE && isRouteAdmissionCurrent() &&
            shown.filmGuide?.forRoute(routeId) == guide
    }

    internal fun setReleaseOrder(guide: FilmWatchOrders.Match, viewer: Any?, release: Boolean) {
        if (currentFilmGuide(guide, viewer)) _releaseOrder.value = release
    }

    private val _manualMovieRowsOnly = MutableStateFlow(false)
    internal val manualMovieRowsOnly = _manualMovieRowsOnly.asStateFlow()
    private var previewRequest: SourceRequestFence.Token? = null
    private val sourceSettlement = MutableStateFlow(EpisodeSourceSettlement())
    private val partySettlement = MutableStateFlow<SourceRequestFence.Token?>(null)
    internal val shortlistComplete = partySettlement.asStateFlow()
    internal val partySettled = partySettlement.asStateFlow()
    private var episodeBudgetJob: Job? = null
    private var lastAcceptedEpisodeId: String? = null
    private var episodeBrowseRevision = 0L
    private val _episodeBrowseAnchor = MutableStateFlow<EpisodeBrowseAnchor?>(null)
    val episodeBrowseAnchor: StateFlow<EpisodeBrowseAnchor?> = _episodeBrowseAnchor.asStateFlow()
    fun consumeEpisodeBrowseAnchor(revision: Long) {
        if (_episodeBrowseAnchor.value?.revision == revision) _episodeBrowseAnchor.value = null
    }
    private var cacheCheckJob: Job? = null
    private val cacheCheckGate = CacheCheckGenerationGate()
    private var playbackResolveJob: Job? = null
    private val playbackResolveFence = PlaybackResolveFence()
    internal val usenetWatchWait = playbackResolveFence.usenetWait
    private var profileReloadJob: Job? = null
    private val watchlistStore = WatchlistStore.shared(app)
    val watchlisted: StateFlow<Boolean> = if (!titleActionsAllowed) MutableStateFlow(false) else watchlistStore.items
        .map { items -> items.any { it.id == id && it.type == type } }
        .stateIn(viewModelScope, SharingStarted.Eagerly, watchlistStore.isWatchlisted(id, type))

    /// Gate for the [sourceModel] -> [_streams] bridge: true only after the raw engine groups for the current
    /// target have loaded, so the coalescer's empty first-paint (and the empty state at each new load) never
    /// clobbers the Loading shimmer or a load Error with an empty Success.
    @Volatile private var sourcesReady = false

    /// Account-confirmed cache evidence is one atomic, owner-tagged value. A different generation can never
    /// consume or decorate from it, even before Compose recreates this ViewModel under its owner-epoch key.
    private val torrentOrder = TorrentCacheOrder(app)
    private val _cacheEvidence = MutableStateFlow<DebridCacheEvidence?>(null)
    internal val cacheEvidence = _cacheEvidence.asStateFlow()
    private var debridCacheEvidence: DebridCacheEvidence?
        get() = _cacheEvidence.value
        set(value) { _cacheEvidence.value = value }

    /// In-session record of the last natively-resolved debrid source per play target (episode id, or the movie
    /// id), so a re-play of the SAME target within [DebridCoordinator.FRESH_LINK_WINDOW_MS] replays the exact
    /// stored link (or reresolves it) via [DebridCoordinator.resumePlaybackURL] instead of re-running source
    /// selection. Lost on process death (no cross-launch persistence yet), which is the safe first cut.
    private var resumeRef: NativeDebridResumeRef? = null

    private val _meta = MutableStateFlow<UiState<MetaDetail>>(UiState.Loading)
    val meta: StateFlow<UiState<MetaDetail>> = _meta.asStateFlow()

    /// The terminal "Details unavailable" state (DET meta recovery): a non-`tt` catalog id that neither an
    /// add-on nor the one-shot `TMDBPersonClient.imdbId` recovery could resolve. True here makes the screen
    /// show the "Details unavailable" page with a working Try Again ([retryMeta]) instead of the old
    /// back-navigating error. Never fires for a `tt` id (a meta-less `tt` renders a placeholder hero + a
    /// working source list). Mirrors Apple `metaUnavailable`.
    private val _metaUnavailable = MutableStateFlow(false)
    val metaUnavailable: StateFlow<Boolean> = _metaUnavailable.asStateFlow()

    private val _streams = MutableStateFlow<UiState<List<StreamGroup>>>(UiState.Loading)
    val streams: StateFlow<UiState<List<StreamGroup>>> = _streams.asStateFlow()
    /// The release memory the source list was last ranked with. Device-wide, so it is not fenced to a request;
    /// the source rows read their release label from it and redraw when only a label changed.
    private val _releaseMemory = MutableStateFlow(
        UsenetReleaseMemory.installed()?.snapshot() ?: UsenetReleaseMemory.Snapshot.EMPTY,
    )
    val releaseMemory: StateFlow<UsenetReleaseMemory.Snapshot> = _releaseMemory.asStateFlow()

    /// The current playback request. null means "not playing"; a [Playable] means the player should be
    /// shown. The screen observes this and routes to the player; [clearPlayback] returns here on back.
    private val _playback = MutableStateFlow<Playback>(Playback.Idle)
    val playback: StateFlow<Playback> = _playback.asStateFlow()

    /// The episode whose sources are currently shown (series only). null = title-level sources (a movie,
    /// or before meta/episodes have loaded). The screen highlights the selected episode and passes
    /// its id back through [selectEpisode].
    private val _selectedEpisodeId = MutableStateFlow<String?>(null)
    val selectedEpisodeId: StateFlow<String?> = _selectedEpisodeId.asStateFlow()

    /**
     * Viewer intent is separate from the currently rendered target. An owner can temporarily lack an episode
     * that exists for the original owner, so a fallback target must never overwrite this durable-in-ViewModel
     * manual choice. It is intentionally not persisted beyond this detail route.
     */
    private var explicitManualEpisodeId: String? = null

    /// The season the episode list is currently browsing (series only). Seeded once from
    /// [primaryEpisode]'s season on first load (mirrors tvOS `applyPreferredSeason`'s `initialSeason ??
    /// firstUnwatchedSeason ?? …`); a manual tap on a season chip overrides it via [selectSeason] and is
    /// never clobbered afterward (no re-seed-on-data-arrival here since Android loads the full episode
    /// list in one meta response, unlike tvOS's late-streaming videos array).
    private val _selectedSeason = MutableStateFlow<Int?>(null)
    val selectedSeason: StateFlow<Int?> = _selectedSeason.asStateFlow()

    /// Set (briefly) when a watched/library mutation fails, so the screen can surface it without a
    /// second [UiState.Error] layer over the whole page. The screen is expected to read-and-clear it
    /// (call [clearMutationError]) once shown.
    private val _mutationError = MutableStateFlow<String?>(null)
    val mutationError: StateFlow<String?> = _mutationError.asStateFlow()

    /// A short, transient status line for the offline-download action (the source-row long-press "Download"):
    /// "Queued for download", the resolver's failure message, and so on. The screen renders it inline under the
    /// sources list and read-and-clears it ([clearDownloadNotice]) after a beat, so it never sticks. Kept
    /// separate from [_mutationError] (which is for watched/library writes) so a download message and a library
    /// message can never overwrite each other.
    private val _downloadNotice = MutableStateFlow<String?>(null)
    private var preparingDownload: Any? = null
    val downloadNotice: StateFlow<String?> = _downloadNotice.asStateFlow()

    internal class PeerDownloadPrompt(
        val offer: PeerDownloadOffer,
        val resumeId: String?,
        val row: DownloadRecord,
        val owner: com.vortx.android.player.PlaybackOwnerToken,
        val current: () -> Boolean,
    )
    private val _peerDownload = MutableStateFlow<PeerDownloadPrompt?>(null)
    internal val peerDownload = _peerDownload.asStateFlow()
    private var peerRequest = Any()

    internal fun dismissPeerDownload() {
        peerRequest = Any()
        _peerDownload.value = null
    }

    internal fun confirmPeerDownload(prompt: PeerDownloadPrompt, startOver: Boolean = false) {
        if (choosingDownloadSource && !startOver && prompt.resumeId == null) return
        if (!_peerDownload.compareAndSet(prompt, null) || !prompt.current()) return
        val file = prompt.offer.confirm(prompt.owner, prompt.current) ?: return
        viewModelScope.launch {
            val witness = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                com.vortx.android.downloads.PeerCheckpoint.forConfirmedFile(file)
            }
            if (!prompt.current()) return@launch
            _downloadNotice.value = DownloadManager.startPeer(prompt.row, file, prompt.current,
                if (startOver) null else prompt.resumeId, witness)
        }
    }

    internal class ServerDownloadPrompt(
        val offer: ServerDownloadOffer,
        val partial: Long,
        val current: () -> Boolean,
    ) {
        val canResume = offer.grant.file.plex == null && partial in 1 until offer.row.bytesTotal &&
            offer.row.representationETag != null
    }
    private val _serverDownload = MutableStateFlow<ServerDownloadPrompt?>(null)
    internal val serverDownload = _serverDownload.asStateFlow()
    private var preparingOriginal: Job? = null

    private val _recovery = MutableStateFlow<RecoveryOffer?>(null)
    internal val recovery = _recovery.asStateFlow()
    @Volatile private var recoveryTicket: Any? = null

    internal fun dismissRecovery() {
        recoveryTicket = null
        _recovery.value = null
    }

    /** Only the tapped, currently displayed installation can offer a dedicated recovery.
     * This preflight is local. No NZB is submitted until the separate confirmation. */
    internal fun offerRecovery(source: StreamSource) {
        dismissServerDownload()
        val permission = com.vortx.android.usenet.RepairOptIn.local.state.value ?: return
        if (!com.vortx.android.usenet.RepairOptIn.local.current(permission)) return
        val native = repo as? NativeCatalogRepository ?: return
        val slot = source.sourceInstallation?.usenetRouteSlot ?: return
        val url = source.usenetUrls.singleOrNull()?.takeIf { it.startsWith("https://") } ?: return
        if (!source.isUsenet || source.usenetServers.isNotEmpty() || source.isTorrent ||
            source.communityJsTransport || ServerDownloads.requiresConsent(source)) return
        val request = sourceRequestFence.currentToken() ?: return
        val detail = (_meta.value as? UiState.Success)?.data ?: return
        if (detail.id != metaId || detail.type != type || detail.hasEpisodeChoices) return
        val episode = when (type) {
            MediaType.MOVIE -> if (request.targetId == null || request.targetId == detail.id) null else return
            MediaType.SERIES -> detail.videos.singleOrNull { it.id == request.targetId } ?: return
            else -> return
        }
        val selection = native.recoverySelection(source, detail.id, episode) ?: return
        val file = com.vortx.android.usenet.NativeNzbTransport.Selection(
            source.fileIdx, source.fileMustInclude, episode?.season, episode?.episode)
        if (file.fileIdx == null && file.fileMustInclude.isNullOrBlank() && episode == null) {
            _downloadNotice.value = "Recovery needs a source that identifies one file."
            return
        }
        val epoch = permission.epoch
        val account = permission.account
        val witness = usenetRoutes.witness(slot)
        val ticket = Any()
        recoveryTicket = ticket
        fun selected() = recoveryTicket === ticket && com.vortx.android.usenet.RepairOptIn.local.current(permission) && witness() &&
            sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
            _selectedEpisodeId.value == request.targetId && (_meta.value as? UiState.Success)?.data === detail &&
            isRouteAdmissionCurrent() && visiblePlayerGroups().any { source in it.streams }
        viewModelScope.launch {
            val prompt = try {
                kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                    val routes = usenetRoutes.capture(slot) ?: return@withContext null
                    val viewer = ServerDownloads.viewer() ?: return@withContext null
                    if (!routes.routes.saved || !selected() || !selection.admit { true }) return@withContext null
                    val authority = com.vortx.android.engine.VortxServer.captureNzbAuthority(app, debridKeys)
                        ?: return@withContext null
                    fun current() = selected() && routes.current() && authority.epoch === epoch &&
                        authority.account == account && authority.valid() && authority.confirmed() &&
                        viewer == permission.viewer && selection.current()
                    if (!current()) return@withContext null
                    RecoveryOffer(detail.name, id, episode, viewer, url, file, authority, selection, permission, ::current)
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) { null }
            if (!selected()) return@launch
            if (prompt == null) {
                _downloadNotice.value = "Recovery needs a compatible local engine and saved unmetered TLS servers."
                dismissRecovery()
            } else _recovery.value = prompt
        }
    }

    internal suspend fun confirmRecovery(
        prompt: RecoveryOffer, original: android.net.Uri, parity: List<android.net.Uri>, digest: String,
    ) {
        if (_recovery.value !== prompt) return
        val saved = try {
            kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                prompt.confirm(app, original, parity, digest)
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Exception) { false }
        val current = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            runCatching(prompt.current).getOrDefault(false)
        }
        if (_recovery.compareAndSet(prompt, null)) {
            recoveryTicket = null
            if (!current) return
            _downloadNotice.value = if (saved) "Verified copy saved in Downloads."
                else "No copy saved. Check engine support, the selected files, checksum, server access and available space."
        }
    }

    /** The shortcut only projects already displayed rows for the selected foreground request. */
    internal suspend fun currentServerCopies(target: String?, rows: List<StreamSource>): Set<StreamSource> {
        val native = repo as? NativeCatalogRepository ?: return emptySet()
        val detail = (_meta.value as? UiState.Success)?.data ?: return emptySet()
        val request = sourceRequestFence.currentToken() ?: return emptySet()
        val viewer = PlaybackOwnerEpoch.capture() ?: return emptySet()
        if (detail.id != metaId || detail.type != type || detail.hasEpisodeChoices) return emptySet()
        val episode = when (type) {
            MediaType.MOVIE -> if (target == null || target == detail.id) null else return emptySet()
            MediaType.SERIES -> detail.serverEpisode(target) ?: return emptySet()
            else -> return emptySet()
        }
        fun current() = request.targetId == target && _selectedEpisodeId.value == target &&
            PlaybackOwnerEpoch.isCurrent(viewer) && isRouteAdmissionCurrent() &&
            sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
            (_meta.value as? UiState.Success)?.data === detail
        if (!current()) return emptySet()
        val eligible = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Default) {
            native.currentServerCopies(detail.id, episode, rows)
        }
        return if (current()) eligible else emptySet()
    }

    internal fun dismissServerDownload() {
        dismissRecovery()
        dismissPeerDownload()
        preparingOriginal?.cancel()
        preparingOriginal = null
        _serverDownload.value = null
    }

    internal fun confirmServerDownload(prompt: ServerDownloadPrompt, resume: Boolean) {
        if (!_serverDownload.compareAndSet(prompt, null) || !prompt.current() || resume && !prompt.canResume) return
        _downloadNotice.value = DownloadManager.startOriginal(prompt.offer, prompt.partial, resume, prompt.current)
    }

    private fun offerServerDownload(source: StreamSource) {
        val detail = (_meta.value as? UiState.Success)?.data ?: return
        val request = sourceRequestFence.currentToken() ?: return
        if (detail.id != metaId || detail.type != type || detail.hasEpisodeChoices) return
        val episode = when (type) {
            MediaType.MOVIE -> if (request.targetId == null || request.targetId == detail.id) null else return
            MediaType.SERIES -> detail.videos.singleOrNull { it.id == request.targetId } ?: return
            else -> return
        }
        val viewer = PlaybackOwnerEpoch.capture() ?: return
        fun selected() = PlaybackOwnerEpoch.isCurrent(viewer) && isRouteAdmissionCurrent() &&
            (_meta.value as? UiState.Success)?.data === detail &&
            sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
            request.targetId == _selectedEpisodeId.value && visiblePlayerGroups().any { source in it.streams }
        if (!selected()) return
        val original = (repo as? NativeCatalogRepository)?.serverOriginal(source, episode)
        val offer = original?.let { ServerDownloads.select(it, episode, id, detail.name) }
        if (offer == null || original == null) {
            _downloadNotice.value = ServerDownloads.UNAVAILABLE
            return
        }
        val previous = offer.previous
        if (previous != null && previous.state !in setOf(DownloadState.PAUSED, DownloadState.FAILED)) {
            _downloadNotice.value = downloadNoticeFor(previous)
            return
        }
        fun current() = selected() && original.current() && offer.grant.live() &&
            DownloadStore.record(offer.row.id) === offer.previous
        preparingOriginal = viewModelScope.launch {
            val partial = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                DownloadStore.serverPartialSize(offer.row)
            }
            if (!current()) return@launch
            if (partial == null) _downloadNotice.value = "Couldn’t verify the local download file."
            else _serverDownload.value = ServerDownloadPrompt(offer, partial, ::current)
        }
    }

    /// Pin state for the sources UI (#15): the resolved effective pin (entry-first, drives the per-row
    /// "Pinned" badge via [SourcePinStore.matches]) plus whether an entry / global pin exists (drives which
    /// Unpin items the long-press menu offers). Refreshed after every pin mutation, the StateFlow analogue
    /// of Apple's `@ObservedObject pinStore` re-rendering the rows.
    data class PinUi(
        val resolved: ResolvedPin? = null,
        val hasEntry: Boolean = false,
        val hasGlobal: Boolean = false,
    )

    private val _pinUi = MutableStateFlow(PinUi())
    val pinUi: StateFlow<PinUi> = _pinUi.asStateFlow()

    /// The noun the pin menu uses for the entry scope ("show" / "movie"). Apple `SourcePinContext.entryNoun`.
    val pinEntryNoun: String get() = if (type == MediaType.SERIES) "show" else "movie"

    /// A detail-screen-only source preference. It is cleared when this ViewModel is recreated and never
    /// writes through to [trackPrefs], unlike the player track picker.
    private val _sourceAudioLanguageHint = MutableStateFlow<String?>(null)
    val sourceAudioLanguageHint: StateFlow<String?> = _sourceAudioLanguageHint.asStateFlow()

    /// Whether Smart Source Selection auto-pick is on (Settings > Sources). The screen reads it to open the
    /// sources section on an episode tap, so backing out of the auto-picked player reveals the full list
    /// (Apple's escape hatch).
    val autoPickEnabled: Boolean get() = sourcePrefs.autoPickBest

    /// The last ranking context pushed to [sourceModel], kept so a pin edit can re-push the SAME scope
    /// (episode/continuity/contentId) with only the pin + prefs refreshed, re-ranking the open list.
    private var lastCtx: SourceListModel.Context? = null

    /// The immutable source-selection identity currently allowed to publish.  This advances for episode,
    /// profile, refresh, and transient audio changes; a matching title/episode is not enough to authorize a
    /// stale assembly because the ranking preferences may have changed underneath it.
    @Volatile
    private var sourceSelectionRevision = DetailSourceSelectionRevision(0L, null)

    /// Smart Source Selection auto-pick once-latch: armed when the viewer TAPS an episode while
    /// [SourcePreferencesStore.autoPickBest] is on (never on the initial programmatic selection), consumed
    /// exactly once when that episode's add-on groups land. Apple's `didAutoPick` latch inverted
    /// (iOSDetailView.swift:3433: fires once per episode-page appearance, viewer opt-in only).
    /// [playNextEpisode] arms the SAME latch (unconditionally: an accepted auto-advance must play whether
    /// or not the Smart Source setting is on), together with [pendingAdvanceHint] below.
    private val autoPickIntent = DetailAutoPickIntent()
    private var pendingAutoPick: Boolean
        get() = autoPickIntent.isArmed
        set(value) { autoPickIntent.setArmed(value) }

    /// The source of the last play kicked from this page, remembered so an auto-advance can carry its
    /// quality signature + bingeGroup into the NEXT episode's pick (the ranking's continuity/binge
    /// bonuses: same release family, no quality jump mid-binge). Never read outside auto-advance.
    @Volatile private var lastPlayedSource: StreamSource? = null
    private var lastProviderRenewal: ProviderRenewal? = null

    // A published URL is only a candidate. The player host acknowledges the exact mount it accepted.
    private class AcceptedMount(
        val source: StreamSource,
        val playable: Playable,
        val owner: ContinueWatchingOwner,
        val access: AutomaticAccess,
        val file: StreamRanking.EpisodeFile,
        val deliveries: EpisodeDeliveries?,
        var height: Int = 0,
        var decodedClass: Int = 0,
        var heardLanguage: ((Playable) -> String?)? = null,
        var repairLanguage: ((Playable) -> String?)? = null,
    ) {
        val confirmedEnglish get() = heardLanguage?.let { read -> { video: Playable -> read(video) == "en" } }
        fun repairVoice() = (repairLanguage ?: heardLanguage)?.invoke(playable)
        val redirects = EpisodeRedirectConflicts()
        var relistedOrigin: DirectRepairOrigin? = null

        // A direct file is evidence of the watched release, never authority to use a
        // provider. A new episode can start a fresh lookup under the current key set.
        fun canRelistDirect(current: AutomaticAccess) =
            access.profile === current.profile && current.credentialRevision >= 0 &&
                !source.isUsenet && !source.isTorrent && source.canRepeatDirectSelection() &&
                playable.providerRenewal == null && playable.privateSession == null &&
                playable.transportUrl == null && !playable.isTorrent && playable.providerIsCurrent()
    }
    private val continueMount = com.vortx.android.home.ContinueWatchingMount(continueWatchingAdmission)
    internal fun captureContinueWatchingExit() = continueMount.captureExit()
    private var acceptedMount: AcceptedMount? = null
    private var sourcePresentation: SourcePresentation? = null
    private var pendingMount: AcceptedMount? = null
    private val failedRows = FailedReleaseRows()

    // Only an admitted player receipt proves playback. A label, click, Ready result,
    // automatic retry or change of player is never evidence that a file played.
    internal val sourceObservations = SourceObservations(
        current = ::sourceObservationOwner,
        failureSource = { video -> sourcePresentation?.failedRow(video)?.also(ReleaseIndicators.current::forget) },
    )

    private fun sourceObservationOwner(): SourceObservationOwner? {
        val request = sourceRequestFence.currentToken() ?: return null
        val profiles = ProfileStore.sharedOrNull() ?: return null
        if (profiles.active?.isKids != false || seriesViewer == null || seriesAccess() !== seriesViewer ||
            !isRouteAdmissionCurrent() || !sourceRequestFence.accepts(request, profiles.activeProfileId) ||
            request.targetId != _selectedEpisodeId.value || sourcePublicationBridge.isRevoked(request)) return null
        val owner = repo.continueWatchingOwner()
        if (owner.profileId != request.profileId) return null
        return SourceObservationOwner(request.generation, owner.revision, DebridKeys.credentialRevision.value)
    }

    private fun automaticAccess(): AutomaticAccess? {
        val profile = ProfileStore.sharedOrNull()?.preparedPlaybackAccess ?: return null
        val language = playbackAudioPreference.languages(_sourceAudioLanguageHint.value, trackPrefs.current.audioLanguages)
            .firstOrNull()?.let { com.vortx.android.player.playbackAudioLanguage(it) }
        return AutomaticAccess(profile, playbackAudioPreference.revision, language, debridKeys.currentCredentialRevision())
    }

    private fun mounted(source: StreamSource, playable: Playable,
                        verified: List<StreamSource> = emptyList(), opening: Playable? = null): AcceptedMount? {
        if (source.sourceInstallation == null || source.nativePlaybackToken.isNullOrBlank() ||
            playable.mountIdentity == null || playable.watchPartyVideoId != (_selectedEpisodeId.value ?: id)) return null
        val context = playable.playbackContext ?: return null
        val owner = repo.continueWatchingOwner()
        if (context.nativeSessionRevision != owner.revision || context.owner.profileId != owner.profileId ||
            context.videoId != playable.watchPartyVideoId) return null
        val access = automaticAccess() ?: return null
        val request = sourceRequestFence.currentToken()
        val publication = sourcePublicationBridge.publicationId(request)
        val previous = acceptedMount?.takeIf {
            playable.bingeMeasuredHeight != null && it.owner == owner && it.access.accepts(access) &&
                it.source.sourceInstallation === source.sourceInstallation
        }
        val carried = previous?.let {
            it.deliveries?.carry(it.source, source, it.playable.watchPartyVideoId, playable.watchPartyVideoId,
                request, publication)
        }
        val file = StreamRanking.episodeFile(source).retaining(previous?.takeIf {
            carried != null || !source.bingeGroup.isNullOrBlank() && it.source.bingeGroup == source.bingeGroup
        }?.file)
        val deliveries = when {
            playable.inheritedAudioIntent?.requireDecodedMain != true -> null
            source in verified -> publication?.let { EpisodeDeliveries(it, verified, request, opening) }
            else -> carried
        }
        return AcceptedMount(source, playable, owner, access, file, deliveries,
            playable.bingeMeasuredHeight ?: 0, playable.bingeQualityFloor ?: 0)
    }

    fun acceptPlayerMount(playable: Playable, localCard: MetaItem? = null) {
        if (playable.privateSession != null) return
        val pending = pendingMount
        if (pending != null && pending.playable.mountIdentity !== playable.mountIdentity) return
        pendingMount = null
        acceptedMount = pending?.takeIf {
            it.playable.watchPartyVideoId == playable.watchPartyVideoId && it.playable.url == playable.url &&
                it.owner == repo.continueWatchingOwner() && it.access.accepts(automaticAccess()) && playable.providerIsCurrent()
        }
        val mount = acceptedMount ?: return
        if (localCard == null) {
            if (continueMount.picker != null && playable.userForcedSource && !playable.isTrailer) {
                val ready = _playback.value as? Playback.Ready ?: return
                if (ready.playable === playable && ready.isAdmitted()) {
                    continueMount.acceptPick(sourceRequestFence.currentToken(), mount.access.profile)
                }
            }
            return
        }
        if (localCard !== continueWatchingCard || localCard.type != MediaType.SERIES ||
            localCard.id != id || liveStation != null || queueAdmission != null || seriesMix != null ||
            (_playback.value as? Playback.Ready)?.playable !== playable || repo !is NativeCatalogRepository) return
        val owner = mount.owner
        val visibility = com.vortx.android.home.ContinueWatchingVisibility(localCard) { repo.livePolicy(owner) }
        continueMount.accept(localCard, mount.access.profile) {
            val detail = (_meta.value as? UiState.Success)?.data
            !titleWithdrawn && sourceSwitchCommitGate.isValid() && detail != null && detail.id == metaId &&
                detail.type == type && visibility.allows(detail) &&
                (_meta.value as? UiState.Success)?.data === detail
        }
    }

    /** A parent detail or a pending retry must never provide a release hint for another mount. */
    internal fun partyAcceptedSource(playable: Playable): StreamSource? = acceptedMount?.takeIf {
        playable.privateSession == null && playable.mountIdentity != null && playable.mountIdentity === it.playable.mountIdentity &&
            playable.watchPartyVideoId == it.playable.watchPartyVideoId && playable.url == it.playable.url &&
            it.owner == repo.continueWatchingOwner() && playable.providerIsCurrent() && isRouteAdmissionCurrent()
    }?.source

    // An already playing provider file can move to another completed copy of the
    // same episode. A new play gesture, provider or local NZB route is never implied.
    private class PlayingProvider(
        val source: StreamSource,
        val service: DebridService,
        val open: EpisodePlaybackAccess,
        val episode: Episode,
        val detail: MetaDetail,
        val current: () -> Boolean,
    )

    private inner class AutomaticChoice(
        val mount: AcceptedMount,
        val proof: WatchedRelease,
        val access: AutomaticAccess,
        val target: String,
        val exactRetry: Boolean,
        private val deliberate: Boolean,
        private val observedEnglish: ((Playable) -> Boolean)?,
        private val picked: ManualEpisodeTarget?,
        private val heard: String?,
        wantedLanguage: String?,
        private val playingAudio: PlaybackAudioIntent?,
    ) {
        private val advancePlan = episodeAdvance
        private val sameEpisode = target == proof.target
        private val allowsCompleteRelease get() = ProfileStore.sharedOrNull()?.active?.let { profile ->
            !profile.isKids || proof.stableDirectGroup && (!sameEpisode || deliveries != null) ||
                proof.providerEpisode && !sameEpisode
        } == true
        // A refreshed mount may only move forward through that reply's verified copies.
        val renewed = sameEpisode && renewedDeliveryMount != null && renewedDeliveryMount === mount.playable.mountIdentity
        val deliveries = mount.deliveries.takeIf {
            sameEpisode && proof.stableDirectGroup && (sourcePresentation?.progressOwner == null || renewed)
        }
        private val measuredClass = mount.decodedClass
        private val preferredAudioOnly = playbackSourcePreferences().preferredAudioOnly
        val inheritedAudioIntent = playingAudio ?: playbackAudioPreference.inherited(proof.language ?: wantedLanguage,
            proof.verifiedEpisodeGroup && (proof.observedOnly || mount.playable.inheritedAudioIntent?.requireDecodedMain == true))
            ?.let { intent ->
                if (sameEpisode) mount.access.reopening(access, mount.playable.inheritedAudioIntent, intent, preferredAudioOnly)
                else intent
            }
        fun inheritedAudioIntentFor(row: StreamSource) = if (deliveries == null) inheritedAudioIntent
            else proof.retryIntent(row, inheritedAudioIntent)
        fun qualityFloor(sticky: Int?): Int = maxOf(measuredClass, sticky ?: 0)
        fun retryFloor() = if (deliveries != null) qualityFloor(continuationFloor()) else continuationFloor()

        fun current(): Boolean {
            if (acceptedMount !== mount || mount.height != proof.measuredHeight || mount.decodedClass != measuredClass ||
                inheritedAudioIntent == null || preferredAudioOnly != playbackSourcePreferences().preferredAudioOnly ||
                !access.acceptsOnline(automaticAccess(), playbackOnline()) || !isRouteAdmissionCurrent() ||
                mount.owner != repo.continueWatchingOwner() || !mount.playable.providerIsCurrent()) return false
            if (heard != null && mount.heardLanguage?.invoke(mount.playable) != heard) return false
            if (deliveries != null) {
                val request = sourceRequestFence.currentToken()
                if (!renewed && sourcePresentation?.progressOwner != null ||
                    !deliveries.owns(request, sourcePublicationBridge.publicationId(request))) return false
            }
            if (proof.observedOnly && (!proof.verifiedEpisodeGroup && observedEnglish?.invoke(mount.playable) != true ||
                    !titleActionsAllowed || sourcePresentation?.progressOwner == null && deliveries == null ||
                    !allowsCompleteRelease)) return false
            val selected = _selectedEpisodeId.value ?: id
            if (sameEpisode) return picked == null && selected == target
            if (!mount.redirects.permits(target)) return false
            if (selected != proof.target && selected != target) return false
            val detail = (_meta.value as? UiState.Success)?.data ?: return false
            if (picked != null) return proof.verifiedEpisodeGroup && canCheckComplete &&
                picked.accepts(detail, proof.target, target)
            val videos = detail.videos
            if (advancePlan != null) return episodeAdvance === advancePlan &&
                advancePlan.accepts(videos, proof.target, target, deliberate)
            return episodeAdvance == null && automaticSuccessor(videos, proof.target)?.id == target
        }

        fun eligible(groups: List<StreamGroup>): List<StreamGroup> {
            if (picked != null || !current()) return emptyList()
            val now = System.nanoTime() / 1_000_000L
            val next = if (sameEpisode) null else (_meta.value as? UiState.Success)?.data?.videos
                ?.singleOrNull { it.id == target } ?: return emptyList()
            val releases = UsenetReleaseMemory.installed()?.snapshot() ?: _releaseMemory.value
            if (!exactRetry && deliveries != null) {
                val request = sourceRequestFence.currentToken() ?: return emptyList()
                val prefs = playbackSourcePreferences()
                // Retiring the optional pool removes its rows only. Check both ends of
                // the retry against the current reply from the installed add-on.
                val publication = sourcePublicationBridge.publicationId(request)
                if (request.targetId != target || !sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) ||
                    !sourcePublicationBridge.permitsResume(request, publication, groups, proof.source) ||
                    prefs.isKids && !StreamRanking.passesUserFilters(proof.source, prefs)) return emptyList()
                val visible = StreamRanking.applyUserFilters(groups, prefs)
                return deliveries.next(proof.source, publication, visible, pin = currentPin()) { row ->
                    !sourcePublicationBridge.permitsResume(request, publication, visible, row) ||
                        !proof.permitsRetryAudio(row, mount.playable.episodeTitle, prefs, inheritedAudioIntent) ||
                        failedRows.contains(target, row, now) ||
                        StreamRanking.releaseVerdict(row, releases) == UsenetReleaseMemory.Verdict.DEAD ||
                        !StreamRanking.admitsBingeSource(row, bingePreference(), keepInstantSource = true)
                }
            }
            return proof.eligible(groups, next, DebridKeys.credentialRevision.value, releases,
                reopening = inheritedAudioIntent.takeIf { exactRetry }, playingCopy = !exactRetry && playingAudio != null) { row ->
                val sameRow = row.nativePlaybackToken == proof.source.nativePlaybackToken ||
                    sameEpisode && row.url != null && row.url == proof.source.url &&
                        row.copy(nativePlaybackToken = proof.source.nativePlaybackToken) == proof.source
                (sameEpisode && sameRow != exactRetry) || failedRows.contains(target, row, now)
            }
        }

        var repair: PlayingProvider? = null
            private set

        fun providerReplacement(): StreamSource? {
            if (!sameEpisode || exactRetry || !proof.providerEpisode || !current() ||
                !titleActionsAllowed || !playbackOnline() || sourcePresentation?.progressOwner == null) return null
            val request = sourceRequestFence.currentToken() ?: return null
            if (request.targetId != target || partySettlement.value !== request) return null
            val publication = sourcePublicationBridge.publicationId(request) ?: return null
            val detail = (_meta.value as? UiState.Success)?.data ?: return null
            val episode = proof.mountedEpisode(detail) ?: return null
            val owner = debridKeys.ownerToken() ?: return null
            val revision = debridKeys.currentCredentialRevision()
            val service = proof.playingProviderService(mount.playable, owner, revision) ?: return null
            val plan = if (proof.source.isTorrent) torrentRoutePlan() ?: return null else null
            val prefs = playbackSourcePreferences()
            val settings = SourceSettingsRevision.revision.value
            val audio = playingAudio ?: return null
            val open = EpisodePlaybackAccess(providerOwner = mount.owner, mainAudio = audio,
                owns = { it.owner == owner && it.profile == request.profileId && it.revision == revision },
                existing = { it.owner == owner && it.profile == request.profileId && it.revision == revision },
                cloud = { row -> row.torrentRouteHash()?.let { plan?.service(it, row) } == service })
            val raw = sourcePublicationBridge.currentGroups(request) ?: return null
            val visible = visiblePlayerGroups()
            val release = UsenetReleaseMemory.installed()?.snapshot() ?: _releaseMemory.value
            val now = System.nanoTime() / 1_000_000L
            val sticky = bingePreference()
            fun blocked(row: StreamSource) = failedRows.contains(target, row, now) ||
                handleOf(row) in failedHandlesByTarget[target].orEmpty() ||
                !StreamRanking.admitsBingeSource(row, sticky, keepInstantSource = true, allowDebridResolution = row.isTorrent)
            val row = proof.playingProviderCopies(raw, visible, detail, episode, prefs, release, open, service,
                ::blocked).firstOrNull() ?: return null
            fun admitted(): Boolean {
                if (!current() || sourceRequestFence.currentToken() !== request || partySettlement.value !== request ||
                    (_meta.value as? UiState.Success)?.data !== detail || !isActionOwnerCurrent(owner) ||
                    revision != debridKeys.currentCredentialRevision() || plan?.isCurrent() == false ||
                    settings != SourceSettingsRevision.revision.value || playbackSourcePreferences().cacheTag != prefs.cacheTag ||
                    proof.playingProviderService(mount.playable, owner, revision) != service || blocked(row)) return false
                val live = visiblePlayerGroups()
                return sourcePublicationBridge.permitsResume(request, publication, live, row) &&
                    StreamRanking.releaseVerdict(row, UsenetReleaseMemory.installed()?.snapshot() ?: _releaseMemory.value) !=
                        UsenetReleaseMemory.Verdict.DEAD
            }
            if (!admitted()) return null
            repair = PlayingProvider(row, service, open, episode, detail, ::admitted)
            return row
        }

        fun accepts(row: StreamSource, groups: List<StreamGroup> = visiblePlayerGroups()): Boolean =
            repair?.let { it.source === row && it.current() }
                ?: (eligible(groups).singleOrNull()?.streams?.singleOrNull() == row)

        fun permits(row: StreamSource, video: Playable): Boolean {
            repair?.let {
                return it.source === row && it.current() &&
                    proof.permitsPlayingProvider(row, video, it.detail, it.episode, it.open, it.service)
            }
            if (!proof.permits(video)) return false
            if (deliveries == null) return true
            val detail = (_meta.value as? UiState.Success)?.data ?: return false
            val episode = proof.mountedEpisode(detail) ?: return false
            return video.matchesDirectEpisode(row, episode, detail, mount.owner)
        }

        fun freshCandidates(raw: List<StreamGroup>, shown: List<StreamGroup>, detail: MetaDetail, next: Episode,
                            prefs: com.vortx.android.sources.SourcePrefsSnapshot, heard: Boolean,
                            open: EpisodePlaybackAccess? = null): List<StreamSource> {
            if (!current() || next.id != target || inheritedAudioIntent?.role != PlaybackAudioIntent.Role.MAIN ||
                (_meta.value as? UiState.Success)?.data?.id != detail.id || detail.type != type ||
                prefs.cacheTag != playbackSourcePreferences().cacheTag) return emptyList()
            val now = System.nanoTime() / 1_000_000L
            val verified = proof.freshEpisode(raw, shown, detail, next, prefs, heard,
                UsenetReleaseMemory.installed()?.snapshot() ?: _releaseMemory.value, picked, open,
                plan = advancePlan, deliberate = deliberate, pin = currentPin()) { row ->
                failedRows.contains(target, row, now) || handleOf(row) in failedHandlesByTarget[target].orEmpty()
            }
            val sticky = bingePreference()
            return verified.flatMap { it.streams }.filter {
                it.isFeatureCandidate && StreamRanking.admitsBingeSource(it, sticky, keepInstantSource = !proof.stablePeerGroup,
                    allowDebridResolution = proof.stablePeerGroup && open?.held?.invoke(it) == true ||
                        (proof.providerEpisode || proof.stableDirectGroup) && it.isTorrent && open?.cloud?.invoke(it) == true)
            }
        }

        fun preparedGroups(raw: List<StreamGroup>, ctx: SourceListModel.Context): List<StreamGroup> =
            eligible(SourceListModel.displayGroups(raw, ctx))

        // A provider may label the watched audio and still use a different group for every file.
        // Only a live receipt can bridge that gap, under the same restrictions as a cold refresh.
        val canCheckComplete get() = (proof.verifiedEpisodeGroup || observedEnglish != null && proof.language == "en") &&
            titleActionsAllowed && sourcePresentation?.progressOwner != null && allowsCompleteRelease

        fun completeCandidates(raw: List<StreamGroup>, ctx: SourceListModel.Context,
                               detail: MetaDetail, next: Episode, live: EpisodePlaybackAccess? = null): List<StreamSource> {
            if (!canCheckComplete || proof.stablePeerGroup) return emptyList()
            val heard = observedEnglish?.invoke(mount.playable) == true
            if (!proof.stableDirectGroup && !heard) return emptyList()
            val shown = SourceListModel.displayGroups(raw, ctx)
            if (eligible(shown).isNotEmpty()) return emptyList()
            return freshCandidates(raw, shown, detail, next, ctx.prefs, heard, live)
        }

        fun acceptsPrepared(prepared: PreparedEpisode): Boolean {
            val publication = prepared.completePublication
            val raw = prepared.preparation.groups
            if (publication == null) return !proof.observedOnly && accepts(prepared.source, raw)
            if (publication != prepared.preparation.sourcePublicationId ||
                prepared.preparation.owner != mount.owner || !prepared.preparation.isCurrent()) return false
            val detail = (_meta.value as? UiState.Success)?.data ?: return false
            val next = detail.automaticEpisode(target) ?: return false
            val ctx = preparationDisplay(detail, next, playbackSourcePreferences(), PlaybackBehaviorSettings.directLinksOnly(app))
            return prepared.source in completeCandidates(raw, ctx, detail, next) &&
                prepared.playable.matchesDirectEpisode(prepared.source, next, detail, mount.owner)
        }

        fun readyForAdvance(update: StreamLoadUpdate, episode: Episode, ctx: SourceListModel.Context,
                            live: EpisodePlaybackAccess? = null): Boolean {
            // Title matching can fall back across groups. Wait for its full input in that mode.
            if (episode.id != target || ctx.titleMatchThreshold != 0 || ctx.prefs.isKids) return false
            return update.readyForAdvance(episode, proof.source.sourceInstallation) { groups ->
                if (proof.stableDirectGroup) {
                    val detail = (_meta.value as? UiState.Success)?.data ?: return@readyForAdvance null
                    completeCandidates(groups, ctx, detail, episode, live).firstOrNull()
                } else {
                    val matching = eligible(groups)
                    SourceListModel.displayGroups(matching, ctx).singleOrNull()?.streams?.singleOrNull()
                }
            }
        }
    }

    private fun automaticChoice(target: String, exactRetry: Boolean = false, deliberate: Boolean = false,
                                observedEnglish: ((Playable) -> Boolean)? = null,
                                picked: ManualEpisodeTarget? = null, retryOpening: Boolean = false): AutomaticChoice? {
        if ((_meta.value as? UiState.Success)?.data?.hasEpisodeChoices == true) return null
        val mount = acceptedMount ?: return null
        val access = automaticAccess() ?: return null
        // A deliberate audio selection may change the wanted track. Every subsequent await fences that intent.
        if (!mount.access.sameOwner(access) && (exactRetry || target == mount.playable.watchPartyVideoId ||
                !mount.canRelistDirect(access))) return null
        val heard = mount.heardLanguage?.invoke(mount.playable)
        val playingAudio = mount.access.playingAudio(access, mount.playable, target, heard, playbackSourcePreferences())
        val wanted = playingAudio?.language ?: mount.access.carriedLanguage(access, mount.playable)
            ?: playbackAudioPreference.language ?: heard ?: mount.access.retryLanguage(access, target, mount.playable)
            ?: WatchedRelease.reportedLanguage(mount.source) ?: access.language
        // Reopening the same exact native row after the list was reissued needs the new binding.
        // Keep the old mounted file as the witness for every other candidate.
        val current = if (exactRetry) reboundDirect(mount.source) else null
        val opening = if (retryOpening && !exactRetry && target == mount.playable.watchPartyVideoId &&
            sourcePresentation?.progressOwner == null && mount.access.accepts(access)) {
            val request = sourceRequestFence.currentToken()
            mount.deliveries?.witness(mount.source, mount.playable, request, sourcePublicationBridge.publicationId(request))
        } else null
        val proof = WatchedRelease.capture(current ?: mount.source, opening ?: mount.playable, mount.height, wanted,
            DebridKeys.credentialRevision.value, mount.decodedClass, mount.file,
            observedEnglish = observedEnglish?.invoke(mount.playable) == true,
            advancingTo = target.takeUnless { exactRetry || retryOpening }) ?: return null
        if (opening != null && !proof.stableDirectGroup) return null
        return AutomaticChoice(mount, proof, access, target, exactRetry, deliberate, observedEnglish, picked, heard, wanted, playingAudio)
            .takeIf { it.current() }
    }

    private fun automaticChoiceForAdvance(target: String?, deliberate: Boolean = false,
                                          observedEnglish: ((Playable) -> Boolean)? = null): AutomaticChoice? =
        target?.let { automaticChoice(it, deliberate = deliberate, observedEnglish = observedEnglish) }
            ?.takeIf { it.proof.target != target }

    private fun reboundDirect(source: StreamSource, visible: List<StreamGroup> = visiblePlayerGroups()): StreamSource? {
        val request = sourceRequestFence.currentToken() ?: return null
        if (!ownsSourceTarget(request)) return null
        return sourcePublicationBridge.rebound(request, source, visible)?.takeIf {
            StreamRanking.passesUserFilters(it, playbackSourcePreferences())
        }
    }

    private fun visiblePlayerGroups(): List<StreamGroup> = sourcePublicationBridge.visibleGroups(
        sourceRequestFence.currentToken(), (_streams.value as? UiState.Success)?.data.orEmpty())

    internal fun animeReleaseAccess(shown: UiState<List<StreamGroup>>, selected: String?): AnimeReleaseAccess? {
        if (!titleActionsAllowed || shown !is UiState.Success || shown.data.isEmpty()) return null
        val epoch = seriesOwner ?: return null
        val lifetime = viewModelScope.coroutineContext[Job] ?: return null
        val request = sourceRequestFence.currentToken() ?: return null
        val detail = (_meta.value as? UiState.Success)?.data ?: return null
        if (detail.type != type || request.targetId != selected) return null
        val target = animeReleaseTarget(detail, selected) ?: return null
        val owner = LastStreamStore.confirmedOwner()?.takeIf { it.isNotBlank() } ?: return null
        val profiles = ProfileStore.sharedOrNull() ?: return null
        val access = profiles.preparedPlaybackAccess ?: return null
        val slot = profiles.activeKeychainAccount
        fun current() = lifetime.isActive && PlaybackOwnerEpoch.isCurrent(epoch) && isRouteAdmissionCurrent() &&
            owner == LastStreamStore.confirmedOwner() && profiles.preparedPlaybackAccess === access &&
            profiles.activeKeychainAccount == slot &&
            profiles.active?.isKids == false && sourceRequestFence.accepts(request, profiles.activeProfileId) &&
            _selectedEpisodeId.value == selected && _streams.value === shown &&
            (_meta.value as? UiState.Success)?.data === detail && detail.id == metaId
        if (!current()) return null
        val key = animeViewerKey(owner, request.profileId, slot)
        return AnimeReleaseAccess(key, target, request, ::current).takeIf { current() }
    }

    // Manual options have already been deduplicated and capped. Neither operation can hide an eligible sibling.
    fun admittedAutomaticSwitches(): List<StreamSource> {
        val choice = automaticChoice(_selectedEpisodeId.value ?: id) ?: return emptyList()
        if (choice.mount.playable.inheritedAudioIntent?.requireDecodedMain == true && choice.deliveries == null)
            return emptyList()
        return choice.eligible(visiblePlayerGroups()).singleOrNull()?.streams.orEmpty()
    }

    /** Open a denied next target for an explicit choice. This never arms Smart Source or starts playback. */
    fun showEpisodeSources(episodeId: String) {
        val detail = (_meta.value as? UiState.Success)?.data ?: return
        val target = detail.videos.singleOrNull { it.id == episodeId } ?: return
        if (!isRouteAdmissionCurrent()) return
        pendingAutoPick = false
        pendingAdvanceHint = null
        _selectedSeason.value = target.season
        explicitManualEpisodeId = target.id
        selectEpisode(target.id, userTap = false)
        sourceRequestFence.currentToken()?.let { request ->
            val picked = com.vortx.android.home.ContinueWatchingEpisode(detail.id, target)
            continueMount.chooseEpisode(request) { token ->
                val shown = (_meta.value as? UiState.Success)?.data
                token.targetId == target.id && _selectedEpisodeId.value == target.id &&
                    sourceRequestFence.accepts(token, sourceSticky.currentProfileId()) &&
                    picked.accepts(shown)
            }
        }
        _episodeBrowseAnchor.value = EpisodeBrowseAnchor(target.id, ++episodeBrowseRevision, showSources = true)
    }

    // An automatic first pick may not have a manually saved release. Follow the accepted playback.
    // [continuation] marks an in-player binge continuation, the only playback the decoded check judges.
    // [label] caps how far an automatic picture may lift the floor; [reanchored] marks a fresh automatic start
    // on another add-on or release, whose label floor the picture actually watched replaces.
    private class BingeAnchor(
        var request: SourceRequestFence.Token,
        val token: SeriesSourceSticky.WriteToken,
        val url: String,
        val explicit: Boolean,
        val continuation: Boolean,
        var choice: SeriesSourceSticky.Preference,
        val label: Int? = null,
        val reanchored: Boolean = false,
    )
    private var bingeAnchor: BingeAnchor? = null

    /// One-shot next-episode ranking hint (continuity signature to bingeGroup of the just-finished play),
    /// consumed with [pendingAutoPick] when the advanced-to episode's add-on groups land. Null for a
    /// Smart-Source episode tap, whose auto-pick stays exactly as it was.
    @Volatile private var pendingAdvanceHint: Pair<String?, String?>? = null

    private val randomEpisodePicker = RandomEpisodePickModel(
        scope = viewModelScope,
        currentOwner = ::currentRandomEpisodeAccess,
        readDetail = {
            val cached = repo.peekMeta(type, metaId)
            val shown = (_meta.value as? UiState.Success)?.data
            shown?.takeIf { cached != null && !it.hasEpisodeChoices && it.type == cached.type &&
                it.id == cached.id && it.videos == cached.videos && it.watchedVideoIds == cached.watchedVideoIds }
        },
        currentEpisodeId = { _selectedEpisodeId.value },
    )
    internal val randomEpisodePickState get() = randomEpisodePicker.state
    @Volatile private var randomEpisodePlayLease: RandomEpisodePlaybackLease<RandomEpisodeAccess>? = null

    private fun currentRandomEpisodeAccess(): RandomEpisodeAccess? {
        val detail = (_meta.value as? UiState.Success)?.data ?: return null
        if (!canUseEpisodeChoices(detail)) return null
        val store = ProfileStore.sharedOrNull() ?: return null
        val selection = store.preparedPlaybackAccess ?: return null
        val sources = sourceSelection() ?: return null
        val owner = runCatching { repo.continueWatchingOwner() }.getOrNull() ?: return null
        val access = RandomEpisodeAccess.capture(
            owner, store.active, store.needsPicker, metaId, sourceSticky.currentProfileId(), isRouteAdmissionCurrent(),
            selection, sources,
        ) ?: return null
        return access.takeIf {
            store.preparedPlaybackAccess === selection && sources.sameSource(sourceSelection()) &&
                repo.continueWatchingOwner() == owner && metaId == access.effectiveMetaId
        }
    }

    private fun acceptsRandomEpisodePlayback(lease: RandomEpisodePlaybackLease<RandomEpisodeAccess>): Boolean =
        randomEpisodePlayLease === lease && lease.accepts(
            currentOwner = currentRandomEpisodeAccess(),
            currentRequest = sourceRequestFence.currentToken(),
            selectedEpisodeId = _selectedEpisodeId.value,
            currentDetail = (_meta.value as? UiState.Success)?.data,
            now = Instant.now(),
        )

    /** Nulling the random witness also revokes the resolver fence before cooperative cancellation. */
    private fun retireRandomEpisodePlayback() {
        if (randomEpisodePlayLease == null) return
        randomEpisodePlayLease = null
        pendingAutoPick = false
        pendingAdvanceHint = null
        episodeBudgetJob?.cancel()
        automaticEpisodeBudget = null
        cancelPlaybackResolveForSourceTargetInvalidation()
    }

    internal fun clearRandomEpisodePick() {
        randomEpisodePicker.invalidate()
        retireRandomEpisodePlayback()
    }

    internal fun configureRandomEpisode(options: EpisodeShuffleOptions) {
        retireRandomEpisodePlayback()
        randomEpisodePicker.configure(options)
    }

    internal fun pickRandomEpisode(shown: MetaDetail, filters: EpisodeChoiceSnapshot) {
        val exclusions = filters.shuffleExclusionsOrNull() ?: return
        fun current() = canUseEpisodeChoices(shown) && filters.current()
        if (!current()) return
        retireRandomEpisodePlayback()
        randomEpisodePicker.pick(exclusions, ::current)
    }

    internal fun openRandomEpisode(onOpened: (Episode) -> Unit = {}) {
        randomEpisodePicker.forAction { detail, episode, access ->
            if (currentRandomEpisodeAccess() != access) return@forAction
            retireRandomEpisodePlayback()
            // Open is a manual browse target, never the settings-driven auto-pick intent.
            pendingAutoPick = false
            pendingAdvanceHint = null
            episodeBudgetJob?.cancel()
            automaticEpisodeBudget = null
            cancelPlaybackResolveForSourceTargetInvalidation()
            _meta.value = UiState.Success(detail)
            explicitManualEpisodeId = episode.id
            _selectedSeason.value = episode.season
            selectEpisode(episode.id, userTap = false)
            onOpened(episode)
        }
    }

    internal fun playRandomEpisode() {
        val gesture = captureProviderGesture()
        val options = randomEpisodePickState.value.options
        val generation = episodeBookChanges.value
        randomEpisodePicker.forAction { detail, episode, access ->
            if (currentRandomEpisodeAccess() != access) return@forAction
            retireRandomEpisodePlayback()
            _meta.value = UiState.Success(detail)
            explicitManualEpisodeId = episode.id
            _selectedSeason.value = episode.season
            _selectedEpisodeId.value = episode.id
            pendingAdvanceHint = null
            // Explicit Play is independent of the optional Smart Source Selection setting. A fresh
            // normal source request also handles an already-selected episode without stale rows.
            pendingAutoPick = true
            startSourceLoad(episode.id, randomPlay = RandomEpisodePlayTarget(access, detail, episode, gesture) { live ->
                generation == episodeBookChanges.value && (!options.avoidRepeats || episode.id !in live.watchedVideoIds)
            })
        }
    }

    /// Next-episode PRELOAD cache (PLR-8): the pre-ranked best source for the next episode, keyed by an
    /// immutable profile/owner/source-request lease and consumed once by [playNextEpisode] so an accepted Up
    /// Next skips the source-assembly "Starting..." wait. A monotonic generation is separate from the source
    /// request because profile rebuild and ViewModel disposal can clear this cache while a non-cooperative
    /// repository call is still returning; the old call must not repopulate it after the clear.
    private val warmNextLock = Any()
    private var warmNextGeneration = 0L
    private val preparedEpisodeSlot = PreparedEpisodeSlot<PreparedEpisodeAuthority>(::isCurrentWarmNextCapture,
        selectionNowMs = { android.os.SystemClock.elapsedRealtime() },
        // Keep local staging available. Neither the engine nor a remote switch can authorize a media read.
        warmTorrent = { false },
        transportUserAgent = {
            com.vortx.android.player.MpvEngineFactory.transportUserAgent.takeIf {
                SourceWarmer.canReadMediaBeforePlay && finalTransportEnabled()
            }
        })

    private fun finalTransportEnabled(): Boolean =
        com.vortx.android.config.RemoteConfig.isFeatureOn(PreparedTransportPolicy.REMOTE_CONFIG_KEY,
            com.vortx.android.config.RemoteConfigDefaults.FEATURE_BINGE_FINAL_TRANSPORT)
    private val playbackAudioPreference = PlaybackBingeAudioPreference()

    /// Detail reactivity (see [CatalogRepository.detailUpdates]): the Saved chip and per-episode ticks
    /// must reflect a library/watched change made ANYWHERE -- the Library grid's trash badge, a poster
    /// long-press elsewhere, another Detail instance in the backstack -- not only this ViewModel's own
    /// [toggleLibrary]/[setWatched] calls (device finding 1b: "Detail's Saved chip stays stale until an
    /// app restart"). [repo.peekMeta] is a pure local snapshot (no re-dispatch), so this is cheap enough
    /// to run on every tick; it only replaces [_meta] once the initial load (below) has already
    /// succeeded, so it can never race ahead of or clobber the first load.
    init {
        if ((liveStation == null || liveStation.onDemand) && repo is NativeCatalogRepository) repo.onLiveProtectionChanged(viewModelScope) {
            val detail = (_meta.value as? UiState.Success)?.data ?: return@onLiveProtectionChanged
            val policy = repo.livePolicy(repo.continueWatchingOwner())
            if (policy.allowsGeneral(detail)) {
                val relations = policy.generalRelations(detail.relations)
                if (relations.size != detail.relations.size) _meta.value = UiState.Success(detail.copy(relations = relations))
                return@onLiveProtectionChanged
            }
            titleWithdrawn = true
            profileReloadJob?.cancel()
            sourceLoadJob?.cancel()
            invalidateWarmNextSource()
            abandonPlaybackRoute()
            sourceRequestFence.invalidate(sourceSticky.currentProfileId())
            sourcesReady = false
            _streams.value = UiState.Loading
            _meta.value = UiState.Loading
            _metaUnavailable.value = true
        }
        viewModelScope.launch {
            var sources = sourceSelection()
            repo.ctxUpdates().collect {
                val live = sourceSelection()
                if (sources?.sameSource(live) != true) clearRandomEpisodePick()
                sources = live
                reloadChangedSources()
            }
        }
        ProfileStore.sharedOrNull()?.let { profileStore ->
            viewModelScope.launch {
                profileStore.preparedPlaybackChanges.collect { clearRandomEpisodePick() }
            }
        }
        viewModelScope.launch {
            repo.detailUpdates().collect {
                if (liveStation?.exclusive == true) return@collect
                val shown = (_meta.value as? UiState.Success)?.data ?: return@collect
                repo.peekMeta(type, metaId)?.let { fresh ->
                    if ((_meta.value as? UiState.Success)?.data === shown)
                        _meta.value = UiState.Success(shown.refreshingLibrary(fresh))
                }
            }
        }
        // Start the assembly pipeline and bridge its ranked output to [_streams]. The bridge is gated by
        // [sourcesReady] so the coalescer's empty first paint (bind paints once immediately, and every new
        // load resets rawGroups to empty) never overwrites the Loading shimmer or a load Error.
        sourceModel.bind(torbox, singularity, communityJs)
        // This lifetime observer remains active after the target's finite streamUpdates flow terminates.
        viewModelScope.launch {
            MediaServerRepository.configurationBoundary.collect {
                val before = waitingForServerRank ?: _serverProgress.value ?: return@collect
                val request = sourceRequestFence.currentToken() ?: return@collect
                if (request.targetId != _selectedEpisodeId.value ||
                    !sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) return@collect
                val result = (repo as? NativeCatalogRepository)?.serverProgress(sourcePublicationBridge.publicationId(request))
                sourceModel.setMediaServerGroups(result?.groups.orEmpty())
                showServerProgress(result?.copy(pending = before.pending || result.pending,
                    canRetry = before.canRetry && result.canRetry))
            }
        }
        // Replayed ids are recorded even before this screen has accepted that context's first snapshot.
        viewModelScope.launch {
            repo.sourceInvalidations().collect { sourcePublicationId ->
                val request = sourceRequestFence.currentToken()
                val revokedRequest = sourcePublicationBridge.revoke(sourcePublicationId)
                if (request == null || revokedRequest !== request ||
                    !sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) ||
                    request.targetId != _selectedEpisodeId.value
                ) return@collect
                val raw = sourcePublicationBridge.currentGroups(request) ?: return@collect
                // Retire an older account-cache callback before it can republish its captured pool rows.
                cacheCheckGate.begin()
                cacheCheckJob?.cancel()
                debridCacheEvidence = null
                if (sourceRequestFence.currentToken() !== request ||
                    !sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) ||
                    request.targetId != _selectedEpisodeId.value
                ) return@collect
                sourceModel.setRawGroups(raw)
                (_streams.value as? UiState.Success)?.data?.let { displayed ->
                    // Preserve ordinary assembled contributor rows as well as repository add-on rows.
                    // An empty/nonterminal load keeps its existing Loading state until the finite flow settles.
                    _streams.value = UiState.Success(sourcePublicationBridge.visibleGroups(request, displayed))
                }
            }
        }
        viewModelScope.launch {
            sourceModel.state.collect { st ->
                _releaseMemory.value = st.releases
                val token = sourceRequestFence.currentToken()
                if (
                    sourcesReady &&
                    token != null &&
                    st.requestGeneration == token.generation &&
                    st.streamId == token.targetId &&
                    st.rankedForAudio(lastCtx?.prefs) &&
                    ((_serverProgress.value == null && previewRequest !== token) || sourceModel.matchesSourceInputs(st)) &&
                    acceptsDetailSourceSelection(
                        DetailSourceSelectionRevision(st.requestGeneration, _sourceAudioLanguageHint.value),
                        sourceSelectionRevision,
                    ) &&
                    sourceRequestFence.accepts(token, sourceSticky.currentProfileId())
                ) {
                    val displayed = (_streams.value as? UiState.Success)?.data
                    val visible = sourcePublicationBridge.rowsAheadOfAssembly(token, st, displayed)
                        ?: sourcePublicationBridge.visibleGroups(token, st.groups)
                    _streams.value = UiState.Success(visible)
                    if (previewRequest === token && !_manualMovieRowsOnly.value) previewRequest = null
                    waitingForServerRank?.let { showServerProgress(it) }
                    val access = comparisonAccess
                    if (visible === st.groups && access != null && access.first == token.generation) {
                        // StateFlow keeps its existing instance when the immediate paint was already equal.
                        val shown = _streams.value
                        sourceModel.comparePublishedOrder(st) {
                            sourcesReady && _streams.value === shown && isRouteAdmissionCurrent() &&
                                currentComparisonAccess(token) === access.second &&
                                VortxRankingShadow.shared.mode() == access.third &&
                                sourceRequestFence.accepts(token, sourceSticky.currentProfileId()) &&
                                acceptsDetailSourceSelection(
                                    DetailSourceSelectionRevision(st.requestGeneration, _sourceAudioLanguageHint.value),
                                    sourceSelectionRevision,
                                ) && sourcePublicationBridge.visibleGroups(token, st.groups) === st.groups
                        }
                    }
                }
            }
        }
        ProfileStore.sharedOrNull()?.let { profileStore ->
            viewModelScope.launch {
                var observedProfile = sourceSticky.currentProfileId()
                profileStore.activeProfile
                    .map { profileStore.activeProfileId }
                    .distinctUntilChanged()
                    .collect { profileId ->
                        if (profileId != observedProfile) {
                            observedProfile = profileId
                            rebuildForProfile(profileId)
                        }
                    }
            }
        }
        val initialProfile = sourceSticky.currentProfileId()
        profileReloadJob = viewModelScope.launch { loadMetaAndSources(initialProfile) }
    }

    /// Load the meta (with the DET recovery ladder), then scope the sources: a series to its RESUME/PLAY
    /// primary episode, a movie to the title level. A terminal "Details unavailable" (a non-`tt` id nothing
    /// could resolve) loads no sources. The one path both the initial load and [retryMeta] run through.
    private suspend fun loadMetaAndSources(initialProfile: String) {
        val peer = continueWatchingAdmission?.peerTarget
        if (peer != null) {
            _meta.value = UiState.Loading
            val detail = peer.resolve(id, type, initialPreferredEpisode, ::isRouteAdmissionCurrent) {
                loadMetaOnce(initialProfile)
            }
            if (detail == null) {
                _meta.value = UiState.Error("This download's title or episode is no longer available.")
                return
            }
            publishMeta(detail)
            pendingAutoPick = false
            peer.episode?.let { _selectedSeason.value = it.season }
            _selectedEpisodeId.value = peer.episode?.videoIdentity
            startSourceLoad(_selectedEpisodeId.value)
            return
        }
        if (type == MediaType.MOVIE && repo is NativeCatalogRepository && liveStation == null &&
            queueAdmission == null && continueWatchingAdmission == null && initialPreferredEpisode == null && metaId == id &&
            !MediaServerRepository.hasServers) {
            val before = sourceSelection()
            val opening = repo.movieOpening(id, initialProfile)
            if (sourceSticky.currentProfileId() != initialProfile || !isRouteAdmissionCurrent()) return
            if (opening != null && !MediaServerRepository.hasServers) {
                _metaUnavailable.value = false
                _meta.value = UiState.Loading
                startSourceLoad(null, movieOpening = opening, movieSelection = before)
                return
            }
        }
        // A local Play press already carries the exact card. A current inventory lets the
        // normal source batch fetch fresh metadata and streams together instead of waiting
        // for the separate title watchdog first. Manual Details always gets the full load.
        val cached = if (sourceRequestFence.currentToken() == null) confirmedContinueSeries(initialProfile) else null
        val detail = if (cached != null) {
            cachedContinueDetail = cached.first
            publishMeta(cached.first)
        } else loadMetaWithRecovery(initialProfile) ?: return
        if (sourceSticky.currentProfileId() != initialProfile) return
        if (type == MediaType.SERIES) {
            // A series' hero Watch/Resume target depends on which episode + watched state the meta carries,
            // so meta must land (above) before the sources fan-out is scoped.
            val target = cached?.second ?: detailEpisodeTargetForRoute(
                videos = detail.videos,
                preferredEpisode = detailPreferredEpisodeForAdmission(initialPreferredEpisode, continueWatchingAdmission),
                manualEpisodeId = explicitManualEpisodeId,
                watchedVideoIds = continueWatchingCard?.continueWatchingHistory(detail) ?: detail.watchedVideoIds,
            ) ?: primaryEpisodeOf(detail)?.first
            if (target != null) {
                _selectedSeason.value = target.season
                // Programmatic first selection: never arms the auto-pick latch (auto-playing on merely
                // OPENING a detail page would be aggressive; Apple fires only on the episode source page
                // the viewer navigated to).
                selectEpisode(target.id, userTap = false)
            } else {
                startSourceLoad(null)
            }
        } else {
            // Movie: the hero + the media-server scoping both read the meta, already landed above; load the
            // title-level sources through the assembly.
            startSourceLoad(null)
        }
    }

    private suspend fun confirmedContinueSeries(profile: String): Pair<MetaDetail, Episode>? {
        val card = continueWatchingCard ?: return null
        if (repo !is NativeCatalogRepository || type != MediaType.SERIES || metaId != id || card.id != id ||
            initialPreferredEpisode != card.preferredEpisode || card.continueWatchingAdmission !== continueWatchingAdmission ||
            continueWatchingAdmission?.downloadedResumeOwner == null || choosingDownloadSource ||
            seriesMix != null || liveStation != null || queueAdmission != null || explicitManualEpisodeId != null ||
            MediaServerRepository.hasServers) return null
        val owner = repo.continueWatchingOwner()
        fun current() = owner.profileId == profile && owner == repo.continueWatchingOwner() &&
            sourceSticky.currentProfileId() == profile && ProfileStore.sharedOrNull()?.active?.isKids == false &&
            continueWatchingAdmission.canStart() && isRouteAdmissionCurrent()
        if (!current()) return null
        val position = card.currentContinueWatchingPosition() ?: return null
        val cached = try {
            kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                val detail = repo.peekMeta(type, id) ?: return@withContext null
                cachedContinueEpisode(card, detail, position)?.let { detail to it }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        }
        return cached?.takeIf { current() }
    }

    /// The DET meta-recovery ladder (Kotlin twin of Apple `iOSDetailView`'s watchdog + `recoverMetaIfNeeded`
    /// + terminal state):
    ///
    ///  1. Load the meta on the current [metaId], bounded by [META_WATCHDOG_MS] so a hung add-on can't leave
    ///     the page on a permanent skeleton.
    ///  2. Success -> publish it and return it (the hero + sources proceed).
    ///  3. Failure / timeout on a `tt` id -> synthesize [MetaDetail.placeholder] so a meta-less `tt` (a
    ///     brand-new / hub-seeded title Cinemeta does not know yet) still paints a hero and keeps a WORKING
    ///     source list, instead of erroring out (DET synopsis / placeholder fallback).
    ///  4. Failure / timeout on a NON-`tt`, recoverable id (`tmdb:`/`tvdb:`/`kitsu:`) -> one-shot recovery:
    ///     resolve it to a `tt` via [TMDBPersonClient.imdbId], adopt that as [metaId], and reload the meta
    ///     (placeholder if Cinemeta still has nothing). The one-attempt latch is re-armed only by [retryMeta].
    ///  5. Nothing resolves it -> the terminal [_metaUnavailable] state (the "Details unavailable" page).
    ///
    /// Returns the [MetaDetail] to scope sources against, or null for the terminal state (no sources).
    private suspend fun loadMetaWithRecovery(initialProfile: String): MetaDetail? {
        _metaUnavailable.value = false
        _meta.value = UiState.Loading
        loadMetaOnce(initialProfile)?.let { return publishMeta(it) }
        if (sourceSticky.currentProfileId() != initialProfile) return null

        if (liveStation != null || seriesMix != null || queueAdmission != null || !canRecoverTitle()) {
            _metaUnavailable.value = true
            return null
        }
        if (metaId.startsWith("tt")) return publishMeta(placeholderMeta())

        if (!metaRecoveryAttempted && DetailMetaRecoveryPolicy.isRecoverableNonImdb(metaId)) {
            metaRecoveryAttempted = true
            val recovered = boundedDetailRecoveryLookup(META_RECOVERY_LOOKUP_TIMEOUT_MS) {
                TMDBPersonClient.imdbId(metaId, type)
            }
            if (sourceSticky.currentProfileId() != initialProfile) return null
            if (recovered != null && recovered != metaId) {
                metaId = recovered
                loadMetaOnce(initialProfile)?.let { return publishMeta(it) }
                if (sourceSticky.currentProfileId() != initialProfile) return null
                if (canRecoverTitle()) return publishMeta(placeholderMeta())
            }
        }
        _metaUnavailable.value = true
        return null
    }

    /// One watchdog-bounded meta load on the current [metaId]; the loaded [MetaDetail] on success, else null
    /// (a failure OR the watchdog firing) so the ladder can fall through to recovery / placeholder / terminal.
    private suspend fun loadMetaOnce(initialProfile: String): MetaDetail? {
        val result = withTimeoutOrNull(META_WATCHDOG_MS) {
            // A harmless add-on or language update can invalidate the first
            // metadata receipt before the source observer has a token to reload.
            fun retryable() = queueAdmission == null && !choosingDownloadSource &&
                (ordinarySeriesOpening() || continueWatchingAdmission?.canStart() == true &&
                    metaId == id && !metaRecoveryAttempted && seriesMix == null && liveStation == null &&
                    explicitManualEpisodeId == null && sourceRequestFence.currentToken() == null)
            var before = if (retryable()) sourceSelection() else null
            var loaded = routeMeta()
            while (loaded.isFailure && before != null && retryable() && isRouteAdmissionCurrent() &&
                sourceSticky.currentProfileId() == initialProfile) {
                val current = sourceSelection()
                if (!changedSourceSelection(before, current)) break
                before = current
                seriesOpening = null
                kotlinx.coroutines.yield()
                loaded = routeMeta()
            }
            loaded
        }
        if (sourceSticky.currentProfileId() != initialProfile) return null
        return result?.getOrNull()
    }

    private fun ordinarySeriesOpening() = type == MediaType.SERIES && liveStation == null &&
        continueWatchingAdmission == null && initialPreferredEpisode == null && explicitManualEpisodeId == null &&
        metaId == id && !metaRecoveryAttempted && !MediaServerRepository.hasServers &&
        seriesOwner?.let(PlaybackOwnerEpoch::isCurrent) == true && seriesViewer != null && seriesAccess() === seriesViewer

    private suspend fun routeMeta(): Result<MetaDetail> {
        if (queueAdmission != null) {
            val loaded = repo.meta(type, metaId)
            val detail = loaded.getOrNull() ?: return loaded
            if (!queueAdmission.invoke(detail)) return Result.failure(IllegalStateException("Queue item unavailable"))
            return loaded
        }
        if (seriesMix != null) {
            // A mix must not recover to a different title or fall back to the show's primary episode.
            if (repo !is NativeCatalogRepository || !seriesMix.current()) {
                return Result.failure(IllegalStateException("Series mix unavailable"))
            }
            return repo.liveMeta(type, metaId, null, mixOwner = seriesMix.owner).mapCatching { detail ->
                check(seriesMix.acceptsMixEpisode(UiState.Success(detail), initialPreferredEpisode?.videoIdentity))
                detail
            }
        }
        if (repo is NativeCatalogRepository && ordinarySeriesOpening() && sourceRequestFence.currentToken() == null) {
            val candidate = NativeCatalogRepository.SeriesOpening()
            return repo.liveMeta(type, metaId, null, candidate).also { if (it.isSuccess) seriesOpening = candidate }
        }
        val station = liveStation ?: return repo.meta(type, metaId)
        val native = repo as? NativeCatalogRepository
        if (native == null || !isRouteAdmissionCurrent()) return Result.failure(IllegalStateException("Station unavailable"))
        val result = native.liveMeta(type, metaId, station)
        return if (isRouteAdmissionCurrent()) result else Result.failure(IllegalStateException("Station changed"))
    }

    private fun publishMeta(detail: MetaDetail): MetaDetail {
        _meta.value = UiState.Success(detail)
        if (titleActionsAllowed && detail.type == MediaType.SERIES && !choosingDownloadSource)
            refreshOfflineSeasonBoundary(detail.id, PlaybackOwnerEpoch.capture())
        return detail
    }

    private fun refreshOfflineSeasonBoundary(detailId: String, owner: PlaybackOwnerToken?) {
        if (owner == null || !PlaybackOwnerEpoch.isCurrent(owner) || !isRouteAdmissionCurrent() ||
            metaId != detailId
        ) return
        val request = offlineSeasonBoundaryFence.begin()
        offlineSeasonBoundaryRefresh?.cancel()
        offlineSeasonBoundaryRefresh = viewModelScope.launch {
            refreshDownloadedSeasonBoundaries(setOf(id, detailId), owner,
                routeGenerationCurrent = { offlineSeasonBoundaryFence.isCurrent(request) && metaId == detailId },
                routeCurrentOnMain = ::isRouteAdmissionCurrent)
        }
    }

    private fun canRecoverTitle() = !titleWithdrawn && (repo !is NativeCatalogRepository || repo.generalTitleAllowed(type, metaId))

    /// A minimal placeholder meta for the current [metaId] (a `tt`): a hero + the standard metahub backdrop/
    /// logo, named from the tapped card ([routeName]) so a meta-less title still reads as itself.
    private fun placeholderMeta(): MetaDetail =
        MetaDetail.placeholder(metaId, type, routeName?.takeIf { it.isNotBlank() } ?: metaId)

    /// Try Again from the terminal "Details unavailable" state: re-arm the recovery latch, ask the engine for
    /// the ORIGINAL route id again (not the previously-recovered one), and re-run the load. Mirrors Apple
    /// `retryMeta`.
    fun retryMeta() {
        titleWithdrawn = false
        offlineSeasonBoundaryFence.invalidate()
        offlineSeasonBoundaryRefresh?.cancel()
        clearRandomEpisodePick()
        detailMutationFence.invalidate()
        invalidateWarmNextSource()
        profileReloadJob?.cancel()
        sourceLoadJob?.cancel()
        cancelPlaybackResolveForSourceTargetInvalidation()
        metaRecoveryAttempted = false
        metaId = id
        _metaUnavailable.value = false
        val profile = sourceSticky.currentProfileId()
        profileReloadJob = viewModelScope.launch { loadMetaAndSources(profile) }
    }

    /// Reload sources scoped to a series [episodeId] (the engine `CoreVideo.id`). A no-op if the same episode
    /// is re-selected. Movies never call this. [loadSources] drives the Loading -> result transition.
    /// [userTap] arms the Smart Source Selection auto-pick (viewer opt-in via Settings > Sources): a REAL
    /// episode tap with the toggle on plays the best-ranked source straight away once its add-on groups
    /// land, instead of making the viewer pick from the list. The init-time programmatic selection passes
    /// false, so opening a detail page never auto-plays.
    fun selectEpisode(episodeId: String, userTap: Boolean = true) {
        if ((_meta.value as? UiState.Success)?.data?.hasEpisodeChoices == true) return
        clearRandomEpisodePick()
        if (userTap) explicitManualEpisodeId = episodeId
        if (_selectedEpisodeId.value == episodeId) return
        invalidateWarmNextSource()
        _selectedEpisodeId.value = episodeId
        pendingAutoPick = userTap && sourcePrefs.autoPickBest
        startSourceLoad(episodeId)
    }

    // A peer may offer a row to tap. It cannot select itself, arm Smart Source or supply a
    // playback URL. Ask the ordinary source route for this id and wait for a separate pick.
    internal fun selectSupplementalEpisode(detail: MetaDetail, episode: Episode): Boolean {
        if (!isRouteAdmissionCurrent() || detail.id != metaId ||
            !detail.acceptsEpisodeChoice((_meta.value as? UiState.Success)?.data, episode)) return false
        clearRandomEpisodePick()
        pendingAutoPick = false
        pendingAdvanceHint = null
        _selectedEpisodeId.value = episode.id
        startSourceLoad(episode.id)
        return true
    }

    private fun startSourceLoad(
        episodeId: String?,
        forceRefresh: Boolean = false,
        randomPlay: RandomEpisodePlayTarget? = null,
        switchAddon: String? = null,
        advance: AutomaticChoice? = null,
        movieOpening: NativeCatalogRepository.MovieOpening? = null,
        movieSelection: NativeSourceSelection? = null,
        retryOpening: Boolean = true,
        deferLookup: Boolean = false,
        replacingSelection: SourceRequestFence.Token? = null,
    ) {
        dismissServerDownload()
        // A non-random request may never inherit the outgoing random auto-play latch.
        if (randomPlay == null) retireRandomEpisodePlayback()
        invalidateWarmNextSource()
        cancelPlaybackResolveForSourceTargetInvalidation()
        val profileId = sourceSticky.currentProfileId()
        val shown = (_meta.value as? UiState.Success)?.data
        if (choosingDownloadSource && !isRouteAdmissionCurrent()) {
            _meta.value = UiState.Error("Choose this download again in Downloads.")
            return
        }
        // Wait for a tap instead of requesting title streams on open, profile reload or refresh.
        if (shown?.hasEpisodeChoices == true && (episodeId == null || episodeId != _selectedEpisodeId.value ||
                shown.supplementalEpisodes.none { it.id == episodeId } || !isRouteAdmissionCurrent())) {
            // Keep the primary trailer's owner fence alive without requesting title streams.
            clearServerRequest()
            sourceLoadJob?.cancel()
            sourcesReady = false
            sourceRequestFence.begin(profileId, null)
            _selectedEpisodeId.value = null
            _streams.value = if (episodeId == null && !forceRefresh) UiState.Success(emptyList())
                else UiState.Error("Choose a current episode to find sources.")
            return
        }
        val refreshPicker = continueMount.captureRefresh()
        val token = if (forceRefresh) {
            sourceRequestFence.beginRefresh(profileId, episodeId) ?: return
        } else {
            sourceRequestFence.begin(profileId, episodeId)
        }
        refreshPicker?.invoke(token)
        val before = loadedSelection
        loadedSelection = if (movieOpening != null) movieSelection else sourceSelection()
        pendingContinueLookup?.started(token, replacingSelection, before, loadedSelection)
        // Bind only a fresh load. A re-rank, restored context or prepared handoff cannot re-authorize old rows.
        clearServerRequest()
        comparisonAccess = currentComparisonAccess(token)?.let { access ->
            VortxRankingShadow.shared.mode()?.let { mode -> Triple(token.generation, access, mode) }
        }
        sourcePublicationBridge.clear()
        _manualMovieRowsOnly.value = false
        previewRequest = null
        sourceSelectionRevision = DetailSourceSelectionRevision(token.generation, _sourceAudioLanguageHint.value)
        // Install the witness before launch: an immediate cached source update may not suspend.
        randomEpisodePlayLease = randomPlay?.let {
            RandomEpisodePlaybackLease(it.access, it.detail.id, it.detail.type, it.episode, token,
                admission = it.admission,
                providerPlay = providerPlayAdmission(true, debridKeys.ownerToken()) {
                    it.providerGesture() && sourceRequestFence.accepts(token, sourceSticky.currentProfileId())
                })
        }
        partySettlement.value = null
        sourceSettlement.value = EpisodeSourceSettlement(token)
        sourceLoadJob?.cancel()
        episodeBudgetJob?.cancel()
        automaticEpisodeBudget = null
        if (forceRefresh) torbox.reset(token.generation, clearCache = true)
        sourceLoadJob = viewModelScope.launch {
            // Rollback restores the mounted file's fence synchronously. A relookup can immediately
            // reclaim it without dispatching a redundant query for the outgoing episode.
            if (deferLookup) kotlinx.coroutines.yield()
            if (movieOpening == null) {
                loadSources(episodeId, token, forceRefresh, switchAddon, advance = advance)
            } else {
                fun current() = sourceRequestFence.accepts(token, sourceSticky.currentProfileId()) &&
                    metaId == id && isRouteAdmissionCurrent()
                val preview = routeName?.takeUnless { it.isBlank() || it == id }?.let { name ->
                    NativeCatalogRepository.MoviePreview(name, allowed = {
                        // Release matching needs the approved title and year before freezing the ranking context.
                        browsingMovie && current() && sourcePrefs.titleMatchThreshold == 0 && !MediaServerRepository.hasServers
                    }, allowPartial = { !choosingDownloadSource && moviePartyActive?.invoke() != true }) { movieCard = it }
                }
                val accepted = movieOpening.collect(META_WATCHDOG_MS, preview) { detail, updates ->
                    if (!current()) return@collect
                    if (detail == null && !canRecoverTitle()) {
                        _metaUnavailable.value = true
                        return@collect
                    }
                    publishMeta(detail ?: placeholderMeta())
                    // This batch is already running. Servers activated during metadata
                    // loading join the next refresh without repeating this add-on lookup.
                    loadSources(null, token, false, null, updates)
                }
                if (!accepted && current()) {
                    val now = sourceSelection()
                    if (retryOpening && repo is NativeCatalogRepository && ownsSourceTarget(token) &&
                        changedSourceSelection(movieSelection, now)) {
                        val replacement = repo.movieOpening(id, profileId)
                        if (!current() || !ownsSourceTarget(token)) return@launch
                        if (replacement != null) {
                            startSourceLoad(null, movieOpening = replacement, movieSelection = now, retryOpening = false)
                            return@launch
                        }
                    }
                    _meta.value = UiState.Error("Profile changed. Open this title again.")
                }
            }
        }
        if (pendingAutoPick && episodeId != null) armAutomaticEpisodeBudget(token)
    }

    private fun episodeBudget(): EpisodeResolutionBudget =
        if (bingePreference()?.addon.isNullOrBlank()) EpisodeResolutionBudget()
        else EpisodeResolutionBudget(sourceMs = EpisodeResolutionBudget.WANTED_ADDON_SOURCE_MS)

    private fun armAutomaticEpisodeBudget(request: SourceRequestFence.Token) {
        episodeBudgetJob?.cancel()
        val budget = episodeBudget()
        val bound = request to budget
        automaticEpisodeBudget = bound
        episodeBudgetJob = viewModelScope.launch {
            delay(budget.sourceRemainingMs())
            if (automaticEpisodeBudget !== bound || !sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) return@launch
            if (pendingAutoPick) {
                val hint = pendingAdvanceHint
                val preserveAudioIntent = hint != null
                pendingAutoPick = false
                pendingAdvanceHint = null
                val current = sourceModel.state.value.takeIf { it.requestGeneration == request.generation && it.streamId == request.targetId }
                val sticky = if (preserveAudioIntent) bingePreference() else null
                val best = (if (preserveAudioIntent) {
                    automaticChoiceForAdvance(request.targetId)?.eligible(current?.groups.orEmpty())?.singleOrNull()?.streams?.singleOrNull()
                } else current?.best)?.takeIf { candidate ->
                    !preserveAudioIntent || StreamRanking.admitsBingeSource(candidate, sticky, keepsInstantSource(), allowDebridResolution = true)
                }
                if (best != null) playAutomatically(best, preserveAudioIntent = preserveAudioIntent,
                    randomPlay = if (hint == null) randomEpisodePlayLease?.takeProviderPlay(request) else null,
                    bingeQualityFloor = sticky?.resolution,
                    fallbacks = if (preserveAudioIntent && keepsInstantSource()) bingeFallbacks(current?.groups.orEmpty(), hint, sticky,
                        lastCtx?.prefs ?: playbackSourcePreferences()) else emptyList())
                else {
                    sourceLoadJob?.cancel()
                    _playback.value = Playback.Failed("No playable source for the next episode.")
                }
            }
            delay(budget.remainingMs())
            if (automaticEpisodeBudget === bound && sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) && _playback.value is Playback.Resolving) {
                abandonPlaybackResolve()
                _playback.value = Playback.Failed("Episode preparation timed out. Try this episode again.")
            }
        }
    }

    /**
     * Retire an in-flight detail resolver before changing this page's source target. A cancelled
     * coroutine may still return normally, so [PlaybackResolveFence] revokes its publication lease
     * before [SourceRequestFence] advances. Completed PlayerRoute playback stays intact: only the
     * visible detail-page Resolving state belongs to this cancellation path.
     */
    private fun cancelPlaybackResolveForSourceTargetInvalidation() {
        abandonPlaybackResolve()
    }

    /**
     * Withdraw an unresolved detail play when its route is dismissed. This intentionally leaves a
     * ready player alone: callers may discard their UI route without tearing down real playback.
     */
    fun abandonPlaybackResolve() {
        val request = sourceRequestFence.currentToken() ?: return
        if (playbackResolveFence.invalidateForSourceRequest(request)) {
            playbackResolveJob?.cancel()
            playbackResolveJob = null
            if (_playback.value is Playback.Resolving) {
                _playback.value = Playback.Idle
            }
        }
    }

    /** Back/Cancel retires queued auto-play as well as a resolver already in flight.
     * Keep source loading alive for the revealed detail list, but it cannot reopen playback.
     * Internal source-target replacement uses resolver-only retirement so a freshly armed
     * episode auto-pick is not accidentally erased before its sources arrive.
     */
    fun abandonPlaybackRoute() {
        abandonPlaybackRoute(preserveRandomEpisodePick = false)
    }

    /** An admitted detail action may still need to consume its current Random Episode preview. */
    internal fun abandonPlaybackRoute(preserveRandomEpisodePick: Boolean) {
        pendingContinueLookup?.cancel()
        pendingContinueLookup = null
        bingeAnchor = null
        continueMount.clear()
        acceptedMount = null
        sourcePresentation = null
        pendingMount = null
        val abandonedReady = _playback.value as? Playback.Ready
        if (preserveRandomEpisodePick) retireRandomEpisodePlayback() else clearRandomEpisodePick()
        pendingAutoPick = false
        pendingAdvanceHint = null
        resetPlaybackAudioIntent()
        abandonPlaybackResolve()
        episodeBudgetJob?.cancel()
        automaticEpisodeBudget = null
        if (type == MediaType.SERIES) (lastAcceptedEpisodeId ?: _selectedEpisodeId.value)?.let {
            _episodeBrowseAnchor.value = EpisodeBrowseAnchor(it, ++episodeBrowseRevision)
        }
        _playback.value = Playback.Idle
        // This Ready was discarded before handoff; normal clearPlayback still transfers its lease.
        runCatching { abandonedReady?.playable?.playbackLease?.close() }
    }

    private fun canPublishPlaybackResolve(lease: PlaybackResolveFence.Lease): Boolean =
        isRouteAdmissionCurrent() && playbackResolveFence.accepts(lease) &&
            sourceRequestFence.accepts(lease.sourceRequest, sourceSticky.currentProfileId())

    private suspend fun awaitReboundRow(
        request: SourceRequestFence.Token, source: StreamSource, owns: () -> Boolean,
    ): StreamSource? {
        val (_, assembled) = awaitRememberedPublication(request, sourceSettlement, partySettlement,
            { it === request && owns() }) {
            sourceModel.awaitSettledTarget(it.generation, it.targetId, EPISODE_SWITCH_ASSEMBLY_DEADLINE_MS)
        } ?: return null
        if (!owns() || !sourcesReady || !sourceModel.observationSettled(assembled) ||
            !assembled.rankedForAudio(lastCtx?.prefs) || _manualMovieRowsOnly.value ||
            _serverProgress.value?.pending == true) return null
        return reboundDirect(source, sourcePublicationBridge.visibleGroups(request, assembled.groups))
    }

    /** The original tap may wait for one fresh binding. No provider, queue, assisted pick or
     * automatic fallback can inherit its authority. Back and every subsequent action retire the wait. */
    private fun repeatDirectSelection(
        lease: PlaybackResolveFence.Lease, source: StreamSource,
        open: (StreamSource, () -> Boolean) -> Unit,
    ): Boolean {
        val original = lease.sourceRequest
        val active = sourceSelection()
        if (!ownsSourceTarget(original) || !changedSourceSelection(loadedSelection, active) ||
            !source.canRepeatDirectSelection() || switching != null || pendingAutoPick ||
            !runCatching(lease.admission).getOrDefault(false) ||
            !sourcePublicationBridge.permitsResume(original, sourcePublicationBridge.publicationId(original),
                visiblePlayerGroups(), source)) return false
        val mount = acceptedMount
        val owner = debridKeys.ownerToken()
        val revision = debridKeys.currentCredentialRevision()
        val audio = playbackAudioPreference.revision
        val previous = sourcePresentation
        playbackResolveFence.finish(lease)
        playbackResolveJob = null
        pendingMount = null
        _playback.value = Playback.Resolving
        startSourceLoad(original.targetId)
        restorePresentation(previous)
        val next = sourceRequestFence.currentToken()
        if (next == null || next === original || next.profileId != original.profileId ||
            next.targetId != original.targetId) {
            _playback.value = Playback.Idle
            return true
        }
        fun current() = ownsSourceTarget(next) && mount === acceptedMount && isActionOwnerCurrent(owner) &&
            debridKeys.currentCredentialRevision() == revision && audio == playbackAudioPreference.revision &&
            active?.sameSource(sourceSelection()) == true
        val waiting = playbackResolveFence.begin(next, ::current)
        val lookup = viewModelScope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            try {
                val row = awaitReboundRow(next, source) { canPublishPlaybackResolve(waiting) } ?: return@launch
                fun visible() = current() && reboundDirect(source) == row
                if (!canPublishPlaybackResolve(waiting) || !visible()) return@launch
                playbackResolveFence.finish(waiting)
                playbackResolveJob = null
                _playback.value = Playback.Idle
                open(row, ::visible)
            } finally {
                retireRejectedPlaybackResolve(waiting)
            }
        }
        playbackResolveJob = lookup
        lookup.start()
        return true
    }

    internal fun retryExpiredReady(ready: Playback.Ready): Boolean {
        if (!ready.refreshIfExpired(_playback.value)) return false
        runCatching { ready.playable.playbackLease?.close() }
        return true
    }

    private fun publishPlaybackResolve(lease: PlaybackResolveFence.Lease, state: Playback, source: StreamSource? = null,
                                       verified: List<StreamSource> = emptyList()): Boolean {
        if (!canPublishPlaybackResolve(lease)) {
            (state as? Playback.Ready)?.playable?.playbackLease?.close()
            retireRejectedPlaybackResolve(lease)
            return false
        }
        if (state is Playback.Ready) {
            val provider = state.playable.providerIsCurrent()
            if (!provider || !state.playable.selectionIsCurrent()) {
                runCatching { state.playable.playbackLease?.close() }
                if (provider && lease.repeatSelection?.invoke() == true) return false
                retireRejectedPlaybackResolve(lease)
                return false
            }
        }
        // Ready outlives the resolver fence: preserve its immutable admission through screen handoff.
        if (state is Playback.Ready) {
            lastPlayedSource = source
            lastProviderRenewal = state.playable.providerRenewal
            pendingMount = source?.let { mounted(it, state.playable, verified) }
        }
        _playback.value = if (state is Playback.Ready) state.copy(
            admission = lease.readyAdmission(
                sourceIsCurrent = { sourceRequestFence.accepts(it, sourceSticky.currentProfileId()) },
                routeIsCurrent = ::isRouteAdmissionCurrent,
            ),
        ).also { it.repeatSelection = lease.repeatSelection } else state
        if (state is Playback.Ready && type == MediaType.SERIES) lastAcceptedEpisodeId = _selectedEpisodeId.value
        if (state is Playback.Ready || state is Playback.Failed) {
            automaticEpisodeBudget = null
            episodeBudgetJob?.cancel()
        }
        playbackResolveFence.finish(lease)
        return true
    }

    private fun retireRejectedPlaybackResolve(lease: PlaybackResolveFence.Lease) {
        playbackResolveFence.retireIfOwned(lease) {
            if (_playback.value is Playback.Resolving) _playback.value = Playback.Idle
        }
    }

    internal fun stopWaitingForUsenet(lease: PlaybackResolveFence.Lease): Boolean {
        if (_playback.value !is Playback.Resolving) return false
        return playbackResolveFence.stopWaiting(lease) {
            val pending = playbackResolveJob
            playbackResolveJob = null
            _playback.value = Playback.Idle
            pending?.cancel()
        }
    }

    /// Re-find sources (viewer escape hatch on the detail screen + terminal playback-failure path): re-query
    /// the stream add-ons FRESH so an expired/dead source is replaced. The engine caches a title's stream
    /// groups, so a plain re-load is a no-op with zero add-on HTTP; the real re-fetch is forced two ways --
    /// clearing the TorBox per-title cache so its next refresh re-fetches instead of re-publishing stale rows,
    /// and [forceRefresh] so the engine unloads MetaDetails before the load. Reuses the normal source pipeline:
    /// [startSourceLoad] bumps the per-profile [SourceRequestFence] generation and [loadSources] repaints
    /// through [UiState.Loading] ("Finding sources..."), so the fresh set is re-ranked with the SAME
    /// non-authoritative soft-sticky bias (never a forced old pick) and the debrid circuit breaker is left
    /// untouched. Only ever called from the detail screen or after playback has stopped, so it never wipes a
    /// warmed next-episode lane mid-binge.
    fun refreshSources() {
        clearRandomEpisodePick()
        val episodeId = _selectedEpisodeId.value
        startSourceLoad(episodeId, forceRefresh = true)
    }

    private fun rebuildForProfile(profileId: String) {
        titleWithdrawn = false
        _releaseOrder.value = false
        clearRandomEpisodePick()
        resetPlaybackAudioIntent(refreshRanking = false)
        lastAcceptedEpisodeId = null
        _episodeBrowseAnchor.value = null
        episodeBudgetJob?.cancel()
        automaticEpisodeBudget = null
        detailMutationFence.invalidate()
        invalidateWarmNextSource()
        sourceLoadJob?.cancel()
        cancelPlaybackResolveForSourceTargetInvalidation()
        profileReloadJob?.cancel()
        sourcePublicationBridge.clear()
        _manualMovieRowsOnly.value = false
        previewRequest = null
        val invalidGeneration = sourceRequestFence.invalidate(profileId)
        dismissServerDownload()
        sourceSticky.onProfileChanged()
        sourcePins.reload()
        _pinUi.value = PinUi()
        torbox.reset(invalidGeneration, clearCache = true)
        singularity.reset(invalidGeneration)
        clearServerRequest()
        sourceModel.setRawGroups(emptyList())
        sourceModel.setMediaServerGroups(emptyList())
        sourceModel.setContext(SourceListModel.Context(requestGeneration = invalidGeneration))
        sourcesReady = false
        sourceSettlement.value = EpisodeSourceSettlement()
        debridCacheEvidence = null
        resumeRef = null
        lastCtx = null
        lastPlayedSource = null
        lastProviderRenewal = null
        continueMount.clear()
        acceptedMount = null
        sourcePresentation = null
        pendingMount = null
        bingeAnchor = null
        pendingAutoPick = false
        pendingAdvanceHint = null
        failedHandlesByTarget.clear()
        sameSourceReresolved = false
        _streams.value = UiState.Loading
        _playback.value = Playback.Idle
        _meta.value = UiState.Loading
        _metaUnavailable.value = false
        if (choosingDownloadSource) {
            _meta.value = UiState.Error("Choose this download again in Downloads.")
            return
        }
        profileReloadJob = viewModelScope.launch {
            // [metaId] carries any recovery already made for this title; a profile switch keeps it.
            val loaded = routeMeta()
            if (sourceSticky.currentProfileId() != profileId) return@launch
            _meta.value = loaded.toUiState()
            val detail = loaded.getOrNull()
            if (detail == null && queueAdmission != null) return@launch
            val target = if (type == MediaType.SERIES) {
                detail?.let {
                    detailEpisodeTargetForRoute(
                        videos = it.videos,
                        preferredEpisode = detailPreferredEpisodeForAdmission(initialPreferredEpisode, continueWatchingAdmission),
                        manualEpisodeId = explicitManualEpisodeId,
                        watchedVideoIds = it.watchedVideoIds,
                    )
                }
                    ?: detail?.let { primaryEpisodeOf(it)?.first }
            } else {
                null
            }
            _selectedEpisodeId.value = target?.id
            target?.let { _selectedSeason.value = it.season }
            startSourceLoad(target?.id)
        }
    }

    /// Load + assemble the sources for [episodeId] (null = movie / title-level) through [sourceModel]: feed
    /// the raw engine add-on groups plus the TorBox / Singularity / media-server lanes and drive the detail
    /// rows from the assembled, ranked, coalesced [SourceListState]. The add-on groups paint immediately; the
    /// contributor lanes + the account cache badge fold in a beat later through the coalescer, the "sources
    /// stream in behind the hero" shape. Fail-soft: an add-on-load failure surfaces as [UiState.Error] and
    /// leaves any still-arriving contributor lane to be handled on the next load.
    private suspend fun loadSources(
        episodeId: String?,
        request: SourceRequestFence.Token,
        forceRefresh: Boolean,
        switchAddon: String?,
        openingUpdates: Flow<StreamLoadUpdate>? = null,
        advance: AutomaticChoice? = null,
    ) {
        try {
        if (!sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) return
        if ((choosingDownloadSource || liveStation != null) && !isRouteAdmissionCurrent()) return
        sourceSettlement.value = EpisodeSourceSettlement(request)
        // Reset per-target state so a superseded episode's rows / cache badges can never leak into the new one.
        sourcesReady = false
        debridCacheEvidence = null
        _streams.value = UiState.Loading
        sourceModel.setRawGroups(emptyList())

        val detail = (_meta.value as? UiState.Success)?.data
        val firstSeries = seriesOpening.also { seriesOpening = null }
        // The final settlement can arrive after the description has replaced the card.
        val openedWithMovieCard = detail != null && movieCard?.detail === detail
        // [metaId] is the route id, or the `tt` a non-`tt` catalog id was recovered to (see
        // [loadMetaWithRecovery]), so a recovered title's sources fan out on the resolved `tt`.
        val imdb = metaId.takeIf { it.startsWith("tt") && liveStation?.exclusive != true }
        val ep = episodeId?.let { eid -> detail?.videos?.firstOrNull { it.id == eid } }
        val season = if (type == MediaType.SERIES) ep?.season else null
        val episodeNum = if (type == MediaType.SERIES) ep?.episode else null
        val contentId = when {
            type == MediaType.SERIES && ep == null -> null
            else -> CanonicalContentIdentity.imdb(imdb, season, episodeNum)
        }

        // Kick the contributor lanes + install the ranking context BEFORE the raw feed, so the first coalesced
        // rebuild ranks against the real user prefs/pin (never the empty default, which would clobber the
        // globally-installed reading) and merges every lane in one pass.
        val advanceHint = pendingAdvanceHint
        // Only a pending choice can wait for a preferred source. Browsing and explicit refresh
        // keep their normal first-playable timing, including when media servers are configured.
        val wantedAddon = when {
            forceRefresh || episodeId == null || type != MediaType.SERIES -> null
            advanceHint != null -> bingePreference()?.addon
            pendingAutoPick && titleActionsAllowed -> sourceSticky.preference(id)?.addon
            else -> switchAddon
        }
        fun startContributors() {
            if (contentId != null) torbox.refresh(imdb, season, episodeNum, request.generation)
            else torbox.reset(request.generation)
            if (detail?.hasEpisodeChoices == true || liveStation?.exclusive == true) communityJs.reset() else communityJs.refresh(
                scope = viewModelScope,
                imdbId = imdb,
                mediaType = if (type == MediaType.SERIES) "tv" else "movie",
                season = season,
                episode = episodeNum,
                requestGeneration = request.generation,
            )
        }
        // A manual preview cannot start optional lookups sooner or give them a head start in Watch ranking.
        var awaitingMovieChoice = openingUpdates != null && openedWithMovieCard && movieCard?.manualRows == true
        if (awaitingMovieChoice) {
            torbox.reset(request.generation)
            communityJs.reset()
        } else startContributors()
        // Repository-owned source contexts carry the pool lane. The legacy frontend fetch stays dormant.
        singularity.reset(request.generation)
        if (titleActionsAllowed) sourcePins.ensureLoaded()
        val ctx = buildContext(episodeId, contentId, request, advanceHint)
        if (!sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) return
        lastCtx = ctx
        sourceModel.setContext(ctx)
        _pinUi.value = readPinUi()
        sourceModel.setMediaServerGroups(emptyList())

        try {
            fun currentSelection() = when {
                liveStation?.onDemand == true -> isRouteAdmissionCurrent() && when (type) {
                    MediaType.MOVIE -> episodeId == null
                    MediaType.SERIES -> ep != null && detail?.videos?.singleOrNull { it.id == episodeId } == ep
                    else -> false
                }
                liveStation != null -> episodeId == null && isRouteAdmissionCurrent()
                choosingDownloadSource -> isRouteAdmissionCurrent()
                detail?.hasEpisodeChoices == true -> isRouteAdmissionCurrent() &&
                    detail.supplementalEpisodes.any { it.id == episodeId }
                else -> true
            }
            check(currentSelection()) { if (choosingDownloadSource) "Source selection expired" else "Episode selection expired" }
            val advanceInstallation = advance?.takeIf { it.target == episodeId && it.current() }
                ?.proof?.source?.sourceInstallation
            val cardEpisode = continueWatchingCard?.preferredEpisode
            val initialOrRelisted = request.generation == 1L || pendingContinueLookup?.carriesPress(request) == true
            val card = if (!forceRefresh && initialOrRelisted && detail != null && detail.id == id && metaId == id &&
                continueWatchingCard != null && continueWatchingAdmission?.canStart() == true)
                continueWatchingStart(continueWatchingCard, detail, episodeId) else null
            val resumeInstallation = if (card != null)
                lastStreamStore.load(id, type)?.takeIf { record ->
                    record.videoKey != null && when {
                        type == MediaType.MOVIE -> record.sameVideo(id)
                        cardEpisode?.upNext == true -> cardEpisode.videoIdentity?.let(record::sameVideo) == true
                        else -> cardEpisode != null && episodeId != null && card.episode != null &&
                            record.releaseKey != null && record.sameVideo(episodeId)
                    }
                }?.installation else null
            val updates = openingUpdates ?: if (liveStation != null) {
                val native = checkNotNull(repo as? NativeCatalogRepository)
                if (liveStation.onDemand) native.liveStationStreams(type, metaId, liveStation, ep)
                else native.liveStationStreams(type, metaId, liveStation)
            } else if (detail?.hasEpisodeChoices == true) {
                val selected = checkNotNull(detail.supplementalEpisodes.singleOrNull { it.id == episodeId })
                checkNotNull(repo as? NativeCatalogRepository).manualEpisodeStreams(detail, selected)
            } else if (repo is NativeCatalogRepository && detail != null && detail.id == metaId &&
                detail.type == type && MediaServerRepository.hasServers) {
                repo.mediaServerStreams(detail, episodeId, wantedAddon = wantedAddon, advanceInstallation = advanceInstallation)
            } else if (repo is NativeCatalogRepository && card != null) {
                repo.continueCardStreams(type, id, episodeId, request.profileId, resumeInstallation, upNext = cardEpisode?.upNext == true) {
                    if (sourceRequestFence.currentToken() === request) soleCardRequest = request
                }
            } else if (repo is NativeCatalogRepository && detail != null && episodeId != null &&
                firstSeries != null && request.generation == 1L && !forceRefresh && wantedAddon == null && advanceHint == null &&
                detail.type == type && detail.id == id && ordinarySeriesOpening()) {
                repo.initialSeriesStreams(detail, episodeId, request.profileId, firstSeries)
            } else repo.streamUpdates(
                type = type,
                id = metaId,
                episodeId = episodeId,
                rememberedQuality = advanceHint?.first,
                wantedAddon = wantedAddon,
                forceRefresh = forceRefresh,
                advanceInstallation = advanceInstallation,
            )
            var previousProviders: List<StreamGroup>? = null
            updates.collect { update ->
                check(currentSelection()) { "Episode selection expired" }
                // Immediate paint of the ranked add-on groups (already ranked by the engine repo), then feed
                // the model so the fuller assembled + re-ranked list refines it a beat later.
                if (
                    episodeId == _selectedEpisodeId.value &&
                    sourceRequestFence.accepts(request, sourceSticky.currentProfileId())
                ) {
                    movieCard?.let { card ->
                        if ((_meta.value as? UiState.Success)?.data !== card.detail) movieCard = null
                        else if (isRouteAdmissionCurrent()) card.update(update)?.let { verified ->
                            movieCard = null
                            publishMeta(verified)
                        }
                    }
                    val progress = (repo as? NativeCatalogRepository)?.serverProgress(update.sourcePublicationId)
                    if (update.terminal) showSourceFailures(update.sourcePublicationId)
                    if (awaitingMovieChoice && !update.manualMovieRowsOnly) {
                        awaitingMovieChoice = false
                        startContributors()
                    }
                    val (servers, providers) = update.groups.partition { group -> group.streams.any { it.isMediaServer } }
                    // A description-only receipt must not replace ranked rows, cache badges
                    // or local contributions with the earlier, unchanged add-on response.
                    val sameMovieRows = openedWithMovieCard && progress == null && sourcesReady &&
                        update.sourcePublicationId != null && _streams.value is UiState.Success &&
                        sourcePublicationBridge.publicationId(request) == update.sourcePublicationId &&
                        providers == previousProviders
                    val providersChanged = if (progress == null) !sameMovieRows else providers != previousProviders
                    val raw = if (update.selectionOnly) {
                        // A deadline releases the current choice. Keep the latest cache decorations
                        // and never reintroduce revoked rows or run a second cache probe.
                        if (update.sourcePublicationId == null ||
                            sourcePublicationBridge.publicationId(request) != update.sourcePublicationId) return@collect
                        sourcePublicationBridge.currentGroups(request) ?: return@collect
                    } else {
                        // Keep locally bound server rows out of add-on contribution, pooling and cache probes.
                        sourceModel.setMediaServerGroups(servers)
                        previousProviders = providers
                        // A server-only update preserves existing cache badges and the latest pool revocation.
                        if (!providersChanged) sourcePublicationBridge.currentGroups(request) ?: return@collect
                        else sourcePublicationBridge.accept(request, update.sourcePublicationId, providers)
                    }
                    // Immediate paint and the once-latched Smart Source pick share the same captured
                    // admission/title-match policy as the coalescer. Keep [raw] for model/capture/cache:
                    // contribution capture intentionally precedes viewer-only display filtering.
                    val displayContext = lastCtx?.takeIf { it.requestGeneration == request.generation } ?: ctx
                    // This receipt may paint combined server rows or skip publication altogether.
                    val displayRaw by lazy(LazyThreadSafetyMode.NONE) { SourceListModel.displayGroups(raw, displayContext) }
                    if (awaitingMovieChoice) {
                        previewRequest = request
                        _manualMovieRowsOnly.value = true
                    }
                    if (!update.selectionOnly) {
                        if (progress?.addonsUnavailable == true && raw.isEmpty() && servers.isEmpty()) {
                            // Retain the ordinary add-on error alongside any recoverable server.
                            sourcesReady = false
                            _streams.value = UiState.Error("Couldn’t load your add-on sources.")
                        } else if (progress != null) {
                            // Paint the first admitted rows. Later contributions go through the coalescer
                            // so a server answer never replaces an already-ranked list with bare add-ons.
                            if (!sourcesReady) {
                                val visible = SourceListModel.displayGroups(raw + servers, displayContext)
                                if (visible.isNotEmpty() || update.terminal) {
                                    sourcesReady = true
                                    _streams.value = UiState.Success(visible)
                                }
                            }
                        } else if (!sameMovieRows && (displayRaw.isNotEmpty() || update.terminal)) {
                            sourcesReady = true
                            _streams.value = UiState.Success(displayRaw)
                        }
                        if (providersChanged) sourceModel.setRawGroups(raw)
                        partySettlement.value = request.takeIf { update.terminal && !update.timedOut && update.loaded == update.total }
                        if (providersChanged && raw.isNotEmpty()) {
                            runCacheCheck(raw, episodeId, season, episodeNum, request, ctx.contentId)
                        }
                    }
                    // Publish the rival's rows before enabling Watch. A rank started on
                    // the preview cannot replace them while the new assembly is in flight.
                    if (previewRequest === request && !awaitingMovieChoice) {
                        _manualMovieRowsOnly.value = false
                        if (sourceModel.matchesSourceInputs(sourceModel.state.value)) previewRequest = null
                    }
                    showServerProgress(progress?.copy(pending = progress.pending || !update.selectionReady,
                        canRetry = progress.canRetry && update.terminal))
                    if (update.selectionReady) sourceSettlement.value = EpisodeSourceSettlement(request, settled = true,
                        partial = update.takeIf { advance?.proof?.stableDirectGroup == true ||
                            resumeInstallation != null && it.settledEpisodeSources.isNotEmpty() },
                        freshPublication = update.sourcePublicationId?.takeIf {
                            forceRefresh && advance != null && !update.timedOut && !update.selectionOnly && !update.manualMovieRowsOnly
                        })
                    else if ((type == MediaType.SERIES || type == MediaType.MOVIE) && !sourceSettlement.value.settled)
                        sourceSettlement.value = EpisodeSourceSettlement(request,
                            partial = update.takeIf { it.settledEpisodeSources.isNotEmpty() || it.settledMovieSources.isNotEmpty() })
                    if (type == MediaType.MOVIE && directMovieReply.subscriptionCount.value > 0 && progress == null &&
                        servers.isEmpty() && ctx.prefs.useAddonOrder && ctx.pin == null &&
                        update.isDirectMovieReply(repo::isSourcePoolPublicationCurrent) && displayRaw.isNotEmpty()
                    ) directMovieReply.tryEmit(request to _streams.value)
                    // Smart Source Selection auto-pick (viewer opt-in, once per episode tap): play the
                    // best-ranked source of the FRESH raw groups straight away. Ranked directly (not via
                    // [bestSource]) because the assembly coalescer may still hold the previous episode's
                    // list at this instant; auto-playing a stale episode's source would be worse than no
                    // auto-pick. Backing out of the player reveals the full source list (the escape hatch).
                    //
                    // An auto-ADVANCE pick additionally carries the just-finished play's continuity
                    // signature + bingeGroup so the ranking's next-episode bonuses keep the binge on the
                    // same release family; it also reports a no-source dead end through [_playback] so
                    // the shell's Up Next overlay can bail instead of sitting on "Starting…" forever.
                    val autoPickLease = autoPickIntent.consume(update.selectionReady)
                    if (autoPickLease != null) {
                        val hint = pendingAdvanceHint
                        pendingAdvanceHint = null
                        val episodeBudget = automaticEpisodeBudget?.takeIf { it.first === request }?.second
                        val sticky = if (hint != null || !titleActionsAllowed) bingePreference() else sourceSticky.preference(id)
                        val unhealthy: (String) -> Boolean = { addon -> ProviderHealth.penaltyActive(addon) }
                        var rankedGroups: List<StreamGroup> = emptyList()
                        val pick = if (hint != null || episodeBudget != null) {
                            val assembled = sourceModel.awaitSettledTarget(
                                requestGeneration = request.generation,
                                streamId = episodeId,
                                deadlineMs = episodeBudget?.sourceRemainingMs() ?: AUTO_NEXT_ASSEMBLY_DEADLINE_MS,
                            )
                            if (!sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) return@collect
                            assembled?.let { state ->
                                val visible = sourcePublicationBridge.visibleGroups(request, state.groups)
                                rankedGroups = if (hint == null) visible else
                                    automaticChoiceForAdvance(episodeId)?.eligible(visible).orEmpty()
                                if (rankedGroups === state.groups) state.best else StreamRanking.best(
                                    rankedGroups,
                                    continuity = hint?.first,
                                    binge = hint?.second,
                                    pin = currentPin(),
                                    sticky = sticky,
                                    providerPenalty = unhealthy,
                                    prefs = ctx.prefs,
                                    keepInstantSource = ctx.keepInstantSource,
                                    automaticBinge = ctx.automaticBinge,
                                )
                            }
                        } else {
                            StreamRanking.best(
                                displayRaw,
                                continuity = null,
                                pin = currentPin(),
                                sticky = sticky,
                                providerPenalty = unhealthy,
                                prefs = ctx.prefs,
                            )
                        }
                        if (!autoPickIntent.accepts(autoPickLease)) return@collect
                        DiagnosticsLog.log("binge", "next episode pick=${if (pick != null) "found" else "none"} " +
                            "resolution=${pick?.let(StreamRanking::knownResolution) ?: "-"} floor=${sticky?.resolution ?: "-"} " +
                            "floor_met=${pick?.let { StreamRanking.meetsQualityFloor(it, sticky?.resolution) } ?: "-"} " +
                            "auto_advance=${hint != null} keep_instant=${ctx.keepInstantSource} " +
                            "peer=${pick?.let(StreamRanking::isPeerToPeer) ?: "-"}")
                        when {
                            pick != null -> playAutomatically(pick, preserveAudioIntent = hint != null,
                                randomPlay = if (hint == null) randomEpisodePlayLease?.takeProviderPlay(request) else null,
                                bingeQualityFloor = if (hint != null) sticky?.resolution else null,
                                fallbacks = if (hint != null && ctx.keepInstantSource)
                                    bingeFallbacks(rankedGroups, hint, sticky, ctx.prefs) else emptyList())
                            hint != null || episodeBudget != null -> _playback.value = Playback.Failed("No playable source for this episode.")
                        }
                    }
                }
            }
        } catch (error: Throwable) {
                if (error is CancellationException) {
                    currentCoroutineContext().ensureActive()
                    if (detail?.hasEpisodeChoices != true) throw error
                }
                if (
                    episodeId == _selectedEpisodeId.value &&
                    sourceRequestFence.accepts(request, sourceSticky.currentProfileId())
                ) {
                    if (reloadChangedSources()) return
                    // An auto-advance load failure must reach the shell's Up Next overlay (it observes
                    // [playback], not [streams]); a Smart-Source tap keeps today's streams-Error surface.
                    if (pendingAutoPick && pendingAdvanceHint != null) {
                        _playback.value = Playback.Failed(error.message ?: "Couldn't load the next episode's sources.")
                    }
                    pendingAutoPick = false
                    pendingAdvanceHint = null
                    clearServerRequest()
                    if (error is SourceLookupFailed) {
                        sourcePublicationBridge.accept(request, error.publication, emptyList())
                        showSourceFailures(error.publication)
                    }
                    if (detail?.hasEpisodeChoices == true) sourcesReady = false
                    _streams.value = UiState.Error(if (error is CancellationException) "Episode selection expired"
                        else error.message ?: "Something went wrong loading your add-ons.")
                    sourceSettlement.value = EpisodeSourceSettlement(request, settled = true)
                }
        }
        } finally {
            if (forceRefresh) sourceRequestFence.finishRefresh(request)
        }
    }

    /// The frozen ranking context [sourceModel] assembles against: the real user preference snapshot + the
    /// effective per-title / provider pin (so a re-rank of the merged list keeps a pinned source on top and
    /// honours the user's filters), the chosen episode's [SourceListModel.Context.streamId], and the
    /// canonical [SourceListModel.Context.contentId] that owns TorBox rows and seeds the Singularity hoard.
    private fun buildContext(
        episodeId: String?,
        contentId: String?,
        request: SourceRequestFence.Token,
        advanceHint: Pair<String?, String?>?,
    ): SourceListModel.Context =
        SourceListModel.Context(
            metaId = id,
            streamId = episodeId,
            requestGeneration = request.generation,
            continuity = advanceHint?.first,
            binge = advanceHint?.second,
            // isKids rides the snapshot so a Kids profile's content guard (hard-hide adult/junk; Avoid
            // words always DROP, never merely demote) is live in the frozen reading, mirroring Apple's
            // `ProfileStore.activeIsKids()` read inside `passesUserFilters`.
            prefs = playbackSourcePreferences(),
            sourceAudioHint = _sourceAudioLanguageHint.value,
            directLinksOnly = PlaybackBehaviorSettings.directLinksOnly(app),
            pin = currentPin(),
            contentId = contentId,
            titleMatch = titleMatchTarget(episodeId),
            titleMatchThreshold = sourcePrefs.titleMatchThreshold,
            sticky = advanceHint?.let { bingePreference() },
            automaticBinge = advanceHint != null,
            keepInstantSource = advanceHint != null && keepsInstantSource(),
        )

    private fun bingePreference(): SeriesSourceSticky.Preference? {
        if (!titleActionsAllowed) return null
        if (type != MediaType.SERIES) return null
        val anchor = bingeAnchor
        return if (anchor != null && anchor.token.profile == sourceSticky.currentProfileId()) anchor.choice
        else sourceSticky.preference(id)
    }

    private fun keepsInstantSource(): Boolean = bingePreference()?.keepsInstantSource == true

    /** The ranked rows an automatic binge pick falls back to when the binge transport refuses its hash. */
    private fun bingeFallbacks(
        groups: List<StreamGroup>,
        hint: Pair<String?, String?>?,
        sticky: SeriesSourceSticky.Preference?,
        prefs: com.vortx.android.sources.SourcePrefsSnapshot,
    ): List<StreamSource> = StreamRanking.rankedCandidates(groups, continuity = hint?.first, binge = hint?.second,
        pin = currentPin(), sticky = sticky, providerPenalty = { addon -> ProviderHealth.penaltyActive(addon) },
        prefs = prefs, keepInstantSource = true, automaticBinge = true)

    private fun stageSourcePresentation(
        source: StreamSource,
        playable: Playable,
        stickyWrite: SeriesSourceSticky.WriteToken?,
        explicit: Boolean,
        continuation: Boolean,
    ) {
        sourcePresentation = null
        if (playable.isLive || playable.isTrailer || playable.mountIdentity == null) return
        val request = sourceRequestFence.currentToken() ?: return
        val epoch = seriesOwner ?: return
        val viewer = repo.continueWatchingOwner()
        val account = LastStreamStore.confirmedOwner() ?: return
        val actionOwner = debridKeys.ownerToken()
        val revision = debridKeys.currentCredentialRevision()
        val stored = resumeRef?.takeIf {
            it.targetId == playable.watchPartyVideoId && it.url == playable.url &&
                it.source === source && it.ref.owner == actionOwner
        } ?: playable.torrentFile?.ref?.takeIf {
            source.isTorrent && !playable.isTorrent && it.url == playable.url && it.owner == actionOwner &&
                it.credentialRevision == revision && it.fileIdx == source.fileIdx &&
                it.infoHash.equals(source.torrentRouteHash(), true) && source.permitsDebrid(it.service) &&
                playable.providerIsCurrent()
        }?.let { ref ->
            playable.watchPartyVideoId?.let { video ->
                NativeDebridResumeRef(video, ref, source, ref.url, System.currentTimeMillis())
            }
        }
        sourcePresentation = SourcePresentation(source, playable, stickyWrite, explicit, continuation, stored, request) { activeRequest ->
            lastPlayedSource === source && sourceSwitchCommitGate.isValid() && PlaybackOwnerEpoch.isCurrent(epoch) &&
                viewer == repo.continueWatchingOwner() && account == LastStreamStore.confirmedOwner() &&
                (_selectedEpisodeId.value ?: id) == playable.watchPartyVideoId && isActionOwnerCurrent(actionOwner) &&
                revision == debridKeys.currentCredentialRevision() &&
                sourceRequestFence.accepts(activeRequest, sourceSticky.currentProfileId())
        }
    }

    private fun restorePresentation(previous: SourcePresentation?) {
        if (previous == null || sourcePresentation !== previous) return
        val restored = sourceRequestFence.currentToken() ?: return
        val original = previous.request
        if (previous.restore(restored)) bingeAnchor?.takeIf { it.request === original }?.request = restored
    }

    private data class PresentedDialogue(val preferred: String?, val heard: String?)

    private fun presentedDialogue(progressOwner: String): PresentedDialogue? {
        val presentation = sourcePresentation?.takeIf { it.progressOwner == progressOwner } ?: return null
        val mount = acceptedMount?.takeIf { it.source === presentation.source && it.owner == repo.continueWatchingOwner() }
            ?: return null
        val current = automaticAccess() ?: return null
        if (!mount.access.sameOwner(current)) return null
        val heard = mount.heardLanguage?.invoke(mount.playable)
        return PresentedDialogue(mount.access.dialogueForRecord(current, mount.playable, heard),
            playbackAudioLanguage(heard))
    }

    private var presentedInPlayer: ((Playable, Episode) -> Boolean)? = null

    private fun canResumeShownEpisode(target: Episode): Boolean =
        acceptedMount?.playable?.let { presentedInPlayer?.invoke(it, target) } == true

    fun confirmPresentedSource(video: Playable, progressOwner: String, heardLanguage: ((Playable) -> String?)? = null,
                               hasShown: ((Playable, Episode) -> Boolean)? = null,
                               repairLanguage: ((Playable) -> String?)? = null) {
        if (!titleActionsAllowed) return
        val presentation = sourcePresentation ?: return
        val first = presentation.progressOwner == null
        if (first) {
            if (!presentation.confirms(video, progressOwner)) return
        } else if (presentation.progressOwner != progressOwner || presentation.failedRow(video) == null) return
        presentedInPlayer = hasShown
        acceptedMount?.takeIf { it.playable.mountIdentity === video.mountIdentity && it.source === presentation.source }
            ?.let { mount ->
                mount.heardLanguage = heardLanguage
                mount.repairLanguage = repairLanguage
            }
        if (!first) return
        sourceObservations.started(presentation.source)
        val source = presentation.source
        val stored = presentation.resume
        // A retired publication cannot confirm or invalidate the last presented file.
        if (!choosingDownloadSource) sourcePublicationBridge.currentGroups(presentation.request)?.let { groups ->
            val dialogue = presentedDialogue(progressOwner)
            lastStreamStore.saveReady(id, type, video, source, stored?.ref,
                stored?.savedAtMs, progressOwner, groups, dialogue?.preferred, heardLanguage = dialogue?.heard)
        }
        if (presentation.explicit) presentation.stickyWrite?.let {
            sourceSticky.record(it, source.addon, source.bingeGroup, StreamRanking.knownResolution(source))
        }
        rememberWatchedClass(presentation.stickyWrite, video, presentation.explicit, presentation.continuation)
        invalidateWarmNextSource()
        presentation.pendingSize?.let { (width, height) -> recordBingeDimensions(video, width, height) }
    }

    /**
     * The anchored playback's decoded picture moves the floor ([SeriesSourceSticky.decodedFloor]): a rejected
     * automatic pick never lowers it, and an automatic picture never lifts it above the anchored label.
     */
    fun recordBingeDimensions(playable: Playable, width: Int, height: Int) {
        val presented = sourcePresentation ?: return
        if (!presented.dimensions(playable, width, height)) return
        observeCalendarQuality(presented, playable, width, height)
        val lines = BingeQualityAdmission.decodedResolutionClass(width, height)
        acceptedMount?.takeIf {
            it.playable.mountIdentity === playable.mountIdentity && it.playable.watchPartyVideoId == playable.watchPartyVideoId &&
                width > 0 && height > 0 && (height > it.height || lines > it.decodedClass) &&
                isRouteAdmissionCurrent() && it.owner == repo.continueWatchingOwner()
        }?.let {
            it.height = maxOf(it.height, height)
            it.decodedClass = maxOf(it.decodedClass, lines)
            invalidateWarmNextSource()
        }
        val anchor = bingeAnchor ?: return
        if (width <= 0 || height <= 0 || playable.isLive || playable.isTrailer ||
            !isRouteAdmissionCurrent() || !sourceRequestFence.accepts(anchor.request, sourceSticky.currentProfileId()) ||
            anchor.request.targetId == null || playable.watchPartyVideoId != anchor.request.targetId ||
            playable.url != anchor.url) return
        val tier = SeriesSourceSticky.decodedTier(lines) ?: return
        val floor = SeriesSourceSticky.decodedFloor(anchor.choice.resolution, tier, anchor.label, anchor.explicit, anchor.reanchored)
            ?: return
        if (anchor.explicit) sourceSticky.recordDecodedResolution(anchor.token, anchor.choice, floor)
        anchor.choice = anchor.choice.copy(resolution = floor)
        invalidateWarmNextSource()
    }

    /** Only a measured, presented file from one current installation can supply an indicator. */
    private fun observeCalendarQuality(presented: SourcePresentation, video: Playable, width: Int, height: Int) {
        if (width < 1280 || height < 720 || video.privateSession != null || liveStation != null ||
            video.isTrailer || video.isLive || video.isTorrent || choosingDownloadSource) return
        val target = video.watchPartyVideoId ?: return
        if (target != (_selectedEpisodeId.value ?: id)) return
        val detail = (_meta.value as? UiState.Success)?.data ?: return
        if (detail.id != id || detail.type != type) return
        val identity = detail.releasePlaybackKey(target) ?: return
        val viewer = sourceObservationOwner() ?: return
        val owner = repo.continueWatchingOwner()
        val profile = EpisodeNotificationOwner.parse(owner.accountSlot, owner.profileId) ?: return
        val consent = NewEpisodeNotifications.reminders(app).indicatorConsent(profile) ?: return
        val row = presented.source
        val installation = row.sourceInstallation ?: return
        if (row.nativePlaybackToken.isNullOrBlank() || row.communityJsTransport || row.isYouTubeTrailer) return
        val group = sourcePublicationBridge.currentGroups(presented.request)?.singleOrNull { group ->
            group.streams.any { it.sourceInstallation === installation && it.nativePlaybackToken == row.nativePlaybackToken }
        } ?: return
        if (group.base.isBlank()) return
        val provider = com.vortx.android.iptv.guideDigest(group.base)
        val epoch = PlaybackOwnerEpoch.capture() ?: return
        val selected = ProfileStore.sharedOrNull()?.preparedPlaybackAccess ?: return
        val credentials = viewer.credentials
        ReleaseIndicators.current.record(consent, identity, row, width, height,
            android.os.SystemClock.elapsedRealtime(), provider) {
            PlaybackOwnerEpoch.isCurrent(epoch) && ProfileStore.sharedOrNull()?.preparedPlaybackAccess === selected &&
                DebridKeys.credentialRevision.value == credentials
        }
    }

    /** Capture the transport and release only after the owner and target have accepted playback. */
    private fun rememberWatchedClass(
        token: SeriesSourceSticky.WriteToken?,
        playable: Playable,
        explicit: Boolean,
        continuation: Boolean,
    ): Boolean {
        if (token == null || type != MediaType.SERIES) return false
        val request = sourceRequestFence.currentToken() ?: return false
        val source = lastPlayedSource ?: return false
        val observed = SeriesSourceSticky.watchedClass(servedPeerToPeer = playable.isTorrent)
        val live = bingeAnchor?.takeIf { it.token.profile == sourceSticky.currentProfileId() }?.choice
        val remembered = bingePreference()
        val floor = SeriesSourceSticky.anchoredFloor(live, bingePreference(), source.addon, source.bingeGroup,
            StreamRanking.knownResolution(source), explicit, continuation)
        val reanchored = !explicit && !continuation && SeriesSourceSticky.reanchors(remembered, source.addon, source.bingeGroup)
        val choice = SeriesSourceSticky.Preference(source.addon, source.bingeGroup, floor, observed)
        bingeAnchor = BingeAnchor(request, token, playable.url, explicit, continuation && !explicit, choice,
            label = StreamRanking.knownResolution(source), reanchored = reanchored)
        if (!sourceSticky.recordWatchedClass(token, observed, explicit)) return false
        DiagnosticsLog.log("binge", "accepted continuity class=${observed.storageValue} manualSource=$explicit")
        return true
    }

    /// The opened movie or episode for the optional title-match filter; a channel or TV page has no single release.
    private fun titleMatchTarget(episodeId: String?): SourceTitleMatch.Target? {
        val detail = (_meta.value as? UiState.Success)?.data ?: return null
        return when (detail.type) {
            MediaType.MOVIE -> SourceTitleMatch.Target(detail.name, year = SourceTitleMatch.year(detail.releaseInfo))
            MediaType.SERIES -> detail.videos.firstOrNull { it.id == episodeId }
                ?.let { SourceTitleMatch.Target(detail.name, season = it.season, episode = it.episode) }
                ?: SourceTitleMatch.Target(detail.name)
            else -> null
        }
    }

    /** Manual Best must use this title's audio, filters and ranking preferences. */
    internal fun manualSourcePreferences() = lastCtx?.prefs ?: playbackSourcePreferences()

    private fun playbackSourcePreferences() = sourcePrefs.snapshot(
        playbackAudioPreference.languages(_sourceAudioLanguageHint.value, trackPrefs.current.audioLanguages),
        isKids = ProfileStore.sharedOrNull()?.activeIsKids == true,
    )

    /// Query the user's debrid account for which of the loaded torrents it has CACHED, then use the result to
    /// (a) feed the failover race + resume ([cachedHashes] / [cachedUsenetURLs]) and (b) badge + rank up the
    /// account-cached add-on torrents that carried no cache tag (re-fed to [sourceModel] so the same
    /// [StreamRanking] the app uses lights the badge + applies the cache bonus). No key -> no network, no
    /// badge. Guards against a superseding episode selection landing first.
    private fun runCacheCheck(
        raw: List<StreamGroup>,
        episodeId: String?,
        season: Int?,
        episodeNum: Int?,
        request: SourceRequestFence.Token,
        contentId: String?,
    ) {
        // Retire the previous decoration even when this publication is direct-only.
        val cacheGeneration = cacheCheckGate.begin()
        cacheCheckJob?.cancel()
        if (!hasTorrentProbeCandidate(raw, torbox.streamsFor(contentId))) return
        if (!debrid.hasAnyResolver && !debrid.hasUsenetResolver) return
        val owner = debridKeys.ownerToken() ?: return
        val credentialRevision = debridKeys.currentCredentialRevision()
        val cacheDisplayRevision = DebridKeys.credentialRevision.value
        val playbackOwner = PlaybackOwnerEpoch.capture()
        cacheCheckJob = viewModelScope.launch {
            // Gather over the CURRENT lanes for this title (repository raw groups + TorBox), never an
            // independent frontend pool snapshot or a possibly-stale prior assembly. Late-arriving TorBox
            // torrents self-badge from the index's own check_cache tag, so they need no account round trip here.
            val laneStreams = sourcePublicationBridge.visibleGroups(request, raw).flatMap { it.streams } +
                torbox.streamsFor(contentId)
            val hashes = TorrentProbeBatch(laneStreams) {
                playbackOwner != null && PlaybackOwnerEpoch.isCurrent(playbackOwner) &&
                    cacheCheckGate.isCurrent(cacheGeneration)
            }
            if (hashes.isEmpty()) return@launch
            val hits = debrid.cacheCheck(hashes, owner)
            if (
                !hashes.current() || episodeId != _selectedEpisodeId.value ||
                !sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) ||
                !cacheCheckGate.isCurrent(cacheGeneration) ||
                !debridKeys.isCurrent(owner) ||
                debridKeys.currentCredentialRevision() != credentialRevision ||
                DebridKeys.credentialRevision.value != cacheDisplayRevision
            ) {
                return@launch
            }
            // Usenet cached is already index-confirmed in the stream text (the TorBox search check_cache tag),
            // so derive the failover's cached-usenet set from that rather than a second md5 round trip.
            val cachedUsenetUrls = laneStreams
                .filter { it.isUsenet && StreamRanking.isCachedSource(it) }
                .mapNotNull { it.nzbUrl }
                .toSet()
            val torrentServices = torrentServicesFromCacheHits(hits)
            debridCacheEvidence = DebridCacheEvidence(
                owner = owner,
                credentialRevision = credentialRevision,
                torrentServices = torrentServices,
                usenetUrls = cachedUsenetUrls,
                competing = hits.filterValues { it.confirmed.size > 1 }.mapValues { it.value.confirmed },
                request = request,
                eventRevision = cacheDisplayRevision,
                playbackOwner = playbackOwner,
            )
            // Badge + rank up any account-cached add-on torrent the add-on itself did not tag.
            val decorated = com.vortx.android.sources.markAccountConfirmedCache(
                decorateCached(raw, torrentServices.keys), torrentServices.keys, cacheDisplayRevision,
            )
            if (decorated !== raw) playbackResolveFence.awaitContinueHandoff(request, _playback)
            if (
                episodeId == _selectedEpisodeId.value &&
                sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
                cacheCheckGate.isCurrent(cacheGeneration) && hashes.current() &&
                debridKeys.isCurrent(owner) &&
                debridKeys.currentCredentialRevision() == credentialRevision &&
                DebridKeys.credentialRevision.value == cacheDisplayRevision
            ) {
                if (decorated !== raw) {
                    val latest = sourcePublicationBridge.currentGroups(request) ?: return@launch
                    retainIndexedTorrentEvidence(raw, decorated, CACHED_MARKER, CACHED_ID_SUFFIX)
                    val rows = if (latest === raw) decorated else keepSourceDecorations(latest, decorated)
                    sourceModel.setRawGroups(sourcePublicationBridge.recordDecoration(request, rows))
                }
                torbox.retireWaitingEvidence(contentId, request.generation, credentialRevision, torrentServices.keys)
                // Consume this already-completed round only. The result never gates a source or a retry.
                if (!DiagnosticsLog.probeEnabled || !SourceDecisions.settlementEnabled || playbackOwner == null ||
                    hits.size !in 1..4096 || ProfileStore.sharedOrNull()?.activeIsKids != false) return@launch
                val sample = sourceModel.state.value
                if (sample.requestGeneration != request.generation || sample.streamId != episodeId) return@launch
                val target = when ((_meta.value as? UiState.Success)?.data?.type) {
                    MediaType.MOVIE -> if (episodeId == null) null else return@launch
                    MediaType.SERIES -> if (episodeId != null && season != null && season >= 0 &&
                        episodeNum != null && episodeNum > 0) DebridResolver.Episode(season, episodeNum) else return@launch
                    else -> return@launch
                }
                val rawComplete = partySettlement.value === request
                val inputsCurrent = sourceModel.observationGuard(sample)
                fun current() = inputsCurrent() && (partySettlement.value === request) == rawComplete &&
                    sourcesReady && isRouteAdmissionCurrent() && ProfileStore.sharedOrNull()?.activeIsKids == false &&
                    episodeId == _selectedEpisodeId.value && cacheCheckGate.isCurrent(cacheGeneration) &&
                    sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
                    PlaybackOwnerEpoch.isCurrent(playbackOwner) && debridKeys.isCurrent(owner) &&
                    debridKeys.currentCredentialRevision() == credentialRevision &&
                    DebridKeys.credentialRevision.value == cacheDisplayRevision &&
                    sourcePublicationBridge.visibleGroups(request, sample.groups) === sample.groups
                if (!current()) return@launch
                val message = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Default) {
                    val rows = SourceCacheObservation.rows(sample.groups, hits, target) ?: return@withContext null
                    SourceDecisions.observe(rows, pending = !rawComplete || !sourceModel.observationSettled(sample),
                        deadline = false)
                }
                if (message != null && current() && SourceDecisions.settlementEnabled) {
                    DiagnosticsLog.probe("sources") { message }
                }
            }
        }
    }

    /// Fold a "cached" marker into the add-on torrents whose infoHash the account confirmed cached and that do
    /// not already read cached, so the text-based [StreamRanking] lights the badge + applies the +cache bonus.
    /// The marker rides the description AND a cache-busting id suffix (the score/quality caches key on the id),
    /// while the id's handle (`substringBefore('#')`, read by the resolve + dedup paths) is left untouched.
    /// Returns [groups] unchanged (same instance) when nothing needed marking.
    private fun decorateCached(groups: List<StreamGroup>, hashes: Set<String>): List<StreamGroup> {
        if (hashes.isEmpty()) return groups
        var changed = false
        val out = groups.map { group ->
            val streams = group.streams.map { s ->
                val h = s.infoHash?.trim()?.lowercase()
                if (h != null && h in hashes && !StreamRanking.isCachedSource(s)) {
                    changed = true
                    val desc = s.description?.let { "$it · $CACHED_MARKER" } ?: CACHED_MARKER
                    s.copy(description = desc, id = s.id + CACHED_ID_SUFFIX)
                } else {
                    s
                }
            }
            group.copy(streams = streams)
        }
        return if (changed) out else groups
    }

    /// The effective per-title (else provider) source pin, so a re-rank of the merged list floats a pinned
    /// source to the top exactly as the engine repo's first rank does.
    private fun currentPin(): ResolvedPin? = if (!titleActionsAllowed) null else sourcePins.effectivePin(SourcePinContext(id, type == MediaType.SERIES))

    private fun pinContext(): SourcePinContext = SourcePinContext(id, type == MediaType.SERIES)

    private fun readPinUi(): PinUi {
        if (!titleActionsAllowed) return PinUi()
        val ctx = pinContext()
        return PinUi(
            resolved = sourcePins.effectivePin(ctx),
            hasEntry = sourcePins.entryPin(ctx) != null,
            hasGlobal = sourcePins.global != null,
        )
    }

    /// Pin [source] for this title ([SourcePinScope.ENTRY]) or every title ([SourcePinScope.GLOBAL]), from
    /// the source row's long-press menu. A pin is a strong preference (it tops the list + the auto-pick),
    /// never a hard lock; the player failover still hops off it if dead. Mirrors Apple's `pinMenu` actions.
    fun pinSource(source: StreamSource, scope: SourcePinScope) {
        if (!titleActionsAllowed) return
        val request = sourceRequestFence.currentToken() ?: return
        if (!isRouteAdmissionCurrent() || !sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) return
        val group = visiblePlayerGroups().singleOrNull { group -> group.streams.any { it === source } } ?: return
        sourcePins.pin(source, group, scope, pinContext())
        onPinsChanged()
    }

    /// Remove the entry / global pin. Mirrors Apple's Unpin menu actions.
    fun unpinSource(scope: SourcePinScope) {
        if (!titleActionsAllowed) return
        val request = sourceRequestFence.currentToken() ?: return
        if (!isRouteAdmissionCurrent() || !sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) return
        sourcePins.unpin(scope, pinContext())
        onPinsChanged()
    }

    /// A pin edit changes rank order (pinBonus) and the row badges: refresh the pin UI and re-push the last
    /// ranking context with the new effective pin so [SourceListModel] re-ranks the OPEN list (the store
    /// already invalidated the memoized scores). The StateFlow analogue of Apple's `@ObservedObject
    /// pinStore` + published-groups re-rank.
    private fun onPinsChanged() {
        invalidateWarmNextSource()
        _pinUi.value = readPinUi()
        lastCtx?.let { ctx ->
            val updated = ctx.copy(pin = currentPin())
            lastCtx = updated
            sourceModel.setContext(updated)
        }
    }

    /**
     * Apply a temporary source-language preference to the already assembled source groups. Replacing
     * only the frozen ranking snapshot preserves add-on order mode, source type/quality ordering, pins,
     * sticky series continuity, and provider health penalties while avoiding any source refetch.
     */
    fun setSourceAudioLanguageHint(language: String?) {
        val normalized = language?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
        if (_sourceAudioLanguageHint.value == normalized) return
        clearRandomEpisodePick()
        invalidateWarmNextSource()
        // The picker is session-only, but it still changes the immutable ranking input.  Advance the same
        // source request fence used for episode changes so an in-flight assembly for the old language cannot
        // repaint the list after the viewer has selected a new one.  Keep the current groups visible while
        // the coalesced SourceListModel rebuilds against the new context.
        val previousRequest = sourceRequestFence.currentToken()
        // Saving the title can replace the provisional card. The same request still owns
        // the pending rival and watchdog, even when that card may no longer be enriched.
        val pendingPreview = _manualMovieRowsOnly.value && previewRequest === previousRequest
        val awaitingDescription = sourceLoadJob?.isActive == true && lastCtx?.requestGeneration == previousRequest?.generation &&
            (pendingPreview || movieCard?.let { it.detail === (_meta.value as? UiState.Success)?.data } == true)
        if ((_serverProgress.value?.pending == true || awaitingDescription) && previousRequest != null &&
            sourceRequestFence.accepts(previousRequest, sourceSticky.currentProfileId()) && lastCtx != null) {
            // A language change only reorders rows. Keep the pending file or description lookup alive.
            retireAutomaticSourcePick()
            _sourceAudioLanguageHint.value = normalized
            sourceSelectionRevision = DetailSourceSelectionRevision(previousRequest.generation, normalized)
            lastCtx = lastCtx?.copy(prefs = playbackSourcePreferences(), sourceAudioHint = normalized)
            lastCtx?.let(sourceModel::setContext)
            return
        }
        val refreshPicker = continueMount.captureRefresh()
        val token = sourceRequestFence.begin(sourceSticky.currentProfileId(), _selectedEpisodeId.value)
        refreshPicker?.invoke(token)
        cancelSourceRetry()
        sourcePublicationBridge.transferRankingRequest(previousRequest, token)
        sourceLoadJob?.cancel()
        _sourceAudioLanguageHint.value = normalized
        sourceSelectionRevision = DetailSourceSelectionRevision(token.generation, normalized)
        lastCtx?.let { ctx ->
            val updated = ctx.copy(
                requestGeneration = token.generation,
                prefs = playbackSourcePreferences(),
                sourceAudioHint = normalized,
            )
            lastCtx = updated
            sourceModel.setContext(updated)
        }
        if (lastCtx == null) {
            // A picker can be opened while the first source request is still installing its context.  Keep
            // the new language authoritative by restarting that request rather than leaving the model on its
            // empty initial context.
            startSourceLoad(_selectedEpisodeId.value)
        }
    }

    /// Whether the account is signed in, gating the community Singularity SERVE lane. Reads the engine's live
    /// auth state (the engine repo is also the [AuthRepository]); false for the offline preview repo.
    private fun isSignedIn(): Boolean = (repo as? AuthRepository)?.authState?.value is AuthState.SignedIn

    /// Browse a different season's episode list (does NOT touch the sources selection -- the hero keeps
    /// showing whichever episode's sources were last chosen via [selectEpisode]).
    fun selectSeason(season: Int) {
        clearRandomEpisodePick()
        _selectedSeason.value = season
    }

    // An explicit pick wins while a preferred provider is still loading, and after automatic
    // selection has consumed its intent but is still waiting for the assembled ranking.
    private fun retireAutomaticSourcePick() {
        pendingAutoPick = false
        pendingAdvanceHint = null
        episodeBudgetJob?.cancel()
        automaticEpisodeBudget = null
    }

    /// Resolve a chosen source to a [Playable] and request playback. Drives a Resolving -> Ready /
    /// Failed transition so the row can show progress and a resolve failure surfaces instead of
    /// silently doing nothing.
    fun play(source: StreamSource) {
        clearRandomEpisodePick()
        play(source, manualPick = true, startPositionOverrideMs = linkStartOverrideMs())
    }

    /** Opening this sheet is a manual interruption, just like picking a specific row.
     * No lookup, cache check, provider preparation or playback runs here. */
    internal fun openShortlist(viewer: TrackViewer, generation: Long?): Boolean {
        if (choosingDownloadSource || liveStation != null || type != MediaType.MOVIE && type != MediaType.SERIES ||
            _playback.value is Playback.Resolving || _playback.value is Playback.Ready ||
            !admitsPlayedTracks(viewer, generation, _streams.value)) return false
        retireAutomaticSourcePick()
        return true
    }

    internal class ShortlistAdmission(
        val episode: DebridResolver.Episode?,
        val confirmed: (StreamSource) -> Boolean,
        val blocked: (StreamSource) -> Boolean,
        val current: () -> Boolean,
    )

    /** Capture the existing title and verified routes for one publication. No credential read per row. */
    internal fun shortlistAdmission(viewer: TrackViewer, revision: Long, ownerCurrent: () -> Boolean): ShortlistAdmission? {
        val request = sourceRequestFence.currentToken() ?: return null
        val detail = (_meta.value as? UiState.Success)?.data ?: return null
        val shown = _streams.value as? UiState.Success ?: return null
        if (detail.type != type || detail.id != metaId || detail.hasEpisodeChoices || choosingDownloadSource ||
            liveStation != null || _manualMovieRowsOnly.value) return null
        val episode = when (type) {
            MediaType.MOVIE -> if (request.targetId == null || request.targetId == detail.id) null else return null
            MediaType.SERIES -> detail.videos.singleOrNull { it.id == request.targetId && it.hasExplicitSeason &&
                it.hasExplicitEpisode }?.debridEpisodeForResolve() ?: return null
            else -> return null
        }
        val evidence = debridCacheEvidence
        val plan = if (evidence != null && evidence.torrentServices.isNotEmpty() &&
            evidence.forOwner(debridKeys.readDownloadOwner(), debridKeys.currentCredentialRevision()) === evidence)
            torrentRoutePlan() else null
        val settings = SourceSettingsRevision.revision.value
        val selection = sourceSelectionRevision
        val boundary = MediaServerRepository.configurationBoundary.value
        val observations = sourceObservations.changes.value
        val history = sourceObservations.view()
        val target = request.targetId ?: id
        fun current() = ownerCurrent() && admitsPlayedTracks(viewer, request.generation, shown) &&
            _meta.value.let { it is UiState.Success && it.data === detail } &&
            !_manualMovieRowsOnly.value && sourceSelectionRevision === selection &&
            sourceRequestFence.currentToken() === request && sourceObservations.changes.value == observations &&
            SourceSettingsRevision.revision.value == settings && DebridKeys.credentialRevision.value == revision &&
            MediaServerRepository.configurationBoundary.value == boundary
        fun confirmed(row: StreamSource): Boolean {
            if (evidence == null || plan == null || !plan.isCurrent()) return false
            val hash = row.torrentRouteHash() ?: return false
            val service = plan.service(hash, row) ?: return false
            return evidence.request === request && evidence.eventRevision == revision &&
                evidence.playbackOwner === viewer.epoch && debridCacheEvidence === evidence &&
                row.accountConfirmedCacheRevision == revision && row.permitsDebrid(service) &&
                (service == evidence.torrentServices[hash] || service in evidence.competing[hash].orEmpty())
        }
        fun blocked(row: StreamSource): Boolean = failedRows.contains(target, row, System.nanoTime() / 1_000_000L) ||
            when (history[row]) {
                SourceObservation.FAILED, SourceObservation.OPEN_FAILED, SourceObservation.WRONG_LENGTH,
                SourceObservation.STALLED -> true
                else -> false
            }
        return ShortlistAdmission(episode, ::confirmed, ::blocked, ::current).takeIf { current() }
    }

    internal fun playShortlisted(pick: ShortlistPick) {
        if (_playback.value is Playback.Resolving || _playback.value is Playback.Ready) return
        val source = pick.claim(visiblePlayerGroups(), bestSource()) ?: return
        if (source.isTorrent) {
            val evidence = debridCacheEvidence ?: return
            val hash = source.torrentRouteHash() ?: return
            val service = torrentRoutePlan()?.service(hash, source) ?: return
            if (service != evidence.torrentServices[hash] && service !in evidence.competing[hash].orEmpty()) return
        }
        if (!pick.current()) return
        clearRandomEpisodePick()
        play(source, manualPick = true, startPositionOverrideMs = linkStartOverrideMs(), preparedAdmission = pick.current)
    }

    /** Only foreground rows, with their original binding. Never arm an automatic pick or a provider job. */
    internal fun privatePlaybackSources(): List<StreamSource> = visiblePlayerGroups().flatMap { group ->
        group.streams.filter { !it.nativePlaybackToken.isNullOrBlank() && it.isPrivateDirectSource() }
    }

    internal fun privateSelectionCurrent(detail: MetaDetail, target: String?): Boolean =
        isRouteAdmissionCurrent() && (_meta.value as? UiState.Success)?.data === detail &&
            _selectedEpisodeId.value == target && _playback.value is Playback.Idle

    /** Only wait for the foreground rows from Open. The existing private chooser owns all resolution. */
    internal suspend fun awaitPrivateEpisodeChoices(detail: MetaDetail, episode: Episode): Boolean {
        val request = sourceRequestFence.currentToken() ?: return false
        fun current() = request.targetId == episode.id && privateSelectionCurrent(detail, episode.id) &&
            sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
            detail.videos.singleOrNull { it.id == episode.id } == episode
        if (!current()) return false
        withTimeoutOrNull(EpisodeResolutionBudget.SOURCE_MS) {
            sourceSettlement.first { it.request !== request || it.settled }
        }
        return current()
    }

    internal suspend fun resolvePrivateSource(source: StreamSource, detail: MetaDetail, target: String?): Playable? {
        val request = sourceRequestFence.currentToken() ?: return null
        val viewer = seriesOwner ?: return null
        val actionOwner = debridKeys.ownerToken()
        val revision = DebridKeys.credentialRevision.value
        val episode = currentModelEpisode() ?: detail.supplementalEpisodes.singleOrNull { it.id == target }
        if (type != MediaType.MOVIE && (type != MediaType.SERIES || episode == null)) return null
        fun current() = PlaybackOwnerEpoch.isCurrent(viewer) && isActionOwnerCurrent(actionOwner) &&
            revision == DebridKeys.credentialRevision.value && privateSelectionCurrent(detail, target) &&
            sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
            request.targetId == target && privatePlaybackSources().any { it === source }
        if (!current()) return null
        val video = resolveForOwner(source, episode, actionOwner).getOrNull() ?: return null
        if (!current()) {
            video.playbackLease?.close()
            return null
        }
        return video.copy(expectedDurationMs = expectedRuntimeMs(), userForcedSource = true)
    }

    /** Re-evaluate the settled, visible foreground batch. No row from a background lookup
     * crosses this boundary, even if the host changes its choice while a resolver is suspended. */
    internal fun partyCandidate(choice: PartyRecommendation): StreamSource? {
        val request = partySettlement.value ?: return null
        if (choice.manual || choice.match == null || !isRouteAdmissionCurrent() ||
            sourceRequestFence.currentToken() !== request || !sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) ||
            request.targetId != _selectedEpisodeId.value || (request.targetId ?: id) != choice.target.videoId ||
            type != choice.target.type || id != choice.target.id) return null
        val detail = (_meta.value as? UiState.Success)?.data ?: return null
        if (partySelection(detail, request.targetId)?.mediaId != choice.target.mediaId) return null
        val rows = visiblePlayerGroups().flatMap { it.streams }
        return partyUniqueMatch(choice.target.mediaId, choice.match, rows)
    }

    internal fun partyAutoAllowed(row: StreamSource): Boolean =
        autoPickEnabled && playbackOnline() && automaticAccess() != null && row.partyDirectMedia() && row.infoHash == null &&
            !row.isUsenet && !row.isTorrent && row.requestHeaders.isEmpty() && row.externalSubtitles.isEmpty() &&
            row.externalSubtitleTracks.isEmpty() && row.notWebReady != true && !ProviderHealth.penaltyActive(row.addon) &&
            row.nativePlaybackToken != null && row.nativePlaybackToken == bestSource()?.nativePlaybackToken &&
            com.vortx.android.engine.nativeDirectPlayable(row)?.url == row.url

    internal fun playPartyMatch(choice: PartyRecommendation, row: StreamSource, automatic: Boolean, live: () -> Boolean) {
        if (_playback.value is Playback.Resolving || _playback.value is Playback.Ready) return
        val access = automaticAccess() ?: return
        fun current(): Boolean = live() && access.sameOwner(automaticAccess()) &&
            partyCandidate(choice)?.nativePlaybackToken == row.nativePlaybackToken &&
            (!automatic || partyAutoAllowed(row))
        if (!current()) return
        clearRandomEpisodePick()
        // A match can never grant provider authority. Only tapping an actual local source
        // supplies that gesture. Keep the party and lifecycle witness on the main dispatcher.
        play(row, manualPick = false, startPositionOverrideMs = null, preparedAdmission = { current() })
    }

    private fun playAutomatically(source: StreamSource, startPositionOverrideMs: Long? = null,
                                  preserveAudioIntent: Boolean = false, bingeQualityFloor: Int? = null,
                                  fallbacks: List<StreamSource> = emptyList(),
                                  providerRetry: ProviderRenewal? = null,
                                  automaticChoice: AutomaticChoice? = null,
                                  randomPlay: (() -> Boolean)? = null,
                                  preparedAdmission: (() -> Boolean)? = null) {
        val randomLease = randomEpisodePlayLease
        if (randomLease != null && !acceptsRandomEpisodePlayback(randomLease)) {
            retireRandomEpisodePlayback()
            return
        }
        play(source, manualPick = false, startPositionOverrideMs = startPositionOverrideMs,
            freshPlayback = !preserveAudioIntent, bingeQualityFloor = bingeQualityFloor, fallbacks = fallbacks,
            providerRetry = providerRetry, randomPlay = randomPlay, preparedAdmission = preparedAdmission,
            automaticChoice = automaticChoice)
    }

    private fun play(
        source: StreamSource,
        manualPick: Boolean,
        startPositionOverrideMs: Long?,
        freshPlayback: Boolean = true,
        bingeQualityFloor: Int? = null,
        // The ranked rows behind an automatic binge pick, tried when the binge transport refuses its hash.
        fallbacks: List<StreamSource> = emptyList(),
        providerRetry: ProviderRenewal? = null,
        automaticChoice: AutomaticChoice? = null,
        randomPlay: (() -> Boolean)? = null,
        continueWatching: ContinueWatchingStart? = null,
        rememberedService: DebridService? = null,
        indexedResume: IndexedTorBoxResume? = null,
        countedResume: CountedTorrentResume? = null,
        heldUpNext: TorrentRoutePlan? = null,
        continueAudio: PlaybackAudioIntent? = null,
        directRetry: Playable? = null,
        preparedAdmission: (() -> Boolean)? = null,
    ) {
        if (!isRouteAdmissionCurrent()) {
            _playback.value = Playback.Failed("This Continue Watching request expired. Open the title again from Home.")
            return
        }
        if (_playback.value is Playback.Resolving) return
        val request = sourceRequestFence.currentToken() ?: return
        if (!sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) return
        val picker = continueMount.picker
        if (picker != null && (!manualPick || visiblePlayerGroups().none { source in it.streams })) return
        val observationOwner = if (manualPick && !isLivePlayback()) sourceObservationOwner() else null
        val manualDetail = (_meta.value as? UiState.Success)?.data?.takeIf { it.hasEpisodeChoices }
        val manualEpisode = manualDetail?.let {
            if (!manualPick || request.targetId != _selectedEpisodeId.value) return
            it.supplementalEpisodes.singleOrNull { row -> row.id == request.targetId } ?: return
        }
        if (manualPick) retireAutomaticSourcePick()
        if (freshPlayback) resetPlaybackAudioIntent()
        if (freshPlayback) {
            failedHandlesByTarget.remove(_selectedEpisodeId.value ?: id)
            sameSourceReresolved = false
        }
        val stickyWrite = if (titleActionsAllowed && type == MediaType.SERIES) sourceSticky.capture(id) else null
        if (directRetry == null && automaticChoice?.renewed != true && lastPlayedSource != null &&
            handleOf(lastPlayedSource!!) != handleOf(source)) {
            sameSourceReresolved = false   // a different mount gets its own one re-resolve
        }
        _playback.value = Playback.Resolving
        val resumeMs = if (manualEpisode != null) 0L else startPositionOverrideMs?.coerceAtLeast(0L) ?: resumeOffsetMs()
        val episode = manualEpisode ?: currentModelEpisode()
        val actionOwner = debridKeys.ownerToken()
        // Resolve the external-sync identity ONCE here, the one place that knows the meta id + the chosen
        // episode, and ride it on the Playable so the player can scrobble it to Trakt / SIMKL (the engine
        // resolve() only knows the opaque source, not the title identity). Null for an id we can't map, in
        // which case playback simply doesn't scrobble.
        val ref = if (manualEpisode == null) currentMediaRef() else null
        val skipIdentity = if (!titleActionsAllowed) null else (_meta.value as? UiState.Success)?.data?.skipIdentity(metaId, type, request.targetId, episode)
        val advisories = (_meta.value as? UiState.Success)?.data?.contentAdvisories
        val trackFacts = (_meta.value as? UiState.Success)?.data?.takeIf { it.id == metaId && it.type == type }?.trackFacts
        playbackResolveJob?.cancel()
        // Capture, rather than re-read a nullable guard: retiring a random intent must never turn
        // a late resolver into an ordinary, unguarded one.
        val randomAdmission = randomEpisodePlayLease?.takeIf { it.request === request }
        val selection = automaticChoice ?: if (!manualPick && !freshPlayback && directRetry == null) {
            automaticChoiceForAdvance(request.targetId) ?: run {
                _playback.value = Playback.Failed("Choose a source to continue this episode.")
                return
            }
        } else null
        val tappedRoutes = source.sourceInstallation?.usenetRouteSlot?.takeIf { manualPick && source.isUsenet }
            ?.let(usenetRoutes::witness)
        val resolveLease = playbackResolveFence.begin(request) {
            (picker == null || continueMount.picker === picker) && tappedRoutes?.invoke() != false &&
                (manualDetail == null || manualDetail.supplementalEpisodes.any { it == manualEpisode }) &&
                selection?.accepts(source) != false && (randomAdmission == null || acceptsRandomEpisodePlayback(randomAdmission)) &&
                heldUpNext?.isCurrent() != false && preparedAdmission?.invoke() != false
        }
        if (preparedAdmission == null && providerRetry == null && randomAdmission == null &&
            continueWatching == null && directRetry == null && manualDetail == null &&
            (manualPick || selection != null) && source.canRepeatDirectSelection()) {
            resolveLease.repeatSelection = {
                repeatDirectSelection(resolveLease, source) { row, visible ->
                    val renewed = if (selection?.exactRetry == true) this@DetailViewModel.automaticChoice(selection.target, exactRetry = true) else selection
                    if (manualPick || renewed?.accepts(row) == true) {
                        play(row, manualPick, startPositionOverrideMs, false, bingeQualityFloor,
                            automaticChoice = renewed, preparedAdmission = visible)
                    }
                }
            }
        }
        // The list can still be on screen for one frame before the context collector runs.
        if (resolveLease.repeatSelection != null && visiblePlayerGroups().any { source in it.streams } &&
            resolveLease.repeatSelection?.invoke() == true) return
        val playAdmission = selectedProviderPlay(source.takeIf { manualPick && repo is NativeCatalogRepository && !isLivePlayback() }) {
            providerPlayAdmission(manualPick, actionOwner) { canPublishPlaybackResolve(resolveLease) }
                ?: randomPlay?.takeIf { randomAdmission != null }?.let { grant ->
                    { grant() && canPublishPlaybackResolve(resolveLease) }
                }
        }
        playbackResolveJob = viewModelScope.launch(providerRetry ?: kotlin.coroutines.EmptyCoroutineContext) {
            if (!canPublishPlaybackResolve(resolveLease)) {
                retireRejectedPlaybackResolve(resolveLease)
                return@launch
            }
            // An assisted manual selection can never fall through to a peer on a missed cache claim.
            val repair = selection?.repair
            val instantOnly = repair != null || continueWatching != null || (!manualPick && !freshPlayback && keepsInstantSource()) ||
                manualPick && preparedAdmission != null
            val candidates = if (instantOnly && selection == null) BingeCandidates.ordered(source, fallbacks) else listOf(source)
            val copies = if (directRetry != null && fallbacks.isNotEmpty()) listOf(source) + fallbacks else emptyList()
            val (chosen, result) = resolveOrRetireOnChildCancel({ retireRejectedPlaybackResolve(resolveLease) }) {
                withBingeTransport(instantOnly) {
                    if (copies.isNotEmpty()) return@withBingeTransport BingeCandidates.firstVerified(copies, { row, video ->
                        video.url == row.url && video.headers.isEmpty() && video.transportUrl == null &&
                            video.playbackLease == null && video.providerRenewal == null && !video.communityJsTransport &&
                            !video.viaStreamingServer && video.audioUrl == null &&
                            video.playbackContext?.owner == directRetry?.playbackContext?.owner &&
                            video.playbackContext?.nativeSessionRevision == directRetry?.playbackContext?.nativeSessionRevision &&
                            video.providerIsCurrent() && video.selectionIsCurrent() &&
                            continueWatching?.acceptsPlayback(video, id, request.profileId, bingeQualityFloor) == true
                    }) { row ->
                        if (!canPublishPlaybackResolve(resolveLease)) Result.failure(CancellationException("Retry superseded"))
                        else resolvePlaybackChoice(null) { resolveForOwner(row, episode, actionOwner) }
                    }
                    BingeCandidates.firstPlayable(candidates, instantOnly) { candidate ->
                        // Only the tapped row carries the manual permission; a fallback row resolves as an automatic pick.
                        resolvePlaybackChoice(playAdmission.takeIf { candidate === source }) {
                            withTappedRoutes(source, tappedRoutes) {
                                if (repair != null && candidate === repair.source && source.isTorrent) {
                                    resolveHeldFile(source, episode, actionOwner, saved = repair.service,
                                        canDispatch = { playbackResolveFence.ownsAttempt(resolveLease) }) {
                                        canPublishPlaybackResolve(resolveLease)
                                    }
                                } else if (repair != null) {
                                    val route = source.sourceInstallation?.serviceRoutes
                                    if (candidate !== repair.source || !source.isUsenet || route?.admitsCloud() != true ||
                                        route.routes.addon || route.routes.saved || !canPublishPlaybackResolve(resolveLease))
                                        Result.failure(IllegalStateException("This provider is no longer available."))
                                    else kotlinx.coroutines.withContext(route) { resolveForOwner(source, episode, actionOwner) }
                                } else if (candidate === source && continueWatching != null && source.isTorrent &&
                                    (rememberedService != null || heldUpNext != null))
                                    resolveHeldFile(source, episode, actionOwner, rememberedService, upNextPlan = heldUpNext,
                                        countedResume = countedResume,
                                        indexedResume = indexedResume, canDispatch = { playbackResolveFence.ownsAttempt(resolveLease) }) {
                                        canPublishPlaybackResolve(resolveLease) && preparedAdmission?.invoke() != false
                                    }
                                else if (candidate === source) resolveForOwner(source, episode, actionOwner, explicitPick = manualPick,
                                    serverStartMs = requestedServerStart(manualPick, false, startPositionOverrideMs))
                                else resolveForOwner(candidate, episode, actionOwner)
                            }
                        }
                    }
                } ?: (source to Result.failure(IllegalStateException("Could not start this source.")))
            } ?: return@launch
            if (!canPublishPlaybackResolve(resolveLease)) {
                result.getOrNull()?.playbackLease?.close()
                retireRejectedPlaybackResolve(resolveLease)
                return@launch
            }
            if (chosen !== source) {
                // The transport refused the lead hash; the next ranked row is what plays and what the binge follows.
                DiagnosticsLog.log("binge", "lead hash refused, next ranked source plays")
            }
            val nextPlayback = result.fold(
                onSuccess = { playable ->
                    // An in-player retry has its own measured position. Only a pending card follows the rail.
                    val start = if (continueWatching != null && directRetry == null)
                        pendingContinueStart(continueWatching.offsetMs) else continueWatching
                    if (continueWatching != null && start == null) {
                        playable.playbackLease?.close()
                        Playback.Idle
                    } else if (start != null && chosen.isMediaServer &&
                        !continueWatchingPositionMatches(start.offsetMs, playable.startPositionMs)) {
                        playable.playbackLease?.close()
                        Playback.Failed(com.vortx.android.engine.ServerPositionUnavailable())
                    } else if (playable.url.isBlank() || (instantOnly && playable.isTorrent) ||
                        (directRetry != null && (playable.url != chosen.url || playable.headers.isNotEmpty() ||
                            playable.playbackContext?.nativeSessionRevision != directRetry.playbackContext?.nativeSessionRevision ||
                            playable.playbackContext?.owner != directRetry.playbackContext?.owner ||
                            playable.viaStreamingServer || playable.audioUrl != null || playable.transportUrl != null ||
                            playable.playbackLease != null || playable.providerRenewal != null || playable.communityJsTransport)) ||
                        (continueWatching != null && !continueWatching.acceptsPlayback(playable, id,
                            request.profileId, bingeQualityFloor)) ||
                        selection?.permits(chosen, playable) == false) {
                        runCatching { playable.playbackLease?.close() }
                        Playback.Failed("Could not start this source.")
                    } else {
                        Playback.Ready(
                            playable.copy(
                            mountIdentity = Any(),
                            bingeMeasuredHeight = selection?.proof?.measuredHeight ?: directRetry?.bingeMeasuredHeight,
                            inheritedAudioIntent = selection?.inheritedAudioIntentFor(chosen) ?: directRetry?.inheritedAudioIntent
                                ?: continueAudio?.takeIf { chosen === source && playable.audioUrl == null &&
                                    !playbackSourcePreferences().preferredAudioOnly },
                            startPositionMs = selectedPlaybackStartPosition(nativeEnabled = true,
                                playable.startPositionMs, resumeMs, (start?.offsetMs ?: startPositionOverrideMs).takeIf {
                                    !chosen.isMediaServer || manualPick || selection?.exactRetry == true
                                }),
                            userForcedSource = playable.userForcedSource || manualPick || directRetry?.userForcedSource == true,
                            mediaRef = ref,
                            skipIdentity = skipIdentity,
                            contentAdvisories = advisories,
                            trackFacts = trackFacts,
                            watchPartyVideoId = (episode?.id ?: id).takeIf { titleActionsAllowed },
                            expectedDurationMs = expectedRuntimeMs(),
                            posterUrl = nowPlayingPoster(episode),
                            isLive = isLivePlayback(),
                            episodeTitle = episode?.title?.takeIf { it.isNotBlank() },
                            bingeQualityFloor = selection?.qualityFloor(bingeQualityFloor) ?: bingeQualityFloor.takeUnless { manualPick },
                            ),
                        )
                    }
                },
                // A stopped or still preparing TorBox wait is already said on its source row.
                onFailure = { if (it is TorBoxWaitShownOnRow) Playback.Idle else Playback.Failed(it) },
            )
            // A failed same-file refresh must return to manual choice. Publishing another
            // failure here would send the shell back through the unrelated-source ladder.
            if (directRetry != null && nextPlayback !is Playback.Ready) {
                retireRejectedPlaybackResolve(resolveLease)
                return@launch
            }
            if (copies.isNotEmpty()) {
                if (!publishPlaybackResolve(resolveLease, nextPlayback, chosen, copies)) return@launch
            } else if (!publishPlaybackResolve(resolveLease, nextPlayback, chosen)) return@launch
            if (nextPlayback is Playback.Failed && !nextPlayback.retryServerVersion) {
                if (selection?.deliveries != null) failedRows.record(selection.target, chosen, System.nanoTime() / 1_000_000L)
                sourceObservations.openFailed(chosen, observationOwner, result.exceptionOrNull())
            }
            if (nextPlayback is Playback.Ready) {
                if (directRetry != null) markRenewedDelivery(nextPlayback.playable)
                else if (selection?.renewed == true) markRenewedDelivery(nextPlayback.playable)
                invalidateWarmNextSource()
                stageSourcePresentation(chosen, nextPlayback.playable, stickyWrite, explicit = manualPick,
                    continuation = !manualPick && bingeQualityFloor != null)
            }
        }
    }

    /**
     * Resolve an in-player source or quality pick without publishing through [playback]. The outgoing player
     * remains alive while this suspends. Resolution itself has no source-identity or sticky side effects: those
     * are captured behind [PlayerSourceSwitchResolution]'s explicit commit seam and run only after the player host
     * accepts the exact outer-session/request token. A failed or stale resolve therefore cannot dismiss or poison
     * the healthy playback session underneath it.
     */
    suspend fun resolveSourceSwitch(
        source: StreamSource,
        switchIsCurrent: (() -> Boolean)? = null,
        automatic: Boolean = false,
        refreshedRowCurrent: (() -> Boolean)? = null,
    ): Result<PlayerSourceSwitchResolution> {
        if (_playback.value is Playback.Resolving) return Result.failure(IllegalStateException())
        val request = sourceRequestFence.currentToken() ?: return Result.failure(IllegalStateException())
        if (!sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) {
            return Result.failure(IllegalStateException())
        }
        protectSwitchSelection()
        val before = loadedSelection
        val mount = acceptedMount
        val credential = debridKeys.currentCredentialRevision()
        val audio = playbackAudioPreference.revision
        val selection = if (automatic) {
            automaticChoice(_selectedEpisodeId.value ?: id)?.takeIf { it.accepts(source) }
                ?: return Result.failure(IllegalStateException("Choose a source to continue."))
        } else null
        val stickyWrite = if (titleActionsAllowed && type == MediaType.SERIES) sourceSticky.capture(id) else null
        val manualDetail = (_meta.value as? UiState.Success)?.data?.takeIf { it.hasEpisodeChoices }
        val episode = manualDetail?.let {
            it.supplementalEpisodes.singleOrNull { row -> row.id == request.targetId }
                ?: return Result.failure(IllegalStateException("Episode selection expired"))
        } ?: currentModelEpisode()
        val choice = PlayerSwitchChoice(source, automatic, switchIsCurrent)
        fun manualSelectionCurrent() = choice.current() && refreshedRowCurrent?.invoke() != false &&
            (manualDetail == null || (request.targetId == _selectedEpisodeId.value &&
            manualDetail.supplementalEpisodes.any { it == episode }))
        val actionOwner = debridKeys.ownerToken()
        val ref = if (manualDetail == null) currentMediaRef() else null
        val skipIdentity = if (!titleActionsAllowed) null else (_meta.value as? UiState.Success)?.data?.skipIdentity(metaId, type, request.targetId, episode)
        val advisories = (_meta.value as? UiState.Success)?.data?.contentAdvisories
        val trackFacts = (_meta.value as? UiState.Success)?.data?.takeIf { it.id == metaId && it.type == type }?.trackFacts
        val playAdmission = providerPlayAdmission(!automatic && switchIsCurrent != null, actionOwner) {
            manualSelectionCurrent() && switchIsCurrent?.invoke() == true && sourceSwitchCommitGate.isValid() &&
                sourceRequestFence.accepts(request, sourceSticky.currentProfileId())
        }
        val refreshable = refreshedRowCurrent == null && manualDetail == null && source.canRepeatDirectSelection()
        suspend fun refreshRow(): Result<PlayerSourceSwitchResolution> {
            val now = sourceSelection()
            fun owns(token: SourceRequestFence.Token) = ownsSourceTarget(token) &&
                acceptedMount === mount && mount != null && mount.playable.providerIsCurrent() &&
                isActionOwnerCurrent(actionOwner) && credential == debridKeys.currentCredentialRevision() &&
                audio == playbackAudioPreference.revision && now?.sameSource(sourceSelection()) == true
            if (!changedSourceSelection(before, now) || !owns(request)) {
                return Result.failure(IllegalStateException("Choose another source to continue."))
            }
            val previous = sourcePresentation
            startSourceLoad(request.targetId)
            restorePresentation(previous)
            val next = sourceRequestFence.currentToken()
                ?.takeIf { it !== request && it.targetId == request.targetId && it.profileId == request.profileId }
                ?: return Result.failure(IllegalStateException("Choose another source to continue."))
            val row = awaitReboundRow(next, source) { owns(next) }
                ?: return Result.failure(IllegalStateException("Choose another source to continue."))
            // Rebind the exact row with no repeat of the original Play gesture or transfer grant.
            return withBingeTransport(true) {
                resolveSourceSwitch(row, switchIsCurrent = null, automatic = automatic,
                    refreshedRowCurrent = { owns(next) && reboundDirect(source) == row })
            }
        }
        if (refreshable && changedSourceSelection(before, sourceSelection()) && visiblePlayerGroups().any { source in it.streams })
            return refreshRow()
        val result = choice.resolve(playAdmission) { explicit ->
            resolveForOwner(source, episode, actionOwner, explicitPick = explicit)
        }
        if (
            !manualSelectionCurrent() || selection?.accepts(source) == false || !isActionOwnerCurrent(actionOwner) ||
            !sourceRequestFence.accepts(request, sourceSticky.currentProfileId())
        ) {
            result.getOrNull()?.playbackLease?.close()
            return Result.failure(IllegalStateException(OWNER_CHANGED_MESSAGE))
        }
        return result.mapOwnedPlayable { resolved ->
            if (resolved.url.isBlank() || selection?.permits(source, resolved) == false) throw IllegalStateException()
            lateinit var resolution: PlayerSourceSwitchResolution
            resolution = PlayerSourceSwitchResolution(
                resolvedSource = source,
                playable = resolved.copy(
                    mountIdentity = Any(),
                    bingeQualityFloor = selection?.qualityFloor(continuationFloor()),
                    bingeMeasuredHeight = selection?.proof?.measuredHeight,
                    inheritedAudioIntent = selection?.inheritedAudioIntentFor(source),
                    mediaRef = ref,
                    skipIdentity = skipIdentity,
                    contentAdvisories = advisories,
                    trackFacts = trackFacts,
                    watchPartyVideoId = (episode?.id ?: id).takeIf { titleActionsAllowed },
                    expectedDurationMs = expectedRuntimeMs(),
                    posterUrl = nowPlayingPoster(episode),
                    isLive = isLivePlayback(),
                    episodeTitle = episode?.title?.takeIf { it.isNotBlank() },
                ),
                commitGate = sourceSwitchCommitGate,
                commitAuthorityIsCurrent = {
                    manualSelectionCurrent() && selection?.accepts(source) != false && isActionOwnerCurrent(actionOwner) &&
                        sourceRequestFence.accepts(request, sourceSticky.currentProfileId())
                },
                commitAccepted = {
                    invalidateWarmNextSource()
                    lastPlayedSource = source
                    lastProviderRenewal = resolved.providerRenewal
                    resumeRef = null
                },
                commitPublished = {
                    acceptedMount = mounted(source, resolution.playable)
                    val automaticPick = automatic || resolution.automaticSelection
                    stageSourcePresentation(source, resolution.playable, stickyWrite, explicit = !automaticPick,
                        continuation = automaticPick && bingeAnchor?.continuation == true)
                },
            )
            if (refreshable) resolution.onSelectionExpired { refreshRow() }
            resolution
        }
    }

    /**
     * Resolve the viewer's in-player episode pick through the same target-scoped source assembly and
     * owner fences as Detail playback. The mounted player stays alive while the target episode loads;
     * [PlayerSourceSwitchResolution]'s commit seam publishes identity only after the player accepts its
     * exact request authority. Mirrors [resolveSourceSwitch], scoped to a new episode target.
     */
    suspend fun resolveEpisodeSwitch(
        episodeId: String,
        switchIsCurrent: (() -> Boolean)? = null,
        automatic: Boolean = false,
        advance: Boolean = false,
        confirmedEnglish: ((Playable) -> Boolean)? = null,
        requestCurrent: () -> Boolean,
        resumeRequested: () -> Boolean = { false },
        allowRelist: Boolean = true,
        settleWarm: (suspend (Long, Deferred<Unit>?, () -> Boolean) -> Boolean)? = null,
    ): Result<PlayerSourceSwitchResolution> {
        if (type != MediaType.SERIES || _playback.value is Playback.Resolving) {
            return Result.failure(IllegalStateException())
        }
        val detail = (_meta.value as? UiState.Success)?.data
            ?: return Result.failure(IllegalStateException())
        val target = detail.videos.firstOrNull { it.id == episodeId }
            ?: return Result.failure(IllegalStateException())
        // Play now and keyboard Next are deliberate gestures, but neither chooses a different release.
        val observedEnglish = confirmedEnglish?.takeIf {
            advance && episodeAdvance == null && titleActionsAllowed && nextEpisode() == target &&
                sourcePresentation?.progressOwner != null && ProfileStore.sharedOrNull()?.active?.isKids == false
        }
        // Read at handoff, after any waits. The viewer can pick this episode
        // from the drawer while an automatic request is already in flight.
        fun resumePick() = !automatic && !advance || resumeRequested() || canResumeShownEpisode(target)
        val selection = if (automatic || advance) automaticChoiceForAdvance(target.id, observedEnglish = observedEnglish)
            ?: (if (!automatic && episodeAdvance != null && switchIsCurrent != null)
                automaticChoiceForAdvance(target.id, deliberate = true) else null)
            ?: return Result.failure(IllegalStateException("Choose a source to continue this episode."))
        else if (acceptedMount?.let {
            WatchedRelease.supportsEpisodePick(it.source, it.playable.isTorrent, held = it.playable.providerRenewal != null)
        } == true) {
            // A retried pick still owns its exact episode, never the original provider gesture.
            val picked = ManualEpisodeTarget(target) { requestCurrent() && switchIsCurrent?.invoke() != false }
            automaticChoice(target.id, picked = picked)
                ?: return Result.failure(IllegalStateException("Choose a source to play this episode."))
        } else if (switchIsCurrent == null) {
            return Result.failure(IllegalStateException("Choose a source to play this episode."))
        } else null
        protectSwitchSelection()
        val startSelection = sourceSelection()
        val startAudio = playbackAudioPreference.revision
        // A same-viewer change while finding the next file invalidates the list, not
        // the request. Never replay a provider gesture, permission or old transport.
        fun canRelist(): Boolean {
            if (!allowRelist || selection == null || !requestCurrent() || startAudio != playbackAudioPreference.revision ||
                acceptedMount !== selection.mount || selection.mount.owner != repo.continueWatchingOwner() ||
                !ownsSourceTarget(sourceRequestFence.currentToken() ?: return false) ||
                (_meta.value as? UiState.Success)?.data?.videos?.singleOrNull { it.id == target.id } != target) return false
            val access = automaticAccess() ?: return false
            val now = sourceSelection()
            return startSelection?.sameViewer(now) == true && selection.mount.canRelistDirect(access) &&
                (changedSourceSelection(startSelection, now) || access.credentialRevision != selection.access.credentialRevision)
        }
        suspend fun relist() = withBingeTransport(true) {
            resolveEpisodeSwitch(target.id, null, automatic, advance, confirmedEnglish, requestCurrent, resumeRequested,
                allowRelist = false)
        }
        fun recheckSelection(
            result: Result<PlayerSourceSwitchResolution>,
            preparedRequest: (() -> Boolean)? = null,
        ): Result<PlayerSourceSwitchResolution> {
            val incoming = result.getOrNull() ?: return result
            if (selection == null || incoming.resolvedSource?.canRepeatDirectSelection() != true) return result
            // Discard rolls a cold switch back before the host requests its single new lookup.
            incoming.onSelectionExpired(preparedRequest, canRelist = { preparedRequest?.invoke() != false && canRelist() }) {
                if (preparedRequest?.invoke() != false && canRelist()) relist()
                else Result.failure(IllegalStateException("Episode switch superseded"))
            }
            return result
        }
        val budget = episodeBudget()
        if (settleWarm != null) {
            val outgoing = _selectedEpisodeId.value
            val pending = if (selection != null && nextEpisode()?.id == episodeId && !hasPreparedNextEpisode(episodeId)) {
                preparedEpisodeSlot.pendingTicket()?.takeIf { it.capture.episodeId == episodeId }
            } else null
            fun current() = isRouteAdmissionCurrent() && sourceSwitchCommitGate.isValid() &&
                _playback.value !is Playback.Resolving && _selectedEpisodeId.value == outgoing &&
                (_meta.value as? UiState.Success)?.data.let { live ->
                    live === detail || selection != null && detail.sameEpisodeProgress(live, outgoing)
                } && selection?.current() != false && (pending == null || preparedEpisodeSlot.accepts(pending))
            val accepted = settleWarm(budget.sourceRemainingMs(), pending?.publication, ::current)
            currentCoroutineContext().ensureActive()
            if (!accepted || !current()) return Result.failure(IllegalStateException("Episode switch superseded"))
        }
        // Capture the previous title while its presentation still owns the request.
        val presented = sourcePresentation
        val watched = presented?.presentedSource()
        val from = presented?.request?.targetId
        fun permitsMember(row: StreamSource) = WatchedRelease.permitsPickedMember(row, detail, target, watched, from)
        // Claim before startSourceLoad advances the outgoing request fence. A warm hit does not
        // load providers or resolve again; host acceptance alone installs its source-list context.
        preparedEpisodeSlot.claim(target.id)?.let { claimed ->
            // A switch without a live decoder receipt must resolve normally.
            val pickAllowed = selection != null || requestCurrent() && switchIsCurrent?.invoke() == true &&
                !claimed.episode.playable.isTorrent &&
                permitsMember(claimed.episode.source)
            if (pickAllowed && (claimed.episode.completePublication == null || selection?.canCheckComplete == true)) {
                val prepared = claimed.episode
                val previous = loadedSelection
                val original = claimed.ticket.capture.sourceRequest
                fun directRequestCurrent(): Boolean = selection != null && original != null &&
                    requestCurrent() && sourceRequestFence.currentToken() === original && ownsSourceTarget(original) &&
                    preparedEpisodeSlot.accepts(claimed.ticket) && selection.current() &&
                    prepared.source.canRepeatDirectSelection() && changedSourceSelection(previous, sourceSelection()) &&
                    (_meta.value as? UiState.Success)?.data?.videos?.singleOrNull { it.id == target.id } == target
                val start = when {
                    !resumePick() -> 0L
                    repo !is NativeCatalogRepository -> prepared.playable.startPositionMs
                    else -> try {
                        kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Default) {
                            repo.preparedEpisodePositionMs(prepared.preparation, prepared.source, prepared.playable, target)
                        }
                    } catch (cancelled: CancellationException) {
                        prepared.close()
                        throw cancelled
                    }
                }
                if (!prepared.playable.selectionIsCurrent() && directRequestCurrent()) {
                    prepared.close()
                    // The slot has been consumed. Re-evaluate this same request without
                    // granting another gesture or carrying the old URL into the new list.
                    if (directRequestCurrent()) return withBingeTransport(true) {
                        resolveEpisodeSwitch(target.id, null, automatic, advance, confirmedEnglish, requestCurrent, resumeRequested)
                    }
                    return Result.failure(IllegalStateException("Episode switch superseded"))
                }
                if (start == null || !requestCurrent() || !preparedEpisodeSlot.accepts(claimed.ticket)) {
                    prepared.close()
                    return Result.failure(IllegalStateException("Episode switch superseded"))
                }
                return recheckSelection(preparedEpisodeResolution(claimed, target, detail, selection, start), ::directRequestCurrent)
            }
            claimed.episode.close()
        }
        val previousTarget = episodeSwitchRollbackTarget(lastAcceptedEpisodeId, _selectedEpisodeId.value,
            _selectedSeason.value, detail.videos)
        val previousSource = lastPlayedSource
        val previousRenewal = lastProviderRenewal
        val previousBingeAnchor = bingeAnchor
        val previousPresentation = sourcePresentation
        val previousAcceptedEpisode = lastAcceptedEpisodeId
        val previousManualEpisode = explicitManualEpisodeId
        val previousResume = resumeRef
        val audioRevision = playbackAudioPreference.revision
        val prefs = playbackSourcePreferences()
        // Read the outgoing decoder while its presented source still owns this request.
        val pickOrder = acceptedMount?.takeIf {
            selection == null && it.source === watched && it.owner == repo.continueWatchingOwner() &&
                (it.source.isUsenet || it.source.isTorrent && !it.playable.isTorrent ||
                    !it.source.isTorrent && it.source.bingeGroup.isNullOrBlank() && it.source.url != null)
        }?.let { mount ->
            val access = automaticAccess()?.takeIf(mount.access::sameOwner) ?: return@let null
            val wanted = mount.access.carriedLanguage(access, mount.playable) ?: playbackAudioPreference.language
                ?: mount.heardLanguage?.invoke(mount.playable) ?: mount.access.retryLanguage(access, target.id, mount.playable)
                ?: WatchedRelease.reportedLanguage(mount.source) ?: access.language
            EpisodePickOrder(mount.source, target, prefs, playbackAudioPreference.inherited(wanted), catalogue = detail.name)
        }
        _selectedEpisodeId.value = target.id
        _selectedSeason.value = target.season
        pendingAutoPick = false
        pendingAdvanceHint = null
        startSourceLoad(target.id, switchAddon = if (selection != null) null else bingePreference()?.addon, advance = selection)
        var request = sourceRequestFence.currentToken()
            ?: return Result.failure(IllegalStateException())
        val actionOwner = debridKeys.ownerToken()
        val playAdmission = providerPlayAdmission(!automatic && switchIsCurrent != null, actionOwner) {
            switchIsCurrent?.invoke() == true && sourceSwitchCommitGate.isValid() &&
                sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
                playbackAudioPreference.revision == audioRevision
        }
        // Only a viewer tap with no configured provider can spend a peer grant. A cache
        // observation is owner- and request-bound, and is never a grant to create a transfer.
        val cloudRoutes = EpisodeCloudRoutes(::torrentRoutePlan)
        val open = EpisodePlaybackAccess(peerPlay = playAdmission?.let { tap ->
            { tap() && actionOwner != null && debridKeys.torrentServices(actionOwner)?.second?.isEmpty() == true }
        }, owns = { receipt ->
            receipt.owner == actionOwner && receipt.profile == request.profileId &&
                receipt.revision == debridKeys.currentCredentialRevision() && isActionOwnerCurrent(actionOwner)
        }, existing = { file ->
            file.owner == actionOwner && file.profile == request.profileId &&
                file.revision == debridKeys.currentCredentialRevision() && isActionOwnerCurrent(actionOwner)
        }, cloud = cloudRoutes::allows, confirmedProvider = confirmed@{ row ->
            val evidence = debridCacheEvidence.forOwner(actionOwner, debridKeys.currentCredentialRevision())
                ?: return@confirmed false
            evidence.request === request && evidence.eventRevision == DebridKeys.credentialRevision.value &&
                evidence.playbackOwner?.let(PlaybackOwnerEpoch::isCurrent) == true && cloudRoutes.confirms(row, evidence)
        },
            providerOwner = selection?.mount?.owner,
            mainAudio = selection?.inheritedAudioIntent?.takeUnless { prefs.preferredAudioOnly }, permitsCleartext = { host ->
            android.security.NetworkSecurityPolicy.getInstance().isCleartextTrafficPermitted(host)
        }, held = held@{ row ->
            val hash = row.torrentRouteHash() ?: return@held false
            val evidence = debridCacheEvidence.forOwner(actionOwner, debridKeys.currentCredentialRevision()) ?: return@held false
            val service = DebridService.TOR_BOX
            evidence.request === request && evidence.eventRevision == DebridKeys.credentialRevision.value &&
                evidence.playbackOwner?.let(PlaybackOwnerEpoch::isCurrent) == true &&
                evidence.torrentServices[hash] == service && row.permitsDebrid(service) &&
                torrentRoutePlan()?.service(hash, row) == service &&
                debridKeys.torrentServices(evidence.owner)?.second?.firstOrNull(row::permitsDebrid) == service
        })
        var selectionLease = EpisodeSwitchSelectionLease(
            request = request,
            targetEpisodeId = target.id,
            previousEpisodeId = previousTarget.episodeId,
            previousSeason = previousTarget.season,
            restoreAcceptedMetadata = {
                lastPlayedSource = previousSource
                lastProviderRenewal = previousRenewal
                bingeAnchor = previousBingeAnchor
                lastAcceptedEpisodeId = previousAcceptedEpisode
                explicitManualEpisodeId = previousManualEpisode
                resumeRef = previousResume
            },
        )
        fun restorePreviousTargetIfCurrent() {
            selectionLease.rollbackIfOwned(
                currentRequest = sourceRequestFence.currentToken(),
                selectedEpisodeId = _selectedEpisodeId.value,
            ) { restoreEpisodeId, restoreSeason ->
                _selectedEpisodeId.value = restoreEpisodeId
                _selectedSeason.value = restoreSeason
                startSourceLoad(restoreEpisodeId, deferLookup = changedSourceSelection(loadedSelection, sourceSelection()))
                restorePresentation(previousPresentation)
            }
        }
        val handoff = budget.outer(discard = { it.getOrNull()?.discard() }) { withEpisodeSwitchCancellationRollback(::restorePreviousTargetIfCurrent) {
            val preference = bingePreference()
            val instantOnly = preference?.keepsInstantSource == true
            // Keep this cheap enough for every provider request. Re-ranking belongs on the caller.
            fun canDispatch() = audioRevision == playbackAudioPreference.revision &&
                requestCurrent() && switchIsCurrent?.invoke() != false
            fun ownsTarget() = sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
                _selectedEpisodeId.value == target.id && sourceSwitchCommitGate.isValid() &&
                isActionOwnerCurrent(actionOwner) && canDispatch() && selection?.current() != false
            // A cold Next may use the same direct-file proof as a complete preparation.
            // No retry, unrelated episode, provider job or persisted pick can inherit this permission.
            var recovered: List<StreamSource>? = null
            fun freshCandidates(): List<StreamSource> {
                val current = (_meta.value as? UiState.Success)?.data ?: return emptyList()
                if (selection == null || !selection.canCheckComplete || !ownsTarget() ||
                    current.id != detail.id || current.type != type || prefs.cacheTag != playbackSourcePreferences().cacheTag ||
                    selection.inheritedAudioIntent?.role != PlaybackAudioIntent.Role.MAIN) return emptyList()
                val settlement = sourceSettlement.value
                val publication = sourcePublicationBridge.publicationId(request)
                val complete = selection.proof.stableDirectGroup && settlement.request === request &&
                    settlement.partial?.let { it.sourcePublicationId == publication &&
                        it.completeEpisodeReply(target, selection.proof.source.sourceInstallation) } == true
                if (!complete && !settlement.admitsFresh(request, publication)) return emptyList()
                val raw = sourcePublicationBridge.currentGroups(request) ?: return emptyList()
                val assembled = sourceModel.state.value
                if (assembled.requestGeneration != request.generation || assembled.streamId != target.id ||
                    !sourceModel.observationSettled(assembled) || !assembled.rankedForAudio(lastCtx?.prefs)) return emptyList()
                val shown = sourcePublicationBridge.visibleGroups(request, assembled.groups)
                if (selection.eligible(shown).isNotEmpty()) return emptyList()
                return selection.freshCandidates(raw, shown, current, target, prefs,
                    observedEnglish?.invoke(selection.mount.playable) == true, open)
            }
            val pick = EpisodePickAdmission(
                current = { switchIsCurrent != null && ownsTarget() },
                member = ::permitsMember, watchedPeer = acceptedMount?.playable?.isTorrent == true,
                peerGrant = open::peerGrant, accountCurrent = playAdmission, plan = ::torrentRoutePlan,
            )
            fun permitsPick(row: StreamSource) = selection != null || pick.route(row) != null
            fun refused(candidate: StreamSource): Boolean {
                val snapshot = recovered
                return if (snapshot == null) !permitsPick(candidate) || selection?.accepts(candidate) == false
                else snapshot.none { it === candidate } || freshCandidates().none { it === candidate }
            }
            val liveDirect = open.takeIf {
                (automatic || advance) && !prefs.isKids && selection?.proof?.stableDirectGroup == true &&
                    selection.proof.source.sourceInstallation != null && selection.canCheckComplete
            }
            val ranked = budget.collectRanked(
                advance = selection != null,
                watchedDirect = liveDirect != null,
                afterFreshMiss = { freshCandidates().also { recovered = it } },
                isCurrent = ::ownsTarget,
                refresh = {
                    // The refresh owns a new generation. Transfer only this switch's rollback lease.
                    val previous = request
                    startSourceLoad(target.id, forceRefresh = true, advance = selection)
                    val token = sourceRequestFence.currentToken()
                    if (token == null || token === previous || token.targetId != target.id ||
                        token.profileId != previous.profileId) false else {
                        request = token
                        selectionLease = selectionLease.copy(request = token)
                        true
                    }
                },
            ) { remaining ->
                withTimeoutOrNull(remaining()) {
                    awaitEpisodeSourceSettlement(sourceSettlement, request) { partial ->
                        val ctx = lastCtx
                        selection != null && ctx != null && ctx.requestGeneration == request.generation &&
                            ownsTarget() && selection.readyForAdvance(partial, target, ctx, liveDirect)
                    }
                }
                if (!ownsTarget()) return@collectRanked emptyList()
                suspend fun settleRows() = sourceModel.awaitSettledTarget(
                    requestGeneration = request.generation,
                    streamId = target.id,
                    deadlineMs = minOf(EPISODE_SWITCH_ASSEMBLY_DEADLINE_MS, remaining()),
                )
                val settled = settleRows()
                if (!ownsTarget()) return@collectRanked emptyList()
                // A complete reply from this installation is already authoritative for an exact
                // stable group. Only a miss needs a second lookup and a new request lease.
                if (selection?.proof?.verifiedEpisodeGroup == true) {
                    var verified = freshCandidates()
                    if (verified.isEmpty() && selection.proof.stablePeerGroup && actionOwner != null &&
                        debridKeys.torrentServices(actionOwner)?.second?.contains(DebridService.TOR_BOX) == true &&
                        awaitEpisodeCache(cacheCheckJob, minOf(remaining(), AUTO_NEXT_ASSEMBLY_DEADLINE_MS), ::ownsTarget)) {
                        settleRows()
                        if (!ownsTarget()) return@collectRanked emptyList()
                        verified = freshCandidates()
                    }
                    if (verified.isNotEmpty()) {
                        recovered = verified
                        return@collectRanked verified
                    }
                }
                // Re-rank both publications with this switch's captured quality and audio preferences.
                val groups = settled?.groups ?: (_streams.value as? UiState.Success)?.data.orEmpty()
                val pin = currentPin()
                val admitted = StreamRanking.rankedCandidates(
                    groups = selection?.eligible(groups) ?: groups,
                    continuity = lastPlayedSource?.let(StreamRanking::signature),
                    binge = lastPlayedSource?.bingeGroup,
                    pin = pin,
                    sticky = preference,
                    providerPenalty = { addon -> ProviderHealth.penaltyActive(addon) },
                    prefs = prefs,
                    keepInstantSource = instantOnly,
                    automaticBinge = true,
                ).filter(::permitsPick)
                pickOrder?.ordered(admitted, pin != null) ?: admitted
            } ?: run {
                restorePreviousTargetIfCurrent()
                return@withEpisodeSwitchCancellationRollback Result.failure(IllegalStateException(OWNER_CHANGED_MESSAGE))
            }
            if (ranked.isEmpty()) {
                restorePreviousTargetIfCurrent()
                return@withEpisodeSwitchCancellationRollback Result.failure(
                    IllegalStateException("No playable source for this episode."),
                )
            }
            // Only a live player gesture can submit the selected episode. A refused
            // first row leaves all remaining deliveries on the read-only path.
            val chosen = playAdmission?.takeIf {
                !automatic && switchIsCurrent != null && ranked.first().isTorrent &&
                    !prefs.isKids && titleActionsAllowed && repo is NativeCatalogRepository &&
                    target.debridEpisodeForResolve() != null && permitsMember(ranked.first()) && ownsTarget()
            }?.let { grant -> ChosenEpisodeTorrent(ranked.first(), target) { canDispatch() && grant() } }
            // A pressed Next and a panel pick own only the first admitted NZB.
            // They use ordinary playback, never a detail tap's wait or NNTP fallback grant.
            val chosenNzb = playAdmission?.takeIf {
                !automatic && switchIsCurrent != null && ranked.first().isUsenet &&
                    selection?.proof?.stablePeerGroup != true && !prefs.isKids && titleActionsAllowed &&
                    repo is NativeCatalogRepository && permitsMember(ranked.first()) && ownsTarget()
            }?.let { grant ->
                ChosenEpisodeUsenet.forPress(ranked.first(), target, request.profileId) { canDispatch() && grant() }
            }
            // A lead hash the transport refuses gives way to the next ranked row.
            val picked = budget.candidate(discard = { it?.second?.getOrNull()?.playbackLease?.close() }) {
                withBingeTransport(instantOnly) {
                    suspend fun resolveArticle(candidate: StreamSource): Result<Playable> {
                        suspend fun read() = resolveForOwner(candidate, target, actionOwner)
                        return if (chosenNzb?.source === candidate) chosenNzb.resolve(candidate, target, ::read)
                            else resolvePlaybackChoice(null, ::read)
                    }
                    suspend fun resolveCandidate(candidate: StreamSource): Result<Playable> {
                        if (refused(candidate)) return Result.failure(CancellationException("Episode switch superseded"))
                        if (selection == null && candidate.isTorrent)
                            return pick.resolveHash(candidate) {
                                when (pick.route(candidate)) {
                                    EpisodePickAdmission.Route.CLOUD -> resolveHeldFile(candidate, target, actionOwner,
                                        chosen = chosen?.takeIf { it.source === candidate }, canDispatch = ::canDispatch) {
                                        ownsTarget() && pick.route(candidate) == EpisodePickAdmission.Route.CLOUD
                                    }
                                    EpisodePickAdmission.Route.PEER -> resolveForOwner(candidate, target, actionOwner)
                                    else -> Result.failure(CancellationException("Episode switch superseded"))
                                }
                            }
                        // Older cached groups can supply an eligible row without fresh recovery.
                        // They still need the same member proof before a press can submit a hash.
                        val cloud = selection != null && (!selection.proof.stablePeerGroup ||
                            recovered != null && selection.proof.requiresHeldTorrent &&
                                selection.proof.providerEpisode && open.cloud(candidate))
                        if (cloud && (candidate.isTorrent || recovered != null && candidate.isUsenet))
                            return withBingeTransport(true) {
                                resolvePlaybackChoice(null) {
                                    if (candidate.isTorrent) resolveHeldFile(candidate, target, actionOwner,
                                        chosen = chosen?.takeIf { it.source === candidate }, canDispatch = ::canDispatch) {
                                        ownsTarget() && !refused(candidate)
                                    } else resolveArticle(candidate)
                                }
                            }
                        if (selection?.proof?.stablePeerGroup == true) {
                            val grant = if (selection.proof.requiresHeldTorrent) null else open.peerGrant(candidate)
                            return withBingeTransport(instantOnly || grant == null) {
                                resolvePlaybackChoice(grant) { resolveForOwner(candidate, target, actionOwner) }
                            }
                        }
                        if (candidate.isUsenet) return resolveArticle(candidate)
                        return resolvePlaybackChoice(playAdmission.takeIf { !candidate.isTorrent && candidate === ranked.first() }) {
                            resolveForOwner(candidate, target, actionOwner)
                        }
                    }
                    if (recovered == null || selection?.proof?.stablePeerGroup == true) {
                        BingeCandidates.firstPlayable(BingeCandidates.ordered(ranked.first(), ranked), instantOnly, ::resolveCandidate)
                    } else {
                        BingeCandidates.firstVerified(ranked, { row, video ->
                            selection != null && selection.proof.matchesResolvedEpisode(
                                video, row, target, detail, selection.mount.owner, open)
                        }, ::resolveCandidate)
                    }
                }
            }
            val source = picked?.first ?: ranked.first()
            val result = picked?.second
                ?: Result.failure(IllegalStateException("Episode preparation timed out. Try this episode again."))
            if (
                refused(source) ||
                !isActionOwnerCurrent(actionOwner) || !sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) ||
                audioRevision != playbackAudioPreference.revision
            ) {
                result.getOrNull()?.playbackLease?.close()
                if (isActionOwnerCurrent(actionOwner) && sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) {
                    restorePreviousTargetIfCurrent()
                }
                return@withEpisodeSwitchCancellationRollback Result.failure(
                    IllegalStateException(OWNER_CHANGED_MESSAGE),
                )
            }
            val year = detail.releaseInfo?.take(4)?.toIntOrNull()
            val mediaRef = if (!titleActionsAllowed) null else buildMediaRef(type = type, metaId = id, episode = target, title = detail.name, year = year)
            val resolution = result.mapOwnedPlayable { resolved ->
                if (resolved.url.isBlank() || (instantOnly && resolved.isTorrent) ||
                    selection == null && !pick.accepts(source, resolved) ||
                    recovered == null && selection?.proof?.permits(resolved) == false)
                    throw IllegalStateException()
                if (recovered != null && (selection == null || selection.mount.owner.profileId != request.profileId ||
                        !selection.proof.matchesResolvedEpisode(resolved, source, target, detail, selection.mount.owner, open))) throw IllegalStateException()
                val incoming = resolved.copy(
                        mountIdentity = Any(),
                        bingeMeasuredHeight = selection?.proof?.measuredHeight,
                        inheritedAudioIntent = selection?.inheritedAudioIntent?.copy(
                            requireDecodedMain = recovered != null && selection.proof.verifiedEpisodeGroup,
                            allowOtherMain = recovered != null && open.mainAudio != null && selection.proof.namedEpisode(source, target))
                            ?: pickOrder?.audioFor(source),
                        startPositionMs = if (resumePick()) resolved.startPositionMs else 0L,
                        mediaRef = mediaRef,
                        skipIdentity = if (!titleActionsAllowed) null else detail.skipIdentity(metaId, type, target.id, target),
                        contentAdvisories = detail.contentAdvisories,
                        trackFacts = detail.trackFacts,
                        watchPartyVideoId = target.id.takeIf { titleActionsAllowed },
                        expectedDurationMs = expectedRuntimeMs(),
                        posterUrl = nowPlayingPoster(target),
                        isLive = isLivePlayback(),
                        episodeTitle = target.title.takeIf { it.isNotBlank() },
                        bingeQualityFloor = selection?.qualityFloor(preference?.resolution),
                    )
                PlayerSourceSwitchResolution(
                    playable = incoming,
                    resolvedSource = source,
                    commitGate = sourceSwitchCommitGate,
                    commitAuthorityIsCurrent = {
                        !refused(source) &&
                            isActionOwnerCurrent(actionOwner) && sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
                            audioRevision == playbackAudioPreference.revision &&
                            _selectedEpisodeId.value == target.id
                    },
                    commitAccepted = {
                        lastPlayedSource = source
                        lastProviderRenewal = resolved.providerRenewal
                        resumeRef = null
                        explicitManualEpisodeId = target.id
                        lastAcceptedEpisodeId = target.id
                    },
                    commitRejected = ::restorePreviousTargetIfCurrent,
                    commitPublished = {
                        acceptedMount = mounted(source, incoming, if (source.isTorrent || source.isUsenet) emptyList()
                            else recovered.orEmpty().filterNot { it.isTorrent || it.isUsenet })
                        stageSourcePresentation(source, incoming, if (titleActionsAllowed) sourceSticky.capture(id) else null,
                            explicit = false, continuation = true)
                    },
                )
            }
            if (resolution.isFailure) restorePreviousTargetIfCurrent()
            recheckSelection(resolution)
        } } ?: run {
            restorePreviousTargetIfCurrent()
            Result.failure(IllegalStateException("Episode preparation timed out. Try this episode again."))
        }
        return if (handoff.isFailure && canRelist()) relist() else handoff
    }

    private fun preparedEpisodeResolution(
        claimed: PreparedEpisodeSlot.Claim<PreparedEpisodeAuthority>,
        target: Episode,
        detail: MetaDetail,
        selection: AutomaticChoice?,
        startPositionMs: Long,
    ): Result<PlayerSourceSwitchResolution> {
        val prepared = claimed.episode
        val preference = bingePreference()
        if (!admitsPreparedEpisode(prepared, preference) ||
            selection?.acceptsPrepared(prepared) == false) {
            prepared.close()
            return Result.failure(IllegalStateException("Choose a source to continue this episode."))
        }
        // The opening was prepared from the watched team only. At handoff, fill unused
        // retry slots from the same publication without replacing a single prepared row.
        val preparedRows = prepared.verifiedDeliveries
        val mainAudio = selection?.inheritedAudioIntent?.takeUnless { playbackSourcePreferences().preferredAudioOnly }
        val deliveries = if (selection != null && selection.proof.stableDirectGroup &&
            preparedRows.size in 1 until BingeCandidates.LIMIT && prepared.completePublication != null) {
            val ctx = preparationDisplay(detail, target, playbackSourcePreferences(), PlaybackBehaviorSettings.directLinksOnly(app))
            val verified = selection.completeCandidates(prepared.preparation.groups, ctx, detail, target,
                EpisodePlaybackAccess(mainAudio = mainAudio))
            if (verified.take(preparedRows.size) == preparedRows) verified.take(BingeCandidates.LIMIT) else preparedRows
        } else preparedRows
        val previousEpisode = _selectedEpisodeId.value
        val previousSeason = _selectedSeason.value
        val previousStreams = _streams.value
        val previousContext = lastCtx
        val previousPublicationId = sourcePublicationBridge.publicationId(sourceRequestFence.currentToken())
        val previousSource = lastPlayedSource
        val previousRenewal = lastProviderRenewal
        val previousBingeAnchor = bingeAnchor
        val previousPresentation = sourcePresentation
        val previousAcceptedEpisode = lastAcceptedEpisodeId
        val previousManualEpisode = explicitManualEpisodeId
        val previousResume = resumeRef
        var installedRequest: SourceRequestFence.Token? = null
        // The captured final URL opens only for this consumed episode and link, fresh, with the switch on.
        val adoptedTransport = PreparedTransportPolicy.adoptedUrl(claimed.transport, target.id, prepared.playable.url,
            finalTransportEnabled(), System.nanoTime() / 1_000_000L)
        val opening = prepared.playable.copy(startPositionMs = startPositionMs, mountIdentity = Any(),
                bingeMeasuredHeight = selection?.proof?.measuredHeight,
                inheritedAudioIntent = selection?.inheritedAudioIntent?.copy(
                    requireDecodedMain = prepared.completePublication != null && selection.proof.stableDirectGroup,
                    allowOtherMain = prepared.completePublication != null && mainAudio != null &&
                        selection.proof.namedEpisode(prepared.source, target)),
                mediaRef = buildMediaRef(type, id, target, detail.name, detail.releaseInfo?.take(4)?.toIntOrNull()),
                skipIdentity = detail.skipIdentity(metaId, type, target.id, target),
                contentAdvisories = detail.contentAdvisories,
                trackFacts = detail.trackFacts,
                watchPartyVideoId = target.id,
                expectedDurationMs = expectedRuntimeMs(), posterUrl = nowPlayingPoster(target),
                isLive = isLivePlayback(), episodeTitle = target.title.takeIf { it.isNotBlank() },
                bingeQualityFloor = selection?.qualityFloor(preference?.resolution), transportUrl = null, transportResolvedAtMs = null)
        val original = if (adoptedTransport == null) opening else opening.copy(
            transportUrl = adoptedTransport, transportResolvedAtMs = claimed.transport?.resolvedAtMs)
        val incoming = prepared.nextVideo.adopt(original, finalTransportEnabled()) ?: run {
            acceptedMount?.redirects?.reject(target.id)
            prepared.close()
            return Result.failure(IllegalStateException("Choose a source to continue this episode."))
        }
        val buffered = incoming.playbackLease as? NextVideoPlayback
        val route = if (buffered != null) "buffer" else if (adoptedTransport != null) "final" else "addon"
        DiagnosticsLog.log("binge", "next prepare transport target=${DiagnosticRedaction.identityToken(target.id)} " +
            "adopt=$route bytes=${buffered?.bytes ?: 0}")
        return Result.success(preparedEpisodeHandoff(
            prepared = prepared,
            playable = incoming,
            commitGate = sourceSwitchCommitGate,
            isCurrent = {
                preparedEpisodeSlot.accepts(claimed.ticket) &&
                    selection?.acceptsPrepared(prepared) != false
            },
            onPublished = {
                installedRequest?.let { followPreparedSources(it, prepared) }
                val verified = deliveries.takeIf {
                    installedRequest === sourceRequestFence.currentToken() && prepared.completePublication != null &&
                        prepared.completePublication == sourcePublicationBridge.publicationId(installedRequest)
                }.orEmpty()
                acceptedMount = mounted(prepared.source, incoming, verified, opening)
                stageSourcePresentation(prepared.source, incoming, if (titleActionsAllowed) sourceSticky.capture(id) else null,
                    explicit = false, continuation = true)
            },
            install = {
                // adopt() has succeeded. Read the preparation's current scalar-filtered publication here:
                // cached handoff rows may predate synchronous pool retirement while IO cleanup is queued.
                val sourcePublicationId = prepared.preparation.sourcePublicationId
                val adoptedGroups = prepared.preparation.groups
                sourceLoadJob?.cancel()
                episodeBudgetJob?.cancel()
                automaticEpisodeBudget = null
                pendingAutoPick = false
                pendingAdvanceHint = null
                val token = sourceRequestFence.begin(sourceSticky.currentProfileId(), target.id)
                installedRequest = token
                loadedSelection = sourceSelection()
                _selectedEpisodeId.value = target.id
                _selectedSeason.value = target.season
                seedPreparedSources(token, adoptedGroups,
                    buildContext(target.id, CanonicalContentIdentity.imdb(metaId.takeIf { it.startsWith("tt") }, target.season, target.episode),
                        token, lastPlayedSource?.let { StreamRanking.signature(it) to it.bingeGroup }),
                    sourcePublicationId, settled = !prepared.hasPendingSources)
                lastPlayedSource = prepared.source
                lastProviderRenewal = prepared.playable.providerRenewal
                resumeRef = null
                explicitManualEpisodeId = target.id
                lastAcceptedEpisodeId = target.id
            },
            rollback = {
                installedRequest?.takeIf { sourceRequestFence.currentToken() === it }?.let {
                    val restored = sourceRequestFence.begin(sourceSticky.currentProfileId(), previousEpisode)
                    _selectedEpisodeId.value = previousEpisode
                    _selectedSeason.value = previousSeason
                    seedPreparedSources(restored, (previousStreams as? UiState.Success)?.data.orEmpty(),
                        (previousContext ?: SourceListModel.Context()).copy(requestGeneration = restored.generation, streamId = previousEpisode),
                        previousPublicationId)
                    if (previousStreams !is UiState.Success) _streams.value = previousStreams
                    lastPlayedSource = previousSource
                    lastProviderRenewal = previousRenewal
                    bingeAnchor = previousBingeAnchor
                    lastAcceptedEpisodeId = previousAcceptedEpisode
                    explicitManualEpisodeId = previousManualEpisode
                    resumeRef = previousResume
                    restorePresentation(previousPresentation)
                }
            },
        ))
    }

    /** The host accepted a complete release while unrelated providers were still replying. */
    private fun followPreparedSources(request: SourceRequestFence.Token, prepared: PreparedEpisode) {
        if (!prepared.hasPendingSources) return
        sourceLoadJob = viewModelScope.launch {
            prepared.followSources(current = {
                sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
                    request.targetId == _selectedEpisodeId.value && isRouteAdmissionCurrent() &&
                    lastCtx?.requestGeneration == request.generation &&
                    sourcePublicationBridge.publicationId(request) == prepared.preparation.sourcePublicationId
            }) { update ->
                val visible = sourcePublicationBridge.accept(request, update.sourcePublicationId, prepared.preparation.groups)
                sourceModel.setRawGroups(visible)
                _streams.value = UiState.Success(SourceListModel.displayGroups(visible, requireNotNull(lastCtx)))
                if (update.selectionReady) sourceSettlement.value = EpisodeSourceSettlement(request, settled = true)
            }
        }
    }

    /** Seed accepted bindings without a provider/cache/contributor fetch or a second player. */
    private fun seedPreparedSources(
        request: SourceRequestFence.Token,
        groups: List<StreamGroup>,
        ctx: SourceListModel.Context,
        sourcePublicationId: String? = null,
        settled: Boolean = true,
    ) {
        sourcesReady = false
        torbox.reset(request.generation)
        singularity.reset(request.generation)
        communityJs.reset()
        debridCacheEvidence = null
        sourceSelectionRevision = DetailSourceSelectionRevision(request.generation, _sourceAudioLanguageHint.value)
        lastCtx = ctx
        // The handoff calls this only after the exact preparation's adopt() succeeded. Its immutable
        // repository context id is accepted before any rows, so an earlier opt-out replay also filters adoption.
        clearServerRequest()
        val visible = sourcePublicationBridge.accept(request, sourcePublicationId, groups)
        sourceModel.setContext(ctx)
        sourceModel.setMediaServerGroups(emptyList())
        sourceModel.setRawGroups(visible)
        _streams.value = UiState.Success(SourceListModel.displayGroups(visible, ctx))
        sourceSettlement.value = EpisodeSourceSettlement(request, settled = settled)
        sourcesReady = true
    }

    /// Save a chosen source for OFFLINE viewing. This is the download subsystem's create entry point (the one
    /// [DownloadManager.CREATE_PATH_WIRED] gates on): it resolves the source to a concrete URL through the SAME
    /// native resolver the play path uses -- so a debrid torrent is unlocked to its direct link and a direct /
    /// HTTP source passes straight through -- then hands that URL to [DownloadManager.download], which enqueues
    /// the [com.vortx.android.downloads.DownloadWorker]. A finished download plays from the local file with no
    /// network (see [com.vortx.android.ui.screens.DownloadsScreen]).
    ///
    /// The record's ids ([contentId] / [videoId] / [type] / [season] / [episode]) are the SAME ones the play
    /// path threads, so a downloaded title lands in the right per-show folder and (once PlaybackMeta is ported)
    /// records progress against the same library item as a streamed play. For a series the download targets the
    /// currently-selected episode -- the sources list is already scoped to it -- so the episode's own id/season/
    /// number ride the record; for a movie the meta id is both the content and video id.
    ///
    /// An indexed peer fallback requires a separate confirmation before starting the embedded server.
    fun download(source: StreamSource) {
        if (!titleActionsAllowed) return
        dismissServerDownload()
        val peerChoice = peerRequest
        if (ServerDownloads.requiresConsent(source)) {
            offerServerDownload(source)
            return
        }
        val boundaryOwner = PlaybackOwnerEpoch.capture() ?: return
        val detail = (_meta.value as? UiState.Success)?.data ?: return
        if (detail.hasEpisodeChoices) {
            _downloadNotice.value = "Episode details are needed before downloading."
            return
        }
        val request = sourceRequestFence.currentToken() ?: return
        val episode = detail.videos.firstOrNull { it.id == request.targetId }
        val tripViewer = com.vortx.android.downloads.DownloadViewer.current()?.takeIf {
            seriesViewer != null && seriesAccess() === seriesViewer &&
                ProfileStore.sharedOrNull()?.active?.id == request.profileId
        }?.stamp
        val release = if (tripViewer != null && episode != null) tripInstallation(source)?.let {
            com.vortx.android.ui.library.tripRelease(source, it)
        } else null
        val actionOwner = debridKeys.ownerToken()
        val revision = DebridKeys.credentialRevision.value
        fun current() = PlaybackOwnerEpoch.isCurrent(boundaryOwner) && isActionOwnerCurrent(actionOwner) &&
            sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
            request.targetId == _selectedEpisodeId.value && request.targetId == episode?.id &&
            DebridKeys.credentialRevision.value == revision
        if (!current()) return
        viewModelScope.launch {
            val notice = Any()
            preparingDownload = notice
            _downloadNotice.value = "Preparing download…"
            val resolved = try {
                DownloadDiscovery.resolve(source, ::visiblePlayerGroups, ::current) {
                    resolveForOwner(source, episode, actionOwner, download = true)
                }
            } finally {
                if (preparingDownload === notice) {
                    preparingDownload = null
                    _downloadNotice.compareAndSet("Preparing download…", null)
                }
            } ?: return@launch
            resolved.fold(
                onSuccess = { playable ->
                    if (!current() || !playable.providerIsCurrent()) return@fold
                    val debridDownloadOwner = actionOwner?.takeIf {
                        (source.isTorrent || source.isUsenet) && !playable.viaStreamingServer
                    }
                    val record = DownloadManager.download(
                        stream = source,
                        // contentId is the library id: the series id for an episode, the movie id for a movie
                        // (which equals videoId). videoId is the engine CoreVideo id (imdbId:season:episode) for
                        // an episode, or the movie id. Same identities the play path uses.
                        contentId = id,
                        videoId = episode?.id ?: id,
                        type = if (type == MediaType.SERIES) "series" else "movie",
                        name = detail.name,
                        poster = detail.poster,
                        season = episode?.season?.takeIf { it >= 0 },
                        episode = episode?.episode?.takeIf { it > 0 },
                        episodeReleaseAtMs = episode?.automaticReleaseAtMs,
                        resolvedUrl = playable.url,
                        sourceName = source.addon,
                        qualityText = StreamRanking.qualityLabel(source),
                        isDolbyVision = playable.isDolbyVision,
                        isAtmos = playable.isAtmos,
                        // Forward the resolved request headers (the stream's behaviorHints.proxyHeaders.request,
                        // decoded by the engine mapping) so a header-gated CDN serves the download too.
                        requestHeaders = playable.headers.takeIf { it.isNotEmpty() },
                        debridOwnerIdentity = debridDownloadOwner?.identity,
                        debridOwnerGeneration = debridDownloadOwner?.generation,
                        tripViewer = tripViewer, tripRelease = release,
                    )
                    _downloadNotice.value = downloadNoticeFor(record)
                    if (record.type == "series" && record.state != DownloadState.FAILED) {
                        refreshOfflineSeasonBoundary(detail.id, boundaryOwner)
                    }
                },
                onFailure = { failure ->
                    if (failure is PeerDownloadOffer) {
                        val shown = android.os.SystemClock.elapsedRealtime()
                        fun admitted() = peerAdmission {
                            peerChoice === peerRequest && current() && isRouteAdmissionCurrent() &&
                            (_meta.value as? UiState.Success)?.data === detail &&
                            android.os.SystemClock.elapsedRealtime() - shown in 0L until 60_000L &&
                            visiblePlayerGroups().any { source in it.streams } && failure.current()
                        }
                        if (!admitted()) return@fold
                        val unique = java.util.UUID.randomUUID().toString()
                        val row = DownloadRecord(id = unique, contentId = id, videoId = episode?.id ?: id,
                            type = if (type == MediaType.SERIES) "series" else "movie", name = detail.name,
                            season = episode?.season, episode = episode?.episode, poster = detail.poster,
                            episodeReleaseAtMs = episode?.automaticReleaseAtMs,
                            tripViewer = tripViewer, tripRelease = release,
                            sourceName = "Peer download", qualityText = StreamRanking.qualityLabel(source),
                            isTorrent = true, remoteURL = PeerDownload.MARKER, localFilename = "$unique.mp4")
                        val resumeId = continueWatchingAdmission?.peerTarget?.stoppedId?.takeIf(DownloadManager::hasPeerProgress)
                        _peerDownload.value = PeerDownloadPrompt(failure, resumeId, row, boundaryOwner, ::admitted)
                    } else if (current()) _downloadNotice.value = failure.message ?: "Couldn't start this download."
                },
            )
        }
    }

    /// The transient status line for a just-created download, read off the record [DownloadManager.download]
    /// returned: a FAILED record (HLS / non-media, caught inside the manager) shows its own honest reason; a
    /// completed / in-flight duplicate says so; a fresh one reports queued vs downloading.
    private fun downloadNoticeFor(record: DownloadRecord): String = when (record.state) {
        DownloadState.FAILED -> record.errorText ?: "This source can't be downloaded."
        DownloadState.COMPLETED -> "Already downloaded — find it in Settings › Downloads."
        DownloadState.QUEUED -> "Queued — starting when a download slot frees up."
        DownloadState.PAUSED -> "Resuming this download."
        DownloadState.DOWNLOADING -> "Downloading — track it in Settings › Downloads."
    }

    /// Read-and-clear the download notice (the screen calls this after showing it for a beat).
    fun clearDownloadNotice() {
        _downloadNotice.value = null
    }

    internal fun detailTrailerCard(detail: MetaDetail): MetaItem? = detailTrailerAccess(detail)?.card

    private fun detailTrailerAccess(detail: MetaDetail): ManualTrailerAccess? {
        val profiles = ProfileStore.sharedOrNull() ?: return null
        if (!com.vortx.android.config.RemoteConfig.isFeatureOn("trailers",
                com.vortx.android.config.RemoteConfigDefaults.FEATURE_TRAILERS)) return null
        return detail.manualTrailerAccess(metaId, type, titleActionsAllowed, peer = choosingDownloadSource,
            station = liveStation != null, mix = seriesMix != null, routeCurrent = isRouteAdmissionCurrent(),
            kids = profiles.active?.isKids, needsPicker = profiles.needsPicker)
    }

    /// Keep explicit dubs and direct-only trailers. Only a public title without a clip needs discovery.
    fun playTrailer() {
        playTrailer(null, null)
    }

    /** Keep the language on this tap. A cancelled chip must not affect a different viewer or preshow. */
    internal fun playTrailer(youTubeId: String?, language: String?) {
        clearRandomEpisodePick()
        if (_playback.value is Playback.Resolving) return
        val request = sourceRequestFence.currentToken() ?: return
        if (!sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) return
        val detail = (_meta.value as? UiState.Success)?.data ?: return
        if (!isRouteAdmissionCurrent()) return
        if (language != null && (language.isBlank() || youTubeId == null || youTubeId != detail.trailerYouTubeId)) return
        val discover = if (detail.hasManualTrailer) null else detailTrailerCard(detail) ?: return
        val viewer = PlaybackOwnerEpoch.capture() ?: return
        val offerAllowed = detailTrailerCard(detail) != null
        val languages = trackPrefs.trailerAudioLanguages
        val languageSetting = trackPrefs.trailerLanguage
        resetPlaybackAudioIntent()
        _playback.value = Playback.Resolving
        playbackResolveJob?.cancel()
        var resolvedTrailer: Playable? = null
        var unavailable = false
        val resolveLease = playbackResolveFence.begin(request) {
            (_meta.value as? UiState.Success)?.data?.let {
                PlaybackOwnerEpoch.isCurrent(viewer) && trackPrefs.trailerLanguage == languageSetting &&
                    trackPrefs.trailerAudioLanguages == languages && it.id == detail.id && it.type == detail.type &&
                    (unavailable || (it.sameTrailerChoice(detail, resolvedTrailer) &&
                        (if (discover == null) it.hasManualTrailer else detailTrailerCard(it) == discover)))
            } == true
        }
        playbackResolveJob = viewModelScope.launch {
            val admission = resolveLease.readyAdmission(
                sourceIsCurrent = { sourceRequestFence.accepts(it, sourceSticky.currentProfileId()) },
                routeIsCurrent = ::isRouteAdmissionCurrent,
            )
            fun current() = admission() && playbackResolveFence.attemptGeneration == resolveLease.attemptGeneration &&
                detailTrailerCard(detail) != null
            // A mounted clip belongs to this visit and viewer, not a refreshed source request or file list.
            fun mountedCurrent() = offerAllowed && PlaybackOwnerEpoch.isCurrent(viewer) &&
                request.profileId == sourceSticky.currentProfileId() && viewModelScope.coroutineContext[Job]?.isActive == true &&
                detailTrailerCard(detail) != null
            var refused: String? = null
            val onIncomplete: (String) -> Unit = { refused = it }
            val playable = try {
                if (discover == null) resolveManualTrailer(detail, onIncomplete, language, ::mountedCurrent) else withTimeoutOrNull(20_000L) {
                    val key = catalogueTrailerId(discover, trackPrefs.trailerAudioLanguages.firstOrNull() ?: "en",
                        current = { canPublishPlaybackResolve(resolveLease) }) ?: return@withTimeoutOrNull null
                    if (!canPublishPlaybackResolve(resolveLease)) return@withTimeoutOrNull null
                    resolveManualTrailer(detail.copy(trailerYouTubeId = key), onIncomplete, current = ::mountedCurrent)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) { null }
            resolvedTrailer = playable
            val refreshed = (_meta.value as? UiState.Success)?.data
            // A refresh can withdraw the clip while this visit is still waiting. Only
            // publish the error through the original lease and never offer the old clip.
            unavailable = refreshed != null && !refreshed.sameTrailerChoice(detail, resolvedTrailer)
            if (unavailable) playable?.playbackLease?.close()
            val offer = refused?.takeUnless { unavailable }?.let { ManualTrailerOffer(it, ::current).takeIf { offer -> offer.available() } }
            publishPlaybackResolve(
                resolveLease,
                playable?.takeUnless { unavailable }?.let { Playback.Ready(it) }
                    ?: Playback.Failed("This trailer isn't available right now.", trailerOffer = offer),
            )
        }
    }

    private suspend fun resolveManualTrailer(
        detail: MetaDetail,
        onIncomplete: ((String) -> Unit)? = null,
        language: String? = null,
        current: (() -> Boolean)? = null,
    ): Playable? {
        val ytId = detail.trailerYouTubeId ?: return detail.manualDirectTrailer(trackPrefs.trailerAudioLanguages)
        return TrailerCoordinator.trailerPlayable(
            context = app,
            youTubeId = ytId,
            title = detail.name,
            forcedAudioLanguage = language,
            detail = if (onIncomplete == null) null else detailTrailerAccess(detail)?.file,
            onIncomplete = onIncomplete,
            imdbId = id.takeIf { titleActionsAllowed && it.startsWith("tt") },
            year = detail.releaseInfo?.take(4),
            mediaType = if (type == MediaType.SERIES) "series" else "movie",
        )?.let { if (current == null) it else it.bindTrailerOffer(ytId, current) }
    }

    internal suspend fun preshowTrailer(shown: MetaDetail, ticket: PreshowTarget): Playable? {
        if (!shown.hasManualTrailer || !acceptsPreshow(shown, ticket)) return null
        return resolveManualTrailer(shown)?.takeIf { acceptsPreshow(shown, ticket) }
    }

    /// The hero Watch/Resume action: play the LABELED BEST source, but robustly. Three tiers, in order:
    ///
    ///  1. CW RESUME: if this exact target was resolved to a native debrid link earlier this session, replay
    ///     it through [DebridCoordinator.resumePlaybackURL] -- the stored link straight back when it is still
    ///     inside the 20-min fresh window, or a freshly reresolved link for the SAME file/provider otherwise,
    ///     with NO re-run of source selection (owner requirement: resume plays THAT source).
    ///  2. FAILOVER: race the account-confirmed-cached candidates in rank order ([resolveFirstPlayable]),
    ///     honouring the label-authoritative quality gate, so a dead / false-cached top pick never blocks a
    ///     genuinely-cached one and the played quality never drops below the "Watch Now" promise. The winning
    ///     fresh link is remembered for a later in-session resume.
    ///  3. FALLBACK: single-resolve the labeled best through the engine repo (a direct / media-server / single
    ///     debrid source, or the promised confirmed-cached best when the gate refused every lower-res winner).
    /// [fromStart] (DET-14) plays the SAME best-ranked source from 0:00, ignoring the saved resume
    /// point WITHOUT clearing it (the library `timeOffset` is left untouched, so the primary Resume
    /// still seeks there next time). It only forces the player's start position to zero across all
    /// three legs below by not reading [resumeOffsetMs]; nothing engine/account state is written.
    fun playBest(fromStart: Boolean = false) {
        clearRandomEpisodePick()
        playBest(fromStart, startPositionOverrideMs = linkStartOverrideMs().takeUnless { fromStart }, userPlay = true)
    }

    internal fun preshowTarget(shown: MetaDetail): PreshowTarget? {
        if (type != MediaType.MOVIE || !browsingMovie || continueWatchingAdmission != null || linkStart != null ||
            !canReviewAdvisories(shown) || resumeAvailable() || _selectedEpisodeId.value != null ||
            moviePartyActive?.invoke() == true || seriesMix != null || pendingAutoPick) return null
        val request = sourceRequestFence.currentToken() ?: return null
        if (request.targetId != null || !sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) return null
        return PreshowTarget.capture(bestSource(), request.generation, playbackResolveFence.attemptGeneration)
    }

    internal fun acceptsPreshow(shown: MetaDetail, ticket: PreshowTarget): Boolean =
        ticket.matches(preshowTarget(shown)?.source, torrentRouteGeneration, playbackResolveFence.attemptGeneration)

    internal fun playAfterPreshow(shown: MetaDetail, ticket: PreshowTarget, admitted: () -> Boolean) {
        if (!admitted() || !acceptsPreshow(shown, ticket)) return
        clearRandomEpisodePick()
        playBest(fromStart = false, startPositionOverrideMs = null, admission = admitted, userPlay = true,
            expected = ticket.source)
    }

    // An optional contributor, linked source, or newer publication stays on the normal path.
    internal suspend fun awaitDirectMovieReply(): Boolean {
        if (type != MediaType.MOVIE || liveStation != null || choosingDownloadSource) return false
        directMovieReply.first { (request, visible) ->
            visible === _streams.value && request === sourceRequestFence.currentToken() &&
                _serverProgress.value == null && !pendingAutoPick && currentPin() == null &&
                currentAssembledBest(sourceModel.state.value, request) == null &&
                torbox.settlement.value.let { it.settled && it.requestGeneration == request.generation } &&
                singularity.settlement.value.let { it.settled && it.requestGeneration == request.generation } &&
                torbox.streams.value.isEmpty() && singularity.streams.value.isEmpty() &&
                communityJs.settled.value && communityJs.groups.value.isEmpty() &&
                sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) && isRouteAdmissionCurrent()
        }
        return true
    }

    /** A queued Library Play carries its immutable route/profile witness into the real resolver. */
    internal fun playBestWhen(admission: () -> Boolean, userPlay: (() -> Boolean)? = null) {
        clearRandomEpisodePick()
        if (!admission()) return
        playBest(fromStart = false, startPositionOverrideMs = null, admission = admission, delayedPlay = userPlay)
    }

    private fun playBest(
        fromStart: Boolean,
        startPositionOverrideMs: Long?,
        freshPlayback: Boolean = true,
        admission: () -> Boolean = { true },
        userPlay: Boolean = false,
        delayedPlay: (() -> Boolean)? = null,
        expected: StreamSource? = null,
    ) {
        if (!admission()) return
        if (_playback.value is Playback.Resolving) return
        val request = sourceRequestFence.currentToken() ?: return
        if (!sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) return
        if ((_streams.value as? UiState.Success)?.data == null) return
        val best = bestSource() ?: return
        if (expected != null && best !== expected) return
        if (userPlay) retireAutomaticSourcePick()
        if (freshPlayback) resetPlaybackAudioIntent()
        if (freshPlayback) {
            failedHandlesByTarget.remove(_selectedEpisodeId.value ?: id)
            sameSourceReresolved = false
        }
        _playback.value = Playback.Resolving
        // A remembered provider link may lead to a newly ranked server edition. Only
        // the viewer's explicit start or link can override that edition's verified point.
        val requestedStart = if (best.isMediaServer) requestedServerStart(userPlay, fromStart, startPositionOverrideMs)
            else startPositionOverrideMs
        val resumeMs = if (fromStart) 0L else requestedStart?.coerceAtLeast(0L) ?: resumeOffsetMs()
        val ref = currentMediaRef()
        val episode = currentModelEpisode()
        val skipIdentity = if (!titleActionsAllowed) null else (_meta.value as? UiState.Success)?.data?.skipIdentity(metaId, type, request.targetId, episode)
        val advisories = (_meta.value as? UiState.Success)?.data?.contentAdvisories
        val trackFacts = (_meta.value as? UiState.Success)?.data?.takeIf { it.id == metaId && it.type == type }?.trackFacts
        val actionOwner = debridKeys.ownerToken()
        val classWrite = if (titleActionsAllowed && type == MediaType.SERIES) sourceSticky.capture(id) else null
        playbackResolveJob?.cancel()
        val resolveLease = playbackResolveFence.begin(request, admission)
        if (userPlay && expected == null && delayedPlay == null && best.canRepeatDirectSelection()) {
            resolveLease.repeatSelection = {
                repeatDirectSelection(resolveLease, best) { row, visible ->
                    if (admission() && bestSource() == row) {
                        playBest(fromStart, startPositionOverrideMs, false, { admission() && visible() }, expected = row)
                    }
                }
            }
        }
        if (resolveLease.repeatSelection?.invoke() == true) return
        if (userPlay && best.isUsenet) playbackResolveFence.allowStop(resolveLease)
        val playAdmission = selectedProviderPlay(best.takeIf { (userPlay || delayedPlay != null) && repo is NativeCatalogRepository && !isLivePlayback() }) {
            providerPlayAdmission(userPlay || delayedPlay != null, actionOwner) {
                canPublishPlaybackResolve(resolveLease) && (userPlay || delayedPlay?.invoke() == true)
            }
        }
        playbackResolveJob = viewModelScope.launch {
            if (!isActionOwnerCurrent(actionOwner) || !canPublishPlaybackResolve(resolveLease)) {
                publishPlaybackResolve(resolveLease, Playback.Failed(OWNER_CHANGED_MESSAGE))
                return@launch
            }
            // Resolve the labeled best through the repository (direct / media-server / debrid). Native sources
            // carry an immutable session/source lease, so a cached fast path cannot manufacture an unowned
            // Playable after an account change.
            val resolved = resolveOrRetireOnChildCancel({ retireRejectedPlaybackResolve(resolveLease) }) {
                resolvePlaybackChoice(playAdmission) {
                    resolveForOwner(best, episode, actionOwner, serverStartMs = requestedStart)
                }
            } ?: return@launch
            if (!canPublishPlaybackResolve(resolveLease)) {
                resolved.getOrNull()?.playbackLease?.close()
                retireRejectedPlaybackResolve(resolveLease)
                return@launch
            }
            val nextPlayback = resolved.fold(
                onSuccess = { playable ->
                    Playback.Ready(
                        playable.copy(
                            mountIdentity = Any(),
                            startPositionMs = selectedPlaybackStartPosition(nativeEnabled = true,
                                playable.startPositionMs, resumeMs, requestedStart, fromStart),
                            mediaRef = ref,
                            skipIdentity = skipIdentity,
                            contentAdvisories = advisories,
                            trackFacts = trackFacts,
                            watchPartyVideoId = (episode?.id ?: id).takeIf { titleActionsAllowed },
                            expectedDurationMs = expectedRuntimeMs(),
                            posterUrl = nowPlayingPoster(episode),
                            isLive = isLivePlayback(),
                            episodeTitle = episode?.title?.takeIf { it.isNotBlank() },
                        ),
                    )
                },
                onFailure = { Playback.Failed(it) },
            )
            if (!publishPlaybackResolve(resolveLease, nextPlayback, best)) return@launch
            if (nextPlayback is Playback.Ready) {
                invalidateWarmNextSource()
                stageSourcePresentation(best, nextPlayback.playable, classWrite, explicit = false, continuation = false)
            }
        }
    }

    /// Race the account-confirmed-cached, resolvable candidates (raw torrents / usenet, in the list's rank
    /// order) and return the first that mints a real link and passes the label-authoritative quality gate, or
    /// null when there is nothing cached to race / every leg fails (the caller then single-resolves the
    /// labeled best). Byte-identical to today's path with no debrid key: returns before any await.
    private suspend fun resolveBestViaFailover(
        groups: List<StreamGroup>,
        best: StreamSource,
        episode: DebridResolver.Episode?,
        actionOwner: DebridOwnerToken?,
    ): DebridCoordinator.PlayableWinner? {
        val evidence = debridCacheEvidence.forOwner(
            actionOwner,
            debridKeys.currentCredentialRevision(),
        )
        if (
            actionOwner == null ||
            evidence == null ||
            !debridKeys.isCurrent(actionOwner)
        ) {
            return null
        }
        if (!debrid.hasAnyResolver && !debrid.hasUsenetResolver) return null
        if (evidence.hashes.isEmpty() && evidence.usenetUrls.isEmpty()) return null
        // Rank the candidates EXACTLY as the labeled best is picked (score + pin), de-duplicated by handle, so
        // the failover order matches the visible list.
        val ranked = StreamRanking.rankedCandidates(
            groups,
            continuity = null,
            pin = currentPin(),
            sticky = if (titleActionsAllowed && type == MediaType.SERIES) sourceSticky.preference(id) else null,
            providerPenalty = { addon -> ProviderHealth.penaltyActive(addon) },
        )
        val candidates = ranked.mapNotNull { debridCandidateFor(it, evidence.torrentServices) }
        if (candidates.isEmpty()) return null
        return debrid.resolveFirstPlayable(
            candidates = candidates,
            episode = episode,
            cachedHashes = evidence.hashes,
            cachedUsenetURLs = evidence.usenetUrls,
            labeledBest = best,
            expectedOwner = actionOwner,
        )
    }

    fun isRouteAdmissionCurrent(): Boolean {
        if (titleWithdrawn) return false
        if (liveStation != null && !liveStation.current(repo.continueWatchingOwner(), type, metaId)) return false
        if (continueMount.current?.isCurrent() == false) return false
        val peer = continueWatchingAdmission?.peerTarget ?: return true
        return (_meta.value as? UiState.Success)?.data?.let(peer::accepts) != false
    }

    private fun isActionOwnerCurrent(owner: DebridOwnerToken?): Boolean =
        isRouteAdmissionCurrent() && debridKeys.ownerToken() == owner

    // Capture the credentials before any suspension. A later route, owner or key cannot inherit this Play.
    private fun providerPlayAdmission(
        deliberate: Boolean,
        owner: DebridOwnerToken?,
        current: () -> Boolean,
    ): (() -> Boolean)? {
        if (!deliberate || owner == null) return null
        val revision = debridKeys.currentCredentialRevision()
        if (revision < 0L) return null
        return { current() && isActionOwnerCurrent(owner) && debridKeys.currentCredentialRevision() == revision }
    }

    /** UI and deliberate playback share the same choice. A stale proof is never a provider hint. */
    internal val torrentRouteGeneration: Long? get() = sourceRequestFence.currentToken()?.generation

    internal fun admitsPlayedTracks(
        viewer: com.vortx.android.sources.TrackViewer, generation: Long?, shown: UiState<List<StreamGroup>>,
    ): Boolean {
        val request = sourceRequestFence.currentToken() ?: return false
        return titleActionsAllowed && seriesOwner === viewer.epoch && PlaybackOwnerEpoch.isCurrent(viewer.epoch) &&
            request.generation == generation && sourceRequestFence.accepts(request, viewer.profileId) &&
            request.targetId == _selectedEpisodeId.value && shown === _streams.value &&
            isRouteAdmissionCurrent() && viewModelScope.coroutineContext[Job]?.isActive == true
    }

    internal fun torrentRoutePlan(): TorrentRoutePlan? = torrentRoutePlanForHash(null)

    private fun torrentRoutePlanForHash(heldHash: String?): TorrentRoutePlan? {
        val epoch = PlaybackOwnerEpoch.capture() ?: return null
        val request = sourceRequestFence.currentToken() ?: return null
        val profile = request.profileId
        val owner = debridKeys.readDownloadOwner() ?: return null
        val event = DebridKeys.credentialRevision.value
        val orderRevision = TorrentCacheOrder.changes.value
        val (revision, configured) = debridKeys.torrentServices(owner) ?: return null
        val evidence = debridCacheEvidence
        val proof = evidence.forOwner(owner, revision)?.takeIf {
            revision >= 0 && it.request === request && it.playbackOwner === epoch && it.eventRevision == event
        }
        val order = torrentOrder.read(owner, profile)
        // Read the server choice when the label renders. Never retain its endpoint or substitute
        // the movie /0 fallback for a series, including manually selected supplemental episodes.
        fun peerRoute(): TorrentRoutePlan.PeerRoute? = try {
            when {
                com.vortx.android.engine.StreamingServerSelectionStore.instance(app).capture() != null ->
                    TorrentRoutePlan.PeerRoute.SELECTED
                com.vortx.android.engine.VortxServer.streamingEnabled(app) -> TorrentRoutePlan.PeerRoute.EMBEDDED
                else -> TorrentRoutePlan.PeerRoute.DISABLED
            }
        } catch (_: Exception) { null }
        return TorrentRoutePlan(configured, proof?.competing.orEmpty(), order, type == MediaType.SERIES, ::peerRoute) {
            val profiles = ProfileStore.sharedOrNull()
            PlaybackOwnerEpoch.isCurrent(epoch) && DebridKeys.credentialRevision.value == event &&
                TorrentCacheOrder.changes.value == orderRevision &&
                evidence.routeStillCurrent(debridCacheEvidence, heldHash, owner, revision, event, request, epoch) &&
                sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) &&
                request.targetId == _selectedEpisodeId.value && profiles != null &&
                !profiles.needsPicker && profiles.active?.id == profile
        }.takeIf { it.isCurrent() && debridKeys.isCurrent(owner) }
    }

    /** Capture the actual displayed rows and route. Building a button must not issue a provider request. */
    internal fun librarySourceCheck(groups: List<StreamGroup>): LibrarySourceCheck? {
        val displayed = _streams.value as? UiState.Success ?: return null
        val candidates = groups.asSequence().flatMap { it.streams.asSequence() }.take(CloudLibraryComparison.MAX_ROWS)
            .filter { !it.nativePlaybackToken.isNullOrBlank() && it.cloudLibraryFile() != null }.toList()
        if (candidates.isEmpty()) return null
        val request = sourceRequestFence.currentToken() ?: return null
        val epoch = PlaybackOwnerEpoch.capture() ?: return null
        val profiles = ProfileStore.sharedOrNull() ?: return null
        val viewer = profiles.preparedPlaybackAccess ?: return null
        if (profiles.activeIsKids || !isRouteAdmissionCurrent()) return null
        val episode = if (type == MediaType.SERIES) currentModelEpisode()?.debridEpisodeForResolve() ?: return null
            else null
        val owner = debridKeys.readDownloadOwner() ?: return null
        val revision = debridKeys.currentCredentialRevision().takeIf { it >= 0 } ?: return null
        val route = torrentRoutePlan() ?: return null
        val rows = candidates.filter { row ->
            row.cloudLibraryFile()?.let { file -> route.service(file.hash, row) } == DebridService.TOR_BOX
        }
        if (rows.isEmpty()) return null
        val unseen = java.util.Collections.newSetFromMap(java.util.IdentityHashMap<StreamSource, Boolean>())
        unseen.addAll(rows)
        for (group in displayed.data) {
            group.streams.forEach { unseen.remove(it) }
            if (unseen.isEmpty()) break
        }
        if (unseen.isNotEmpty()) return null
        fun current() = route.isCurrent() && rows.all { it.permitsDebrid(DebridService.TOR_BOX) } &&
            PlaybackOwnerEpoch.isCurrent(epoch) &&
            isRouteAdmissionCurrent() && debridKeys.isCurrent(owner) &&
            _streams.value === displayed && sourceRequestFence.currentToken() === request &&
            profiles.preparedPlaybackAccess === viewer && !profiles.activeIsKids &&
            _playback.value !is Playback.Resolving && _playback.value !is Playback.Ready &&
            debridKeys.currentCredentialRevision() == revision
        if (!current()) return null
        return LibrarySourceCheck(rows, ::current) { requested, active ->
            DebridResolver(debridKeys).compareTorBoxLibrary(owner, revision, request.profileId, episode, requested, active)
        }
    }

    private suspend fun <T> withTorrentPreference(source: StreamSource, owner: DebridOwnerToken?,
                                                 action: suspend () -> T): T {
        // Reopening a verified file is bound to its original service, even if another service
        // now heads the list. The route is already installed by resolveHeldFile.
        if (currentCoroutineContext()[com.vortx.android.debrid.ExistingTorrentRequest] != null) return action()
        val hash = source.torrentRouteHash() ?: return action()
        val evidence = debridCacheEvidence ?: return action()
        if (owner == null || evidence.owner != owner || hash !in evidence.competing ||
            currentCoroutineContext()[ProviderRenewal] != null || !providerPlayIsCurrent()) return action()
        val plan = torrentRoutePlan() ?: return action()
        val preferred = plan.preferred(hash, source) ?: return action()
        val profile = evidence.request?.profileId ?: return action()
        val preference = TorrentRoutePreference(preferred, owner, evidence.credentialRevision, profile, hash) {
            debridCacheEvidence === evidence && plan.isCurrent() && source.permitsDebrid(preferred)
        }
        return kotlinx.coroutines.withContext(preference) { action() }
    }

    private suspend fun withTappedRoutes(
        source: StreamSource, current: (() -> Boolean)?, resolve: suspend () -> Result<Playable>,
    ): Result<Playable> {
        if (current == null) return resolve()
        val slot = checkNotNull(source.sourceInstallation?.usenetRouteSlot)
        val tapped = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) { usenetRoutes.capture(slot) }
        if (!current() || tapped == null || !tapped.current()) {
            return Result.failure(IllegalStateException("Check this add-on’s Usenet routes and select the source again."))
        }
        return kotlinx.coroutines.withContext(tapped) { resolve() }
    }

    /** A repeat play can only reopen a completed file. A chosen episode keeps this same exact route. */
    private suspend fun resolveHeldFile(
        source: StreamSource, episode: Episode?, owner: DebridOwnerToken?, saved: DebridService? = null,
        upNextPlan: TorrentRoutePlan? = null, chosen: ChosenEpisodeTorrent? = null,
        indexedResume: IndexedTorBoxResume? = null, countedResume: CountedTorrentResume? = null,
        canDispatch: () -> Boolean, current: () -> Boolean,
    ): Result<Playable> {
        fun refused() = Result.failure<Playable>(IllegalStateException("This saved file is no longer available."))
        val request = sourceRequestFence.currentToken() ?: return refused()
        if (owner == null || !current() || !playbackOnline()) return refused()
        val hash = source.torrentRouteHash() ?: return refused()
        val (revision, services) = debridKeys.torrentServices(owner) ?: return refused()
        val plan = upNextPlan ?: torrentRoutePlan() ?: return refused()
        val service = saved ?: plan.service(hash, source) ?: return refused()
        if (service !in services || !source.permitsDebrid(service)) return refused()
        val route = TorrentRoutePreference(service, owner, revision, request.profileId, hash) {
            canDispatch() && plan.isCurrent() && playbackOnline() && sourceSwitchCommitGate.isValid() &&
                sourceRequestFence.accepts(request, sourceSticky.currentProfileId())
        }
        if (!route.current()) return refused()
        if (chosen != null && (saved != null || upNextPlan != null || chosen.source !== source ||
                chosen.target != episode || request.targetId != episode?.id || !current())) return refused()
        if (indexedResume != null && (saved != DebridService.TOR_BOX || upNextPlan != null || chosen != null ||
                indexedResume.source !== source || request.targetId != episode?.id)) return refused()
        if (countedResume != null && (saved != countedResume.service || upNextPlan != null || chosen != null ||
                indexedResume != null || countedResume.source !== source || request.targetId != episode?.id)) return refused()
        val result = com.vortx.android.debrid.ExistingTorrentRequest(source, route).resolve {
            when {
                countedResume != null -> kotlinx.coroutines.withContext(countedResume) {
                    resolveForOwner(source, episode, owner)
                }
                indexedResume != null -> kotlinx.coroutines.withContext(indexedResume) {
                    resolveForOwner(source, episode, owner)
                }
                chosen == null -> resolveForOwner(source, episode, owner)
                else -> chosen.resolve { resolveForOwner(source, episode, owner) }
            }
        }
        val video = result.getOrNull() ?: return result
        val expected = episode?.let { DebridResolver.Episode(it.season, it.episode) }
        val file = video.existingTorrent
        if (!current() || !route.current() || file == null || file.owner != owner || file.revision != revision ||
            file.service != service || !file.identifies(source, expected, request.profileId, video.url)) {
            video.playbackLease?.close()
            return refused()
        }
        return result
    }

    private suspend fun resolveForOwner(
        source: StreamSource,
        episode: Episode?,
        owner: DebridOwnerToken?,
        // True for a tapped detail row or a confirmed server row in the player.
        explicitPick: Boolean = false,
        serverStartMs: Long? = null,
        download: Boolean = false,
    ): Result<Playable> {
        // A tapped NZB row on an account with TorBox waits for TorBox (up to ten minutes) with its own budget.
        val grant = if (download) continueWatchingAdmission else continueMount.current
        val torBoxWait = if (explicitPick) beginTorBoxWait(source, owner) else null
        val budget = torBoxWait?.let(torBoxWaits::budget)
            ?: automaticEpisodeBudget?.takeIf { !download && it.first === sourceRequestFence.currentToken() }?.second
            ?: EpisodeResolutionBudget()
        return torBoxWaits.run(torBoxWait, discard = { it.getOrNull()?.playbackLease?.close() }) {
            budget.candidate(discard = { it.getOrNull()?.playbackLease?.close() }) {
                com.vortx.android.home.continueWatchingAdmittedResult(grant, discard = { it.playbackLease?.close() }) {
                    ownerBoundResult(expectedOwner = owner, currentOwner = debridKeys::ownerToken,
                        discard = { it.playbackLease?.close() }) {
                        if (download) repo.resolveForDownload(source, episode)
                        else if (source.isMediaServer && serverStartMs != null && repo is NativeCatalogRepository)
                            repo.resolveServerAt(source, episode, serverStartMs, explicit = explicitPick)
                        else withTorrentPreference(source, owner) {
                            suspend fun resolve() = if (explicitPick) repo.resolveExplicitPick(source, episode) else repo.resolve(source, episode)
                            if (type == MediaType.MOVIE && episode == null && source.isTorrent && source.fileIdx == null)
                                kotlinx.coroutines.withContext(movieFiles) { resolve() }
                            else if (source.isUsenet && episode != null && source.fileIdx == null && source.fileMustInclude == null) {
                                val detail = (_meta.value as? UiState.Success)?.data
                                    ?.takeIf { it.episodeForResolve(episode.id) == episode }
                                val listing = com.vortx.android.debrid.EpisodeArticleListing(source, episode,
                                    SourceTitleMatch.year(detail?.releaseInfo), tapped = explicitPick)
                                kotlinx.coroutines.withContext(listing) { resolve() }
                            } else resolve()
                        }
                    }
                }
            }
        } ?: Result.failure(IllegalStateException("Source preparation timed out. Try another source."))
    }

    // TorBox usenet waits: the detail page shows each one on its source row. Nothing reaches TorBox through a wait
    // without the viewer's tap, and leaving the page stops waiting while TorBox keeps the job.
    private suspend fun beginTorBoxWait(source: StreamSource, owner: DebridOwnerToken?) =
        torBoxWaits.begin(source, owner?.let(com.vortx.android.debrid.TorBoxUsenetWaitBoard::ownerTag)) {
            owner != null && kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                val slot = source.sourceInstallation?.usenetRouteSlot
                val tapped = currentCoroutineContext()[com.vortx.android.usenet.AddonUsenetSelection]
                (slot == null || tapped?.let { it.slot == slot && it.admitsCloud() } == true) &&
                    debridKeys.isConfigured(DebridService.TOR_BOX, owner)
            }
        }

    private fun torBoxWaitOwner(): String? =
        debridKeys.ownerToken()?.let(com.vortx.android.debrid.TorBoxUsenetWaitBoard::ownerTag)

    /** The detail page is on screen: a tapped NZB row may wait for TorBox. */
    fun showTorBoxWaits() = torBoxWaits.show()

    /** Back, the player taking over, or another page: stop waiting. TorBox keeps every job it started. */
    fun leaveTorBoxWaits() = torBoxWaits.leave()

    /** This account's TorBox waits by release key, for the source rows. */
    internal fun torBoxWaitStatuses() =
        torBoxWaits.statuses(DebridKeys.credentialRevision, ::torBoxWaitOwner)

    /** The releases whose tapped play is still starting, so TalkBack says their Ready only if it outlives the play. */
    internal val torBoxWaitStarting get() = torBoxWaits.starting

    /** A row's Stop waiting. */
    fun stopTorBoxWait(key: String) = torBoxWaits.stop(key, torBoxWaitOwner())

    /** A row's Dismiss. */
    fun dismissTorBoxWait(key: String) = torBoxWaits.dismiss(key, torBoxWaitOwner())

    private fun currentModelEpisode(): Episode? {
        if (type != MediaType.SERIES) return null
        val detail = (_meta.value as? UiState.Success)?.data ?: return null
        return detail.episodeForResolve(_selectedEpisodeId.value)
    }

    /// The title's expected runtime (ms) from the loaded catalog metadata, riding every resolved
    /// [Playable] as [Playable.expectedDurationMs] so the player's bad-source (runtime-mismatch)
    /// verdict has a ground truth to compare the file's real duration against. 0 when the meta is
    /// not loaded or carries no parseable runtime, which the player treats as "unknown" and falls
    /// back to its conservative absolute junk floor. Show-level runtime for a series (Cinemeta's
    /// per-episode runtime is not modeled on [Episode]), which is the right granularity for the
    /// "10-second file is not a 45-minute episode" check.
    private fun expectedRuntimeMs(): Long {
        val seconds = (_meta.value as? UiState.Success)?.data?.runtimeSeconds ?: return 0L
        return (seconds * 1000.0).toLong().coerceAtLeast(0L)
    }

    /// The external-sync media identity for the source about to play: the movie/show IMDb (or TMDB) id from
    /// the meta id, plus the chosen episode's season/number for a series. Null before meta loads or for an
    /// unmappable id. See [buildMediaRef].
    private fun currentMediaRef(): MediaRef? {
        if (!titleActionsAllowed) return null
        val detail = (_meta.value as? UiState.Success)?.data ?: return null
        val episode = detail.videos.firstOrNull { it.id == _selectedEpisodeId.value }
        val year = detail.releaseInfo?.take(4)?.toIntOrNull()
        return buildMediaRef(type = type, metaId = id, episode = episode, title = detail.name, year = year)
    }

    /// Now-Playing artwork for the system media session / lockscreen card: the chosen episode's still
    /// (series) else the title poster. Attached on the resolved [Playable] alongside [mediaRef] so the
    /// media session ([com.vortx.android.player.PlayerMediaSession]) can decode it off-thread. Mirrors
    /// the Apple player filling `NowPlayingItem.artworkURL` from the same catalog art.
    private fun nowPlayingPoster(episode: Episode?): String? {
        val detail = (_meta.value as? UiState.Success)?.data
        return episode?.thumbnail?.takeIf { it.isNotBlank() }
            ?: detail?.poster?.takeIf { it.isNotBlank() }
    }

    /// Whether this play is a LIVE / durationless stream (a TV channel, an events feed). Rides the
    /// [Playable] so the media session withholds a bogus duration + scrub bar. Mirrors Apple
    /// `NowPlayingItem.isLive` / the `effectivelyLive` gate.
    private fun isLivePlayback(): Boolean = com.vortx.android.model.LiveTypes.contains(type.id)

    /// The best source across ALL loaded groups (the labeled "Watch" pick). Prefers [SourceListModel]'s own
    /// assembled best (ranked with the same prefs/pin/continuity the list is), falling back to ranking the
    /// published groups directly before the first assembly lands. Null when no sources resolved yet. Drives
    /// the hero Watch button's enabled state.
    fun bestSource(): StreamSource? {
        if (_manualMovieRowsOnly.value) return null
        if (_serverProgress.value?.pending == true) return null
        if ((_meta.value as? UiState.Success)?.data?.hasEpisodeChoices == true) return null
        val request = sourceRequestFence.currentToken()
        val groups = sourcePublicationBridge.visibleGroups(request, (_streams.value as? UiState.Success)?.data.orEmpty())
        val assembled = sourceModel.state.value.let { state ->
            // The coalescer may still hold its pre-invalidation best until the raw-input rebuild lands.
            if (sourcePublicationBridge.isRevoked(request) || !state.rankedForAudio(lastCtx?.prefs) ||
                (previewRequest != null && previewRequest === request && !sourceModel.matchesSourceInputs(state)))
                state.copy(best = null) else state
        }
        val ranked = bestSourceForCurrentRequest(assembled, request, groups) { currentGroups ->
            val context = lastCtx
            val eligible = if (context?.prefs?.preferredAudioOnly == true && !assembled.rankedForAudio(context.prefs))
                SourceListModel.displayGroups(currentGroups, context) else currentGroups
            eligible.takeIf { it.isNotEmpty() }?.let {
                StreamRanking.best(
                    currentGroups,
                    continuity = lastCtx?.continuity,
                    pin = currentPin(),
                    sticky = if (titleActionsAllowed && type == MediaType.SERIES) sourceSticky.preference(id) else null,
                    providerPenalty = { addon -> ProviderHealth.penaltyActive(addon) },
                    prefs = lastCtx?.prefs ?: StreamRanking.reading(),
                )
            }
        } ?: return null
        if (!ranked.isMediaServer) return ranked
        val native = repo as? NativeCatalogRepository ?: return ranked
        return native.preferredServerCopy(ranked, currentModelEpisode(),
            groups.flatMap { it.streams }.filter { it.isMediaServer })
    }

    /// The engine resume position (ms) for the source about to play: the saved library `timeOffset` when
    /// it applies to the current target (a movie, or the series episode whose sources are shown), else 0
    /// (start from the top). Mirrors the Apple player reading `libraryItem.state.timeOffset` for resume,
    /// so Continue-Watching titles resume where they were left off.
    private fun resumeOffsetMs(): Long {
        val lib = (_meta.value as? UiState.Success)?.data?.libraryItem ?: return 0L
        if (lib.timeOffsetMs <= 0L) return 0L
        val target = _selectedEpisodeId.value
        return if (target == null || lib.videoId == null || lib.videoId == target) lib.timeOffsetMs else 0L
    }

    /// Whether the source about to play has a saved resume position (DET-14): true only when
    /// [resumeOffsetMs] would seek forward, so the "Play from start" secondary action is offered for a
    /// resumed title and hidden for a fresh one. Read-only; mirrors Apple's `movieResumeSeconds != nil`.
    fun resumeAvailable(): Boolean = linkStartOverrideMs() != null || resumeOffsetMs() > 0L

    // ---- The time a VortX link names ----

    /** The time the VortX link that opened this page names, for its movie or linked episode. Main thread only. */
    private var linkStart: com.vortx.android.deeplink.VortXLinkStart? = null

    /**
     * Offers the time [link] names as the start of this page's movie or linked episode, the Android twin of Apple's
     * link `initialResumeSeconds`. Nothing plays here: Play and Watch stay the viewer's tap, and "Play from start"
     * still starts at 0:00. A link for another title, or a second offer, changes nothing. The progress the page first
     * loads with is the offer's starting point, so the offer ends once the title's own progress moves.
     */
    internal fun offerLinkStart(link: com.vortx.android.deeplink.VortXDeepLink) {
        if (link.type != type || link.id != id || linkStart != null) return
        val offer = com.vortx.android.deeplink.VortXLinkStart.of(link) ?: return
        linkStart = offer
        viewModelScope.launch {
            val loaded = _meta.first { it is UiState.Success } as? UiState.Success ?: return@launch
            offer.settle(com.vortx.android.deeplink.VortXLinkStart.progressOf(loaded.data.libraryItem))
        }
    }

    /** Where Play would start the movie or episode on screen because of a link's time, or null for no link time. */
    private fun linkStartOverrideMs(): Long? {
        val offer = linkStart ?: return null
        val detail = (_meta.value as? UiState.Success)?.data ?: return null
        val episode = currentModelEpisode()
        return offer.startMs(episode?.season, episode?.episode,
            com.vortx.android.deeplink.VortXLinkStart.progressOf(detail.libraryItem))
    }

    private fun pendingContinueStart(previousOffsetMs: Long): ContinueWatchingStart? {
        val card = continueWatchingCard ?: return null
        val detail = (_meta.value as? UiState.Success)?.data ?: return null
        return continueWatchingStart(card, detail, _selectedEpisodeId.value, previousOffsetMs = previousOffsetMs)
    }

    /** Re-read after Ready without replacing its source, lease or mount identity. */
    internal fun continueWatchingDelivery(ready: Playback.Ready): Playable? {
        if (_playback.value !== ready) return null
        val source = lastPlayedSource ?: return null
        return pendingContinueStart(ready.playable.startPositionMs)?.delivery(ready.playable, source.isMediaServer)
    }

    /**
     * Select on a local Continue Watching card is a single Play. It can use the same admitted
     * sources as Watch, never the stored transport or a provider-write gesture. Keep the original
     * press through publication, resolution and the player handoff.
     */
    private suspend fun playContinueWatching(
        item: MetaItem, prepared: PreparedEpisodePick?, admitted: () -> Boolean,
        lookup: ContinueWatchingLookup, refreshed: LastStreamStore.Record?,
    ): Playback.Ready? {
        if (item !== continueWatchingCard || item.id != id || item.type != type ||
            item.continueWatchingAdmission !== continueWatchingAdmission ||
            continueWatchingAdmission?.canStart() != true || !admitted() || _playback.value !is Playback.Idle ||
            choosingDownloadSource || liveStation != null || seriesMix != null) return null
        val attempt = playbackResolveFence.attemptGeneration
        val revision = debridKeys.currentCredentialRevision()
        val profile = sourceSticky.currentProfileId()
        fun current(request: SourceRequestFence.Token) = !lookup.cancelled && admitted() && isRouteAdmissionCurrent() &&
            explicitManualEpisodeId == null && request.profileId == profile &&
            sourceRequestFence.accepts(request, sourceSticky.currentProfileId()) && request.targetId == _selectedEpisodeId.value &&
            revision == debridKeys.currentCredentialRevision() &&
            (repo !is NativeCatalogRepository || loadedSelection?.sameSource(sourceSelection()) == true)
        val preferred = item.preferredEpisode
        val savedChoice = if (refreshed == null && (type == MediaType.MOVIE || preferred != null))
            lastStreamStore.load(id, type)?.takeIf { it.installation != null && it.videoKey != null } else null
        val hint = savedChoice?.takeIf { preferred?.upNext == false && it.releaseKey != null }
        // Resume and Up Next share the same watched add-on. A normal press
        // timeout must not cut off its in-flight reply before the batch settles.
        val waitForWatched = savedChoice != null && when {
            type == MediaType.MOVIE -> savedChoice.sameVideo(id)
            preferred?.upNext == true -> preferred.videoIdentity?.let(savedChoice::sameVideo) == true
            else -> hint != null
        }
        var earlyRow: StreamSource? = null
        // An installation receipt covers that provider's whole episode response. A matching
        // label, an unranked row or a partial response from another provider cannot release Play.
        fun earlySource(token: SourceRequestFence.Token, sample: SourceListState): StreamSource? {
            val saved = hint ?: return null
            val episodeId = token.targetId ?: return null
            val detail = (_meta.value as? UiState.Success)?.data ?: return null
            val ctx = lastCtx?.takeIf { it.requestGeneration == token.generation } ?: return null
            if (ctx.titleMatchThreshold != 0 || ctx.prefs.isKids || !saved.sameVideo(episodeId) ||
                sample.requestGeneration != token.generation || sample.streamId != episodeId ||
                !sample.rankedForAudio(ctx.prefs) || !sourcesReady || _serverProgress.value != null ||
                _streams.value !is UiState.Success || _manualMovieRowsOnly.value) return null
            val episode = continueWatchingStart(item, detail, episodeId)?.episode ?: return null
            if (saved.mediaRef?.let { !it.isSeries || it.season != episode.season || it.episode != episode.episode } == true)
                return null
            val raw = sourcePublicationBridge.currentGroups(token) ?: return null
            val visible = sourcePublicationBridge.visibleGroups(token, sample.groups)
            val row = currentRememberedSource(visible, saved, profile, raw, allowFreshMember = false) ?: return null
            if (!row.currentContinueLink() || row.liveEvidence || row.requestHeaders.isNotEmpty() ||
                StreamRanking.releaseVerdict(row, sample.releases) == UsenetReleaseMemory.Verdict.DEAD) return null
            val receipt = sourceSettlement.value.takeIf { it.request === token }?.partial
            if (partySettlement.value !== token && (receipt == null ||
                receipt.sourcePublicationId != sourcePublicationBridge.publicationId(token) ||
                !receipt.readyForAdvance(episode, row.sourceInstallation) { groups ->
                    groups.singleOrNull { group -> group.streams.any { it.nativePlaybackToken == row.nativePlaybackToken } }
                        ?.streams?.singleOrNull { it.nativePlaybackToken == row.nativePlaybackToken }
                })) return null
            val floor = listOfNotNull(bingePreference()?.resolution, StreamRanking.knownResolution(saved.source),
                StreamRanking.knownResolution(row)).maxOrNull()
            val check = sameFileResumeLabels(detail, episode, saved, row, raw, profile)
            return continueWatchingSources(row, null, emptyList(), floor, episode, requireRemembered = true,
                episodeCheck = check).singleOrNull()
        }
        // A slow, unrelated add-on cannot block a local Play forever. Only the issuing
        // installation can vouch for a complete direct link. Ranking, edition and
        // language checks below still run, including on the final player handoff.
        fun availableReply(token: SourceRequestFence.Token, sample: SourceListState): StreamLoadUpdate? {
            val ctx = lastCtx?.takeIf { it.requestGeneration == token.generation } ?: return null
            val detail = (_meta.value as? UiState.Success)?.data ?: return null
            val target = continueWatchingStart(item, detail, token.targetId) ?: return null
            val reply = sourceSettlement.value.takeIf { it.request === token }?.partial ?: return null
            if (!sourcesReady || _manualMovieRowsOnly.value || _serverProgress.value != null || ctx.prefs.isKids ||
                ctx.titleMatchThreshold != 0 || reply.sourcePublicationId != sourcePublicationBridge.publicationId(token) ||
                !sourceModel.observationSettled(sample) || !sample.rankedForAudio(ctx.prefs)) return null
            val groups = sourcePublicationBridge.visibleGroups(token, sample.groups)
            val saved = lastStreamStore.load(id, type)?.takeIf {
                item.preferredEpisode?.upNext != true && it.releaseKey != null && it.sameVideo(target.episode?.id ?: id)
            }
            val row = if (saved == null) currentAssembledBest(sample, token) else
                currentRememberedSource(groups, saved, profile, sourcePublicationBridge.currentGroups(token) ?: return null)
            if (row == null || !reply.confirmsContinueReply(target.episode, row) ||
                !sourcePublicationBridge.permitsResume(token, reply.sourcePublicationId, sample.groups, row, saved) ||
                StreamRanking.releaseVerdict(row, sample.releases) == UsenetReleaseMemory.Verdict.DEAD) return null
            val floor = listOfNotNull(bingePreference()?.resolution, saved?.source?.let(StreamRanking::knownResolution)).maxOrNull()
            return reply.takeIf { continueWatchingSources(null, row, emptyList(), floor, target.episode).isNotEmpty() }
        }
        var available: StreamLoadUpdate? = null
        val (request, assembled) = com.vortx.android.home.continueWatchingAdmittedResult(continueWatchingAdmission) {
            Result.success(awaitRememberedPublication(sourceRequestFence.currentToken(), sourceSettlement, partySettlement,
                { token ->
                    token === lookup.request && current(token) && playbackResolveFence.attemptGeneration == attempt &&
                        (_meta.value as? UiState.Success)?.data?.let {
                            continueWatchingStart(item, it, token.targetId)
                        } != null
                }, earlyPublication = sourceModel.state,
                mayStartEarly = { token, sample ->
                    earlyRow = earlySource(token, sample)
                    earlyRow != null
                }, mayUseAvailable = if (refreshed != null) null else { token, sample ->
                    available = availableReply(token, sample)
                    available != null
                }, contributorChanges = kotlinx.coroutines.flow.combine(torbox.settlement, singularity.settlement,
                    communityJs.settled, communityJs.epoch) { _, _, _, _ -> Unit },
                waitForWatched = waitForWatched, soleProvider = if (refreshed != null || repo !is NativeCatalogRepository) null else {
                    { lookup.request != null && soleCardRequest === lookup.request }
                }) { token ->
                sourceModel.awaitSettledTarget(token.generation, token.targetId, EPISODE_SWITCH_ASSEMBLY_DEADLINE_MS)
            })
        }.getOrNull() ?: return null
        val detail = (_meta.value as? UiState.Success)?.data ?: return null
        val target = continueWatchingStart(item, detail, request.targetId) ?: return null
        // The fresh source batch can replace the inventory, or another device can
        // change the watched set. A different or ambiguous successor requires a choice.
        if (detail === cachedContinueDetail && confirmedContinueSeries(profile)?.second?.id != request.targetId) return null
        val early = earlyRow
        if (!current(request) || playbackResolveFence.attemptGeneration != attempt || !sourcesReady ||
            (if (early == null) !sourceModel.observationSettled(assembled) else earlySource(request, sourceModel.state.value) != early) ||
            !assembled.rankedForAudio(lastCtx?.prefs) || _manualMovieRowsOnly.value || _serverProgress.value?.pending == true)
            return null
        val groups = sourcePublicationBridge.visibleGroups(request, assembled.groups)
        val best = if (early != null) null else bestSource()?.takeIf { row -> groups.any { row in it.streams } }
        val sticky = bingePreference()
        val upNext = item.preferredEpisode?.takeIf { it.upNext }
        val watched = upNext?.videoIdentity?.let { origin ->
            lastStreamStore.load(id, type)?.takeIf { it.videoKey != null && it.sameVideo(origin) }
        }
        // A team-only hint can reorder eligible rows. Only a witnessed edition can set
        // a quality floor or permit an automatic language fallback.
        val prior = watched?.takeIf { it.editionKey != null || it.format != null || it.dialogue != null || it.nextCount != null }
        val priorEdition = prior?.takeIf { it.editionKey != null }
        val saved = if (upNext != null) null else lastStreamStore.load(id, type)?.takeIf { saved ->
            saved.releaseKey != null && saved.sameVideo(target.episode?.id ?: id) &&
                when {
                    target.episode == null -> saved.mediaRef?.isSeries != true
                    saved.mediaRef == null -> saved.videoKey != null
                    else -> saved.mediaRef.isSeries && saved.mediaRef.season == target.episode.season &&
                        saved.mediaRef.episode == target.episode.episode
                }
        }
        if (refreshed != null && saved != refreshed || early != null && saved != hint) return null
        fun preparedCurrent(pick: PreparedEpisodePick): Boolean {
            val access = pick.access ?: return false
            if (upNext == null || pick.videoId != target.episode?.id || pick.season != target.episode.season ||
                pick.episode != target.episode.episode) return false
            return access.accepts(PreparedEpisodeAccess.capture(app) { sourceSticky.preference(id) }) &&
                PreparedEpisodePickPolicy.upNextDecision(pick, id, upNext.videoIdentity ?: return false,
                    sticky, access.directOnly, access.kids, System.currentTimeMillis()).start
        }
        val preparedRow = prepared?.takeIf(::preparedCurrent)?.let { PreparedEpisodePickPolicy.sourceToStart(groups, it, sticky) }
        val raw = sourcePublicationBridge.currentGroups(request) ?: return null
        val original = sourceModel.observationGuard(assembled)
        val publication = sourcePublicationBridge.publicationId(request)
        val orderPrefs = manualSourcePreferences()
        val pinned = currentPin() != null
        val selected = preparedRow ?: saved?.let { currentRememberedSource(groups, it, profile, raw, allowFreshMember = early == null) }
        if (saved == null && best == null) return null
        val minimum = listOfNotNull(sticky?.resolution, saved?.source?.let(StreamRanking::knownResolution),
            priorEdition?.source?.let(StreamRanking::knownResolution)).maxOrNull()
        // Only after the original provider has settled can another installed
        // provider supply this file. Compare large lists off the main thread.
        val relisted = if (saved != null && selected == null && !pinned && early == null && available == null &&
            partySettlement.value === request && (saved.episodeMember != null || saved.movieMember != null))
            kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Default) {
                relistedDirectSource(groups, raw, saved, profile, detail, target.episode, orderPrefs, minimum)
            } else null
        val remembered = selected ?: relisted
        val floor = listOfNotNull(minimum, remembered?.let(StreamRanking::knownResolution)).maxOrNull()
        val ranked = if (saved != null) emptyList() else StreamRanking.rankedCandidates(groups,
            continuity = null, pin = currentPin(), sticky = sticky,
            providerPenalty = { ProviderHealth.penaltyActive(it) }, prefs = manualSourcePreferences(),
            releases = assembled.releases, keepInstantSource = true)
        val debridHash = if (preparedRow != null && !prepared.torrent) prepared.source.infoHash
            else saved?.takeIf { it.debridService != null }?.infoHash
        // A silent provider can leave only the individually confirmed replies at the deadline.
        // Rank those too, but reserve uncertain names for the completed list.
        val rankReply = upNext != null && preparedRow == null && early == null &&
            !pinned && !orderPrefs.useAddonOrder && (available != null || partySettlement.value === request)
        val episodeCheck = target.episode?.let { episode ->
            when {
                upNext != null -> upNextLabels(detail, episode, watched, raw, profile, priorSeason = upNext.season,
                    wholeList = rankReply && available == null)
                relisted != null -> resumeFileLabels(detail, episode, saved ?: return null, relisted, false) ?: return null
                saved != null && remembered != null && (saved.episodeMember != null || !saved.sameFile(remembered)) ->
                    resumeLabels(detail, episode, saved, remembered, raw, profile) ?: return null
                saved != null && remembered != null && !orderPrefs.isKids ->
                    sameFileResumeLabels(detail, episode, saved, remembered, raw, profile)
                else -> null
            }
        }
        val candidates = continueWatchingSources(remembered, best, ranked, floor, target.episode, debridHash,
            requireRemembered = saved != null, episodeCheck = episodeCheck, keepOrder = pinned || orderPrefs.useAddonOrder)
            .filter { StreamRanking.releaseVerdict(it, assembled.releases) != UsenetReleaseMemory.Verdict.DEAD &&
                available?.confirmsContinueReply(target.episode, it) != false }
            .orderedForUpNext(prior, upNext?.videoIdentity, target.episode, raw, profile,
                orderPrefs, pinned = pinned, seasonYear = episodeCheck?.seasonYear, catalogue = detail.name,
                replyLabels = episodeCheck.takeIf { rankReply })
        // Pool revocation withdraws only the pool rows. The bridge below filters those
        // synchronously, including when the optional pool was never enabled.
        fun acceptsPublication() = current(request) && detail.sameContinueWatchingDetail(
            (_meta.value as? UiState.Success)?.data, pressed = continueWatchingAdmission.localPress != null) &&
            (saved == null || lastStreamStore.load(id, type) == saved) &&
            (prior == null || lastStreamStore.load(id, type) == prior) &&
            when {
                early != null -> earlySource(request, sourceModel.state.value) == early
                available != null -> original() && sourceSettlement.value.partial === available
                else -> partySettlement.value === request && original()
            }
        fun accepts(source: StreamSource) = acceptsPublication() &&
            available?.confirmsContinueReply(target.episode, source) != false &&
            (if (source === relisted) sourcePublicationBridge.currentGroups(request) === raw &&
                sourcePublicationBridge.permitsResume(request, publication, assembled.groups, source)
            else sourcePublicationBridge.permitsResume(request, publication, assembled.groups, source, saved)) &&
            (source !== preparedRow || preparedCurrent(prepared))
        var generation = attempt
        // One fresh fan-out, under the same click and outer deadline. Never retry a provider
        // write, a different release, or another selection's request.
        suspend fun refresh(): Playback.Ready? {
            if (!BadSourceAutoRetrySetting.isEnabled(app) || refreshed != null ||
                saved?.fileKey == null || !acceptsPublication() ||
                playbackResolveFence.attemptGeneration != generation) return null
            if (remembered == null) {
                if (!missingDirectRelease(saved, profile, raw)) return null
            } else if (remembered.url == null || remembered.isTorrent || remembered.infoHash != null ||
                !accepts(remembered)) return null
            if (_playback.value is Playback.Failed) clearPlayback()
            if (_playback.value !is Playback.Idle) return null
            startSourceLoad(request.targetId, forceRefresh = true)
            val next = sourceRequestFence.currentToken() ?: return null
            if (next === request || next.targetId != request.targetId || !current(next)) return null
            return playContinueWatching(item, prepared, admitted, refreshed = saved)
        }
        if (saved != null && remembered?.currentContinueLink() != true) return refresh()
        fun matchesWatchedTeam(source: StreamSource): Boolean {
            val episode = target.episode ?: return false
            val hint = priorEdition?.withUpNextFormat(candidates, raw, profile, episode.season, episode.episode) ?: return false
            return hint.upNextMatch(source, raw, profile, episode.season, episode.episode,
                seasonYear = episodeCheck?.seasonYear) == LastStreamStore.UpNextMatch.TEAM
        }
        // The timed resolver owns the observed rows through all its candidates.
        // Only the background badge pass waits, never Continue or the service checks.
        playbackResolveFence.holdContinueRows(request, checkNotNull(currentCoroutineContext()[Job]))
        for (source in continueWatchingAttempts(candidates, upNext != null, pinned || orderPrefs.useAddonOrder)) {
            if (!accepts(source) || playbackResolveFence.attemptGeneration != generation ||
                _playback.value is Playback.Resolving || _playback.value is Playback.Ready) return null
            play(source, manualPick = false, startPositionOverrideMs = target.offsetMs,
                rememberedService = saved?.takeIf {
                    source === remembered && source.isTorrent && source.torrentRouteHash()?.equals(it.infoHash, true) == true
                }?.debridService,
                indexedResume = if (source === remembered && source !== relisted && upNext == null && target.episode != null)
                    saved?.indexedTorBoxResume(source, detail, target.episode) else null,
                countedResume = if (!orderPrefs.isKids && source === remembered && source !== relisted &&
                    upNext == null && target.episode != null) saved?.countedTorrentResume(source, detail, target.episode) else null,
                heldUpNext = if (upNext != null && target.episode != null) source.heldUpNextPlan(::torrentRoutePlanForHash) else null,
                bingeQualityFloor = floor,
                continueAudio = continueWatchingAudioIntent(saved != null && source === remembered,
                    matchesWatchedTeam(source), (saved ?: priorEdition)?.dialogue, manualSourcePreferences()),
                continueWatching = target.copy(episodeCheck = episodeCheck?.forSource(source)),
                preparedAdmission = { accepts(source) && source.currentContinueLink() })
            generation++
            lookup.attempt = generation
            val result = _playback.first { it !is Playback.Resolving }
            if (playbackResolveFence.attemptGeneration != generation) return null
            if (result is Playback.Ready) {
                if (refreshed != null) markRenewedDelivery(result.playable)
                return result
            }
            if (result !is Playback.Failed || result.retryServerVersion || source.isMediaServer)
                return null
            if (saved != null) return refresh()
        }
        return null
    }

    internal suspend fun playContinueWatching(
        item: MetaItem, prepared: PreparedEpisodePick?, admitted: () -> Boolean,
        refreshed: LastStreamStore.Record? = null,
    ): Playback.Ready? {
        if (item !== continueWatchingCard || item.continueWatchingAdmission !== continueWatchingAdmission ||
            !admitted() || _playback.value !is Playback.Idle) return null
        val lookup = ContinueWatchingLookup(sourceRequestFence.currentToken(), playbackResolveFence.attemptGeneration)
        val credentials = debridKeys.currentCredentialRevision()
        val viewer = sourceSelection()
        fun owns() = pendingContinueLookup === lookup && admitted() && isRouteAdmissionCurrent() &&
            explicitManualEpisodeId == null && lookup.request === sourceRequestFence.currentToken() && _playback.value is Playback.Idle &&
            lookup.attempt == playbackResolveFence.attemptGeneration && credentials == debridKeys.currentCredentialRevision() &&
            (repo !is NativeCatalogRepository || viewer?.sameViewer(sourceSelection()) == true)
        // A one-shot retry of the same file returns its Ready through the parent lookup.
        if (refreshed == null) pendingContinueLookup?.cancel()
        pendingContinueLookup = lookup
        return try {
            lookup.resolve(::owns) { relisted ->
                val result = playContinueWatching(item, prepared.takeUnless { relisted }, admitted, lookup, refreshed)
                // A context tick during Resolve is deferred. Once the stale lease retires,
                // issue the current listing here, even if its collector already ran.
                if (result == null && owns()) reloadChangedSources()
                result
            }
        } finally {
            if (pendingContinueLookup === lookup) pendingContinueLookup = null
        }
    }

    /** Saves where the last stream stopped. The player's close calls this too, so it never judges the release. */
    fun recordLastStreamProgress(point: PlayerProgressSnapshot?, force: Boolean = false) {
        if (!titleActionsAllowed) return
        if (point == null || seriesOwner == null || !PlaybackOwnerEpoch.isCurrent(seriesOwner)) return
        val dialogue = presentedDialogue(point.owner)
        lastStreamStore.saveProgress(id, point.owner, point.positionMs, force, dialogue?.preferred,
            heardLanguage = dialogue?.heard)
    }

    /** Proves, per playing source, that a usenet release really played (see [UsenetPlayedLatch]). */
    private val releasePlayed = UsenetPlayedLatch<StreamSource>()

    /**
     * Only the legacy release memory observes progress. In scoped mode the player must render a frame
     * for an admitted native create. Close flushes still save progress only.
     */
    fun recordPlaybackProgress(point: PlayerProgressSnapshot) {
        recordLastStreamProgress(point)
        val active = sourcePresentation?.takeIf { it.progressOwner == point.owner } ?: return
        val positionMs = point.positionMs
        val source = active.source.takeIf { it.isUsenet && it === lastPlayedSource } ?: return
        val memory = UsenetReleaseMemory.installed() ?: return
        if (!memory.releaseOutcomes && releasePlayed.progress(source, positionMs)) {
            memory.recordPlayed(source.usenetUrls, null)
        }
    }

    fun clearPlayback() {
        val expired = (_playback.value as? Playback.Ready)?.playable?.selectionIsCurrent() == false
        retireRandomEpisodePlayback()
        abandonPlaybackResolve()
        _playback.value = Playback.Idle
        if (expired) reloadChangedSources()
    }

    fun clearMutationError() {
        _mutationError.value = null
    }

    // ---- Up Next auto-advance ----

    @Volatile internal var episodeAdvance: EpisodeAdvance? = null
        set(value) {
            if (field === value) return
            field?.retire()
            field = value
            invalidateWarmNextSource()
        }

    internal fun canUseEpisodeChoices(shown: MetaDetail): Boolean =
        type == MediaType.SERIES && shown.type == type && shown.id == metaId && metaId == id &&
            !shown.hasEpisodeChoices && !choosingDownloadSource && seriesMix == null && liveStation == null &&
            episodeBookCurrent() && isRouteAdmissionCurrent() &&
            (_meta.value as? UiState.Success)?.data === shown && viewModelScope.coroutineContext[Job]?.isActive == true

    /// The episode that FOLLOWS the current play target in cross-season order
    /// ([orderedBySeasonEpisode]: a season's last episode rolls into the next season's first), or null
    /// for a movie, before an episode is selected, or at the very last episode. The shell reads this
    /// when a playback ends to decide whether to offer Up Next instead of exiting to Detail.
    fun nextEpisode(): Episode? {
        if (type != MediaType.SERIES) return null
        val detail = (_meta.value as? UiState.Success)?.data ?: return null
        val currentId = _selectedEpisodeId.value ?: return null
        val plan = episodeAdvance
        if (detail.automaticEpisode(currentId) == null) return null
        val next = if (plan == null) automaticSuccessor(detail.videos, currentId) else plan.next(detail.videos, currentId)
        return next?.takeIf { it == detail.automaticEpisode(it.id) }
    }

    /** Invalidate every outstanding next-episode warm publication and its cached source. */
    private fun invalidateWarmNextSource() {
        synchronized(warmNextLock) { warmNextGeneration += 1L }
        preparedEpisodeSlot.invalidate()
    }

    /** Read all mutable owner/fence state atomically with the warm generation. */
    private fun preparationAuthority(episodeId: String): PreparedEpisodeAuthority? = synchronized(warmNextLock) {
        val access = PreparedEpisodeAccess.capture(app, ::bingePreference) ?: return null
        PreparedEpisodeAuthority(episodeId, sourceSticky.currentProfileId(), repo.continueWatchingOwner(),
            sourceRequestFence.currentToken(), warmNextGeneration, debridKeys.ownerToken(),
            debridKeys.currentCredentialRevision(), playbackAudioPreference.revision, access)
    }

    private fun isCurrentWarmNextCapture(capture: PreparedEpisodeAuthority): Boolean =
        isRouteAdmissionCurrent() && preparationAuthority(capture.episodeId)?.let(capture::accepts) == true

    /** Semantic audio intent only; local engine track ids never cross episode boundaries. */
    fun notePlaybackAudioIntent(intent: PlaybackAudioIntent) {
        playbackAudioPreference.select(intent.variant ?: intent.language, intent.role)
        invalidateWarmNextSource()
        refreshPlaybackAudioRanking()
    }

    private fun resetPlaybackAudioIntent(refreshRanking: Boolean = true) {
        presentedInPlayer = null
        playbackAudioPreference.reset()
        invalidateWarmNextSource()
        if (refreshRanking) refreshPlaybackAudioRanking()
    }

    /** Rank-only refresh: keep bindings and request generation, and do not fetch any provider. */
    private fun refreshPlaybackAudioRanking() {
        lastCtx?.let { ctx ->
            val updated = ctx.copy(prefs = playbackSourcePreferences())
            lastCtx = updated
            sourceModel.setContext(updated)
        }
    }

    internal fun pauseNextVideoRead() = preparedEpisodeSlot.pauseVideoRead()
    internal fun stopNextVideo() = preparedEpisodeSlot.stopVideo()

    /** Save Data pauses automatic trailers. An active binge only needs an online connection. */
    private fun playbackOnline(): Boolean =
        (app as? com.vortx.android.VortXApplication)?.networkUse?.state?.value?.online == true

    private fun preparationDisplay(detail: MetaDetail, target: Episode,
                                   prefs: com.vortx.android.sources.SourcePrefsSnapshot, directOnly: Boolean) =
        SourceListModel.Context(prefs = prefs, directLinksOnly = directOnly,
            titleMatch = SourceTitleMatch.Target(detail.name, season = target.season, episode = target.episode),
            titleMatchThreshold = sourcePrefs.titleMatchThreshold)

    /** Decoder-only language evidence is scoped to this mount and the immediate successor. */
    private fun preparationChoice(episodeId: String): AutomaticChoice? {
        val confirmedEnglish = acceptedMount?.confirmedEnglish?.takeIf {
            episodeAdvance == null && titleActionsAllowed && sourcePresentation?.progressOwner != null &&
                ProfileStore.sharedOrNull()?.active?.isKids == false && nextEpisode()?.id == episodeId
        }
        return automaticChoiceForAdvance(episodeId, observedEnglish = confirmedEnglish)?.takeUnless { it.proof.stablePeerGroup }
            ?.takeUnless { it.proof.providerEpisode }
    }

    /** A moving playhead can precede the decoded picture and the accepted release. */
    internal fun canPrepareNextEpisode(playing: Playable, episodeId: String): Boolean =
        type == MediaType.SERIES && liveStation == null && playbackOnline() &&
            partyAcceptedSource(playing) != null && preparationChoice(episodeId) != null

    /** Only a confirmed player tick can open a selected successor. Browsing and ranking remain local. */
    internal fun preloadNextVideo(playing: Playable, episodeId: String, positionMs: Long, durationMs: Long) {
        if (!NextEpisodePreloadPolicy.isTransportRewarmEligible(positionMs, durationMs) ||
            type != MediaType.SERIES || !finalTransportEnabled()) return
        preparedEpisodeSlot.retireExpiringSelection(episodeId, positionMs, durationMs)
        val prepared = preparedEpisodeSlot.peek(episodeId) ?: return
        if (prepared.source.url != prepared.playable.url || prepared.source.isMediaServer ||
            !SourceWarmer.canStageLocally(prepared.source) || !prepared.nextVideo.needsRead()) return
        val epoch = seriesOwner ?: return
        val lifetime = viewModelScope.coroutineContext[Job] ?: return
        val profile = ProfileStore.sharedOrNull()?.preparedPlaybackAccess ?: return
        val revision = DebridKeys.credentialRevision.value
        if (partyAcceptedSource(playing) == null || !admitsPreparedEpisode(prepared, bingePreference())) return
        // The request fence changes when this very episode is installed. Keep checking the original
        // viewer and provider access across that transfer without crossing JNI on every video packet.
        val media = prepared.playable
        val access = automaticAccess() ?: return
        val receipt = if (prepared.completePublication == null || preparationChoice(episodeId)?.proof?.stableDirectGroup == true)
            null else acceptedMount?.confirmedEnglish ?: return
        val job = prepared.nextVideo.start(viewModelScope, playing, positionMs, durationMs,
            com.vortx.android.player.MpvEngineFactory.transportUserAgent, finalTransportEnabled(),
            redirects = acceptedMount?.redirects ?: return,
            canRequest = {
                finalTransportEnabled() && access.acceptsOnline(automaticAccess(), playbackOnline()) &&
                    prepared.preparation.isCurrent() && receipt?.invoke(playing) != false
            }) {
            lifetime.isActive && PlaybackOwnerEpoch.isCurrent(epoch) && isRouteAdmissionCurrent() &&
                ProfileStore.sharedOrNull()?.preparedPlaybackAccess === profile &&
                DebridKeys.credentialRevision.value == revision && media.providerIsCurrent()
        }
        if (job != null) DiagnosticsLog.log("binge", "next video start remainingMs=${durationMs - positionMs}")
    }

    fun hasPreparedNextEpisode(episodeId: String): Boolean =
        preparedEpisodeSlot.peek(episodeId)?.let { admitsPreparedEpisode(it, bingePreference()) } == true

    /** The binge transport proved a prepared hash; only a raw swarm or a row below the floor is refused. */
    private fun admitsPreparedEpisode(prepared: PreparedEpisode, preference: SeriesSourceSticky.Preference?): Boolean {
        val instantOnly = preference?.keepsInstantSource == true
        val selection = preparationChoice(prepared.episodeId) ?: return false
        return playbackOnline() && selection.acceptsPrepared(prepared) &&
            selection.proof.permits(prepared.playable) && !(instantOnly && prepared.playable.isTorrent) &&
            StreamRanking.admitsBingeSource(prepared.source, preference, instantOnly, allowDebridResolution = true)
    }

    /**
     * The prepared next episode exactly as its advance would open it (the same admission and final-URL adoption
     * as [preparedEpisodeResolution]), for the player's prefetch arm. Null until that value is settled for
     * [holdMs] more. The slot keeps the value and its lease: the copy carries no lease and is never played.
     */
    fun preparedNextForPrefetch(episodeId: String, holdMs: Long): Playable? {
        if (!SourceWarmer.canReadMediaBeforePlay) return null
        if (type != MediaType.SERIES) return null
        val peek = preparedEpisodeSlot.peekSettled(episodeId, holdMs) ?: return null
        if (!admitsPreparedEpisode(peek.episode, bingePreference())) return null
        val adopted = PreparedTransportPolicy.adoptedUrl(peek.transport, episodeId, peek.playable.url,
            finalTransportEnabled(), System.nanoTime() / 1_000_000L)
        val resume = nextEpisode()?.takeIf { it.id == episodeId }?.let(::canResumeShownEpisode) == true
        val position = peek.playable.startPositionMs.takeIf { resume && it > 5_000L } ?: 0L
        return peek.playable.copy(startPositionMs = position, watchPartyVideoId = episodeId, transportUrl = adopted,
            transportResolvedAtMs = peek.transport?.resolvedAtMs?.takeIf { adopted != null }, playbackLease = null)
    }

    /// The next-episode preparation attempt this series admits: the longer wanted-add-on bound when the viewer
    /// has a remembered add-on for it, else the plain attempt. Both shells pass it to the preload policy.
    fun nextEpisodePreparationTimeoutMs(): Long = NextEpisodePreloadPolicy.attemptTimeoutMs(
        hasWantedAddon = !bingePreference()?.addon.isNullOrBlank(),
    )

    /** The warm the prepared next episode got when it became ready: the only one a re-warm repeats. */
    internal fun preparedNextRetained(episodeId: String): NextEpisodePreloadPolicy.Retained =
        if (type != MediaType.SERIES) NextEpisodePreloadPolicy.Retained.NONE else preparedEpisodeSlot.retained(episodeId)

    /** Warms the prepared next episode again in place: never a new preparation, a new resolve or a debrid link. */
    suspend fun rewarmPreparedNextEpisode(episodeId: String): Boolean {
        if (!SourceWarmer.canReadMediaBeforePlay) return false
        if (type != MediaType.SERIES || !playbackOnline()) return false
        currentCoroutineContext().ensureActive()
        if (nextEpisode()?.id != episodeId) return false
        return preparedEpisodeSlot.rewarm(episodeId)
    }

    /// Attempt numbering for the wanted-add-on diagnostics line, per prepared target.
    private var warmAttemptTarget: String? = null
    private var warmAttempts = 0

    /** Resolve one isolated native preparation. Unsupported repositories stay on the bounded cold path. */
    suspend fun warmNextEpisode(episodeId: String): Boolean {
        // Preparation searches the general registry. A playlist-specific visit stays on the scoped foreground path.
        if (type != MediaType.SERIES || liveStation != null) return false
        currentCoroutineContext().ensureActive()
        if (!playbackOnline()) return false
        if (hasPreparedNextEpisode(episodeId)) return true
        val detail = (_meta.value as? UiState.Success)?.data ?: return false
        val target = detail.videos.firstOrNull { it.id == episodeId } ?: return false
        val selection = preparationChoice(target.id) ?: return false
        invalidateWarmNextSource()
        val capture = preparationAuthority(episodeId) ?: return false
        val prefs = playbackSourcePreferences()
        if (prefs.isKids != capture.access.kids || !isCurrentWarmNextCapture(capture)) return false
        val ticket = preparedEpisodeSlot.begin(capture)
        val preparation = repo.openSourcePreparation(type, metaId, target,
            advanceInstallation = selection.proof.source.sourceInstallation) ?: return false
        if (preparation.owner != selection.mount.owner) {
            preparation.close()
            return false
        }
        val continuity = lastPlayedSource?.let(StreamRanking::signature)
        val binge = lastPlayedSource?.bingeGroup
        val pin = currentPin()
        val sticky = capture.access.sticky
        val directOnly = capture.access.directOnly
        val displayContext = preparationDisplay(detail, target, prefs, directOnly)
        val unhealthy = ProviderHealth.activeAddons()
        val wanted = sticky?.addon?.takeIf { it.isNotBlank() }
        val attemptTimeoutMs = NextEpisodePreloadPolicy.attemptTimeoutMs(hasWantedAddon = wanted != null)
        val selectionWindowMs = NextEpisodePreloadPolicy.selectionWindowMs(attemptTimeoutMs)
        if (warmAttemptTarget != target.id) { warmAttemptTarget = target.id; warmAttempts = 0 }
        val attempt = ++warmAttempts
        val startedAt = System.nanoTime() / 1_000_000L
        var wantedRows: Int? = null
        fun logWanted(outcome: String) {
            if (wanted == null) return
            // Tokens only: the episode and the remembered add-on never reach the log in the clear.
            DiagnosticsLog.log("binge", "episode sources wanted target=${DiagnosticRedaction.identityToken(target.id)} " +
                "attempt=$attempt addon=${DiagnosticRedaction.identityToken(wanted)} outcome=$outcome " +
                "window=${if (selectionWindowMs > NextEpisodePreloadPolicy.ATTEMPT_TIMEOUT_MS) "extended" else "batch"} " +
                "budgetMs=$selectionWindowMs elapsedMs=${System.nanoTime() / 1_000_000L - startedAt}")
        }
        val instantOnly = sticky?.keepsInstantSource == true
        // The ranked rows behind the pick, tried when the binge transport refuses a lead hash.
        fun rankPreparation(groups: List<StreamGroup>): List<StreamSource> =
            StreamRanking.rankedCandidates(selection.preparedGroups(groups, displayContext),
                continuity = continuity, binge = binge, pin = pin, sticky = sticky,
                providerPenalty = { it in unhealthy }, prefs = prefs, keepInstantSource = true, automaticBinge = true)
                .filter(SourceWarmer::canStageLocally)
        fun best(groups: List<StreamGroup>) = StreamRanking.best(groups,
            continuity = continuity, binge = binge, pin = pin, sticky = sticky,
            providerPenalty = { it in unhealthy }, prefs = prefs,
            keepInstantSource = instantOnly, automaticBinge = true)?.takeIf(SourceWarmer::canStageLocally)
        val prepared = try {
            withBingeTransport(instantOnly) {
                preparedEpisodeSlot.prepare(ticket, target.id, preparation, choose = { groups ->
                    wantedRows = groups.filter { it.addon.equals(wanted, ignoreCase = true) }.sumOf { it.streams.size }
                    best(selection.preparedGroups(groups, displayContext))
                }, timeoutMs = attemptTimeoutMs,
                    selectionTimeoutMs = NextEpisodePreloadPolicy.selectionWindowMs(attemptTimeoutMs),
                    watchedSeriesFor = selection.proof::watchedSeriesFor,
                    advance = PreparedEpisodeSlot.Advance(viewModelScope) { selection.readyForAdvance(it, target, displayContext) },
                    completeChoice = if (!selection.canCheckComplete) null else PreparedEpisodeSlot.CompleteChoice(
                        choose = { groups -> selection.completeCandidates(groups, displayContext, detail, target) },
                        verifiedReply = if (!selection.proof.stableDirectGroup) null else { update ->
                            update.completeEpisodeReply(target, selection.proof.source.sourceInstallation)
                        },
                        accepts = { row, resolved -> resolved.matchesDirectEpisode(row, target, detail, selection.mount.owner) },
                    ),
                    admitResolved = { resolved ->
                        selection.current() && selection.proof.permits(resolved) && (!instantOnly || !resolved.isTorrent)
                    },
                    alternates = { groups -> if (instantOnly) rankPreparation(groups) else emptyList() })
            }
        } catch (cancelled: CancellationException) {
            logWanted("cancelled")
            throw cancelled
        }
        logWanted(wantedRows?.let { if (it > 0) "rows:$it" else "empty" } ?: "timeout")
        if (!prepared || !preparedEpisodeSlot.accepts(ticket)) return false
        recordPreparedPick(target, ticket, prefs.isKids)
        return preparedEpisodeSlot.accepts(ticket)
    }

    /**
     * Remembers the prepared next episode on this device ([PreparedEpisodePickStore]), so Continue Watching's Up
     * next can start this same source. Names the row only, never its resolved link.
     */
    private fun recordPreparedPick(target: Episode, ticket: PreparedEpisodeSlot.Ticket<PreparedEpisodeAuthority>,
                                   rankedForKids: Boolean) {
        val value = preparedEpisodeSlot.peek(target.id) ?: return
        if (value.completePublication != null) return // Decoder evidence belongs only to this live mount.
        val sticky = ticket.capture.access.sticky
        val origin = _selectedEpisodeId.value?.takeIf { it != target.id } ?: return
        // Omission belongs to this streaming visit. It must not change a future Home resume target.
        val videos = (_meta.value as? UiState.Success)?.data?.videos ?: return
        if (automaticSuccessor(videos, origin)?.id != target.id) return
        runCatching {
            PreparedEpisodePickStore(app).record(PreparedEpisodePick(seriesId = id, originVideoId = origin,
                videoId = target.id, season = target.season, episode = target.episode, source = value.source,
                torrent = value.playable.isTorrent, preparedAtMs = System.currentTimeMillis(),
                stickyAddon = sticky?.addon, stickyBingeGroup = sticky?.bingeGroup, stickyResolution = sticky?.resolution,
                watchedClass = sticky?.watchedClass?.storageValue,
                preparedForKids = rankedForKids)) {
                preparedEpisodeSlot.accepts(ticket) && _selectedEpisodeId.value == origin
            }
        }.onFailure { DiagnosticsLog.log("binge", "upNext pick record=none reason=${it.javaClass.simpleName}") }
    }

    fun playNextEpisode() {
        if (_playback.value is Playback.Resolving) return
        clearRandomEpisodePick()
        val next = nextEpisode() ?: return
        val selection = automaticChoiceForAdvance(next.id)
        if (selection == null) {
            showEpisodeSources(next.id)
            return
        }
        // Consume a warm-cached best source for this episode (PLR-8): resolve the pre-ranked source right
        // away and skip the source-assembly "Starting..." wait. Any miss falls through to the cold path
        // below. The fence is (re)begun for the target so play()'s token + episode identity are correct;
        // the reactive assembly still runs to populate the new episode's in-player source list, but playback
        // no longer waits on it.
        pendingAdvanceHint = lastPlayedSource?.let { StreamRanking.signature(it) to it.bingeGroup }
        // Keep the episode browser in step so backing out of the advanced play shows the RIGHT season.
        _selectedSeason.value = next.season
        if (_selectedEpisodeId.value == next.id) {
            // Duplicate countdown delivery must never bypass the episode's owned source selection.
            pendingAdvanceHint = null
            return
        }
        // Auto-advance assigns the target directly so it can carry the continuation hint; retire any
        // in-flight warm publication just as [selectEpisode] does before replacing the visible episode.
        invalidateWarmNextSource()
        _selectedEpisodeId.value = next.id
        pendingAutoPick = true
        startSourceLoad(next.id, advance = selection)
    }

    // ---- Bad-source retry ladder (the trust fix) ----
    //
    // "The file ended" must never mean "the episode was watched": when the player judges the live
    // source BAD (engine error, stall watchdog, or the runtime-mismatch verdict -- a ~10s junk file
    // standing in for a removed episode), the shell calls [retryNextSource] and the ladder tries the
    // NEXT distinct source from the SAME ranked list the visible source rows use, carrying the failed
    // play's continuity/binge hints so the retry stays on the closest release family. After
    // [MAX_SOURCE_ATTEMPTS] distinct sources fail for the same play target, it stops and the shell
    // surfaces manual selection ([manualSourceOptions]) instead: never silently give up, never advance.

    /// Failed playable handles per play target (episode id, or the movie id) for this ViewModel's
    /// lifetime, so a retry never re-picks a source that already failed this session and the ladder's
    /// attempt cap is per EPISODE, not per player instance. Handle = `id.substringBefore('#')`, the
    /// same identity [StreamRanking]'s de-dup and the resolve paths key on.
    private val failedHandlesByTarget = HashMap<String, MutableSet<String>>()

    // SAME-SOURCE RE-RESOLVE TIER (audit 05.1, Apple `retryResumeSameSource`): a stall/error is often the
    // LINK (an expired debrid token, a dead embedded port), not the source itself, and hopping straight to
    // another source costs the viewer quality and continuity. Re-mounting the SAME source once at the play
    // head heals those without leaving it; if the fresh mount wedges again, the hop ladder takes over.
    // The retry stays spent until a replacement has proved it can play.
    private var sameSourceReresolved = false
    private var renewedDeliveryMount: Any? = null

    // A fresh link can reach Ready and still fail in the decoder. The old rows must
    // not be tried again on that mount. A deliberate new pick gets its own identity.
    private fun markRenewedDelivery(playable: Playable) {
        sameSourceReresolved = true
        renewedDeliveryMount = playable.mountIdentity
    }

    // An exact renewal can die before producing its own picture. Use only the
    // alternatives already verified on the previously presented film's publication.
    private fun tryMovieDelivery(
        request: SourceRequestFence.Token, deliveries: EpisodeDeliveries, failed: StreamSource, video: Playable,
        positionMs: Long, floor: Int?, current: () -> Boolean,
    ): Boolean {
        val publication = sourcePublicationBridge.publicationId(request)
        if (!deliveries.owns(request, publication) || request.targetId != null || type != MediaType.MOVIE) return false
        val prefs = playbackSourcePreferences()
        val visible = StreamRanking.applyUserFilters(visiblePlayerGroups(), prefs)
        val row = deliveries.next(failed, publication, visible) {
            continueWatchingSources(it, null, emptyList(), floor, requireRemembered = true).isEmpty()
        }.singleOrNull()?.streams?.singleOrNull() ?: return false
        fun admitted() = current() && sourceRequestFence.currentToken() === request &&
            partySettlement.value === request && playbackSourcePreferences().cacheTag == prefs.cacheTag &&
            StreamRanking.releaseVerdict(row, sourceModel.state.value.releases) != UsenetReleaseMemory.Verdict.DEAD &&
            sourcePublicationBridge.permitsResume(request, publication, visiblePlayerGroups(), row)
        if (!admitted()) return false
        play(row, manualPick = false, startPositionOverrideMs = positionMs, freshPlayback = false,
            bingeQualityFloor = floor, continueWatching = ContinueWatchingStart(null, positionMs),
            directRetry = video, preparedAdmission = ::admitted)
        return true
    }

    /** Before the first frame only an independently identified copy of the same file
     * can reopen. A presented episode can also verify siblings in the one fresh reply.
     * Provider renewals keep their own authority. */
    internal fun retryDirectSource(video: Playable, resumePositionMs: Long): Boolean =
        retryDirectSource(video, resumePositionMs, null)

    private fun retryDirectSource(video: Playable, resumePositionMs: Long, repeat: DirectRepairOrigin?): Boolean {
        val spent = repeat == null && sameSourceReresolved && (renewedDeliveryMount !== video.mountIdentity ||
            sourcePresentation?.mayRenewAgain(video) != true)
        val preparedMovie = if (spent && type == MediaType.MOVIE && renewedDeliveryMount === video.mountIdentity)
            acceptedMount?.deliveries?.takeIf { it.hasAlternates } else null
        if (spent && preparedMovie == null) return false
        if (resumePositionMs < 0 || _playback.value !is Playback.Idle ||
            !titleActionsAllowed || choosingDownloadSource || liveStation != null || seriesMix != null ||
            pendingAutoPick || _manualMovieRowsOnly.value || _serverProgress.value?.pending == true) return false
        val request = sourceRequestFence.currentToken() ?: return false
        val mount = acceptedMount ?: return false
        val failed = sourcePresentation?.failedRow(video) ?: return false
        val detail = (_meta.value as? UiState.Success)?.data ?: return false
        if (mount.source !== failed || mount.playable.mountIdentity !== video.mountIdentity ||
            detail.hasEpisodeChoices || detail.id != id || detail.type != type ||
            video.watchPartyVideoId != (request.targetId ?: id)) return false
        val episode = when (type) {
            MediaType.SERIES -> detail.automaticEpisode(request.targetId) ?: return false
            MediaType.MOVIE -> if (request.targetId != null) return false else null
            else -> return false
        }
        val profile = request.profileId
        val settings = SourceSettingsRevision.revision.value
        val access = automaticAccess() ?: return false
        if (!mount.access.sameOwner(access)) return false
        // A refresh changes the publication. Exhaust its verified opening links before losing them.
        if (preparedMovie == null && mount.deliveries?.hasAlternates == true && sourcePresentation?.progressOwner == null) return false
        val selection = sourceSelection()
        if (repo is NativeCatalogRepository && loadedSelection?.sameViewer(selection) != true) return false
        val relisted = repeat ?: mount.relistedOrigin
        if (relisted != null && (sourcePresentation?.presentedSource() !== failed ||
                !mount.canRelistDirect(access) || !ownsSourceTarget(request) || video.isTorrent ||
                video.providerRenewal != null || video.playbackLease != null || video.headers.isNotEmpty() ||
                video.communityJsTransport)) return false
        val origin = relisted ?: sourcePublicationBridge.repairOrigin(request, failed) { groups ->
            lastStreamStore.directRetryHint(id, type, video, failed, groups, profile)
        } ?: return false
        val hint = origin.hint
        val language = playbackAudioPreference.language
        val desired = if (language == null) video.inheritedAudioIntent
            else playbackAudioPreference.inherited(language, video.inheritedAudioIntent?.requireDecodedMain == true) ?: return false
        val heard = mount.repairVoice()
        val prefs = playbackSourcePreferences()
        val playingAudio = mount.access.playingAudio(access, mount.playable, video.watchPartyVideoId ?: return false, heard, prefs)
        val audio = playingAudio ?: mount.access.reopening(access, video.inheritedAudioIntent, desired, prefs.preferredAudioOnly)
        val decodedLanguage = playbackAudioLanguage(heard)
        val presentedMain = (sourcePresentation?.presentedSource() === failed || relisted != null) &&
            mount.height > 0 && mount.decodedClass > 0 && mount.access.accepts(access) &&
            video.audioUrl == null && video.transportUrl == null && !video.viaStreamingServer &&
            video.inheritedAudioIntent?.role.let { it == null || it == PlaybackAudioIntent.Role.MAIN }
        val movieVoice = decodedLanguage?.takeIf { lang ->
            !prefs.preferredAudioOnly || prefs.audioLanguages.isEmpty() ||
                prefs.audioLanguages.any { playbackAudioLanguage(it) == lang }
        }
        val movie = if (type == MediaType.MOVIE && presentedMain && (decodedLanguage == null || movieVoice != null))
            hint?.presentedMovieHint(failed) else null
        val voice = playingAudio?.language
        val witness = if (episode == null || voice == null && (decodedLanguage != null || !presentedMain) || mount.height <= 0 ||
            video.isTorrent || video.providerRenewal != null || video.playbackLease != null || video.headers.isNotEmpty() ||
            video.communityJsTransport || !failed.canRepeatDirectSelection()) null else
            WatchedRelease.capture(failed, video, mount.height, voice,
                DebridKeys.credentialRevision.value, mount.decodedClass, mount.file)?.takeIf { it.stableDirectGroup }
        // A named episode need not have a byte count or hash. Without the stored file
        // key, require the exact, unique published row and a live playback receipt.
        if (hint == null && witness == null) return false
        val installation = origin.installation
        val floor = listOfNotNull(video.bingeQualityFloor, continuationFloor(), mount.decodedClass.takeIf { it > 0 }).maxOrNull()
        fun stillPlaying() = acceptedMount === mount && mount.owner == repo.continueWatchingOwner() &&
            (witness == null && movie == null || mount.repairVoice() == heard) &&
            moviePartyActive?.invoke() != true && sourceSwitchCommitGate.isValid() &&
            isRouteAdmissionCurrent() && request.targetId == _selectedEpisodeId.value &&
            (_meta.value as? UiState.Success)?.data === detail && access.acceptsOnline(automaticAccess(), playbackOnline()) &&
            sourceSticky.currentProfileId() == profile && ProfileStore.sharedOrNull()?.active?.isKids == prefs.isKids &&
            BadSourceAutoRetrySetting.isEnabled(app)
        fun current() = stillPlaying() && settings == SourceSettingsRevision.revision.value &&
            (repo !is NativeCatalogRepository || selection?.sameSource(sourceSelection()) == true)
        if (!current()) return false
        if (preparedMovie != null) {
            val voice = video.inheritedAudioIntent?.language ?: return false
            if (!mount.access.accepts(access) || heard != null && playbackAudioLanguage(heard) != voice ||
                prefs.preferredAudioOnly && prefs.audioLanguages.isNotEmpty() &&
                prefs.audioLanguages.none { playbackAudioLanguage(it) == voice }) return false
            return tryMovieDelivery(request, preparedMovie, failed, video, resumePositionMs, floor, ::current)
        }
        val originalId = sourcePublicationBridge.publicationId(request)
        val prior = sourcePublicationBridge.currentGroups(request).orEmpty()
        val native = (repo as? NativeCatalogRepository)?.takeIf {
            relisted == null && loadedSelection?.sameSource(selection) == true &&
                originalId != null && partySettlement.value === request && sourcesReady &&
                _serverProgress.value == null && sourceRetry?.isActive != true &&
                it.canRefreshPlaying(originalId, failed)
        }
        if (native == null) {
            val previous = sourcePresentation
            if (repeat != null) startSourceLoad(request.targetId, replacingSelection = request)
            else startSourceLoad(request.targetId, forceRefresh = true)
            restorePresentation(previous)
        }
        val next = sourceRequestFence.currentToken() ?: return false
        if ((next === request) != (native != null) || next.targetId != request.targetId || next.profileId != profile ||
            !current()) return false
        sameSourceReresolved = true
        _playback.value = Playback.Resolving
        val lease = playbackResolveFence.begin(next, ::current)
        val lookup = viewModelScope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            try {
                var retained: StreamSource? = null
                fun stillPresented() = sourcePresentation?.presentedSource() === failed && originalId != null &&
                    native?.canRefreshPlaying(originalId, failed) == true
                if (native != null) {
                    val publication = originalId ?: return@launch
                    val (result, retry) = refreshPlayingListing(failed, ::stillPresented) {
                        native.refreshPlaying(publication, failed) {
                            settings == SourceSettingsRevision.revision.value && playbackOnline()
                        }
                    }
                    retained = retry
                    if (!canPublishPlaybackResolve(lease) || partySettlement.value !== next ||
                        sourcePublicationBridge.publicationId(next) != publication) return@launch
                    if (result != null) {
                        val fresh = keepSourceDecorations(result.groups, prior)
                        sourceModel.setRawGroups(sourcePublicationBridge.accept(next, publication, fresh))
                    }
                }
                // The installation that served this file can finish before a
                // different provider. Its reply still has to cover this exact
                // publication, the viewer, metadata, filters and contributors.
                var early: StreamLoadUpdate? = null
                fun earlier(token: SourceRequestFence.Token, sample: SourceListState): Boolean {
                    if (token !== next || partySettlement.value === next || !sourcesReady ||
                        sample.requestGeneration != next.generation || sample.streamId != next.targetId ||
                        _serverProgress.value != null || !sourceModel.observationSettled(sample) ||
                        !sample.rankedForAudio(lastCtx?.prefs)) return false
                    val reply = sourceSettlement.value.takeIf { it.request === next }?.partial ?: return false
                    if (reply.sourcePublicationId != sourcePublicationBridge.publicationId(next) ||
                        !reply.confirmsRepair(episode, failed, installation, profile)) return false
                    early = reply
                    return true
                }
                val (_, assembled) = awaitRememberedPublication(next, sourceSettlement, partySettlement,
                    { it === next && canPublishPlaybackResolve(lease) }, earlyPublication = sourceModel.state,
                    mayStartEarly = ::earlier, mayUseAvailable = ::earlier, waitForWatched = relisted != null,
                    contributorChanges = kotlinx.coroutines.flow.combine(torbox.settlement, singularity.settlement,
                        communityJs.settled, communityJs.epoch) { _, _, _, _ -> Unit }) { token ->
                    sourceModel.awaitSettledTarget(token.generation, token.targetId, EPISODE_SWITCH_ASSEMBLY_DEADLINE_MS)
                } ?: return@launch
                if (!canPublishPlaybackResolve(lease) || !sourcesReady || !sourceModel.observationSettled(assembled) ||
                    !assembled.rankedForAudio(lastCtx?.prefs) || _manualMovieRowsOnly.value ||
                    _serverProgress.value?.pending == true) return@launch
                val raw = sourcePublicationBridge.currentGroups(next) ?: return@launch
                val listed = sourcePublicationBridge.visibleGroups(next, assembled.groups)
                val original = sourceModel.observationGuard(assembled)
                val publication = sourcePublicationBridge.publicationId(next)
                val installed = raw.singleOrNull { LastStreamStore.installationKey(it, profile) == installation }
                    ?: return@launch
                // The raw row can be absent from the panel only because of
                // its corrected language line. Keep every other display filter.
                val visible = if (witness != null && voice != null && prefs.preferredAudioOnly &&
                    sourcePresentation?.presentedSource() === failed) {
                    val ctx = lastCtx ?: return@launch
                    val peers = SourceListModel.displayGroups(listOf(installed),
                        ctx.copy(prefs = prefs.copy(preferredAudioOnly = false))).singleOrNull()?.streams.orEmpty()
                    val shown = listed.firstOrNull { it.base == installed.base }?.streams.orEmpty().toSet()
                    val restored = peers.filter { it !in shown && witness.repeatsHeardFile(it, voice, prefs) }
                    if (restored.isEmpty()) listed else listed.filterNot { it.base == installed.base } +
                        installed.copy(streams = shown.toList() + restored)
                } else listed
                val exact = hint?.let { renewedDirectSource(it, failed, profile, visible, raw) }
                val now = System.nanoTime() / 1_000_000L
                fun published(row: StreamSource) = partySettlement.value === next || early?.let { reply ->
                    sourceSettlement.value.request === next && sourceSettlement.value.partial === reply &&
                        reply.sourcePublicationId == publication && reply.confirmsContinueReply(episode, row)
                } == true
                fun permitted(row: StreamSource) = row in installed.streams && row.currentContinueLink() && published(row) &&
                    sourcePublicationBridge.permitsResume(next, publication, visible, row, hint.takeIf { row === exact })
                fun blocked(row: StreamSource) = !permitted(row) ||
                    StreamRanking.releaseVerdict(row, assembled.releases) == UsenetReleaseMemory.Verdict.DEAD ||
                    continueWatchingSources(row, null, emptyList(), floor, episode, requireRemembered = true).isEmpty()
                // Only the same file can carry a label contradicted by the playing track.
                val renewed = exact?.takeIf { row -> !blocked(row) && (episode == null || !prefs.preferredAudioOnly ||
                    playingAudio?.requireDecodedMain == true ||
                    WatchedRelease.upNextAudioRank(row, null, episode, prefs) != null) }
                val copies = if (episode == null || witness == null) emptyList() else
                    witness.playingCopies(raw, visible, detail, episode, prefs, voice) { row ->
                        failedRows.contains(episode.id, row, now) || blocked(row)
                    }
                val films = if (movie == null || partySettlement.value !== next) emptyList()
                    else movie.movieAlternates(failed, raw, visible, installed, movieVoice, detail.name, prefs, ::blocked)
                val repeat = retained?.takeUnless(::blocked)
                val choices = (listOfNotNull(renewed, repeat) + copies + films)
                    .distinctBy { it.url }.take(BingeCandidates.LIMIT)
                val row = choices.firstOrNull() ?: return@launch
                fun admitted() = current() && original() && (repeat == null || stillPresented()) && choices.all(::permitted)
                if (!admitted() || !canPublishPlaybackResolve(lease)) return@launch
                playbackResolveFence.finish(lease)
                playbackResolveJob = null
                _playback.value = Playback.Idle
                play(row, manualPick = false, startPositionOverrideMs = resumePositionMs, freshPlayback = false,
                    bingeQualityFloor = floor, continueWatching = ContinueWatchingStart(episode, resumePositionMs),
                    fallbacks = choices.drop(1),
                    directRetry = video.copy(inheritedAudioIntent = if (films.isEmpty() || movieVoice == null) audio else
                        PlaybackAudioIntent(movieVoice, PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true),
                        bingeMeasuredHeight = mount.height.takeIf { it > 0 }),
                    preparedAdmission = ::admitted)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                DiagnosticsLog.log("playback", "Could not verify refreshed source")
            } finally {
                // Resolving suppressed the ordinary settings collector. Only this still-owned
                // repair may follow one same-viewer change, never Back or another action.
                val retry = currentCoroutineContext()[Job]?.isActive == true && playbackResolveFence.ownsAttempt(lease) &&
                    ownsSourceTarget(next) && stillPlaying() && failed.canRepeatDirectSelection() &&
                    mayRelistPlayingFile(selection, sourceSelection(), settings != SourceSettingsRevision.revision.value,
                        repeat != null, sourcePresentation?.presentedSource() === failed)
                retireRejectedPlaybackResolve(lease)
                if (retry) retryDirectSource(video, resumePositionMs, origin)
            }
        }
        playbackResolveJob = lookup
        lookup.start()
        return true
    }

    /// Record the just-failed play (the last source this ViewModel resolved) against the current play
    /// target and start the next-ranked source, WITHOUT bouncing the viewer out of the player: the
    /// resolve posts through [playback] exactly like a manual play and the shell swaps the player's
    /// [Playable] on Ready. Returns false when the ladder is exhausted ([MAX_SOURCE_ATTEMPTS] distinct
    /// sources failed) or no untried candidate exists, in which case the caller must surface MANUAL
    /// selection. (The hive-mind failure-report hook (#80) would attach here: target id + failed
    /// handle + attempt count are all in scope. Not built in this change.)
    /**
     * ONE re-mount of the CURRENT source at [resumePositionMs] (audit 05.1), mirroring Apple's
     * `retryResumeSameSource`: heals link-shaped failures (expired debrid token, moved embedded port)
     * without burning hop budget or downgrading quality. Deliberately does NOT touch
     * [failedHandlesByTarget] or ProviderHealth -- this tier does not claim the source failed -- and
     * returns false once spent so the caller falls through to [retryNextSource] immediately.
     */
    fun retrySameSource(resumePositionMs: Long? = null): Boolean {
        if (sameSourceReresolved || _playback.value is Playback.Resolving) return false
        val selection = automaticChoice(_selectedEpisodeId.value ?: id, exactRetry = true) ?: return false
        val source = selection.proof.source
        if (selection.deliveries?.hasAlternates == true) return false
        if (!selection.accepts(source)) return false
        val providerRetry = if (source.isTorrent || source.isUsenet) selection.mount.playable.providerRenewal ?: return false else null
        sameSourceReresolved = true
        playAutomatically(source, resumePositionMs, preserveAudioIntent = true,
            providerRetry = providerRetry, bingeQualityFloor = selection.retryFloor(), automaticChoice = selection)
        return true
    }

    /**
     * The decoded-size floor a retry inherits: only a playback that was itself an in-player binge continuation
     * passes its floor on. A failed Watch Now, Up Next from Home or Random Episode start retries unjudged.
     */
    private fun continuationFloor(): Int? = bingeAnchor
        ?.takeIf { it.continuation && it.token.profile == sourceSticky.currentProfileId() }
        ?.choice?.resolution

    fun retryNextSource(resumePositionMs: Long? = null): Boolean {
        if (_playback.value is Playback.Resolving) return false
        val renewed = renewedDeliveryMount != null && renewedDeliveryMount === acceptedMount?.playable?.mountIdentity
        if (renewed && acceptedMount?.deliveries?.hasAlternates != true) return false
        val targetId = _selectedEpisodeId.value ?: id
        val selection = automaticChoice(targetId, retryOpening = true) ?: return false
        if (selection.proof.target != targetId || renewed && selection.deliveries == null) return false
        val failedSource = selection.proof.source
        failedRows.record(targetId, failedSource, System.nanoTime() / 1_000_000L)
        val failed = failedHandlesByTarget.getOrPut(targetId) { mutableSetOf() }
        if (selection.deliveries == null && (!failed.add(handleOf(failedSource)) || failed.size >= MAX_SOURCE_ATTEMPTS)) return false
        if (selection.proof.providerEpisode) {
            val copy = selection.providerReplacement() ?: return false
            playAutomatically(copy, resumePositionMs, preserveAudioIntent = true,
                bingeQualityFloor = selection.qualityFloor(continuationFloor()), automaticChoice = selection)
            return true
        }
        val groups = selection.eligible(visiblePlayerGroups())
        val ranked = StreamRanking.rankedCandidates(
            groups,
            continuity = StreamRanking.signature(failedSource),
            binge = failedSource.bingeGroup,
            pin = currentPin(),
            sticky = bingePreference(),
            prefs = playbackSourcePreferences(),
            keepInstantSource = keepsInstantSource(),
            automaticBinge = type == MediaType.SERIES,
        )
        val next = ranked.singleOrNull { selection.deliveries != null || handleOf(it) !in failed } ?: return false
        playAutomatically(next, resumePositionMs, preserveAudioIntent = true,
            bingeQualityFloor = selection.retryFloor(), automaticChoice = selection)
        return true
    }

    /// Keep one owner-checked publication for both projections. Automatic replacement retains
    /// its ranked inputs. Opening Sources uses the provider sequence and the current audio hint.
    fun playerSourceOptions(limit: Int = PLAYER_SOURCE_LIMIT): PlayerSourceMenu =
        rankedSourceOptions(limit, prepareNext = limit == PLAYER_SOURCE_LIMIT)

    /** Episodes offered inside the player: only the playing target's current season, in episode order. */
    fun playerEpisodeOptions(): List<Episode> {
        if (type != MediaType.SERIES) return emptyList()
        val detail = (_meta.value as? UiState.Success)?.data ?: return emptyList()
        val current = detail.videos.firstOrNull { it.id == _selectedEpisodeId.value } ?: return emptyList()
        return detail.videos
            .asSequence()
            .filter { it.season == current.season }
            .sortedWith(compareBy<Episode> { it.episode }.thenBy { it.id })
            .toList()
    }

    fun playerQualityOptions(): Lazy<List<Pair<String, StreamSource>>>? =
        sourcePublicationBridge.playerQualityOptions(
            sourceRequestFence.currentToken(),
            sourceModel.state.value,
            (_streams.value as? UiState.Success)?.data,
            lastCtx?.prefs,
        )

    /** The exact source whose resolved [Playable] is currently mounted in the player. */
    fun currentPlayerSource(): StreamSource? = lastPlayedSource

    fun manualSourceOptions(limit: Int = MANUAL_PICK_LIMIT): List<StreamSource> =
        rankedSourceOptions(limit).manual(null)

    private fun rankedSourceOptions(limit: Int, prepareNext: Boolean = false): PlayerSourceMenu {
        val request = sourceRequestFence.currentToken()
        val groups = sourcePublicationBridge.visibleGroups(request,
            (_streams.value as? UiState.Success)?.data ?: return PlayerSourceMenu.Empty)
        val prefs = lastCtx?.prefs
        fun menu(ranked: List<StreamSource>) = PlayerSourceMenu(ranked, groups, prefs ?: StreamRanking.reading(), limit, sourceObservations)
        val sticky = if (titleActionsAllowed && type == MediaType.SERIES) sourceSticky.preference(id) else null
        val pin = currentPin()
        if (prepareNext && request != null && prefs != null) {
            val input = PlayerSourceOrder.Input(request.generation, limit, prefs, pin, sticky, ProviderHealth.activeAddons())
            sourceModel.playerOrder.lookup(input, groups)?.let { return menu(it) }
        }
        val ranked = if (prefs != null) {
            StreamRanking.rankedCandidates(
                groups,
                continuity = null,
                pin = pin,
                sticky = sticky,
                providerPenalty = { addon -> ProviderHealth.penaltyActive(addon) },
                prefs = prefs,
            )
        } else {
            StreamRanking.rankedCandidates(
                groups,
                continuity = null,
                pin = pin,
                sticky = sticky,
                providerPenalty = { addon -> ProviderHealth.penaltyActive(addon) },
            )
        }
        return menu(ranked.take(limit))
    }

    /// The playable-handle identity used by the failed-source ledger: the id up to the first '#'
    /// (mirrors [StreamRanking]'s private handleOf and the resolve/dedup convention documented on
    /// [CACHED_ID_SUFFIX]).
    private fun handleOf(source: StreamSource): String = source.id.substringBefore('#')

    // ---- resume targeting ----

    /// The hero Watch/Resume target for a series -- the in-progress episode (a saved position, not yet
    /// watched) if one exists, else the first unwatched episode, else the first episode. Ported from
    /// `SourcesTV/DetailView.swift`'s `seriesPrimaryEpisode`. Returns null for a movie or before meta
    /// has loaded. The `Boolean` is true for a genuine RESUME (append the saved timecode / label
    /// "Resume"), false for a fresh "Play".
    fun primaryEpisode(): Pair<Episode, Boolean>? {
        val detail = (_meta.value as? UiState.Success)?.data ?: return null
        return primaryEpisodeOf(detail)
    }

    private fun primaryEpisodeOf(detail: MetaDetail): Pair<Episode, Boolean>? = detailPrimaryEpisode(detail)

    // ---- watched-state + library mutations ----
    //
    // Every mutation swaps [_meta] with the engine's freshly re-pulled [MetaDetail]
    // (see [CatalogRepository]'s watched-state doc comment) so ticks/progress/the library chip update live; a
    // failure is surfaced via [mutationError] instead of clobbering the loaded page with [UiState.Error].

    internal fun canReviewDownloads(shown: MetaDetail): Boolean =
        !choosingDownloadSource && seriesMix == null && canReviewAdvisories(shown) &&
            (type == MediaType.MOVIE || type == MediaType.SERIES && id == shown.id) &&
            viewModelScope.coroutineContext[Job]?.isActive == true

    /** Only the current, already displayed source list. The planner never initiates a lookup. */
    internal fun tripRows(shown: MetaDetail, selected: String?, groups: UiState<List<StreamGroup>>): List<StreamSource> {
        val request = sourceRequestFence.currentToken() ?: return emptyList()
        if (!canReviewDownloads(shown) || selected != _selectedEpisodeId.value || groups !== _streams.value ||
            request.targetId != selected || !sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) return emptyList()
        return visiblePlayerGroups().flatMap { it.streams }.filter {
            !it.nativePlaybackToken.isNullOrBlank() && it.sourceInstallation != null
        }
    }

    internal fun tripInstallation(source: StreamSource): String? =
        visiblePlayerGroups().singleOrNull { group -> group.streams.any { it === source } }
            ?.takeIf { it.base.isNotBlank() }?.sourceInstanceId

    internal fun canReviewAdvisories(shown: MetaDetail): Boolean =
        shown.type == type && shown.id == metaId && !shown.hasEpisodeChoices && liveStation == null &&
            seriesViewer != null && seriesAccess() === seriesViewer && isRouteAdmissionCurrent() &&
            (_meta.value as? UiState.Success)?.data === shown &&
            playback.value !is Playback.Resolving && playback.value !is Playback.Ready

    internal fun canReadTraktComments(shown: MetaDetail, selected: String?): Boolean {
        val current = (_meta.value as? UiState.Success)?.data ?: return false
        return !choosingDownloadSource && liveStation == null && shown.type == type && shown.id == metaId &&
            current.type == type && current.id == metaId && current.videos === shown.videos &&
            current.hasEpisodeChoices == shown.hasEpisodeChoices && selected == selectedEpisodeId.value &&
            seriesViewer != null && seriesAccess() === seriesViewer && isRouteAdmissionCurrent() &&
            playback.value !is Playback.Resolving && playback.value !is Playback.Ready
    }

    // Use the effective series ID carried by PlaybackContext, including a recovered metadata ID.
    internal fun canReviewSeriesSubtitles(shown: MetaDetail): Boolean =
        titleActionsAllowed && shown.type == MediaType.SERIES && shown.id == metaId && !shown.hasEpisodeChoices &&
            seriesViewer != null && seriesAccess() === seriesViewer && isRouteAdmissionCurrent() &&
            (_meta.value as? UiState.Success)?.data === shown &&
            playback.value !is Playback.Resolving && playback.value !is Playback.Ready

    internal fun canMarkThrough(shown: MetaDetail, viewer: Any?): Boolean {
        val profiles = ProfileStore.sharedOrNull() ?: return false
        return viewer != null && profiles.preparedPlaybackAccess === viewer && profiles.active?.isKids == false &&
            liveStation == null && !choosingDownloadSource && repo is NativeCatalogRepository && type == MediaType.SERIES &&
            shown.type == type && shown.id == metaId && !shown.hasEpisodeChoices && shown.videos.size in 1..10_000 &&
            seriesViewer != null && seriesAccess() === seriesViewer && isRouteAdmissionCurrent() &&
            (_meta.value as? UiState.Success)?.data === shown &&
            playback.value !is Playback.Resolving && playback.value !is Playback.Ready
    }

    internal suspend fun inspectTvSeries(shown: MetaDetail, through: Episode? = null): TvSeriesPlan? {
        if (!titleActionsAllowed) return null
        val native = repo as? NativeCatalogRepository ?: return null
        val roster = ProfileStore.sharedOrNull()?.pickerRoster?.value ?: return null
        if (seriesViewer == null || seriesAccess() !== seriesViewer || !isRouteAdmissionCurrent() ||
            (_meta.value as? UiState.Success)?.data !== shown) return null
        return native.inspectTvSeries(shown, roster.mount, roster.activeID, through) {
            seriesAccess() === seriesViewer
        }.getOrNull()?.takeIf { seriesAccess() === seriesViewer && isRouteAdmissionCurrent() }
    }

    internal suspend fun applyTvSeries(
        shown: MetaDetail,
        plan: TvSeriesPlan,
        prefixCurrent: (() -> Boolean)? = null,
    ): TvSeriesPlan? {
        if (!titleActionsAllowed) return null
        // A scoped confirmation can never be exchanged for an ordinary whole-series action.
        fun authorized() = if (plan.prefix != null) prefixCurrent?.invoke() == true else prefixCurrent == null
        if (!authorized()) return null
        val native = repo as? NativeCatalogRepository ?: return null
        if (seriesViewer == null || plan.title != shown.id || plan.owner.profileID != sourceSticky.currentProfileId()) return null
        val lease = detailMutationFence.begin(shown, plan.owner.profileID)
        return detailMutationMutex.withLock {
            if (!authorized() || !isCurrentMutationLease(lease) || !isRouteAdmissionCurrent() || seriesAccess() !== seriesViewer ||
                (_meta.value as? UiState.Success)?.data !== shown) return@withLock null
            val (fresh, inverse) = native.applyTvSeries(plan) {
                authorized() && seriesAccess() === seriesViewer && (_meta.value as? UiState.Success)?.data === shown
            }.getOrNull() ?: return@withLock null
            if (seriesAccess() !== seriesViewer || !isCurrentMutationLease(lease) || !isRouteAdmissionCurrent()) return@withLock null
            applyMutation(Result.success(fresh))
            inverse
        }
    }

    /// Mark the whole title (movie, or every episode of a series) watched/unwatched.
    ///
    /// ROOT CAUSE of the device-round "first invocation did nothing" bug: the engine's aggregate
    /// `MarkAsWatched(bool)` action (see `LibraryItem::mark_as_watched` in the vendored stremio-core
    /// crate, `types/library/library_item.rs`) only flips `timesWatched`/`lastWatched` on the library
    /// item -- it NEVER touches the per-video `WatchedBitField` a series' episode ticks
    /// ([MetaDetail.watchedVideoIds]) are derived from. That bitfield is written ONLY by
    /// `MarkVideoAsWatched`/`MarkSeasonAsWatched`. So dispatching `MarkAsWatched(true)` on a series
    /// silently updated the (invisible) aggregate flag while every episode tick stayed exactly as it
    /// was -- indistinguishable from "did nothing" to the user watching the episode list. Unwatching
    /// already iterated per-video (see the loop below) for the same reason Apple's `CoreBridge.markWatched`
    /// documents, so only the `true` branch was affected.
    ///
    /// The repository performs the series episode loop under its one native MetaDetails transaction, so
    /// a second detail action cannot interleave a partially-completed whole-series change.
    fun setWatched(isWatched: Boolean) {
        val current = (_meta.value as? UiState.Success)?.data ?: return
        launchDetailMutation(current) { target -> repo.setWatched(target.type, target.id, isWatched) }
    }

    /// Mark every episode of [season] watched/unwatched.
    fun setSeasonWatched(season: Int, isWatched: Boolean) {
        val current = (_meta.value as? UiState.Success)?.data ?: return
        launchDetailMutation(current) { target -> repo.setSeasonWatched(target.type, target.id, season, isWatched) }
    }

    /// Mark one episode watched/unwatched (the per-episode long-press menu / checkmark toggle).
    fun setVideoWatched(episode: Episode, isWatched: Boolean) {
        val current = (_meta.value as? UiState.Success)?.data ?: return
        launchDetailMutation(current) { target ->
            repo.setVideoWatched(
                type = target.type,
                id = target.id,
                videoId = episode.id,
                season = episode.season.takeIf { it > 0 },
                episode = episode.episode.takeIf { it > 0 },
                isWatched = isWatched,
            )
        }
    }

    /// Toggle the open title's Add-to-Library state, reading the current state off the just-loaded
    /// [MetaDetail.libraryItem] so the chip always reflects the engine's own truth.
    internal fun toggleLibrary(shown: MetaDetail, choice: com.vortx.android.integrations.TrackerLibraryChoice?) {
        fun current() = (_meta.value as? UiState.Success)?.data === shown && choice?.current?.invoke() != false
        if (!current()) return
        val remove = shown.libraryItem?.savedToLibrary == true
        launchDetailMutation(shown) { target ->
            if (!current() || target.type != shown.type || target.id != shown.id)
                return@launchDetailMutation Result.failure(IllegalStateException("Library item changed"))
            com.vortx.android.integrations.TrackerLibraryChoice.run(choice) {
                if (remove) repo.removeFromLibrary(target.type, target.id)
                else repo.saveToLibrary(target.type, target.id, shown.name, shown.poster)
            }
        }
    }

    /** Watchlist remains separate from engine library; capture authority before enqueueing work. */
    fun toggleWatchlist() {
        if (!titleActionsAllowed) return
        val current = (_meta.value as? UiState.Success)?.data ?: return
        val intent = try {
            watchlistStore.captureToggle(MetaItem(id = current.id, type = current.type, name = current.name, poster = current.poster))
        } catch (_: Exception) {
            _mutationError.value = "Could not update Watchlist. Try again."
            return
        }
        viewModelScope.launch {
            try {
                watchlistStore.toggle(intent)
            } catch (error: Exception) {
                if (error is CancellationException) throw error
                _mutationError.value = "Could not update Watchlist. Try again."
            }
        }
    }

    private fun launchDetailMutation(
        current: MetaDetail,
        action: suspend (DetailMutationFence.Lease) -> Result<MetaDetail>,
    ) {
        if (!titleActionsAllowed) return
        val lease = detailMutationFence.begin(current, sourceSticky.currentProfileId())
        viewModelScope.launch {
            val result = detailMutationMutex.withLock {
                if (!isCurrentMutationLease(lease)) return@withLock null
                action(lease)
            } ?: return@launch
            if (!isCurrentMutationLease(lease)) return@launch
            applyMutation(result)
        }
    }

    private fun isCurrentMutationLease(lease: DetailMutationFence.Lease): Boolean =
        detailMutationFence.canPublish(
            lease,
            sourceSticky.currentProfileId(),
            (_meta.value as? UiState.Success)?.data,
        )

    private fun applyMutation(result: Result<MetaDetail>) {
        result.fold(
            onSuccess = { fresh ->
                val shown = (_meta.value as? UiState.Success)?.data
                _meta.value = UiState.Success(shown?.refreshingLibrary(fresh) ?: fresh)
            },
            onFailure = { _mutationError.value = it.message ?: "Couldn't save that change." },
        )
    }

    /// Tear down the assembly pipeline + contributor lanes when the screen goes away. [SourceListModel.close]
    /// stops the coalescer (it runs on [viewModelScope], which is cancelled anyway, but the contributors own
    /// their OWN scopes and must be closed explicitly to cancel any in-flight TorBox / Singularity fetch).
    override fun onCleared() {
        continueMount.clear()
        sourcePresentation = null
        dismissServerDownload()
        abandonPlaybackResolve()
        _playback.discardUntransferredReady()
        clearRandomEpisodePick()
        sourceSwitchCommitGate.invalidate()
        invalidateWarmNextSource()
        super.onCleared()
        sourceModel.close()
        torbox.close()
        singularity.close()
        communityJs.close()
    }

    private companion object {
        const val OWNER_CHANGED_MESSAGE = "The active VortX account changed. Try again."

        /// Meta watchdog: how long the initial (and recovered) meta load may run before it is treated as
        /// stalled and the recovery / placeholder / terminal ladder takes over, so a hung add-on can never
        /// leave the detail page on a permanent skeleton. Mirrors Apple `metaWatchdogSeconds` (12s).
        const val META_WATCHDOG_MS = 12_000L

        /** Bounded one-shot external-id mapping after an unresolved non-IMDb meta request. */
        const val META_RECOVERY_LOOKUP_TIMEOUT_MS = 6_000L

        /// How many DISTINCT sources the bad-source ladder may burn per play target before it stops
        /// auto-retrying and the shell surfaces manual selection ("after 3 failures, ask").
        const val MAX_SOURCE_ATTEMPTS = 3

        /// Manual-pick overlay cap: enough to always include every realistic quality tier without
        /// rendering a thousand-row list inside the player.
        const val MANUAL_PICK_LIMIT = 30

        /** Maximum ranked alternates kept in the eager in-player source sheet. */
        const val PLAYER_SOURCE_LIMIT = 60

        /** Contributor settlement budget for an accepted Up Next action. Always bounded. */
        const val AUTO_NEXT_ASSEMBLY_DEADLINE_MS = 4_000L

        /** Same bounded unified-source settlement used by an explicit in-player episode pick. */
        const val EPISODE_SWITCH_ASSEMBLY_DEADLINE_MS = 20_000L

        /** Maximum wait for the target episode's first non-empty add-on source wave. */
        const val EPISODE_SWITCH_SOURCE_DEADLINE_MS = 20_000L

        /// The text marker folded into an account-cached source's description so the text-based [StreamRanking]
        /// lights the cache badge + applies the +cache bonus (it looks for a bolt / "cached").
        const val CACHED_MARKER = "⚡ Cached"

        /// A cache-busting suffix appended to a decorated source's id (the score/quality caches key on the id).
        /// It carries no '#', so `id.substringBefore('#')` -- the handle the resolve + dedup paths read -- is
        /// unchanged.
        const val CACHED_ID_SUFFIX = LastStreamStore.CACHED_ID_SUFFIX
    }
}

/**
 * Immutable ownership for one assembled detail-source selection.  The source model does not know about
 * Compose's transient audio picker, so the ViewModel carries the picker choice through the same monotonic
 * request generation as an episode change.  A late assembly can therefore never publish into a newer
 * language selection, even when the title and episode are unchanged.
 */
internal data class DetailSourceSelectionRevision(
    val requestGeneration: Long,
    val audioLanguage: String?,
)

internal fun acceptsDetailSourceSelection(
    captured: DetailSourceSelectionRevision,
    current: DetailSourceSelectionRevision,
): Boolean = captured == current

/**
 * A detail relation may be represented by a TMDB/TVDB/Kitsu id, but only the two media types understood by
 * the TMDB bridge may be converted to IMDb.  Live/custom/anime-like types stay opaque until their own route
 * understands them; treating every unknown type as a movie silently opens the wrong title.
 */
internal fun canResolveRelatedDetail(type: MediaType): Boolean =
    type == MediaType.MOVIE || type == MediaType.SERIES

internal class DetailNavigationFence {
    private var generation = 0L

    @Synchronized
    fun begin(): Long = ++generation

    @Synchronized
    fun accepts(capturedGeneration: Long): Boolean = capturedGeneration == generation

    /** Invalidate work that outlives the detail surface (for example a blocking TMDB response). */
    @Synchronized
    fun invalidate() {
        generation++
    }
}

internal suspend fun resolveRelatedDetailTitle(item: MetaItem): MetaItem {
    if (item.id.startsWith("tt") || !canResolveRelatedDetail(item.type)) return item
    val resolved = boundedDetailRecoveryLookup(timeoutMs = 6_000L) {
        TMDBPersonClient.imdbId(item.id, item.type)
    }
    return if (resolved.isNullOrBlank() || !resolved.startsWith("tt")) item else item.copy(id = resolved)
}

/**
 * Detail's target policy intentionally ignores season-zero specials whenever a title has actual episodes.
 * Specials remain available in the episode browser and explicit saved resumes; they cannot hijack a fresh
 * or next target ahead of the first real episode.
 */
internal fun detailEpisodeTargetOrder(videos: List<Episode>): List<Episode> {
    val ordered = videos.sortedWith(compareBy({ it.season }, { it.episode }, { it.id }))
    val actualEpisodes = ordered.filter { it.season > 0 }
    return actualEpisodes.ifEmpty { ordered }
}

/** Explicit saved progress can resume a special; only fresh/next selection skips season zero. */
internal fun detailPrimaryEpisode(detail: MetaDetail, nowMs: Long = System.currentTimeMillis()): Pair<Episode, Boolean>? {
    if (detail.videos.isEmpty()) return null
    val sorted = detailEpisodeTargetOrder(detail.videos)
    val lib = detail.libraryItem
    if (lib != null && lib.timeOffsetMs > 0 && lib.videoId != null) {
        val resumeVideo = detail.videos.firstOrNull { it.id == lib.videoId }
        if (resumeVideo != null && resumeVideo.id !in detail.watchedVideoIds) return resumeVideo to true
    }
    val next = sorted.firstOrNull { it.id !in detail.watchedVideoIds || !it.mayAutoAdvance(nowMs) }
    val target = next ?: sorted.first()
    return if (target.mayAutoAdvance(nowMs)) target to false else null
}

/**
 * Resolves a route-provided episode only against the metadata for the title currently open.
 * An explicit user-selected episode always wins, while a stale or malformed remote hint deliberately returns null
 * so the existing primary-episode policy remains the fallback.
 */
internal fun detailPreferredEpisodeForAdmission(hint: PreferredEpisode?, admission: com.vortx.android.home.ContinueWatchingAdmission?): PreferredEpisode? =
    hint.takeIf { admission?.isCurrent() != false }

internal fun detailEpisodeTargetForRoute(
    videos: List<Episode>,
    preferredEpisode: PreferredEpisode?,
    manualEpisodeId: String?,
    watchedVideoIds: Set<String> = emptySet(),
    nowMs: Long = System.currentTimeMillis(),
): Episode? {
    manualEpisodeId?.let { selectedId ->
        videos.firstOrNull { it.id == selectedId }?.let { return it }
    }
    val hint = preferredEpisode
        ?.takeIf { it.season >= 0 && it.episode > 0 }
        ?: return null
    val hinted = videos.firstOrNull { candidate ->
        candidate.season == hint.season &&
            candidate.episode == hint.episode &&
            (hint.videoIdentity == null || candidate.id == hint.videoIdentity)
    } ?: return null
    if (!hint.upNext || hinted.id !in watchedVideoIds) return hinted
    // Up next (twin of Apple DetailEpisodeTargetPolicy): the next unwatched episode after the finished one,
    // never back to earlier specials; the last episode stays put.
    val ordered = videos.sortedWith(compareBy<Episode>({ it.season }, { it.episode }))
    return ordered.asSequence().drop(ordered.indexOf(hinted) + 1).takeWhile { it.mayAutoAdvance(nowMs) }
        .firstOrNull { it.id !in watchedVideoIds } ?: hinted
}

/**
 * Audio choices advertised by the sources currently on screen.  The traversal deliberately preserves the
 * assembled group/stream order (which is the app's add-on order in add-on-order mode) and only exposes a
 * language after at least one actual source advertises it.  The saved settings list supplies labels, never
 * the option set, so a source picker cannot offer a checked-but-unavailable language.
 */
internal fun detailAudioLanguageOptions(groups: List<StreamGroup>): List<Pair<String, String>> {
    val labels = TrackPreferences.commonLanguages.toMap()
    val codes = LinkedHashSet<String>()
    groups.forEach { group ->
        group.streams.forEach { source ->
            val text = listOfNotNull(source.title, source.description, source.quality).joinToString(" ")
            val lowered = text.lowercase()
            StreamRanking.languageCodesAdvertised(text)
                .filterNot { code ->
                    // These ranker tokens describe burned-in subtitles, not the audio track.  Keep them out
                    // of the picker so a "Korean subs" source cannot masquerade as a Korean dub option.
                    (code == "ko" && lowered.contains("korsub")) ||
                        (code == "fr" && lowered.contains("vostfr")) ||
                        (code == "pt" && lowered.contains("legendado"))
                }
                .forEach { code -> codes += code }
        }
    }
    return codes.map { code -> code to (labels[code] ?: code.uppercase()) }
}

/// Playback request state for the detail page. Resolving covers the engine round-trip (streaming
/// server hand-off / debrid unlock) so the UI shows progress rather than freezing.
sealed interface Playback {
    data object Idle : Playback
    data object Resolving : Playback
    data class Ready(val playable: Playable, val admission: () -> Boolean = { true }) : Playback {
        internal var repeatSelection: (() -> Boolean)? = null
        internal fun refreshIfExpired(displayed: Playback): Boolean {
            if (displayed !== this || !playable.providerIsCurrent() || playable.selectionIsCurrent() ||
                !runCatching(admission).getOrDefault(false)) return false
            val next = repeatSelection ?: return false
            repeatSelection = null
            return next()
        }

        fun isAdmitted(): Boolean = playable.providerIsCurrent() && playable.selectionIsCurrent() &&
            runCatching(admission).getOrDefault(false)
    }
    data class Failed(
        val message: String,
        val retryServerVersion: Boolean = false,
        internal val trailerOffer: ManualTrailerOffer? = null,
    ) : Playback {
        internal constructor(cause: Throwable) : this(cause.message ?: "Could not start this source.",
            cause is com.vortx.android.engine.ServerPositionUnavailable)
    }
}

private fun <T> Result<T>.toUiState(): UiState<T> = fold(
    onSuccess = { UiState.Success(it) },
    onFailure = { UiState.Error(it.message ?: "Something went wrong loading your add-ons.") },
)
