package com.vortx.android.player.mpv

import com.vortx.android.player.MeterReading
import com.vortx.android.player.PlayerState
import com.vortx.android.player.matchesDecodedAudio
import java.util.Locale
import org.json.JSONException
import org.json.JSONObject

// audio-params may describe an encoded transport instead of decoded samples. Its carrier
// channels and rate say nothing about the selected program, even if the track count is missing.
internal fun isMpvPcmInput(format: String?): Boolean = when (format) {
    "u8", "s16", "s32", "s64", "float", "double", "u8p", "s16p", "s32p", "s64p", "floatp", "doublep" -> true
    else -> false
}

private fun pcmCount(integer: (String) -> Int?) =
    integer("audio-params/channel-count")?.takeIf { it in 1..64 } ?: 0

internal fun mpvDecodedAudioChannels(string: (String) -> String?, integer: (String) -> Int?): Int {
    val format = string("audio-params/format")
    if (!isMpvPcmInput(format)) return 0
    val count = pcmCount(integer)
    return if (string("audio-params/format") == format) count else 0
}

/** Sample only an admitted entry. Native properties are independent reads, so bracket all of them. */
private fun <T> withMpvInputs(
    state: PlayerState,
    active: () -> Boolean,
    string: (String) -> String?,
    integer: (String) -> Int?,
    collect: (video: Boolean, audio: Boolean, pcm: Boolean) -> T,
): T? {
    if (!active()) return null
    val input = state.metadata
    val video = input.width > 0 && input.height > 0
    val audio = state.matchesDecodedAudio()
    val audioFormat = if (audio) string("audio-params/format") else null
    val pcm = isMpvPcmInput(audioFormat)
    val vid = if (video) string("vid")?.toIntOrNull() ?: return null else null
    fun matches(): Boolean {
        if (video && (vid != string("vid")?.toIntOrNull() || input.width != integer("video-params/w") ||
                input.height != integer("video-params/h"))) return false
        if (audio && (input.audioTrackId != string("aid")?.toIntOrNull() ||
                input.audioCodec != string("audio-codec-name") ||
                input.audioChannels != (if (pcm) pcmCount(integer) else 0) ||
                audioFormat != string("audio-params/format"))) return false
        return true
    }
    if (!matches()) return null
    val result = collect(video, audio, pcm)
    return result.takeIf { matches() && active() }
}

internal fun readMpvPlaybackInfo(
    state: PlayerState,
    active: () -> Boolean,
    string: (String) -> String?,
    integer: (String) -> Int?,
    number: (String) -> Double?,
): List<Pair<String, String>>? = withMpvInputs(state, active, string, integer) { video, audio, pcm ->
    buildList {
        fun bitrate(property: String, label: String) {
            number(property)?.takeIf { it.isFinite() && it >= 1000 }?.let { add(label to "${(it / 1000).toLong()} kbps") }
        }
        add("Player" to "VortX Player")
        string("file-format")?.let { add("Container" to it) }
        if (video) {
            string("video-format")?.let { add("Video format" to it) }
                ?: string("video-codec")?.let { add("Video codec" to it) }
            when (val decoder = string("hwdec-current")) {
                "no" -> add("Video decoder mode" to "Software")
                "mediacodec", "mediacodec-copy" -> {
                    add("Video decoder mode" to "Hardware")
                    add("Hardware decode" to decoder)
                }
            }
            val primaries = when (string("video-params/primaries")) {
                "bt.709" -> "BT.709"
                "bt.2020" -> "BT.2020"
                "display-p3" -> "Display P3"
                "dci-p3" -> "DCI-P3"
                else -> null
            }
            primaries?.let { add("Color primaries" to it) }
            number("container-fps")?.takeIf { it.isFinite() && it > 0 }
                ?.let { add("Frame rate" to String.format(Locale.ROOT, "%.3f fps", it)) }
            bitrate("video-bitrate", "Video bitrate")
            integer("frame-drop-count")?.takeIf { it >= 0 }?.let { add("Dropped frames" to it.toString()) }
            integer("decoder-frame-drop-count")?.takeIf { it >= 0 }?.let { add("Decoder drops" to it.toString()) }
        }
        if (audio) {
            if (pcm) {
                integer("audio-params/samplerate")?.takeIf { it > 0 }?.let { add("Sample rate" to "$it Hz") }
                string("audio-params/hr-channels")?.let { add("Input layout" to it) }
            }
            string("current-ao")?.let { add("Audio output" to it) }
            bitrate("audio-bitrate", "Audio bitrate")
        }
        number("demuxer-cache-duration")?.takeIf { it.isFinite() && it >= 0 }
            ?.let { add("Buffer ahead" to String.format(Locale.ROOT, "%.1fs", it)) }
    }
}

private fun cacheState(raw: String?): JSONObject? {
    if (raw == null || raw.length > 65536) return null
    return try {
        JSONObject(raw)
    } catch (_: JSONException) {
        null
    }
}

private fun JSONObject.measurement(name: String) =
    (opt(name) as? Number)?.toDouble()?.takeIf { it.isFinite() && it >= 0 }

/** A discontinuous cache can also contain old seeks. Only show the interval that owns the playhead. */
private fun JSONObject.cacheRange(position: Double?): ClosedFloatingPointRange<Double>? {
    if (position == null || !position.isFinite() || position < 0) return null
    val ranges = optJSONArray("seekable-ranges") ?: return null
    if (ranges.length() > 128) return null
    var match: ClosedFloatingPointRange<Double>? = null
    for (i in 0 until ranges.length()) {
        val range = ranges.optJSONObject(i) ?: continue
        val start = range.measurement("start") ?: continue
        val end = range.measurement("end") ?: continue
        if (start > position || end < position || end > 1.0e9 || start >= end) continue
        if (match != null) return null
        match = start..end
    }
    return match
}

internal fun readMpvMeter(
    state: PlayerState,
    active: () -> Boolean,
    string: (String) -> String?,
    integer: (String) -> Int?,
    number: (String) -> Double?,
): MeterReading? = withMpvInputs(state, active, string, integer) { video, audio, _ ->
    if (!video && !audio) return@withMpvInputs null
    val position = number("time-pos")
    val cache = cacheState(string("demuxer-cache-state"))
    MeterReading(
        positionS = position,
        endS = number("demuxer-cache-time"),
        aheadS = number("demuxer-cache-duration"),
        cacheRange = cache?.cacheRange(position),
        bytesPerSecond = cache?.measurement("raw-input-rate"),
        dropped = if (video) integer("frame-drop-count") else null,
        decoderDrops = if (video) integer("decoder-frame-drop-count") else null,
        mistimed = if (video) integer("mistimed-frame-count") else null,
        avSyncMs = if (video && audio) number("avsync")?.times(1000) else null,
    )
}
