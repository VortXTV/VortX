package com.vortx.android.preshow

import android.view.View
import android.view.ViewGroup
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.C
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.PlayerView
import com.vortx.android.player.isOrdinaryDash
import com.vortx.android.ui.tv.prepareTrailerSource
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.job
import kotlinx.coroutines.withTimeoutOrNull

/** The explicit preview has no media session, history, audio output or independent playback controls. */
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@Composable
internal fun PreshowTrailer(visit: PreshowVisit, finish: () -> Unit) {
    val context = LocalContext.current.applicationContext
    val window = LocalWindowInfo.current
    var mounted by remember(visit) { mutableStateOf<ExoPlayer?>(null) }
    val end by rememberUpdatedState(finish)
    DisposableEffect(visit) { onDispose { visit.cancel() } }
    LaunchedEffect(visit) {
        val job = currentCoroutineContext().job
        var owned: ExoPlayer? = null
        val release = {
            job.cancel()
            owned?.let { player -> player.release() }
            Unit
        }
        if (!window.isWindowFocused || !visit.bindPreview(release)) {
            end()
            return@LaunchedEffect
        }
        try {
            val clip = withTimeoutOrNull(8_000L) { visit.resolvePreview() }
            currentCoroutineContext().ensureActive()
            if (clip != null && window.isWindowFocused && !isOrdinaryDash(clip.url) && visit.current()) {
                val ended = CompletableDeferred<Unit>()
                val player = ExoPlayer.Builder(context).build()
                owned = player
                player.volume = 0f
                player.repeatMode = Player.REPEAT_MODE_OFF
                player.trackSelectionParameters = player.trackSelectionParameters.buildUpon()
                    .setTrackTypeDisabled(C.TRACK_TYPE_AUDIO, true).build()
                player.addListener(object : Player.Listener {
                    override fun onPlaybackStateChanged(playbackState: Int) {
                        if (playbackState == Player.STATE_ENDED) ended.complete(Unit)
                    }
                    override fun onPlayerError(error: PlaybackException) { ended.complete(Unit) }
                })
                prepareTrailerSource(context, player, clip)
                mounted = player
                player.play()
                ended.await()
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // Missing media or decoder support ends only the preview. Revalidate Watch below.
        }
        currentCoroutineContext().ensureActive()
        end()
    }
    mounted?.let { player ->
        AndroidView(
            factory = { owner ->
                PlayerView(owner).apply {
                    useController = false
                    isFocusable = false
                    descendantFocusability = ViewGroup.FOCUS_BLOCK_DESCENDANTS
                    importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
                    this.player = player
                }
            },
            modifier = Modifier.fillMaxSize(),
            onRelease = { it.player = null },
        )
    }
}
