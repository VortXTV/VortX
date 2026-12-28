package com.vortx.android.player

import android.os.SystemClock
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.*
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.LifecycleEventEffect
import coil3.compose.AsyncImage
import coil3.request.CachePolicy
import coil3.request.ImageRequest
import com.vortx.android.R
import com.vortx.android.model.Episode
import com.vortx.android.ui.theme.*
import kotlinx.coroutines.delay

/** Keep the viewer's pause across a transition from rolling credits to a confirmed EOF. */
internal class EpisodeEndInteraction {
    var paused by mutableStateOf(false)
}

@Composable
internal fun UpNextOverlay(
    episode: Episode,
    tv: Boolean,
    current: () -> Boolean,
    onPlayNow: () -> Unit,
    onCancel: () -> Unit,
    onAutoAdvance: (() -> Unit)? = null,
    onChooseSource: (() -> Unit)? = null,
    onPauseCredits: (() -> Unit)? = null,
    onRetire: () -> Unit = onCancel,
    interactive: Boolean = true,
    interaction: EpisodeEndInteraction = remember { EpisodeEndInteraction() },
    offer: Any? = null,
    onKeepCredits: () -> Unit = {}, onSkipCredits: (() -> Unit)? = null, skipSeconds: Int? = null,
) = key(episode, offer, onPauseCredits != null) {
    val context = LocalContext.current.applicationContext
    val epoch = remember { PlaybackOwnerEpoch.capture() }
    val viewer = remember { CaptionViewer.current(context) }
    val (options, protected) = episodeEndOptions(viewer)
    EpisodeEndPrompt(
        preview = options.preview(episode, protected), options = options, tv = tv, interactive = interactive,
        current = { epoch != null && PlaybackOwnerEpoch.isCurrent(epoch) && viewer == CaptionViewer.current(context) && current() },
        onPlayNow = onPlayNow, onCancel = onCancel, onAutoAdvance = onAutoAdvance, onChooseSource = onChooseSource,
        onPauseCredits = onPauseCredits, onRetire = onRetire, interaction = interaction, onKeepCredits = onKeepCredits,
        onSkipCredits = onSkipCredits, skipSeconds = skipSeconds,
    )
}

/** All activation routes, including system Back and expiry, compete for the same one-shot choice. */
@Composable
internal fun EpisodeEndPrompt(
    preview: EpisodeEndPreview, options: EpisodeEndOptions, tv: Boolean, current: () -> Boolean,
    onPlayNow: () -> Unit, onCancel: () -> Unit, onAutoAdvance: (() -> Unit)?, onChooseSource: (() -> Unit)?,
    onPauseCredits: (() -> Unit)?, onRetire: () -> Unit, onKeepCredits: () -> Unit,
    interactive: Boolean = true, interaction: EpisodeEndInteraction = remember { EpisodeEndInteraction() },
    onSkipCredits: (() -> Unit)? = null, skipSeconds: Int? = null,
) {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val phase by lifecycle.currentStateFlow.collectAsState()
    val credits = onPauseCredits != null
    val clock = remember { EpisodeEndClock() }
    var paused by interaction::paused
    // A fresh target always requires a fresh confirmation, even across the final credits frame.
    var confirming by remember { mutableStateOf(false) }
    var seconds by remember { mutableIntStateOf(6) }
    var retired by remember { mutableStateOf(false) }
    val active by rememberUpdatedState(current)
    val interactiveNow by rememberUpdatedState(interactive)
    val retire by rememberUpdatedState(onRetire)
    val autoplay by rememberUpdatedState(onAutoAdvance)
    val playable by rememberUpdatedState(interactive && options.autoplay && !credits && !confirming && !paused)
    fun resumed() = lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
    fun admitted() = !retired && active()
    fun invalidate() {
        if (retired) return
        retired = true
        clock.claim(EndChoice.CANCEL, false)
        retire()
    }
    fun choose(choice: EndChoice, action: () -> Unit) {
        if (!interactiveNow || !resumed() || (choice == EndChoice.AUTO && (!playable || paused || confirming))) return
        if (!admitted()) return invalidate()
        if (clock.claim(choice, true)) {
            retired = true
            action()
        }
    }
    LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) {
        if (options.autoplay) paused = true
    }
    DisposableEffect(clock) { onDispose { clock.claim(EndChoice.CANCEL, false) } }
    LaunchedEffect(clock, phase, playable) {
        clock.tick(SystemClock.elapsedRealtime(), false)
        if (!resumed()) return@LaunchedEffect
        while (!retired) {
            if (!admitted()) {
                invalidate()
                break
            }
            val running = playable && resumed() && !paused && !confirming
            seconds = clock.tick(SystemClock.elapsedRealtime(), running)
            if (running && seconds == 0) {
                autoplay?.let { choose(EndChoice.AUTO, it) }
                break
            }
            delay(250)
        }
    }
    if (!interactive || retired || phase != Lifecycle.State.RESUMED || !admitted()) return
    val status = when {
        !options.autoplay -> stringResource(R.string.episode_end_autoplay_off)
        paused -> stringResource(R.string.episode_end_paused)
        credits -> stringResource(R.string.episode_end_after_credits)
        options.countdown -> pluralStringResource(R.plurals.episode_end_remaining, seconds, seconds)
        else -> stringResource(R.string.episode_end_autoplay_pending)
    }
    fun dismiss() {
        if (confirming) confirming = false else choose(EndChoice.CANCEL) {
            if (credits) onKeepCredits()
            onCancel()
        }
    }
    fun pause() {
        if (credits && admitted()) onPauseCredits() else if (!credits && options.autoplay && !confirming) paused = !paused
    }
    Dialog(onDismissRequest = ::dismiss, properties = DialogProperties(
        usePlatformDefaultWidth = false, securePolicy = SecureFlagPolicy.SecureOn,
    )) {
        val focus = remember { FocusRequester() }
        val shape = RoundedCornerShape(16.dp)
        val compact = options.compact
        Box(Modifier.fillMaxSize().safeDrawingPadding().padding(if (tv) 32.dp else 12.dp), Alignment.BottomEnd) {
            Column(
                Modifier.widthIn(max = if (compact) 388.dp else 520.dp)
                    .vortxGlass(shape, fill = Color(0xF51B1B22), shadow = VortXGlass.Shadow.panel)
                    .verticalScroll(rememberScrollState()).padding(if (compact) 12.dp else 18.dp)
                    .onPreviewKeyEvent {
                        if (it.key == Key.Escape) {
                            if (it.type == KeyEventType.KeyUp) dismiss()
                            true
                        } else if (it.key != Key.MediaPlayPause && it.key != Key.Spacebar || confirming) false
                        else {
                            if (it.type == KeyEventType.KeyUp && admitted()) pause()
                            true
                        }
                    },
                verticalArrangement = Arrangement.spacedBy(if (compact) 6.dp else 10.dp),
            ) {
                if (confirming) {
                    Text(stringResource(R.string.episode_end_confirm_source, preview.season, preview.episode),
                        Modifier.semantics { heading() }, color = Color.White, fontSize = 18.sp)
                } else {
                    EpisodeEndDetails(preview, compact)
                    Text(status, color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.Medium,
                        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                }
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    if (confirming) {
                        EndAction(R.string.episode_end_return, Modifier.focusRequester(focus), click = ::dismiss)
                        EndAction(R.string.episode_end_open_sources, primary = true) {
                            onChooseSource?.let { choose(EndChoice.SOURCES, it) }
                        }
                    } else {
                        EndAction(R.string.episode_end_play, primary = true) { choose(EndChoice.PLAY, onPlayNow) }
                        if (onChooseSource != null) EndAction(R.string.episode_end_choose_source) {
                            if (admitted()) {
                                if (credits) onKeepCredits()
                                paused = true
                                confirming = true
                            } else invalidate()
                        }
                        if (credits && onSkipCredits == null && skipSeconds != null) {
                            val label = if (options.countdown) stringResource(R.string.intro_prompt_cancel_timer, skipSeconds)
                                else stringResource(R.string.player_skip_credits_cancel)
                            EndAction(R.string.player_skip_credits_cancel, text = label, click = ::dismiss)
                        }
                        if (credits && onSkipCredits != null) {
                            val skip = when {
                                skipSeconds == null -> stringResource(R.string.player_skip_credits)
                                options.countdown -> stringResource(R.string.player_skip_credits_timer, skipSeconds)
                                else -> stringResource(R.string.episode_end_skip_pending)
                            }
                            EndAction(R.string.player_skip_credits, text = skip) {
                                if (admitted()) onSkipCredits()
                            }
                        }
                        if (credits || options.autoplay) EndAction(when {
                            credits -> R.string.episode_end_pause_video
                            paused -> R.string.episode_end_resume
                            else -> R.string.episode_end_pause
                        }, click = ::pause)
                        EndAction(if (credits) R.string.episode_end_watch_credits else R.string.episode_end_cancel,
                            Modifier.focusRequester(focus), click = ::dismiss)
                    }
                }
            }
        }
        LaunchedEffect(confirming) {
            withFrameNanos { }
            focus.requestFocus()
        }
    }
}

@Composable
private fun EpisodeEndDetails(preview: EpisodeEndPreview, compact: Boolean) {
    val context = LocalContext.current
    val number = stringResource(R.string.whole_episode_number, preview.season, preview.episode)
    val heading = stringResource(R.string.episode_end_heading)
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
        preview.artwork?.let { image ->
            val request = remember(context, image) {
                ImageRequest.Builder(context).data(image).networkCachePolicy(CachePolicy.DISABLED)
                    .diskCachePolicy(CachePolicy.READ_ONLY).memoryCachePolicy(CachePolicy.READ_ONLY).build()
            }
            AsyncImage(request, null, Modifier.width(if (compact) 72.dp else 112.dp).aspectRatio(16 / 9f),
                contentScale = ContentScale.Crop)
        }
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text("$heading · $number", Modifier.semantics { heading() }, color = Color.White, fontSize = 15.sp,
                style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow))
            preview.title?.let {
                Text(it, color = Color.White, fontSize = if (compact) 16.sp else 19.sp, fontWeight = FontWeight.Bold,
                    maxLines = if (compact) 1 else 2, overflow = TextOverflow.Ellipsis)
            }
            preview.description?.let {
                Text(it, color = Color(0xFFE0DFE7), fontSize = 14.sp, maxLines = if (compact) 1 else 3,
                    overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

@Composable
private fun EndAction(
    label: Int, modifier: Modifier = Modifier, primary: Boolean = false, text: String? = null, click: () -> Unit,
) {
    var focused by remember { mutableStateOf(false) }
    val shape = RoundedCornerShape(10.dp)
    val action = if (primary) VortXTheme.colors.glassAction(VortXGlass.prominentTintAlpha)
        else VortXTheme.colors.glassAction(VortXGlass.chipSelectedAlpha)
    val base = if (primary) modifier.vortxGlassProminent(shape) else modifier.vortxGlass(shape, fill = action.fill,
        shadow = VortXGlass.Shadow.disc)
    Box(base.border(2.dp, if (focused) Color.White else Color.Transparent, shape)
        .onFocusChanged { focused = it.isFocused }.clickable(role = Role.Button, onClick = click)
        .sizeIn(minHeight = 48.dp, minWidth = 48.dp).padding(horizontal = 13.dp, vertical = 8.dp), Alignment.Center) {
        Text(text ?: stringResource(label), color = action.ink, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
    }
}
