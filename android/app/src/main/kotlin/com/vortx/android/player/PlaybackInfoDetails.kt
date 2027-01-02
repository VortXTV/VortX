package com.vortx.android.player

import java.util.Locale

/** Only report the demuxer's own bounded format, never the URI, title or file extension. */
private fun containerName(raw: String): String? = when (raw.lowercase(Locale.ROOT)) {
    "matroska", "video/x-matroska", "audio/x-matroska", "application/x-matroska" -> "Matroska"
    "matroska,webm" -> "Matroska / WebM"
    "video/webm", "audio/webm", "webm" -> "WebM"
    "video/mp4", "audio/mp4", "application/mp4", "mp4" -> "MP4"
    "mov", "mov,mp4,m4a,3gp,3g2,mj2" -> "QuickTime / MP4"
    "video/mp2t", "mpegts", "mpegtsraw" -> "MPEG-TS"
    "video/mp2p", "mpeg" -> "MPEG-PS"
    "avi", "video/x-msvideo", "video/avi" -> "AVI"
    "flv", "video/x-flv" -> "FLV"
    "ogg", "audio/ogg", "video/ogg", "application/ogg" -> "Ogg"
    "flac", "audio/flac" -> "FLAC"
    "wav", "audio/wav", "audio/x-wav" -> "WAV"
    "mp3", "audio/mpeg" -> "MP3"
    else -> null
}

private fun videoFormatName(raw: String): String? = when (raw.lowercase(Locale.ROOT)) {
    "video/hevc", "hevc", "h265", "hev1", "hvc1" -> "HEVC"
    "video/avc", "avc", "avc1", "avc3", "h264" -> "H.264"
    "video/av01", "av01", "av1" -> "AV1"
    "video/dolby-vision", "dvhe", "dvh1", "dvav", "dva1" -> "Dolby Vision"
    "video/x-vnd.on2.vp9", "vp9", "vp09" -> "VP9"
    "video/x-vnd.on2.vp8", "vp8" -> "VP8"
    "video/mp4v-es", "mpeg4" -> "MPEG-4 Visual"
    "video/mpeg2", "mpeg2video" -> "MPEG-2"
    "video/wvc1", "vc1" -> "VC-1"
    "video/3gpp", "h263" -> "H.263"
    else -> null
}

/** A count alone cannot distinguish, for example, 6.0 from 5.1. */
internal fun playbackLayout(raw: String?, channels: Int?): String? {
    val name = raw?.lowercase(Locale.ROOT) ?: return null
    val count = when (name) {
        "mono" -> 1
        "stereo" -> 2
        "2.1", "3.0", "3.0(back)" -> 3
        "quad", "quad(side)", "3.1", "4.0" -> 4
        "4.1", "5.0", "5.0(side)" -> 5
        "5.1", "5.1(side)", "6.0", "6.0(front)", "hexagonal" -> 6
        "6.1", "6.1(back)", "6.1(front)", "7.0", "7.0(front)" -> 7
        "7.1", "7.1(wide)", "7.1(wide-side)", "octagonal", "5.1.2" -> 8
        "5.1.4", "7.1.2" -> 10
        "7.1.4" -> 12
        else -> return null
    }
    if (count != channels) return null
    return when (name) {
        "mono" -> "Mono"
        "stereo" -> "Stereo"
        else -> name
    }
}

private val codecComponent = Regex("(?:c2|OMX)\\.[a-zA-Z0-9_-]+(?:\\.[a-zA-Z0-9_-]+){1,9}")
internal fun validDecoderComponent(name: String): Boolean =
    name.length <= 100 && codecComponent.matches(name)

private val videoCodes = setOf("avc1", "avc3", "h264", "av01", "av1", "hevc", "hev1", "hvc1", "dvhe", "dvh1",
    "vp8", "vp9", "vp09", "mpeg2video", "mpeg4")
private val rate = Regex("[1-9][0-9]{0,7} kbps")
private val sampleRate = Regex("[1-9][0-9]{0,6} Hz")
private val frameRate = Regex("[0-9]{1,4}[.,][0-9]{3} fps")
private val dropCount = Regex("[0-9]{1,10}")
private val bufferSeconds = Regex("[0-9]{1,8}[.,][0-9]s")

/** The legacy stats surface can carry arbitrary engine text. Never render it wholesale. */
internal fun playbackInfoMeasurements(
    readings: List<Pair<String, String>>, video: Boolean, audio: Boolean, channels: Int,
): List<Pair<String, String>> = buildList {
    val fields = readings.toMap()
    fun addKnown(label: String, vararg values: String) {
        fields[label]?.takeIf { it in values }?.let { add(label to it) }
    }
    fun addMatching(label: String, pattern: Regex) {
        fields[label]?.takeIf(pattern::matches)?.let { add(label to it) }
    }
    if (!video && !audio) return@buildList
    addKnown("Player", "Media3", "VortX Player")
    fields["Container"]?.let(::containerName)?.let { add("Container" to it) }
    if (video) {
        val format = fields["Video format"]?.let(::videoFormatName)
            ?: fields["Video codec"]?.substringBefore(' ')?.substringBefore('.')?.lowercase(Locale.ROOT)
                ?.takeIf { it in videoCodes }
        format?.let { add("Video codec" to it) }
        addKnown("Video decoder mode", "Hardware", "Software")
        fields["Video decoder component"]?.takeIf(::validDecoderComponent)?.let { add("Video decoder component" to it) }
        addKnown("Hardware decode", "mediacodec", "mediacodec-copy")
        fields["Frame rate"]?.takeIf { frameRate.matches(it) && it.substringBefore(' ').replace(',', '.').toDouble() > 0 }
            ?.let { add("Frame rate" to it) }
        addKnown("Color primaries", "BT.709", "BT.2020", "Display P3", "DCI-P3")
        addKnown("Video bit depth", "8-bit", "10-bit", "12-bit", "16-bit")
        addMatching("Video bitrate", rate)
        addMatching("Dropped frames", dropCount)
        addMatching("Decoder drops", dropCount)
    }
    if (audio) {
        addKnown("Audio decoder mode", "Hardware", "Software")
        fields["Audio decoder component"]?.takeIf(::validDecoderComponent)?.let { add("Audio decoder component" to it) }
        playbackLayout(fields["Input layout"], channels)?.let { add("Input layout" to it) }
        addMatching("Sample rate", sampleRate)
        addMatching("Audio bitrate", rate)
        fields["Audio output"]?.takeIf { it == "audiotrack" || it == "opensles" }?.let { add("Audio driver" to it) }
    }
    addMatching("Buffer ahead", bufferSeconds)
}

internal const val ACTIVE_ANDROID_ROUTE = "Active Android audio route"

internal enum class PlaybackInfoSection { PLAYER, VIDEO, AUDIO, OUTPUT, PERFORMANCE, SOURCE }

/** Compatibility and listing claims are kept out of the live input and output groups. */
internal fun playbackInfoSections(rows: List<Pair<String, String>>): Map<PlaybackInfoSection, List<Pair<String, String>>> {
    val groups = rows.filter { (_, value) -> value.isNotBlank() && value != "Unknown" && value != "Unavailable" }
        .groupBy { (label, _) ->
            when (label) {
                "Player", "Container", "Selected subtitle track" -> PlaybackInfoSection.PLAYER
                "Video input", "Video codec", "Frame rate", "Video bitrate", "Video decoder mode", "Hardware decode",
                "Video decoder component", "Color primaries", "Video bit depth", "Dolby Vision input", "Dolby Vision layer",
                "Dolby Vision base layer", "Dolby Vision RPU metadata", "RPU compression" -> PlaybackInfoSection.VIDEO
                "Audio input", "Sample rate", "Input layout", "Audio bitrate", "Audio decoder mode",
                "Audio decoder component" -> PlaybackInfoSection.AUDIO
                "Video after filters", "Display mode", "Display HDR/SDR ratio", "Player audio output", "Output format",
                "Output layout", "Output sample rate", "Audio driver", "Expected Android route", ACTIVE_ANDROID_ROUTE ->
                    PlaybackInfoSection.OUTPUT
                "Buffer ahead", "Dropped frames", "Decoder drops" -> PlaybackInfoSection.PERFORMANCE
                else -> PlaybackInfoSection.SOURCE
            }
        }
    return groups.toSortedMap()
}
