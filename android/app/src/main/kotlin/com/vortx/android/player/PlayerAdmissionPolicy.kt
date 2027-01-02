package com.vortx.android.player

import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.model.TrackPreferences
import java.util.Locale

private val knownAudioLanguageCodes: Set<String> = Locale.getISOLanguages().toSet().let { alpha2 ->
    alpha2 + alpha2.map { Locale(it).isO3Language } +
        setOf("fre", "ger", "chi", "dut", "gre", "cze", "rum", "slo", "per", "ice", "mac", "alb", "arm", "geo", "baq", "wel", "may", "bur", "fil", "pob", "scc", "scr")
}

/** A decoder can clear its duration when retiring a file. A new file starts with a fresh PlayerState. */
internal fun PlayerState.observedDurationMs(sampleMs: Long): Long =
    if (sampleMs > 0L) sampleMs else durationMs

internal fun isJunkPlayerDuration(durationMs: Long, playable: Playable): Boolean {
    if (playable.isLive || playable.isTrailer || durationMs <= 0L) return false
    return durationMs < minimumPlausibleRuntimeMs(playable)
}

internal fun isJunkPlayerEof(positionMs: Long, durationMs: Long, playable: Playable): Boolean {
    if (playable.isLive || playable.isTrailer) return false
    val minimum = minimumPlausibleRuntimeMs(playable)
    if (durationMs <= 0L) return positionMs < minimum
    if (durationMs < minimum) return true
    // Match Apple's PlaybackCompletionEvidence against the actual cut, even when metadata is absent.
    return positionMs < durationMs - playerEofTailMs(durationMs)
}

internal fun playerEofTailMs(durationMs: Long) = (durationMs / 100L).coerceIn(2_000L, 30_000L)

/** Manual selections can exit before a mismatch verdict. Back at the same position is still valid. */
internal fun PlayerState.isRejectedPlayerEnd(playable: Playable): Boolean =
    hasEnded && isJunkPlayerEof(positionMs, durationMs, playable)

private fun minimumPlausibleRuntimeMs(playable: Playable): Long {
    val expected = playable.expectedDurationMs
    if (expected <= 0L) return 120_000L
    // Allow shorter cuts and genuine shorts. The fallback floor also prevents the
    // 10-minute tolerance from approving a tiny clip just above that boundary.
    return minOf(expected / 2, maxOf(expected - 600_000L, 120_000L))
}

/** Local, cast, and exit writes use the same ratio-poisoning policy, even for a manually chosen file. */
internal fun canReportPlayerProgress(playable: Playable, positionMs: Long, durationMs: Long): Boolean =
    playable.privateSession == null && !playable.isTrailer && !playable.isLive &&
        positionMs >= 0L && durationMs > 0L && durationMs >= minimumPlausibleRuntimeMs(playable)

// A moving packet timestamp can be shorter than the ordinary minimum while the
// episode is still playing. Only the mounted decoder can supply an estimated spot.
internal fun PlayerState.canReportLocalProgress(playable: Playable): Boolean =
    if (!durationEstimated) canReportPlayerProgress(playable, positionMs, durationMs)
    else playable.privateSession == null && !playable.isTrailer && !playable.isLive &&
        durationMs > 0L && positionMs > 0L && hasPlaybackReceipt()

internal enum class MountedAudioVerdict { PENDING, ACCEPTED, WRONG, UNVERIFIED }

internal fun Playable.requiredPlaybackAudio(localSession: Boolean): PlaybackAudioIntent? =
    inheritedAudioIntent?.takeUnless { localSession || isTrailer || isLive || userForcedSource }

/** A hint for the opening demux only. The selected, decoded track must still pass admission. */
internal fun Playable.episodeOpeningLanguage(): String? {
    if ((bingeMeasuredHeight ?: 0) <= 0 || mediaRef?.isSeries != true || privateSession != null || audioUrl != null) return null
    val intent = requiredPlaybackAudio(isLocalFilePlayback(this)) ?: return null
    if (intent.role != PlaybackAudioIntent.Role.MAIN || intent.variant != null) return null
    return playbackAudioLanguage(intent.language)?.takeIf { code ->
        code.length in 2..3 && code.all { it in 'a'..'z' }
    }
}

/** Manual navigation can reuse an explicit track preference, but never requires a particular inventory. */
internal fun Playable.preferredPlaybackAudio(selected: PlaybackAudioIntent?, localSession: Boolean): PlaybackAudioIntent? =
    selected?.takeUnless { localSession || isLive || isTrailer || inheritedAudioIntent != null }

/** A clock sample belongs to one mounted revision. A real backward seek replaces the previous sample. */
internal class AdmittedPlayerPosition(private val playable: Playable) {
    var positionMs: Long = playable.startPositionMs.coerceAtLeast(0L)
        private set

    fun observe(state: PlayerState, pending: Boolean, terminal: Boolean, required: PlaybackAudioIntent?,
                opening: ManualEpisodeResume? = null) {
        if (opening?.protecting == true || pending || terminal || state.hasError || state.hasEnded || state.engineFallbackReason != null ||
            state.startupEvidence == PlaybackStartupEvidence.AWAITING ||
            state.seekPending || !state.canReportLocalProgress(playable)) return
        // Inventory changes can arrive before the asynchronous audio verdict is reflected in the UI.
        if (required != null && inheritedAudioDecision(required, state.audioTracks).verdict != MountedAudioVerdict.ACCEPTED) return
        positionMs = state.positionMs
    }
}

internal data class InheritedAudioDecision(
    val matches: List<PlayerTrack>,
    val verdict: MountedAudioVerdict,
    val differentMain: Boolean = false,
)

internal fun isKnownAudioLanguage(value: String?): Boolean =
    value?.trim()?.lowercase().orEmpty().substringBefore('-').substringBefore('_') in knownAudioLanguageCodes

private fun PlayerTrack.hasKnownAudioLanguage(): Boolean = isKnownAudioLanguage(lang)

/** A matching row is a selection opportunity. Only the engine's selected row confirms the handoff. */
internal fun inheritedAudioDecision(
    intent: PlaybackAudioIntent, tracks: List<PlayerTrack>, decodedLanguage: String? = null,
): InheritedAudioDecision {
    val labelled = tracks.filter { it.hasKnownAudioLanguage() }
    val main = intent.requireDecodedMain && intent.role == PlaybackAudioIntent.Role.MAIN
    fun internalMain(track: PlayerTrack) = main && track.fileAudio &&
        PlaybackAudioIntent.fromTrack(track).role == PlaybackAudioIntent.Role.MAIN
    fun usableMain(track: PlayerTrack) = internalMain(track) && (intent.language == null || !track.hasKnownAudioLanguage())
    val matches = intent.matchingTracks(labelled).filter { !main || it.fileAudio }
        .ifEmpty { tracks.filter(::usableMain) }
        .ifEmpty { if (intent.mayUseOtherMain) tracks.filter(::internalMain) else emptyList() }
    val selected = tracks.filter { it.selected }
    val current = selected.singleOrNull()
    val verdict = when {
        selected.size > 1 || intent.language == null && !main -> MountedAudioVerdict.UNVERIFIED
        current != null && (current in matches || usableMain(current)) -> MountedAudioVerdict.ACCEPTED
        current != null && current in labelled -> MountedAudioVerdict.WRONG
        labelled.isNotEmpty() && labelled.size == tracks.size && matches.isEmpty() -> MountedAudioVerdict.WRONG
        else -> MountedAudioVerdict.UNVERIFIED
    }
    val voice = playbackAudioLanguage(current?.lang) ?: playbackAudioLanguage(decodedLanguage)
    val differentMain = intent.mayUseOtherMain && verdict == MountedAudioVerdict.ACCEPTED &&
        intent.language != null && voice != null && voice != playbackAudioLanguage(intent.language)
    return InheritedAudioDecision(matches, verdict, differentMain)
}

/** Unknown/unlabelled audio is not evidence of a wrong file. This verdict uses mounted tracks, never filenames. */
internal fun knownWrongAutomaticAudio(
    tracks: List<PlayerTrack>, preferences: TrackPreferences, matchAudioSub: Boolean,
    manualAudio: Boolean = false, manualSource: Boolean = false,
): Boolean {
    if (manualAudio || manualSource || tracks.isEmpty()) return false
    val wanted = if (matchAudioSub) preferences.subtitleLanguages else preferences.audioLanguages
    if (wanted.isEmpty()) return false
    if (tracks.any { !it.hasKnownAudioLanguage() }) return false
    return TrackSelector.select(tracks, emptyList(), preferences, matchAudioSub).audioId == null
}

/** Per-target automatic audio recovery is finite and cannot revisit the same source after an ABA update. */
internal class AutomaticAudioAlternates(private val maxAlternates: Int = 2) {
    constructor(intent: PlaybackAudioIntent?) : this(
        if (intent != null && !intent.requireDecodedMain) 1 else com.vortx.android.engine.BingeCandidates.LIMIT - 1
    )

    private val rejected = mutableSetOf<String>()
    private var attempts = 0
    fun next(current: StreamSource?, candidates: List<StreamSource>): StreamSource? {
        current?.let { rejected += playerSourceHandle(it) }
        if (attempts >= maxAlternates) return null
        val next = candidates.firstOrNull { playerSourceHandle(it) !in rejected } ?: return null
        rejected += playerSourceHandle(next); attempts++
        return next
    }
}
