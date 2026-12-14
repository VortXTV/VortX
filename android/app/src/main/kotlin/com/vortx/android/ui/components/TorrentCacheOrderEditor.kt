package com.vortx.android.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.debrid.DebridService
import com.vortx.android.debrid.TorrentCacheOrder
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel

@Composable
internal fun TorrentCacheOrderEditor(keys: DebridKeys, owner: DebridOwnerToken?, tv: Boolean) {
    if (owner == null || owner.scope !is DebridOwnerScope.Account) return
    val epoch = PlaybackOwnerEpoch.capture() ?: return
    val profiles = ProfileStore.sharedOrNull() ?: return
    val profile = profiles.activeProfile.collectAsState().value?.id ?: return
    val access = profiles.preparedPlaybackAccess ?: return
    val event = DebridKeys.credentialRevision.collectAsState().value
    val context = LocalContext.current.applicationContext
    val store = remember(context) { TorrentCacheOrder(context) }
    val revision = TorrentCacheOrder.changes.collectAsState().value
    val order = remember(owner, profile, revision) { store.read(owner, profile) }
    var failed by remember(owner, profile, epoch) { mutableStateOf(false) }
    fun current() = PlaybackOwnerEpoch.isCurrent(epoch) && profiles.preparedPlaybackAccess === access &&
        profiles.active?.id == profile && DebridKeys.credentialRevision.value == event && keys.isCurrent(owner)
    if (!current()) return
    fun update(next: List<DebridService>) {
        if (revision != TorrentCacheOrder.changes.value || !current()) return
        failed = !store.save(keys, owner, profile, next, ::current)
    }
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
        Text("Cached torrent priority", style = VortXTheme.type.cardTitle)
        Text("When several services confirm the same torrent, Play uses the highest one here. " +
            "Only connected services with cache checks compete. Saved for this profile on this device.",
            style = VortXTheme.type.body)
        order.forEachIndexed { index, service ->
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text((index + 1).toString() + ". " + service.displayName, Modifier.weight(1f))
                if (index > 0) {
                    val move = {
                        update(order.toMutableList().apply { add(index - 1, removeAt(index)) })
                    }
                    val label = "Move " + service.displayName + " up"
                    if (tv) TvFilterChip("Move up", false, move, stateDescription = label)
                    else TextButton(onClick = move, modifier = Modifier.semantics { contentDescription = label }) {
                        Text("Move up")
                    }
                }
            }
        }
        val reset = { update(TorrentCacheOrder.standard) }
        if (tv) TvFilterChip("Reset priority", false, reset, enabled = order != TorrentCacheOrder.standard)
        else TextButton(onClick = reset, enabled = order != TorrentCacheOrder.standard) { Text("Reset priority") }
        if (failed) Text("Priority unavailable. Reopen settings and try again.")
    }
}

/** The same row and TalkBack text on phone and TV. Playback observations never enter the route plan. */
@Composable
internal fun rememberTorrentLabels(viewModel: DetailViewModel, event: Long, played: PlayedTracks?): (StreamSource) -> String? {
    val evidence = viewModel.cacheEvidence.collectAsState().value
    val order = TorrentCacheOrder.changes.collectAsState().value
    val profile = ProfileStore.sharedOrNull()?.activeProfile?.collectAsState()?.value?.id
    val request = viewModel.torrentRouteGeneration
    val plan = remember(viewModel, request, event, profile, order, evidence) { viewModel.torrentRoutePlan() }
    return remember(plan, played) {
        val label: (StreamSource) -> String? = { source ->
            val route = plan?.label(source)
            val audio = played?.label(source)
            if (route == null) audio else if (audio == null) route else "$route · $audio"
        }
        label
    }
}
