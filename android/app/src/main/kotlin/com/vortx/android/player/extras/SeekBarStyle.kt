package com.vortx.android.player.extras

import android.content.Context
import androidx.compose.animation.core.withInfiniteAnimationFrameMillis
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.focusable
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.input.key.type
import com.vortx.android.ui.theme.VortXGlass
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin

/**
 * User-selectable look for the player seek bar, the Android port of Apple `app/SourcesShared/SeekBarStyle.swift`.
 *
 * The GEOMETRY is identical across styles (the played fraction, the knob, the chapter ticks, and the skip
 * bands all live in the player and never change); only the TRACK rendering swaps, so choosing a style can
 * never affect scrubbing. Every animated style derives its motion from a CONTINUOUS clock (Compose's
 * infinite-animation frame time), not a repeating tween, so a "Wave" actually travels and never seams;
 * static styles ignore the clock so the per-frame redraw can be paused.
 *
 * DIVERGENCE from Apple, deliberate and documented: Apple draws its glows with a real `GraphicsContext`
 * blur filter. Compose has no cheap per-frame blur in a `DrawScope` (a real blur needs a `graphicsLayer`
 * RenderEffect, API 31+, and a layer allocation per frame), so the glow styles here approximate the halo
 * with two or three layered translucent draws. The motion and progress reading are identical; only the
 * softness of the halo differs, which is a visual nicety, not behavior.
 *
 * Device-wide setting persisted under Apple's EXACT key and value strings ([KEY], the `storageValue`s), in
 * the shared `vortx_settings` file, so a style chosen on Apple or web rides the same cross-device settings
 * blob and takes effect here with no UI involved (the same-key mandate).
 */
enum class SeekBarStyle(val storageValue: String, val displayName: String, val animated: Boolean) {
    CLASSIC("classic", "Classic", false),
    GRADIENT("gradient", "Gradient Sweep", true),
    GLOW("glow", "Breathing Glow", true),
    WAVE("wave", "Wave", true),
    HEARTBEAT("heartbeat", "Heartbeat", true),
    PULSE("pulse", "Ripple", true),
    DOTS("dots", "Beads", true),
    EQUALIZER("equalizer", "Equalizer", true),
    MINIMAL("minimal", "Minimal", false),
    NEON("neon", "Neon Comet", true),
    RIBBON("ribbon", "Liquid", true),
    COMET("comet", "Comet", true),
    SEGMENTS("segments", "Runner", true),
    LADDER("ladder", "Spectrum", true);

    companion object {
        /** UserDefaults/SharedPreferences key, byte-for-byte Apple's (`SeekBarStyle.storageKey`). */
        const val KEY = "stremiox.player.seekBarStyle"

        private const val SETTINGS_FILE = "vortx_settings"

        /** Unknown/absent reads back as [CLASSIC], matching Apple's default for older installs. */
        fun fromStorage(raw: String?): SeekBarStyle = entries.firstOrNull { it.storageValue == raw } ?: CLASSIC

        fun current(context: Context): SeekBarStyle = fromStorage(
            context.applicationContext
                .getSharedPreferences(SETTINGS_FILE, Context.MODE_PRIVATE)
                .getString(KEY, null),
        )

        fun setCurrent(context: Context, style: SeekBarStyle) {
            context.applicationContext
                .getSharedPreferences(SETTINGS_FILE, Context.MODE_PRIVATE)
                .edit()
                .putString(KEY, style.storageValue)
                .apply()
        }

        /** The choices Settings offers, in Apple's declaration order. `storageValue` persists. */
        val choices: List<SeekBarStyle> = entries.toList()
    }
}

/**
 * A skippable segment drawn as a coloured band on the scrubber (intro / recap / credits / preview). Seconds,
 * not fractions, so the caller does not recompute on every duration tick; [StyledScrubber] converts against
 * its `durationSeconds`. The colour is chosen by the caller from the segment kind (kept out of this file so
 * the drawing layer stays decoupled from the skip model). Mirrors the skip bands the Apple player overlays.
 * [kind] is the segment's wire kind ("credits", ...) when the caller knows it; the time label's Ends at reads the
 * credits start from it, and the drawing ignores it.
 */
data class SkipBand(val startSeconds: Double, val endSeconds: Double, val color: Color, val kind: String? = null)

internal class ScrubDrag(
    private val preview: (Float) -> Unit,
    private val commit: (Float) -> Unit,
    private val cancelPreview: () -> Unit,
) {
    private var lastFraction: Float? = null

    fun move(x: Float, width: Int) {
        if (width <= 0 || !x.isFinite()) return cancel()
        val fraction = (x / width.toFloat()).coerceIn(0f, 1f)
        lastFraction = fraction
        preview(fraction)
    }

    fun end() {
        val fraction = lastFraction ?: return
        lastFraction = null
        commit(fraction)
    }

    fun cancel() {
        if (lastFraction == null) return
        lastFraction = null
        cancelPreview()
    }
}

/**
 * The full player scrubber: a styled track ([SeekBarStyle]) with a YouTube-style buffered-ahead band,
 * chapter ticks, skip bands, and a grabbable knob, owning its own drag gesture. The Android analogue of the
 * Apple player's `SeekBarTrack` + its knob/tick/band overlays, collapsed into one interactive control so the
 * geometry the drawing uses is exactly the geometry the finger scrubs (no thumb-radius mismatch).
 *
 * Controlled component: [displayProgress] is what to draw (the caller passes the live position fraction, or
 * the in-flight scrub fraction while dragging). Only a tap or a completed drag commits a seek.
 * [onScrubCancel] drops the preview without moving this player or any party guests.
 */
@Composable
internal fun StyledScrubber(
    scrubOwner: Any,
    displayProgress: Float,
    bufferedFraction: Float,
    durationSeconds: Double,
    accent: Color,
    style: SeekBarStyle,
    animated: Boolean,
    chapterStartsSeconds: List<Double>,
    skipBands: List<SkipBand>,
    enabled: Boolean,
    onScrubCancel: () -> Unit,
    onScrub: (Float) -> Unit,
    onScrubEnd: (Float) -> Unit,
    /// Non-null only for the TV player. A Canvas has semantics but is not inherently remote-focusable,
    /// so the host provides this small, explicit D-pad seek seam instead of making every phone scrubber
    /// a keyboard target.
    tvSeekStepMs: Long = 0L,
    onTvSeekBy: ((Long) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    // Continuous motion clock (seconds, monotonic, never resets), paused for static styles and while the
    // caller freezes motion (e.g. playback paused). withInfiniteAnimationFrameMillis calls back every frame
    // and never returns; LaunchedEffect cancels it when a key changes or on dispose.
    var timeSeconds by remember { mutableStateOf(0.0) }
    LaunchedEffect(style, animated) {
        if (animated && style.animated) {
            withInfiniteAnimationFrameMillis { frameMs -> timeSeconds = frameMs / 1000.0 }
        }
    }

    val progress = displayProgress.coerceIn(0f, 1f)
    val buffered = bufferedFraction.coerceIn(0f, 1f)

    // Keep duration and callbacks fresh within one playback session. A source change
    // disposes the old gesture, including if the detector never delivered a cancel.
    val finish by key(scrubOwner) { rememberUpdatedState(onScrubEnd) }
    val gesture = if (!enabled) {
        Modifier
    } else {
        Modifier
            .pointerInput(scrubOwner) {
                detectTapGestures { offset ->
                    if (size.width > 0 && offset.x.isFinite()) {
                        finish((offset.x / size.width.toFloat()).coerceIn(0f, 1f))
                    }
                }
            }
            .pointerInput(scrubOwner) {
                val drag = ScrubDrag(onScrub, { finish(it) }, onScrubCancel)
                try {
                    detectHorizontalDragGestures(
                        onDragStart = { drag.move(it.x, size.width) },
                        onHorizontalDrag = { change, _ -> drag.move(change.position.x, size.width) },
                        onDragEnd = drag::end,
                        onDragCancel = drag::cancel,
                    )
                } finally {
                    drag.cancel()
                }
            }
    }

    // AUDIT 12 a11y: this is a bare canvas to TalkBack otherwise - no name, no position, no way to
    // know where playback stands. Expose it as a progress node announcing "X of Y".
    val announcedCurrent = (progress * durationSeconds).toLong()
    val announcedTotal = durationSeconds.toLong()
    val remoteFocus = if (enabled && onTvSeekBy != null && tvSeekStepMs > 0L) {
        Modifier
            .focusable()
            .onKeyEvent { event: KeyEvent ->
                // Holding Left/Right deliberately repeats relative seeks: Android sends repeat presses as
                // additional KeyDown events, matching the transport buttons' normal remote behavior.
                if (event.type != KeyEventType.KeyDown) return@onKeyEvent false
                when (event.key) {
                    Key.DirectionLeft -> {
                        onTvSeekBy(-tvSeekStepMs)
                        true
                    }
                    Key.DirectionRight -> {
                        onTvSeekBy(tvSeekStepMs)
                        true
                    }
                    else -> false
                }
            }
    } else {
        Modifier
    }
    Canvas(
        modifier = modifier
            // Caller-owned focus properties stay outside this focusable target, so TransportBar's Up
            // route to the header applies when the TV scrubber itself owns focus.
            .then(remoteFocus)
            .then(gesture)
            .semantics {
                contentDescription = "Playback position"
                stateDescription =
                    "${formatA11yClock(announcedCurrent)} of ${formatA11yClock(announcedTotal)}"
                progressBarRangeInfo = ProgressBarRangeInfo(progress, 0f..1f)
            }
    ) {
        drawScrubber(style, timeSeconds, progress, buffered, durationSeconds, accent, chapterStartsSeconds, skipBands)
    }
}

internal fun DrawScope.drawScrubber(
    style: SeekBarStyle,
    timeSeconds: Double,
    progress: Float,
    buffered: Float,
    durationSeconds: Double,
    accent: Color,
    chapterStartsSeconds: List<Double>,
    skipBands: List<SkipBand>,
) {
    // Give dark profile colours more lift while preserving the hue of already bright ones.
    val brightness = accent.red * .21f + accent.green * .72f + accent.blue * .07f
    val played = Color.White.copy(alpha = max(.16f, .52f - .7f * brightness)).compositeOver(accent)
    drawSeekBar(style, timeSeconds, progress, played, Color.White.copy(alpha = VortXGlass.seekRemainingAlpha))
    drawBufferedBand(progress, buffered)
    drawSkipBands(durationSeconds, skipBands)
    drawChapterTicks(durationSeconds, chapterStartsSeconds)
    drawKnob(progress, played)
}

// ---------------------------------------------------------------------------------------------------
// Overlays shared by every style (buffered band, skip bands, chapter ticks, knob).
// ---------------------------------------------------------------------------------------------------

// One narrow under-stroke follows the actual artwork, including gaps between bars.
// Its lower edge is slightly deeper so the controls float even over a white video frame.
private val railEdge = Color.Black.copy(alpha = .80f)

private fun DrawScope.raisedBar(color: Color, topLeft: Offset, size: Size, cornerRadius: CornerRadius) {
    val edge = max(1f, this.size.height * .03f)
    drawRoundRect(railEdge, topLeft - Offset(edge, edge * .5f),
        Size(size.width + edge * 2f, size.height + edge * 2f), CornerRadius(cornerRadius.x + edge))
    drawRoundRect(color, topLeft, size, cornerRadius)
}

/** Loaded but not yet played, from the playhead to the buffered edge. */
private fun DrawScope.drawBufferedBand(progress: Float, buffered: Float) {
    if (buffered <= progress) return
    val h = size.height
    val th = max(3f, h * 0.30f)
    val y = (h - th) / 2f
    val startX = size.width * progress
    val endX = size.width * min(1f, buffered)
    val bw = max(0f, endX - startX)
    if (bw <= 0.5f) return
    raisedBar(
        color = Color.White.copy(alpha = VortXGlass.seekBufferedAlpha),
        topLeft = Offset(startX, y),
        size = Size(bw, th),
        cornerRadius = CornerRadius(th / 2f),
    )
}

/** Translucent coloured bands for skippable intro/recap/credits/preview segments, over the track. */
private fun DrawScope.drawSkipBands(durationSeconds: Double, bands: List<SkipBand>) {
    if (!durationSeconds.isFinite() || durationSeconds <= 0.0 || bands.isEmpty()) return
    val h = size.height
    val th = max(4f, h * 0.5f)
    val y = (h - th) / 2f
    bands.forEach { band ->
        if (!band.startSeconds.isFinite() || !band.endSeconds.isFinite()) return@forEach
        val start = (band.startSeconds / durationSeconds).toFloat().coerceIn(0f, 1f)
        val end = (band.endSeconds / durationSeconds).toFloat().coerceIn(0f, 1f)
        val bw = max(0f, (end - start) * size.width)
        if (bw <= 0.5f) return@forEach
        raisedBar(
            color = band.color.copy(alpha = VortXGlass.seekSegmentAlpha),
            topLeft = Offset(size.width * start, y),
            size = Size(bw, th),
            cornerRadius = CornerRadius(th / 4f),
        )
    }
}

/** Thin vertical ticks at chapter boundaries (the interior ones; the 0 and end edges are skipped). */
private fun DrawScope.drawChapterTicks(durationSeconds: Double, chapterStartsSeconds: List<Double>) {
    if (!durationSeconds.isFinite() || durationSeconds <= 0.0 || chapterStartsSeconds.size < 2) return
    val h = size.height
    chapterStartsSeconds.forEach { startSec ->
        val f = (startSec / durationSeconds).toFloat()
        if (!f.isFinite() || f <= 0.001f || f >= 0.999f) return@forEach
        val x = size.width * f
        drawLine(railEdge, Offset(x, h * .15f), Offset(x, h * .85f + 1f), strokeWidth = 4f)
        drawLine(
            color = Color.White.copy(alpha = 0.85f),
            start = Offset(x, h * 0.15f),
            end = Offset(x, h * 0.85f),
            strokeWidth = 2f,
        )
    }
}

/** A white grab-knob with an accent ring at the playhead. Doubles as the unambiguous progress marker. */
private fun DrawScope.drawKnob(progress: Float, accent: Color) {
    val cx = size.width * progress
    val cy = size.height / 2f
    drawCircle(color = accent.copy(alpha = 0.35f), radius = size.height * 0.42f, center = Offset(cx, cy))
    drawCircle(railEdge, radius = size.height * .32f, center = Offset(cx, cy + size.height * .025f))
    drawCircle(color = accent, radius = size.height * 0.26f, center = Offset(cx, cy))
    drawCircle(color = Color.White, radius = size.height * 0.18f, center = Offset(cx, cy))
}

// ---------------------------------------------------------------------------------------------------
// Style dispatch + renderers (faithful ports of Apple's SeekBarRenderer, blur approximated by layering).
// ---------------------------------------------------------------------------------------------------

private fun DrawScope.drawSeekBar(style: SeekBarStyle, t: Double, p: Float, accent: Color, track: Color) {
    when (style) {
        SeekBarStyle.CLASSIC -> capsule(p, accent, track, thickness = 1.0f)
        SeekBarStyle.MINIMAL -> capsule(p, accent, track, thickness = 0.4f)
        SeekBarStyle.GLOW -> breathingGlow(t, p, accent, track)
        SeekBarStyle.GRADIENT -> gradientSweep(t, p, accent, track)
        SeekBarStyle.WAVE -> wave(t, p, accent, track)
        SeekBarStyle.HEARTBEAT -> heartbeat(t, p, accent, track)
        SeekBarStyle.PULSE -> ripple(t, p, accent, track)
        SeekBarStyle.DOTS -> beads(t, p, accent, track)
        SeekBarStyle.EQUALIZER -> equalizer(t, p, accent, track)
        SeekBarStyle.NEON -> comet(t, p, accent, track, neon = true)
        SeekBarStyle.COMET -> comet(t, p, accent, track, neon = false)
        SeekBarStyle.RIBBON -> liquid(t, p, accent, track)
        SeekBarStyle.SEGMENTS -> runner(t, p, accent, track)
        SeekBarStyle.LADDER -> spectrum(t, p, accent, track)
    }
}

/** Centred capsule track + played fill, optional layered halo. Base of classic / minimal / glow. */
private fun DrawScope.capsule(p: Float, accent: Color, track: Color, thickness: Float, glow: Float = 0f) {
    val w = size.width
    val h = size.height
    val th = max(4f, h * 0.42f * thickness)
    val y = (h - th) / 2f
    raisedBar(track, Offset(0f, y), Size(w, th), CornerRadius(th / 2f))
    val fw = max(0f, w * p)
    if (glow > 0f) {
        // Layered translucent halo (blur approximation): two wider, fainter fills under the crisp one.
        drawRoundRect(accent.copy(alpha = 0.18f), Offset(0f, y - glow), Size(fw, th + glow * 2f), CornerRadius((th + glow * 2f) / 2f))
        drawRoundRect(accent.copy(alpha = 0.28f), Offset(0f, y - glow / 2f), Size(fw, th + glow), CornerRadius((th + glow) / 2f))
    }
    drawRoundRect(accent, Offset(0f, y), Size(fw, th), CornerRadius(th / 2f))
}

/** Breathing Glow: a plain fill whose halo swells in and out on a slow cycle. */
private fun DrawScope.breathingGlow(t: Double, p: Float, accent: Color, track: Color) {
    val breath = (0.5 + 0.5 * sin(t * 1.6)).toFloat()
    capsule(p, accent, track, thickness = 1.0f, glow = 3f + 9f * breath)
}

/** Traveling sine wave whose phase scrolls with t; played portion re-stroked bright. */
private fun DrawScope.wave(t: Double, p: Float, accent: Color, track: Color) {
    val w = size.width
    val h = size.height
    val mid = h / 2f
    val phase = t * 3.4
    val wavelength = max(26.0, (w / 12f).toDouble())
    val k = 2 * PI / wavelength
    val curve = Path().apply {
        moveTo(0f, mid)
        var x = 0f
        while (x <= w) {
            val yy = mid - (sin(x * k + phase)).toFloat() * (h * 0.30f)
            lineTo(x, yy)
            x += 2f
        }
    }
    translate(top = .5f) { drawPath(curve, railEdge, style = Stroke(width = 6f)) }
    drawPath(curve, track, style = Stroke(width = 3f))
    clipRect(right = max(0.1f, w * p)) {
        drawPath(curve, accent, style = Stroke(width = 3.5f))
    }
}

/** Hospital-monitor heartbeat sweep over a two-tone baseline. */
private fun DrawScope.heartbeat(t: Double, p: Float, accent: Color, track: Color) {
    val w = size.width
    val h = size.height
    val mid = h / 2f
    val amp = h * 0.40f
    drawLine(railEdge, Offset(0f, mid + .5f), Offset(w, mid + .5f), strokeWidth = 5f)
    drawLine(track, Offset(0f, mid), Offset(w, mid), strokeWidth = 2.5f)
    clipRect(right = max(0.1f, w * p)) {
        drawLine(accent, Offset(0f, mid), Offset(w * p, mid), strokeWidth = 2.5f)
    }
    val sx = ((t * 0.45) % 1.0).toFloat() * w
    val spike = Path().apply {
        moveTo(max(0f, sx - 42f), mid)
        listOf(
            -18f to 0f, -10f to amp * 0.2f, -4f to -amp, 2f to amp * 0.5f, 8f to 0f, 42f to 0f,
        ).forEach { (dx, dy) -> lineTo(sx + dx, mid + dy) }
    }
    translate(top = .5f) { drawPath(spike, railEdge, style = Stroke(width = 5f)) }
    drawPath(spike, accent, style = Stroke(width = 3f))
    drawCircle(Color.White, radius = 3f, center = Offset(sx, mid))
}

/** Concentric rings emanating from the playhead. */
private fun DrawScope.ripple(t: Double, p: Float, accent: Color, track: Color) {
    val w = size.width
    val h = size.height
    val mid = h / 2f
    val th = max(4f, h * 0.34f)
    val y = (h - th) / 2f
    raisedBar(track, Offset(0f, y), Size(w, th), CornerRadius(th / 2f))
    drawRoundRect(accent, Offset(0f, y), Size(max(0f, w * p), th), CornerRadius(th / 2f))
    val cx = w * p
    val maxR = h * 1.7f
    val rings = 3
    for (kk in 0 until rings) {
        val frac = ((t * 0.8 + kk.toDouble() / rings) % 1.0).toFloat()
        val r = frac * maxR
        drawCircle(accent.copy(alpha = (1 - frac) * 0.6f), radius = r, center = Offset(cx, mid), style = Stroke(width = 2f))
    }
    drawCircle(Color.White, radius = 3.5f, center = Offset(cx, mid))
}

/** Row of beads, played side solid accent, with a brightening wet edge. */
private fun DrawScope.beads(t: Double, p: Float, accent: Color, track: Color) {
    val w = size.width
    val h = size.height
    val mid = h / 2f
    val count = max(8, (w / 16f).toInt())
    val spacing = w / count
    val r = min(h, spacing) * 0.24f
    val hx = ((t * 0.5) % 1.0).toFloat() * max(1f, w * p)
    for (i in 0 until count) {
        val cx = spacing * (i + 0.5f)
        val played = cx <= w * p
        val boost = if (played) max(0f, 1 - abs(cx - hx) / 36f) else 0f
        val rad = r * (if (played) 1.0f + 0.5f * boost else 0.7f)
        drawCircle(railEdge, radius = rad + 1f, center = Offset(cx, mid + .5f))
        drawCircle(if (played) accent else track, radius = rad, center = Offset(cx, mid))
    }
}

/** VU bars that bounce, each with its own frequency/phase. */
private fun DrawScope.equalizer(t: Double, p: Float, accent: Color, track: Color) {
    val w = size.width
    val h = size.height
    val count = max(10, (w / 12f).toInt())
    val spacing = w / count
    val bw = spacing * 0.5f
    for (i in 0 until count) {
        val cx = spacing * (i + 0.5f)
        val played = cx <= w * p
        val freq = 3.0 + (i % 5) * 0.8
        val phase = i * 0.9
        val base = if (played) 0.35f else 0.18f
        val amp = if (played) 0.55f else 0.12f
        val bh = h * (base + amp * (0.5f + 0.5f * sin(t * freq + phase).toFloat()))
        raisedBar(
            if (played) accent else track,
            Offset(cx - bw / 2f, (h - bh) / 2f),
            Size(bw, bh),
            CornerRadius(bw / 2f),
        )
    }
}

/** Comet (and Neon, louder): two-tone track with a glowing head that leaves a fading trail. */
private fun DrawScope.comet(t: Double, p: Float, accent: Color, track: Color, neon: Boolean) {
    val w = size.width
    val h = size.height
    val mid = h / 2f
    val th = if (neon) max(5f, h * 0.4f) else max(4f, h * 0.28f)
    val y = (h - th) / 2f
    raisedBar(track, Offset(0f, y), Size(w, th), CornerRadius(th / 2f))
    val headX = w * p
    if (neon) {
        drawRoundRect(accent.copy(alpha = 0.35f), Offset(0f, y - 4f), Size(headX, th + 8f), CornerRadius((th + 8f) / 2f))
    }
    drawRoundRect(accent, Offset(0f, y), Size(headX, th), CornerRadius(th / 2f))
    val n = 6
    for (kk in 0 until n) {
        val frac = kk.toFloat() / n
        val x = headX - frac * 36f
        if (x <= 0f) continue
        val r = (1 - frac) * (h * 0.22f)
        drawCircle(accent.copy(alpha = (1 - frac) * 0.5f), radius = r, center = Offset(x, mid))
    }
    val pulse = (0.85 + 0.15 * sin(t * 4)).toFloat()
    val hr = h * 0.32f * pulse
    drawCircle(accent.copy(alpha = 0.85f), radius = hr, center = Offset(headX, mid))
    drawCircle(Color.White.copy(alpha = 0.95f), radius = hr * 0.6f, center = Offset(headX, mid))
}

/** Gradient fill with a bright sheen that sweeps across the played region and wraps. */
private fun DrawScope.gradientSweep(t: Double, p: Float, accent: Color, track: Color) {
    val w = size.width
    val h = size.height
    val th = max(5f, h * 0.42f)
    val y = (h - th) / 2f
    raisedBar(track, Offset(0f, y), Size(w, th), CornerRadius(th / 2f))
    val fw = max(0.1f, w * p)
    clipRect(right = fw, top = y, bottom = y + th) {
        drawRoundRect(accent.copy(alpha = 0.75f), Offset(0f, y), Size(fw, th), CornerRadius(th / 2f))
        val band = fw + 70f
        val cx = ((t * 130) % band).toFloat()
        drawRoundRect(Color.White.copy(alpha = 0.35f), Offset(cx - 22f, y), Size(44f, th), CornerRadius(th / 2f))
    }
}

/** Liquid: a thick vessel filled to the playhead with a sloshing surface from two summed sines. */
private fun DrawScope.liquid(t: Double, p: Float, accent: Color, track: Color) {
    val w = size.width
    val h = size.height
    val th = max(8f, h * 0.72f)
    val top = (h - th) / 2f
    raisedBar(track, Offset(0f, top), Size(w, th), CornerRadius(th / 2f))
    val fw = max(0.1f, w * p)
    clipRect(right = fw, top = top, bottom = top + th) {
        val baseY = top + th * 0.2f
        val path = Path().apply {
            moveTo(0f, top + th)
            var x = 0f
            while (x <= fw) {
                val yy = baseY + (sin(x * 0.05 + t * 2.2)).toFloat() * 2.6f + (sin(x * 0.12 - t * 1.6)).toFloat() * 1.8f
                lineTo(x, yy)
                x += 3f
            }
            lineTo(fw, top + th)
            close()
        }
        drawPath(path, accent)
    }
}

/** Runner: contiguous lit segments with a glowing highlight chasing along the played region. */
private fun DrawScope.runner(t: Double, p: Float, accent: Color, track: Color) {
    val w = size.width
    val h = size.height
    val count = max(12, (w / 20f).toInt())
    val spacing = w / count
    val bw = spacing * 0.7f
    val bh = max(5f, h * 0.42f)
    val y = (h - bh) / 2f
    val hx = ((t * 0.6) % 1.0).toFloat() * max(1f, w * p)
    for (i in 0 until count) {
        val cx = spacing * (i + 0.5f)
        val played = cx <= w * p
        val boost = if (played) max(0f, 1 - abs(cx - hx) / 40f) else 0f
        if (boost > 0f) {
            drawRoundRect(accent.copy(alpha = boost * 0.5f), Offset(cx - bw / 2f - 3f, y - 3f), Size(bw + 6f, bh + 6f), CornerRadius(bh / 2f))
        }
        raisedBar(if (played) accent else track, Offset(cx - bw / 2f, y), Size(bw, bh), CornerRadius(bh / 2f))
    }
}

/** Spectrum: thin symmetric ticks about the centre line, each gently breathing. */
private fun DrawScope.spectrum(t: Double, p: Float, accent: Color, track: Color) {
    val w = size.width
    val h = size.height
    val mid = h / 2f
    val count = max(16, (w / 10f).toInt())
    val spacing = w / count
    val tw = max(1.5f, spacing * 0.3f)
    for (i in 0 until count) {
        val cx = spacing * (i + 0.5f)
        val played = cx <= w * p
        val env = if (played) 0.92f else 0.4f
        val mod = (0.7 + 0.3 * sin(t * 4 + i * 0.5)).toFloat()
        val th = h * env * mod
        raisedBar(
            if (played) accent else track,
            Offset(cx - tw / 2f, mid - th / 2f),
            Size(tw, th),
            CornerRadius(tw / 2f),
        )
    }
}


/// "H:MM:SS" / "M:SS" clock for the scrubber's TalkBack announcement (audit 12 a11y).
private fun formatA11yClock(totalSeconds: Long): String {
    val s = totalSeconds.coerceAtLeast(0L)
    val h = s / 3600
    val m = (s % 3600) / 60
    val sec = s % 60
    return if (h > 0) "%d:%02d:%02d".format(h, m, sec) else "%d:%02d".format(m, sec)
}
