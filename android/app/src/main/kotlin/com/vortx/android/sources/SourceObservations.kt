package com.vortx.android.sources

import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import java.lang.ref.WeakReference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

internal enum class SourceObservation { LAST_PLAYED, PLAYED, STALLED, WRONG_LENGTH, FAILED, OPEN_FAILED }
internal data class SourceObservationOwner(val generation: Long, val viewer: Long, val credentials: Long)

/** One detail view model. Never saved, shared, looked up by name, or consulted by the player policy. */
internal class SourceObservations(
    private val current: () -> SourceObservationOwner?,
    private val failureSource: (Playable) -> StreamSource?,
    private val now: () -> Long = { android.os.SystemClock.elapsedRealtime() },
) {
    private val events = MutableStateFlow(0L)
    val changes = events.asStateFlow()
    private var owner: SourceObservationOwner? = null
    private val records = ArrayDeque<Record>()

    internal class Record(row: StreamSource, val status: SourceObservation, val time: Long) {
        val reference = WeakReference(row)
        val ttl = if (status == SourceObservation.PLAYED) 1_800_000L else 120_000L
        fun live(at: Long) = reference.get() != null && at - time in 0 until ttl
    }

    internal class View(private val records: List<Record>, at: Long) {
        private val latest = records.lastOrNull { it.status == SourceObservation.PLAYED }
        val nextExpiryMs = records.minOfOrNull { it.ttl - (at - it.time) }
        operator fun get(row: StreamSource): SourceObservation? {
            val entry = records.lastOrNull { it.reference.get() === row } ?: return null
            return if (entry === latest) SourceObservation.LAST_PLAYED else entry.status
        }
    }

    fun view(): View {
        val at = now()
        val visible = if (owner != null && owner == current()) records.filter { it.live(at) } else emptyList()
        return View(visible, at)
    }

    fun started(row: StreamSource) = record(row, SourceObservation.PLAYED)

    fun openFailed(row: StreamSource, captured: SourceObservationOwner?, problem: Throwable?) {
        if (captured == null || problem == null || problem is CancellationException) return
        record(row, SourceObservation.OPEN_FAILED, captured)
    }

    fun failed(video: Playable, wrongLength: Boolean, stalled: Boolean) {
        val row = failureSource(video) ?: return
        record(row, when {
            wrongLength -> SourceObservation.WRONG_LENGTH
            stalled -> SourceObservation.STALLED
            else -> SourceObservation.FAILED
        })
    }

    private fun record(row: StreamSource, observation: SourceObservation, captured: SourceObservationOwner? = null) {
        val active = current() ?: return
        if (captured != null && captured != active) return
        if (owner != active) records.clear()
        owner = active
        val at = now()
        // A failure takes precedence only during its own window. Keep the original play timestamp
        // so another source never becomes “last played” just because the newest one stalled.
        records.removeAll {
            !it.live(at) || it.reference.get() === row &&
                (observation == SourceObservation.PLAYED || it.status != SourceObservation.PLAYED)
        }
        if (records.size == 16) records.removeFirst()
        records.addLast(Record(row, observation, at))
        events.value++
    }
}
