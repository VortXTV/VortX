package com.vortx.android.party

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.Button
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.model.MetaDetail
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.viewmodel.DetailViewModel
import com.vortx.android.ui.viewmodel.Playback
import kotlinx.coroutines.delay

@Composable
internal fun WatchPartyEntry(room: WatchPartyRoom?, modifier: Modifier = Modifier, compact: Boolean = false,
    connectedOnly: Boolean = false) {
    if (room == null) return
    val state by room.session.state.collectAsStateWithLifecycle()
    if (connectedOnly && state.phase != WatchPartyClientSession.UiState.Phase.CONNECTED) return
    WatchPartyButton(room.session, modifier, compact = compact, open = room::open)
}

/** Keep the room action stationary even if the mode chips need to scroll at large font scales. */
@Composable
internal fun WatchPartyPhoneHomeRow(
    room: WatchPartyRoom?,
    modifier: Modifier,
    modes: @Composable RowScope.() -> Unit,
) {
    BoxWithConstraints(modifier) {
        val gap = VortXTheme.spacing.sm
        val modeLimit = if (room == null) maxWidth else (maxWidth - gap - 48.dp).coerceAtLeast(0.dp)
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(gap),
            verticalAlignment = Alignment.CenterVertically) {
            Row(Modifier.widthIn(max = modeLimit).horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(gap), content = modes)
            if (room != null) {
                BoxWithConstraints {
                    WatchPartyButton(room.session, compact = true, availableWidthPx = constraints.maxWidth,
                        open = room::open)
                }
            }
        }
    }
}

/** This is the only title announcement before playback. Scrolling, focus and previews stay private. */
@Composable
internal fun WatchPartyDetailActions(room: WatchPartyRoom?, vm: DetailViewModel, detail: MetaDetail,
    selectedEpisode: String?, begin: (() -> Unit) -> Unit, choose: () -> Unit, modifier: Modifier = Modifier) {
    if (room == null) return
    val session = room.session
    val state by session.state.collectAsStateWithLifecycle()
    val presence by session.presence.collectAsStateWithLifecycle()
    val target = remember(detail, selectedEpisode) { partySelection(detail, selectedEpisode) }
    val playback by vm.playback.collectAsStateWithLifecycle()
    val choosing = playback !is Playback.Resolving && playback !is Playback.Ready
    Column(modifier, verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(Modifier.horizontalScroll(rememberScrollState()), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            WatchPartyEntry(room, compact = true)
            if (state.phase == WatchPartyClientSession.UiState.Phase.CONNECTED && state.leader && target != null) {
                val selected = presence.mediaId == target.mediaId && presence.stage == PartyStage.SELECTING
                Button(onClick = {
                    if (vm.isRouteAdmissionCurrent() && vm.selectedEpisodeId.value == selectedEpisode &&
                        session.chooseForParty(target)) choose()
                }, enabled = choosing && !selected) {
                    val episode = target.selection?.takeIf { it.type == "series" }
                    Text(when {
                        selected -> "Chosen for party"
                        episode != null -> "Choose S${episode.season} E${episode.episode} for party"
                        else -> "Choose for party"
                    })
                }
            }
        }
        if (!state.followingHost || target == null) return@Column
        val recommendation by room.search.choice.collectAsStateWithLifecycle()
        val request = recommendation?.takeIf { it.target.mediaId == target.mediaId } ?: return@Column
        if (request.manual) {
            LaunchedEffect(request, room.manualEntry) {
                if (room.manualEntry === request.visit && room.current(request)) {
                    room.manualEntry = null
                    choose()
                }
            }
            return@Column
        }
        // Scrolling the action out of composition or leaving this route revokes this exact invitation
        // to auto-start. A later visit to the same title must never restart the countdown.
        DisposableEffect(room, vm, request.autoScope) {
            onDispose { if (room.opened === request.autoScope) room.opened = null }
        }
        if (!choosing) return@Column
        val settled by vm.partySettled.collectAsStateWithLifecycle()
        val streams by vm.streams.collectAsStateWithLifecycle()
        val candidate = remember(vm, request, settled, streams) { vm.partyCandidate(request) }
        val lifecycle = LocalLifecycleOwner.current.lifecycle
        val window = LocalWindowInfo.current
        var visible by remember(request, candidate) { mutableStateOf(false) }
        var seconds by remember(request, candidate) { mutableIntStateOf(0) }
        val auto = candidate != null && request.autoEligible(room.opened, room.attempted) &&
            window.isWindowFocused && visible && !room.showing && vm.partyAutoAllowed(candidate)
        fun start(automatic: Boolean) {
            if (candidate == null || !room.current(request) || !window.isWindowFocused ||
                !lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) return
            if (automatic && (!visible || !request.autoEligible(room.opened, room.attempted))) return
            room.attempted = request.visit
            begin {
                vm.playPartyMatch(request, candidate, automatic) {
                    room.current(request) && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
                        (!automatic || room.opened === request.autoScope && !room.showing && window.isWindowFocused)
                }
            }
        }
        LaunchedEffect(vm, request, candidate, auto) {
            if (!auto) {
                if (seconds > 0 && room.opened === request.autoScope) room.opened = null
                seconds = 0
                return@LaunchedEffect
            }
            for (remaining in 5 downTo 1) {
                seconds = remaining
                delay(1000)
            }
            seconds = 0
            start(true)
        }
        // Use the same fully visible target for the warning and opt-out. In particular the TV
        // scroll container may keep this composition alive far beyond its visible viewport.
        OutlinedButton(onClick = {
            if (room.current(request) && room.search.manual(request.visit)) choose()
        }, modifier = Modifier.fillMaxWidth().onGloballyPositioned { coordinates ->
            val bounds = coordinates.boundsInWindow()
            visible = coordinates.isAttached && coordinates.size.width > 1 && coordinates.size.height > 1 &&
                bounds.width >= coordinates.size.width - 1 && bounds.height >= coordinates.size.height - 1
        }) {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Text("Choose another source")
                if (seconds > 0) Text("Matching source starts in $seconds s")
            }
        }
        if (candidate != null) Button(onClick = { start(false) }) { Text("Play matching source") }
    }
}

/** A title change pauses a guest's previous player. Explain it even when chrome is hidden. */
@Composable
internal fun androidx.compose.foundation.layout.BoxScope.WatchPartyWaiting(
    session: WatchPartyClientSession?, localTitle: String?, open: () -> Unit,
) {
    if (session == null || localTitle == null) return
    val state by session.state.collectAsStateWithLifecycle()
    if (!state.followingHost) return
    val presence by session.presence.collectAsStateWithLifecycle()
    val label = when (presence.stage) {
        PartyStage.BROWSING -> "Host is choosing what to watch"
        PartyStage.SELECTING -> "Host is choosing a source"
        PartyStage.WATCHING -> if (presence.mediaId == localTitle) return else "Host started another title"
    }
    Button(onClick = open, modifier = Modifier.align(Alignment.TopCenter).padding(16.dp)) {
        Text("$label · View party")
    }
}
