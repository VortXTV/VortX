package com.vortx.android.metadata

import android.content.Context
import com.vortx.android.config.RemoteConfig
import com.vortx.android.metadata.LocalizedMetadataCache.Viewer
import com.vortx.android.metadata.LocalizedMetadataStore.LocalizedMeta
import com.vortx.android.net.VortXEdgeAuth
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.prefs.AppLanguage
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.util.Locale

/** Positive public artwork belongs to a language and title. Outstanding work and retry
 * decisions expire with the viewer that requested them. All mutations use the store's monitor. */
internal class LocalizedMetadataCache(
    private val viewer: () -> Viewer?,
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000 },
) {
    data class Viewer(val owner: PlaybackOwnerToken, val language: String, val revision: Long, val selection: Any) {
        fun key(id: String) = "$language|$id"
    }

    class Batch(val viewer: Viewer, val ids: List<String>) {
        var backfill: List<String>? = null
    }

    data class Result(val changed: Boolean, val backfill: List<String>)

    private val stored = MutableStateFlow<Map<String, LocalizedMeta>>(emptyMap())
    val entries = stored.asStateFlow()
    private var active: Viewer? = null
    private val pending = linkedSetOf<String>()
    private val retryAfter = linkedMapOf<String, Long>()
    private var reading: Batch? = null

    fun current(expected: Viewer) = expected.owner.isActive && expected == viewer()

    fun enqueue(expected: Viewer, ids: List<String>): Boolean {
        if (!current(expected)) return false
        if (active != expected) {
            pending.clear()
            retryAfter.clear()
            reading = null
            active = expected
        }
        val now = nowMs()
        var added = false
        for (id in ids) {
            if (pending.size == CAP) break
            if (expected.key(id) in stored.value || reading?.let { it.backfill == null && id in it.ids } == true ||
                retryAfter[id]?.let { it > now } == true) continue
            if (pending.add(id)) added = true
        }
        return added
    }

    fun take(): Batch? {
        val owner = active ?: return null
        if (!current(owner)) {
            pending.clear()
            return null
        }
        val ids = pending.take(60)
        if (ids.isEmpty()) return null
        pending.removeAll(ids.toSet())
        return Batch(owner, ids).also { reading = it }
    }

    fun finish(batch: Batch): Boolean {
        if (reading === batch) reading = null
        return pending.isNotEmpty()
    }

    // Only an explicit null or a well-formed empty row is a confirmed miss. A partial reply
    // may contain valid neighbours. Never use a malformed or absent row to authorize a backfill.
    fun receive(batch: Batch, response: JSONObject?): Result? {
        if (reading !== batch || batch.backfill != null || !current(batch.viewer)) return null
        val items = response?.optJSONObject("items")
        val hits = mutableMapOf<String, LocalizedMeta>()
        val misses = mutableListOf<String>()
        val now = nowMs()
        for (id in batch.ids) {
            val raw = items?.opt(id)
            val row = parse(raw)
            if (row != null && !row.isEmpty) {
                hits[batch.viewer.key(id)] = row
                retryAfter.remove(id)
            } else {
                val confirmed = raw === JSONObject.NULL || row != null
                retryAfter[id] = now + if (confirmed) 3_600_000L else 30_000L
                if (confirmed && misses.size < 8) misses.add(id)
            }
        }
        while (retryAfter.size > CAP) retryAfter.remove(retryAfter.keys.first())
        if (!current(batch.viewer)) return null
        batch.backfill = misses
        if (hits.isNotEmpty()) publish(hits)
        return Result(hits.isNotEmpty(), misses)
    }

    fun backfill(batch: Batch, items: Map<String, LocalizedMeta>): Boolean {
        val allowed = batch.backfill ?: return false
        if (reading !== batch || !current(batch.viewer) || items.isEmpty() ||
            items.any { (id, value) -> id !in allowed || value.isEmpty }) return false
        batch.backfill = emptyList()
        items.keys.forEach { retryAfter.remove(it) }
        publish(items.mapKeys { batch.viewer.key(it.key) })
        return true
    }

    private fun publish(updates: Map<String, LocalizedMeta>) {
        val merged = LinkedHashMap(stored.value)
        merged.putAll(updates)
        while (merged.size > CAP) merged.remove(merged.keys.first())
        stored.value = merged
    }

    private fun parse(raw: Any?): LocalizedMeta? {
        val row = raw as? JSONObject ?: return null
        if (fields.none(row::has) || fields.any { row.has(it) && row.opt(it) !is String }) return null
        return LocalizedMeta(row.optString("title", ""), row.optString("posterPath", ""), row.optString("logoPath", ""))
    }

    fun restore(snapshot: JSONObject) {
        val saved = mutableMapOf<String, LocalizedMeta>()
        for (key in snapshot.keys().asSequence().take(CAP)) {
            val row = parse(snapshot.opt(key)) ?: continue
            if (!row.isEmpty) saved[key] = row
        }
        // A fresh response may have completed during disk hydration.
        synchronized(this) {
            saved.keys.removeAll(stored.value.keys)
            saved.putAll(stored.value)
            while (saved.size > CAP) saved.remove(saved.keys.first())
            stored.value = saved
        }
    }

    fun snapshot() = JSONObject().also { out ->
        for ((key, row) in stored.value) {
            if (!row.isEmpty) out.put(key, JSONObject().put("title", row.title)
                .put("posterPath", row.posterPath).put("logoPath", row.logoPath))
        }
    }

    private companion object {
        const val CAP = 4_000
        val fields = listOf("title", "posterPath", "logoPath")
    }
}

/**
 * Discover pack, part 1 (Android side): localized TITLE + POSTER + LOGO in the user's language across every
 * catalog, the Kotlin port of Apple `app/SourcesShared/LocalizedMetadata.swift`. The engine / add-ons send
 * whatever title + art they have (usually English); this store OVERRIDES the display values with a localized
 * entry looked up by imdb/tmdb id + the user's language from the shared VortX pool worker
 * (catalogs.vortx.tv /meta/l10n), self-seeded from users who have their own TMDB key.
 *
 * Fallback chain (server + client agree): user-language localized -> textless/international art -> original
 * (whatever the add-on sent). NEVER blank: a miss returns null and the view keeps the add-on value.
 *
 * Gating: off unless the resolved app language is non-English (English needs no override) AND the fleet flag
 * `features.localizedMetadata` is on (baked true). English users and a remote `false` get today's behavior
 * and the subsystem never touches the network.
 *
 * Lookups are BATCHED (a hub screen's worth per request, capped by the worker at 60) and cached both in
 * memory (the observable [entries] map) and on disk (a title + two short paths is tiny + near-immutable). A
 * publish of the resolved map re-renders any observing view.
 */
object LocalizedMetadataStore {

    /** A pooled localized entry for one title (any field may be empty). Apple `LocalizedMeta`. */
    data class LocalizedMeta(val title: String, val posterPath: String, val logoPath: String) {
        val localizedTitle: String? get() = title.ifEmpty { null }
        val posterURL: String? get() = posterPath.ifEmpty { null }?.let { "https://image.tmdb.org/t/p/w342$it" }
        val logoURL: String? get() = logoPath.ifEmpty { null }?.let { "https://image.tmdb.org/t/p/w500$it" }
        val isEmpty: Boolean get() = title.isEmpty() && posterPath.isEmpty() && logoPath.isEmpty()
    }

    private const val POOL_DEFAULT_BASE = "https://catalogs.vortx.tv"
    private const val DEBOUNCE_MS = 120L
    private const val TIMEOUT_MS = 12_000

    @Volatile private var appContext: Context? = null
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val cache = LocalizedMetadataCache(::captureViewer)
    val entries: StateFlow<Map<String, LocalizedMeta>> = cache.entries
    private var draining = false

    private fun captureViewer(): Viewer? {
        val owner = PlaybackOwnerEpoch.capture() ?: return null
        // Reopening the picker, locking or changing Kids access can retire a selection
        // without replacing the playback owner. Do not renew queued provider work.
        val profiles = ProfileStore.sharedOrNull() ?: return null
        val selection = profiles.preparedPlaybackAccess ?: return null
        val language = LocalizedMetadataLanguage.current(appContext)
        if (language.startsWith("en", ignoreCase = true) || !RemoteConfig.isFeatureOn("localizedMetadata", true)) return null
        return Viewer(owner, language, MetadataProviderKeys.credentialRevision.value, selection)
            .takeIf { owner.isActive && profiles.preparedPlaybackAccess === selection }
    }

    /** Wire the process application context once and hydrate the disk cache. Idempotent. */
    fun init(context: Context) {
        appContext = context.applicationContext
        scope.launch { loadDiskCache() }
    }

    /** Off for English + when the fleet flag is off. Apple `isEnabled`. */
    val isEnabled: Boolean
        get() = !LocalizedMetadataLanguage.isEnglish(appContext) &&
            RemoteConfig.isFeatureOn("localizedMetadata", true)

    // MARK: reads (view-facing)

    /** The localized title for an id, or null to keep the add-on's own title. Also enqueues a resolve. */
    fun title(id: String): String? = read(id) { it.localizedTitle }

    /** The localized poster URL for an id, or null to keep the add-on's own poster. */
    fun poster(id: String): String? = read(id) { it.posterURL }

    /** The localized logo URL for an id, or null to keep the add-on's own logo. */
    fun logo(id: String): String? = read(id) { it.logoURL }

    private inline fun read(id: String, project: (LocalizedMeta) -> String?): String? {
        if (!isResolvableID(id)) return null
        val viewer = captureViewer() ?: return null
        val row = entries.value[viewer.key(id)]
        if (row == null) request(viewer, listOf(id))
        return row?.let(project)
    }

    fun resolve(ids: List<String>) {
        val viewer = captureViewer() ?: return
        request(viewer, ids.filter(::isResolvableID))
    }

    // A single draining worker bounds both the pool requests and the optional backfill.
    // The monitor protects queue transitions only. No I/O or suspension occurs under it.
    private fun request(viewer: Viewer, ids: List<String>) = synchronized(cache) {
        if (cache.enqueue(viewer, ids) && !draining) {
            draining = true
            scope.launch {
                delay(DEBOUNCE_MS)
                flush()
            }
        }
    }

    private suspend fun flush() {
        val batch = synchronized(cache) {
            cache.take() ?: run { draining = false; return }
        }
        try {
            val viewer = batch.viewer
            val url = "$POOL_DEFAULT_BASE/meta/l10n?ids=" + enc(batch.ids.joinToString(",")) + "&lang=" + enc(viewer.language)
            val response = getSigned(url, viewer)
            val result = synchronized(cache) { cache.receive(batch, response) } ?: return
            if (result.changed) saveDiskCache()
            if (result.backfill.isNotEmpty()) backfillFromUserKey(batch, result.backfill)
        } finally {
            synchronized(cache) {
                draining = cache.finish(batch)
                if (draining) scope.launch { flush() }
            }
        }
    }

    private suspend fun backfillFromUserKey(batch: LocalizedMetadataCache.Batch, ids: List<String>) {
        val viewer = batch.viewer
        if (!cache.current(viewer)) return
        val key = ArtworkPreferences.tmdbKey() ?: return
        if (!cache.current(viewer)) return
        val results = withContext(Dispatchers.IO) {
            ids.map { id -> async { id to tmdbLocalized(id, viewer, key) } }.awaitAll()
        }
        val hits = results.mapNotNull { (id, row) -> row?.let { id to it } }.toMap()
        if (!synchronized(cache) { cache.backfill(batch, hits) }) return
        saveDiskCache()
        if (!cache.current(viewer)) return
        val contributions = JSONArray()
        for ((id, meta) in hits) {
            contributions.put(JSONObject().put("id", id).put("title", meta.title)
                .put("posterPath", meta.posterPath).put("logoPath", meta.logoPath))
        }
        val body = JSONObject().put("lang", viewer.language).put("items", contributions).toString().toByteArray(Charsets.UTF_8)
        postSigned("$POOL_DEFAULT_BASE/meta/l10n", body, viewer)
    }

    /** Localized title + language-matched poster + logo for one id from TMDB with the user's key. */
    private suspend fun tmdbLocalized(id: String, viewer: Viewer, key: String): LocalizedMeta? {
        if (!cache.current(viewer)) return null
        val base = viewer.language.substringBefore('-').lowercase(Locale.ROOT)
        val ref = tmdbRef(id, key, viewer) ?: return null
        val tmdbLang = tmdbLangForm(viewer.language)
        // SECURITY: this URL carries the user's TMDB key as api_key=. Never logged verbatim.
        val url = "https://api.themoviedb.org/3/${ref.first}/${ref.second}" +
            "?api_key=${enc(key)}&language=${enc(tmdbLang)}" +
            "&append_to_response=images&include_image_language=${enc("$base,null,en")}"
        val obj = getJSON(url, viewer) ?: return null
        val title = if (ref.first == "tv") {
            obj.optString("name").ifEmpty { obj.optString("original_name") }
        } else {
            obj.optString("title").ifEmpty { obj.optString("original_title") }
        }
        val images = obj.optJSONObject("images")
        val poster = pickImagePath(images?.optJSONArray("posters"), base)
        val logo = pickImagePath(images?.optJSONArray("logos"), base)
        val meta = LocalizedMeta(title, poster, logo)
        return if (meta.isEmpty) null else meta
    }

    /** Resolve an app id (`tt...` / `tmdb:movie:123`) to a TMDB (kind, numeric id) with the user's key. */
    private suspend fun tmdbRef(id: String, key: String, viewer: Viewer): Pair<String, String>? {
        if (id.startsWith("tmdb:")) {
            val parts = id.split(":")
            if (parts.size == 3) parts[2].toIntOrNull()?.let { return parts[1] to it.toString() }
            return null
        }
        if (!id.startsWith("tt")) return null
        val obj = getJSON("https://api.themoviedb.org/3/find/$id?external_source=imdb_id&api_key=${enc(key)}", viewer)
            ?: return null
        obj.optJSONArray("movie_results")?.optJSONObject(0)?.let {
            if (it.has("id")) return "movie" to it.optInt("id").toString()
        }
        obj.optJSONArray("tv_results")?.optJSONObject(0)?.let {
            if (it.has("id")) return "tv" to it.optInt("id").toString()
        }
        return null
    }

    // MARK: HTTP

    private suspend fun getSigned(urlString: String, viewer: Viewer): JSONObject? = withContext(Dispatchers.IO) {
        var connection: HttpURLConnection? = null
        try {
            connection = (URL(urlString).openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                connectTimeout = TIMEOUT_MS
                readTimeout = TIMEOUT_MS
                useCaches = false   // the pool edge caches; we cache on disk ourselves
            }
            VortXEdgeAuth.sign(connection)
            if (!cache.current(viewer) || connection.responseCode != 200) return@withContext null
            val text = connection.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            runCatching { JSONObject(text) }.getOrNull()
        } catch (_: IOException) {
            null
        } finally {
            connection?.disconnect()
        }
    }

    private suspend fun postSigned(urlString: String, body: ByteArray, viewer: Viewer) = withContext(Dispatchers.IO) {
        var connection: HttpURLConnection? = null
        try {
            val url = URL(urlString)
            connection = (url.openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = TIMEOUT_MS
                readTimeout = TIMEOUT_MS
                doOutput = true
                useCaches = false
                setRequestProperty("Content-Type", "application/json")
            }
            // Body-bound signing (Apple `signIncludingBody`): stamp X-VX-Ts/Kid/Body/Sig for the gated host.
            VortXEdgeAuth.signingHeadersIncludingBody("POST", url, body)?.let { h ->
                connection.setRequestProperty(VortXEdgeAuth.tsHeaderName(), h.ts)
                connection.setRequestProperty(VortXEdgeAuth.kidHeaderName(), h.kid)
                connection.setRequestProperty(VortXEdgeAuth.bodyHeaderName(), h.bodyHash)
                connection.setRequestProperty(VortXEdgeAuth.sigHeaderName(), h.sig)
            }
            if (!cache.current(viewer)) return@withContext
            connection.outputStream.use { it.write(body) }
            connection.responseCode   // drain; result is ignored (fail-soft)
        } catch (_: IOException) {
            // fail-soft: the local entry already applied; the pool just isn't seeded from this client
        } finally {
            connection?.disconnect()
        }
        Unit
    }

    private suspend fun getJSON(urlString: String, viewer: Viewer): JSONObject? = withContext(Dispatchers.IO) {
        var connection: HttpURLConnection? = null
        try {
            connection = (URL(urlString).openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                connectTimeout = TIMEOUT_MS
                readTimeout = TIMEOUT_MS
                useCaches = false
            }
            if (!cache.current(viewer) || connection.responseCode != 200) return@withContext null
            val text = connection.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            runCatching { JSONObject(text) }.getOrNull()
        } catch (_: IOException) {
            null
        } finally {
            connection?.disconnect()
        }
    }

    // MARK: helpers

    private fun isResolvableID(id: String): Boolean =
        id.startsWith("tt") || id.startsWith("tmdb:movie:") || id.startsWith("tmdb:tv:")

    private fun enc(value: String): String =
        runCatching { URLEncoder.encode(value, "UTF-8").replace("+", "%20") }.getOrDefault(value)

    /** Map an app language code to TMDB's `language=` form. Apple `tmdbLangForm`. */
    private fun tmdbLangForm(code: String): String = when (code) {
        "zh-Hans" -> "zh-CN"
        "zh-Hant" -> "zh-TW"
        "pt-BR" -> "pt-BR"
        "pt-PT" -> "pt-PT"
        "fil" -> "tl"
        "nb" -> "no"
        else -> {
            val dash = code.indexOf('-')
            if (dash < 0) {
                code
            } else {
                val sub = code.substring(dash + 1)
                val baseStr = code.substring(0, dash).lowercase(Locale.ROOT)
                if (sub.length == 2) "$baseStr-${sub.uppercase(Locale.ROOT)}" else baseStr
            }
        }
    }

    /** Pick a TMDB image PATH: base-language, then textless, then English, then any, highest vote first. */
    private fun pickImagePath(list: JSONArray?, lang: String): String {
        if (list == null || list.length() == 0) return ""
        val rows = (0 until list.length()).mapNotNull { list.optJSONObject(it) }
            .filter { it.optString("file_path", "").isNotEmpty() }
        if (rows.isEmpty()) return ""
        fun isTextless(x: JSONObject) = !x.has("iso_639_1") || x.isNull("iso_639_1")
        val byLang = rows.filter { it.optString("iso_639_1") == lang }
        val textless = rows.filter { isTextless(it) }
        val byEnglish = rows.filter { it.optString("iso_639_1") == "en" }
        val pool = when {
            byLang.isNotEmpty() -> byLang
            textless.isNotEmpty() -> textless
            byEnglish.isNotEmpty() -> byEnglish
            else -> rows
        }
        val best = pool.maxByOrNull { it.optDouble("vote_average", 0.0) }
        return best?.optString("file_path", "") ?: ""
    }

    // MARK: disk cache

    private fun cacheFile(): File? = appContext?.let { File(it.cacheDir, "vortx-l10n-meta.json") }

    private fun loadDiskCache() {
        val file = cacheFile() ?: return
        if (!file.exists()) return
        val raw = runCatching { file.readText() }.getOrNull() ?: return
        val obj = runCatching { JSONObject(raw) }.getOrNull() ?: return
        cache.restore(obj)
    }

    private fun saveDiskCache() {
        val file = cacheFile() ?: return
        val obj = cache.snapshot()
        runCatching { file.writeText(obj.toString()) }
    }
}

/**
 * The single place the app resolves "which language does the user want localized metadata in", as a full
 * app-language code. Apple `LocalizedMetadataLanguage`. Priority: the pinned app UI language first, then the
 * first device language mapped onto a shipped app code, else "en".
 */
object LocalizedMetadataLanguage {

    fun current(context: Context?): String {
        context ?: return "en"
        AppLanguage.current(context)?.takeIf { it.isNotEmpty() }?.let { return canonical(it) }
        deviceLanguages(context).firstOrNull()?.let { return deviceToApp(it) }
        return "en"
    }

    fun isEnglish(context: Context?): Boolean = current(context).lowercase(Locale.ROOT).startsWith("en")

    fun baseCode(context: Context?): String {
        val c = current(context)
        return (if (c.contains("-")) c.substringBefore("-") else c).lowercase(Locale.ROOT)
    }

    private fun supportedCodes(): List<String> = AppLanguage.supported.map { it.first }

    private fun canonical(raw: String): String {
        val v = raw.trim()
        if (v.isEmpty()) return "en"
        return supportedCodes().firstOrNull { it.equals(v, ignoreCase = true) } ?: v
    }

    private fun deviceToApp(id: String): String {
        val trimmed = id.trim()
        supportedCodes().firstOrNull { it.equals(trimmed, ignoreCase = true) }?.let { return it }
        val base = Locale.forLanguageTag(trimmed).language.ifEmpty { trimmed.take(2) }.lowercase(Locale.ROOT)
        supportedCodes().firstOrNull { it.equals(base, ignoreCase = true) }?.let { return it }
        return base.ifEmpty { "en" }
    }

    private fun deviceLanguages(context: Context): List<String> {
        val locales = context.resources.configuration.locales
        return (0 until locales.size()).map { locales[it].toLanguageTag() }
    }
}
