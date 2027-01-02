package com.vortx.android.ui.tv

import android.content.Context
import android.graphics.Color as AndroidColor
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.ViewTreeObserver
import android.view.WindowManager
import android.view.accessibility.AccessibilityManager
import android.widget.FrameLayout
import android.widget.PopupWindow
import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.source.MergingMediaSource
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import com.vortx.android.MainActivity
import com.vortx.android.R
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.player.isOrdinaryDash
import com.vortx.android.trailer.PreviewExpansion
import com.vortx.android.trailer.PreviewFocal
import com.vortx.android.trailer.PreviewFraming
import com.vortx.android.trailer.PreviewTarget
import com.vortx.android.trailer.previewFrame
import com.vortx.android.trailer.resolveAfterDwell
import com.vortx.android.trailer.TrailerAutoplay
import com.vortx.android.trailer.TrailerCoordinator
import com.vortx.android.trailer.TrailerPictureProgress
import com.vortx.android.trailer.previewVolume
import com.vortx.android.trailer.observeTrailerIdle
import com.vortx.android.trailer.autoplayTrailerId
import com.vortx.android.ui.prefs.currentVisualEffects
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeoutOrNull

/** Only Home and Discover fade their page behind an idle preview. */
internal class HeroTrailerChrome(val fadesPage: Boolean) {
    var preparing by mutableStateOf(false)
    var playing by mutableStateOf(false)
    var idle by mutableStateOf(false)
    var presented by mutableStateOf(false)
    var expand by mutableStateOf<(() -> Boolean)?>(null)
}

@Composable
internal fun ExpandPreview(chrome: HeroTrailerChrome, modifier: Modifier, tv: Boolean = false) {
    if (!chrome.playing) return
    val expand = chrome.expand ?: return
    val click: () -> Unit = { if (!expand()) chrome.idle = false }
    val label = stringResource(R.string.preview_expand)
    if (tv) {
        TvFilterChip(stringResource(R.string.preview_expand_tv), selected = false, onClick = click, modifier = modifier,
            leadingIcon = VortXIcons.playRectangle, stateDescription = label)
    } else {
        IconButton(onClick = click,
            modifier = modifier.size(48.dp).background(VortXTheme.colors.control, CircleShape)) {
            Icon(VortXIcons.playRectangle, contentDescription = label, tint = VortXTheme.colors.textPrimary)
        }
    }
}

/** Keep animation frame reads on the layer. A wake or interruption restores contrast at once. */
@Composable
internal fun Modifier.trailerOverlay(chrome: HeroTrailerChrome): Modifier {
    if (!chrome.playing) return this
    val idle = chrome.presented
    val animate = currentVisualEffects().ambientMotion
    val opacity = animateFloatAsState(
        targetValue = if (idle) 0f else 1f,
        animationSpec = if (idle && animate) tween(400) else snap(),
        label = "trailerOverlay",
    )
    return graphicsLayer { alpha = opacity.value }
}

@androidx.annotation.OptIn(UnstableApi::class)
@Composable
private fun TrailerIdleMonitor(
    chrome: HeroTrailerChrome,
    player: ExoPlayer,
    inline: PlayerView,
    target: PreviewTarget,
    expansion: PreviewExpansion,
    framing: PreviewFraming,
    focal: PreviewFocal,
    video: VideoSize,
    admitted: () -> Boolean,
) {
    val activity = LocalActivity.current ?: return
    val (input, keys) = when (activity) {
        is MainActivity -> activity.previewInput to activity.previewWake
        is TvActivity -> activity.previewInput to activity.previewWake
        else -> return
    }
    val current by rememberUpdatedState(admitted)
    fun live() = !activity.isFinishing && !activity.isDestroyed && !player.isReleased &&
        player.isPlaying && inline.isAttachedToWindow && current()
    DisposableEffect(player, keys, inline) {
        val expand: () -> Boolean = {
            live() && inline.player === player && expansion.request(player, chrome.playing, player.volume)
        }
        chrome.expand = expand
        keys.expand = expand
        onDispose {
            if (keys.expand === expand) keys.expand = null
            if (chrome.expand === expand) chrome.expand = null
            expansion.dismiss()
        }
    }
    val manager = remember(activity) { activity.getSystemService(AccessibilityManager::class.java) }
    var accessible by remember(manager) { mutableStateOf(manager?.isEnabled != false) }
    DisposableEffect(manager) {
        val listener = AccessibilityManager.AccessibilityStateChangeListener { accessible = it }
        manager?.addAccessibilityStateChangeListener(listener)
        accessible = manager?.isEnabled != false
        onDispose { manager?.removeAccessibilityStateChangeListener(listener) }
    }
    if (!accessible && target != PreviewTarget.EXPANDED) {
        LaunchedEffect(chrome, input, player) { observeTrailerIdle(input) { chrome.idle = it } }
    }
    if (target == PreviewTarget.INLINE || (target == PreviewTarget.BACKDROP && accessible) || !live()) return

    // Only an explicit action enters Fit. Idle keeps the existing non-focusable backdrop and wake
    // behavior on both hosts. Neither mode opens a new player or seeks the current one.
    val wake: () -> Unit = {
        if (!player.isReleased) player.volume = 0f
        expansion.dismiss()
        chrome.idle = false
        input.tryEmit(Unit)
    }
    BackHandler(onBack = wake)
    val viewport = remember(player, target) { PreviewViewport(activity) }
    SideEffect {
        viewport.frame(video, if (target == PreviewTarget.EXPANDED) PreviewFraming.FIT else framing, focal)
    }
    DisposableEffect(player, inline, keys, viewport) {
        if (!live() || inline.player !== player) {
            wake()
            return@DisposableEffect onDispose {}
        }
        val full = viewport.video
        viewport.contentDescription = activity.getString(R.string.preview_collapse)
        viewport.setOnClickListener { wake() }
        val window = PopupWindow(viewport, ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT, false)
        window.isClippingEnabled = false
        window.setTouchInterceptor { _, event ->
            if (event.actionMasked == MotionEvent.ACTION_DOWN) wake()
            true
        }
        viewport.setOnGenericMotionListener { _, _ -> wake(); true }
        if (target == PreviewTarget.BACKDROP) viewport.setOnHoverListener { _, _ -> wake(); true }
        try {
            window.showAtLocation(inline, Gravity.FILL, 0, 0)
        } catch (_: WindowManager.BadTokenException) {
            wake()
            return@DisposableEffect onDispose {}
        }
        PlayerView.switchTargetView(player, inline, full)
        keys.wake = wake
        chrome.presented = true
        onDispose {
            if (keys.wake === wake) keys.wake = null
            chrome.presented = false
            if (!player.isReleased) {
                player.volume = 0f
                PlayerView.switchTargetView(player, full, inline)
            }
            window.dismiss()
        }
    }
}

/** Size the video child itself so crop and focal position work with a SurfaceView as well as textures. */
@androidx.annotation.OptIn(UnstableApi::class)
private class PreviewViewport(context: Context) : FrameLayout(context) {
    val video = PlayerView(context).apply {
        useController = false
        isFocusable = false
        isClickable = false
        descendantFocusability = ViewGroup.FOCUS_BLOCK_DESCENDANTS
        importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT
        setShutterBackgroundColor(AndroidColor.BLACK)
    }
    private var aspect = 0.0
    private var framing = PreviewFraming.FILL
    private var focal = PreviewFocal.CENTER
    private var bounds = previewFrame(0, 0, aspect, framing, focal)

    init {
        clipChildren = true
        setBackgroundColor(AndroidColor.BLACK)
        addView(video)
    }

    fun frame(size: VideoSize, mode: PreviewFraming, position: PreviewFocal) {
        val ratio = if (size.height > 0) size.width.toDouble() * size.pixelWidthHeightRatio / size.height else 0.0
        if (aspect == ratio && framing == mode && focal == position) return
        aspect = ratio
        framing = mode
        focal = position
        requestLayout()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val w = MeasureSpec.getSize(widthMeasureSpec)
        val h = MeasureSpec.getSize(heightMeasureSpec)
        setMeasuredDimension(w, h)
        bounds = previewFrame(w, h, aspect, framing, focal)
        video.measure(MeasureSpec.makeMeasureSpec(bounds.width, MeasureSpec.EXACTLY),
            MeasureSpec.makeMeasureSpec(bounds.height, MeasureSpec.EXACTLY))
    }

    override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
        video.layout(bounds.x, bounds.y, bounds.x + bounds.width, bounds.y + bounds.height)
    }
}

/// Cross-fade duration for revealing the clip over the still backdrop. Mirrors Apple's 0.6s reveal.
private const val HERO_TRAILER_FADE_MS = 600

/** Keep the phone carousel on this title during the bounded lookup and first render. */
@Composable
private fun HoldHeroRotation(chrome: HeroTrailerChrome) {
    DisposableEffect(chrome) {
        chrome.preparing = true
        onDispose { chrome.preparing = false }
    }
}

/** The calling layer keys the entire subtree on viewer, focused title, trailer id and filters. */
@Composable
internal fun rememberHeroTrailerPlayable(
    item: MetaItem,
    options: TrailerAutoplay,
    language: String,
    chrome: HeroTrailerChrome,
    admitted: () -> Boolean,
): Playable? {
    if (LocalTvAmbientShowing.current) return null
    val context = LocalContext.current.applicationContext
    var playable by remember { mutableStateOf<Playable?>(null) }
    val current by rememberUpdatedState(admitted)
    var resolving by remember { mutableStateOf(true) }
    if (resolving) HoldHeroRotation(chrome)
    LaunchedEffect(options.delay) {
        try {
            playable = withTimeoutOrNull(options.delay.millis + 15_000L) {
                resolveAfterDwell(options.delay, { current() }, {
                    autoplayTrailerId(item, options, language, discoverMissing = true, current = { current() })
                }) { ytId ->
                    TrailerCoordinator.trailerPlayable(
                        context = context,
                        youTubeId = ytId,
                        title = item.name,
                        imdbId = item.id.takeIf { it.startsWith("tt") },
                        year = item.year,
                        mediaType = item.type.id,
                        autoplay = true,
                    )
                }
            }
        } catch (cancellation: CancellationException) {
            throw cancellation
        } catch (_: Exception) {
            // Keep the artwork when either the catalogue or the playback route is unavailable.
        } finally {
            resolving = false
        }
    }
    return playable
}

/// Reveal the ambient clip only after its picture advances. Failure or end restores the artwork.
@androidx.annotation.OptIn(UnstableApi::class)
@Composable
internal fun TvHeroAmbientTrailer(
    playable: Playable,
    sound: Boolean,
    framing: PreviewFraming,
    focal: PreviewFocal,
    admitted: () -> Boolean,
    muted: Boolean,
    volume: Double,
    chrome: HeroTrailerChrome,
    reducedMotion: Boolean,
    modifier: Modifier = Modifier,
) {
    if (isOrdinaryDash(playable.url)) return
    val context = LocalContext.current
    val colors = VortXTheme.colors
    val host = LocalView.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val current by rememberUpdatedState(admitted)
    val player = remember(playable.url, playable.audioUrl, playable.userAgent, lifecycle, chrome, host) {
        buildAmbientTrailerPlayer(context, playable)
    }
    val expansion = remember(player) { PreviewExpansion(player, chrome.fadesPage) }
    val viewport = remember(player) { PreviewViewport(context) }
    val inline = viewport.video
    var video by remember(player) { mutableStateOf(VideoSize.UNKNOWN) }
    var firstFrame by remember(player) { mutableStateOf(false) }
    var showClip by remember(player) { mutableStateOf(false) }
    var failed by remember(player) { mutableStateOf(false) }
    var ended by remember(player) { mutableStateOf(false) }
    var hasAudio by remember(player) { mutableStateOf(false) }
    if (!showClip && !failed && !ended) HoldHeroRotation(chrome)
    DisposableEffect(player, lifecycle, host) {
        inline.player = player
        fun stop() {
            player.volume = 0f
            player.pause()
            chrome.playing = false
            chrome.idle = false
            expansion.dismiss()
        }
        // A covered or paused activity need not receive a Compose frame.
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) stop()
        }
        val focusObserver = ViewTreeObserver.OnWindowFocusChangeListener { if (!it) stop() }
        val tree = host.viewTreeObserver
        tree.addOnWindowFocusChangeListener(focusObserver)
        lifecycle.addObserver(observer)
        val listener = object : Player.Listener {
            override fun onVideoSizeChanged(videoSize: VideoSize) { video = videoSize }

            override fun onRenderedFirstFrame() { firstFrame = true }

            override fun onPlayerError(error: PlaybackException) { failed = true }

            override fun onEvents(player: Player, events: Player.Events) {
                if (!current()) {
                    stop()
                    return
                }
                ended = player.playbackState == Player.STATE_ENDED
                hasAudio = player.currentTracks.isTypeSelected(C.TRACK_TYPE_AUDIO)
                if (failed || ended || !player.isPlaying || !player.currentTracks.isTypeSelected(C.TRACK_TYPE_VIDEO)) {
                    chrome.playing = false
                    chrome.idle = false
                    player.volume = 0f
                }
            }
        }
        player.addListener(listener)
        if (current()) {
            player.prepare()
            player.playWhenReady = true
        }
        onDispose {
            expansion.retire()
            chrome.playing = false
            chrome.idle = false
            lifecycle.removeObserver(observer)
            if (tree.isAlive) tree.removeOnWindowFocusChangeListener(focusObserver)
            player.removeListener(listener)
            player.volume = 0f
            inline.player = null
            player.release()
        }
    }

    LaunchedEffect(player) {
        val progress = TrailerPictureProgress(preview = true)
        while (!player.isReleased && !ended && !failed && current()) {
            val count = if (firstFrame && player.isPlaying && player.currentTracks.isTypeSelected(C.TRACK_TYPE_VIDEO)) {
                player.videoDecoderCounters?.let { counters ->
                    counters.ensureUpdated()
                    counters.renderedOutputBufferCount.toLong()
                }
            } else null
            val action = progress.sample(
                android.os.SystemClock.elapsedRealtime(), player.currentPosition, count,
                buffering = player.playbackState == Player.STATE_BUFFERING,
            )
            chrome.playing = action == TrailerPictureProgress.Action.MOVING
            if (chrome.playing) {
                showClip = true
            } else {
                chrome.idle = false
                player.volume = 0f
                if (action == TrailerPictureProgress.Action.STOP) {
                    failed = true
                    player.stop()
                    break
                }
            }
            delay(500L)
        }
    }

    val playing = chrome.playing && !reducedMotion
    val target = expansion.target(playing, chrome.idle)
    val allowed = previewVolume(playing, chrome.idle || target == PreviewTarget.EXPANDED,
        hasAudio, sound, muted, volume)
    if (playing) TrailerIdleMonitor(chrome, player, inline, target, expansion, framing, focal, video, admitted)
    val output = expansion.volume(target, chrome.presented, allowed)
    LaunchedEffect(player, output, chrome.presented, ended) {
        val actual = if (current() && player.isPlaying && chrome.playing && !ended && !failed) output else 0f
        player.setAudioAttributes(AudioAttributes.DEFAULT, actual > 0f)
        player.volume = actual
    }

    // Reveal alpha: instant when reduced motion, else a soft cross-fade. Hidden until the first frame and
    // dropped back to 0 on a load failure, so a missing/slow/dead clip never leaves a black band.
    val revealAlpha = if (showClip && !failed && !ended) 1f else 0f
    val fadeSpec = if (reducedMotion || !currentVisualEffects().ambientMotion) snap<Float>() else tween(HERO_TRAILER_FADE_MS)
    val animatedAlpha by animateFloatAsState(
        targetValue = revealAlpha,
        animationSpec = fadeSpec,
        label = "heroTrailerReveal",
    )

    Box(modifier) {
        androidx.compose.runtime.key(inline) {
            AndroidView(factory = { viewport }, update = { it.frame(video, framing, focal) },
                modifier = Modifier.fillMaxSize().alpha(animatedAlpha))
        }
        // A deeper scrim tuned for moving art (a clip has bright motion the still art does not), so the
        // logo / meta / synopsis painted ABOVE this layer stay legible once it fades in. Mirrors the extra
        // top + left scrim Apple's `TVInHeroTrailerView` carries.
        Box(
            Modifier
                .fillMaxSize()
                .alpha(animatedAlpha)
                .trailerOverlay(chrome)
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
                .trailerOverlay(chrome)
                .background(
                    Brush.horizontalGradient(
                        0f to colors.canvas.copy(alpha = 0.6f),
                        0.6f to Color.Transparent,
                    ),
                ),
        )
    }
}

/// Build a lightweight one-shot [ExoPlayer] for the ambient clip. Mirrors the media-source
/// construction in [com.vortx.android.player.ExoPlayerEngine.load]: an adaptive client-resolved trailer is a
/// video + audio merge over a UA-locked data source; a muxed / worker trailer is a single stream (with its
/// UA when set). Starts silent until the first frame. Decorative playback never scrobbles.
@androidx.annotation.OptIn(UnstableApi::class)
private fun buildAmbientTrailerPlayer(context: Context, playable: Playable): ExoPlayer {
    val appContext = context.applicationContext
    val player = ExoPlayer.Builder(appContext).setHandleAudioBecomingNoisy(true).build().apply {
        volume = 0f
        repeatMode = Player.REPEAT_MODE_OFF
        playWhenReady = false
    }
    // Wait for the visible, current preview to install its listeners before preparing.
    setTrailerSource(appContext, player, playable)
    return player
}

@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
internal fun prepareTrailerSource(appContext: Context, player: ExoPlayer, playable: Playable) {
    setTrailerSource(appContext, player, playable)
    player.prepare()
}

@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
private fun setTrailerSource(appContext: Context, player: ExoPlayer, playable: Playable) {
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
}
