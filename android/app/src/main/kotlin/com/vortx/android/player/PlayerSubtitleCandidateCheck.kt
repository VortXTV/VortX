package com.vortx.android.player

import com.vortx.android.player.subtitles.SubtitleCandidateFallback
import com.vortx.android.player.subtitles.SubtitleCandidateFallback.Skip
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/**
 * The quiet candidate check of one playback (design S4, task K8), run for the timing host. At most one runs at a
 * time and [cancel] ends it and drops its late result. It only reads through [port]: its only results are the
 * keys it hands back as fitting and lines in the local diagnostic log. Nothing is mounted for a candidate, so
 * the mount ledger, the subtitle on screen and its status never change.
 */
internal class PlayerSubtitleCandidateCheck(
    /** Where the check runs (the screen's scope, on the thread the host runs on); none runs without one. */
    private val scope: CoroutineScope?,
    private val port: PlayerSubtitleTimingPort,
) {
    private var job: Job? = null
    private var token: Any? = null

    /**
     * Starts the check after [verdict] put [failedKey] in noFit. Fails closed: the setting off, no kept reference,
     * a kept reference other than the one that answered, an unfair judge or nothing to check starts nothing.
     * [onFit] receives the keys that fit, once, only when the check ran to its end.
     */
    fun start(
        failedKey: String,
        language: String?,
        verdict: SubtitleTimingVerdict,
        settingOn: Boolean,
        onFit: (List<String>) -> Unit,
    ) {
        cancel()
        val facts = (verdict as? SubtitleTimingVerdict.Rejected)?.facts ?: return
        val scope = scope ?: return
        val reference = port.candidateReference()?.takeIf { it.facts == facts }
        val skip = when {
            !settingOn -> Skip.SETTING_OFF
            reference == null -> Skip.NO_REFERENCE
            !SubtitleCandidateFallback.isFairJudge(facts, language) -> Skip.UNFAIR_REFERENCE
            else -> null
        }
        val candidates = if (skip != null) emptyList() else
            port.candidateSources(failedKey)?.let { SubtitleCandidateFallback.order(failedKey, language, it) }.orEmpty()
        if (reference == null || candidates.isEmpty()) {
            port.diagnostic(SubtitleCandidateFallback.skippedLine(skip ?: Skip.NO_CANDIDATES))
            return
        }
        val mine = Any()
        token = mine
        job = scope.launch {
            val fit = SubtitleCandidateFallback.evaluate(candidates, reference,
                isCancelled = { token !== mine || !port.admits() },
                report = { port.diagnostic(SubtitleCandidateFallback.candidateLine(it, facts, language)) },
            ) { srt, _ -> port.alignCandidate(srt, reference) }
            if (token !== mine) return@launch
            token = null
            job = null
            if (fit.isNotEmpty()) onFit(fit)
        }
    }

    /** Any rule 6 event or viewer timing change: the check in flight ends and its result is dropped. */
    fun cancel() {
        token = null
        job?.cancel()
        job = null
    }
}
