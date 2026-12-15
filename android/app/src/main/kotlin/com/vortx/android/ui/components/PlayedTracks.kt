package com.vortx.android.ui.components

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.VortXApplication
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sources.TrackViewer
import com.vortx.android.sources.VerifiedTrackFactsStore
import com.vortx.android.sources.playedAudioLabel
import com.vortx.android.ui.UiState
import com.vortx.android.ui.viewmodel.DetailViewModel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.withContext

internal class PlayedTracks(
    val viewer: TrackViewer,
    val snapshot: VerifiedTrackFactsStore.Snapshot,
    val current: () -> Boolean,
) {
    fun label(source: StreamSource): String? =
        if (source.isTorrent && snapshot.size > 0 && current()) snapshot.playedAudioLabel(source) else null
}

/** One bounded, local snapshot shared by both the source rows and the title chips. */
@Composable
internal fun rememberPlayedTracks(viewModel: DetailViewModel, shown: UiState<List<StreamGroup>>): PlayedTracks? {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val startup = app.accountSyncStartup.collectAsStateWithLifecycle().value
    val manager = (startup as? VortXApplication.AccountSyncStartup.Ready)?.manager ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val roster = profiles.pickerRoster.collectAsStateWithLifecycle().value ?: return null
    val account = manager.sessionOwnerPresentation.collectAsStateWithLifecycle().value
    if (roster.account != account || profiles.pickerRoster.value !== roster) return null
    val viewer = TrackViewer.current(app) ?: return null
    val generation = viewModel.torrentRouteGeneration
    var snapshot by remember(viewModel, viewer) { mutableStateOf(VerifiedTrackFactsStore.Snapshot.EMPTY) }
    LaunchedEffect(viewModel, viewer) {
        try {
            val store = withContext(Dispatchers.IO) { VerifiedTrackFactsStore.shared(app) }
            store.changes.collectLatest {
                val next = withContext(Dispatchers.IO) { store.snapshot(viewer.scope) }
                if (viewer.retainedBy(TrackViewer.current(app))) snapshot = next
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            snapshot = VerifiedTrackFactsStore.Snapshot.EMPTY
        }
    }
    return remember(viewModel, viewer, generation, shown, snapshot) {
        PlayedTracks(viewer, snapshot) {
            viewer.retainedBy(TrackViewer.current(app)) && viewModel.admitsPlayedTracks(viewer, generation, shown)
        }
    }
}
