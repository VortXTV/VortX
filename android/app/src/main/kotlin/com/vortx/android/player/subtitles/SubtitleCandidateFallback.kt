package com.vortx.android.player.subtitles

import com.vortx.android.player.AddonSubtitle
import com.vortx.android.player.SubtitleReferenceSnapshot
import com.vortx.android.player.SubtitleTimingVerdict
import com.vortx.android.player.TrackSelector
import com.vortx.android.player.subtitles.SubtitleTimingContract.ALIGN_MAX_INPUT_BYTES
import com.vortx.android.player.subtitles.SubtitleTimingContract.AUTO_LARGE_SHIFT_MS
import com.vortx.android.player.subtitles.SubtitleTimingContract.FALLBACK_BUDGET_S
import com.vortx.android.player.subtitles.SubtitleTimingContract.FALLBACK_EARLY_STOP_CONFIDENCE
import com.vortx.android.player.subtitles.SubtitleTimingContract.FALLBACK_MAX_CANDIDATES
import com.vortx.android.player.subtitles.SubtitleTimingContract.NO_FIT_MIN_REFERENCE_CUES
import kotlin.math.abs
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.withTimeoutOrNull

/**
 * The quiet candidate check (design S4, task K8). After the engine positively rejected the chosen subtitle
 * against a reference that is a fair judge, up to FALLBACK_MAX_CANDIDATES other subtitles in the same language
 * are scored, one at a time and from their bytes, against the reference already read for this load. The only
 * results are "Fits this video" marks for this load and lines in the local diagnostic log: nothing is mounted,
 * switched, saved, posted or announced, and a candidate that failed carries no mark at all.
 */
object SubtitleCandidateFallback {
    /** The wall clock for the whole check. */
    const val BUDGET_MS: Long = FALLBACK_BUDGET_S * 1000

    enum class Source(val id: String) { ADDON("addon"), COMMUNITY("community") }

    /** One other subtitle to score. [load] returns its alignment input (plain SRT) or null; it never mounts. */
    class Candidate(
        val key: String,
        val language: String,
        val source: Source,
        val load: suspend () -> ByteArray?,
    )

    /** The other subtitles of this load the screen can fetch without mounting them. */
    class Sources(
        val addon: List<AddonSubtitle>,
        val pooled: List<SubtitlePoolClient.PooledSubtitle>,
        val loadAddon: suspend (AddonSubtitle) -> ByteArray?,
        val loadPooled: suspend (SubtitlePoolClient.PooledSubtitle) -> ByteArray?,
    )

    /** What one candidate's check gave, for the diagnostic log only. */
    enum class Outcome(val id: String) {
        ALIGNED("aligned"),
        REJECTED("rejected"),
        INVALID_INPUT("invalidInput"),
        ENGINE_UNAVAILABLE("engineUnavailable"),

        /** The download failed or gave nothing. */
        NO_FILE("noFile"),

        /** Over the engine's input bound. */
        TOO_BIG("tooBig"),

        /** The check's wall clock ran out while this candidate was being checked. */
        BUDGET("budget"),
    }

    /** [index] counts from 1 in check order; [confidence] only for an accepted candidate. */
    data class Result(val index: Int, val source: Source, val outcome: Outcome, val confidence: Int? = null)

    /** Why a check did not start, for the diagnostic log. */
    enum class Skip(val id: String) {
        SETTING_OFF("settingOff"),
        NO_REFERENCE("noReference"),
        UNFAIR_REFERENCE("unfairReference"),
        NO_CANDIDATES("noCandidates"),
    }

    /**
     * Whether the reference can judge a subtitle in [subtitleLanguage]: a full reference whose language is known
     * and the same, and which is known not to be forced. Anything unknown fails closed, because a signs-and-songs
     * track, a forced-heavy track or a track in another language fails a good dialogue subtitle honestly.
     */
    fun isFairJudge(facts: SubtitleReferenceFacts, subtitleLanguage: String?): Boolean {
        if (facts.cueCount < NO_FIT_MIN_REFERENCE_CUES || facts.forced != false) return false
        val reference = knownLanguage(facts.language) ?: return false
        return reference == knownLanguage(subtitleLanguage)
    }

    /**
     * The candidates in check order: add-on files in list order, then community files, in [language] only,
     * never the rejected subtitle and never one subtitle twice. Only installed add-on files are offered, because
     * only those can be fetched through the guarded add-on client. The viewer's own files are never candidates.
     */
    fun order(failedKey: String, language: String?, sources: Sources): List<Candidate> {
        val wanted = knownLanguage(language) ?: return emptyList()
        val seen = hashSetOf(failedKey)
        val addon = sources.addon
            .filter { !it.originalInstalledBase.isNullOrBlank() && knownLanguage(it.lang) == wanted }
            .mapNotNull { sub ->
                SubtitleTimingMemory.addonSubtitleKey(sub.url)?.takeIf(seen::add)
                    ?.let { key -> Candidate(key, sub.lang, Source.ADDON) { sources.loadAddon(sub) } }
            }
        val pooled = sources.pooled
            .filter { knownLanguage(it.lang) == wanted }
            .mapNotNull { sub ->
                SubtitleTimingMemory.poolSubtitleKey(sub.id.toString())?.takeIf(seen::add)
                    ?.let { key -> Candidate(key, sub.lang, Source.COMMUNITY) { sources.loadPooled(sub) } }
            }
        return addon + pooled
    }

    /**
     * Scores at most FALLBACK_MAX_CANDIDATES of [candidates] in order and returns the keys of those the engine
     * lined up. A failed download or a file over the input bound is skipped and still counts. The check stops at
     * the first candidate at or above FALLBACK_EARLY_STOP_CONFIDENCE; when [budgetMs] runs out it returns what
     * fit so far; when [isCancelled] turns true it returns nothing. [report] receives each candidate's result.
     */
    suspend fun evaluate(
        candidates: List<Candidate>,
        reference: SubtitleReferenceSnapshot,
        budgetMs: Long = BUDGET_MS,
        isCancelled: () -> Boolean = { false },
        report: (Result) -> Unit = {},
        align: suspend (ByteArray, List<SubtitleReferenceQuery.Timing>) -> ReferenceOutcome,
    ): List<String> {
        if (budgetMs <= 0 || isCancelled()) return emptyList()
        val fit = ArrayList<String>()
        var inFlight: Pair<Int, Candidate>? = null
        val completed = withTimeoutOrNull(budgetMs) {
            for ((index, candidate) in candidates.take(FALLBACK_MAX_CANDIDATES).withIndex()) {
                inFlight = index to candidate
                val result = score(index + 1, candidate, reference, isCancelled, align) ?: return@withTimeoutOrNull false
                report(result)
                if (result.outcome == Outcome.ALIGNED) {
                    fit += candidate.key
                    if ((result.confidence ?: 0) >= FALLBACK_EARLY_STOP_CONFIDENCE) break
                }
            }
            inFlight = null
            true
        }
        if (completed == false || isCancelled()) return emptyList()
        if (completed == null) inFlight?.let { (index, candidate) -> report(Result(index + 1, candidate.source, Outcome.BUDGET)) }
        return fit.toList()
    }

    /** One candidate, or null when the check was cancelled on the way. */
    private suspend fun score(
        index: Int,
        candidate: Candidate,
        reference: SubtitleReferenceSnapshot,
        isCancelled: () -> Boolean,
        align: suspend (ByteArray, List<SubtitleReferenceQuery.Timing>) -> ReferenceOutcome,
    ): Result? {
        val bytes = guarded { candidate.load() }
        if (isCancelled()) return null
        val outcome = when {
            bytes == null || bytes.isEmpty() -> return Result(index, candidate.source, Outcome.NO_FILE)
            bytes.size > ALIGN_MAX_INPUT_BYTES -> return Result(index, candidate.source, Outcome.TOO_BIG)
            else -> guarded { align(bytes, reference.timings) } ?: ReferenceOutcome.EngineUnavailable
        }
        if (isCancelled()) return null
        return when (outcome) {
            is ReferenceOutcome.Aligned -> Result(index, candidate.source, Outcome.ALIGNED, outcome.aligned.confidence)
            is ReferenceOutcome.Rejected -> Result(index, candidate.source, Outcome.REJECTED)
            ReferenceOutcome.InvalidInput -> Result(index, candidate.source, Outcome.INVALID_INPUT)
            ReferenceOutcome.EngineUnavailable -> Result(index, candidate.source, Outcome.ENGINE_UNAVAILABLE)
        }
    }

    /** A fault in a download or the engine is a failed candidate, never a failed check; cancellation passes. */
    private suspend fun <T> guarded(block: suspend () -> T): T? = try {
        block()
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        null
    } catch (_: LinkageError) {
        null
    }

    // ---- Diagnostics (design S4): local only, no subtitle key, address, name or text ----

    /** One automatic attempt's verdict. */
    fun verdictLine(verdict: SubtitleTimingVerdict, subtitleLanguage: String?): String {
        val (outcome, facts) = when (verdict) {
            is SubtitleTimingVerdict.Corrected -> "corrected" to verdict.facts
            is SubtitleTimingVerdict.Rejected -> "rejected" to verdict.facts
            SubtitleTimingVerdict.NoReference -> "noReference" to null
            SubtitleTimingVerdict.PlayerCannot -> "playerCannot" to null
            SubtitleTimingVerdict.EngineUnavailable -> "engineUnavailable" to null
            SubtitleTimingVerdict.NotEligible -> "notEligible" to null
        }
        val corrected = verdict as? SubtitleTimingVerdict.Corrected
        val thinBarDropped = corrected != null &&
            (!corrected.summary.measured || abs(corrected.summary.shiftMs) > AUTO_LARGE_SHIFT_MS) &&
            corrected.facts.cueCount < NO_FIT_MIN_REFERENCE_CUES
        return "timing verdict outcome=$outcome ${factsText(facts)} subLang=${languageText(subtitleLanguage)} " +
            "confidence=${corrected?.summary?.confidence ?: "-"} thinBarDropped=$thinBarDropped"
    }

    /** One candidate's result. */
    fun candidateLine(result: Result, facts: SubtitleReferenceFacts, subtitleLanguage: String?): String =
        "timing candidate n=${result.index} source=${result.source.id} outcome=${result.outcome.id} ${factsText(facts)} " +
            "subLang=${languageText(subtitleLanguage)} confidence=${result.confidence ?: "-"}"

    /** A check that did not start. */
    fun skippedLine(skip: Skip): String = "timing candidate check skipped reason=${skip.id}"

    private fun factsText(facts: SubtitleReferenceFacts?): String =
        "refCues=${facts?.cueCount ?: "-"} refLang=${languageText(facts?.language)} refForced=${facts?.forced ?: "-"}"

    private fun languageText(code: String?): String = knownLanguage(code) ?: "-"

    /** The canonical two-letter form of a named language, or null for an empty, undetermined or mixed one. */
    internal fun knownLanguage(code: String?): String? {
        val raw = code?.trim()?.lowercase().orEmpty()
        if (raw.substringBefore('-') in UNNAMED_LANGUAGES) return null
        return TrackSelector.canonical(raw).takeIf { it.length == 2 && it.all { c -> c in 'a'..'z' } }
    }

    private val UNNAMED_LANGUAGES = setOf("", "und", "unk", "unknown", "mul", "mis", "zxx", "none", "null")
}
