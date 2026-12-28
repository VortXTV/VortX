package com.vortx.android.engine

import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.sources.CanonicalContentIdentity
import java.net.URI
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.time.TimeSource
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.first
import org.json.JSONArray
import org.json.JSONObject

internal const val MOVIE_FOCUS_DWELL_MS = 900L
internal const val MOVIE_FOCUS_BYTES = 256L * 1024
private const val RETAIN_MS = 20_000L
private const val CLICK_HANDOFF_MS = 1_500L
private const val PUBLIC_MANIFEST = "https://v3-cinemeta.strem.io/manifest.json"

/** Only the installed, unconfigured public description provider. A stream resource can mint a
 * single-use link. Never pre-read one, or let a head start change the winning description. */
internal fun movieDescriptionAddon(addons: List<VortxResourceAddon>): VortxResourceAddon? {
    val selected = addons.singleOrNull { it.transportUrl == PUBLIC_MANIFEST } ?: return null
    fun supportsMovie(value: JSONObject): Boolean {
        fun allowed(key: String, expected: String) = !value.has(key) ||
            value.optJSONArray(key)?.let { array -> (0 until array.length()).any { array.opt(it) == expected } } == true
        return allowed("types", "movie") && allowed("idPrefixes", "tt")
    }
    for (addon in addons) {
        val json = addon.manifestJson?.takeIf { it.length <= 64 * 1024 } ?: return null
        val manifest = JSONObject(json)
        val resources = manifest.optJSONArray("resources") ?: return null
        var metadata = false
        for (i in 0 until resources.length()) {
            val item = resources.opt(i)
            val name = item as? String ?: (item as? JSONObject)?.opt("name") as? String ?: return null
            if (name == "meta") {
                if (addon !== selected || item is JSONObject && !supportsMovie(item)) return null
                metadata = true
            }
        }
        if (addon === selected && (!metadata || !manifest.has("types") || !supportsMovie(manifest) ||
                manifest.opt("id") != "com.linvo.cinemeta" ||
                manifest.optJSONObject("behaviorHints")?.optBoolean("configurationRequired") == true)) return null
    }
    return selected
}

private val privateFields = setOf("stream", "streams", "headers", "requestheaders", "authorization", "auth",
    "credentials", "password", "apikey", "cookie", "cookies", "infohash", "nzburl", "magnet", "proxyheaders",
    "locator", "playback", "season", "episode", "episodeid", "fileidx", "signature", "bearer")
private val artwork = setOf("poster", "background", "logo", "thumbnail", "image", "photo")
private val imagePath = Regex("""(?i).*\.(?:jpg|jpeg|png|webp|avif)$""")
private fun publicLink(raw: String, image: Boolean, id: String): Boolean {
    val uri = URI(raw)
    if (uri.rawUserInfo != null || uri.rawFragment != null) return false
    if (!image && uri.scheme == "stremio" && uri.host == null && uri.path == "/search")
        return uri.rawQuery?.matches(Regex("search=[^&?=]{1,256}")) == true
    if (uri.scheme != "https" || uri.host == null || uri.rawQuery != null) return false
    if (image) return imagePath.matches(uri.path) || uri.host == "images.metahub.space" &&
        uri.path in setOf("/poster/medium/$id/img", "/background/big/$id/img", "/logo/medium/$id/img")
    return uri.host in setOf("imdb.com", "www.imdb.com") && uri.path.startsWith("/title/")
}
private val flags = setOf("live", "islive", "hasscheduledvideos", "draft", "isdraft", "private")

/** A response with embedded playback, private data or scheduling hints takes the ordinary path. */
private fun VortxResourceSnapshot.publicDescription(target: NativeProviderLeg): Boolean {
    val group = groups.singleOrNull() ?: return false
    if (request != target.request || group.status != "ready" || group.addonId != target.addon.id ||
        sourceUrls != mapOf(group.addonId to PUBLIC_MANIFEST) || (group.contentBytes ?: return false) > MOVIE_FOCUS_BYTES) return false
    val content = JSONObject(group.contentJson ?: return false)
    val movie = content.optJSONObject("meta") ?: return false
    if (content.length() != 1 || movie.opt("id") != request.id || movie.opt("type") != "movie" ||
        (movie.opt("name") as? String).isNullOrBlank()) return false
    fun public(value: Any?, depth: Int, parent: String = ""): Boolean {
        if (depth > 12) return false
        return when (value) {
            is JSONArray -> (0 until value.length()).all { public(value.opt(it), depth + 1, parent) }
            is JSONObject -> value.keys().asSequence().all { key ->
                val child = value.opt(key)
                val field = key.lowercase().replace("_", "").replace("-", "")
                when {
                    field in privateFields || field.endsWith("token") || field.endsWith("secret") -> false
                    field in flags -> child == false
                    field == "url" && parent == "links" && child is String -> publicLink(child, image = false, request.id)
                    field.endsWith("url") || field.endsWith("urls") -> false
                    field in artwork && child is String -> publicLink(child, image = true, request.id)
                    else -> public(child, depth + 1, field)
                }
            }
            is String -> !value.contains("://") && !value.startsWith("magnet:", ignoreCase = true)
            else -> true
        }
    }
    return public(movie, 0)
}

/** One non-publishing read per repository. The card owns it until an explicit click. Detail can
 * claim only that click and only for the original session, settings, source order and title. */
internal class FocusedMovieLookup(
    private val id: String,
    private val clock: TimeSource,
    private val allowed: () -> Boolean,
    private val pending: AtomicReference<FocusedMovieLookup?>,
    prepare: () -> Target?,
) : AutoCloseable {
    class Target(val session: VortxNativeSession, val owner: VortxNativeOwner, val update: Long,
                 val plan: MovieInstallationPlan, val leg: NativeProviderLeg?, val stillMounted: () -> Boolean)
    private val mount = PlaybackOwnerEpoch.capture()
    private val start = clock.markNow()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    @Volatile private var clicked = false
    @Volatile private var started = false
    @Volatile private var target: Target? = null
    @Volatile private var retired = false
    @Volatile private var response: VortxResourceSnapshot? = null
    // Keep no payload in the completed Deferred. Expiry clears both the page and the plan even
    // if the card stays on screen and holds its handle for longer.
    private val result = scope.async<Unit>(start = CoroutineStart.LAZY) {
        try {
            if (!valid() || CanonicalContentIdentity.imdb(id) == null || id.none { it in '1'..'9' }) return@async
            val prepared = prepare() ?: return@async
            if (!valid() || !prepared.stillMounted()) return@async
            synchronized(this@FocusedMovieLookup) {
                if (retired) return@async
                target = prepared
            }
            scope.launch {
                prepared.session.updates.first { it != prepared.update }
                retire()
            }
            val leg = prepared.leg ?: return@async
            val page = prepared.session.focusedMovieRead(prepared.owner, leg, current = {
                valid() && prepared.stillMounted() && prepared.session.updates.value == prepared.update
            }) {
                synchronized(this@FocusedMovieLookup) {
                    check(!retired && !clicked)
                    started = true
                }
            }
            if (valid() && prepared.stillMounted() && page.publicDescription(leg)) {
                synchronized(this@FocusedMovieLookup) { if (!retired) response = page }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // Failure is a miss. The ordinary lookup keeps its full budget.
        } catch (_: LinkageError) {
            // Leave runtime availability reporting to the explicit route.
        }
    }

    init {
        pending.getAndSet(this)?.retire()
        scope.launch { delay(RETAIN_MS); retire() }
        result.start()
    }

    private fun valid() = !retired && scope.isActive && mount != null && PlaybackOwnerEpoch.isCurrent(mount) &&
        start.elapsedNow().inWholeMilliseconds in 0 until RETAIN_MS && runCatching(allowed).getOrDefault(false) &&
        !retired && PlaybackOwnerEpoch.isCurrent(mount)

    /** A tap transitions the read away from the closing composable for a short route handoff. */
    fun open() {
        if (pending.get() !== this || !valid()) return retire()
        synchronized(this) {
            // An unstarted provider would race the ordinary route. Give foreground the slot.
            if (retired || target == null || target?.leg != null && !started) return retire()
            clicked = true
        }
        scope.launch {
            delay(CLICK_HANDOFF_MS)
            if (pending.compareAndSet(this@FocusedMovieLookup, null)) retire()
        }
    }

    override fun close() {
        if (!clicked) retire()
    }

    @Synchronized fun retire() {
        if (retired) return
        retired = true
        pending.compareAndSet(this, null)
        target = null
        response = null
        // The revocation above is immediate. Never run a transport cancellation callback on UI.
        Dispatchers.IO.dispatch(EmptyCoroutineContext) { scope.cancel() }
    }

    val hasDescriptionRead: Boolean get() = started && !retired

    suspend fun awaitRetirement() = scope.coroutineContext.job.join()

    suspend fun ready(): Boolean = try { result.await(); response != null && valid() }
        catch (_: CancellationException) { currentCoroutineContext().ensureActive(); false }

    private fun currentTarget(session: VortxNativeSession, owner: VortxNativeOwner, id: String): Target? =
        target?.takeIf { captured ->
            clicked && this.id == id && valid() && captured.session === session && captured.owner == owner &&
                captured.update == session.updates.value && runCatching(captured.stillMounted).getOrDefault(false)
        }

    fun restore(session: VortxNativeSession, read: VortxNativeRead, id: String,
                descriptors: List<JSONObject>): MovieInstallationPlan.Projection? {
        val captured = currentTarget(session, read.owner, id) ?: return null
        val restored = runCatching { captured.plan.restore(read, descriptors) }.getOrNull() ?: return null
        return restored.takeIf { currentTarget(session, read.owner, id) === captured }
    }

    fun matches(session: VortxNativeSession, owner: VortxNativeOwner, id: String, addon: VortxResourceAddon) =
        started && currentTarget(session, owner, id)?.leg?.addon == addon

    suspend fun take(session: VortxNativeSession, owner: VortxNativeOwner, leg: NativeProviderLeg): VortxResourceSnapshot? {
        if (target?.leg != leg || !matches(session, owner, leg.request.id, leg.addon)) return null
        val waitStart = clock.markNow()
        val joined = !result.isCompleted
        if (!ready()) return null
        val page = response ?: return null
        if (!matches(session, owner, leg.request.id, leg.addon)) return null
        DiagnosticsLog.probe("sources") {
            "movie focus joined=$joined ageMs=${start.elapsedNow().inWholeMilliseconds} waitMs=${waitStart.elapsedNow().inWholeMilliseconds}"
        }
        return page
    }
}
