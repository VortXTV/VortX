package com.vortx.android.skip

import com.vortx.android.player.extras.SkipEditPolicy.Submission
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.supervisorScope
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.net.URL

/** A single explicit edit fans out only to the destinations shown in that editor. */
object SkipDBClient {
    private const val COMMUNITY = "https://api.skipdb.tv"

    enum class Destination(val label: String) { PRIMARY("VortX"), COMMUNITY("Community"), CUSTOM("Custom") }

    enum class Outcome(val label: String) {
        SUBMITTED("submitted"), APPROVED("approved"), PENDING("pending review"),
        DUPLICATE("already approved"), CONFLICT("overlapping edit"), INVALID("check segment"),
        LIMITED("try later"), REJECTED("rejected"), UNCERTAIN("unconfirmed"), CANCELLED("cancelled"),
    }

    data class Receipt(val destination: Destination, val outcome: Outcome)

    class Report(val receipts: List<Receipt>) {
        val stored = receipts.any {
            it.destination == Destination.PRIMARY && (it.outcome == Outcome.SUBMITTED || it.outcome == Outcome.APPROVED)
        }
        val message = receipts.joinToString("\n") { it.destination.label + " " + it.outcome.label }
    }

    class Destinations(val communityKey: String?, val customBase: String?, val customKey: String?) {
        companion object {
            fun configured() = Destinations(SkipConfig.skipDBKey(), CustomSkipProvider.baseURL(), SkipConfig.customSkipKey())
        }

        val customIsCommunity = customBase?.let { runCatching { URL(it) }.getOrNull() }?.let { endpoint ->
            endpoint.host.trimEnd('.').equals("api.skipdb.tv", ignoreCase = true) &&
                (endpoint.port == -1 || endpoint.port == 443) && endpoint.path.all { it == '/' }
        } == true

        val enabled = buildList {
            add(Destination.PRIMARY)
            if (communityKey != null) add(Destination.COMMUNITY)
            if (customBase != null && (communityKey == null || !customIsCommunity)) add(Destination.CUSTOM)
        }

        fun summary(edit: Submission): String =
            if (enabled.size > 1 && !edit.compatible) "Send to VortX only · Check length for other destinations"
            else "Send to " + enabled.joinToString(" · ") { it.label }

        fun matches(active: Destinations, leg: Destination) = when (leg) {
            Destination.PRIMARY -> true
            Destination.COMMUNITY -> communityKey == active.communityKey
            Destination.CUSTOM -> customBase == active.customBase && customKey == active.customKey
        }
    }

    /** Retain the worker's explicit nulls. Mirrors coerce null to zero, so omit absent fields there. */
    private fun Submission.body(primary: Boolean) = JSONObject().apply {
        put("imdb_id", imdbId)
        put("segment_type", kind)
        put("start_ms", startMs)
        put("end_ms", endMs)
        if (primary || season != null) put("season", season ?: JSONObject.NULL)
        if (primary || episode != null) put("episode", episode ?: JSONObject.NULL)
        if (primary || durationMs != null) put("duration_ms", durationMs ?: JSONObject.NULL)
    }.toString()

    private fun outcome(response: SkipHttp.Result): Outcome {
        val reply = runCatching { JSONObject(response.body) }.getOrNull()
        val status = reply?.opt("status")
        return when (response.status) {
            SkipHttp.CANCELLED -> Outcome.CANCELLED
            0 -> Outcome.UNCERTAIN
            400, 422 -> Outcome.INVALID
            409 -> when {
                status == "already_approved" -> Outcome.DUPLICATE
                (reply?.opt("conflicting_segment_id") as? Number)?.toLong()?.let { it > 0 } == true -> Outcome.CONFLICT
                else -> Outcome.REJECTED
            }
            429 -> Outcome.LIMITED
            in 200..299 -> when {
                reply?.opt("ok") == false || reply?.opt("error") is String -> Outcome.REJECTED
                status == "approved" -> Outcome.APPROVED
                status == "pending" -> Outcome.PENDING
                status == "already_approved" -> Outcome.DUPLICATE
                status == "failed" || status == "rejected" || status == "error" -> Outcome.REJECTED
                status != null && status != "submitted" && status != "accepted" && status != "ok" -> Outcome.UNCERTAIN
                response.status == 202 -> Outcome.PENDING
                response.body.isEmpty() || reply?.opt("ok") == true || status != null -> Outcome.SUBMITTED
                else -> Outcome.UNCERTAIN
            }
            else -> Outcome.REJECTED
        }
    }

    internal suspend fun submit(
        edit: Submission,
        destinations: Destinations,
        current: () -> Boolean,
        configured: () -> Destinations = { Destinations.configured() },
        cache: SkipTimestampStore? = SkipTimestampService.storeOrNull(),
        transport: suspend (String, Map<String, String>, String, () -> Boolean) -> SkipHttp.Result = { url, headers, body, allowed ->
            SkipHttp.requestOnIO("POST", url, headers, body, SkipHttp.SUBMIT_TIMEOUT_MS, submissionAllowed = allowed)
        },
    ): Report = supervisorScope {
        suspend fun send(leg: Destination): Outcome {
            val primary = leg == Destination.PRIMARY
            if (edit.issue != null || (!primary && !edit.compatible)) return Outcome.INVALID
            val allowed = { current() && (primary || (destinations.matches(configured(), leg) && current())) }
            if (!allowed()) return Outcome.CANCELLED
            val (url, key) = when (leg) {
                Destination.PRIMARY -> SkipHttp.SUBMISSION_URL to null
                Destination.COMMUNITY -> "$COMMUNITY/api/segments" to destinations.communityKey
                Destination.CUSTOM -> (destinations.customBase + "/api/segments") to destinations.customKey
            }
            val endpoint = runCatching { URL(url) }.getOrNull() ?: return Outcome.INVALID
            if (endpoint.userInfo != null || endpoint.ref != null || endpoint.query != null) return Outcome.INVALID
            val headers = if (key == null) emptyMap() else mapOf("Authorization" to "Bearer $key")
            // Consume the response on IO before cancellation can discard a queued UI continuation.
            return withContext(Dispatchers.IO) {
                val reply = try {
                    outcome(transport(url, headers, edit.body(primary), allowed))
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    // A timed-out POST may have arrived. Never retry it implicitly or surface raw errors.
                    Outcome.UNCERTAIN
                }
                if (cache != null && (reply == Outcome.SUBMITTED || reply == Outcome.APPROVED || reply == Outcome.DUPLICATE)) {
                    // Complete only this local cache change if the editor closed after the reply.
                    withContext(NonCancellable) { invalidate(cache, edit, leg, destinations) }
                }
                reply
            }
        }
        Report(destinations.enabled.map { leg -> async { Receipt(leg, send(leg)) } }.awaitAll())
    }

    private suspend fun invalidate(cache: SkipTimestampStore, edit: Submission, leg: Destination, to: Destinations) {
        val duration = (edit.durationMs ?: 0L) / 1000.0
        if (leg == Destination.PRIMARY) {
            cache.invalidate(SkipTimestampService.vortxCacheKey(edit.imdbId, edit.season, edit.episode, duration))
            return
        }
        // A public endpoint set as the custom provider has two read keys but one submission.
        val bases = if (to.customIsCommunity) listOf(null, to.customBase)
            else listOf(if (leg == Destination.COMMUNITY) null else to.customBase)
        for (base in bases) {
            val key = SkipTimestampService.directCacheKey(edit.imdbId, edit.season, edit.episode, duration, base)
            if (key != null) cache.invalidate(key)
        }
    }
}
