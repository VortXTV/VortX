package com.vortx.android.engine

import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/**
 * An automatic binge pick after an instant episode may lead with a hash only the viewer's debrid service can turn
 * into an instant link: the watched release's next episode usually arrives before any cache check. When the binge
 * transport refuses it (no cached link, or a raw swarm), the lane plays the next ranked row instead of leaving the
 * viewer at the source list. Only that class refusal moves on, at most [LIMIT] rows in all, so a dead link still
 * fails as it did before. Mirrors the Apple ranked-candidate resolvers.
 */
internal object BingeCandidates {
    const val LIMIT = 3

    /** [pick] first, then the next distinct ranked rows, at most [limit] in all. */
    fun ordered(pick: StreamSource, ranked: List<StreamSource>, limit: Int = LIMIT): List<StreamSource> {
        val seen = HashSet<String>()
        return (sequenceOf(pick) + ranked.asSequence())
            .filter { seen.add(it.id.substringBefore('#')) }
            .take(limit)
            .toList()
    }

    /** Only the verified next-episode shortlist can retry direct links. Delivery identity is
     * already checked against the complete batch, so distinct files may share a display handle. */
    suspend fun firstVerified(
        candidates: List<StreamSource>,
        accepts: (StreamSource, Playable) -> Boolean,
        resolve: suspend (StreamSource) -> Result<Playable>,
    ): Pair<StreamSource, Result<Playable>>? = firstPlayable(candidates.take(LIMIT), { _, result -> result.isFailure }) { row ->
        val result = resolve(row)
        val video = result.getOrNull()
        if (video == null || accepts(row, video)) result else {
            runCatching { video.playbackLease?.close() }
            Result.failure(IllegalStateException("This delivery no longer matches the next episode."))
        }
    }

    /** Whether the binge transport refused [source]'s class: an instant binge never plays a hash as a raw swarm. */
    fun refusesClass(source: StreamSource, result: Result<Playable>, instantOnly: Boolean): Boolean =
        instantOnly && source.isTorrent && (result.isFailure || result.getOrNull()?.isTorrent == true)

    /**
     * Resolve [candidates] in order until one is not a class refusal; the last one's result reaches the caller
     * whatever it is, so the caller's own refusal and message still apply. A refused success is released here.
     */
    suspend fun firstPlayable(
        candidates: List<StreamSource>,
        instantOnly: Boolean,
        resolve: suspend (StreamSource) -> Result<Playable>,
    ): Pair<StreamSource, Result<Playable>>? = firstPlayable(candidates, { source, result ->
        refusesClass(source, result, instantOnly)
    }, resolve)

    suspend fun firstPlayable(
        candidates: List<StreamSource>,
        refused: (StreamSource, Result<Playable>) -> Boolean,
        resolve: suspend (StreamSource) -> Result<Playable>,
    ): Pair<StreamSource, Result<Playable>>? {
        for ((index, candidate) in candidates.withIndex()) {
            currentCoroutineContext().ensureActive()
            val result = resolve(candidate)
            if (index == candidates.lastIndex || result.exceptionOrNull() is CancellationException ||
                !refused(candidate, result)) return candidate to result
            result.getOrNull()?.playbackLease?.let { lease -> runCatching { lease.close() } }
        }
        return null
    }
}
