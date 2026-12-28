package com.vortx.android.person

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.creditRoles
import com.vortx.android.model.creditText
import com.vortx.android.model.roleLabel
import com.vortx.android.net.VortXEdgeAuth
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.text.DateFormat
import java.text.SimpleDateFormat
import java.util.Locale

/// The Android port of the person / cast-credits slice of `app/SourcesShared/TMDBClient.swift`, kept to
/// exactly the calls the cast row + Person page need (full cast, person bio, person filmography, and the
/// tmdb -> tt resolve for opening a filmography title).
///
/// Every request goes through VortX's KEYLESS catalog edge (`catalogs.vortx.tv/3`), a cached, app-gated
/// TMDB proxy that injects OUR TMDB key server-side, so users with no key still get cast + person data.
/// This mirrors the keyless branch of the Apple `TMDBClient.get()` choke point; Android has no per-user
/// TMDB key surface, so it is edge-only (no "user key -> TMDB direct" branch). Each request is SIGNED via
/// [VortXEdgeAuth] so the gate can attribute the call to a real VortX build (the same HMAC contract the
/// rest of the app's gated hosts use).
///
/// FAIL-SOFT by contract, exactly like the Swift original: every call returns null / [] on a non-`tt`
/// id, a non-positive person id, no match, no data, a non-200, or any transport error -- a flaky edge
/// never breaks the detail page (the plain-name cast fallback stays) or the Person page.
object TMDBPersonClient {

    /// The keyless catalog edge base, path-compatible with TMDB's `/3` namespace (a request to
    /// `/person/{id}` hits `catalogs.vortx.tv/3/person/{id}`). This is the baked default Apple's
    /// `RemoteConfig.catalogsEndpoint` also ships; Android has no remote-config dial yet, so the shipping
    /// value is used directly. `catalogs.vortx.tv` is one of [VortXEdgeAuth]'s gated hosts, so [sign]
    /// stamps every request here.
    private const val EDGE_BASE = "https://catalogs.vortx.tv/3"

    private const val TIMEOUT_MS = 20_000
    private const val IMAGE_BASE = "https://image.tmdb.org/t/p"
    private val recommendationSlots = Semaphore(8)

    /// IMDb ids recommended for [imdbId], ordered with the seed title's original language first.
    /// The edge supplies the TMDB key; each candidate is mapped back to IMDb concurrently so every
    /// returned id opens the normal engine-backed detail and stream path.
    suspend fun recommendations(imdbId: String, type: MediaType, current: () -> Boolean): List<String> {
        if (!imdbId.startsWith("tt") || !current()) return emptyList()
        val media = mediaPath(type)
        val found = getJson("/find/$imdbId?external_source=imdb_id", permitted = current) ?: return emptyList()
        val resultsKey = if (media == "tv") "tv_results" else "movie_results"
        val seeds = found.optJSONArray(resultsKey) ?: return emptyList()
        if (seeds.length() != 1 || !current()) return emptyList()
        val seed = seeds.optJSONObject(0) ?: return emptyList()
        if (seed.has("media_type") && seed.opt("media_type") != media) return emptyList()
        val tmdbId = (seed.opt("id") as? Int)?.takeIf { it > 0 } ?: return emptyList()
        val seedLanguage = seed.optStringOrNull("original_language")
        val results = getJson("/$media/$tmdbId/recommendations", permitted = current)?.optJSONArray("results")
            ?: return emptyList()
        val ranked = buildList {
            for (index in 0 until results.length()) {
                val item = results.optJSONObject(index) ?: continue
                val id = (item.opt("id") as? Int)?.takeIf { it > 0 } ?: continue
                if (item.has("media_type") && item.opt("media_type") != media) continue
                add(Triple(index, item.optStringOrNull("original_language") == seedLanguage, id))
            }
        }.sortedWith(compareByDescending<Triple<Int, Boolean, Int>> { it.second }.thenBy { it.first })
            .take(MAX_RECOMMENDATIONS)

        return coroutineScope {
            ranked.mapIndexed { outputIndex, (_, _, id) ->
                async {
                    recommendationSlots.withPermit {
                        if (!current()) return@withPermit null
                        val external = getJson("/$media/$id/external_ids", permitted = current)
                        if (external?.opt("id") != id) return@withPermit null
                        val imdb = external.optStringOrNull("imdb_id")
                        if (imdb?.startsWith("tt") == true) outputIndex to imdb else null
                    }
                }
            }.awaitAll().filterNotNull().sortedBy { it.first }.map { it.second }
        }
    }

    /// Full cast with character names + headshots for the detail page's cast rail, resolved from an IMDb
    /// id. Keep the verified title alias from the existing lookup for local comparisons.
    internal suspend fun credits(
        imdbId: String, type: MediaType, onOverview: ((String?) -> Unit)? = null,
    ): CastCredits {
        if (!imdbId.startsWith("tt")) return CastCredits()
        val media = mediaPath(type)
        val found = getJson("/find/$imdbId?external_source=imdb_id") ?: return CastCredits()
        val tmdbId = creditTitle(found, media) ?: return CastCredits()
        onOverview?.invoke(creditOverview(found, media))
        val path = if (media == "tv") "/tv/$tmdbId/aggregate_credits" else "/movie/$tmdbId/credits"
        return castSheet(tmdbId, getJson(path))
    }

    internal fun creditTitle(found: JSONObject, media: String): Int? {
        val rows = found.optJSONArray(if (media == "tv") "tv_results" else "movie_results") ?: return null
        if (rows.length() != 1) return null
        val row = rows.optJSONObject(0) ?: return null
        if (row.has("media_type") && row.opt("media_type") != media) return null
        return (row.opt("id") as? Int)?.takeIf { it > 0 }
    }

    private val performanceRoles = setOf("acting", "actor", "actress", "voice", "voice actor", "voice actress", "cast")

    // known_for_department describes the person. Only the actual credit can disqualify a role.
    internal fun performance(entry: JSONObject): Boolean =
        (!entry.has("job") || (entry.opt("job") as? String)?.trim()?.lowercase() in performanceRoles) &&
            (!entry.has("department") || (entry.opt("department") as? String)?.trim()?.lowercase() in performanceRoles)

    internal fun castSheet(tmdbId: Int, payload: JSONObject?): CastCredits {
        if (payload?.opt("id") != tmdbId) return CastCredits(tmdbId)
        val cast = payload.optJSONArray("cast") ?: return CastCredits(tmdbId)
        val members = linkedMapOf<Int, CastMember>()
        val roles = mutableMapOf<Int, MutableSet<String>>()
        for (i in 0 until cast.length()) {
            val entry = cast.optJSONObject(i) ?: continue
            if (!performance(entry)) continue
            val id = (entry.opt("id") as? Int)?.takeIf { it > 0 } ?: continue
            val name = creditText(entry.opt("name")) ?: continue
            if (id !in members) {
                val profile = entry.optStringOrNull("profile_path")?.let { "$IMAGE_BASE/w185$it" }
                members[id] = CastMember(id, name, null, profile)
            }
            roles.getOrPut(id) { linkedSetOf() }.addAll(entry.creditRoles())
        }
        return CastCredits(tmdbId, members.values.map { it.copy(character = roles[it.id]?.roleLabel()) })
    }

    /// TMDB's overview for a title, resolved from an IMDb id off the keyless edge (the `/find` result's
    /// `overview`), used as the detail synopsis fallback when the engine meta carries no `description`
    /// (a brand-new / hub-seeded `tt` Cinemeta does not know yet). Ported from the overview half of Apple
    /// `TMDBClient.credits` (which rides the overview alongside the cast). null on a non-`tt` id, no match,
    /// no overview, or any transport error, so the caller simply shows no synopsis.
    suspend fun overview(imdbId: String, type: MediaType): String? {
        if (!imdbId.startsWith("tt")) return null
        val media = mediaPath(type)
        val found = getJson("/find/$imdbId?external_source=imdb_id") ?: return null
        return creditOverview(found, media)
    }

    internal fun creditOverview(found: JSONObject, media: String): String? {
        creditTitle(found, media) ?: return null
        val rows = found.optJSONArray(if (media == "tv") "tv_results" else "movie_results")
        val text = rows?.optJSONObject(0)?.opt("overview") as? String ?: return null
        return text.trim().takeIf { it.isNotEmpty() && !it.equals("null", ignoreCase = true) }
    }

    /// Full person record via `/person/{id}` for the Person page header, ported from
    /// `TMDBClient.person(id:)`. [id] is the TMDB person id a [CastMember] carries. null on a
    /// non-positive id (a name-only fallback tile has no person), no match, or any error.
    suspend fun person(id: Int): PersonDetail? {
        if (id <= 0) return null
        val obj = getJson("/person/$id") ?: return null
        val name = obj.optStringOrNull("name") ?: return null
        return PersonDetail(
            name = name,
            biography = obj.optStringOrNull("biography"),
            birthday = prettyDate(obj.optStringOrNull("birthday")),
            placeOfBirth = obj.optStringOrNull("place_of_birth"),
            profileUrl = obj.optStringOrNull("profile_path")?.let { "$IMAGE_BASE/w342$it" },
            knownForDepartment = obj.optStringOrNull("known_for_department"),
            imdbId = obj.optStringOrNull("imdb_id"),
            birthdayIso = obj.optStringOrNull("birthday"),
            deathdayIso = obj.optStringOrNull("deathday"),
        )
    }

    /// A person's filmography via `/person/{id}/combined_credits`, mapped onto the same [MetaItem] cards
    /// the hub rails use (id = "tmdb:<id>", type from `media_type`, poster from `poster_path`). Ported
    /// from `TMDBClient.personCredits(id:)`: deduped by id, entries with no poster or title dropped,
    /// sorted newest first (undated last), then by popularity. [] on a non-positive id or any error.
    suspend fun personCredits(id: Int): List<MetaItem> {
        if (id <= 0) return emptyList()
        val obj = getJson("/person/$id/combined_credits") ?: return emptyList()
        return creditItems(id, obj)
    }

    internal fun creditItems(id: Int, obj: JSONObject): List<MetaItem> {
        if (id <= 0 || obj.opt("id") != id) return emptyList()
        val cast = obj.optJSONArray("cast") ?: return emptyList()
        val seen = HashSet<String>()
        data class Ranked(val item: MetaItem, val popularity: Double, val date: String)
        val ranked = ArrayList<Ranked>(cast.length())
        for (i in 0 until cast.length()) {
            val entry = cast.optJSONObject(i) ?: continue
            val tid = (entry.opt("id") as? Int)?.takeIf { it > 0 } ?: continue
            val media = entry.optStringOrNull("media_type") ?: continue
            if (media != "movie" && media != "tv") continue
            val name = (entry.optStringOrNull("title") ?: entry.optStringOrNull("name")) ?: continue
            val posterPath = entry.optStringOrNull("poster_path") ?: continue
            val cid = "tmdb:$tid"
            if (!seen.add("$media:$cid")) continue
            val date = entry.optStringOrNull("release_date") ?: entry.optStringOrNull("first_air_date") ?: ""
            ranked += Ranked(
                item = MetaItem(
                    id = cid,
                    type = if (media == "tv") MediaType.SERIES else MediaType.MOVIE,
                    name = name,
                    poster = "$IMAGE_BASE/w342$posterPath",
                    year = date.take(4).takeIf { it.length == 4 },
                    // The 16:9 backdrop for a landscape Poster Style.
                    background = entry.optStringOrNull("backdrop_path")?.let { "$IMAGE_BASE/w780$it" },
                ),
                popularity = entry.optDouble("popularity", 0.0),
                date = date,
            )
        }
        // Newest first (undated last), then the more popular, matching Apple's filmography order.
        return ranked
            .sortedWith(compareBy<Ranked> { it.date.isEmpty() }.thenByDescending { it.date }.thenByDescending { it.popularity })
            .map { it.item }
    }

    /// Season poster art for a series keyed by season number (0 = Specials), from `/tv/{id}`. Accepts a `tt` id
    /// (resolved through `/find`) or `tmdb:<id>`; anything else, a miss or an error gives an empty map and the
    /// season selector falls back to the series poster. Mirrors Apple `TMDBClient.seasonPosters(metaID:)`.
    suspend fun seasonPosters(metaId: String): Map<Int, String> {
        val tvId = when {
            metaId.startsWith("tmdb:") -> metaId.removePrefix("tmdb:").toIntOrNull()
            metaId.startsWith("tt") -> getJson("/find/$metaId?external_source=imdb_id")
                ?.optJSONArray("tv_results")?.optJSONObject(0)?.optInt("id", 0)?.takeIf { it > 0 }
            else -> null
        } ?: return emptyMap()
        val seasons = getJson("/tv/$tvId")?.optJSONArray("seasons") ?: return emptyMap()
        val posters = HashMap<Int, String>()
        for (i in 0 until seasons.length()) {
            val season = seasons.optJSONObject(i) ?: continue
            val number = season.optInt("season_number", -1).takeIf { it >= 0 } ?: continue
            val path = season.optStringOrNull("poster_path") ?: continue
            posters[number] = "$IMAGE_BASE/w342$path"
        }
        return posters
    }

    /// People whose name matches [query], via /3/search/person through the keyless edge, most popular first,
    /// ported from Apple `TMDBClient.searchPeople`. Only people with a photo or a known-for credit are kept
    /// (bare name collisions are noise). Each is a [CastMember] whose `character` line carries the department
    /// TMDB best knows them for, so the cast tiles render a result unchanged. Fail-soft: empty.
    suspend fun searchPeople(query: String, limit: Int = 20): List<CastMember> {
        val trimmed = query.trim()
        if (trimmed.length < 2) return emptyList()
        val encoded = URLEncoder.encode(trimmed, "UTF-8").replace("+", "%20")
        val results = getJson("/search/person?query=$encoded&include_adult=false")
            ?.optJSONArray("results") ?: return emptyList()
        return peopleResults(results, limit)
    }

    /// The /search/person `results` array as ranked people: a real id and name, a photo or a known-for
    /// credit, most popular first, at most [limit].
    internal fun peopleResults(results: JSONArray, limit: Int): List<CastMember> {
        val ranked = ArrayList<Pair<CastMember, Double>>()
        for (i in 0 until results.length()) {
            val entry = results.optJSONObject(i) ?: continue
            val id = entry.optInt("id", 0).takeIf { it > 0 } ?: continue
            val name = entry.optStringOrNull("name") ?: continue
            val profile = entry.optStringOrNull("profile_path")?.let { "$IMAGE_BASE/w185$it" }
            val knownFor = entry.optJSONArray("known_for")?.length() ?: 0
            if (profile == null && knownFor == 0) continue
            val person = CastMember(id, name, entry.optStringOrNull("known_for_department"), profile)
            ranked += person to entry.optDouble("popularity", 0.0)
        }
        return ranked.sortedByDescending { it.second }.take(limit).map { it.first }
    }

    /// Resolve a filmography card's catalog id to an IMDb `tt` id before opening its detail, ported from
    /// `TMDBClient.imdbID(forCatalogID:type:)`. A `tt` id passes straight through; a `tmdb:<n>` id is
    /// resolved via `/external_ids` (the hub type guess can be wrong, so try the guessed media then the
    /// other -- external_ids is authoritative). Cinemeta meta + stream add-ons key on the `tt` id, so
    /// resolving BEFORE opening is what gives the pushed detail its hero, ratings, and sources. null on
    /// any failure -> the caller falls back to opening the unresolved id (a sparser but non-crashing page).
    suspend fun imdbId(forCatalogId: String, type: MediaType): String? {
        if (forCatalogId.startsWith("tt")) return forCatalogId
        val tmdbNumber = when {
            forCatalogId.startsWith("tmdb:") -> forCatalogId.removePrefix("tmdb:").toIntOrNull()
            else -> forCatalogId.toIntOrNull()
        } ?: return null
        val primary = mediaPath(type)
        val secondary = if (primary == "tv") "movie" else "tv"
        for (media in listOf(primary, secondary)) {
            val ext = getJson("/$media/$tmdbNumber/external_ids") ?: continue
            val imdb = ext.optStringOrNull("imdb_id")
            if (imdb != null && imdb.startsWith("tt")) return imdb
        }
        return null
    }

    /** History must resolve in the exact namespace supplied by the current viewer. */
    internal suspend fun recommendationSeed(id: String, type: MediaType, current: () -> Boolean): String? {
        if ((type != MediaType.MOVIE && type != MediaType.SERIES) || !current()) return null
        val number = id.removePrefix("tmdb:").toIntOrNull()?.takeIf { it > 0 } ?: return null
        val result = getJson("/${mediaPath(type)}/$number/external_ids", permitted = current) ?: return null
        if (result.opt("id") != number) return null
        return result.opt("imdb_id") as? String
    }

    private fun mediaPath(type: MediaType): String = if (type == MediaType.SERIES) "tv" else "movie"

    /// GET [path] off the keyless edge and decode a JSON object. Signs the request via [VortXEdgeAuth]
    /// (stamped after the method + URL are set, before the connection opens, per the signer's contract).
    /// Runs on [Dispatchers.IO]; a non-200 or any transport error resolves to null so every caller stays
    /// fail-soft. [path] is a leading-slash TMDB path (`/person/123`), appended to the `/3` edge base.
    private suspend fun getJson(path: String, permitted: (() -> Boolean)? = null): JSONObject? = withContext(Dispatchers.IO) {
        var connection: HttpURLConnection? = null
        try {
            val url = URL(EDGE_BASE + path)
            connection = (url.openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                if (permitted != null) instanceFollowRedirects = false
                connectTimeout = TIMEOUT_MS
                readTimeout = TIMEOUT_MS
                useCaches = false
            }
            // Stamp X-VX-* for the gated catalogs host (no-op for any other host), right before send.
            VortXEdgeAuth.sign(connection)
            if (permitted?.invoke() == false || connection.responseCode != 200) return@withContext null
            val text = connection.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            runCatching { JSONObject(text) }.getOrNull()
        } catch (_: IOException) {
            null
        } finally {
            connection?.disconnect()
        }
    }

    /// ISO `yyyy-MM-dd` -> a medium localized date ("Mar 1, 1970"), mirroring the Apple `prettyDate`.
    /// null for a null/blank/unparseable value, so the header's born line simply omits it.
    private fun prettyDate(iso: String?): String? {
        if (iso.isNullOrBlank()) return null
        val parser = SimpleDateFormat("yyyy-MM-dd", Locale.US)
        val date = runCatching { parser.parse(iso.take(10)) }.getOrNull() ?: return null
        return DateFormat.getDateInstance(DateFormat.MEDIUM, Locale.getDefault()).format(date)
    }

    /// Like `optString` but null (not "") for a missing or JSON-null value, matching the codebase's
    /// existing `optStringOrNull` helpers (EngineState / DebridResolver) so optional fields stay absent.
    private fun JSONObject.optStringOrNull(key: String): String? {
        if (!has(key) || isNull(key)) return null
        return optString(key).ifBlank { null }
    }

    private const val MAX_RECOMMENDATIONS = 12
}
