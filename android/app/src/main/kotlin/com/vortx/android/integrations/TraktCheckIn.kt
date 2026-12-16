package com.vortx.android.integrations

import org.json.JSONObject
import java.time.Instant
import java.util.concurrent.atomic.AtomicBoolean

/** Only a fresh, explicit confirmation may remove the current account-wide check-in. */
internal object TraktCheckIn {
    class Conflict private constructor(private val expiresAt: Instant) {
        private val used = AtomicBoolean()
        fun take() = used.compareAndSet(false, true)
        fun valid(now: Instant) = now.isBefore(expiresAt)

        companion object {
            fun from(body: String, received: Instant = Instant.now()): Conflict {
                // Without a server deadline, an unattended prompt cannot authorise a later removal.
                val expiry = runCatching { Instant.parse(JSONObject(body).getString("expires_at")) }.getOrNull()
                return Conflict(expiry ?: received.plusSeconds(60))
            }
        }
    }

    data class Result(val status: Int?, val previousRemoved: Boolean = false)

    suspend fun submit(
        route: TrackerRoute, body: String, replace: Conflict? = null, now: () -> Instant = Instant::now,
    ): Result {
        var removed = false
        if (replace != null) {
            if (!replace.take()) return Result(null)
            val cleared = route.send(TrackerCall.DELETE, "") { replace.valid(now()) } ?: return Result(null)
            if (cleared !in 200..299 && cleared != 404) return Result(null)
            removed = cleared != 404
        }
        // Another device can claim the slot between these requests. Preserve the first outcome.
        return Result(route.send(TrackerCall.CHECK_IN, body), removed)
    }
}
