package com.vortx.android.ui.components

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.key
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.UiState
import com.vortx.android.ui.viewmodel.DetailViewModel
import kotlinx.coroutines.flow.collectLatest

/** View-only projection. A denied server must not displace a valid sibling or an unrelated add-on. */
internal fun currentSourceGroups(groups: List<StreamGroup>, eligible: Set<StreamSource>): List<StreamGroup> =
    groups.mapNotNull { group ->
        if (group.streams.none { it.isMediaServer }) return@mapNotNull group
        val rows = group.streams.filter { !it.isMediaServer || it in eligible }
        if (rows.isEmpty()) null else group.copy(streams = rows)
    }

/** Apply after provider selection, search and facets. Empty slots preserve the TV section keys. */
internal fun serverCopyGroups(matches: List<StreamGroup>): List<StreamGroup> =
    matches.map { group -> group.copy(streams = group.streams.filter(StreamSource::isMediaServer)) }

/** The profile can lose access without changing the playback epoch or the active profile ID.
 * Keep only the opaque receipts. A fresh receipt for the same person cannot authorise an old result. */
internal class ServerCopyAccess(
    private val owner: PlaybackOwnerToken,
    private val profile: Any,
    private val roster: Any,
    private val boundary: Long,
) {
    fun accepts(viewer: PlaybackOwnerToken?, prepared: Any?, publication: Any?, revision: Long): Boolean =
        owner.isActive && owner === viewer && profile === prepared && roster === publication && boundary == revision

    fun isCurrent(): Boolean {
        val store = ProfileStore.sharedOrNull() ?: return false
        return accepts(MediaServerRepository.viewer(), store.preparedPlaybackAccess, store.serverCopyPublication(),
            MediaServerRepository.configurationBoundary.value)
    }
}

private fun ProfileStore.serverCopyPublication(): Any? {
    val roster = pickerRoster.value ?: return null
    return roster.comparisonAccess(profiles, active, needsPicker, roster.activeID)
}

/** Only the source picker sees this view. Do not feed it back to ranking, autoplay or provider discovery. */
@Composable
internal fun rememberSourcePicker(
    viewModel: DetailViewModel,
    detail: MetaDetail?,
    target: String?,
    state: UiState<List<StreamGroup>>,
): UiState<List<StreamGroup>> {
    if (state !is UiState.Success) return state
    val candidates = remember(state.data) {
        state.data.flatMap { it.streams.filter(StreamSource::isMediaServer) }
    }
    if (candidates.isEmpty()) return state
    val store = ProfileStore.sharedOrNull()
    val roster = store?.pickerRoster?.collectAsStateWithLifecycle()?.value
    val boundary by MediaServerRepository.configurationBoundary.collectAsStateWithLifecycle()
    val owner = MediaServerRepository.viewer()
    val prepared = store?.preparedPlaybackAccess
    val publication = store?.takeIf { it.pickerRoster.value === roster }?.serverCopyPublication()
    val access = remember(owner, prepared, publication, boundary) {
        if (owner != null && prepared != null && publication != null)
            ServerCopyAccess(owner, prepared, publication, boundary) else null
    }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    // Clear on a new target or permission. A sibling arriving in the same request must not
    // temporarily remove an admitted row or move TV focus off that file.
    val latestCandidates by rememberUpdatedState(candidates)
    var checked by remember(viewModel, detail, target, access, lifecycle) {
        mutableStateOf<List<StreamSource>?>(null)
    }
    val allowed by key(viewModel, detail, target, access, lifecycle) {
        produceState<Set<StreamSource>>(emptySet()) {
            lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                if (access?.isCurrent() != true) return@repeatOnLifecycle
                try {
                    snapshotFlow { latestCandidates }.collectLatest { candidates ->
                        val rows = viewModel.currentServerCopies(target, candidates)
                        if (access.isCurrent()) value = rows
                        checked = candidates
                    }
                } finally {
                    checked = null
                    value = emptySet()
                }
            }
        }
    }
    val visible = if (access?.isCurrent() == true) allowed else emptySet()
    val current = remember(state.data, visible) { currentSourceGroups(state.data, visible) }
    return if (current.isEmpty() && access?.isCurrent() == true && checked != candidates) UiState.Loading
        else UiState.Success(current)
}
