package com.vortx.android.ui.episodes

import androidx.compose.foundation.layout.heightIn
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.advisories.AdvisoryViewer
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.party.WatchPartyClientSession.UiState.Phase
import com.vortx.android.party.WatchPartyRoom
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.EpisodeVisit
import com.vortx.android.ui.components.chartFocus
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel
import com.vortx.android.ui.viewmodel.Playback
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

internal class EpisodeOrderAccess(
    val hasEvidence: Boolean,
    val current: () -> Boolean,
    val open: suspend (() -> Boolean) -> EpisodeOrderSession?,
)

/** Share the detail screen's authenticated adult admission, including recovery and account retirement.
 * An ordinary provider-only title can explain why no second order is available without opening storage. */
@Composable
internal fun rememberEpisodeOrderAccess(
    vm: DetailViewModel, detail: MetaDetail?, viewer: AdvisoryViewer?, room: WatchPartyRoom?, enabled: Boolean,
): EpisodeOrderAccess? {
    if (!enabled || detail == null || viewer == null || detail.liveEvidence || !vm.canUseEpisodeChoices(detail)) return null
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val roster = profiles.pickerRoster.collectAsStateWithLifecycle().value ?: return null
    if (roster.activeID != viewer.profile || roster.account.id.isBlank()) return null
    val phase = room?.session?.state?.collectAsStateWithLifecycle()?.value?.phase
    val playback by vm.playback.collectAsStateWithLifecycle()
    if (room?.showing == true || phase == Phase.CONNECTING || phase == Phase.CONNECTED ||
        playback is Playback.Ready || playback is Playback.Resolving) return null
    return remember(vm, detail, viewer, roster, room) {
        val repo = app.catalogRepository
        val owner = repo.continueWatchingOwner()
        fun current(): Boolean {
            val live = vm.playback.value
            val party = room?.session?.state?.value?.phase
            return viewer.current() && vm.canUseEpisodeChoices(detail) && profiles.pickerRoster.value === roster &&
                owner.profileId == roster.activeID && owner.accountSlot.isNotBlank() && owner == repo.continueWatchingOwner() &&
                orderViewerAllowed(roster.profiles, roster.activeID,
                    room?.showing == true || party == Phase.CONNECTING || party == Phase.CONNECTED ||
                        live is Playback.Ready || live is Playback.Resolving,
                    !profiles.isUnrestrictedAdult(roster), roster.needsSelection || profiles.needsPicker)
        }
        val proof = detail.numbering
        EpisodeOrderAccess(proof != null, ::current) { mounted ->
            withContext(Dispatchers.IO) {
                if (proof == null || !mounted() || !current()) return@withContext null
                val installed = repo.addonManagementSnapshot().getOrNull() ?: return@withContext null
                val store = EpisodeOrderStore(app.noBackupFilesDir, roster.account.id, roster.activeID, proof, viewer.localScope)
                EpisodeOrderSession.open(detail, store, installed, { mounted() && current() }) {
                    repo.peekMeta(MediaType.SERIES, detail.id)
                }
            }
        }
    }.takeIf { it.current() }
}

@Composable
internal fun EpisodeOrderControl(
    access: EpisodeOrderAccess, visit: EpisodeVisit, tv: Boolean, isCurrent: () -> Boolean, onJump: (Episode) -> Unit,
) {
    val anchor = remember(visit) { FocusRequester() }
    val input = LocalInputModeManager.current
    var request by remember(visit, access) { mutableStateOf<Any?>(null) }
    var restore by remember(visit) { mutableStateOf(false) }
    val label = stringResource(R.string.numbering_title)
    val show = { if (isCurrent() && access.current() && request == null) request = Any() }
    val trigger = Modifier.focusRequester(anchor)
    if (tv) TvFilterChip(label, false, show, trigger)
    else Chip(label, false, show, trigger.heightIn(min = 48.dp).chartFocus())
    LaunchedEffect(restore) {
        if (restore) {
            withFrameNanos { }
            restore = false
            if (isCurrent() && request == null) {
                try { anchor.requestFocus() } catch (_: IllegalStateException) { /* The strip was recycled. */ }
            }
        }
    }
    val ticket = request ?: return
    key(ticket) {
        fun mounted() = request === ticket && isCurrent() && access.current()
        LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { request = null }
        DisposableEffect(Unit) { onDispose { if (request === ticket) request = null } }
        if (!mounted()) {
            SideEffect { request = null }
        } else EpisodeOrderDialog(access, tv, ::mounted, dismiss = {
            request = null
            restore = tv || input.inputMode == InputMode.Keyboard
        }, onJump = { row ->
            if (mounted()) {
                request = null
                onJump(row)
            }
        })
    }
}
