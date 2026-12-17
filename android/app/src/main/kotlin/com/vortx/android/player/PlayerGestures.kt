package com.vortx.android.player

import android.app.Activity
import android.media.AudioManager
import android.provider.Settings
import android.view.WindowManager
import android.view.accessibility.AccessibilityManager
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.VolumeOff
import androidx.compose.material.icons.automirrored.filled.VolumeUp
import androidx.compose.material.icons.filled.BrightnessMedium
import androidx.compose.material.icons.filled.FastForward
import androidx.compose.material.icons.filled.FastRewind
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.AwaitPointerEventScope
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerEventType
import androidx.compose.ui.input.pointer.PointerInputChange
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.input.pointer.changedToDownIgnoreConsumed
import androidx.compose.ui.input.pointer.isPrimaryPressed
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.party.WatchPartyClientSession
import com.vortx.android.ui.theme.GlassIcon
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.vortxPlayerGlass
import kotlinx.coroutines.flow.StateFlow
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToInt
import kotlin.math.sign

/// Touch gestures on the bare player surface (issue #77, the "Android feels bad" core): the three
/// standard mobile-player drags every touch player ships and VortX previously lacked.
///
///   - LEFT-half vertical drag  = screen brightness (window-level override, never the system setting)
///   - RIGHT-half vertical drag = player volume (the same value as the volume sheet)
///   - horizontal drag          = seek, committed ON RELEASE with a live target-time HUD during the
///                                drag (committing per-frame would thrash both engines' demuxers)
///
/// The gesture surface is the SAME bare-video Box the tap/double-tap layer owns ([PlayerScreen] adds
/// this detector as a second `pointerInput` on it): Compose runs both detectors in parallel, and a
/// drag consuming its position changes makes the tap detector see consumed events and give up, so
/// drags never double-fire a tap. The chrome's own controls sit ABOVE this layer and keep their
/// events; the host disables the whole layer while locked, in PiP, and under the error overlay.
///
/// AXIS LATCH: the axis (horizontal seek vs vertical level) is classified ONCE per gesture, from the
/// accumulated deltas the moment their magnitude passes [PlayerGestureMath.AXIS_LOCK_PX], and stays
/// latched until the finger lifts. Without the latch a wandering vertical drag would drift into
/// seeking mid-adjust, which is exactly the misfire class the lock control exists to prevent.
///
/// All decision math lives in [PlayerGestureMath] (pure, unit-tested); this file's detector only
/// accumulates deltas and applies the math through the callbacks [PlayerScreen] wires to the engine,
/// the window, and the AudioManager. No persisted settings are added here, so there is no Apple
/// @AppStorage parity key to map (brightness/volume are live device state, not preferences).
internal object PlayerGestureMath {

    /// The gesture axis, latched once per drag.
    enum class Axis { HORIZONTAL, VERTICAL }

    /// Accumulated-delta magnitude (px) at which the axis is classified. Deliberately small: the
    /// system touch slop already gated the drag's START, so this only decides its DIRECTION.
    const val AXIS_LOCK_PX = 12f

    /// A full-width horizontal sweep seeks this far (ms). 120s across the whole screen keeps the
    /// gesture fine-grained enough for a sitcom and still useful on a 3-hour film (the scrubber and
    /// double-tap cover coarse jumps).
    const val FULL_WIDTH_SEEK_MS = 120_000L

    /// Classify the drag axis from the accumulated deltas, or null while still under [slopPx].
    /// A perfect diagonal resolves HORIZONTAL (seek is the least destructive misread: it previews
    /// and only commits on release, while a misread level change applies immediately).
    fun classifyAxis(totalDx: Float, totalDy: Float, slopPx: Float): Axis? {
        val ax = abs(totalDx)
        val ay = abs(totalDy)
        if (max(ax, ay) < slopPx) return null
        return if (ax >= ay) Axis.HORIZONTAL else Axis.VERTICAL
    }

    /// Whether a vertical drag starting at [startX] adjusts brightness (left half) or volume (right).
    fun isBrightnessSide(startX: Float, widthPx: Float): Boolean = startX < widthPx / 2f

    /// The seek target for a horizontal drag: [totalDx] across [widthPx] maps linearly onto
    /// [FULL_WIDTH_SEEK_MS] (via [fullWidthSeekMs], injectable for tests), clamped to [0, duration].
    /// An unknown duration (<= 0, still demuxing or live) clamps only the floor; the engine's own
    /// seek clamps the ceiling.
    fun seekTargetMs(
        startPositionMs: Long,
        totalDx: Float,
        widthPx: Float,
        durationMs: Long,
        fullWidthSeekMs: Long = FULL_WIDTH_SEEK_MS,
    ): Long {
        if (widthPx <= 0f) return startPositionMs.coerceAtLeast(0L)
        val deltaMs = (totalDx / widthPx * fullWidthSeekMs).toLong()
        val upper = if (durationMs > 0L) durationMs else Long.MAX_VALUE
        return (startPositionMs + deltaMs).coerceIn(0L, upper)
    }

    /// The adjusted 0..1 level for a vertical drag: dragging UP raises (screen-coordinate dy grows
    /// downward, hence the subtraction), a full-height sweep spans the whole range, and the result
    /// clamps to [0, 1].
    fun adjustedFraction(startFraction: Float, totalDy: Float, heightPx: Float): Float {
        if (heightPx <= 0f) return startFraction.coerceIn(0f, 1f)
        return (startFraction - totalDy / heightPx).coerceIn(0f, 1f)
    }

    /// Map a 0..1 fraction onto a stream-volume index in [0, maxIndex].
    fun volumeIndexFor(fraction: Float, maxIndex: Int): Int =
        (fraction * maxIndex).roundToInt().coerceIn(0, maxIndex)
}

/// Press and hold the picture to play faster (rank 14, the web player's playerControls.ts makes the same choices).
/// Pure decisions only; [playerHoldToSpeed] applies them to the pointer stream.
internal object PlayerHoldMath {
    /// The web player's hold delay. The device's own long press timeout wins when it is longer, so the
    /// accessibility "Touch and hold delay" setting slows the hold down too.
    const val MIN_HOLD_DELAY_MS = 450L

    /// A hold only starts when it would play visibly faster than the speed playing now.
    private const val SPEED_EPSILON = 0.001

    fun holdDelayMs(systemLongPressMs: Long): Long = max(MIN_HOLD_DELAY_MS, systemLongPressMs)

    /// Whether a press has wandered past the dead zone ([slopPx], the system touch slop the seek and level
    /// drags start at), so it belongs to them and not to a hold. Exactly on the edge still counts as inside.
    fun leftDeadZone(dx: Float, dy: Float, slopPx: Float): Boolean = dx * dx + dy * dy > slopPx * slopPx

    /// The speed a hold plays at now, or null for no hold: when the host does not allow one (paused, live, a
    /// menu open, locked, ...), under TalkBack (exploring by touch is a held finger, not a hold), or when the
    /// chosen hold speed would not play faster than [playingSpeed].
    fun holdSpeedFor(allowed: Boolean, touchExploration: Boolean, holdSpeed: Double, playingSpeed: Float): Double? =
        if (!allowed || touchExploration || holdSpeed <= playingSpeed + SPEED_EPSILON) null else holdSpeed
}

/// The mouse wheel or a two finger trackpad scroll over the picture seeks by the Skip step, like the web
/// player: one notch (1f of scroll delta) is one step, small trackpad movements add up, a fast fling takes at
/// most one step per event, and a change of direction starts the count again. Wheel up (a negative delta)
/// seeks forward.
internal object PlayerWheelMath {
    data class Step(val total: Float, val step: Int)

    const val NOTCH = 1f

    fun step(total: Float, delta: Float, threshold: Float = NOTCH): Step {
        if (delta == 0f || delta.isNaN()) return Step(total, 0)
        val next = if (sign(total) == sign(delta)) total + delta else delta
        if (abs(next) < threshold) return Step(next, 0)
        return Step(0f, if (next < 0f) 1 else -1)
    }
}

/// What the gesture HUD renders while a drag is live. Null clears the HUD (finger lifted).
internal sealed interface PlayerGestureHud {
    /// Live seek preview: the target the release will commit, its delta from the drag's start
    /// position, and the duration (0 = unknown, the HUD then omits the total).
    data class Seek(val targetMs: Long, val deltaMs: Long, val durationMs: Long) : PlayerGestureHud

    /// Brightness level, 0..1, already applied to the window.
    data class Brightness(val fraction: Float) : PlayerGestureHud

    /// Volume level, 0..1 of the max stream index, already applied to the stream.
    data class Volume(val fraction: Float) : PlayerGestureHud
}

/// The drag detector [PlayerScreen] installs on the bare-video layer. Pure plumbing around
/// [PlayerGestureMath]: it accumulates deltas, latches the axis, applies brightness/volume LIVE
/// through the setters, previews the seek through [onHud], and commits the seek on release.
internal suspend fun PointerInputScope.detectPlayerDragGestures(
    currentPositionMs: () -> Long,
    currentDurationMs: () -> Long,
    /// Read the level the drag starts FROM (window brightness / stream-volume fraction, 0..1).
    currentBrightness: () -> Float,
    currentVolumeFraction: () -> Float,
    onBrightness: (Float) -> Unit,
    onVolumeFraction: (Float) -> Unit,
    onSeekCommit: (Long) -> Unit,
    onHud: (PlayerGestureHud?) -> Unit,
) {
    // Per-gesture state, reset at every drag start. detectDragGestures delivers one gesture at a
    // time, so plain locals captured by the lambdas are race-free.
    var totalDx = 0f
    var totalDy = 0f
    var startX = 0f
    var axis: PlayerGestureMath.Axis? = null
    var startPositionMs = 0L
    var startLevel = 0f
    var seekTargetMs = 0L

    detectDragGestures(
        onDragStart = { offset ->
            totalDx = 0f
            totalDy = 0f
            startX = offset.x
            axis = null
            seekTargetMs = 0L
        },
        onDrag = { change, dragAmount ->
            change.consume()
            totalDx += dragAmount.x
            totalDy += dragAmount.y
            if (axis == null) {
                axis = PlayerGestureMath.classifyAxis(totalDx, totalDy, PlayerGestureMath.AXIS_LOCK_PX)
                // Bank the baselines at the latch moment, not the down moment: the level/position
                // the viewer sees when the adjustment visibly begins is the one they adjust FROM.
                when (axis) {
                    PlayerGestureMath.Axis.HORIZONTAL -> startPositionMs = currentPositionMs()
                    PlayerGestureMath.Axis.VERTICAL -> {
                        startLevel = if (PlayerGestureMath.isBrightnessSide(startX, size.width.toFloat())) {
                            currentBrightness()
                        } else {
                            currentVolumeFraction()
                        }
                    }
                    null -> Unit
                }
            }
            when (axis) {
                PlayerGestureMath.Axis.HORIZONTAL -> {
                    val duration = currentDurationMs()
                    seekTargetMs = PlayerGestureMath.seekTargetMs(
                        startPositionMs = startPositionMs,
                        totalDx = totalDx,
                        widthPx = size.width.toFloat(),
                        durationMs = duration,
                    )
                    onHud(
                        PlayerGestureHud.Seek(
                            targetMs = seekTargetMs,
                            deltaMs = seekTargetMs - startPositionMs,
                            durationMs = duration,
                        ),
                    )
                }
                PlayerGestureMath.Axis.VERTICAL -> {
                    val fraction = PlayerGestureMath.adjustedFraction(startLevel, totalDy, size.height.toFloat())
                    if (PlayerGestureMath.isBrightnessSide(startX, size.width.toFloat())) {
                        onBrightness(fraction)
                        onHud(PlayerGestureHud.Brightness(fraction))
                    } else {
                        onVolumeFraction(fraction)
                        onHud(PlayerGestureHud.Volume(fraction))
                    }
                }
                null -> Unit
            }
        },
        onDragEnd = {
            if (axis == PlayerGestureMath.Axis.HORIZONTAL) onSeekCommit(seekTargetMs)
            onHud(null)
        },
        onDragCancel = { onHud(null) },
    )
}

/// Read the level a brightness drag starts from: the window's own override when one is set, else the
/// SYSTEM brightness mapped to 0..1, else mid. Never throws (the Settings read needs no permission,
/// but a hostile OEM shim failing it must not kill the gesture).
internal fun windowBrightnessFraction(activity: Activity?): Float {
    if (activity == null) return 0.5f
    val override = activity.window?.attributes?.screenBrightness
        ?: WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
    if (override in 0f..1f) return override
    return runCatching {
        Settings.System.getInt(activity.contentResolver, Settings.System.SCREEN_BRIGHTNESS) / 255f
    }.getOrDefault(0.5f).coerceIn(0f, 1f)
}

/// Apply a brightness fraction as the WINDOW's override (never the system setting, so leaving the
/// player leaves the device untouched). Floored just above zero: a truly 0 window is a black,
/// apparently dead screen mid-film. The player restores BRIGHTNESS_OVERRIDE_NONE on exit.
internal fun setWindowBrightnessFraction(activity: Activity?, fraction: Float) {
    val window = activity?.window ?: return
    // The platform's contract for applying window attributes is read-mutate-reassign; the reassign
    // is what dispatches the change, so this is the one sanctioned mutation shape.
    val attrs = window.attributes
    attrs.screenBrightness = fraction.coerceIn(MIN_WINDOW_BRIGHTNESS, 1f)
    window.attributes = attrs
}

/// Clear the window brightness override (back to the system level) when the player exits.
internal fun clearWindowBrightness(activity: Activity?) {
    val window = activity?.window ?: return
    val attrs = window.attributes
    attrs.screenBrightness = WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
    window.attributes = attrs
}

/// The current media-stream volume as a 0..1 fraction (0 when unavailable).
internal fun streamVolumeFraction(audioManager: AudioManager?): Float {
    val am = audioManager ?: return 0f
    val max = runCatching { am.getStreamMaxVolume(AudioManager.STREAM_MUSIC) }.getOrDefault(0)
    if (max <= 0) return 0f
    val current = runCatching { am.getStreamVolume(AudioManager.STREAM_MUSIC) }.getOrDefault(0)
    return (current.toFloat() / max).coerceIn(0f, 1f)
}

/// Apply a 0..1 fraction to the media stream. Flag 0: the gesture HUD is the volume UI, the system
/// panel over it would be doubled chrome. Never throws (setStreamVolume can SecurityException under
/// Do Not Disturb on some OEMs; the gesture then just does nothing).
internal fun setStreamVolumeFraction(audioManager: AudioManager?, fraction: Float) {
    val am = audioManager ?: return
    runCatching {
        val max = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        if (max <= 0) return
        am.setStreamVolume(AudioManager.STREAM_MUSIC, PlayerGestureMath.volumeIndexFor(fraction, max), 0)
    }
}

/// The hidden-chrome D-pad seek pill: a small floating time chip at top-centre showing the jump [targetMs], without
/// raising the whole transport bar; nothing while [targetMs] is null. Its own composable because PlayerScreen's
/// generated method is at the JVM method size limit.
@Composable
internal fun BoxScope.SeekNudgePill(targetMs: Long?, durationMs: Long, emberAccent: Color) {
    val target = targetMs ?: return
    Box(
        modifier = Modifier
            .align(Alignment.TopCenter)
            .padding(top = 24.dp)
            .vortxPlayerGlass(shape = RoundedCornerShape(10.dp), tint = emberAccent)
            .padding(horizontal = 16.dp, vertical = 8.dp),
    ) {
        Text(
            style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
            text = if (durationMs > 0L) "${formatTime(target)} / ${formatTime(durationMs)}" else formatTime(target),
            color = Color.White,
            fontWeight = FontWeight.SemiBold,
            fontSize = 14.sp,
        )
    }
}

/// The lock's single interactive surface: a small glass "Tap to unlock" pill, revealed by any tap or key while
/// locked and auto-hidden again by the host. The host draws it LAST so it sits above the tap layer and is the one
/// thing a finger can hit. Its own composable because PlayerScreen's generated method is at the JVM size limit.
@Composable
internal fun BoxScope.UnlockHintPill(emberAccent: Color, onUnlock: () -> Unit) {
    Row(
        modifier = Modifier
            .align(Alignment.TopCenter)
            .padding(top = 24.dp)
            .vortxPlayerGlass(shape = RoundedCornerShape(10.dp), tint = emberAccent)
            .clickable(onClick = onUnlock)
            .padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        GlassIcon(
            imageVector = Icons.Filled.Lock,
            contentDescription = stringResource(R.string.player_gesture_unlock_action),
            tint = Color.White,
            size = 18.dp,
        )
        Text(
            style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
            text = stringResource(R.string.player_gesture_unlock_hint),
            color = Color.White,
            fontWeight = FontWeight.SemiBold,
            fontSize = 14.sp,
        )
    }
}

/// The centered glass HUD a live drag shows: seek target ("+35s / 12:41"), or a brightness/volume
/// icon over a level bar. Same glass + type treatment as the player's other pills (unlock, skip).
@Composable
internal fun BoxScope.PlayerGestureHudOverlay(
    hud: PlayerGestureHud?,
    emberAccent: Color,
    modifier: Modifier = Modifier,
) {
    val current = hud ?: return
    Column(
        modifier = modifier
            .align(Alignment.Center)
            .vortxPlayerGlass(shape = RoundedCornerShape(12.dp), tint = emberAccent)
            .padding(horizontal = 20.dp, vertical = 14.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        when (current) {
            is PlayerGestureHud.Seek -> {
                GlassIcon(
                    imageVector = if (current.deltaMs >= 0L) Icons.Filled.FastForward else Icons.Filled.FastRewind,
                    contentDescription = stringResource(if (current.deltaMs >= 0L) R.string.player_gesture_seeking_forward
                        else R.string.player_gesture_seeking_back),
                    tint = Color.White,
                    size = 28.dp,
                )
                Text(
                    style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
                    text = signedSeconds(current.deltaMs),
                    color = Color.White,
                    fontWeight = FontWeight.Bold,
                    fontSize = 18.sp,
                    modifier = Modifier.padding(top = 4.dp),
                )
                Text(
                    style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
                    text = if (current.durationMs > 0L) {
                        "${formatTime(current.targetMs)} / ${formatTime(current.durationMs)}"
                    } else {
                        formatTime(current.targetMs)
                    },
                    color = Color.White.copy(alpha = 0.75f),
                    fontWeight = FontWeight.Medium,
                    fontSize = 13.sp,
                )
            }
            is PlayerGestureHud.Brightness -> LevelHudContent(
                icon = { tint ->
                    GlassIcon(
                        imageVector = Icons.Filled.BrightnessMedium,
                        contentDescription = stringResource(R.string.player_gesture_brightness),
                        tint = tint,
                        size = 28.dp,
                    )
                },
                fraction = current.fraction,
                emberAccent = emberAccent,
            )
            is PlayerGestureHud.Volume -> LevelHudContent(
                icon = { tint ->
                    GlassIcon(
                        imageVector = if (current.fraction <= 0f) {
                            Icons.AutoMirrored.Filled.VolumeOff
                        } else {
                            Icons.AutoMirrored.Filled.VolumeUp
                        },
                        contentDescription = stringResource(R.string.player_gesture_volume),
                        tint = tint,
                        size = 28.dp,
                    )
                },
                fraction = current.fraction,
                emberAccent = emberAccent,
            )
        }
    }
}

/// Shared icon + level bar + percent body for the brightness and volume HUDs.
@Composable
private fun LevelHudContent(
    icon: @Composable (Color) -> Unit,
    fraction: Float,
    emberAccent: Color,
) {
    icon(Color.White)
    Box(
        modifier = Modifier
            .padding(top = 10.dp)
            .width(140.dp)
            .height(4.dp)
            .background(Color.White.copy(alpha = 0.25f), RoundedCornerShape(2.dp)),
    ) {
        Box(
            modifier = Modifier
                .fillMaxWidth(fraction.coerceIn(0f, 1f))
                .height(4.dp)
                .background(emberAccent, RoundedCornerShape(2.dp)),
        )
    }
    Text(
        style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
        text = "${(fraction * 100).roundToInt()}%",
        color = Color.White.copy(alpha = 0.85f),
        fontWeight = FontWeight.Medium,
        fontSize = 13.sp,
        modifier = Modifier.padding(top = 6.dp),
    )
}

/// The bare-video touch surface: the host's tap and drag layers arrive in [modifier], and this adds press and
/// hold to play faster (phones and tablets) and the mouse wheel to seek. [seekable] is the host's "the picture
/// may be moved now" (a known duration, not live, no menu, not locked, not in PiP, no error); [holdable] adds
/// the hold's own conditions (not TV, not paused). A watch party turns the hold off too, so a held picture never
/// pulls one viewer ahead of the room, and TalkBack turns it off because exploring by touch is a held finger.
///
/// The hold changes only the ENGINE's speed, never the viewer's chosen speed, so letting go plays at the
/// viewer's own speed again (the latest one, should it change mid hold). A gesture cancelled because the
/// engine changed or the player closed only clears the pill: the engine it would restore is gone.
@Composable
internal fun BoxScope.PlayerTouchSurface(
    engine: PlayerEngine,
    userSpeed: Float,
    seekable: Boolean,
    holdable: Boolean,
    pinchEnabled: Boolean,
    touchGuard: PlayerTouchGuard,
    pictureZoom: PlayerPictureZoom,
    partyState: StateFlow<WatchPartyClientSession.UiState>?,
    wheelStepMs: Long,
    backStepMs: Long = wheelStepMs,
    onWheelSeekBy: (Long) -> Unit,
    emberAccent: Color,
    modifier: Modifier,
) {
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    val touchExploration = rememberTouchExplorationEnabled()
    val partyPhase = partyState?.collectAsStateWithLifecycle()?.value?.phase
    val inParty = partyPhase == WatchPartyClientSession.UiState.Phase.CONNECTING ||
        partyPhase == WatchPartyClientSession.UiState.Phase.CONNECTED
    // Read when the player opens: the hold speed is chosen in Settings, outside the player.
    val holdSpeed = remember(context) { PlayerTimeLabelSettings.holdSpeed(context) }
    // The gesture loops outlive recompositions, so they read the newest values through these.
    val playing = rememberUpdatedState(userSpeed)
    val allowed = rememberUpdatedState(seekable && holdable && !inParty)
    val exploring = rememberUpdatedState(touchExploration)
    val canPinch = rememberUpdatedState(pinchEnabled && !touchExploration)
    val wheelOn = rememberUpdatedState(seekable)
    val wheelStep = rememberUpdatedState(wheelStepMs)
    val wheelBack = rememberUpdatedState(backStepMs)
    val wheelSeek = rememberUpdatedState(onWheelSeekBy)
    var held by remember(engine) { mutableStateOf<Double?>(null) }
    Box(
        modifier = modifier
            .playerHoldToSpeed(
                key = engine,
                holdSpeedFor = {
                    PlayerHoldMath.holdSpeedFor(allowed.value && !touchGuard.multiple, exploring.value, holdSpeed, playing.value)
                },
                onHoldStart = { speed ->
                    engine.setPlaybackSpeed(speed.toFloat())
                    held = speed
                    touchGuard.endHold = { released ->
                        if (released) engine.setPlaybackSpeed(playing.value)
                        held = null
                    }
                    haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                },
                onHoldEnd = touchGuard::finishHold,
            )
            .playerWheelSeek(
                enabled = { wheelOn.value },
                stepMs = { forward -> if (forward) wheelStep.value else wheelBack.value },
                onSeekBy = { wheelSeek.value(it) },
            )
            .pointerInput(engine, pictureZoom, canPinch.value) {
                detectPlayerPinch(
                    enabled = { canPinch.value },
                    guard = touchGuard,
                    pictureZoom = pictureZoom,
                )
            },
    )
    HoldSpeedPill(held, emberAccent)
}

/// The picture and chrome are siblings. The parent sees both contacts even when the picture
/// receives no event at all for a second finger landing on a button.
internal class PlayerTouchGuard {
    var pictureFirst = false
    var multiple = false
    var interrupted = false
    var endHold: ((Boolean) -> Unit)? = null
    var cancelPinch: (() -> Unit)? = null

    fun finishHold(released: Boolean) {
        val finish = endHold ?: return
        endHold = null
        finish(released)
    }
}

internal suspend fun PointerInputScope.guardPictureContacts(guard: PlayerTouchGuard, clearPreview: () -> Unit) {
    awaitEachGesture {
        awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
        guard.pictureFirst = false
        guard.multiple = false
        guard.interrupted = false
        do {
            val contacts = awaitPointerEvent(PointerEventPass.Initial).changes
            if (!guard.multiple && contacts.size > 1) {
                guard.multiple = true
                if (guard.pictureFirst) {
                    guard.finishHold(released = true)
                    clearPreview()
                }
            }
            if (guard.multiple && guard.pictureFirst) {
                if (contacts.size != 2) guard.cancelPinch?.invoke()
                if (contacts.size != 2 || contacts.any { !it.pressed }) guard.interrupted = true
                contacts.forEach { it.consume() }
            }
        } while (contacts.any { it.pressed })
    }
}

/// A pinch edits only this mounted picture. Keep the saved aspect ratio and the captions untouched.
internal class PlayerPictureZoom(
    private val current: () -> Boolean = { true },
    private val apply: (Float) -> Unit,
) {
    private var committed = 1f
    private var displayed = 1f
    private var retired = false

    fun available() = !retired && current()

    private fun display(scale: Float) {
        if (retired || displayed == scale) return
        displayed = scale
        apply(scale)
    }

    fun preview(relative: Float) {
        if (!available() || !relative.isFinite() || relative <= 0f) return
        display((committed * relative).coerceIn(1f, 3f))
    }

    fun finish(commit: Boolean) {
        if (commit && available()) committed = displayed else display(committed)
    }

    fun reset() {
        committed = 1f
        display(1f)
    }

    fun retire() {
        reset()
        retired = true
    }
}

internal suspend fun PointerInputScope.detectPlayerPinch(
    enabled: () -> Boolean,
    guard: PlayerTouchGuard,
    pictureZoom: PlayerPictureZoom,
) {
    awaitEachGesture {
        awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
        if (guard.multiple) {
            // A control was pressed first. Leave its own path alone and discard the secondary
            // picture contact, including movement after the viewer lets go of the control.
            var contacts = currentEvent.changes
            while (true) {
                contacts.forEach { it.consume() }
                if (contacts.none { it.pressed }) break
                contacts = awaitPointerEvent(PointerEventPass.Initial).changes
            }
            return@awaitEachGesture
        }
        guard.pictureFirst = true
        var startSpan = 0f
        var changed = false
        var cancelled = false
        var lifted = false
        try {
            while (enabled() && pictureZoom.available()) {
                val contacts = awaitPointerEvent(PointerEventPass.Initial).changes
                if (!enabled() || !pictureZoom.available() || cancelled || contacts.none { it.pressed }) break
                if (!guard.multiple) continue
                if (contacts.size != 2 || contacts.any { it.type != PointerType.Touch }) break
                if (contacts.any { !it.pressed }) {
                    lifted = contacts.all { it.previousPressed }
                    break
                }
                if (guard.interrupted) break
                val span = (contacts[0].position - contacts[1].position).getDistance()
                if (!span.isFinite() || span <= 0f) break
                if (startSpan == 0f) {
                    startSpan = span
                    // A third contact can land on a sibling control, bypassing the picture entirely.
                    guard.cancelPinch = {
                        cancelled = true
                        pictureZoom.finish(false)
                    }
                } else if (changed || abs(span - startSpan) > max(viewConfiguration.touchSlop, startSpan * 0.04f)) {
                    changed = true
                    pictureZoom.preview(span / startSpan)
                }
            }
        } finally {
            guard.cancelPinch = null
            if (changed) pictureZoom.finish(lifted && !cancelled && enabled())
        }
    }
}

/// Press and hold to play faster through [detectPlayerHoldToSpeed]. A gesture cancelled because the [key] changed
/// or the surface left calls [onHoldEnd] with released = false.
internal fun Modifier.playerHoldToSpeed(
    key: Any?,
    holdSpeedFor: () -> Double?,
    onHoldStart: (Double) -> Unit,
    onHoldEnd: (released: Boolean) -> Unit,
): Modifier = pointerInput(key) { detectPlayerHoldToSpeed(holdSpeedFor, onHoldStart, onHoldEnd) }

/// Press and hold: after the hold delay with the finger (or the primary mouse button) still down inside the
/// dead zone, [onHoldStart] plays faster; letting go calls [onHoldEnd] with released = true. Once a hold has
/// started it takes every change of that press in the Initial pass, before the tap and drag layers' Main pass,
/// so the release is not also a tap and the finger cannot turn into a seek. A gesture cancelled from outside
/// calls [onHoldEnd] with released = false.
internal suspend fun PointerInputScope.detectPlayerHoldToSpeed(
    holdSpeedFor: () -> Double?,
    onHoldStart: (Double) -> Unit,
    onHoldEnd: (released: Boolean) -> Unit,
) {
    awaitEachGesture {
        val down = awaitFirstDown(requireUnconsumed = false)
        if (down.type == PointerType.Mouse && !currentEvent.buttons.isPrimaryPressed) return@awaitEachGesture
        if (holdSpeedFor() == null) return@awaitEachGesture
        val broken = withTimeoutOrNull(PlayerHoldMath.holdDelayMs(viewConfiguration.longPressTimeoutMillis)) {
            awaitHoldBreak(down, viewConfiguration.touchSlop)
        }
        if (broken != null) return@awaitEachGesture
        // Checked again: the picture may have paused or a menu opened while the finger rested.
        val speed = holdSpeedFor() ?: return@awaitEachGesture
        onHoldStart(speed)
        var released = false
        try {
            while (!released) {
                val event = awaitPointerEvent(PointerEventPass.Initial)
                event.changes.forEach { it.consume() }
                released = event.changes.none { it.pressed }
            }
        } finally {
            onHoldEnd(released)
        }
    }
}

/// Waits while a press could still become a hold, and returns once it cannot: the finger lifted, a second
/// finger joined, the press left the dead zone, or another gesture (the seek and level drags) took the press.
/// Reads the Final pass, so the drags have had their say first. The first event read here is the down itself,
/// which the host's tap layer always consumes in its Main pass, so only a later change taken by another gesture
/// counts as taken.
private suspend fun AwaitPointerEventScope.awaitHoldBreak(down: PointerInputChange, slopPx: Float) {
    while (true) {
        val event = awaitPointerEvent(PointerEventPass.Final)
        val change = event.changes.firstOrNull { it.id == down.id } ?: return
        if (event.changes.any { it.id != down.id && it.pressed }) return
        if (!change.pressed) return
        if (change.isConsumed && !change.changedToDownIgnoreConsumed()) return
        val moved = change.position - down.position
        if (PlayerHoldMath.leftDeadZone(moved.x, moved.y, slopPx)) return
    }
}

/// The mouse wheel over the picture: [onSeekBy] one Skip step per notch through [PlayerWheelMath], while
/// [enabled]. A scroll it used is consumed; a scroll while disabled is left alone and starts the count again.
internal fun Modifier.playerWheelSeek(
    enabled: () -> Boolean,
    stepMs: (Boolean) -> Long,
    onSeekBy: (Long) -> Unit,
): Modifier = pointerInput(Unit) {
    var total = 0f
    awaitPointerEventScope {
        while (true) {
            val event = awaitPointerEvent()
            if (event.type != PointerEventType.Scroll) continue
            if (!enabled()) {
                total = 0f
                continue
            }
            val step = PlayerWheelMath.step(total, event.changes.fold(0f) { sum, change -> sum + change.scrollDelta.y })
            total = step.total
            if (step.step != 0) onSeekBy(step.step * stepMs(step.step > 0))
            event.changes.forEach { it.consume() }
        }
    }
}

/// The pill a hold shows ("2x" with a fast forward mark) at the top of the picture, read out politely to any
/// accessibility service that is watching. Nothing while [speed] is null.
@Composable
internal fun BoxScope.HoldSpeedPill(speed: Double?, emberAccent: Color) {
    val held = speed ?: return
    val pill = PlayerTimeLabel.holdPill(held, playerTimeWords())
    Row(
        modifier = Modifier
            .align(Alignment.TopCenter)
            .windowInsetsPadding(WindowInsets.safeDrawing)
            .padding(top = 72.dp)
            .vortxPlayerGlass(shape = RoundedCornerShape(10.dp), tint = emberAccent)
            .padding(horizontal = 14.dp, vertical = 8.dp)
            .clearAndSetSemantics {
                contentDescription = pill.accessibility
                liveRegion = LiveRegionMode.Polite
            },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        GlassIcon(
            imageVector = Icons.Filled.FastForward,
            contentDescription = null,
            tint = Color.White,
            size = 18.dp,
        )
        Text(text = pill.text, style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
            color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 14.sp)
    }
}

/// Whether TalkBack (or another service that explores by touch) is on, kept current while the player shows.
@Composable
internal fun rememberTouchExplorationEnabled(): Boolean {
    val context = LocalContext.current
    val manager = remember(context) { context.getSystemService(AccessibilityManager::class.java) }
    var enabled by remember(manager) { mutableStateOf(manager?.isTouchExplorationEnabled == true) }
    DisposableEffect(manager) {
        if (manager == null) return@DisposableEffect onDispose {}
        val listener = AccessibilityManager.TouchExplorationStateChangeListener { enabled = it }
        manager.addTouchExplorationStateChangeListener(listener)
        enabled = manager.isTouchExplorationEnabled
        onDispose { manager.removeTouchExplorationStateChangeListener(listener) }
    }
    return enabled
}

/// "+35s" / "-1:10" style signed delta for the seek HUD.
@Composable
private fun signedSeconds(deltaMs: Long): String {
    val sign = if (deltaMs < 0L) "-" else "+"
    val totalSeconds = abs(deltaMs) / 1000L
    val minutes = totalSeconds / 60
    val seconds = totalSeconds % 60
    return if (minutes > 0) "%s%d:%02d".format(sign, minutes, seconds) else stringResource(R.string.player_gesture_seconds, sign, seconds)
}

/// The floor a brightness drag can reach: just above zero so the panel visibly dims without ever
/// reading as a dead screen.
internal const val MIN_WINDOW_BRIGHTNESS = 0.01f
