package com.vortx.android.player

import kotlin.math.roundToInt

// Keep the regional tag and the explicit role. Ignore unknown tags, titles and decoder track IDs.
private val stationTag = Regex("[a-z]{2,3}(?:-[a-z]{4})?(?:-(?:[a-z]{2}|[0-9]{3}))?")
private fun stationLanguage(raw: String?): String? {
    val tag = raw?.trim()?.lowercase()?.replace('_', '-')?.takeIf(stationTag::matches) ?: return null
    val base = tag.substringBefore('-')
    return playbackAudioLanguage(base)?.plus(tag.removePrefix(base))
}

internal data class LiveStationTuning(
    val audio: PlaybackAudioIntent? = null, val delayMs: Int? = null, val fit: VideoScaleMode? = null,
) {
    init {
        require(audio == null || audio.language != null && stationLanguage(audio.language) == audio.language)
        require(delayMs == null || delayMs in -60_000..60_000 && delayMs % 100 == 0)
    }

    /** Resolve only against today's exact inventory. Never presume the first track has the right role. */
    fun match(tracks: List<PlayerTrack>): Int? {
        val wanted = audio ?: return null
        val candidates = tracks.filter {
            stationLanguage(it.lang) == wanted.language && PlaybackAudioIntent.fromTrack(it).role == wanted.role
        }
        if (candidates.any { it.selected }) return null
        val id = candidates.firstOrNull()?.id ?: return null
        return id.takeIf { tracks.count { it.id == id } == 1 }
    }
}

/** One mounted source. A late read or a decoder replacement cannot undo a choice made during this visit. */
internal class LiveHudEdits {
    private var choseAudio = false
    private var choseDelay = false
    private var selected = LiveStationTuning()
    var permitted: () -> Boolean = { true }
    var save: (() -> Unit)? = null

    fun clear() {
        selected = LiveStationTuning()
        choseDelay = false
        choseAudio = false
    }

    fun audio(track: PlayerTrack) {
        if (!permitted()) return
        choseAudio = true
        val intent = stationLanguage(track.lang)?.let { PlaybackAudioIntent.fromTrack(track).copy(language = it) }
        changed(selected.copy(audio = intent))
    }

    fun delay(seconds: Double) {
        if (!permitted() || !seconds.isFinite()) return
        choseDelay = true
        // A wider manual offset can still be played for this session. Do not persist an extreme value.
        val ms = (seconds * 10).roundToInt().takeIf { it in -600..600 }?.times(100)
        changed(selected.copy(delayMs = ms))
    }

    fun fit(mode: VideoScaleMode) {
        if (permitted()) changed(selected.copy(fit = mode))
    }

    private fun changed(choice: LiveStationTuning) {
        selected = choice
        save?.invoke()
    }

    fun merge(saved: LiveStationTuning) = LiveStationTuning(
        if (choseAudio) selected.audio else saved.audio,
        if (choseDelay) selected.delayMs else saved.delayMs,
        selected.fit ?: saved.fit,
    )

    fun restore(saved: LiveStationTuning, delayAvailable: Boolean) = LiveStationTuning(
        saved.audio.takeUnless { choseAudio },
        saved.delayMs.takeIf { delayAvailable && !choseDelay },
        saved.fit.takeIf { selected.fit == null },
    )
}
