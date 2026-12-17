package com.vortx.android.integrations

import com.vortx.android.engine.OHJson
import kotlinx.coroutines.CancellationException
import org.json.JSONObject

private const val WATCHED_PERMILLE = 800

internal data class TrackerPosition(val positionMs: Long, val durationMs: Long) {
    val percent: Double get() = if (durationMs <= 0L) 0.0
        else positionMs.coerceIn(0, durationMs).toDouble() / durationMs * 100.0
    val watched: Boolean get() = percent >= WATCHED_PERMILLE / 10.0
}

internal data class TrackerIntent(val action: TrackerCall, val watched: Boolean, val fromTrial: Boolean)

/** The engine only sees an admitted event, its threshold and two times. It cannot select a service, add an
 * event, change the submitted percentage or declare that a request reached its destination. */
internal fun trackerIntent(
    action: TrackerCall,
    point: TrackerPosition,
    trial: ((JSONObject) -> OHJson.Obj?)? = null,
): TrackerIntent {
    val stop = action == TrackerCall.STOP
    val host = TrackerIntent(action, stop && point.watched, false)
    if (trial == null || point.positionMs !in 0..Long.MAX_VALUE / 1000 ||
        point.durationMs !in 1..Long.MAX_VALUE / 1000) return host
    val permille = (point.positionMs * 1000 / point.durationMs).coerceAtMost(1000)
    if (stop && host.watched != (permille >= WATCHED_PERMILLE)) return host
    val event = when (action) {
        TrackerCall.START -> "start"
        TrackerCall.PAUSE -> "pause"
        TrackerCall.STOP -> "stop"
        else -> return host
    }
    return try {
        val reply = trial(JSONObject().put("event", event).put("positionMs", point.positionMs)
            .put("durationMs", point.durationMs).put("watchedAtPermille", WATCHED_PERMILLE)) ?: return host
        val keys = if (stop) setOf("action", "progressPermille", "watched") else setOf("action", "progressPermille")
        if (reply.keys != keys || reply.text("action") != event ||
            OHJson.integer(reply.raw("progressPermille")) != permille)
            return host
        val watched = stop && when (OHJson.utf8(reply.raw("watched"))) {
            "true" -> true
            "false" -> false
            else -> return host
        }
        if (watched != host.watched) return host
        TrackerIntent(action, watched, true)
    } catch (error: CancellationException) {
        throw error
    } catch (_: Exception) {
        host
    }
}
