package com.vortx.android.player

import com.vortx.android.player.subtitles.Media3OwnedSubtitleSrtEnvelope
import com.vortx.android.player.subtitles.ReferenceOutcome
import com.vortx.android.player.subtitles.SubtitleCorrectionSummary
import com.vortx.android.player.subtitles.SubtitleMountLedger
import com.vortx.android.player.subtitles.SubtitleReferenceFacts
import com.vortx.android.player.subtitles.SubtitleReferenceQuery
import com.vortx.android.player.subtitles.SubtitleTimingEvent.VerdictResult
import com.vortx.android.player.subtitles.SubtitleTimingMath
import com.vortx.android.player.subtitles.SubtitleTimingSource
import com.vortx.android.player.subtitles.SubtitleTimingState
import com.vortx.android.player.subtitles.TimedCue
import com.vortx.android.player.subtitles.isSeasonCaptionKey
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow

// The player seam for subtitle timing (design 5.5, task K4). A player reports what happened to an automatic
// subtitle as events; the state machine, notices and saved records above it read a reference snapshot and a
// verdict and never learn how a correction was found. Pure: nothing here touches a player or the network.

/** The flow of a player that never reports subtitle timing: nothing is ever emitted into it. */
internal val NO_SUBTITLE_TIMING_EVENTS: SharedFlow<PlayerSubtitleTimingEvent> =
    MutableSharedFlow<PlayerSubtitleTimingEvent>().asSharedFlow()

/**
 * The reference an automatic attempt was measured against, kept in app memory for the current load only so a
 * later candidate check can reuse it without reading the video again. Never sent anywhere but the local engine.
 */
data class SubtitleReferenceSnapshot(
    val kind: Kind,
    val windowEndMs: Long,
    val timings: List<SubtitleReferenceQuery.Timing>,
    val facts: SubtitleReferenceFacts,
) {
    enum class Kind {
        /** An embedded text track of the playing file. */
        EMBEDDED,

        /** An embedded text track read through the player's remote receipt. */
        REMOTE,
    }
}

/** What one automatic attempt found. */
sealed interface SubtitleTimingVerdict {
    /** The machine's input for this verdict (SubtitleTimingEvent.Verdict). */
    val result: VerdictResult

    /** The engine lined the subtitle up; [correctedSrt] is its corrected file, owned by this verdict. */
    class Corrected(
        val summary: SubtitleCorrectionSummary,
        correctedSrt: ByteArray,
        val facts: SubtitleReferenceFacts,
    ) : SubtitleTimingVerdict {
        private val ownedSrt = correctedSrt.copyOf()
        val correctedSrt: ByteArray get() = ownedSrt.copyOf()
        override val result: VerdictResult get() = VerdictResult.Corrected(summary, facts.cueCount)

        override fun equals(other: Any?): Boolean = other is Corrected && summary == other.summary &&
            facts == other.facts && ownedSrt.contentEquals(other.ownedSrt)

        override fun hashCode(): Int = (summary.hashCode() * 31 + facts.hashCode()) * 31 + ownedSrt.contentHashCode()

        // Subtitle text stays out of logs.
        override fun toString(): String = "Corrected(summary=$summary, facts=$facts, bytes=${ownedSrt.size})"
    }

    /** The engine looked and the pair does not line up. */
    data class Rejected(val facts: SubtitleReferenceFacts) : SubtitleTimingVerdict {
        override val result: VerdictResult get() = VerdictResult.Rejected(facts.cueCount)
    }

    /** No usable reference was read in time. */
    data object NoReference : SubtitleTimingVerdict {
        override val result: VerdictResult get() = VerdictResult.NoReference
    }

    /** The player could not check or draw what it was asked to. */
    data object PlayerCannot : SubtitleTimingVerdict {
        override val result: VerdictResult get() = VerdictResult.PlayerCannot
    }

    /** The engine gave no usable answer. */
    data object EngineUnavailable : SubtitleTimingVerdict {
        override val result: VerdictResult get() = VerdictResult.EngineUnavailable
    }

    /** The subtitle cannot be checked (input refused, or too large). */
    data object NotEligible : SubtitleTimingVerdict {
        override val result: VerdictResult get() = VerdictResult.NotEligible
    }

    companion object {
        /**
         * The verdict for an adapter outcome. [sent] are the cues of the subtitle as it was sent; the shift is
         * measured from them and the returned cues (design decision 2). When the two lists cannot be paired
         * nothing is measured and the summary carries no number: the engine's own offset and rate never stand in,
         * so no notice, status line or bar ever reads a figure the app did not observe.
         */
        internal fun of(outcome: ReferenceOutcome, sent: List<TimedCue>): SubtitleTimingVerdict = when (outcome) {
            is ReferenceOutcome.Aligned -> {
                val file = outcome.aligned
                val summary = SubtitleTimingMath.observedCorrection(sent, file.cues, file.confidence, file.correctedCueCount)
                Corrected(summary, file.srt, outcome.facts)
            }
            is ReferenceOutcome.Rejected -> Rejected(outcome.facts)
            ReferenceOutcome.InvalidInput -> NotEligible
            ReferenceOutcome.EngineUnavailable -> EngineUnavailable
        }

        /** The timings of a strict SRT as sent, or an empty list when the file is not one. */
        internal fun sentCues(srt: ByteArray): List<TimedCue> =
            Media3OwnedSubtitleSrtEnvelope.inspect(srt)?.map { TimedCue(it.startMs, it.endMs, "") }.orEmpty()

        /**
         * The verdict a player reports when its attempt ends. [recorded] is what its worker found, if anything.
         * A correction counts only once it is drawn; one found but not drawn is reported as [PlayerCannot]. A
         * replaced attempt reports nothing.
         */
        fun reported(recorded: SubtitleTimingVerdict?, end: SubtitleAttemptEnd): SubtitleTimingVerdict? = when (end) {
            SubtitleAttemptEnd.SUPERSEDED -> null
            SubtitleAttemptEnd.STOPPED -> PlayerCannot
            SubtitleAttemptEnd.APPLIED -> recorded as? Corrected
            SubtitleAttemptEnd.ENDED -> if (recorded is Corrected) PlayerCannot else recorded ?: NoReference
        }
    }
}

/**
 * Whether a player checks the subtitle it just mounted (design S1). The timing machine owns that choice: it reads
 * Checking only while it waits for this mount's verdict. A saved or hand timing, the setting off, the original
 * chosen or a verdict already in leave the file as delivered. With no machine reading in, every mount is checked.
 */
internal fun permitsAutomaticAttempt(state: SubtitleTimingState?): Boolean =
    state == null || state == SubtitleTimingState.Checking

/**
 * Whether a correction a player found after the subtitle was mounted may replace what it draws (design S1, Media3).
 * Only while the machine is checking this mount: never in hand (H1), never with the setting off or the original
 * chosen, never after a verdict, and never once a delay was written for this mount, since a hand step or a
 * community shift reaches the player as a delay and a reference correction must not stack on either.
 */
internal fun permitsLateSubtitleSwap(state: SubtitleTimingState?, delayWrittenSinceMount: Boolean): Boolean =
    !delayWrittenSinceMount && permitsAutomaticAttempt(state)

/** How a player's automatic attempt ended, for the verdict it reports. */
enum class SubtitleAttemptEnd {
    /** The correction the attempt recorded is drawn. */
    APPLIED,

    /** The attempt ended without drawing a correction. */
    ENDED,

    /** A newer request, an Off or a new load replaced it. */
    SUPERSEDED,

    /** The player stopped drawing subtitles to stay safe. */
    STOPPED,
}

/** One subtitle timing event, tied to the selection request that mounted the subtitle. */
sealed interface PlayerSubtitleTimingEvent {
    val request: PlayerSubtitleSelection

    /** The picked subtitle is mounted and drawn as delivered; its automatic attempt starts after this. */
    data class Mounted(override val request: PlayerSubtitleSelection) : PlayerSubtitleTimingEvent

    /** The one verdict for this request's attempt. */
    data class Verdict(override val request: PlayerSubtitleSelection, val verdict: SubtitleTimingVerdict) :
        PlayerSubtitleTimingEvent
}

/** What a mount of a prepared timing variant did. */
enum class PlayerSubtitleMountResult {
    /** A new file was mounted and selected. */
    MOUNTED,

    /** The variant was already mounted in this load and is selected again; nothing was added. */
    RESELECTED,

    /** No room in this load (N_SUB_LIMIT): nothing was mounted and the active subtitle is unchanged. */
    FULL,

    /** A newer request, an Off or a new load replaced it. */
    SUPERSEDED,

    FAILED,
}

/**
 * Orders a player's timing events: a verdict is sent only after the mount of the same request, at most once
 * per mount, and never for a request a newer mount replaced. A new load resets it. [emit] runs under the gate's
 * lock so the order it sees is the order of the calls.
 */
internal class SubtitleTimingEventGate(private val emit: (PlayerSubtitleTimingEvent) -> Unit) {
    private var request: PlayerSubtitleSelection? = null
    private var verdictSent = false

    @Synchronized
    fun mounted(request: PlayerSubtitleSelection): Boolean {
        this.request = request
        verdictSent = false
        emit(PlayerSubtitleTimingEvent.Mounted(request))
        return true
    }

    @Synchronized
    fun verdict(request: PlayerSubtitleSelection, verdict: SubtitleTimingVerdict): Boolean {
        if (this.request !== request || verdictSent) return false
        verdictSent = true
        emit(PlayerSubtitleTimingEvent.Verdict(request, verdict))
        return true
    }

    @Synchronized
    fun reset() {
        request = null
        verdictSent = false
    }
}

/**
 * Keeps the last reference snapshot for one load. A snapshot is served only to the load it was read for and is
 * dropped as soon as another load (or none) becomes current; a late snapshot of an older load is ignored.
 */
internal class SubtitleReferenceRetention {
    private var current: Any? = null
    private var retained: SubtitleReferenceSnapshot? = null

    @Synchronized
    fun load(load: Any?) {
        if (load == current) return
        current = load
        retained = null
    }

    @Synchronized
    fun retain(snapshot: SubtitleReferenceSnapshot, load: Any) {
        if (current == load) retained = snapshot
    }

    @Synchronized
    fun snapshot(load: Any?): SubtitleReferenceSnapshot? = if (load != null && load == current) retained else null
}

/**
 * The subtitle list as the viewer sees it (design 5.7): one row per app-mounted subtitle, never one per timing
 * variant. The row is the variant on screen when there is one, otherwise the subtitle's original file, and it
 * keeps the name and language of the original file. Tracks the app did not mount pass through unchanged.
 */
fun SubtitleMountLedger.presenting(tracks: List<PlayerTrack>): List<PlayerTrack> {
    val keys = trackKeys()
    if (keys.isEmpty()) return tracks
    val byKey = tracks.filter { it.id in keys }.groupBy { keys.getValue(it.id).subtitleKey }
    val chosen = byKey.mapValues { (_, rows) ->
        val original = rows.firstOrNull { keys.getValue(it.id).base == com.vortx.android.player.subtitles.SubtitleMountBase.Original }
        val shown = rows.firstOrNull { it.selected } ?: original ?: rows.first()
        if (original == null) shown else shown.copy(title = original.title, lang = original.lang)
    }
    return tracks.mapNotNull { track ->
        val key = keys[track.id]?.subtitleKey ?: return@mapNotNull track
        // The guarded season row owns these variants. Never offer a retained native id to a
        // secondary track, shortcut, cast or remote chooser after the local copy is removed.
        if (isSeasonCaptionKey(key)) return@mapNotNull null
        val row = chosen.getValue(key)
        // The chosen row takes the place of the subtitle's first listed track.
        row.takeIf { byKey.getValue(key).first().id == track.id }
    }
}
