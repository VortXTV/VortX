package com.vortx.android.cast

/** No SDK objects, links or credentials in the observable UI state. Choices are one-display capabilities. */
class CastReceiverChoice internal constructor(
    internal val kind: ReceiverTrackKind, internal val id: Long?, internal val number: Int,
    internal val name: String?, internal val selected: Boolean,
)

class CastReceiverPanel internal constructor(
    internal val choices: List<CastReceiverChoice>,
    internal val editable: Boolean,
    internal val notice: ReceiverNotice,
)

internal enum class ReceiverTrackKind { AUDIO, CAPTION, FIXED_TEXT, OTHER }
internal enum class ReceiverNotice { NONE, PENDING, APPLIED, UNCONFIRMED }
internal data class ReceiverTrack(
    val id: Long, val kind: ReceiverTrackKind, val label: String?, val fingerprint: String,
)

/** A missing or ambiguous active set cannot prove what a whole-set replacement would preserve. */
@ConsistentCopyVisibility
internal data class ReceiverInventory private constructor(
    val tracks: List<ReceiverTrack>, val active: Set<Long>, val editable: Boolean,
) {
    fun choices(): List<CastReceiverChoice> = buildList {
        for (kind in listOf(ReceiverTrackKind.AUDIO, ReceiverTrackKind.CAPTION)) {
            val family = tracks.filter { it.kind == kind }
            if (family.isEmpty()) continue
            val caption = kind == ReceiverTrackKind.CAPTION
            if (caption && tracks.any { it.kind == ReceiverTrackKind.FIXED_TEXT && it.id in active }) continue
            if (caption) add(CastReceiverChoice(kind, null, 0, null, family.none { it.id in active }))
            family.forEachIndexed { index, row ->
                add(CastReceiverChoice(kind, row.id, index + 1, row.label, row.id in active))
            }
        }
    }

    companion object {
        const val LIMIT = 128
        fun read(tracks: List<ReceiverTrack>, ids: LongArray?, editable: Boolean): ReceiverInventory? {
            if (tracks.size !in 1..LIMIT || ids == null || ids.size > tracks.size) return null
            val known = tracks.map { it.id }.toSet()
            val active = ids.toSet()
            if (known.size != tracks.size || known.any { it !in 0L..9_007_199_254_740_991L } ||
                active.size != ids.size || !known.containsAll(active)) return null
            for (kind in listOf(ReceiverTrackKind.AUDIO, ReceiverTrackKind.CAPTION)) {
                if (tracks.count { it.kind == kind && it.id in active } > 1) return null
            }
            return ReceiverInventory(tracks.toList(), active, editable)
        }
    }
}

internal data class ReceiverMedia(
    val owner: String, val load: String, val sessionId: String, val mediaSession: Long, val item: Int,
)
internal data class ReceiverFrame(
    val binding: CastSessionCoordinator.Binding, val media: ReceiverMedia, val inventory: ReceiverInventory?,
) {
    fun sameMedia(other: ReceiverFrame) = binding === other.binding && media == other.media
}

/** Main-thread transaction. Only a receiver status can supply an inventory or acknowledge the active set. */
internal class CastReceiverControls {
    class Change(val original: Set<Long>, val desired: Set<Long>, val deadline: Long) {
        var accepted = false
    }

    private var pinned: ReceiverMedia? = null
    private var frame: ReceiverFrame? = null
    private var confirmedAt = 0L
    private var pending: Change? = null
    var panel: CastReceiverPanel? = null
        private set

    fun clear() {
        pending = null
        panel = null
        frame = null
    }

    private fun show(notice: ReceiverNotice) {
        val inventory = frame?.inventory
        panel = CastReceiverPanel(inventory?.choices().orEmpty(), inventory?.editable == true && pending == null, notice)
    }

    fun status(received: ReceiverFrame?, now: Long) {
        expire(now)
        if (received == null) return clear()
        // A copied LOAD receipt on a new receiver session or queue item is not the chosen file.
        val prior = pinned
        if (prior?.load == received.media.load && prior != received.media) return clear()
        pinned = received.media
        val old = frame
        confirmedAt = now
        frame = received
        val change = pending
        if (old == null || !received.sameMedia(old) || received.inventory?.tracks != old.inventory?.tracks ||
            received.inventory?.editable != old.inventory?.editable) {
            pending = null
            show(ReceiverNotice.NONE)
        } else if (change != null) {
            // The receiver may echo its new set before or after the SDK result.
            when (received.inventory?.active) {
                change.desired -> if (change.accepted) finish(true)
                change.original -> Unit
                else -> finish(false)
            }
        } else if (received.inventory != old.inventory) {
            show(ReceiverNotice.NONE)
        }
    }

    fun expire(now: Long) {
        if (now - confirmedAt !in 0L until FRESH_MS) clear()
        else if (pending?.let { now >= it.deadline } == true) finish(false)
    }

    /** Metadata alone may retire stale rows. It cannot confirm a command or introduce a new row. */
    fun revalidate(live: ReceiverFrame?, now: Long) {
        expire(now)
        val last = frame ?: return
        if (live == null || !last.sameMedia(live) || live.inventory?.tracks != last.inventory?.tracks ||
            live.inventory?.editable != last.inventory?.editable ||
            live.inventory?.active != last.inventory?.active && pending?.desired != live.inventory?.active) clear()
    }

    fun begin(choice: CastReceiverChoice, live: ReceiverFrame?, now: Long): Change? {
        expire(now)
        val shown = panel ?: return null
        val last = frame ?: return null
        val inventory = last.inventory ?: return null
        if (pending != null || !shown.editable || choice.selected || shown.choices.none { it === choice }) return null
        if (live == null || !last.sameMedia(live) || inventory != live.inventory) {
            clear()
            return null
        }
        // EDIT_TRACKS takes the entire active ID set. Never drop audio, captions or opaque receiver
        // tracks while changing another family. A null ID is offered only as captions Off.
        val remove = inventory.tracks.filter { it.kind == choice.kind }.map { it.id }.toSet()
        val desired = inventory.active.minus(remove).toMutableSet()
        choice.id?.let(desired::add)
        if (desired == inventory.active) return null
        return Change(inventory.active, desired, now + ACK_MS).also {
            pending = it
            show(ReceiverNotice.PENDING)
        }
    }

    fun result(change: Change, success: Boolean, live: ReceiverFrame?, now: Long) {
        if (pending !== change || change.accepted) return
        expire(now)
        if (pending !== change) return
        val last = frame ?: return
        val actual = live?.inventory ?: return clear()
        if (!last.sameMedia(live) || actual.tracks != last.inventory?.tracks || !actual.editable ||
            actual.active != change.original && actual.active != change.desired) return clear()
        if (!success) return finish(false)
        change.accepted = true
        if (last.inventory?.active == change.desired && actual.active == change.desired) finish(true)
    }

    private fun finish(applied: Boolean) {
        pending = null
        show(if (applied) ReceiverNotice.APPLIED else ReceiverNotice.UNCONFIRMED)
    }

    companion object {
        const val FRESH_MS = 12_000L
        const val ACK_MS = 8_000L
    }
}
