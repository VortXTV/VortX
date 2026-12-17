package com.vortx.android.mediaserver

import com.vortx.android.engine.OHJson
import com.vortx.android.integrations.ProviderSubmissionReceipt
import com.vortx.android.model.PlaybackContext
import java.time.Instant
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.launch
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import okhttp3.Call
import org.json.JSONObject

/** A single, explicitly supplied provider ID, without coercion or a name fallback. */
internal fun JSONObject.hasProgressProvider(title: String): Boolean {
    val key = when {
        title.matches(Regex("tt[0-9]{6,12}")) && title.any { it in '1'..'9' } -> "imdb"
        title.matches(Regex("tmdb:[1-9][0-9]{0,9}")) -> "tmdb"
        else -> return false
    }
    val field = keys().asSequence().singleOrNull { it.equals(key, ignoreCase = true) } ?: return false
    return opt(field) == title.removePrefix("tmdb:")
}

/** A preview, never a watch-history mutation or a timestamp-based precedence decision. */
internal class JellyfinProgress(val watched: Boolean, val positionMs: Long, val lastPlayed: Instant?,
                               val exactTitle: Boolean = false, val positionTicks: Long? = null) {
    override fun toString() = "JellyfinProgress(<private>)"
}

/** Only issued alongside one confirmed single-file playback. */
internal class JellyfinProgressTarget private constructor(
    private val base: String,
    private val deviceId: String?,
    private val endpoint: String,
    private val userId: String,
    private val item: MediaServerHit,
) {
    override fun toString() = "JellyfinProgressTarget(<private>)"

    companion object {
        private val guid = Regex("[a-fA-F0-9]{32}|[a-fA-F0-9]{8}-(?:[a-fA-F0-9]{4}-){3}[a-fA-F0-9]{12}")
        private fun validId(value: String) = guid.matches(value) && value.any { it != '0' && it != '-' }

        fun forSelection(config: MediaServerConfig, hit: MediaServerHit): JellyfinProgressTarget? {
            if (config.kind != MediaServerKind.JELLYFIN || config.kind != hit.kind || config.id != hit.serverId ||
                !validId(config.userId) || !validId(hit.itemId) || hit.type !in setOf("movie", "episode") ||
                hit.hasAlternateCuts || hit.mediaSourceCount != 1 || hit.partCount != 1 ||
                hit.itemId != hit.mediaSourceId || hit.itemId != hit.editionId || hit.itemId != hit.partId ||
                (hit.durationMs ?: 0) <= 0 || (hit.sizeBytes ?: 0) <= 0 || hit.itemVersion.isNullOrBlank()) return null
            val base = MediaServerResolve.normalizedBase(config.baseUrl) ?: return null
            val url = base + "/Items?UserId=" + config.userId + "&Ids=" + hit.itemId +
                "&EnableUserData=true&EnableImages=false&Limit=2&EnableTotalRecordCount=true&Fields=MediaSources,Etag,PlayAccess" +
                if (hit.progressTitle != null && hit.type == "movie") ",ProviderIds" else ""
            return JellyfinProgressTarget(base, config.deviceId, url, config.userId, hit)
        }
    }

    fun matchesContext(context: PlaybackContext) = context.contentId == item.progressTitle && when (item.type) {
        "movie" -> context.type == "movie" && context.videoId == context.contentId &&
            context.season == null && context.episode == null
        "episode" -> context.type == "series" && context.videoId != context.contentId &&
            (context.season ?: 0) > 0 && (context.episode ?: 0) > 0 &&
            context.season == item.progressSeason && context.episode == item.progressEpisode &&
            context.videoId == context.contentId + ":" + context.season + ":" + context.episode &&
            item.progressSeries?.let(::validId) == true
        else -> false
    }

    fun matchesDuration(durationMs: Long): Boolean =
        durationMs > 0 && kotlin.math.abs(durationMs - requireNotNull(item.durationMs)) <= 1000L

    @Volatile private var automaticAllowed = base.startsWith("https://", ignoreCase = true) && item.progressTitle != null
    val serverId get() = item.serverId.takeIf { automaticAllowed }

    // The item query proves the exact edition. The separate user query proves that the
    // credential still belongs to this user and that this device may play their media.
    private suspend fun permitted(authorization: String, calls: Call.Factory, current: () -> Boolean): Boolean =
        request("GET", "$base/Users/Me", authorization, calls, current, automatic = true) { body ->
            OHJson.Obj(body.toByteArray(Charsets.UTF_8))
            val user = JSONObject(body)
            val policy = user.getJSONObject("Policy")
            val device = when (policy.opt("EnableAllDevices")) {
                true -> true
                false -> deviceId != null && validServerField(deviceId) &&
                    policy.getJSONArray("EnabledDevices").let { ids -> (0 until ids.length()).any { ids.opt(it) == deviceId } }
                else -> false
            }
            user.opt("Id") == userId && policy.opt("IsDisabled") == false &&
                policy.opt("EnableMediaPlayback") == true && device
        }.also { if (it == false) automaticAllowed = false } == true

    /** Reconfirm the connected user and the exact, unchanged pause before recording a choice. */
    suspend fun resumeIdentity(authorization: String, calls: Call.Factory, expected: JellyfinProgress,
                               edition: String, current: () -> Boolean): String? {
        if (!automaticAllowed || expected.watched || !expected.exactTitle || expected.lastPlayed == null ||
            expected.positionMs <= 0 || !current() || !permitted(authorization, calls, current)) return null
        val fresh = request("GET", endpoint, authorization, calls, current, automatic = true, decode = ::decode)
            ?: return null
        if (!fresh.exactTitle || fresh.watched || fresh.positionMs != expected.positionMs ||
            fresh.positionTicks != expected.positionTicks || fresh.lastPlayed != expected.lastPlayed || !current()) return null
        return ProviderSubmissionReceipt.digest(base, userId, item.serverId.toString(), item.itemId,
            item.progressSeries, item.progressSeason, item.progressEpisode, item.durationTicks, edition)
    }

    suspend fun sync(authorization: String, calls: Call.Factory, previous: Boolean?, current: () -> Boolean,
                     local: suspend () -> JellyfinWatchMark?,
                     apply: suspend (JellyfinWatchMark, Boolean) -> Boolean): Boolean? {
        if (!automaticAllowed || !current() || !permitted(authorization, calls, current)) return null
        return JellyfinWatchSync.reconcile(previous, current, local, remote = {
            request("GET", endpoint, authorization, calls, current, automatic = true, decode = ::decode)
                ?.takeIf { it.exactTitle }?.let {
                JellyfinWatchMark(it.watched, it.positionMs, it.lastPlayed?.toEpochMilli() ?: 0)
            }
        }, apply = apply, send = { watched ->
            request(if (watched) "POST" else "DELETE", "$base/UserPlayedItems/${item.itemId}?UserId=$userId",
                authorization, calls, current, automatic = true) { true } == true
        })
    }

    suspend fun read(authorization: String, calls: Call.Factory, current: () -> Boolean): JellyfinProgress? =
        request("GET", endpoint, authorization, calls, current, decode = ::decode)

    private suspend fun <T> request(method: String, url: String, authorization: String, calls: Call.Factory,
                                    current: () -> Boolean, automatic: Boolean = false, decode: (String) -> T?): T? = withContext(Dispatchers.IO) {
        currentCoroutineContext().ensureActive()
        if (!current()) return@withContext null
        val active = java.util.concurrent.atomic.AtomicReference<Call?>()
        val cancellation = launch(start = CoroutineStart.UNDISPATCHED) {
            try { awaitCancellation() } finally { active.getAndSet(null)?.cancel() }
        }
        try {
            val bounded = object : Call.Factory {
                override fun newCall(request: okhttp3.Request) = calls.newCall(request).also {
                    it.timeout().timeout(6, TimeUnit.SECONDS)
                    active.set(it)
                    if (!cancellation.isActive || !current()) it.cancel()
                }
            }
            val reply = MediaServerHttp(bounded).request(method, url,
                mapOf("Authorization" to authorization, "Accept" to "application/json"), libraryCurrent = current)
            currentCoroutineContext().ensureActive()
            if (!current()) return@withContext null
            // A denied optional metadata read cannot revoke the separately authorised playing file.
            if (automatic && (reply.status == 401 || reply.status == 403)) automaticAllowed = false
            if (reply.status != 200 && !(method != "GET" && reply.status == 204)) return@withContext null
            val preview = decode(reply.body)
            currentCoroutineContext().ensureActive()
            preview?.takeIf { current() }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) { null }
        finally {
            active.set(null)
            cancellation.cancel()
        }
    }

    private fun decode(body: String): JellyfinProgress? {
        // Reject duplicate keys and non-JSON literals before the platform decoder can collapse them.
        OHJson.Obj(body.toByteArray(Charsets.UTF_8))
        val page = JSONObject(body)
        if (page.integer("TotalRecordCount") != 1L) return null
        val row = page.getJSONArray("Items").takeIf { it.length() == 1 }?.getJSONObject(0) ?: return null
        val type = if (item.type == "movie") "Movie" else "Episode"
        if (row.opt("Id") != item.itemId || row.opt("Type") != type || row.opt("Etag") != item.itemVersion ||
            !row.singleServerPart() || row.has("UserId") && row.opt("UserId") != userId ||
            row.has("SupportsDirectPlay") && row.opt("SupportsDirectPlay") != true ||
            row.has("MediaSourceCount") && row.integer("MediaSourceCount") != 1L ||
            row.opt("PlayAccess") != "Full") return null
        val source = row.getJSONArray("MediaSources").takeIf { it.length() == 1 }?.getJSONObject(0) ?: return null
        if (source.opt("Id") != item.mediaSourceId || !source.singleServerPart() ||
            source.integer("Size") != item.sizeBytes || source.integer("RunTimeTicks")?.div(10000L) != item.durationMs ||
            item.durationTicks != null && source.integer("RunTimeTicks") != item.durationTicks ||
            row.has("RunTimeTicks") && row.integer("RunTimeTicks") != source.integer("RunTimeTicks") ||
            source.has("SupportsDirectPlay") && source.opt("SupportsDirectPlay") != true ||
            source.has("RequiresOpening") && source.opt("RequiresOpening") != false ||
            item.container != null && source.opt("Container") != item.container ||
            item.fileName != null && serverFileLabel(source.opt("Path") as? String) != item.fileName) return null
        val data = row.getJSONObject("UserData")
        if (data.opt("ItemId") != item.itemId || data.has("UserId") && data.opt("UserId") != userId) return null
        val played = data.opt("Played") as? Boolean ?: return null
        val ticks = data.integer("PlaybackPositionTicks")?.takeIf { it >= 0L } ?: return null
        val offset = ticks / 10000L
        if (offset >= requireNotNull(item.durationMs)) return null
        val date = (data.opt("LastPlayedDate") as? String)?.takeIf { it.length <= 40 }?.let {
            runCatching { Instant.parse(it).also { value -> value.toEpochMilli() } }.getOrNull()
        }
        val exact = item.progressTitle != null && if (type == "Movie") {
            row.optJSONObject("ProviderIds")?.hasProgressProvider(item.progressTitle) == true
        } else {
            item.progressSeries != null && row.opt("SeriesId") == item.progressSeries &&
                row.integer("ParentIndexNumber") == item.progressSeason?.toLong() &&
                row.integer("IndexNumber") == item.progressEpisode?.toLong()
        }
        return JellyfinProgress(played, offset, date, exact, ticks)
    }

    private fun JSONObject.integer(key: String): Long? = when (val value = opt(key)) {
        is Int -> value.toLong()
        is Long -> value
        else -> null
    }
}
