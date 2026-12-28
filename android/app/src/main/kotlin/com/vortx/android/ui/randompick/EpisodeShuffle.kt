package com.vortx.android.ui.randompick

import com.vortx.android.model.Episode
import com.vortx.android.model.MetaDetail
import java.time.Instant
import kotlin.random.Random

/** A null season means the whole show. Watch status comes only from the admitted viewer. */
internal data class EpisodeShuffleOptions(val season: Int? = null, val avoidRepeats: Boolean = false) {
    fun candidates(detail: MetaDetail, now: Instant, excluded: Set<String> = emptySet()) =
        RandomPickPolicy.episodeCandidates(detail, now).filter { row ->
            (season == null || row.season == season) && row.id !in excluded &&
                (!avoidRepeats || row.id !in detail.watchedVideoIds)
        }
}

/** Keep a draw cycle local to this viewer, show and set of options. No history is written. */
internal class EpisodeShuffleBag {
    private val drawn = mutableSetOf<String>()
    private var previous: String? = null

    fun draw(
        candidates: List<Episode>, selected: String?, avoidRepeats: Boolean,
        nextInt: (Int) -> Int = Random.Default::nextInt,
    ): Episode? {
        val remaining = if (avoidRepeats) {
            candidates.filterNot { it.id in drawn }.ifEmpty {
                drawn.clear()
                candidates
            }
        } else candidates
        // Prefer a fresh episode over the resume target, but include it before the cycle wraps.
        val varied = remaining.filterNot { it.id == previous }.ifEmpty { remaining }
        val pick = RandomPickPolicy.pick(varied, selected, Episode::id, nextInt) ?: return null
        previous = pick.id
        if (avoidRepeats) drawn.add(pick.id)
        return pick
    }
}
