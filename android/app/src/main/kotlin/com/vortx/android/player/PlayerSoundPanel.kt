package com.vortx.android.player

import com.vortx.android.player.audio.AudioRouteKind
import kotlin.math.roundToInt
import kotlinx.coroutines.CancellationException

internal const val ACTIVE_ANDROID_ROUTE = "Active Android audio route"

internal data class SoundPanelFacts(
    val route: AudioRouteKind? = null,
    val output: AudioOutputReading? = null,
) {
    fun requestLabel(selectable: Boolean, mode: AudioOutputMode): String =
        if (selectable) "Requested output · ${mode.label}" else "Media3 controls output automatically"

    val routeLabel: String get() = routeName(route)
    val activeRouteLabel: String get() = routeName(output?.activeRoute)

    private fun routeName(route: AudioRouteKind?): String = when (route) {
        AudioRouteKind.SPEAKER -> "Speakers"
        AudioRouteKind.WIRED -> "Wired"
        AudioRouteKind.BLUETOOTH -> "Bluetooth"
        AudioRouteKind.HDMI -> "HDMI"
        AudioRouteKind.USB -> "USB"
        AudioRouteKind.CAST -> "Remote output"
        AudioRouteKind.UNKNOWN, null -> "Unavailable"
    }

    val outputLabel: String get() = when {
        output?.encoded == true -> "Encoded audio"
        output?.pcmChannels == 1 -> "PCM · 1 channel"
        output?.pcmChannels != null -> "PCM · ${output.pcmChannels} channels"
        else -> "Unavailable"
    }

    val delayLabel: String get() {
        val seconds = output?.delaySeconds?.takeIf { it.isFinite() && it in -3600.0..3600.0 } ?: return "Unavailable"
        val ms = (seconds * 1000).roundToInt()
        return if (ms > 0) "+$ms ms" else "$ms ms"
    }
}

/** Discard a reading that spans a device change or an owner/engine retirement. */
internal suspend fun sampleSoundPanel(
    active: () -> Boolean,
    route: suspend () -> Pair<Int, AudioRouteKind>?,
    read: suspend (Int?) -> AudioOutputReading?,
): SoundPanelFacts {
    if (!active()) return SoundPanelFacts()
    return try {
        val before = route()
        if (!active()) return SoundPanelFacts()
        val reading = read(before?.first)
        if (route() == before && active()) SoundPanelFacts(before?.second, reading) else SoundPanelFacts()
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        SoundPanelFacts()
    } catch (_: UnsatisfiedLinkError) {
        SoundPanelFacts()
    }
}
