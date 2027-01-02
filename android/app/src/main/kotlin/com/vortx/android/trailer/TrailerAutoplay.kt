package com.vortx.android.trailer

import com.vortx.android.catalog.CatalogTmdbEdge
import com.vortx.android.home.continueWatchingMayUseGenericEnrichment
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.time.Instant
import java.time.LocalDate
import java.time.OffsetDateTime
import java.time.ZoneOffset
import java.time.format.DateTimeParseException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import org.json.JSONObject

internal enum class TrailerAutoplayOrder(val storageValue: String, val label: String) {
    ANY("any", "Any"), OLDEST("oldest", "Oldest"), LATEST("latest", "Latest");

    companion object {
        fun fromStorage(value: String?) = entries.firstOrNull { it.storageValue == value } ?: ANY
    }
}

/** Local to a viewer. TV and phone use independent switches. Sound waits for idle playback. */
internal data class TrailerAutoplay(
    val sound: Boolean = true,
    val order: TrailerAutoplayOrder = TrailerAutoplayOrder.ANY,
    val teasersOnly: Boolean = false,
    val phoneEnabled: Boolean = true,
    val delay: PreviewDelay = PreviewDelay.AUTO,
    val framing: PreviewFraming = PreviewFraming.FILL,
    val focal: PreviewFocal = PreviewFocal.CENTER,
) {
    fun encode(): String = JSONObject()
        .put("trailerAutoplaySound", sound)
        .put("trailerAutoplayOrder", order.storageValue)
        .put("trailerAutoplayTeasersOnly", teasersOnly)
        .put("phoneEnabled", phoneEnabled)
        .put("delay", delay.name)
        .put("framing", framing.name)
        .put("focal", focal.name)
        .toString()

    companion object {
        val DISABLED = TrailerAutoplay(sound = false, phoneEnabled = false)

        fun decode(raw: String?): TrailerAutoplay {
            if (raw == null) return TrailerAutoplay()
            val obj = runCatching { JSONObject(raw) }.getOrNull() ?: return DISABLED
            return TrailerAutoplay(
                sound = !obj.has("trailerAutoplaySound") || obj.opt("trailerAutoplaySound") == true,
                order = TrailerAutoplayOrder.fromStorage(obj.opt("trailerAutoplayOrder") as? String),
                teasersOnly = obj.opt("trailerAutoplayTeasersOnly") == true,
                phoneEnabled = !obj.has("phoneEnabled") || obj.opt("phoneEnabled") == true,
                delay = PreviewDelay.entries.firstOrNull { it.name == obj.opt("delay") } ?: PreviewDelay.AUTO,
                framing = PreviewFraming.entries.firstOrNull { it.name == obj.opt("framing") } ?: PreviewFraming.FILL,
                focal = PreviewFocal.entries.firstOrNull { it.name == obj.opt("focal") } ?: PreviewFocal.CENTER,
            )
        }
    }
}

internal val trailerKey = Regex("[A-Za-z0-9_-]{11}")
private val teaserName = Regex("""(?:^|[^\p{L}\p{N}])teaser(?![\p{L}\p{N}])""", RegexOption.IGNORE_CASE)
private val promotion = Regex(
    """\b(?:shorts?|vertical|reels?|social|tiktok|promo(?:tion(?:al)?)?|tickets?|book\s+now|now\s+playing|(?:tv\s*)?spot|commercial|advert(?:isement)?)\b|9\s*[:x/]\s*16""",
    RegexOption.IGNORE_CASE,
)
private val imaxAdvert = Regex(
    """\b(?:watch|see|experience|only|now)\b.{0,48}\bimax\b|\bimax\b.{0,48}\b(?:watch|see|experience|only|now)\b""",
    RegexOption.IGNORE_CASE,
)

private fun published(value: String?): Instant? {
    if (value.isNullOrBlank()) return null
    return try {
        if (value.length == 10) LocalDate.parse(value).atStartOfDay().toInstant(ZoneOffset.UTC)
        else OffsetDateTime.parse(value).toInstant()
    } catch (_: DateTimeParseException) {
        null
    }
}

internal fun MetaItem.mayAutoplayTrailer(): Boolean =
    !serverTitleOnly && !inferredEditorialType && continueWatchingUnavailableMessage == null &&
        continueWatchingAdmission == null && continueWatchingMayUseGenericEnrichment(this)

/**
 * Both heroes reuse an existing trailer without another lookup. Filtered choices need the catalogue's
 * complete list, even when the preview has no trailer. Never substitute an unclassified manual id
 * for a filtered miss. Equal or missing dates favour the viewer's language, then catalogue order.
 */
internal suspend fun autoplayTrailerId(
    item: MetaItem,
    options: TrailerAutoplay,
    language: String,
    discoverMissing: Boolean = false,
    current: () -> Boolean = { true },
    fetch: suspend (String) -> JSONObject? = { CatalogTmdbEdge.getJson(it, maxBodyBytes = 512 * 1024) },
): String? {
    if (!item.mayAutoplayTrailer() || !current()) return null
    if (options.order == TrailerAutoplayOrder.ANY && !options.teasersOnly) {
        val existing = item.trailerYouTubeId
        if (existing != null || !discoverMissing) return existing?.takeIf(trailerKey::matches)
    }
    return catalogueTrailerId(item, language, current, options, fetch)
}

/** A new lookup needs a public title and the same viewer and selection on every network hop. */
internal suspend fun catalogueTrailerId(
    item: MetaItem,
    language: String,
    current: () -> Boolean,
    options: TrailerAutoplay = TrailerAutoplay(),
    fetch: suspend (String) -> JSONObject? = { CatalogTmdbEdge.getJson(it, maxBodyBytes = 512 * 1024) },
): String? {
    if (!item.supportsCardTrailer() || !current()) return null
    val media = when (item.type) {
        MediaType.MOVIE -> "movie"
        MediaType.SERIES -> "tv"
        else -> return null
    }
    suspend fun load(path: String): JSONObject? {
        currentCoroutineContext().ensureActive()
        if (!current()) return null
        val result = fetch(path)
        currentCoroutineContext().ensureActive()
        return result.takeIf { current() }
    }
    val id = item.id
    val tmdb = when {
        id.matches(Regex("tt[0-9]+")) -> load("/find/$id?external_source=imdb_id")
            ?.optJSONArray("${media}_results")?.optJSONObject(0)?.optInt("id")
        // supportsCardTrailer has already rejected a mismatched type or non-numeric id.
        id.startsWith("tmdb:") -> id.substringAfterLast(':').toIntOrNull()
        else -> null
    }?.takeIf { it > 0 } ?: return null
    val preferred = language.substringBefore('-').lowercase().takeIf { it.matches(Regex("[a-z]{2}")) } ?: "en"
    val languages = listOf(preferred, "en", "null").distinct().joinToString(",")
    val rows = load("/$media/$tmdb/videos?include_video_language=$languages")?.optJSONArray("results") ?: return null

    var best: String? = null
    var bestDate: Instant? = null
    var bestLanguage = Int.MAX_VALUE
    for (i in 0 until rows.length()) {
        val row = rows.optJSONObject(i) ?: continue
        if (!row.optString("site").equals("YouTube", ignoreCase = true)) continue
        val key = (row.opt("key") as? String)?.takeIf(trailerKey::matches) ?: continue
        val type = row.optString("type").lowercase()
        if (type != "trailer" && type != "teaser") continue
        val name = row.opt("name") as? String ?: ""
        val label = if (options.teasersOnly) name.replace('_', ' ') else name
        if (promotion.containsMatchIn(label) || imaxAdvert.containsMatchIn(label)) continue
        if (options.teasersOnly && (type != "trailer" || !teaserName.containsMatchIn(label))) continue
        val languageRank = when (row.optString("iso_639_1").lowercase()) {
            preferred -> 0
            "en" -> 1
            else -> 2
        }
        val date = if (options.order == TrailerAutoplayOrder.ANY) null else published(row.opt("published_at") as? String)
        val betterDate = date != null && (bestDate == null ||
            if (options.order == TrailerAutoplayOrder.OLDEST) date < bestDate else date > bestDate)
        if (best == null || betterDate || (date == bestDate && languageRank < bestLanguage)) {
            best = key
            bestDate = date
            bestLanguage = languageRank
        }
    }
    return best
}

internal fun ambientTrailerVolume(
    sound: Boolean,
    visible: Boolean,
    muted: Boolean = false,
    volume: Double = 100.0,
): Float = if (sound && visible && !muted && volume.isFinite()) {
    (volume.coerceIn(0.0, 100.0) / 100.0).toFloat()
} else 0f
