package com.vortx.android.model

import com.vortx.android.person.CastMember
import com.vortx.android.person.TMDBPersonClient
import org.json.JSONObject
import java.util.Currency
import java.util.Locale

private val unsafeCredit = Regex("""^[A-Za-z][A-Za-z0-9+.-]*:|[<>@\\\p{Cc}\p{Cf}]""")

internal fun creditText(raw: Any?): String? {
    if (raw !is String || raw.length > 160 || raw.toByteArray().size > 160) return null
    return raw.trim().takeUnless {
        it.isEmpty() || it.equals("null", ignoreCase = true) || it.startsWith("/") ||
            "://" in it || unsafeCredit.containsMatchIn(it)
    }
}

/** A role belongs to the credit that supplied it. A name never identifies a person. */
internal fun JSONObject.creditRoles(): Set<String> = buildSet {
    creditText(opt("character"))?.let(::add)
    creditText(opt("role"))?.let(::add)
    val roles = optJSONArray("roles") ?: return@buildSet
    for (i in 0 until minOf(roles.length(), 128)) {
        val value = roles.opt(i)
        if (value is JSONObject) {
            if (!SearchTitleFacts.visible(value)) continue
            creditText(value.opt("character"))?.let(::add)
            creditText(value.opt("role"))?.let(::add)
        } else creditText(value)?.let(::add)
    }
}

internal fun Set<String>.roleLabel() = takeIf { it.isNotEmpty() }?.joinToString(" · ")

internal data class GuestCredit(val name: String, val roles: Set<String>, private val tmdbId: Int?) {
    val role get() = roles.roleLabel()
    // Only an existing verified member can supply a route, never a provider name, URL or generic ID.
    fun matches(member: CastMember) = member.isTappable && member.id == tmdbId && member.name == name
    fun person(verified: List<CastMember>) = if (tmdbId == null) null else verified.singleOrNull(::matches)
}

internal data class EpisodeInformation(
    val season: Int, val number: Int, val guests: List<GuestCredit>, val imdb: Double?,
)

internal data class MovieMoney(val currency: String, val budget: Long?, val revenue: Long?)

internal fun JSONObject.wholeAmount(key: String): Long? = when (val amount = opt(key)) {
    is Int -> amount.toLong()
    is Long -> amount
    else -> null
}?.takeIf { it > 0 }

/** Display facts from the selected title only. Never store URLs supplied in credit records. */
@ConsistentCopyVisibility
data class DetailInformation private constructor(
    private val episodes: Map<String, EpisodeInformation>,
    internal val originalBackdrop: String?,
    internal val money: MovieMoney?,
) {
    override fun toString() = "DetailInformation"

    internal fun episode(row: Episode) = episodes[row.id]?.takeIf {
        !row.shuffleBlocked && row.hasExplicitSeason && row.hasExplicitEpisode && it.season == row.season && it.number == row.episode
    }

    internal companion object {
        private val languages by lazy { Locale.getISOLanguages().toSet() }
        private val artPath = Regex("""/[a-zA-Z0-9_-]{1,96}\.(?:jpg|png|webp)""")
        private val score = Regex("""(?:[0-9](?:\.[0-9]{1,2})?|10(?:\.0{1,2})?)""")

        fun selected(meta: JSONObject): DetailInformation? {
            if (!SearchTitleFacts.visible(meta)) return null
            val title = (meta.opt("id") as? String)?.takeIf { it.isNotBlank() && it.length <= 4096 } ?: return null
            val type = meta.opt("type")
            if (type !in listOf("movie", "series") || meta.optBoolean("live") || meta.optBoolean("isLive") ||
                meta.optBoolean("hasScheduledVideos")) return null
            val original = originalBackdrop(meta)
            val money = if (type == "movie") money(meta) else null
            val episodes = if (type == "series") episodes(meta, title) else emptyMap()
            return if (original == null && money == null && episodes.isEmpty()) null
                else DetailInformation(episodes, original, money)
        }

        private fun originalBackdrop(meta: JSONObject): String? {
            val language = (meta.opt("original_language") ?: meta.opt("originalLanguage")) as? String ?: return null
            if (language !in languages || meta.has("originalLanguage") && meta.opt("originalLanguage") != language) return null
            val existing = (meta.opt("background") as? String)?.takeIf { it.isNotBlank() } ?: return null
            val images = meta.optJSONObject("images")?.takeIf { SearchTitleFacts.visible(it) } ?: return null
            val variants = images.optJSONArray("backdrops") ?: return null
            if (variants.length() !in 1..128) return null
            val candidates = linkedSetOf<String>()
            val conflicts = hashSetOf<String>()
            for (i in 0 until variants.length()) {
                val art = variants.optJSONObject(i)?.takeIf { SearchTitleFacts.visible(it) } ?: continue
                val path = art.opt("file_path") as? String ?: continue
                if (!artPath.matches(path) || existing.substringBefore('?').endsWith(path)) continue
                if (art.opt("iso_639_1") == language) candidates += path else conflicts += path
            }
            // Only the validated path of an unambiguously labelled variant can reach the image loader.
            val path = candidates.firstOrNull { it !in conflicts } ?: return null
            return "https://image.tmdb.org/t/p/w1280$path"
        }

        private fun money(meta: JSONObject): MovieMoney? {
            val code = meta.opt("currency") as? String ?: return null
            if (code.length != 3 || code == "XXX" || code == "XTS" ||
                runCatching { Currency.getInstance(code).defaultFractionDigits }.getOrDefault(-1) < 0) return null
            val budget = meta.wholeAmount("budget")
            val revenue = meta.wholeAmount("revenue")
            return if (budget == null && revenue == null) null else MovieMoney(code, budget, revenue)
        }

        private fun episodes(meta: JSONObject, title: String): Map<String, EpisodeInformation> {
            val videos = meta.optJSONArray("videos") ?: return emptyMap()
            if (videos.length() !in 1..10_000) return emptyMap()
            val result = mutableMapOf<String, EpisodeInformation>()
            val ids = mutableSetOf<String>()
            val coordinates = mutableMapOf<Pair<Int, Int>, String>()
            for (i in 0 until videos.length()) {
                val v = videos.optJSONObject(i) ?: continue
                // Count aliases the same way the episode list reads them, even when their raw
                // values will fail admission below. An invalid twin cannot inherit a valid row.
                val id = v.optString("id")
                val unique = ids.add(id)
                if (!unique) result.remove(id)
                val season = v.optString("season").toIntOrNull() ?: v.optInt("season", 0)
                val number = v.optString("episode").toIntOrNull() ?: v.optInt("episode", 0)
                val previous = coordinates.putIfAbsent(season to number, id)
                if (previous != null) {
                    result.remove(previous)
                    continue
                }
                if (!SearchTitleFacts.visible(v) || v.opt("id") !is String || v.opt("season") !is Int || v.opt("episode") !is Int ||
                    !unique || season < 0 || number < 1 || id.isBlank() || id.length > 512 || id == title ||
                    id.trim() != id || id.any(Char::isISOControl) ||
                    ':' in id && id != "$title:$season:$number" &&
                    !(title.startsWith("kitsu:") && season == 1 && id == "$title:$number") ||
                    v.has("titleId") && v.opt("titleId") != title || v.has("seriesId") && v.opt("seriesId") != title ||
                    v.has("episodeId") && v.opt("episodeId") != id || v.has("videoId") && v.opt("videoId") != id) continue
                val imdb = v.opt("imdbRating")?.toString()?.takeIf { it.length <= 5 && score.matches(it) }
                    ?.toDoubleOrNull()?.takeIf { it > 0.0 && it <= 10.0 }
                val guests = guests(v)
                if (imdb != null || guests.isNotEmpty()) result[id] = EpisodeInformation(season, number, guests, imdb)
            }
            return result
        }

        private fun guests(video: JSONObject): List<GuestCredit> = buildList {
            for (field in listOf("guestStars", "guest_stars", "guests", "cast")) {
                val people = video.optJSONArray(field) ?: continue
                for (i in 0 until minOf(128, people.length())) {
                    if (size == 64) return@buildList
                    val raw = people.opt(i)
                    val person = raw as? JSONObject
                    if (person != null && (!SearchTitleFacts.visible(person) || !TMDBPersonClient.performance(person))) continue
                    val name = creditText(person?.opt("name") ?: raw) ?: continue
                    val id = person?.let { row ->
                        ((row.opt("tmdbId") ?: row.opt("tmdb_id")) as? Int)?.takeIf {
                            it > 0 && (!row.has("tmdb_id") || row.opt("tmdb_id") == it)
                        }
                    }
                    add(GuestCredit(name, person?.creditRoles().orEmpty(), id))
                }
            }
        }
    }
}
