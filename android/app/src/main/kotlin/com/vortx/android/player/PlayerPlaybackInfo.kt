package com.vortx.android.player

import com.vortx.android.engine.SourceRowFacts
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.NzbMediaLease
import com.vortx.android.usenet.selectedNzbMissingParts
import java.util.Locale
import kotlinx.coroutines.CancellationException

private const val UNKNOWN = "Unknown"
private val languages = Locale.getISOLanguages().toSet()
private val sizeClaim = Regex("[0-9]{1,6}(?:\\.[0-9]{1,3})? ?(?:GB|MB)")
private val qualityClaim = Regex("4K|[0-9]{3,4}p")
private val audioClaim = Regex("(?:ATMOS|TRUEHD|DTS-HD MA|DTS-HD|DTS|DD[+]?|AAC)(?: [57]\\.1)?")
private val pcmFormats = setOf("8-bit PCM", "16-bit PCM", "24-bit PCM", "32-bit PCM", "Float PCM", "Double PCM")
private val encodedFormats = setOf("AC3", "EAC3", "EAC3 (JOC)", "TrueHD", "DTS", "DTS-HD", "IEC 61937")

// Never echo a track title, a label in place of a language code, or an arbitrary tag suffix.
private fun language(raw: String?): String? {
    val base = raw?.trim()?.lowercase(Locale.ROOT)?.substringBefore('-')?.substringBefore('_') ?: return null
    val code = if (base.length == 3) TrackSelector.twoLetterFromTable(base) else base
    if (code == null || code !in languages) return null
    return Locale.forLanguageTag(code).getDisplayLanguage(Locale.ENGLISH)
}

/** Listing text can contain rates and binary units. Only structured bytes supply this size. */
internal fun playbackSourceFacts(source: StreamSource): SourceRowFacts {
    val bytes = source.videoSize
    val size = when {
        bytes == null || bytes < 1_000_000L -> null
        bytes < 1_000_000_000L -> String.format(Locale.US, "%.2f MB", bytes / 1_000_000.0)
        else -> String.format(Locale.US, "%.2f GB", bytes / 1_000_000_000.0)
    }
    return StreamRanking.badgeFacts(source, showSwarm = false).copy(size = size)
}

private fun SourceRowFacts.claims(): String = buildList {
    quality?.takeIf(qualityClaim::matches)?.let(::add)
    for (pill in pills) when {
        pill == "DV" -> add("Dolby Vision")
        pill in listOf("HDR", "HDR10", "HDR10+") || audioClaim.matches(pill) -> add(pill)
    }
    languages.mapNotNullTo(this) { code -> language(code)?.let { "$it audio" } }
    this@claims.size?.takeIf(sizeClaim::matches)?.let(::add)
}.joinToString(" · ").ifEmpty { UNKNOWN }

private fun PlaybackDynamicRange.description() = when (this) {
    PlaybackDynamicRange.UNKNOWN -> null
    PlaybackDynamicRange.SDR -> "SDR"
    PlaybackDynamicRange.PQ -> "HDR (PQ)"
    PlaybackDynamicRange.HLG -> "HLG"
    PlaybackDynamicRange.DOLBY_VISION -> "Dolby Vision"
}

internal fun displayModeLabel(width: Int, height: Int, hz: Float): String? {
    if (width <= 0 || height <= 0 || !hz.isFinite() || hz <= 0f) return null
    return String.format(Locale.US, "%d × %d · %.2f Hz", width, height, hz)
}

/** The same selector can be reused as tracks change. Require every comparable decoder fact to agree. */
internal fun PlayerState.matchesDecodedAudio(): Boolean {
    val track = audioTracks.singleOrNull { it.selected } ?: return false
    val inputLanguage = language(metadata.audioLanguage)
    val trackLanguage = language(track.lang)
    return metadata.audioSelected && metadata.audioTrackId == track.id &&
        (inputLanguage == null || trackLanguage == null || inputLanguage == trackLanguage) &&
        (track.channels <= 0 || metadata.audioChannels <= 0 || track.channels == metadata.audioChannels)
}

private const val MISSING_PARTS = "Missing parts"

/** Sample with Info so a paused screen updates even if decoder rows stay equal. Recheck on display. */
internal fun selectedFilePlaybackInfo(
    rows: List<Pair<String, String>>, playable: Playable, active: () -> Boolean,
): List<Pair<String, String>> {
    if (rows.isEmpty() || !active()) return emptyList()
    val lease = playable.playbackLease as? NzbMediaLease
    val missing = if (lease != null && playable.providerIsCurrent()) lease.selectedNzbMissingParts(playable.url) else null
    if (!active()) return emptyList()
    val prior = rows.first().takeIf { it.first == MISSING_PARTS }
    if (prior?.second == missing?.toString()) return rows
    val details = if (prior == null) rows else rows.drop(1)
    return if (missing == null) details else listOf(MISSING_PARTS to missing.toString()) + details
}

internal suspend fun readVisiblePlaybackInfo(
    active: () -> Boolean, read: suspend () -> List<Pair<String, String>>?,
): List<Pair<String, String>>? {
    if (!active()) return null
    return try {
        read()?.takeIf { active() }
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        null
    } catch (_: UnsatisfiedLinkError) {
        null
    }
}

internal fun PlayerState.matchesPlaybackInfo(now: PlayerState): Boolean =
    !now.hasError && !now.hasEnded && now.engineFallbackReason == null && now.seekLoad == seekLoad &&
        now.startupEvidence == startupEvidence && now.metadata == metadata &&
        now.audioTracks == audioTracks && now.subtitleTracks == subtitleTracks

/** Recheck the same physical mount and tracks around the live reads. Transport ticks alone are harmless. */
internal fun samplePlaybackInfo(
    active: () -> Boolean,
    state: PlayerState,
    current: () -> PlayerState,
    claims: SourceRowFacts?,
    sound: SoundPanelFacts,
    display: () -> String?,
    stats: () -> List<Pair<String, String>>,
    displayRatio: () -> Float? = { null },
): List<Pair<String, String>> {
    fun valid(): Boolean {
        if (!active()) return false
        return state.matchesPlaybackInfo(current())
    }
    if (!valid()) return emptyList()
    val data = state.metadata
    val audioSelected = state.matchesDecodedAudio()
    val output = if (audioSelected) sound else SoundPanelFacts()
    val mode: String?
    val ratio: Float?
    val readings: List<Pair<String, String>>
    try {
        mode = display()
        ratio = if (mode == null) null else displayRatio()?.takeIf { it.isFinite() && it >= 1f }
        // Both engines may retain track lists and counters while retiring a load's metadata.
        readings = if (audioSelected || (data.width > 0 && data.height > 0)) stats() else emptyList()
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        return emptyList()
    } catch (_: UnsatisfiedLinkError) {
        return emptyList()
    }
    if (!valid()) return emptyList()
    return buildList {
        add("Source claims" to (claims?.claims() ?: UNKNOWN))
        val size = if (data.width > 0 && data.height > 0) "${data.width} × ${data.height}" else null
        add("Video input" to if (size == null) UNKNOWN else listOfNotNull(size, data.dynamicRange.description()).joinToString(" · "))
        if (size != null) data.filterOutputRange?.let { add("Video after filters" to (it.description() ?: UNKNOWN)) }
        add("Display mode" to (mode ?: UNKNOWN))
        // Current display brightness headroom can also be driven by another surface.
        if (ratio != null) add("Display HDR/SDR ratio" to String.format(Locale.US, "%.2f×", ratio))
        // File signalling does not measure output, processing of an enhancement layer or actual mapping.
        add("Display HDR output" to UNKNOWN)
        val vision = data.dolbyVision?.takeIf { size != null }
        if (vision != null) add("Dolby Vision input" to "Profile ${vision.profile} · Level ${vision.level}")
        val base = vision?.base
        val enhancement = vision?.enhancement
        val layers = if (base == null || enhancement == null) UNKNOWN else when {
            base && enhancement -> "Base and enhancement declared"
            base -> "Base declared · no enhancement declared"
            enhancement -> "Enhancement declared · no base declared"
            else -> "No layer declared"
        }
        add("Dolby Vision layer" to layers)
        if (vision != null) {
            if (vision.base == true && vision.profile == 8) {
                when (vision.baseCompatibilityId) {
                    1 -> add("Dolby Vision base layer" to "HDR10 compatible · declared")
                    4 -> add("Dolby Vision base layer" to "HLG compatible · declared")
                }
            }
            if (vision.enhancement == true) add("Enhancement type (MEL/FEL)" to UNKNOWN)
            add("Dolby Vision RPU metadata" to when (vision.rpu) {
                true -> "Declared in track configuration"
                false -> "Not declared in track configuration"
                null -> UNKNOWN
            })
            if (vision.rpu == true) {
                when (vision.metadataCompression) {
                    1 -> add("RPU compression" to "Limited · declared")
                    3 -> add("RPU compression" to "Extended · declared")
                }
            }
        }
        add("Dolby Vision content mapping" to UNKNOWN)
        val codec = when (data.audioCodec?.lowercase(Locale.ROOT)) {
            "audio/eac3-joc", "eac3-joc" -> "EAC3 (JOC)"
            "audio/ac4", "ac4" -> "AC4"
            "audio/vnd.dts.hd", "dts-hd" -> "DTS-HD"
            "audio/vnd.dts.uhd" -> "DTS-UHD"
            "audio/vorbis", "vorbis" -> "Vorbis"
            "audio/mpeg-l2", "mp2" -> "MP2"
            "pcm_s16le", "pcm_s24le", "pcm_s32le", "pcm_f32le", "pcm_f64le" -> "PCM"
            else -> PlaybackMetadata.codecLabel(data.audioCodec)
        }
        val audio = if (!audioSelected) UNKNOWN else listOfNotNull(
            language(data.audioLanguage), codec,
            data.audioChannels.takeIf { it in 1..64 }?.let { if (it == 1) "1 channel" else "$it channels" },
        ).joinToString(" · ").ifEmpty { UNKNOWN }
        add("Audio input" to audio)
        add("Player audio output" to output.outputLabel)
        output.output?.let { reading ->
            val allowed = if (reading.encoded) encodedFormats else pcmFormats
            reading.formatLabel?.takeIf { it in allowed }?.let { add("Output format" to it) }
            if (!reading.encoded && reading.pcmChannels != null) {
                playbackLayout(reading.layout, reading.pcmChannels)?.let { add("Output layout" to it) }
                reading.sampleRate?.takeIf { it > 0 }?.let { add("Output sample rate" to "$it Hz") }
            }
        }
        add("Expected Android route" to output.routeLabel)
        add(ACTIVE_ANDROID_ROUTE to output.activeRouteLabel)
        addAll(playbackInfoMeasurements(readings, size != null, audioSelected, data.audioChannels))
        val subtitle = if (size != null || audioSelected) state.subtitleTracks.singleOrNull { it.selected } else null
        add("Selected subtitle track" to (language(subtitle?.lang) ?: UNKNOWN))
    }
}
