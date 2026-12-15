package com.vortx.android.player

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.LifecycleOwner
import com.vortx.android.mediaserver.JellyfinCaptionRead
import com.vortx.android.mediaserver.JellyfinOutput
import com.vortx.android.mediaserver.JellyfinTextTrack
import com.vortx.android.mediaserver.MediaServerPlayback
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

internal data class JellyfinTextEvidence(val load: Any, val output: JellyfinOutput, val selection: PlayerSubtitleSelection)

/** The sheet owns preparation only. Once accepted, the file's lease still guards every redraw. */
internal suspend fun prepareJellyfinText(file: ViewerSubtitleFile.Result.Loaded, operation: JellyfinCaptionRead,
    permitsUse: () -> Boolean): PlayerAddonSubtitleSource? {
    val preparation = currentCoroutineContext()
    return AddonSubtitleFileClient.prepareViewerFile(file, permitsUse) {
        !preparation.isActive || !operation.current()
    }
}

/** Opening the player or browsing More never negotiates. A track pick authorises one text request. */
internal class JellyfinTextChoice(
    private val lease: MediaServerPlayback,
    private val playback: () -> JellyfinTextEvidence?,
    private val capture: (JellyfinTextEvidence) -> (() -> Boolean)?,
    private val mount: suspend (ViewerSubtitleFile.Result.Loaded, PlayerAddonSubtitleSource) -> Boolean,
) {
    private var original: JellyfinTextEvidence? = null
    private var pending: JellyfinCaptionRead? = null
    private var job: Job? = null
    private var rows by mutableStateOf<List<JellyfinTextTrack>>(emptyList())
    var loading by mutableStateOf(false)
        private set

    fun available() = playback()?.let { lease.canCheckText(it.output) } == true

    fun check(scope: CoroutineScope): Boolean {
        if (pending != null) return false
        val proof = playback()?.takeIf { lease.canCheckText(it.output) } ?: return false
        val operation = JellyfinCaptionRead(capture(proof) ?: return false)
        if (!operation.current()) return false
        pending = operation
        original = proof
        loading = true
        job = scope.launch {
            val found = lease.jellyfinTextTracks(proof.output, operation)
            if (pending === operation) {
                rows = found.takeIf { current(operation) }.orEmpty()
                loading = false
            }
        }
        return true
    }

    private fun current(read: JellyfinCaptionRead) =
        read === pending && read.current() && lease.active() && playback() == original

    fun preview() = rows.takeIf { pending?.let(::current) == true }.orEmpty()

    fun choose(scope: CoroutineScope, track: JellyfinTextTrack, selected: () -> Unit) {
        val operation = pending ?: return
        val proof = original ?: return
        if (loading || rows.none { it === track } || !current(operation)) return
        loading = true
        job = scope.launch {
            try {
                val file = lease.jellyfinTextFile(proof.output, operation, track) ?: return@launch
                if (!current(operation)) return@launch
                // Parsing may refuse a file the plain-text reader accepted. Keep the previous
                // selection until the actual overlay is ready. Only the lease survives the sheet.
                val prepared = prepareJellyfinText(file, operation, lease::active) ?: return@launch
                if (isActive && current(operation) && prepared.isCurrent() && mount(file, prepared)) selected()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Only a verified text overlay is eligible. Never retry using a delivery URL.
            } finally {
                if (pending === operation) {
                    rows = emptyList()
                    loading = false
                }
            }
        }
    }

    fun dismiss() {
        pending?.cancel()
        pending = null
        original = null
        job?.cancel()
        job = null
        rows = emptyList()
        loading = false
    }
}

@Composable
internal fun RetireJellyfinText(choice: JellyfinTextChoice?, owner: LifecycleOwner, unavailable: Boolean) {
    if (choice == null) return
    DisposableEffect(choice, owner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP || event == Lifecycle.Event.ON_DESTROY) choice.dismiss()
        }
        owner.lifecycle.addObserver(observer)
        onDispose {
            owner.lifecycle.removeObserver(observer)
            choice.dismiss()
        }
    }
    LaunchedEffect(choice, unavailable) { if (unavailable) choice.dismiss() }
}
