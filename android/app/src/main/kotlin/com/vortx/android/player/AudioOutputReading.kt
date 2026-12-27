package com.vortx.android.player

import android.media.AudioFormat
import com.vortx.android.player.audio.AudioRouteKind

/** Player output, independent of source codec, saved mode and receiver capability. */
data class AudioOutputReading(
    val pcmChannels: Int? = null,
    val encoded: Boolean = false,
    val delaySeconds: Double? = null,
    val activeRoute: AudioRouteKind? = null,
    val formatLabel: String? = null,
    val sampleRate: Int? = null,
    val layout: String? = null,
)

// A compressed carrier's channel mask and rate do not describe the payload or receiver.
internal fun mpvAudioReading(ao: String?, format: String?, channels: Int?, delay: Double?,
    sampleRate: Int? = null, layout: String? = null): AudioOutputReading? {
    if (ao != "audiotrack" && ao != "opensles") return null
    val label = when (format) {
        "u8", "u8p" -> "8-bit PCM"
        "s16", "s16p" -> "16-bit PCM"
        "s32", "s32p" -> "32-bit PCM"
        "float", "floatp" -> "Float PCM"
        "double", "doublep" -> "Double PCM"
        "spdif-ac3" -> "AC3"
        "spdif-eac3" -> "EAC3"
        "spdif-dts" -> "DTS"
        "spdif-dts-hd" -> "DTS-HD"
        "spdif-truehd" -> "TrueHD"
        else -> return AudioOutputReading(delaySeconds = delay)
    }
    if (format.startsWith("spdif-")) return AudioOutputReading(encoded = true, delaySeconds = delay, formatLabel = label)
    return AudioOutputReading(pcmChannels = channels?.takeIf { it in 1..32 }, delaySeconds = delay,
        formatLabel = label, sampleRate = sampleRate?.takeIf { it > 0 }, layout = playbackLayout(layout, channels))
}

internal fun media3AudioReading(encoding: Int, channelMask: Int, sampleRate: Int? = null): AudioOutputReading? {
    val pcm = when (encoding) {
        AudioFormat.ENCODING_PCM_8BIT -> "8-bit PCM"
        AudioFormat.ENCODING_PCM_16BIT -> "16-bit PCM"
        AudioFormat.ENCODING_PCM_FLOAT -> "Float PCM"
        AudioFormat.ENCODING_PCM_24BIT_PACKED -> "24-bit PCM"
        AudioFormat.ENCODING_PCM_32BIT -> "32-bit PCM"
        else -> null
    }
    if (pcm != null) {
        if (channelMask <= AudioFormat.CHANNEL_OUT_DEFAULT || (channelMask and 3) != 0) return null
        val layout = when (channelMask) {
            AudioFormat.CHANNEL_OUT_MONO -> "Mono"
            AudioFormat.CHANNEL_OUT_STEREO -> "Stereo"
            AudioFormat.CHANNEL_OUT_QUAD -> "Quad"
            AudioFormat.CHANNEL_OUT_5POINT1 -> "5.1"
            AudioFormat.CHANNEL_OUT_5POINT1POINT2 -> "5.1.2"
            AudioFormat.CHANNEL_OUT_5POINT1POINT4 -> "5.1.4"
            AudioFormat.CHANNEL_OUT_7POINT1POINT2 -> "7.1.2"
            AudioFormat.CHANNEL_OUT_7POINT1POINT4 -> "7.1.4"
            AudioFormat.CHANNEL_OUT_7POINT1_SURROUND -> "7.1"
            else -> null
        }
        return AudioOutputReading(pcmChannels = channelMask.countOneBits(), formatLabel = pcm,
            sampleRate = sampleRate?.takeIf { it > 0 }, layout = layout)
    }
    val format = when (encoding) {
        AudioFormat.ENCODING_AC3 -> "AC3"
        AudioFormat.ENCODING_E_AC3 -> "EAC3"
        AudioFormat.ENCODING_E_AC3_JOC -> "EAC3 (JOC)"
        AudioFormat.ENCODING_DOLBY_TRUEHD -> "TrueHD"
        AudioFormat.ENCODING_DTS -> "DTS"
        AudioFormat.ENCODING_DTS_HD -> "DTS-HD"
        AudioFormat.ENCODING_IEC61937 -> "IEC 61937"
        else -> return null
    }
    return AudioOutputReading(encoded = true, formatLabel = format)
}
