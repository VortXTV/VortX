package com.vortx.android.ui.tv

import android.content.Context
import android.graphics.Color as AndroidColor
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.media3.common.AudioAttributes
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.source.MergingMediaSource
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.player.isOrdinaryDash
import com.vortx.android.trailer.TrailerAutoplay
import com.vortx.android.trailer.TrailerCoordinator
import com.vortx.android.trailer.ambientTrailerVolume
import com.vortx.android.trailer.autoplayTrailerId
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive

/// The hero owns a lightweight looping player. Its only audio opt-in is the active viewer's preview
/// setting. Manual trailers continue to use the detail screen and its separate language override.
/// Seconds of settled focus before the ambient trailer resolves. Mirrors Apple `HomeHeroTrailerModel`'s 3s
/// settle: flicking catalog-to-catalog re-arms this timer, so only the item the viewer lands on resolves.
internal const val HERO_TRAILER_DWELL_MS = 3_000L

/// Cross-fade duration for revealing the clip over the still backdrop. Mirrors Apple's 0.6s reveal.
private const val HERO_TRAILER_FADE_MS = 600

/** The calling layer keys the entire subtree on viewer, focused title, trailer id and filters. */
@Composable
internal fun rememberHeroTrailerPlayable(
    item: MetaItem,
    options: TrailerAutoplay,
    language: String,
    phone: Boolean,
): Playable? {
    if (LocalTvAmbientShowing.current) return null
    val context = LocalContext.current.applicationContext
    var playable by remember { mutableStateOf<Playable?>(null) }
    LaunchedEffect(Unit) {
        delay(HERO_TRAILER_DWELL_MS)
        try {
            val ytId = autoplayTrailerId(item, options, language, discoverMissing = phone) ?: return@LaunchedEffect
            currentCoroutineContext().ensureActive()
            val resolved = TrailerCoordinator.trailerPlayable(
                context = context,
                youTubeId = ytId,
                title = item.name,
                imdbId = item.id.takeIf { it.startsWith("tt") },
                year = item.year,
                mediaType = item.type.id,
                autoplay = true,
            )
            currentCoroutineContext().ensureActive()
            playable = resolved
        } catch (cancellation: CancellationException) {
            throw cancellation
        } catch (_: Exception) {
            // Keep the artwork when either the catalogue or the playback route is unavailable.
        }
    }
    return playable
}

/// The looping, chromeless ambient trailer surface. Fades in over the still backdrop once the first
/// frame decodes; a load error keeps it hidden so the still art (and its Ken Burns) stays. Non-interactive.
@OptIn(UnstableApi::class)
@Composable
internal fun TvHeroAmbientTrailer(
    playable: Playable,
    sound: Boolean,
    muted: Boolean,
    volume: Double,
    reducedMotion: Boolean,
    modifier: Modifier = Modifier,
) {
    if (isOrdinaryDash(playable.url)) return
    val context = LocalContext.current
    val colors = VortXTheme.colors
    var showClip by remember(playable.url) { mutableStateOf(false) }
    var failed by remember(playable.url) { mutableStateOf(false) }

    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val player = remember(playable.url, lifecycle) { buildAmbientTrailerPlayer(context, playable) }
    DisposableEffect(player, lifecycle) {
        // A paused activity may not receive a Compose frame. Stop audio immediately on the event.
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) {
                player.volume = 0f
                player.pause()
            }
        }
        lifecycle.addObserver(observer)
        val listener = object : Player.Listener {
            override fun onRenderedFirstFrame() {
                showClip = true
            }

            override fun onPlayerError(error: PlaybackException) {
                failed = true
            }
        }
        player.addListener(listener)
        onDispose {
            lifecycle.removeObserver(observer)
            player.removeListener(listener)
            player.release()
        }
    }

    LaunchedEffect(player, sound, muted, volume, showClip, failed) {
        val visible = showClip && !failed && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
        val output = ambientTrailerVolume(sound, visible, muted, volume)
        player.setAudioAttributes(AudioAttributes.DEFAULT, output > 0f)
        player.volume = output
    }

    // Reveal alpha: instant when reduced motion, else a soft cross-fade. Hidden until the first frame and
    // dropped back to 0 on a load failure, so a missing/slow/dead clip never leaves a black band.
    val revealAlpha = if (showClip && !failed) 1f else 0f
    val fadeSpec = if (reducedMotion) snap<Float>() else tween(HERO_TRAILER_FADE_MS)
    val animatedAlpha by animateFloatAsState(
        targetValue = revealAlpha,
        animationSpec = fadeSpec,
        label = "heroTrailerReveal",
    )

    Box(modifier) {
        AndroidView(
            factory = { ctx ->
                PlayerView(ctx).apply {
                    useController = false
                    isFocusable = false
                    isClickable = false
                    descendantFocusability = android.view.ViewGroup.FOCUS_BLOCK_DESCENDANTS
                    resizeMode = AspectRatioFrameLayout.RESIZE_MODE_ZOOM
                    // Transparent before the first frame so the still backdrop shows through, never a black slab.
                    setShutterBackgroundColor(AndroidColor.TRANSPARENT)
                    setBackgroundColor(AndroidColor.TRANSPARENT)
                    this.player = player
                }
            },
            update = { it.player = player },
            modifier = Modifier.fillMaxSize().alpha(animatedAlpha),
        )
        // A deeper scrim tuned for moving art (a clip has bright motion the still art does not), so the
        // logo / meta / synopsis painted ABOVE this layer stay legible once it fades in. Mirrors the extra
        // top + left scrim Apple's `TVInHeroTrailerView` carries.
        Box(
            Modifier
                .fillMaxSize()
                .alpha(animatedAlpha)
                .background(
                    Brush.verticalGradient(
                        0.0f to colors.canvas.copy(alpha = 0.35f),
                        0.45f to Color.Transparent,
                        0.80f to colors.canvas.copy(alpha = 0.55f),
                        1.0f to colors.canvas,
                    ),
                ),
        )
        Box(
            Modifier
                .fillMaxSize()
                .alpha(animatedAlpha)
                .background(
                    Brush.horizontalGradient(
                        0f to colors.canvas.copy(alpha = 0.6f),
                        0.6f to Color.Transparent,
                    ),
                ),
        )
    }
}

/// Build a lightweight looping [ExoPlayer] for the ambient clip. Mirrors the media-source
/// construction in [com.vortx.android.player.ExoPlayerEngine.load]: an adaptive client-resolved trailer is a
/// video + audio merge over a UA-locked data source; a muxed / worker trailer is a single stream (with its
/// UA when set). Starts silent until the first frame. Decorative playback never scrobbles.
@OptIn(UnstableApi::class)
private fun buildAmbientTrailerPlayer(context: Context, playable: Playable): ExoPlayer {
    val appContext = context.applicationContext
    val player = ExoPlayer.Builder(appContext).setHandleAudioBecomingNoisy(true).build().apply {
        volume = 0f
        repeatMode = Player.REPEAT_MODE_ALL
        playWhenReady = true
    }
    val ua = playable.userAgent?.takeIf { it.isNotEmpty() }
    when {
        playable.audioUrl != null -> {
            // Adaptive (video-only + audio-only) client trailer: merge both legs over one UA-locked source
            // (the UA/URL lockstep googlevideo requires; both legs are already the loopback range-proxy URLs).
            val http = DefaultHttpDataSource.Factory().apply {
                ua?.let { setUserAgent(it) }
                setAllowCrossProtocolRedirects(true)
            }
            val video = ProgressiveMediaSource.Factory(http)
                .createMediaSource(MediaItem.fromUri(playable.url))
            val audio = ProgressiveMediaSource.Factory(http)
                .createMediaSource(MediaItem.fromUri(playable.audioUrl))
            player.setMediaSource(MergingMediaSource(video, audio))
        }

        ua != null -> {
            // Muxed client trailer (single proxied url) still needs the minting UA as the raw-URL fallback.
            val http = DefaultHttpDataSource.Factory().apply {
                setUserAgent(ua)
                setAllowCrossProtocolRedirects(true)
            }
            player.setMediaSource(
                DefaultMediaSourceFactory(appContext)
                    .setDataSourceFactory(http)
                    .createMediaSource(MediaItem.fromUri(playable.url)),
            )
        }

        else -> {
            // Worker-fallback trailer: a clean single remote stream, no special UA.
            player.setMediaItem(MediaItem.fromUri(playable.url))
        }
    }
    player.prepare()
    return player
}
