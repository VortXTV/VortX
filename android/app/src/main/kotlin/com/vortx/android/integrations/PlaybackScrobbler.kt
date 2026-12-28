package com.vortx.android.integrations

import com.vortx.android.model.MediaRef
import com.vortx.android.model.MediaType
import com.vortx.android.model.PlaybackContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject

/** A play can only be reported for one unambiguous title and the episode actually mounted. */
internal fun MediaRef.matchesTrackerPlayback(context: PlaybackContext?): Boolean {
    val type = if (isSeries) MediaType.SERIES else MediaType.MOVIE
    val imdbId = imdb
    val id = when {
        imdbId != null && tmdb == null && imdbId.startsWith("tt") -> imdbId
        imdb == null && tmdb != null -> "tmdb:$tmdb"
        else -> return false
    }
    val title = TraktPersonal.title(type, id) ?: return false
    if (isSeries) {
        if (season !in 0..9999 || episode !in 1..99999) return false
    } else if (season != null || episode != null) return false
    if (context == null) return true
    if (context.type != type.id || context.season != season || context.episode != episode ||
        TraktPersonal.title(type, context.contentId)?.canonicalId != title.canonicalId) return false
    if (isSeries && (!context.hasExplicitSeason || !context.hasExplicitEpisode)) return false
    val suffix = if (isSeries) ":$season:$episode" else ""
    return context.videoId == context.contentId + suffix || context.videoId == title.canonicalId + suffix
}

internal enum class TrackerCall(val path: String) {
    START("/scrobble/start"), PAUSE("/scrobble/pause"), STOP("/scrobble/stop"),
    CHECK_IN("/checkin"), DELETE("/checkin"), HISTORY("/sync/history"),
}

internal typealias PlaybackPost = suspend (TrackerCall, String, PlaybackAdmission) -> Int?

/** Only a live, attached provider can request a decision. Earlier checks (including refresh)
 * and the final write still use the original, independent permission. */
internal class PlaybackAdmission(
    private val current: () -> Boolean,
    private val decision: (() -> Boolean)?,
) : () -> Boolean {
    override fun invoke() = current()
    fun approve() = decision == null || (current() && decision() && current())
}

/** One service, its original permission and its captured credential. A refusal has no status. */
internal class TrackerRoute(
    private val current: () -> Boolean,
    private val post: PlaybackPost,
) {
    fun admitted() = try {
        current()
    } catch (error: CancellationException) {
        throw error
    } catch (_: Exception) {
        false
    }

    suspend fun send(
        action: TrackerCall, body: String, decision: (() -> Boolean)? = null, permit: () -> Boolean = { true },
    ): Int? = try {
        val admission = PlaybackAdmission({ current() && permit() }, decision)
        if (!admission()) null else post(action, body, admission)?.takeIf { current() }
    } catch (error: CancellationException) {
        throw error
    } catch (_: Exception) {
        null
    }
}

/** Trakt's current playback is account-wide. A slow stop must precede the next episode's start. */
internal class TraktPlaybackQueue {
    private var last: Job? = null

    @Synchronized fun enqueue(scope: CoroutineScope, send: suspend () -> Unit) {
        val previous = last
        last = scope.launch {
            previous?.join()
            send()
        }
    }
}

/** Created once at the first admitted start. Only the player thread mutates its lifecycle.
 * Network work survives disposal but cannot capture a new viewer, title or provider. */
internal class PlaybackScrobbler(
    private val scope: CoroutineScope,
    private val ref: MediaRef,
    private val trakt: TrackerRoute?,
    private val simkl: TrackerRoute?,
    private val queue: TraktPlaybackQueue = TraktPlaybackQueue(),
    private val trial: ((JSONObject) -> com.vortx.android.engine.OHJson.Obj?)? = null,
    private val receipt: (TrackerCall, Int?) -> Unit = { _, _ -> },
) {
    private var playing = false
    private var started = false
    private var stopped = false

    fun start(point: TrackerPosition) {
        if (stopped || playing || point.durationMs <= 0L || point.positionMs < 0 ||
            !ref.matchesTrackerPlayback(null)) return
        playing = true
        dispatch(TrackerCall.START, point)
        started = true
    }

    fun pause(point: TrackerPosition) {
        if (stopped || !playing || point.durationMs <= 0L || point.positionMs < 0) return
        playing = false
        dispatch(TrackerCall.PAUSE, point)
    }

    fun stop(point: TrackerPosition?) {
        if (stopped) return
        stopped = true
        if (started && point != null) dispatch(TrackerCall.STOP, point)
    }

    private fun dispatch(action: TrackerCall, point: TrackerPosition) {
        val decision by lazy { trackerIntent(action, point, trial) }
        if (trakt != null) queue.enqueue(scope) {
            if (!trakt.admitted()) return@enqueue
            val body = ref.traktPayload().put("progress", point.percent).toString()
            receipt(action, trakt.send(action, body, decision = { decision.action == action }))
        }
        // Only a confirmed final position counts. Crossing 80% then seeking back is not a watch.
        if (action == TrackerCall.STOP && point.watched && simkl != null) scope.launch {
            if (!simkl.admitted()) return@launch
            val title = JSONObject().put("ids", ref.trackerIds())
            if (ref.isSeries) {
                val episode = JSONObject().put("number", ref.episode)
                val season = JSONObject().put("number", ref.season).put("episodes", JSONArray().put(episode))
                title.put("seasons", JSONArray().put(season))
            }
            val body = JSONObject().put(if (ref.isSeries) "shows" else "movies", JSONArray().put(title))
            receipt(TrackerCall.HISTORY, simkl.send(TrackerCall.HISTORY, body.toString(), decision = { decision.watched }))
        }
    }
}

private fun MediaRef.trackerIds() = JSONObject().apply {
    imdb?.takeIf { it.isNotEmpty() }?.let { put("imdb", it) }
    tmdb?.let { put("tmdb", it) }
}

internal fun MediaRef.traktPayload() = JSONObject().apply {
    put(if (isSeries) "show" else "movie", JSONObject().put("ids", trackerIds()))
    if (isSeries) put("episode", JSONObject().put("season", season).put("number", episode))
}
