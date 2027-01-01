package com.vortx.android.downloads

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import com.vortx.android.VortXApplication
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.home.currentContinueWatchingPosition
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.cwItemIsFinished
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

/** Exact local download and revocable playback owner admitted before the first file or resume lookup. */
class DownloadedPlaybackAdmission internal constructor(
    internal val recordId: String,
    internal val selection: DownloadedSelection,
    internal val target: PlaybackContext,
    internal val policyWitness: DownloadedPolicyWitness?,
    internal val rollover: DownloadedRollover? = null,
    internal val seasonBoundaryLaunchFile: DownloadedSeasonFile? = null,
) {
    internal val ownerToken: PlaybackOwnerToken get() = selection.ownerToken
}

internal fun interface DownloadedPolicyWitness {
    fun isCurrent(): Boolean
}

internal data class DownloadedPlaybackPolicy(
    val restricted: Boolean,
    val permitted: Set<PlaybackContext>,
    val witness: DownloadedPolicyWitness,
)

internal data class DownloadedTitleAvailability(
    val records: List<DownloadRecord> = emptyList(),
    val allowsMetadataFallback: Boolean = false,
) {
    /** Admitted local episodes that the provider's episode controls cannot show. */
    fun unlistedEpisodes(videos: List<Episode>): List<DownloadRecord> {
        if (records.isEmpty() || (videos.isNotEmpty() && !allowsMetadataFallback)) return emptyList()
        val listed = videos.mapTo(HashSet()) { Triple<String, Int?, Int?>(it.id, it.season, it.episode) }
        return records.filter {
            it.type == MediaType.SERIES.id && Triple(it.videoId, it.season, it.episode) !in listed
        }
    }
}

private fun nativeDownloads(context: Context): NativeCatalogRepository? =
    (context.applicationContext as? VortXApplication)?.catalogRepository as? NativeCatalogRepository

/** Ready projects a device-wide list. A restricted viewer still uses the existing exact title checks. */
internal fun DownloadedPlaybackPolicy.readyViewer(stillSelected: () -> Boolean): DownloadedPolicyWitness? {
    val policy = this
    return DownloadedPolicyWitness {
        !policy.restricted && stillSelected() && policy.witness.isCurrent()
    }.takeIf { it.isCurrent() }
}

internal suspend fun readyDownloadsAccess(context: Context): DownloadedPolicyWitness? {
    val token = PlaybackOwnerEpoch.capture() ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val selection = profiles.preparedPlaybackAccess ?: return null
    val profile = profiles.active ?: return null
    if (profile.isKids || profiles.needsPicker) return null
    val native = nativeDownloads(context) ?: return null
    val policy = native.downloadedPlaybackPolicy(emptyList(), token) ?: return null
    if (native.continueWatchingOwner().profileId != profile.id) return null
    return policy.readyViewer {
        PlaybackOwnerEpoch.isCurrent(token) && profiles.preparedPlaybackAccess === selection &&
            profiles.active?.id == profile.id && profiles.active?.isKids == false
    }
}

internal suspend fun downloadedTitleAvailability(
    context: Context,
    candidates: List<DownloadRecord>,
    token: PlaybackOwnerToken,
): DownloadedTitleAvailability {
    if (candidates.isEmpty()) return DownloadedTitleAvailability()
    val profiles = ProfileStore.sharedOrNull() ?: return DownloadedTitleAvailability()
    val selection = profiles.preparedPlaybackAccess ?: return DownloadedTitleAvailability()
    val owner = activeDownloadedPlaybackOwner()
    val local = withContext(Dispatchers.IO) {
        candidates.filter { DownloadStore.completedPlaybackFile(it) != null }
    }
    if (!PlaybackOwnerEpoch.isCurrent(token)) return DownloadedTitleAvailability()
    val policy = nativeDownloads(context)?.downloadedPlaybackPolicy(local.map { it.playbackContext(owner) }, token)
        ?: return DownloadedTitleAvailability()
    if (!PlaybackOwnerEpoch.isCurrent(token) || profiles.preparedPlaybackAccess !== selection ||
        !policy.witness.isCurrent()) return DownloadedTitleAvailability()
    val permitted = local.filter { ServerDownloads.visible(it) && it.playbackContext(owner) in policy.permitted }
    return DownloadedTitleAvailability(
        records = ServerDownloads.implicitCopies(permitted, sameTitle = true)
            .distinctBy { Triple(it.videoId, it.season, it.episode) }
            .sortedWith(compareBy({ it.season }, { it.episode }, { it.videoId })),
        allowsMetadataFallback = !policy.restricted,
    )
}

/** Native policy can be refreshed. The profile selection that initiated the launch cannot. */
internal class DownloadedSelection(
    val ownerToken: PlaybackOwnerToken,
    val owner: PlaybackContext.Owner,
    private val access: Any,
    private val currentAccess: () -> Any?,
) {
    fun isCurrent(): Boolean = PlaybackOwnerEpoch.isCurrent(ownerToken) && currentAccess() === access

    suspend fun admit(
        target: PlaybackContext,
        recordId: String,
        seasonBoundaryLaunchFile: DownloadedSeasonFile? = null,
        readPolicy: suspend () -> DownloadedPlaybackPolicy?,
    ): DownloadedPlaybackAdmission? {
        if (target.owner != owner || !isCurrent()) return null
        val policy = readPolicy() ?: return null
        if (target !in policy.permitted) return null
        val witness = DownloadedPolicyWitness { isCurrent() && policy.witness.isCurrent() }
        if (!witness.isCurrent()) return null
        return DownloadedPlaybackAdmission(recordId, this, target, witness,
            seasonBoundaryLaunchFile = seasonBoundaryLaunchFile)
    }
}

internal fun captureDownloadedSelection(
    token: PlaybackOwnerToken? = PlaybackOwnerEpoch.capture(),
): DownloadedSelection? {
    token ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val access = profiles.preparedPlaybackAccess ?: return null
    val owner = activeDownloadedPlaybackOwner()
    return DownloadedSelection(token, owner, access) {
        profiles.preparedPlaybackAccess.takeIf {
            ProfileStore.sharedOrNull() === profiles && profiles.active?.id == owner.profileId
        }
    }.takeIf { it.isCurrent() }
}

private suspend fun readDownloadedAdmission(
    context: Context,
    target: PlaybackContext,
    recordId: String,
    selection: DownloadedSelection,
    seasonBoundaryLaunchFile: DownloadedSeasonFile? = null,
): DownloadedPlaybackAdmission? = selection.admit(target, recordId, seasonBoundaryLaunchFile) {
    nativeDownloads(context)?.downloadedPlaybackPolicy(listOf(target), selection.ownerToken)
}

internal fun downloadedEpisode(records: List<DownloadRecord>, episode: Episode): DownloadRecord? =
    records.firstOrNull {
        it.type == "series" && it.videoId == episode.id && it.season == episode.season && it.episode == episode.episode
    }

/** The card supplies a title and, for series, its exact current video and coordinates. */
internal data class ContinueWatchingDownloadTarget(
    val contentId: String,
    val type: MediaType,
    val videoId: String,
    val season: Int? = null,
    val episode: Int? = null,
) {
    fun matches(record: DownloadRecord): Boolean =
        record.state == DownloadState.COMPLETED && record.contentId == contentId && record.type == type.id &&
            record.videoId == videoId && record.season == season && record.episode == episode &&
            ServerDownloads.visible(record)
}

internal fun continueWatchingDownloadTarget(item: MetaItem): ContinueWatchingDownloadTarget? {
    if (item.id.isBlank() || item.continueWatchingUnavailableMessage != null) return null
    return when (item.type) {
        MediaType.MOVIE -> if (item.watched) null else ContinueWatchingDownloadTarget(item.id, item.type, item.id)
        MediaType.SERIES -> {
            val episode = item.preferredEpisode?.takeUnless { it.upNext } ?: return null
            val video = episode.videoIdentity?.takeIf { it.isNotBlank() } ?: return null
            if (episode.season < 0 || episode.episode <= 0) return null
            ContinueWatchingDownloadTarget(item.id, item.type, video, episode.season, episode.episode)
        }
        else -> null
    }
}

internal class DownloadedContinueWatchingRequest private constructor(
    val item: MetaItem,
    val detailGeneration: Long,
    private val target: ContinueWatchingDownloadTarget,
    private val selection: DownloadedSelection,
    private val copy: Copy,
) {
    private sealed interface Copy {
        data object Absent : Copy
        data object Ambiguous : Copy
        data class Exact(val id: String) : Copy
    }

    fun isCurrent(): Boolean = selection.isCurrent() &&
        activeDownloadedPlaybackOwner() == selection.owner && item.continueWatchingAdmission?.canStart() == true

    suspend fun open(context: Context): DownloadedContinueWatchingResult {
        if (!isCurrent()) return DownloadedContinueWatchingResult.Unavailable
        val record = when (copy) {
            Copy.Absent -> return if (DownloadStore.records.value.none(target::matches))
                DownloadedContinueWatchingResult.Missing else DownloadedContinueWatchingResult.Unavailable
            Copy.Ambiguous -> return DownloadedContinueWatchingResult.Unavailable
            is Copy.Exact -> DownloadStore.record(copy.id)?.takeIf(target::matches)
                ?: return DownloadedContinueWatchingResult.Unavailable
        }
        val local = openDownloadedPlayback(context, record, selection, episodeTitle = null,
            refreshSeasonBoundaryOnMount = true) ?: return DownloadedContinueWatchingResult.Unavailable
        val ready = currentDownloadedResume(item, ::isCurrent) { expected ->
            withDownloadedResume(context, record, selection, local, expected)
        } ?: return DownloadedContinueWatchingResult.Unavailable
        return DownloadedContinueWatchingResult.Ready(ready)
    }

    companion object {
        fun capture(item: MetaItem, detailGeneration: Long): DownloadedContinueWatchingRequest? {
            val admission = item.continueWatchingAdmission ?: return null
            val token = admission.downloadedResumeOwner ?: return null
            if (!admission.isCurrent()) return null
            val target = continueWatchingDownloadTarget(item) ?: return null
            val selection = captureDownloadedSelection(token) ?: return null
            // Preserve the hero's rendered copy or the exact tap-time index state, before any suspend.
            val copy = admission.renderedDownloadId?.let { Copy.Exact(it) } ?: run {
                val records = DownloadStore.records.value.filter(target::matches)
                when (records.size) {
                    0 -> Copy.Absent
                    1 -> Copy.Exact(records.single().id)
                    else -> Copy.Ambiguous
                }
            }
            // A missing local copy still carries the original press into a network lookup.
            // Exact and ambiguous downloads retain their own stricter card and file checks.
            val pressed = if (copy == Copy.Absent) admission.capturePress(item) ?: return null else item
            return DownloadedContinueWatchingRequest(pressed, detailGeneration, target, selection, copy)
                .takeIf { it.isCurrent() }
        }
    }
}

// A sync during the local lookup can move the clock. Re-read the same file once if necessary.
// Never replace a missing or conflicting edition-specific position with the title clock.
internal suspend fun currentDownloadedResume(
    item: MetaItem, current: () -> Boolean, read: suspend (Long?) -> Playable?,
): Playable? {
    fun position() = item.currentContinueWatchingPosition()?.takeIf { current() }
    fun MetaItem.offset() = resumeSeconds?.let { Math.round(it * 1000.0) }
    var expected = (position() ?: return null).offset()
    repeat(2) {
        val local = read(expected) ?: return null
        val row = position() ?: return null
        val latest = row.offset()
        if ((latest == null || latest == local.startPositionMs) &&
            (local.startPositionMs != 0L || (row.progress ?: 0f) <= 0f)) return local
        if (latest == expected) return null
        expected = latest
    }
    return null
}

internal sealed interface DownloadedContinueWatchingResult {
    data object Missing : DownloadedContinueWatchingResult
    data object Unavailable : DownloadedContinueWatchingResult
    data class Ready(val playable: Playable) : DownloadedContinueWatchingResult
}

/** The caller has already verified the exact identity of the resumed transfer. An undated
 * or earlier snapshot must not remove a known release restriction from that same file. */
internal fun DownloadRecord.retainingRelease(otherMs: Long?): DownloadRecord =
    if (otherMs != null && otherMs > (episodeReleaseAtMs ?: Long.MIN_VALUE)) copy(episodeReleaseAtMs = otherMs) else this

/** The local index can prove episode+1 within the same season. A source list cannot prove season finality. */
internal fun immediateDownloadedSuccessor(
    current: PlaybackContext,
    records: List<DownloadRecord>,
    nowMs: Long = System.currentTimeMillis(),
    isAvailable: (DownloadRecord) -> Boolean = { true },
): DownloadRecord? {
    val season = current.season?.takeIf { it > 0 } ?: return null
    val episode = current.episode?.takeIf { it in 1 until Int.MAX_VALUE } ?: return null
    if (current.type != "series") return null
    val coordinate = records.filter {
        it.type == "series" && it.contentId == current.contentId && it.season == season &&
            it.episode == episode + 1 && it.state == DownloadState.COMPLETED && it.videoId != current.videoId
    }
    if (coordinate.any { (it.episodeReleaseAtMs ?: Long.MIN_VALUE) > nowMs }) return null
    if (coordinate.map { it.videoId }.distinct().size != 1) return null
    return ServerDownloads.implicitCopies(coordinate).firstOrNull(isAvailable)
}

internal fun playableDownloadResumeMs(offsetMs: Long, durationMs: Long, continueWatchingMs: Long? = null): Long {
    if (offsetMs <= 0L || offsetMs >= durationMs) return 0L
    // A current, unfinished card can carry a real clock inside the usual end-credit cutoff.
    if (continueWatchingMs == offsetMs) return offsetMs
    return offsetMs.takeUnless { cwItemIsFinished("series", it.toFloat() / durationMs, 0, 0) } ?: 0L
}

internal fun isDownloadedPlaybackOwnerCurrent(playable: Playable): Boolean {
    val admission = playable.downloadedPlaybackAdmission ?: return false
    val owner = playable.playbackContext?.owner ?: return false
    return PlaybackOwnerEpoch.isCurrent(admission.ownerToken) && activeDownloadedPlaybackOwner() == owner
}

/** Used only to accept a new mounted file. Running playback retains its existing owner gate. */
internal fun isDownloadedPlaybackAdmissionCurrent(playable: Playable): Boolean {
    val admission = playable.downloadedPlaybackAdmission ?: return false
    val record = DownloadStore.record(admission.recordId) ?: return false
    return record.state == DownloadState.COMPLETED && ServerDownloads.visible(record) &&
        record.playbackContext(admission.target.owner) == admission.target &&
        playable.playbackContext == admission.target && isDownloadedPlaybackOwnerCurrent(playable) &&
        admission.policyWitness?.isCurrent() != false &&
        admission.rollover?.isCurrent(ServerDownloads.visibleRows(DownloadStore.records.value)) != false
}

internal suspend fun openDownloadedPlayback(
    context: Context,
    record: DownloadRecord,
    selection: DownloadedSelection,
    episodeTitle: String? = null,
): Playable? {
    return openDownloadedPlaybackWithResume(context, record, selection, episodeTitle,
        refreshSeasonBoundaryOnMount = true)
}

/** Opening the Offline shelf never opts a legacy series into a network metadata refresh. */
internal suspend fun openOfflinePlayback(
    context: Context, record: DownloadRecord, selection: DownloadedSelection,
): Playable? = openDownloadedPlaybackWithResume(context, record, selection, episodeTitle = null,
    refreshSeasonBoundaryOnMount = false)

private suspend fun openDownloadedPlaybackWithResume(
    context: Context,
    record: DownloadRecord,
    selection: DownloadedSelection,
    episodeTitle: String?,
    refreshSeasonBoundaryOnMount: Boolean = false,
): Playable? {
    val local = openDownloadedPlayback(context, record, selection, episodeTitle,
        refreshSeasonBoundaryOnMount) ?: return null
    return withDownloadedResume(context, record, selection, local, null)
}

private suspend fun withDownloadedResume(
    context: Context, record: DownloadRecord, selection: DownloadedSelection, local: Playable, continueWatchingMs: Long?,
): Playable? {
    val bound = local.playbackContext ?: return null
    val native = nativeDownloads(context)
    val resume = if (record.remoteURL == OfflineSource.MARKER) {
        val estimate = native?.downloadFinishTimes(listOf(record), bound.owner.profileId, selection.ownerToken)
        OfflineSource.resume(record, estimate?.current()?.get(record)?.remainingMs)
    // Other server editions have no proof that shared title history matches the saved cut.
    } else if (record.serverOriginal != null) 0L else if (native != null) {
        native.downloadedResumePositionMs(bound, selection.ownerToken, continueWatchingMs)
    } else if (!selection.owner.usesEngineHistory) {
        val entry = ProfileStore.sharedOrNull()?.watch?.get(bound.contentId)
        if (entry != null && entry.videoId == bound.videoId && entry.type == bound.type) {
            playableDownloadResumeMs(entry.timeOffsetMs.toLong(), entry.durationMs.toLong(), continueWatchingMs)
        } else 0L
    } else 0L
    val admitted = refreshDownloadedPlaybackAdmission(context, local) ?: return null
    return admitted.copy(startPositionMs = resume)
}

/** Discover season boundaries while a manually opened download plays. The handoff uses saved proof. */
internal suspend fun refreshMountedDownloadSeasonBoundaries(
    context: Context,
    playable: Playable,
    routeGenerationCurrent: () -> Boolean,
    routeCurrentOnMain: () -> Boolean,
) {
    if (playable.privateSession != null) return
    val admission = playable.downloadedPlaybackAdmission ?: return
    val launchFile = admission.seasonBoundaryLaunchFile ?: return
    val target = admission.target
    val startingSeason = target.season?.takeIf { it in 1 until Int.MAX_VALUE } ?: return
    if (target.type != "series" || (target.episode ?: 0) <= 0) return
    fun matchesLaunch(record: DownloadRecord): Boolean =
        launchFile.matches(record) && record.state == DownloadState.COMPLETED &&
            record.playbackContext(target.owner) == target
    val hasManagedFile = withContext(Dispatchers.IO) {
        val record = DownloadStore.record(admission.recordId) ?: return@withContext false
        routeGenerationCurrent() && matchesLaunch(record) && DownloadStore.completedPlaybackFile(record) != null &&
            DownloadStore.matchesManagedFileUri(record, playable.url)
    }
    if (!hasManagedFile) return
    refreshDownloadedSeasonBoundaries(
        contentIds = setOf(target.contentId),
        owner = admission.ownerToken,
        // Called inside the index write lock. Recheck identity through the live index, with no file/native work.
        routeGenerationCurrent = {
            routeGenerationCurrent() && DownloadStore.record(admission.recordId)?.let(::matchesLaunch) == true
        },
        routeCurrentOnMain = { routeCurrentOnMain() && isDownloadedPlaybackAdmissionCurrent(playable) },
        startingSeason = startingSeason,
        metadataRequestAllowed = {
            runCatching {
                val manager = context.getSystemService(ConnectivityManager::class.java) ?: return@runCatching false
                val capabilities = manager.activeNetwork?.let(manager::getNetworkCapabilities) ?: return@runCatching false
                capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                    capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            }.getOrDefault(false)
        },
    )
}

internal suspend fun nextDownloadedPlayback(context: Context, ended: Playable): Playable? {
    if (ended.privateSession != null) return null
    val current = ended.playbackContext ?: return null
    val admission = ended.downloadedPlaybackAdmission ?: return null
    if (!isDownloadedPlaybackOwnerCurrent(ended) || !ended.url.startsWith("file:")) return null
    if (readDownloadedAdmission(context, current, admission.recordId, admission.selection) == null) return null
    val (next, rollover) = withContext<Pair<DownloadRecord, DownloadedRollover?>?>(Dispatchers.IO) {
        val records = ServerDownloads.visibleRows(DownloadStore.records.value)
        val origin = records.firstOrNull { it.id == admission.recordId } ?: return@withContext null
        if (origin.state != DownloadState.COMPLETED || origin.playbackContext(current.owner) != current ||
            !DownloadStore.matchesManagedFileUri(origin, ended.url)) return@withContext null
        immediateDownloadedSuccessor(current, records) {
            DownloadStore.completedPlaybackFile(it) != null
        }?.let { return@withContext it to null }
        val boundary = origin.seasonBoundary?.takeIf { it.matchesOrigin(origin) } ?: return@withContext null
        if (!boundary.permitsNext(records)) return@withContext null
        val successor = ServerDownloads.implicitCopies(records).firstOrNull {
            boundary.matchesNext(it) && DownloadStore.completedPlaybackFile(it) != null
        } ?: return@withContext null
        successor to DownloadedRollover(DownloadedSeasonFile(origin), DownloadedSeasonFile(successor), boundary)
    } ?: return null
    val playable = openDownloadedPlaybackWithResume(context, next, admission.selection, episodeTitle = null)
        ?: return null
    if (rollover == null) return playable
    val opened = playable.downloadedPlaybackAdmission ?: return null
    return playable.copy(downloadedPlaybackAdmission = DownloadedPlaybackAdmission(
        opened.recordId, opened.selection, opened.target, opened.policyWitness, rollover,
    )).takeIf(::isDownloadedPlaybackAdmissionCurrent)
}

/** Re-admit the same file for a new mount without replacing its original playback-owner token. */
internal suspend fun refreshDownloadedPlaybackAdmission(context: Context, playable: Playable): Playable? {
    val admission = playable.downloadedPlaybackAdmission ?: return null
    val target = playable.playbackContext ?: return null
    if (target != admission.target || !admission.selection.isCurrent() || !isDownloadedPlaybackOwnerCurrent(playable)) return null
    val exists = withContext(Dispatchers.IO) {
        val record = DownloadStore.record(admission.recordId) ?: return@withContext false
        record.playbackContext(target.owner) == target && DownloadStore.completedPlaybackFile(record) != null &&
            DownloadStore.matchesManagedFileUri(record, playable.url) &&
            admission.rollover?.isCurrent(ServerDownloads.visibleRows(DownloadStore.records.value)) != false
    }
    if (!exists) return null
    val current = readDownloadedAdmission(context, target, admission.recordId, admission.selection) ?: return null
    return playable.copy(downloadedPlaybackAdmission = DownloadedPlaybackAdmission(
        current.recordId, current.selection, current.target, current.policyWitness, admission.rollover,
        admission.seasonBoundaryLaunchFile,
    )).takeIf(::isDownloadedPlaybackAdmissionCurrent)
}

/** Use the normal file and owner checks, without a resume lookup, metadata writes or a next-file refresh. */
internal suspend fun openPrivateDownload(
    context: Context,
    record: DownloadRecord,
    selection: DownloadedSelection,
): Playable? = if (record.serverOriginal != null) null else openDownloadedPlayback(
    context, record, selection, episodeTitle = null, refreshSeasonBoundaryOnMount = false, persistCapabilities = false,
)

internal fun DownloadedMediaCapabilityResolution.recordForPlayback(
    original: DownloadRecord,
    persist: ((DownloadRecord) -> DownloadRecord?)?,
    available: (DownloadRecord) -> Boolean,
): DownloadRecord? {
    // File admission compares the whole index record. A private capability probe changes only
    // the in-memory decoder input, so the file must still match the untouched original row.
    val indexed = if (shouldPersist && persist != null) persist(record) ?: return null else original
    if (!available(indexed)) return null
    return if (persist == null) record else indexed
}

private suspend fun openDownloadedPlayback(
    context: Context,
    record: DownloadRecord,
    selection: DownloadedSelection,
    episodeTitle: String?,
    refreshSeasonBoundaryOnMount: Boolean,
    persistCapabilities: Boolean = true,
): Playable? {
    val target = record.playbackContext(selection.owner)
    val initial = readDownloadedAdmission(context, target, record.id, selection) ?: return null
    val prepared = withContext(Dispatchers.IO) {
        if (!initial.selection.isCurrent()) return@withContext null
        val file = DownloadStore.completedPlaybackFile(record) ?: return@withContext null
        val resolution = DownloadedMediaCapabilityResolver.resolve(record, file, AndroidDownloadedMediaCapabilityProbe)
        coroutineContext.ensureActive()
        if (!initial.selection.isCurrent()) return@withContext null
        val accepted = resolution.recordForPlayback(
            record,
            persist = if (!persistCapabilities) null else { updated ->
                DownloadStore.updateIf(record.id, predicate = { it == record }) { updated }
            },
            available = { DownloadStore.completedPlaybackFile(it) == file },
        ) ?: return@withContext null
        accepted.localPlayable(file.toURI().toString(), selection.owner).copy(episodeTitle = episodeTitle)
    } ?: return null
    val launchFile = if (refreshSeasonBoundaryOnMount && target.type == "series" &&
        record.remoteURL != OfflineSource.MARKER) DownloadedSeasonFile(record) else null
    val admission = readDownloadedAdmission(context, target, record.id, initial.selection, launchFile) ?: return null
    return prepared.copy(downloadedPlaybackAdmission = admission).takeIf(::isDownloadedPlaybackAdmissionCurrent)
}

private fun activeDownloadedPlaybackOwner(): PlaybackContext.Owner {
    val profiles = ProfileStore.sharedOrNull()
    return PlaybackContext.Owner(
        profileId = profiles?.activeProfileId ?: UserProfile.OWNER_ID,
        usesEngineHistory = profiles?.activeUsesEngineHistory ?: true,
    )
}
