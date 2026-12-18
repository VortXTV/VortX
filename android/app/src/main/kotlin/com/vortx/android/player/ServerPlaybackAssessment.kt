package com.vortx.android.player

import android.view.Display
import com.vortx.android.mediaserver.MediaServerPlayback
import com.vortx.android.player.audio.AudioRouteKind

/** One physical mount only. A matching title, edition digest or opaque URL alone is insufficient. */
internal fun serverMountMatches(expected: MediaServerPlayback, mounted: AutoCloseable?, handle: String?) =
    mounted === expected && handle == expected.handle && expected.active()

internal enum class ServerSupport(val reason: String) {
    HANDLED("supported by Media3"),
    EXCEEDS("exceeds reported decoder limits"),
    PROTECTED("content protection unsupported"),
    UNSUPPORTED("format unsupported"),
    UNKNOWN("support unknown"),
}

internal enum class ServerCaptions(val label: String) { TEXT("Text"), IMAGE("Image"), UNKNOWN("Format unknown") }

internal fun serverCaptionType(mime: String?): ServerCaptions = when (mime) {
    "application/pgs", "application/vobsub", "application/dvbsubs" -> ServerCaptions.IMAGE
    "application/x-subrip", "text/vtt", "application/ttml+xml", "application/x-mp4-vtt",
    "text/x-ssa", "application/cea-608", "application/cea-708" -> ServerCaptions.TEXT
    // Media3 can expose decoded cues without identifying whether the input carried pictures or text.
    else -> ServerCaptions.UNKNOWN
}

internal data class ServerTrack(
    val id: Int, val support: ServerSupport, val type: ServerCaptions = ServerCaptions.UNKNOWN,
    val sidecar: Boolean? = null,
)

internal data class ServerFormats(
    val video: ServerSupport, val audio: ServerTrack?, val caption: ServerTrack?, val overlay: Boolean,
)

internal data class ServerVideoInput(
    val group: Int, val width: Int, val height: Int, val range: PlaybackDynamicRange,
    val selected: Boolean, val supported: Boolean, val clear: Boolean,
) {
    val detail: String get() = "$width × $height · " + when (range) {
        PlaybackDynamicRange.SDR -> "SDR"
        PlaybackDynamicRange.PQ -> "HDR (PQ)"
        else -> range.label ?: "Unknown"
    }
}

internal class ServerVideoChoice(val label: String, val detail: String, val choose: () -> Unit)

internal fun serverVideoAlternatives(
    videos: List<ServerVideoInput>, advertised: (PlaybackDynamicRange) -> Boolean?,
): List<ServerVideoInput> {
    if (videos.size !in 2..16 || videos.count { it.selected } != 1 || videos.any { !it.clear || it.group !in 0..255 } ||
        videos.map { it.group }.toSet().size != videos.size) return emptyList()
    return videos.filter { track ->
        !track.selected && track.supported && track.width in 160..16384 && track.height in 90..16384 &&
            when (track.range) {
                PlaybackDynamicRange.UNKNOWN -> false
                PlaybackDynamicRange.SDR -> true
                else -> advertised(track.range) == true
            }
    }
}

/** Offer only an unambiguous, supported alternative in the same file and audio role. */
internal fun PlayerState.serverStereoAlternative(): PlayerTrack? {
    if (hasError || hasEnded || engineFallbackReason != null ||
        startupEvidence != PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME || !matchesDecodedAudio()) return null
    val current = audioTracks.singleOrNull { it.selected } ?: return null
    if (audioTracks.map { it.id }.toSet().size != audioTracks.size) return null
    return audioTracks.singleOrNull { other ->
        other.id >= 0 && !other.selected && other.fileAudio && other.channels == 2 &&
            other.lang.equals(current.lang, ignoreCase = true) &&
            other.disposition.commentary == current.disposition.commentary &&
            other.disposition.described == current.disposition.described &&
            other.disposition.hearingImpaired == current.disposition.hearingImpaired
    }
}

/** Android advertises display capabilities separately from decoder support and actual HDR output. */
@Suppress("DEPRECATION")
internal fun serverDisplaySupport(display: Display?, input: PlaybackDynamicRange): Boolean? {
    val needed = when (input) {
        PlaybackDynamicRange.DOLBY_VISION -> Display.HdrCapabilities.HDR_TYPE_DOLBY_VISION
        PlaybackDynamicRange.HLG -> Display.HdrCapabilities.HDR_TYPE_HLG
        PlaybackDynamicRange.PQ -> Display.HdrCapabilities.HDR_TYPE_HDR10
        else -> return null
    }
    return try {
        display?.takeIf { it.isValid }?.hdrCapabilities?.supportedHdrTypes?.contains(needed)
    } catch (_: RuntimeException) { null }
}

/** Observations, never an instruction to change streams. No credentials, file labels or wire IDs enter the copy. */
internal fun serverPlaybackAssessment(
    state: PlayerState, formats: ServerFormats, sound: SoundPanelFacts, displayHdr: Boolean?, edition: Boolean,
): List<Pair<String, String>> {
    if (state.hasError || state.hasEnded || state.engineFallbackReason != null) return emptyList()
    val audio = state.audioTracks.filter { it.selected }
    val text = state.subtitleTracks.filter { it.selected }
    if (audio.size > 1 || text.size > 1 || audio.singleOrNull()?.id != formats.audio?.id ||
        text.singleOrNull()?.id != formats.caption?.id || (formats.overlay && text.isNotEmpty())) return emptyList()
    val voice = audio.singleOrNull()
    val data = state.metadata
    val audioMatches = state.matchesDecodedAudio()
    val pcm = sound.output?.pcmChannels?.takeIf { it in 1..64 }
    val output = when {
        voice == null -> "No audio selected"
        !audioMatches -> "Current audio input unconfirmed"
        sound.route == null || sound.route == AudioRouteKind.UNKNOWN -> "Output route unknown"
        sound.output?.encoded == true -> "Encoded audio · receiver decoding unconfirmed"
        pcm == null -> "Output channels unknown"
        data.audioChannels > pcm -> "${data.audioChannels}-channel input · $pcm-channel PCM output"
        else -> "$pcm-channel PCM output"
    }
    val subtitle = when {
        formats.overlay -> "App-rendered text"
        formats.caption == null -> "No subtitle track selected"
        else -> buildList {
            if (text.single().forced) add("Forced")
            when (formats.caption.sidecar) {
                true -> add("Sidecar")
                false -> add("Embedded")
                null -> Unit
            }
            add(formats.caption.type.label)
            add(formats.caption.support.reason)
            if (formats.caption.type == ServerCaptions.IMAGE && formats.caption.support != ServerSupport.HANDLED)
                add("try a text track")
        }.joinToString(" · ")
    }
    val hdr = when (data.dynamicRange) {
        PlaybackDynamicRange.SDR -> null
        PlaybackDynamicRange.UNKNOWN -> "Input range unknown"
        else -> {
            val mode = if (data.dynamicRange == PlaybackDynamicRange.PQ) "HDR10" else data.dynamicRange.label ?: "HDR"
            when (displayHdr) {
                true -> "$mode advertised"
                false -> "$mode not advertised · check picture or choose another version"
                null -> "$mode support unknown"
            }
        }
    }
    val supports = listOfNotNull(formats.video, formats.audio?.support?.takeIf { audioMatches }, formats.caption?.support)
    val stereo = edition && formats.video == ServerSupport.HANDLED &&
        (formats.audio?.support in listOf(ServerSupport.UNSUPPORTED, ServerSupport.EXCEEDS) ||
            formats.audio?.support == ServerSupport.HANDLED && pcm == 2 && data.audioChannels > 2 &&
            !sound.output.encoded && sound.route != null && sound.route != AudioRouteKind.UNKNOWN) &&
        state.serverStereoAlternative() != null
    val verdict = when {
        supports.any { it != ServerSupport.HANDLED && it != ServerSupport.UNKNOWN } ->
            "Playback limit · try another track or source"
        !edition || ServerSupport.UNKNOWN in supports || state.startupEvidence != PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME ||
            data.width <= 0 || data.height <= 0 || !audioMatches || hdr != null && displayHdr != true ||
            formats.caption?.type == ServerCaptions.UNKNOWN || sound.route == null || sound.route == AudioRouteKind.UNKNOWN ||
            sound.output?.encoded == true || pcm == null || data.audioChannels !in 1..pcm -> "Compatibility unconfirmed"
        else -> "Media3 supports the selected formats"
    }
    return buildList {
        val version = if (edition) "Selected version" else "Version unconfirmed"
        add("Server playback" to "$version · original file · no conversion requested")
        add("Compatibility" to verdict)
        if (stereo) add("Playback options" to "Audio · supported stereo track available")
        add("Video decoder" to formats.video.reason)
        if (hdr != null) add("Display capability" to hdr)
        add("Audio selection" to when {
            formats.audio == null -> "No track selected"
            !audioMatches -> "Current audio input unconfirmed"
            voice?.disposition?.commentary == true -> "Commentary · ${formats.audio.support.reason}"
            voice?.disposition?.described == true -> "Audio description · ${formats.audio.support.reason}"
            else -> formats.audio.support.reason
        })
        add("Output check" to output)
        add("Captions" to subtitle)
    }
}
