package com.vortx.android.iptv

import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

/** One foreground viewing session. Never save a selection, a limit or a media location. */
internal class WallStation(val choice: LiveBackupChoice, val provider: String, val allowance: WallAllowance) {
    constructor(choice: LiveBackupChoice, provider: String, limit: Int) : this(choice, provider, WallAllowance(limit))
    val limit get() = allowance.remaining
    val key get() = choice.key

    fun matches(text: String): Boolean {
        val query = text.trim()
        val channel = choice.listing.channel
        val name = channel.name
        val group = choice.group
        return query.isEmpty() || name.contains(query, true) &&
            safeGuideText(name, GuideBrowse.eventStation(channel) || GuideBrowse.eventTitle(name)) != null ||
            group.contains(query, true) && safeGuideText(group, GuideBrowse.eventTitle(group)) != null
    }
}

internal interface WallPlayer : AutoCloseable {
    fun audio(enabled: Boolean)
}

internal enum class WallPhase { TUNING, BUFFERING, PLAYING, FAILED }
internal enum class WallIssue { LIMIT, PROVIDER, DUPLICATE, OCCUPIED, DEVICE, UNAVAILABLE }

/** A retry always gets a new identity. Neither the pane number nor a channel ID owns callbacks. */
internal class WallAttempt(val station: WallStation, val order: Long) {
    @Volatile var retired = false
        private set
    var cancel: (() -> Unit)? = null
    var player: WallPlayer? = null
    var location: String? = null

    fun retire() {
        if (retired) return
        retired = true
        val stop = cancel
        val decoder = player
        cancel = null
        player = null
        location = null
        // A disconnected decoder must not prevent the other panes from releasing.
        try { stop?.invoke() } catch (_: RuntimeException) { /* Already cancelled. */ }
        try { decoder?.close() } catch (_: RuntimeException) { /* Already disconnected. */ }
    }
}

internal data class WallPane(val attempt: WallAttempt, val phase: WallPhase = WallPhase.TUNING)
internal data class WallState(
    val panes: List<WallPane?> = listOf(null, null),
    val selected: Int = 0,
    val limit: Int = 1,
    val fullscreen: Boolean = false,
    val enlarged: Boolean = false,
    val muted: Boolean = false,
    val picking: Boolean = false,
    val issue: WallIssue? = null,
) {
    val active get() = panes.count { it != null && !it.attempt.retired }
    val current get() = panes[selected]
}

/** Player commands and release run on Main. Workers can narrow the provider budget before reading bytes. */
internal class MultiviewSession(val capacity: Int, private val current: () -> Boolean) : AutoCloseable {
    private val supplied = ConcurrentHashMap<String, WallAllowance>()
    private var next = 0L
    private val changes = MutableStateFlow(WallState())
    val state = changes.asStateFlow()
    private val value get() = changes.value
    @Volatile private var closed = false

    fun admitted() = !closed && current()
    private fun valid(): Boolean {
        if (admitted()) return true
        close()
        return false
    }

    private fun reject(issue: WallIssue): Boolean {
        changes.value = value.copy(issue = issue)
        return false
    }

    private fun silence() = value.panes.forEach { it?.attempt?.player?.audio(false) }

    private fun publish(next: WallState) {
        changes.value = next
        if (!valid()) return
        if (!next.muted && !next.picking && next.current?.phase == WallPhase.PLAYING)
            next.current?.attempt?.player?.audio(true)
    }

    fun confirm(streams: Int): Boolean {
        if (!valid()) return false
        if (streams !in 1..minOf(4, capacity)) return reject(WallIssue.DEVICE)
        if (streams < value.active) return reject(WallIssue.OCCUPIED)
        changes.value = value.copy(limit = streams, issue = null)
        return true
    }

    fun layout(count: Int): Boolean {
        if (!valid() || (count != 2 && count != 4)) return false
        if (value.panes.drop(count).any { it != null }) return reject(WallIssue.OCCUPIED)
        val panes = List(count) { value.panes.getOrNull(it) }
        changes.value = value.copy(panes = panes, selected = value.selected.coerceAtMost(count - 1), issue = null)
        return true
    }

    fun select(index: Int) {
        if (!valid() || index !in value.panes.indices) return
        silence()
        publish(value.copy(selected = index, issue = null))
    }

    fun picker(open: Boolean) {
        if (!valid() || value.picking == open) return
        silence()
        publish(value.copy(picking = open))
    }

    fun mute(muted: Boolean) {
        if (!valid()) return
        silence()
        publish(value.copy(muted = muted))
    }

    fun fullscreen() {
        if (valid() && value.current != null) changes.value = value.copy(fullscreen = !value.fullscreen)
    }

    fun resize() {
        if (valid()) changes.value = value.copy(enlarged = !value.enlarged)
    }

    fun swapFirst() {
        if (!valid() || value.selected == 0 || value.current == null) return
        val panes = value.panes.toMutableList()
        panes[value.selected] = panes.first()
        panes[0] = value.current
        changes.value = value.copy(panes = panes, selected = 0)
    }

    fun play(index: Int, station: WallStation): WallAttempt? {
        if (!valid() || index !in value.panes.indices) return null
        val other = value.panes.mapIndexedNotNull { i, pane -> pane?.attempt?.takeUnless { i == index || it.retired } }
        val same = other.filter { it.station.provider == station.provider }
        val budget = same.fold(supplied[station.provider] ?: station.allowance) { limit, attempt ->
            limit.intersect(attempt.station.allowance)
        }.intersect(station.allowance)
        val issue = when {
            other.any { it.station.key == station.key } ||
                value.panes[index]?.attempt?.let { it.station.key == station.key && !it.retired } == true -> WallIssue.DUPLICATE
            other.size >= capacity -> WallIssue.DEVICE
            other.size >= value.limit -> WallIssue.LIMIT
            same.size >= budget.remaining -> WallIssue.PROVIDER
            else -> null
        }
        if (issue != null) {
            reject(issue)
            return null
        }
        silence()
        value.panes[index]?.attempt?.retire()
        val attempt = WallAttempt(station, next++)
        val panes = value.panes.toMutableList().apply { set(index, WallPane(attempt)) }
        publish(value.copy(panes = panes, selected = index, issue = null))
        return attempt.takeUnless { it.retired }
    }

    fun remove(index: Int) {
        if (!valid() || index !in value.panes.indices) return
        silence()
        value.panes[index]?.attempt?.retire()
        publish(value.copy(panes = value.panes.toMutableList().apply { set(index, null) },
            fullscreen = false, issue = null))
    }

    private fun excess(provider: String): List<WallPane> {
        val limit = supplied[provider]?.remaining ?: return emptyList()
        if (limit >= 4) return emptyList()
        val panes = value.panes.filterNotNull().filter { !it.attempt.retired && it.attempt.station.provider == provider }
        // A swap or a focus move must never change which decoder owns an existing reservation.
        return panes.sortedWith(compareBy({ it.phase == WallPhase.TUNING }, { it.attempt.order })).drop(limit)
    }

    fun permitted(attempt: WallAttempt): Boolean = !attempt.retired && admitted() &&
        value.panes.any { it?.attempt === attempt } && excess(attempt.station.provider).none { it.attempt === attempt }

    /** Header changes take effect on loading threads without waiting for Main or blocking player release. */
    fun observe(attempt: WallAttempt, allowance: WallAllowance, dispatch: (() -> Unit) -> Unit): Boolean {
        if (!permitted(attempt)) return false
        val provider = attempt.station.provider
        val budget = attempt.station.allowance.intersect(allowance)
        supplied.compute(provider) { _, previous ->
            if (attempt.retired || closed) previous else previous?.intersect(budget) ?: budget
        }
        if (excess(provider).isNotEmpty()) dispatch {
            if (valid()) excess(provider).forEach { failed(it.attempt, WallIssue.PROVIDER) }
        }
        return permitted(attempt)
    }

    fun admit(attempt: WallAttempt, delivery: WallDelivery): Boolean {
        if (!valid() || !observe(attempt, delivery.allowance) { it() }) return false
        if (delivery.url == null) {
            failed(attempt)
            return false
        }
        if (value.panes.any { it?.attempt?.location == wallLocation(delivery.url) }) {
            failed(attempt, WallIssue.DUPLICATE)
            return false
        }
        return true
    }

    fun attach(attempt: WallAttempt, location: String, player: WallPlayer): Boolean {
        if (!valid() || attempt.retired || attempt.player != null || value.panes.none { it?.attempt === attempt }) {
            player.close()
            return false
        }
        val key = wallLocation(location)
        if (value.panes.any { it?.attempt?.location == key }) {
            player.close()
            failed(attempt, WallIssue.DUPLICATE)
            return false
        }
        player.audio(false)
        attempt.player = player
        attempt.location = key
        buffering(attempt)
        return !attempt.retired
    }

    fun ready(attempt: WallAttempt) = phase(attempt, WallPhase.PLAYING)
    fun buffering(attempt: WallAttempt) = phase(attempt, WallPhase.BUFFERING)
    fun failed(attempt: WallAttempt, reason: WallIssue = WallIssue.UNAVAILABLE) = phase(attempt, WallPhase.FAILED, reason)

    private fun phase(attempt: WallAttempt, phase: WallPhase, issue: WallIssue? = null) {
        if (!valid() || attempt.retired || (phase != WallPhase.FAILED && attempt.player == null)) return
        val index = value.panes.indexOfFirst { it?.attempt === attempt }
        if (index < 0 || value.panes[index]?.phase == phase) return
        val selected = value.selected == index
        if (selected) silence()
        if (phase == WallPhase.FAILED) attempt.retire()
        val panes = value.panes.toMutableList().apply { set(index, WallPane(attempt, phase)) }
        val next = value.copy(panes = panes, issue = if (selected && issue != null) issue else value.issue)
        if (selected) publish(next) else changes.value = next
    }

    override fun close() {
        if (closed) return
        closed = true
        silence()
        value.panes.forEach { it?.attempt?.retire() }
        changes.value = WallState()
    }
}
