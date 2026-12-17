package com.vortx.android.skip

import android.util.Log
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import org.json.JSONObject

/// Layer 2b: AniSkip (api.aniskip.com), the anime-specialized opening/ending/recap timestamp database the
/// desktop anime players use. Keyed by MAL id + episode, which TheIntroDB is not, so it fills the gap for
/// the `kitsu:` / `mal:` ids anime add-ons hand out. Fail-soft throughout: an unmapped id, a 404, or a
/// network error just yields [], and [SegmentResolver] clamps whatever comes back. Kotlin port of the Apple
/// `AniSkipService` in `SkipTimestampService.swift`.
object AniSkipService {

    private const val TAG = "skiptimes"

    private fun positiveId(value: String): Int? =
        value.takeIf { it.length in 1..10 && it.all { digit -> digit in '0'..'9' } }
            ?.toIntOrNull()?.takeIf { it > 0 }

    fun supports(metaId: String): Boolean =
        (metaId.startsWith("mal:") || metaId.startsWith("kitsu:")) && positiveId(metaId.substringAfter(':')) != null

    suspend fun candidates(metaId: String, episode: Int?, durationSeconds: Double): List<SegmentCandidate> {
        if (!durationSeconds.isFinite() || durationSeconds <= 0 || episode == null || episode !in 1..10000 || !supports(metaId))
            return emptyList()
        val number = positiveId(metaId.substringAfter(':')) ?: return emptyList()
        val mal = if (metaId.startsWith("mal:")) number else kitsuToMal(number) ?: return emptyList()
        currentCoroutineContext().ensureActive()
        val url = "https://api.aniskip.com/v2/skip-times/$mal/$episode" +
            "?types%5B%5D=op&types%5B%5D=ed&types%5B%5D=recap&episodeLength=${durationSeconds.toInt()}"
        val res = SkipHttp.request("GET", url)
        if (res.status != 200) return emptyList()
        val obj = runCatching { JSONObject(res.body) }.getOrNull() ?: run {
            Log.i(TAG, "AniSkip decode failed")
            return emptyList()
        }
        // AniSkip omits `found` / `results` on a not-found episode ({"found": false}); a genuinely absent
        // key reads soft (found=false, results=[]), matching Apple's `decodeIfPresent ?? false / ?? []`.
        if (!obj.optBoolean("found", false)) return emptyList()
        val results = obj.optJSONArray("results") ?: return emptyList()
        val out = mutableListOf<SegmentCandidate>()
        for (i in 0 until results.length()) {
            val r = results.optJSONObject(i) ?: continue
            val kind = when (r.optString("skipType")) {
                "op" -> SkipSegment.Kind.INTRO
                "ed" -> SkipSegment.Kind.CREDITS
                "recap" -> SkipSegment.Kind.RECAP
                else -> continue
            }
            val interval = r.optJSONObject("interval") ?: continue
            val start = interval.optDouble("startTime", Double.NaN)
            val end = interval.optDouble("endTime", Double.NaN)
            if (start.isNaN() || end.isNaN()) continue
            out.add(SegmentCandidate(kind, start, end, SegmentCandidate.Source.CROWD_API, 0.92))
        }
        return out
    }

    private suspend fun kitsuToMal(kitsuId: Int): Int? {
        val url = "https://kitsu.io/api/edge/anime/$kitsuId/mappings"
        val res = SkipHttp.request("GET", url, headers = mapOf("Accept" to "application/vnd.api+json"))
        if (res.status != 200) return null
        return mappedMalId(res.body)
    }

    internal fun mappedMalId(body: String): Int? {
        val obj = runCatching { JSONObject(body) }.getOrNull() ?: return null
        val rows = obj.optJSONArray("data") ?: return null
        var mapped: Int? = null
        for (i in 0 until rows.length()) {
            val attrs = rows.optJSONObject(i)?.optJSONObject("attributes") ?: continue
            if (attrs.optString("externalSite") != "myanimelist/anime") continue
            val id = positiveId(attrs.opt("externalId") as? String ?: return null) ?: return null
            if (mapped != null && mapped != id) return null
            mapped = id
        }
        return mapped
    }
}
