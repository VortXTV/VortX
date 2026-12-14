package com.vortx.android.player

import android.widget.Toast
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.media3.common.util.UnstableApi
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.downloads.DownloadCaptions
import com.vortx.android.downloads.DownloadStore
import com.vortx.android.model.Playable
import com.vortx.android.party.WatchPartyClientSession
import com.vortx.android.player.subtitles.SubtitleKind
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sources.TrackViewer
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

// Ephemeral player key. Never a provider, a remembered series choice or a timing record.
internal const val DOWNLOAD_CAPTION_KEY = "file:download-local"

internal class DownloadCaptionActions(
    val saved: Boolean,
    val busy: Boolean,
    val keep: (() -> Unit)?,
    val open: () -> Unit,
    val forget: () -> Unit,
)

@Composable
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@OptIn(UnstableApi::class)
internal fun rememberDownloadCaptions(
    playable: Playable, engine: PlayerEngine, evidence: PlaybackStartupEvidence,
    viewer: TrackViewer?, host: PlayerSubtitleTimingHost,
    selectedFile: ViewerSubtitleFile.Result.Loaded?, party: WatchPartyClientSession?,
    admit: () -> Boolean, onOpen: () -> Unit,
): DownloadCaptionActions? {
    val admission = playable.downloadedPlaybackAdmission ?: return null
    if (engine !is ExoPlayerEngine || viewer == null || viewer.epoch !== admission.ownerToken) return null
    if (evidence != PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME &&
        evidence != PlaybackStartupEvidence.SAME_MEDIA_REMOUNT) return null
    val load = engine.downloadLoad(playable) ?: return null
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val phase = party?.state?.collectAsStateWithLifecycle()?.value?.phase
    fun alone(value: WatchPartyClientSession.UiState.Phase?) = value != WatchPartyClientSession.UiState.Phase.CONNECTED &&
        value != WatchPartyClientSession.UiState.Phase.CONNECTING
    if (!alone(phase)) return null
    val rows by DownloadStore.records.collectAsStateWithLifecycle()
    val row = rows.singleOrNull { it.id == admission.recordId }?.takeIf { it.serverOriginal != null } ?: return null
    // Keep early exits in a named function. Inline key returns can leave invalid DEX calls.
    @Composable
    fun rememberActions(): DownloadCaptionActions? {
        val scope = rememberCoroutineScope()
        val admits by rememberUpdatedState(admit)
        val beforeOpen by rememberUpdatedState(onOpen)
        var storage by remember { mutableStateOf<DownloadCaptions.Slot?>(null) }
        var busy by remember { mutableStateOf(false) }

        // Used on the IO worker and each overlay tick. No disk, player calls or account locks.
        fun retained() = scope.isActive && viewer.epoch.isActive && engine.retainsDownloadLoad(load) &&
            ProfileStore.sharedOrNull()?.preparedPlaybackAccess === viewer.access &&
            DownloadStore.record(row.id) === row && alone(party?.state?.value?.phase)
        fun admitted() = retained() && engine.downloadLoad(playable) === load &&
            viewer.retainedBy(TrackViewer.current(app)) && admits()

        LaunchedEffect(Unit) {
            if (admitted()) storage = withContext(Dispatchers.IO) {
                if (retained()) DownloadCaptions.forPlayback(app.noBackupFilesDir, playable, row) else null
            }
        }
        val slot = storage ?: return null
        val expected = slot.revision.collectAsStateWithLifecycle().value
        var saved by remember(expected) { mutableStateOf<Boolean?>(null) }
        LaunchedEffect(expected) { saved = withContext(Dispatchers.IO) { retained() && slot.exists() } }
        val exists = saved ?: return null
        val mounted = remember(expected) { arrayOfNulls<PlayerSubtitleSelection>(1) }
        DisposableEffect(expected) {
            onDispose {
                val request = mounted[0]
                if (request != null && host.ui.value.isActive(DOWNLOAD_CAPTION_KEY)) {
                    if (engine.isSubtitleSelectionCurrent(request)) engine.selectSubtitleTrack(null, request)
                    host.subtitleOff()
                }
            }
        }
        fun live() = retained() && slot.revision.value === expected

        fun act(action: suspend (PlayerSubtitleSelection) -> Boolean) {
            if (busy || !live() || !admitted()) return
            val choice = engine.captureSubtitleSelection() ?: return
            busy = true
            scope.launch {
                try {
                    val success = try { action(choice) }
                    catch (cancel: CancellationException) { throw cancel }
                    catch (_: Exception) { false }
                    if (!success && admitted()) Toast.makeText(app, R.string.download_caption_failed, Toast.LENGTH_SHORT).show()
                } finally {
                    busy = false
                }
            }
        }

        val selected = selectedFile?.takeIf { it.format == ViewerSubtitleFile.Format.SRT }
        return DownloadCaptionActions(exists, busy,
            keep = selected?.let { file -> {
                if (engine.hasUnlistedPrimarySubtitle && host.ui.value.isActive(file.subtitleKey)) act { choice ->
                    withContext(Dispatchers.IO) {
                        slot.keep(file, expected) {
                            live() && engine.isSubtitlePreparationCurrent(choice) && host.ui.value.isActive(file.subtitleKey)
                        }
                    }
                }
            } },
            forget = { act { withContext(Dispatchers.IO) { slot.forget(expected, ::live) } } },
            open = { act open@{ choice ->
                val file = withContext(Dispatchers.IO) { slot.read(expected, ::live) } ?: return@open false
                val job = kotlin.coroutines.coroutineContext.job
                val source = AddonSubtitleFileClient.prepareViewerFile(file, ::live) {
                    !job.isActive || !engine.isSubtitlePreparationCurrent(choice)
                } ?: return@open false
                if (!withContext(Dispatchers.IO) { live() && slot.exists() } ||
                    !live() || !admitted() || !engine.isSubtitleSelectionCurrent(choice)) return@open false
                beforeOpen()
                val request = engine.beginSubtitleSelection() ?: return@open false
                mounted[0] = request
                fun current() = live() && admitted() && engine.isSubtitleSelectionCurrent(request)
                var opened = false
                host.mount(DOWNLOAD_CAPTION_KEY, SubtitleKind.FILE, eligible = false, record = null,
                    request = request, admit = ::current) {
                    val result = if (current()) engine.selectDownloadCaption(source, request) else null
                    opened = result?.selected == true
                    host.mountEnded(request, result)
                }
                opened
            } },
        )
    }
    return key(load, row) { rememberActions() }
}
