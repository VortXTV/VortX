package com.vortx.android.player.warm

import android.content.Context
import android.util.Log
import com.vortx.android.data.CatalogRepository
import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.nativeDirectPlayable
import com.vortx.android.model.MediaType
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong
import kotlin.coroutines.coroutineContext

/** Carries the captured CW capability across source assembly; tests inject inert streams and range sinks. */
internal suspend fun <T> continueWatchingWarmAdmission(isAllowed: () -> Boolean, streams: suspend () -> T,
    warm: suspend (T) -> Unit): Boolean {
    if (!isAllowed()) return false
    val groups = streams()
    if (!isAllowed()) return false
    warm(groups)
    return isAllowed()
}

/**
 * WARM-THE-PICK-ON-FOCUS. Given a title's ranked sources, resolve which one WOULD play (the same
 * [StreamRanking] the app uses), and warm the connection to it ahead of the tap: open the socket
 * (DNS + TCP + TLS), fetch the container HEADER, and touch the seek index at the tail, so when the viewer
 * hits play the first byte and the moov/index are already hot and the player starts faster.
 *
 * A directly playable URL may still be a one-time debrid link or an add-on resolver. Until the
 * origin is proven read-only for the current owner, ranking a source cannot authorize a request.
 *
 * SNAPSHOT / STALENESS GATE: every warm carries a monotonic generation; a newer focus supersedes an older
 * one (its in-flight reads see the generation move and stop), and a per-key staleness window keeps a
 * re-focus from re-warming the same pick. All work runs on [scope] (IO + SupervisorJob), never on a
 * caller's thread, and every failure is swallowed: a warm is a best-effort head start, never a dependency.
 */
object SourceWarmer {
    // No current row proves an owner-bound, read-only media origin. A setting cannot grant one.
    internal val canReadMediaBeforePlay: Boolean get() = false

    // Local Playable construction only. Never use this as authority to read a URL.
    internal fun canStageLocally(source: StreamSource): Boolean =
        source.url != null && !source.isTorrent && source.infoHash == null && source.fileIdx == null &&
            source.ytId == null && source.externalUrl == null && !source.communityJsTransport &&
            source.nzbUrl == null && source.nzbUrls.isEmpty() && source.usenetKnownHash == null &&
            source.usenetServers.isEmpty() && source.fileMustInclude == null &&
            nativeDirectPlayable(source)?.url == source.url

    private const val TAG = "VortxSourceWarmer"

    /** Bytes of the container header to pull (front range). Enough to open the demuxer's moov/ebml probe. */
    private const val HEADER_BYTES = 512 * 1024

    /** Bytes of the tail (suffix range) to touch, warming an MP4 `moov` that sits at EOF (the seek index). */
    private const val TAIL_BYTES = 256 * 1024

    /** Cap on bytes actually read per range, so a warm never turns into a download. */
    private const val MAX_READ_PER_RANGE = 512 * 1024

    private const val CONNECT_TIMEOUT_MS = 8_000
    private const val READ_TIMEOUT_MS = 8_000
    private const val READ_CHUNK = 32 * 1024

    /** A pick warmed within this window is not re-warmed on a re-focus. */
    private const val WARM_STALE_MS = 5L * 60 * 1000

    /**
     * Known debrid host fragments. A source whose URL host contains one of these is treated as debrid and
     * never warmed (belt-and-suspenders on top of the structural torrent/usenet exclusion), since a debrid
     * CDN hit can consume a one-time link. Matched as a lowercase substring of the host.
     */
    private val DEBRID_HOST_FRAGMENTS = listOf(
        "real-debrid", "rdeb", "alldebrid", "premiumize", "torbox", "debrid-link", "debrid",
    )

    /**
     * Whether any part of [url] (host or path, as an add-on's resolve link names its service in the path) names a
     * debrid service. The prepared next episode is never warmed again when it does.
     */
    internal fun mentionsDebrid(url: String): Boolean {
        val lowered = url.lowercase()
        return DEBRID_HOST_FRAGMENTS.any { lowered.contains(it) }
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val generation = AtomicLong(0)
    private val warmedAt = ConcurrentHashMap<String, Long>()

    /**
     * Warm the ranked pick from ALREADY-LOADED [groups] (the detail-open path: the streams are in memory,
     * so no engine re-entry is needed). [key] identifies the play target (content or episode id) for the
     * staleness gate. No-op when the pick is not a direct/HTTP source.
     */
    fun warmFromGroups(context: Context, groups: List<StreamGroup>, key: String) {
        // Skip the ranking pass on each partial reply when a warm cannot run.
        if (!canReadMediaBeforePlay || !FocusPrefetchSetting.isEnabled(context)) return
        val gen = generation.incrementAndGet()
        if (isFresh(key)) return
        val target = pickWarmUrl(groups) ?: return
        launchWarm(target, key, gen)
    }

    /**
     * Warm the ranked pick for a Continue-Watching MOVIE on home focus-dwell. Loads the source groups via
     * [repo] (source ASSEMBLY only, which is not a debrid unlock), ranks them, and warms the direct winner.
     * MOVIE only: a series Continue-Watching card does not carry its resume episode id, so its correct
     * source cannot be ranked from the card alone (documented gap). [key] gates staleness; the generation
     * supersede means only the last-settled card actually warms.
     */
    fun warmForContinueWatching(
        context: Context,
        repo: CatalogRepository,
        type: MediaType,
        id: String,
        isAllowed: () -> Boolean = { true },
    ) {
        // This extra listing would replace foreground bindings and permit a source-index write.
        if (!canReadMediaBeforePlay || !isAllowed()) return
        if (!FocusPrefetchSetting.isEnabled(context)) return
        if (type != MediaType.MOVIE) return // series lacks a resume episode id on the CW card
        val key = "cw:${type.id}:$id"
        val gen = generation.incrementAndGet()
        if (isFresh(key)) return
        val appContext = context.applicationContext
        scope.launch {
            try {
                if (gen != generation.get()) return@launch
                continueWatchingWarmAdmission(isAllowed = { gen == generation.get() && isAllowed() },
                    streams = { repo.streams(type, id).getOrNull() }, warm = { groups ->
                        val target = groups?.let(::pickWarmUrl)
                        if (target != null) warm(appContext, target, key, gen, isAllowed)
                    })
            } catch (e: CancellationException) {
                throw e
            } catch (_: Throwable) {
                // Fail-soft: a missed warm just means the normal source search runs on tap, as before.
            }
        }
    }

    // ---- internals ----

    private fun launchWarm(url: String, key: String, gen: Long) {
        scope.launch {
            try {
                warm(null, url, key, gen)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Throwable) {
            }
        }
    }

    /** The direct/HTTP URL of the ranked winner, or null when the pick is not warm-eligible. */
    private fun pickWarmUrl(groups: List<StreamGroup>): String? {
        val best = runCatching { StreamRanking.best(groups) }.getOrNull() ?: return null
        return warmTargetUrl(best)
    }

    /** A playable URL, filename or media-server flag alone is never a speculative read grant. */
    internal fun warmTargetUrl(source: StreamSource): String? {
        if (!canReadMediaBeforePlay) return null
        return source.url?.takeIf { canStageLocally(source) && !mentionsDebrid(it) }
    }

    private fun isFresh(key: String): Boolean {
        val at = warmedAt[key] ?: return false
        return System.currentTimeMillis() - at <= WARM_STALE_MS
    }

    /** Open the socket, pull the header range and the tail range, then mark [key] warmed. Best-effort. */
    private suspend fun warm(context: Context?, url: String, key: String, gen: Long, isAllowed: () -> Boolean = { true }) = withContext(Dispatchers.IO) {
        if (gen != generation.get() || !isAllowed()) return@withContext
        val headerOk = drainRange(url, "bytes=0-${HEADER_BYTES - 1}", gen, isAllowed)
        if (gen != generation.get() || !isAllowed()) return@withContext
        // Only bother with the tail once the header connection succeeded (a dead link fails fast on header).
        if (headerOk) drainRange(url, "bytes=-$TAIL_BYTES", gen, isAllowed)
        if (gen != generation.get() || !isAllowed()) return@withContext
        warmedAt[key] = System.currentTimeMillis()
        context?.hashCode() // keep the optional context reference meaningful without leaking it
        Log.i(TAG, "warmed pick for $key (header=$headerOk) host=${runCatching { URL(url).host }.getOrNull()}")
    }

    /** GET [range] with finite timeouts, read a bounded prefix, discard. Returns whether a 2xx opened. */
    private suspend fun drainRange(url: String, range: String, gen: Long, isAllowed: () -> Boolean = { true }): Boolean {
        if (gen != generation.get() || !isAllowed()) return false
        if (!canReadMediaBeforePlay) return false
        val conn = (URL(url).openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            connectTimeout = CONNECT_TIMEOUT_MS
            readTimeout = READ_TIMEOUT_MS
            instanceFollowRedirects = false
            setRequestProperty("Range", range)
        }
        return try {
            if (gen != generation.get() || !isAllowed()) return false
            val code = conn.responseCode
            if (code !in 200..299) return false
            val buf = ByteArray(READ_CHUNK)
            conn.inputStream.use { input ->
                var total = 0
                while (total < MAX_READ_PER_RANGE) {
                    coroutineContext.ensureActive()
                    if (gen != generation.get() || !isAllowed()) return false
                    val n = input.read(buf)
                    if (n < 0) break
                    total += n
                }
            }
            true
        } catch (e: CancellationException) {
            runCatching { conn.disconnect() }
            throw e
        } catch (_: Throwable) {
            false
        } finally {
            runCatching { conn.disconnect() }
        }
    }
}

/**
 * Kill switch for the warm-the-pick-on-focus prefetch (detail-open + Continue-Watching focus warmers).
 * DEFAULT ON. Flipping it off restores the pre-warm behavior (the pick is only resolved on tap). Stored in
 * the shared `vortx_settings` file, flippable like the other player kill switches. Warming only ever
 * touches direct/HTTP sources (never debrid), so this gate is about network eagerness, not correctness.
 */
object FocusPrefetchSetting {
    const val KEY = "vortx.player.focusPrefetch"
    const val DEFAULT = true

    private const val SETTINGS_FILE = "vortx_settings"

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(SETTINGS_FILE, Context.MODE_PRIVATE)

    fun isEnabled(context: Context): Boolean = prefs(context).getBoolean(KEY, DEFAULT)

    fun setEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean(KEY, enabled).apply()
    }
}
