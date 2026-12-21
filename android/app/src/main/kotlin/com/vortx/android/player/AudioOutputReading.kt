package com.vortx.android.player

import android.media.AudioFormat
import com.vortx.android.player.audio.AudioRouteKind

/** Player output, independent of source codec, saved mode and receiver capability. */
data class AudioOutputReading(
    val pcmChannels: Int? = null,
    val encoded: Boolean = false,
    val delaySeconds: Double? = null,
    val activeRoute: AudioRouteKind? = null,
)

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
