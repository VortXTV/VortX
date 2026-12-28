package com.vortx.android.ui.viewmodel

import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import com.vortx.android.sources.SourceRequestFence
import com.vortx.android.data.StreamLoadUpdate
import com.vortx.android.model.Episode
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.warm.SourceWarmer

/** Only the exact watched installation can settle ahead of the other stream requests.
 * Playback still checks the current owner, release, quality and audio again at admission. */
internal fun StreamLoadUpdate.readyForAdvance(target: Episode, installation: SourceInstallation?,
    choose: (List<StreamGroup>) -> StreamSource?): Boolean {
    if (timedOut || selectionOnly || sourcePublicationId == null || installation == null) return false
    val confirmed = settledEpisodeSources[installation] ?: return false
    if (confirmed.id != target.id || confirmed.season != target.season || confirmed.episode != target.episode) return false
    val selected = choose(groups) ?: return false
    return selected.sourceInstallation === installation && !selected.nativePlaybackToken.isNullOrBlank() &&
        !selected.isMediaServer && selected.vortxProvider == null && SourceWarmer.canStageLocally(selected)
}

/** This signal is a network settlement, not an empty coalescer/UI publication. Tokens reject ABA. */
internal data class EpisodeSourceSettlement(val request: SourceRequestFence.Token? = null, val settled: Boolean = false,
    val partial: StreamLoadUpdate? = null, val freshPublication: String? = null) {
    fun admitsFresh(request: SourceRequestFence.Token, publication: String?): Boolean =
        this.request === request && settled && freshPublication != null && freshPublication == publication
}
internal suspend fun awaitEpisodeSourceSettlement(state: StateFlow<EpisodeSourceSettlement>, request: SourceRequestFence.Token,
    earlyMatch: (StreamLoadUpdate) -> Boolean = { false }) =
    state.first { it.request === request && (it.settled || it.partial?.let(earlyMatch) == true) }

/** Monotonic target-owned budget. Queue/source settlement and candidate preparation cannot restart it. */
internal class EpisodeResolutionBudget(
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val outerMs: Long = OUTER_MS,
    private val sourceMs: Long = SOURCE_MS,
    private val candidateMs: Long = CANDIDATE_MS,
) {
    companion object {
        const val OUTER_MS = 65_000L
        const val SOURCE_MS = 20_000L
        const val CANDIDATE_MS = 35_000L
        // A cold advance (nothing prepared) waits at most this long for the remembered add-on, so at least
        // 35 s of the 65 s stay for resolving and starting the pick. Background preparation keeps its own
        // longer window (NextEpisodePreloadPolicy.selectionWindowMs).
        const val WANTED_ADDON_SOURCE_MS = 25_000L
    }

    private val started = nowMs()
    fun remainingMs(): Long = (outerMs - (nowMs() - started).coerceAtLeast(0L)).coerceAtLeast(0L)
    fun sourceRemainingMs(): Long = minOf(remainingMs(), (sourceMs - (nowMs() - started).coerceAtLeast(0L)).coerceAtLeast(0L))
    suspend fun <T> source(block: suspend () -> T): T? = withTimeoutOrNull(sourceRemainingMs()) { block() }
    suspend fun <T> candidate(discard: (T) -> Unit = {}, block: suspend () -> T): T? =
        ownedTimeout(minOf(candidateMs, remainingMs()), discard, block)
    suspend fun <T> outer(discard: (T) -> Unit = {}, block: suspend () -> T): T? =
        ownedTimeout(remainingMs(), discard, block)

    /** Re-find only after filtering a cold advance. Keep the same outer clock and admission reserve. */
    suspend fun <T> collectRanked(
        advance: Boolean,
        isCurrent: () -> Boolean,
        refresh: () -> Boolean,
        afterFreshMiss: (() -> List<T>)? = null,
        collect: suspend (remaining: () -> Long) -> List<T>,
    ): List<T>? {
        currentCoroutineContext().ensureActive()
        if (!isCurrent()) return null
        val first = collect(::sourceRemainingMs)
        currentCoroutineContext().ensureActive()
        if (!isCurrent()) return null
        if (!advance || first.isNotEmpty()) return first
        val window = minOf(sourceMs, remainingMs() - 10_000L) // 8 s fallback plus 2 s admission
        if (window <= 0) return first
        val refreshedAt = nowMs()
        if (!refresh() || !isCurrent()) return null
        val fresh = collect { minOf(remainingMs(), (window - (nowMs() - refreshedAt).coerceAtLeast(0L)).coerceAtLeast(0L)) }
        currentCoroutineContext().ensureActive()
        if (!isCurrent()) return null
        if (fresh.isNotEmpty() || afterFreshMiss == null) return fresh
        val recovered = afterFreshMiss()
        currentCoroutineContext().ensureActive()
        return recovered.takeIf { isCurrent() }
    }

    private class Produced<T>(val value: T)
    /** Timeout may win after a non-cooperative producer succeeds but before its value is delivered. */
    private suspend fun <T> ownedTimeout(timeoutMs: Long, discard: (T) -> Unit, block: suspend () -> T): T? {
        var produced: Produced<T>? = null
        var delivered = false
        try {
            val result = withTimeoutOrNull(timeoutMs) { Produced(block()).also { produced = it } }
            delivered = result != null
            return result?.value
        } finally {
            if (!delivered) produced?.let { runCatching { discard(it.value) } }
        }
    }
}
