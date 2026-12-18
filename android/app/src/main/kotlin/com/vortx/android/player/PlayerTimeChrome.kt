package com.vortx.android.player

import android.text.format.DateFormat
import androidx.annotation.StringRes
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.os.ConfigurationCompat
import com.vortx.android.R
import com.vortx.android.player.extras.SkipBand
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.glassFill
import java.util.Locale
import kotlinx.coroutines.delay

/**
 * The Android player's time label and clock over the shared [PlayerTimeLabel] helpers (twins on Apple and the web).
 * The label beside the progress bar cycles Total, Time left and Ends at when pressed (Select on a TV remote) and
 * stores the choice; Ends at follows the playing speed and keeps moving while paused. The clock shows the time of
 * day in the header when the viewer turns it on. Both tick only while they are on screen.
 */
internal object PlayerTimeChrome {
    /** The clock changes once a minute, so it ticks on each minute. */
    const val CLOCK_TICK_MS = 60_000L

    /** Ends at is the wall clock plus the time left, so it ticks each second; Total and Time left follow playback. */
    fun labelTickMs(mode: PlayerTimeLabel.Mode): Long? = if (mode == PlayerTimeLabel.Mode.ENDS_AT) 1_000L else null

    /** How long until the next whole [periodMs] of the wall clock: a full period when exactly on one. */
    fun tickDelayMs(nowMs: Long, periodMs: Long): Long = periodMs - Math.floorMod(nowMs, periodMs)

    /** The helper's input from the player's milliseconds. A duration of 0 or less (live, still opening) is unknown. */
    fun input(
        mode: PlayerTimeLabel.Mode,
        positionMs: Long,
        durationMs: Long,
        rate: Float,
        skipBands: List<SkipBand>,
        nowMs: Long,
    ): PlayerTimeLabel.Input = PlayerTimeLabel.Input(
        mode = mode,
        positionSeconds = positionMs / 1000.0,
        durationSeconds = if (durationMs > 0L) durationMs / 1000.0 else null,
        rate = rate.toDouble(),
        nowMs = nowMs,
        segments = skipBands.mapNotNull { band -> band.kind?.let { PlayerTimeLabel.Segment(it, band.startSeconds) } },
    )

    /** What TalkBack reads for the label: the time, then when the credits start if Ends at knows. */
    fun spoken(label: PlayerTimeLabel.LabelText): String =
        listOfNotNull(label.accessibility, label.creditsAccessibility).joinToString(". ")

    @StringRes
    fun modeNameRes(mode: PlayerTimeLabel.Mode): Int = when (mode) {
        PlayerTimeLabel.Mode.TOTAL -> R.string.player_time_mode_total
        PlayerTimeLabel.Mode.REMAINING -> R.string.player_time_mode_remaining
        PlayerTimeLabel.Mode.ENDS_AT -> R.string.player_time_mode_ends_at
    }

    /** The Settings choices for the hold speed, each named as the pill names it ("2x"). */
    fun holdSpeedOptions(words: PlayerTimeLabel.Words = PlayerTimeLabel.english): List<Pair<String, String>> =
        PlayerTimeLabel.HOLD_SPEED_CHOICES.map { it.toString() to PlayerTimeLabel.holdPill(it, words).text }
}

/**
 * The wall clock in epoch milliseconds, refreshed on each whole [periodMs] while [periodMs] is not null. Null means
 * the caller does not show the wall clock now; the value is then the time it was last asked for, fresh again the
 * moment a period is given.
 */
@Composable
internal fun rememberWallClockMs(periodMs: Long?): Long {
    var now by remember(periodMs) { mutableLongStateOf(System.currentTimeMillis()) }
    if (periodMs != null) {
        LaunchedEffect(periodMs) {
            while (true) {
                val at = System.currentTimeMillis()
                now = at
                delay(PlayerTimeChrome.tickDelayMs(at, periodMs))
            }
        }
    }
    return now
}

/** The device's 12 or 24 hour choice and the locale's day period symbols, read when the configuration changes. */
@Composable
private fun rememberPlayerClockStyle(): PlayerTimeLabel.ClockStyle {
    val context = LocalContext.current
    val configuration = LocalConfiguration.current
    return remember(configuration) {
        val locale = ConfigurationCompat.getLocales(configuration)[0] ?: Locale.getDefault()
        PlayerTimeLabel.clockStyle(locale, DateFormat.is24HourFormat(context))
    }
}

/**
 * The time at the end of the transport bar. Pressing it (Select on a remote, Enter on a keyboard) moves to the next
 * mode and stores it for this device. TalkBack hears the time and the mode, and hears the new mode after a press.
 * With an unknown duration (live) it is the plain time it always was, and not a button. On TV the caller passes
 * the focus requester and the Up route; a focused label lights up so it can be seen from the sofa.
 */
@Composable
internal fun PlayerTimeLabelButton(
    positionMs: Long,
    durationMs: Long,
    rate: Float,
    skipBands: List<SkipBand>,
    accent: Color,
    onInteraction: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    var mode by remember { mutableStateOf(PlayerTimeLabelSettings.mode(context)) }
    val nowMs = rememberWallClockMs(PlayerTimeChrome.labelTickMs(mode))
    val style = rememberPlayerClockStyle()
    val label = PlayerTimeLabel.timeLabel(
        PlayerTimeChrome.input(mode, positionMs, durationMs, rate, skipBands, nowMs),
        style,
        PlayerTimeLabel::deviceLocalTime,
        playerTimeWords(),
    )
    if (label == null) {
        Text(style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
            text = formatTime(durationMs.coerceAtLeast(0L)), color = Color.White, fontSize = 12.sp,
            modifier = Modifier.width(52.dp))
        return
    }
    val interaction = remember { MutableInteractionSource() }
    val focused by interaction.collectIsFocusedAsState()
    val modeName = stringResource(PlayerTimeChrome.modeNameRes(mode))
    val action = stringResource(R.string.player_time_label_action)
    val shape = RoundedCornerShape(6.dp)
    val cycle = {
        onInteraction()
        val next = PlayerTimeLabel.nextTimeLabelMode(mode)
        mode = next
        PlayerTimeLabelSettings.setMode(context, next)
    }
    Column(
        horizontalAlignment = Alignment.Start,
        modifier = modifier
            .widthIn(min = 52.dp)
            .clip(shape)
            .background(if (focused) VortXTheme.colors.glassFill(VortXGlass.playerControlFillAlpha) else Color.Transparent)
            .then(if (focused) Modifier.border(2.dp, accent, shape) else Modifier)
            // The click semantics (a button, "Double-tap to switch the time shown") come from clickable; the
            // texts below are replaced by one spoken label and the mode as the button's state.
            .clickable(interactionSource = interaction, indication = null, onClickLabel = action, role = Role.Button) {
                cycle()
            }
            .clearAndSetSemantics {
                contentDescription = PlayerTimeChrome.spoken(label)
                stateDescription = modeName
            }
            .padding(horizontal = 4.dp, vertical = 2.dp),
    ) {
        Text(style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
            text = label.text, color = Color.White, fontSize = 12.sp, maxLines = 1)
        label.credits?.let { credits ->
            Text(style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
                text = credits, color = Color.White.copy(alpha = 0.7f), fontSize = 10.sp, maxLines = 1)
        }
    }
}

/** The time of day in the player header, when the viewer has turned the clock on (read each time the header shows). */
@Composable
internal fun PlayerClock(modifier: Modifier = Modifier) {
    val context = LocalContext.current
    val shown = remember { PlayerTimeLabelSettings.showClock(context) }
    if (!shown) return
    val nowMs = rememberWallClockMs(PlayerTimeChrome.CLOCK_TICK_MS)
    val clock = PlayerTimeLabel.clockLabel(nowMs, rememberPlayerClockStyle(), PlayerTimeLabel::deviceLocalTime,
        playerTimeWords())
    Text(
        text = clock.text,
        style = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow),
        color = Color.White.copy(alpha = 0.9f),
        fontSize = 14.sp,
        fontWeight = FontWeight.Medium,
        maxLines = 1,
        modifier = modifier
            .padding(horizontal = 8.dp)
            .clearAndSetSemantics { contentDescription = clock.accessibility },
    )
}
