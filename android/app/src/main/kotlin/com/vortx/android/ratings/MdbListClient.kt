package com.vortx.android.ratings

import com.vortx.android.imports.MdbListHttpResponse
import com.vortx.android.imports.MdbListResult
import com.vortx.android.imports.MdbListTransport
import com.vortx.android.imports.MdbListUserLists
import com.vortx.android.integrations.NativeProviderAccess
import com.vortx.android.metadata.MetadataProviderKeys
import com.vortx.android.profile.ProfileStore
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import kotlin.math.roundToInt

/// Compact ratings from MDBList, used ONLY when the user has set their own MDBList key (Settings ›
/// Metadata keys, stored encrypted in [MetadataProviderKeys]). The Kotlin port of Apple
/// `app/SourcesShared/MDBListClient.ratings`, it fills the cross-provider scores (Rotten Tomatoes /
/// Metacritic) the keyless [VortXRatingsClient] did not return, so most users still need no key at all.
///
/// SECURITY: the api key is the only untrusted input and it NEVER lands in the URL path -- it rides as a
/// percent-encoded `apikey` QUERY value ([URLEncoder]), while the imdb id is validated (`tt` + digits) and
/// the media type is one of two literals, exactly like Apple's URLComponents construction. Fail-soft:
/// returns null when no key is set, the id is not a well-formed imdb id, or anything goes wrong, so the
/// detail ratings row simply keeps whatever the VortX service returned.
object MdbListClient {

    private const val HOST = "https://api.mdblist.com"
    private const val TIMEOUT_MS = 15_000

    /** One mounted title. Reuse only this credential's response across unrelated settings changes. */
    internal class DetailFill(private val imdbId: String, private val type: String, private val profile: String) {
        @Volatile private var previous: Pair<NativeProviderAccess.Guard, MdbListRatings?>? = null

        suspend fun load(revision: Long): MdbListRatings? = withContext(Dispatchers.IO) {
            try {
                loadCurrent(revision)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                null
            }
        }

        private fun loadCurrent(revision: Long): MdbListRatings? {
            fun unchanged(): Boolean {
                val viewer = ProfileStore.sharedOrNull()?.activeProfile?.value ?: return false
                return viewer.id == profile && !viewer.isKids && revision == MetadataProviderKeys.credentialRevision.value
            }
            if (!isImdbId(imdbId) || !unchanged()) return null
            previous?.let { if (NativeProviderAccess.current(it.first)) return it.second }
            previous = null
            val slot = MetadataProviderKeys.Slot.MDBLIST.syncKey
            val guard = NativeProviderAccess.capture(setOf(slot)) {}?.first ?: return null
            val raw = NativeProviderAccess.read(guard.keys, guard.owner)?.values?.get(slot)
            val key = (MdbListUserLists.usableKey(raw) as? MdbListResult.Success)?.value
                ?: return null
            val mediaType = if (type == "series") "show" else "movie"
            val url = "$HOST/imdb/$mediaType/$imdbId?apikey=${URLEncoder.encode(key, "UTF-8")}"
            if (!unchanged() || !NativeProviderAccess.current(guard)) return null
            val scores = getJson(url)?.let(::parseRatings)
            if (!unchanged() || !NativeProviderAccess.current(guard)) return null
            previous = guard to scores
            return scores
        }
    }

    private fun parseRatings(root: JSONObject): MdbListRatings? {
        val entries = root.optJSONArray("ratings") ?: return null

        val bySource = HashMap<String, Double>()
        for (i in 0 until entries.length()) {
            val entry = entries.optJSONObject(i) ?: continue
            val source = entry.optString("source").takeIf { it.isNotEmpty() } ?: continue
            val value = numeric(entry, "value") ?: continue
            bySource[source] = value
        }
        // MDBList source keys: imdb / tomatoes / metacritic / tmdb (RT is "tomatoes", NOT "rt"), matching the
        // Apple client's `bySource["tomatoes"]` read. RT/MC/TMDB round to an Int like the VortX service does.
        val ratings = MdbListRatings(
            imdb = bySource["imdb"],
            rottenTomatoes = bySource["tomatoes"]?.roundToInt(),
            metacritic = bySource["metacritic"]?.roundToInt(),
            tmdb = bySource["tmdb"]?.roundToInt(),
            rtAudience = (bySource["popcorn"] ?: bySource["audience"])?.roundToInt(),
            letterboxd = bySource["letterboxd"]?.let { RatingsFormat.scaled(it, 5.0) },
            trakt = bySource["trakt"]?.let { if (it <= 10) it * 10 else it }?.roundToInt(),
            mal = bySource["myanimelist"]?.let { RatingsFormat.scaled(it, 10.0) },
        )
        return if (ratings.hasAny) ratings else null
    }

    /// True for a well-formed IMDb id ("tt" + one or more digits), so a value with an odd shape or
    /// query-breaking characters never reaches the composed URL. Mirrors Apple `MDBListClient.isImdbID`.
    private fun isImdbId(id: String): Boolean {
        if (!id.startsWith("tt")) return false
        val digits = id.drop(2)
        return digits.isNotEmpty() && digits.all { it in '0'..'9' }
    }

    /// A numeric JSON field (Int or Double) as a Double, or null when absent / non-numeric. MDBList sends
    /// ratings as JSON numbers; mirrors Apple `MDBListClient.numeric`.
    private fun numeric(obj: JSONObject, key: String): Double? {
        if (!obj.has(key) || obj.isNull(key)) return null
        return (obj.opt(key) as? Number)?.toDouble()
    }

    /// GET [urlString] and decode a JSON object. Runs on [Dispatchers.IO]; a non-200 or any transport error
    /// resolves to null so every caller stays fail-soft.
    private fun getJson(urlString: String): JSONObject? {
        var connection: HttpURLConnection? = null
        return try {
            connection = (URL(urlString).openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                connectTimeout = TIMEOUT_MS
                readTimeout = TIMEOUT_MS
                useCaches = false
                instanceFollowRedirects = false
                setRequestProperty("accept", "application/json")
            }
            if (connection.responseCode != 200) return null
            val text = connection.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            runCatching { JSONObject(text) }.getOrNull()
        } catch (_: IOException) {
            null
        } finally {
            connection?.disconnect()
        }
    }

    /**
     * The production transport for the viewer's own lists ([com.vortx.android.imports.MdbListUserLists]). Only
     * `https://api.mdblist.com` is ever asked, redirects are refused so the key in the query can never follow one
     * to another host, nothing is cached, and the body is read up to a hard cap. A transport failure throws an
     * [IOException], which the caller reports as a network failure. The key is never logged.
     */
    internal val userListsTransport: MdbListTransport = MdbListTransport { url -> getForUserLists(url) }

    private suspend fun getForUserLists(url: String): MdbListHttpResponse = withContext(Dispatchers.IO) {
        if (!MdbListUserLists.isMdbListApi(url)) throw IOException("refused a non MDBList address")
        val connection = (URL(url).openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            connectTimeout = TIMEOUT_MS
            readTimeout = TIMEOUT_MS
            useCaches = false
            instanceFollowRedirects = false
            setRequestProperty("Accept", "application/json")
        }
        try {
            val status = connection.responseCode
            val stream = if (status in 200..299) connection.inputStream else connection.errorStream
            val body = stream?.bufferedReader(Charsets.UTF_8)?.use { reader ->
                val buffer = CharArray(8 * 1024)
                val out = StringBuilder()
                while (out.length <= MdbListUserLists.MAX_RESPONSE_CHARS) {
                    val read = reader.read(buffer)
                    if (read < 0) break
                    out.append(buffer, 0, read)
                }
                out.toString()
            }.orEmpty()
            val headers = connection.headerFields
                .filterKeys { it != null }
                .mapNotNull { (name, values) -> values.firstOrNull()?.let { name to it } }
                .toMap()
            MdbListHttpResponse(status, headers, body)
        } finally {
            connection.disconnect()
        }
    }
}
