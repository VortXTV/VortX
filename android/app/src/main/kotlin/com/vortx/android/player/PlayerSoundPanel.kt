package com.vortx.android.player

import android.media.AudioFormat
import com.vortx.android.player.audio.AudioRouteKind
import kotlin.math.roundToInt
import kotlinx.coroutines.CancellationException

internal const val ACTIVE_ANDROID_ROUTE = "Active Android audio route"

/** Player output, independent of source codec, saved mode and receiver capability. */
data class AudioOutputReading(
    val pcmChannels: Int? = null,
    val encoded: Boolean = false,
    val delaySeconds: Double? = null,
    val activeRoute: AudioRouteKind? = null,
)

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

// Encoded carriers may advertise two transport channels even for a multichannel payload.
internal fun mpvAudioReading(ao: String?, format: String?, channels: Int?, delay: Double?): AudioOutputReading? {
    if (ao != "audiotrack" && ao != "opensles") return null
    return when (format) {
        "u8", "s16", "s32", "float", "double", "u8p", "s16p", "s32p", "floatp", "doublep" ->
            AudioOutputReading(pcmChannels = channels?.takeIf { it in 1..32 }, delaySeconds = delay)
        "spdif-ac3", "spdif-dts", "spdif-dts-hd", "spdif-eac3", "spdif-truehd" ->
            AudioOutputReading(encoded = true, delaySeconds = delay)
        else -> AudioOutputReading(delaySeconds = delay)
    }
}

internal fun media3AudioReading(encoding: Int, channelMask: Int): AudioOutputReading? = when (encoding) {
    AudioFormat.ENCODING_PCM_8BIT, AudioFormat.ENCODING_PCM_16BIT, AudioFormat.ENCODING_PCM_FLOAT,
    AudioFormat.ENCODING_PCM_24BIT_PACKED, AudioFormat.ENCODING_PCM_32BIT ->
        if (channelMask > AudioFormat.CHANNEL_OUT_DEFAULT && (channelMask and 3) == 0)
            AudioOutputReading(pcmChannels = channelMask.countOneBits()) else null
    AudioFormat.ENCODING_AC3, AudioFormat.ENCODING_E_AC3, AudioFormat.ENCODING_E_AC3_JOC,
    AudioFormat.ENCODING_DOLBY_TRUEHD, AudioFormat.ENCODING_DTS, AudioFormat.ENCODING_DTS_HD,
    AudioFormat.ENCODING_IEC61937 -> AudioOutputReading(encoded = true)
    else -> null
}
