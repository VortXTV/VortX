package com.vortx.android.party

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/** A recommendation never owns a source, a gesture, or a playback URL. Always re-match in Detail. */
internal data class PartyRecommendation(val target: PartyTarget, val searching: Boolean = false,
    val match: String? = null, val manual: Boolean = false, val visit: Any = Any(), val autoScope: Any = Any()) {
    fun autoEligible(opened: Any?, attempted: Any?) =
        opened === autoScope && attempted !== visit && !manual && !searching && match != null

    override fun toString() = "PartyRecommendation(redacted)"
}

internal class WatchPartySearch(
    private val scope: CoroutineScope,
    private val lookup: suspend (PartyTarget, () -> Boolean) -> Map<String, Int>,
) {
    private val mutable = MutableStateFlow<PartyRecommendation?>(null)
    val choice = mutable.asStateFlow()
    private var counts: Map<String, Int>? = null
    private var job: Job? = null
    private var latestMatch: String? = null
    private var nextSearch = 0L

    fun clear() {
        mutable.value = null
        counts = null
        latestMatch = null
        job?.cancel()
        job = null
    }

    fun pause() {
        // Pausing cancels discovery. Never undo an explicit override on resume.
        if (mutable.value?.manual != true) clear()
    }

    /** A direct row, engine or in-player source pick owns just this title's current visit. */
    fun manualFor(video: String): Boolean {
        val choice = mutable.value?.takeIf { it.target.videoId == video } ?: return false
        return manual(choice.visit)
    }

    fun manual(visit: Any): Boolean {
        val original = mutable.value?.takeIf { it.visit === visit } ?: return false
        mutable.value = original.copy(manual = true, match = null, searching = false)
        counts = null
        job?.cancel()
        return true
    }

    fun observe(presence: PartyPresence, now: () -> Long, current: () -> Boolean) {
        val target = presence.localTarget()
        val existing = mutable.value
        if (existing != null && existing.manual && existing.target == target) return
        if (target == null || !current()) { clear(); return }
        if (existing?.target == target) {
            if (!existing.manual && latestMatch != presence.selection?.match) {
                // Opening a title while the host is choosing also covers the first hint.
                // Any replacement (including A -> none -> A) needs a fresh explicit open.
                val updated = if (latestMatch == null) existing else existing.copy(autoScope = Any())
                latestMatch = presence.selection?.match
                if (counts == null) mutable.value = updated else recommend(updated)
            }
            return
        }
        clear()
        latestMatch = presence.selection?.match
        val request = PartyRecommendation(target, searching = true)
        mutable.value = request
        fun live() = mutable.value?.visit === request.visit && mutable.value?.manual == false && current()
        job = scope.launch {
            // First choice searches immediately. Rapid changes only fan out the last selection.
            val remaining = nextSearch - now()
            if (remaining > 0) delay(remaining.coerceAtMost(1500))
            if (!live()) return@launch
            nextSearch = now() + 1500
            val settled = try {
                withTimeoutOrNull(25_000) { lookup(target, ::live) }
            } catch (_: CancellationException) {
                currentCoroutineContext().ensureActive()
                null
            } catch (_: Exception) { null }
            if (!live()) return@launch
            counts = settled.orEmpty()
            recommend(mutable.value ?: return@launch)
        }
    }

    private fun recommend(request: PartyRecommendation) {
        val results = counts ?: return
        mutable.value = request.copy(searching = false, match = latestMatch?.takeIf { results[it] == 1 })
    }
}
