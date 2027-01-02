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
import com.vortx.android.player.NextEpisodePreloadPolicy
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
        // The normal cold lookup and the wait for a pending preparation reserve at least 35 s for
        // resolving and starting playback. A verified direct advance can use the watched read's full window.
        const val WANTED_ADDON_SOURCE_MS = 25_000L
    }

    private val started = nowMs()
    fun remainingMs(): Long = (outerMs - (nowMs() - started).coerceAtLeast(0L)).coerceAtLeast(0L)
    fun sourceRemainingMs(): Long = sourceRemainingMs(sourceMs)
    private fun sourceRemainingMs(window: Long): Long =
        minOf(remainingMs(), (window - (nowMs() - started).coerceAtLeast(0L)).coerceAtLeast(0L))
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
        watchedDirect: Boolean = false,
        collect: suspend (remaining: () -> Long) -> List<T>,
    ): List<T>? {
        currentCoroutineContext().ensureActive()
        if (!isCurrent()) return null
        // A native watched lookup asks again at 25 s without cancelling the original. A refresh
        // here would kill both reads. Keep their shared deadline inside the same outer budget.
        val firstWindow = if (advance && watchedDirect) NextEpisodePreloadPolicy.WANTED_ADDON_ATTEMPT_TIMEOUT_MS else sourceMs
        val first = collect { sourceRemainingMs(firstWindow) }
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
