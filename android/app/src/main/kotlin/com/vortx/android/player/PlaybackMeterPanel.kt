package com.vortx.android.player

import android.content.Context
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import androidx.annotation.StringRes
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.R
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive

/** All ticking state stays in the mounted panel. A seek, switch or output change replaces this group. */
@Composable
internal fun PlaybackMeterPanel(source: PlaybackMeterSource?, tv: Boolean, active: () -> Boolean) {
    if (source == null || !active()) {
        Text(stringResource(R.string.playback_meter_wait), color = Color.White, fontSize = 15.sp,
            modifier = Modifier.padding(8.dp))
        return
    }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val context = LocalContext.current
    val current by rememberUpdatedState(active)
    var history by remember { mutableStateOf(emptyList<MeterPoint>()) }
    var thermal by remember { mutableStateOf<Int?>(null) }
    fun visible() = lifecycle.currentState == Lifecycle.State.RESUMED && current()
    LaunchedEffect(lifecycle, source, context) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            val sampler = MeterSampler(source::openPlaybackMeter, SystemClock::elapsedRealtime)
            try {
                while (isActive) {
                    val samples = sampler.sample(::visible)
                    thermal = if (samples != null) thermalReading(context) else null
                    history = samples.orEmpty()
                    delay(1000L)
                }
            } finally {
                sampler.close()
                history = emptyList()
                thermal = null
            }
        }
    }

    Column(Modifier.fillMaxWidth().padding(top = 8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(stringResource(R.string.playback_meter_title), color = Color.White, fontSize = 18.sp,
            fontWeight = FontWeight.Bold, modifier = Modifier.semantics { heading() }.padding(horizontal = 8.dp))
        val latest = history.lastOrNull()?.takeIf { visible() }
        if (latest == null) {
            Text(stringResource(R.string.playback_meter_wait), color = Color.White, fontSize = 15.sp,
                modifier = Modifier.padding(8.dp))
            return@Column
        }
        Text(stringResource(R.string.playback_meter_scope), color = Color.White.copy(alpha = 0.85f),
            fontSize = 14.sp, modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp))
        MeterTrend(R.string.playback_meter_buffer, R.string.playback_meter_seconds, tv, history) { it.aheadS }
        MeterTrend(R.string.playback_meter_input, R.string.playback_meter_mbps, tv, history) { it.inputMbps }
        if (latest.positionS != null && latest.endS != null) {
            MeterRow(R.string.playback_meter_bounds, stringResource(R.string.playback_meter_positions,
                latest.positionS, latest.endS), tv)
        }
        latest.cacheRange?.let {
            MeterRow(R.string.playback_meter_cache, stringResource(R.string.playback_meter_positions,
                it.start, it.endInclusive), tv)
        }
        if (latest.observesPacing) {
            val intervals = latest.pacing?.let {
                stringResource(R.string.playback_meter_percentiles, it.medianMs, it.p95Ms, it.count)
            }
            MeterRow(R.string.playback_meter_pacing, intervals ?: stringResource(R.string.playback_meter_unavailable), tv)
        }
        latest.dropped?.let { MeterRow(R.string.playback_info_dropped, it.toString(), tv) }
        latest.decoderDrops?.let { MeterRow(R.string.playback_info_decoder_drops, it.toString(), tv) }
        latest.mistimed?.let { MeterRow(R.string.playback_meter_mistimed, it.toString(), tv) }
        latest.avSyncMs?.let { MeterRow(R.string.playback_meter_sync, stringResource(R.string.playback_meter_ms, it), tv) }
        thermal?.let { MeterRow(R.string.playback_meter_thermal, stringResource(it), tv) }
    }
}

@Composable
private fun MeterTrend(
    @StringRes name: Int, @StringRes units: Int, tv: Boolean, history: List<MeterPoint>, value: (MeterPoint) -> Double?,
) {
    val values = history.mapNotNull(value)
    val latest = value(history.last())
    val high = values.maxOrNull() ?: 0.0
    val elapsed = (history.last().atMs - history.first().atMs) / 1000L
    @Composable fun amount(number: Double): String {
        val text = if (number > 0 && number < .01) stringResource(R.string.playback_meter_small)
            else stringResource(R.string.playback_meter_number, number)
        return stringResource(units, text)
    }
    val span = if (latest != null && elapsed > 0 && values.size > 1)
        stringResource(R.string.playback_meter_range, elapsed, amount(values.min()), amount(high)) else null
    // Preserve the remote focus node as the first speed interval arrives or a reading disappears.
    val text = latest?.let { amount(it) } ?: stringResource(R.string.playback_meter_unavailable)
    MeterRow(name, text, tv, span) { ink ->
        if (latest != null) Canvas(Modifier.fillMaxWidth().height(26.dp)) {
            val step = size.width / 31f
            val minimum = 2.dp.toPx()
            drawRect(ink.copy(alpha = .10f))
            for (point in history) {
                val sample = value(point) ?: continue
                val age = (history.last().atMs - point.atMs) / 1000f
                val height = if (high > 0) (sample / high * size.height).toFloat().coerceAtLeast(minimum) else minimum
                drawRect(ink, Offset((30.1f - age) * step, size.height - height), Size(step * .8f, height))
            }
        }
    }
}

@Composable
private fun MeterRow(
    @StringRes name: Int, value: String, tv: Boolean, summary: String? = null,
    graph: (@Composable (Color) -> Unit)? = null,
) = key(name) {
    var focused by remember { mutableStateOf(false) }
    val ink = if (focused) Color.Black else Color.White
    Column(Modifier.fillMaxWidth().heightIn(min = 48.dp)
        .background(if (focused) Color.White else Color.White.copy(alpha = .08f), RoundedCornerShape(8.dp))
        .semantics(mergeDescendants = true) {}
        .onFocusChanged { focused = it.isFocused }.focusable()
        .padding(horizontal = 10.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(3.dp)) {
        Text(stringResource(name), color = ink.copy(alpha = .85f), fontSize = if (tv) 16.sp else 14.sp)
        Text(value, color = ink, fontSize = if (tv) 19.sp else 17.sp, fontWeight = FontWeight.Medium)
        graph?.invoke(if (focused) Color(0xFF164B69) else Color(0xFF8CDFEC))
        if (summary != null) Text(summary, color = ink.copy(alpha = .88f), fontSize = if (tv) 15.sp else 13.sp)
    }
}

@StringRes
private fun thermalReading(context: Context): Int? {
    if (Build.VERSION.SDK_INT < 29) return null
    val status = try {
        context.getSystemService(PowerManager::class.java)?.currentThermalStatus
    } catch (_: RuntimeException) {
        null
    }
    return when (status) {
        PowerManager.THERMAL_STATUS_NONE -> R.string.playback_meter_none
        PowerManager.THERMAL_STATUS_LIGHT -> R.string.playback_meter_light
        PowerManager.THERMAL_STATUS_MODERATE -> R.string.playback_meter_moderate
        PowerManager.THERMAL_STATUS_SEVERE -> R.string.playback_meter_severe
        PowerManager.THERMAL_STATUS_CRITICAL -> R.string.playback_meter_critical
        PowerManager.THERMAL_STATUS_EMERGENCY -> R.string.playback_meter_emergency
        PowerManager.THERMAL_STATUS_SHUTDOWN -> R.string.playback_meter_shutdown
        else -> null
    }
}
