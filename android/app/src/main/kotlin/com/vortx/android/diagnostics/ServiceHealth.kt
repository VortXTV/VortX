package com.vortx.android.diagnostics

import com.vortx.android.player.PlaybackOwnerToken
import java.io.IOException
import java.net.SocketTimeoutException
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/** Only fixed public service categories and anonymous in-process lifetimes can cross this boundary. */
internal enum class HealthService {
    ADDONS, TRAKT, SIMKL, MDBLIST, REAL_DEBRID, ALL_DEBRID, PREMIUMIZE, TOR_BOX,
}

internal enum class HealthStatus {
    UNKNOWN, STALE, UNSUPPORTED, REACHABLE, REDIRECT, AUTH_REQUIRED, BLOCKED, SIGNED_OUT, ACCESS_EXPIRED,
    RATE_LIMITED, QUOTA, TIMED_OUT, SERVER_ERROR, UNAVAILABLE, NO_RESPONSE, REQUEST_FAILED,
    NO_ADDONS, CHECK_FAILED, PARTIAL, SLOW,
}

internal fun healthReply(code: Int, dailyLimit: Boolean = false): HealthStatus? = when {
    dailyLimit && (code == 429 || code in 200..299) -> HealthStatus.QUOTA
    code in 200..299 -> HealthStatus.REACHABLE
    code in 300..399 -> HealthStatus.REDIRECT
    code == 401 -> HealthStatus.AUTH_REQUIRED
    code == 403 -> HealthStatus.BLOCKED
    code == 408 || code == 504 -> HealthStatus.TIMED_OUT
    code == 429 -> HealthStatus.RATE_LIMITED
    code == 503 -> HealthStatus.UNAVAILABLE
    code in 500..599 -> HealthStatus.SERVER_ERROR
    code in 400..499 -> HealthStatus.REQUEST_FAILED
    else -> null
}

internal fun healthTransportFailure(error: Throwable?): HealthStatus? = when (error) {
    is SocketTimeoutException -> HealthStatus.TIMED_OUT
    is IOException -> HealthStatus.NO_RESPONSE
    else -> null
}

// An admission or storage failure can also carry an I/O cause. It says nothing about the service.
internal fun healthExchangeResult(dispatched: Boolean, error: Throwable?, reply: HealthStatus?): HealthStatus? =
    if (!dispatched || error is CancellationException) null
    else healthTransportFailure(error) ?: healthTransportFailure(error?.cause) ?: reply

// Only a confirmed local absence or hard expiry says anything about sign-in. Refresh leeway does not.
internal fun healthCredential(present: Boolean, expirySeconds: Long?, nowSeconds: Long): HealthStatus? = when {
    !present -> HealthStatus.SIGNED_OUT
    expirySeconds != null && expirySeconds in 1..nowSeconds -> HealthStatus.ACCESS_EXPIRED
    else -> null
}

internal data class HealthReading(
    val status: HealthStatus,
    val ageMinutes: Int? = null,
    val durationMillis: Long? = null,
    val responding: Int? = null,
    val total: Int? = null,
    val slow: Int? = null,
) {
    fun ifSupported(supported: Boolean) = if (supported) this else HealthReading(HealthStatus.UNSUPPORTED)
}

internal data class HealthViewer(val session: PlaybackOwnerToken, val selection: Any)

/** One result per service. Clear, profile changes and credential replacement invalidate outstanding work. */
internal class ServiceHealthHistory(
    private val currentViewer: () -> HealthViewer?,
    private val revision: () -> Long,
    private val elapsed: () -> Long,
) {
    private data class Receipt(val order: Long, val completed: Long, val revision: Long, val reading: HealthReading)
    private data class Snapshot(
        val viewer: HealthViewer? = null,
        val generation: Any = Any(),
        val entries: Map<HealthService, Receipt> = emptyMap(),
    )
    private val latest = MutableStateFlow(Snapshot())
    private val sequence = AtomicLong()
    val changes: StateFlow<*> get() = latest

    private fun current(viewer: HealthViewer) = viewer.session.isActive && currentViewer() == viewer

    fun begin(service: HealthService): Attempt? = permit(service)?.begin()

    // Capture once per operation, before queuing or reading its first page. A later page or poll
    // may measure its own latency, but cannot repopulate history after Clear or an owner change.
    fun permit(service: HealthService): Permit? {
        val generation = latest.value.generation
        val version = revision()
        val viewer = currentViewer() ?: return null
        if (!viewer.session.isActive) return null
        return Permit(service, viewer, generation, version)
    }

    inner class Permit internal constructor(
        private val service: HealthService, private val viewer: HealthViewer,
        private val generation: Any, private val version: Long,
    ) {
        fun begin(): Attempt? {
            if (latest.value.generation !== generation || !current(viewer) ||
                (service != HealthService.ADDONS && revision() != version)) return null
            return Attempt(service, viewer, generation, version, elapsed(), sequence.incrementAndGet())
        }
    }

    inner class Attempt internal constructor(
        private val service: HealthService, private val viewer: HealthViewer, private val generation: Any,
        private val providerRevision: Long, private val started: Long, private val order: Long,
    ) {
        fun finish(status: HealthStatus?, timed: Boolean = true) {
            if (status == null) return
            val now = elapsed()
            publish(HealthReading(status, durationMillis = if (timed) (now - started).coerceAtLeast(0) else null), now)
        }

        fun addons(total: Int, responding: Int, slow: Int, longestMillis: Long?) {
            if (service != HealthService.ADDONS || responding !in 0..total || slow !in 0..responding) return
            val status = when {
                total == 0 -> HealthStatus.NO_ADDONS
                responding == 0 -> HealthStatus.CHECK_FAILED
                responding < total -> HealthStatus.PARTIAL
                slow > 0 -> HealthStatus.SLOW
                else -> HealthStatus.REACHABLE
            }
            publish(HealthReading(status, durationMillis = longestMillis?.takeIf { responding > 0 && it >= 0 },
                responding = responding, total = total, slow = slow), elapsed())
        }

        private fun publish(reading: HealthReading, now: Long) {
            val receipt = Receipt(order, now, providerRevision, reading)
            while (true) {
                val before = latest.value
                if (before.generation !== generation || !current(viewer) ||
                    (service != HealthService.ADDONS && revision() != providerRevision)) return
                val entries = if (before.viewer == viewer) before.entries else emptyMap()
                if ((entries[service]?.order ?: 0L) >= order) return
                val after = Snapshot(viewer, generation, entries + (service to receipt))
                if (latest.compareAndSet(before, after)) return
            }
        }
    }

    fun clear(viewer: HealthViewer): Boolean {
        while (true) {
            val before = latest.value
            if (!current(viewer)) return false
            if (latest.compareAndSet(before, Snapshot())) return true
        }
    }

    fun rows(viewer: HealthViewer): Map<HealthService, HealthReading> {
        val state = latest.value
        if (!current(viewer)) return emptyMap()
        val entries = state.entries.takeIf { state.viewer == viewer }.orEmpty()
        val now = elapsed()
        val version = revision()
        return HealthService.entries.associateWith { service ->
            val item = entries[service]
            when {
                item == null || (service != HealthService.ADDONS && item.revision != version) ->
                    HealthReading(HealthStatus.UNKNOWN)
                now - item.completed !in 0 until 15 * 60_000L -> HealthReading(HealthStatus.STALE)
                else -> item.reading.copy(ageMinutes = ((now - item.completed) / 60_000L).toInt())
            }
        }
    }
}
