package com.vortx.android.ui.episodes

import androidx.compose.runtime.*
import com.vortx.android.ui.keyedContent
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.VortXApplication
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.party.WatchPartyClientSession.UiState.Phase
import com.vortx.android.party.WatchPartyRoom
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.UiState
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.ui.viewmodel.DetailViewModel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

internal class EpisodeChoices(
    val book: EpisodeBook,
    val index: EpisodeIndex?,
    val current: () -> Boolean,
    val save: suspend (EpisodeBook) -> Boolean,
) {
    var reveal by mutableStateOf(false)
    fun visible(rows: List<Episode>) = if (reveal) rows else index?.visible(rows) ?: rows
    fun revealFor(target: Episode) {
        if (index?.hidden(target) == true) reveal = true
    }
}

private class LastEpisodeVisit(var committed: EpisodeVisit? = null)

private fun Phase?.allowsPersonalChoices() = this != Phase.CONNECTING && this != Phase.CONNECTED

@Composable
internal fun rememberEpisodeChoices(
    vm: DetailViewModel? = null,
    detail: MetaDetail? = null,
    room: WatchPartyRoom? = null,
    forPlayback: Boolean = false,
    playing: String? = null,
    onReadFailure: ((Boolean) -> Unit)? = null,
): EpisodeChoices? = rememberEpisodeChoiceSnapshot(vm, detail, room, forPlayback, playing, onReadFailure)?.choices

/** A pending or unreadable book cannot be treated as permission to shuffle a hidden row. */
internal class EpisodeChoiceSnapshot(
    val choices: EpisodeChoices?,
    val shuffleReady: Boolean,
    val current: () -> Boolean,
)

/** Null means not authorized. Only a successful read can supply an empty exclusion set. */
internal fun EpisodeChoiceSnapshot?.shuffleExclusionsOrNull(): Set<String>? {
    if (this == null || !shuffleReady || !current()) return null
    return choices?.index?.shuffleExclusions().orEmpty()
}

/** Read just this admitted viewer’s local book. An editor is retired with its exact roster and page. */
@Composable
internal fun rememberEpisodeChoiceSnapshot(
    vm: DetailViewModel? = null,
    detail: MetaDetail? = null,
    room: WatchPartyRoom? = null,
    forPlayback: Boolean = false,
    playing: String? = null,
    onReadFailure: ((Boolean) -> Unit)? = null,
): EpisodeChoiceSnapshot? {
    if (vm != null && (detail == null || detail.type != MediaType.SERIES || detail.hasEpisodeChoices ||
            detail.videos.isEmpty() || !vm.canUseEpisodeChoices(detail))) return null
    val phase = room?.session?.state?.collectAsStateWithLifecycle()?.value?.phase
    if (!phase.allowsPersonalChoices()) return null
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val manager = app.syncManager ?: return null
    val session by manager.sessionUiState.collectAsStateWithLifecycle()
    val roster = rememberAdmittedPickerRoster(app, profiles, manager, session) ?: return null
    val selection by profiles.preparedPlaybackChanges.collectAsStateWithLifecycle()
    val viewer = roster.profiles.singleOrNull { it.id == roster.activeID } ?: return null
    if (viewer.isKids || roster.needsSelection || profiles.preparedPlaybackAccess !== selection ||
        roster.account.id.isBlank() || viewer.id.isBlank()) return null
    val generation by episodeBookChanges.collectAsStateWithLifecycle()
    // The editor retains its exact roster. A running series revalidates its
    // episode book against the live viewer rather than the roster object.
    val bookOwner = if (vm == null) roster else roster.mount
    // The player browser also sees progress-only updates. Keep its book stable without
    // installing or changing the actual playback advance plan.
    val visit = if ((forPlayback || playing != null) && vm != null && detail != null) {
        val previous = remember(vm, room, bookOwner, roster.account, roster.activeID, selection, generation) { LastEpisodeVisit() }
        val active = previous.committed?.takeIf { it.accepts(detail, playing) } ?: EpisodeVisit(detail, playing)
        SideEffect {
            active.mounted(playing, detail)
            previous.committed = active
        }
        active
    } else null
    return keyedContent(vm, visit ?: detail, room, bookOwner, roster.account, roster.activeID, selection, generation, forPlayback) {
        val epoch = remember { PlaybackOwnerEpoch.capture() } ?: return@keyedContent null
        val access = selection
        val version = generation
        fun admitted(mounting: String?) = PlaybackOwnerEpoch.isCurrent(epoch) && (vm != null || profiles.pickerRoster.value === roster) &&
            profiles.preparedPlaybackAccess === access && profiles.active?.isKids == false &&
            episodeBookChanges.value == version && room?.session?.state?.value?.phase.allowsPersonalChoices() &&
            (vm == null || if (visit == null) detail != null && vm.canUseEpisodeChoices(detail)
            else (vm.meta.value as? UiState.Success)?.data?.let { live ->
                visit.accepts(live, mounting) && vm.canUseEpisodeChoices(live)
            } == true)
        fun current() = admitted(null)
        var ready by remember { mutableStateOf<EpisodeChoices?>(null) }
        var loading by remember { mutableStateOf(true) }
        var failed by remember { mutableStateOf(false) }
        // A short file, a seek to the end or a slow disk must not prepare a default target while reading.
        if (forPlayback && vm != null && loading) InstallEpisodeAdvance(vm, null, ::current)
        LaunchedEffect(Unit) {
            try {
                val store = EpisodeBookStore(app.noBackupFilesDir, roster.account.id, viewer.id)
                val book = store.read()
                if (!current()) return@LaunchedEffect
                onReadFailure?.invoke(false)
                if (forPlayback && (book.labels.isEmpty() || !book.recap.omit && !book.filler.omit)) return@LaunchedEffect
                val index = detail?.let {
                    val resume = if (visit != null) visit.resume else it.protectedEpisode()
                    withContext(Dispatchers.Default) { EpisodeIndex(it.id, it.videos, book, resume) }
                }
                if (index?.supported == false || !current()) return@LaunchedEffect
                ready = EpisodeChoices(book, index, ::current) { next ->
                    store.save(book, next) {
                        val live = profiles.pickerRoster.value
                        live != null && current() && app.isPickerRosterCurrent(manager, live)
                    }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Unreadable settings never filter the catalogue or authorize an automatic jump.
                failed = true
                if (current()) onReadFailure?.invoke(true)
                ready = null
            } finally {
                loading = false
            }
        }
        // Composition may already see both the incoming mount and its first progress update.
        // Action callbacks still use only the last committed ID until SideEffect runs.
        val active = admitted(playing)
        remember(ready, active, loading, failed) {
            EpisodeChoiceSnapshot(ready?.takeIf { active }, active && !loading && !failed, ::current)
        }
    }
}

/** The two streaming shells share this visit. Local playback, queue and party keep their own order. */
@Composable
internal fun BindEpisodeAdvance(vm: DetailViewModel?, room: WatchPartyRoom?, queued: Boolean, playing: String?) {
    if (queued || vm == null || vm.routeType != MediaType.SERIES) return
    val detail = (vm.meta.collectAsStateWithLifecycle().value as? UiState.Success)?.data ?: return
    val choices = rememberEpisodeChoices(vm, detail, room, forPlayback = true, playing = playing) ?: return
    val index = choices.index ?: return
    if (index.hasLabels) InstallEpisodeAdvance(vm, index, choices.current)
}

@Composable
private fun InstallEpisodeAdvance(vm: DetailViewModel, index: EpisodeIndex?, current: () -> Boolean) {
    DisposableEffect(vm, index) {
        val visit = EpisodeAdvance(index, current)
        vm.episodeAdvance = visit
        onDispose { if (vm.episodeAdvance === visit) vm.episodeAdvance = null }
    }
}
