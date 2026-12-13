package com.vortx.android.downloads

import com.vortx.android.VortXApplication
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.SourcePreparation
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.engine.SourceTitleMatch
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.StreamSource
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sources.SourcePreferencesStore
import com.vortx.android.sources.SourcePrefsSnapshot
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.flow.lastOrNull
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** One gesture owns one isolated lookup. Dismissal closes it without adopting any playback bindings. */
internal object DownloadReplacementPicker {
    class Option(val source: StreamSource, val file: String) {
        val label = listOfNotNull(
            DownloadReplacement.providerLabel(source),
            StreamRanking.qualityLabel(source).takeIf { it.isNotBlank() },
            file,
        ).joinToString(" · ")
    }

    suspend fun open(
        app: VortXApplication,
        row: DownloadRecord,
        epoch: PlaybackOwnerToken,
        access: Any,
        choose: suspend (List<Option>) -> Option?,
    ): Boolean = withContext(Dispatchers.IO) {
        val job = currentCoroutineContext()
        val profiles = ProfileStore.sharedOrNull() ?: return@withContext false
        fun active() = job.isActive && PlaybackOwnerEpoch.isCurrent(epoch) &&
            ProfileStore.sharedOrNull() === profiles && profiles.preparedPlaybackAccess === access
        if (!active() || !DownloadManager.canReplaceFailed(row)) return@withContext false
        val repo = app.catalogRepository as? NativeCatalogRepository ?: return@withContext false
        // This existing local admission captures the authenticated account, native session and profile
        // binding. It doesn't read or publish anything to the launcher.
        val mount = app.captureWatchNextMount(epoch) ?: return@withContext false
        if (profiles.active?.id != mount.owner.profileId) return@withContext false
        val target = row.playbackContext(PlaybackContext.Owner(mount.owner.profileId, profiles.activeUsesEngineHistory))
        val policy = repo.downloadedPlaybackPolicy(listOf(target), epoch) ?: return@withContext false
        fun current() = active() && DownloadManager.canReplaceFailed(row) && policy.witness.isCurrent() &&
            mount.admit { active() }
        if (target !in policy.permitted || !current()) return@withContext false
        val episode = if (row.type == "series") Episode(row.videoId, row.name,
            requireNotNull(row.season), requireNotNull(row.episode)) else null
        val prefs = SourcePreferencesStore(app)
        val prepared = repo.openDownloadPreparation(MediaType.fromId(row.type), row.contentId, episode)
            ?: return@withContext false
        pick(row, prepared, mount.owner, current = {
            current() && (!policy.restricted || repo.admitDownloadReplacement(prepared, target) { active() })
        }, preferences = {
            prefs.snapshot(TrackPreferencesStore(app).current.audioLanguages, profiles.activeIsKids)
        }, choose = choose, titleThreshold = { prefs.titleMatchThreshold }) { replacement ->
            DownloadManager.replaceFailed(row, replacement, admit = { save ->
                repo.admitDownloadReplacement(prepared, target) { mount.admit { active() && save() } }
            }, current = ::active)
        }
    }

    internal suspend fun pick(
        row: DownloadRecord,
        prepared: SourcePreparation,
        owner: ContinueWatchingOwner,
        current: () -> Boolean,
        preferences: () -> SourcePrefsSnapshot,
        choose: suspend (List<Option>) -> Option?,
        titleThreshold: () -> Int = { 0 },
        commit: (DownloadRecord) -> Boolean,
    ): Boolean = try {
        fun admitted() = current() && owner == prepared.owner && prepared.isCurrent()
        fun visible(): List<StreamSource> {
            val groups = StreamRanking.applyUserFilters(prepared.groups, preferences())
            val target = SourceTitleMatch.Target(row.name, season = row.season, episode = row.episode)
            return StreamRanking.titleMatched(groups, target, titleThreshold()).flatMap { it.streams }
        }
        val loaded = admitted() && DownloadDiscovery.run(isCurrent = ::admitted) {
            withTimeoutOrNull(30_000L) {
                prepared.updates().lastOrNull()?.let { it.terminal && !it.timedOut }
            } == true
        } == true
        if (!loaded || !admitted()) false else {
            val options = visible().mapNotNull { source ->
                DownloadReplacement.fileName(row, source)?.let { Option(source, it) }
            }
            val selected = if (options.isEmpty() || !admitted()) null else choose(options)
            if (selected == null || options.none { it === selected } || !admitted() ||
                visible().none { it === selected.source }) false else {
                val playable = prepared.resolve(selected.source).getOrNull()
                try {
                    val replacement = playable?.let { DownloadReplacement.confirmed(row, selected.source, it, owner) }
                    replacement != null && admitted() && visible().any { it === selected.source } && commit(replacement)
                } finally {
                    playable?.playbackLease?.close()
                }
            }
        }
    } finally {
        prepared.close()
    }
}
