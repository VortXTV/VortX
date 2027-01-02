package com.vortx.android.trickplay

import android.content.Context
import android.content.SharedPreferences
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapRegionDecoder
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.util.Log
import com.vortx.android.config.RemoteConfig
import com.vortx.android.config.RemoteConfigDefaults
import com.vortx.android.moat.MoatConsent
import com.vortx.android.net.VortXEdgeAuth
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.UUID
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.sqrt

internal fun previewWindowSeconds(isSeries: Boolean): Int = if (isSeries) 150 else 300

internal class PreviewMetadata(val status: Int, val bytes: ByteArray? = null) {
    val missing: Boolean get() = status == 404
}

/** Probe only the signed metadata index. Only a full wave of 404s allows another probe.
 * Keep the exact playback key for publication and uploads, whichever index supplied the bytes. */
internal suspend fun nearestPreviewMetadata(
    request: TrickplayPublication.Request, exact: String, active: () -> Boolean,
    fetch: suspend (String) -> PreviewMetadata,
): ByteArray? {
    val ref = request.source.identity
    val imdb = ref.imdb ?: return null
    val center = request.durationBucket
    fun at(seconds: Int) = CommunityTrickplay.contentKey(imdb, ref.season, ref.episode, seconds.toDouble())
    if (!active() || ref.tmdb != null || center !in 10..604_800 || at(center) != exact) return null
    val direct = fetch(exact)
    if (!active()) return null
    if (!direct.missing) return if (direct.status == 200) direct.bytes else null

    val steps = buildList {
        for (delta in 10..previewWindowSeconds(ref.isSeries) step 10) {
            if (center > delta) add(center - delta)
            if (center <= 604_800 - delta) add(center + delta)
        }
    }
    for (wave in steps.chunked(6)) {
        if (!active()) return null
        val replies = coroutineScope {
            wave.map { seconds ->
                async {
                    if (!active()) return@async PreviewMetadata(0)
                    try {
                        fetch(requireNotNull(at(seconds)))
                    } catch (_: IOException) {
                        PreviewMetadata(0)
                    }
                }
            }.awaitAll()
        }
        // awaitAll preserves input order, including when the more distant hit finished first.
        if (!active()) return null
        // An unrelated failure must not discard a hit already fetched by this wave.
        replies.firstOrNull { it.status == 200 }?.let { return it.bytes }
        if (replies.any { !it.missing }) return null
    }
    return null
}

/** Cancels active trickplay network I/O by disconnecting every request registered to this work item. */
internal class CommunityTrickplayRequestControl(private val allowed: () -> Boolean = { true }) {
    private val connections = ConcurrentHashMap.newKeySet<HttpURLConnection>()

    @Volatile
    private var active = true

    fun isActive(): Boolean = active && allowed()

    fun register(connection: HttpURLConnection) {
        connections += connection
        if (!isActive()) connection.disconnect()
    }

    fun unregister(connection: HttpURLConnection) {
        connections -= connection
    }

    fun cancel() {
        active = false
        connections.forEach(HttpURLConnection::disconnect)
        connections.clear()
    }
}

/**
 * Community client. [TrickplaySession] uses [buildAndUpload] only with a separate profile grant.
 * A timed sheet is a seek hint for one programme. It is never evidence of an exact release.
 */
object CommunityTrickplay {

    private const val TAG = "trickplay"

    // Only the configured, signed preview service may receive a lookup.
    private const val BASE_URL = RemoteConfigDefaults.ENDPOINT_TRICKPLAY

    /**
     * The user-setting key, byte-for-byte Apple's `CommunityTrickplay.settingKey`. Same key on the same
     * kind of store (Apple `UserDefaults` / Android [SharedPreferences]), per the repo's settings-parity
     * rule and the `stremiox.*` convention the rest of the settings layer already follows (see
     * `PlayerSettings`, whose keys are "byte-for-byte Apple's so a backup round-trips").
     */
    const val SETTING_KEY = "stremiox.communityTrickplay"

    /** The prefs file every VortX setting lives in (the direct analogue of Apple `UserDefaults`). */
    private const val SETTINGS_FILE = "vortx_settings"

    /** The fleet switch stops both directions without altering either saved choice. */
    internal fun available(): Boolean =
        RemoteConfig.isFeatureOn(FEATURE_KEY, RemoteConfigDefaults.FEATURE_COMMUNITY_TRICKPLAY)

    /** The existing backed-up choice now authorizes downloads only, including on older restores. */
    fun isEnabled(context: Context): Boolean {
        if (!available() || !MoatConsent.contributeAndConsume(context)) return false
        val prefs = context.applicationContext.getSharedPreferences(SETTINGS_FILE, Context.MODE_PRIVATE)
        if (!prefs.contains(SETTING_KEY)) return true
        return try { prefs.getBoolean(SETTING_KEY, true) } catch (_: ClassCastException) { false }
    }

    /** RemoteConfig fleet kill-switch key, byte-for-byte Apple's `features.communityTrickplay`. */
    private const val FEATURE_KEY = "communityTrickplay"

    /**
     * Persist the viewer's opt-in choice under the SAME [SETTING_KEY] Apple writes, in the SAME
     * `vortx_settings` store the rest of the settings layer uses, so a change here rides the account backup
     * and the Apple/web value round-trips byte-for-byte. This is the write side [isEnabled] was always meant
     * to pair with; the shared Android Playback settings control is its writer. Once the key exists,
     * [isEnabled] returns the stored value instead of the unset default (on).
     */
    fun setEnabled(context: Context, enabled: Boolean) {
        context.applicationContext
            .getSharedPreferences(SETTINGS_FILE, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(SETTING_KEY, enabled)
            .apply()
    }

    /** Observe persisted consent so an active player can stop open downloads. */
    internal fun observeEnabled(context: Context, onChanged: (Boolean) -> Unit): AutoCloseable {
        val prefs = context.applicationContext.getSharedPreferences(SETTINGS_FILE, Context.MODE_PRIVATE)
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == null || key == SETTING_KEY || key == MoatConsent.KEY) onChanged(isEnabled(context))
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        return AutoCloseable { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }

    // MARK: - Worker-mirrored constants (kept in sync with vortx-trickplay decision.ts + RemoteConfig defaults)

    /** The Worker's serve floor (`MIN_SERVE_COVERAGE`): a POST below this is discarded, so never sent. */
    private const val MIN_SERVE_COVERAGE = 0.02

    /** Sheet builder frame bounds (Apple `RemoteConfigDefaults.trickplayMinFrames` / `trickplayMaxFrames`). */
    private const val MIN_FRAMES = 1
    private const val MAX_FRAMES = 600

    /** Per-sheet tile budget (Apple `RemoteConfigDefaults.trickplayMaxTiles`), 3 MB-safe at 320x180/q0.7. */
    private const val MAX_TILES = 80

    /** Tile geometry + upload cap, identical to Apple's buildAndUpload literals. */
    private const val TILE_W = 320
    private const val TILE_H = 180
    private const val MAX_BYTES = 3 * 1024 * 1024
    // Metadata carries only the fixed sheet descriptor; a 600-cue index stays well below 256 KiB.
    private const val MAX_METADATA_BYTES = 64 * 1024
    private const val MAX_VTT_BYTES = 256 * 1024

    /** floor(duration/10)*10, matching the Worker's durationBucket. */
    fun durationBucket(duration: Double): Int {
        if (!duration.isFinite() || duration <= 0.0) return 0
        return (floor(duration / 10.0) * 10.0).toInt()
    }

    /**
     * Coverage of a would-be upload, computed identically to the Worker's `computeCoverage`:
     * clamp[0,1]( frame_count / max(1, round(durationBucket / interval_s)) ). Guarded like the Worker
     * (0 on any non-positive input). Mirrors Apple `CommunityTrickplay.coverage`.
     */
    fun coverage(frameCount: Int, intervalS: Double, durationBucket: Int): Double {
        if (frameCount <= 0 || intervalS <= 0.0 || durationBucket <= 0) return 0.0
        val expected = maxOf(1, Math.round(durationBucket.toDouble() / intervalS).toInt())
        return minOf(1.0, maxOf(0.0, frameCount.toDouble() / expected.toDouble()))
    }

    /**
     * Whether the client should spend a POST on this capture. Returns false ONLY when we can positively
     * predict the Worker will reject it as below_coverage_threshold; an unknown duration/interval fails
     * OPEN (allow, let the Worker decide). Mirrors Apple `CommunityTrickplay.uploadCanStore`, including the
     * EXACT decimated-sheet prediction ([buildAndUpload]'s stride math) so a sheet the Worker would keep is
     * never skipped.
     */
    fun uploadCanStore(frameCount: Int, intervalS: Double, durationBucket: Int): Boolean {
        if (durationBucket <= 0 || intervalS <= 0.0 || frameCount <= 0) return true
        // Raw prediction: the sheet exactly as captured (no decimation).
        if (coverage(frameCount, intervalS, durationBucket) >= MIN_SERVE_COVERAGE) return true
        // Decimated prediction: mirror buildAndUpload's exact stride math reading the same maxTiles budget.
        val maxTiles = maxOf(1, MAX_TILES)
        if (frameCount <= maxTiles) return false
        val budget = minOf(frameCount, maxTiles)
        val stride = ceil(frameCount.toDouble() / budget.toDouble()).toInt()
        val decimatedCount = ceil(frameCount.toDouble() / stride.toDouble()).toInt()
        val decimatedInterval = intervalS * stride.toDouble()
        return coverage(decimatedCount, decimatedInterval, durationBucket) >= MIN_SERVE_COVERAGE
    }

    /**
     * sha1("{imdb}:{season|0}:{episode|0}:{durationBucket}") as lowercase hex. null when the imdb id is not
     * a real `tt…` id (ad-hoc paste-a-link plays have no shareable identity) or the duration bucket is 0.
     * Mirrors Apple `CommunityTrickplay.contentKey`.
     */
    fun contentKey(imdbId: String, season: Int?, episode: Int?, duration: Double): String? {
        if (!IMDB_ID_REGEX.matches(imdbId)) return null
        val bucket = durationBucket(duration)
        if (bucket <= 0) return null
        val raw = "$imdbId:${season ?: 0}:${episode ?: 0}:$bucket"
        val digest = MessageDigest.getInstance("SHA-1").digest(raw.toByteArray(Charsets.UTF_8))
        return digest.toHexString()
    }

    // MARK: - TMDB-keyed plays -> IMDb identity (delegated to the reusable resolver)

    /** Delegates to [TmdbImdbResolver.resolveImdbId] with a standalone request control. */
    suspend fun resolveImdbId(context: Context, rawId: String, seriesHint: Boolean): String? =
        TmdbImdbResolver.resolveImdbId(context, rawId, seriesHint)

    /** Delegates to [TmdbImdbResolver.resolveImdbId] with the session's cancellable request control. */
    internal suspend fun resolveImdbId(
        context: Context,
        rawId: String,
        seriesHint: Boolean,
        requestControl: CommunityTrickplayRequestControl,
    ): String? = TmdbImdbResolver.resolveImdbId(context, rawId, seriesHint, requestControl)

    /** Delegates to [TmdbImdbResolver.cachedImdbId]. */
    fun cachedImdbId(rawId: String): String? = TmdbImdbResolver.cachedImdbId(rawId)

    /** Keep a bounded compressed sprite. Decode only the selected rectangle, even on low-RAM TVs. */
    internal class Sheet(private val bytes: ByteArray, private val cues: List<TrickplayTimelineCue>) {
        @Suppress("DEPRECATION") // API 26 through 30 require the shareable parameter.
        fun crop(target: Long, shield: com.vortx.android.player.PreviewShield): Bitmap? {
            val cue = coveredPreview(cues, target, shield) ?: return null
            return try {
                val decoder = BitmapRegionDecoder.newInstance(bytes, 0, bytes.size, false)
                try {
                    val bounds = Rect(cue.x, cue.y, cue.x + cue.width, cue.y + cue.height)
                    decoder.decodeRegion(bounds, null)
                } finally {
                    decoder.recycle()
                }
            } catch (_: IOException) {
                null
            } catch (_: IllegalArgumentException) {
                null
            }
        }
    }

    private fun download(
        url: URL, limit: Int, control: CommunityTrickplayRequestControl, onStatus: (Int) -> Unit = {},
    ): ByteArray? {
        if (!control.isActive()) return null
        val connection = url.openConnection() as HttpURLConnection
        try {
            connection.instanceFollowRedirects = false
            connection.connectTimeout = 4_000
            connection.readTimeout = 4_000
            connection.useCaches = false
            connection.requestMethod = "GET"
            control.register(connection)
            if (!control.isActive()) return null
            VortXEdgeAuth.sign(connection)
            if (!control.isActive()) return null
            val status = connection.responseCode
            onStatus(status)
            if (status != 200 || !control.isActive()) return null
            return connection.inputStream.use {
                TrickplayDownloadInput.read(it, limit, connection.contentLengthLong, control::isActive)
            }
        } finally {
            control.unregister(connection)
            connection.disconnect()
        }
    }

    /** No redirect, interval guess, unrelated host or unindexed image can supply a scrub. */
    internal suspend fun fetch(
        key: String,
        request: TrickplayPublication.Request,
        requestControl: CommunityTrickplayRequestControl,
    ): Sheet? = withContext(Dispatchers.IO) {
        if (!requestControl.isActive() || !key.matches(Regex("[0-9a-f]{40}")) ||
            RemoteConfig.current().trickplayEndpoint.trimEnd('/') != BASE_URL) return@withContext null
        try {
            val bytes = nearestPreviewMetadata(request, key, requestControl::isActive) { candidate ->
                var status = 0
                val body = download(URL("$BASE_URL/tp/$candidate"), MAX_METADATA_BYTES, requestControl) { status = it }
                PreviewMetadata(status, body)
            } ?: return@withContext null
            val meta = runCatching { JSONObject(bytes.toString(Charsets.UTF_8)) }.getOrNull() ?: return@withContext null
            val sprite = previewAsset(meta.optString("sprite"), sprite = true) ?: return@withContext null
            val vtt = previewAsset(meta.optString("vtt"), sprite = false) ?: return@withContext null
            val tileW = meta.optInt("tile_w")
            val tileH = meta.optInt("tile_h")
            val interval = meta.optDouble("interval_s")
            val frameCount = meta.optInt("frame_count")
            val cols = meta.optInt("cols")
            if (!interval.isFinite() || interval <= 0 || frameCount !in 1..MAX_FRAMES || cols !in 1..frameCount ||
                tileW !in 1..480 || tileH !in 1..480) return@withContext null
            val index = download(vtt, MAX_VTT_BYTES, requestControl) ?: return@withContext null
            val cues = TrickplayTimeline.parseVtt(index.toString(Charsets.UTF_8), frameCount, cols, tileW, tileH)
                ?: return@withContext null
            val jpeg = download(sprite, MAX_BYTES, requestControl) ?: return@withContext null
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, bounds)
            if (bounds.outMimeType != "image/jpeg" ||
                !TrickplaySpriteGeometry.permits(bounds.outWidth, bounds.outHeight, frameCount, cols, tileW, tileH) ||
                !requestControl.isActive()) return@withContext null
            Sheet(jpeg, cues)
        } catch (_: IOException) {
            null
        }
    }

    // MARK: - Upload-after-generate (sprite-sheet build + POST)

    /** One captured local frame: its JPEG bytes and the playback time (seconds) it was grabbed at. */
    data class CapturedFrame(val time: Double, val jpeg: ByteArray)

    /**
     * The outcome of an upload attempt, so the caller can log honestly instead of collapsing everything
     * that is not stored into "failed". Mirrors Apple `CommunityTrickplay.UploadOutcome`.
     */
    sealed interface UploadOutcome {
        data object Stored : UploadOutcome
        data class Rejected(val reason: String) : UploadOutcome
        data object Failed : UploadOutcome
    }

    /** The picked, decimated, encoded sheet buildAndUpload will POST. */
    private data class PickedSheet(
        val jpeg: ByteArray,
        val frames: List<CapturedFrame>,
        val cueEndFences: List<Double?>,
        val cols: Int,
        val interval: Double,
    )

    /**
     * Build a sprite-sheet + WEBVTT index from the device's captured frames and POST it (first-writer-wins).
     * Runs off the main thread. Returns [UploadOutcome.Stored] only if the server stored a NEW set,
     * [UploadOutcome.Rejected] for a 200 the Worker declined, and [UploadOutcome.Failed] for a transport /
     * non-200 error or a local build failure that never POSTed. Never throws. Mirrors Apple
     * `CommunityTrickplay.buildAndUpload`.
     */
    internal suspend fun buildAndUpload(
        key: String,
        imdbId: String,
        season: Int?,
        episode: Int?,
        durationBucket: Int,
        srcHeight: Int,
        intervalS: Double,
        frames: List<CapturedFrame>,
        canContribute: () -> Boolean,
        requestControl: CommunityTrickplayRequestControl,
    ): UploadOutcome = withContext(Dispatchers.Default) {
        if (!canContribute() || !requestControl.isActive()) return@withContext UploadOutcome.Failed
        val retainedIndices = TrickplayTimeline.retainedIndices(
            captureTimes = frames.map { it.time },
            limit = maxOf(1, frames.size),
        )
        val sorted = retainedIndices.map { frames[it] }
        val retainedInterval = TrickplayTimeline.nominalCadence(
            captureTimes = sorted.map { it.time },
            fallbackInterval = intervalS,
        )

        // The sheet builder needs >= 2 tiles; clamp the effective lower bound to 2 so a 1-frame set is
        // rejected up front instead of failing later at the floor with a misleading log.
        val minFrames = maxOf(2, MIN_FRAMES)
        if (sorted.size < minFrames || sorted.size > MAX_FRAMES) {
            Log.d(TAG, "buildAndUpload skipped: sorted=${sorted.size} below buildable floor $minFrames (need >=2 tiles)")
            return@withContext UploadOutcome.Failed
        }

        // Bound one sheet to a 3 MB-safe tile budget. DECIMATE evenly across the whole capture (never
        // truncate to the opening) so the sheet still spans the entire duration, just at a coarser scrub
        // interval. Start at the configured budget and, on a 3 MB overflow OR a compose/encode failure,
        // HALVE the budget and rebuild the WHOLE geometry together. Floor is 2 tiles.
        val maxTiles = maxOf(1, MAX_TILES)
        var budget = minOf(sorted.size, maxTiles)
        var picked: PickedSheet? = null
        while (budget >= 2) {
            if (!canContribute() || !requestControl.isActive()) return@withContext UploadOutcome.Failed
            val stride = if (sorted.size > budget) ceil(sorted.size.toDouble() / budget.toDouble()).toInt() else 1
            val targetCount = ceil(sorted.size.toDouble() / stride.toDouble()).toInt()
            val effectiveIndices = TrickplayTimeline.evenlySpacedIndices(sorted.size, targetCount)
            val effective = effectiveIndices.map { sorted[it] }
            val effectiveInterval = retainedInterval * stride.toDouble()
            val cueEndFences = TrickplayTimeline.selectedCueEndFences(
                retainedCaptureTimes = sorted.map { it.time },
                selectedIndices = effectiveIndices,
                retainedCadence = retainedInterval,
            ) ?: run {
                Log.d(TAG, "buildAndUpload could not propagate retained timeline gaps -> dropped")
                return@withContext UploadOutcome.Failed
            }
            val cols = maxOf(1, ceil(sqrt(effective.size.toDouble())).toInt())
            val rows = ceil(effective.size.toDouble() / cols.toDouble()).toInt()

            val composed = renderSheetBitmap(effective, TILE_W, TILE_H, cols, rows)
            if (composed == null) {
                Log.d(TAG, "buildAndUpload compose FAILED tiles=${effective.size} cols=$cols rows=$rows budget=$budget -> re-decimate")
                if (budget == 2) break
                budget = maxOf(2, budget / 2)
                continue
            }
            var fit: ByteArray? = null
            for (q in intArrayOf(70, 50, 40)) {
                val d = encodeJpeg(composed, q)
                if (d != null && d.size <= MAX_BYTES) { fit = d; break }
            }
            composed.recycle()
            if (fit != null) {
                picked = PickedSheet(fit, effective, cueEndFences, cols, effectiveInterval)
                break
            }
            Log.d(TAG, "buildAndUpload over 3MB at q40 tiles=${effective.size} cols=$cols rows=$rows budget=$budget -> re-decimate")
            if (budget == 2) break
            budget = maxOf(2, budget / 2)
        }
        val sheet = picked ?: run {
            Log.d(TAG, "buildAndUpload could not build a >=2-tile sheet under 3MB (sorted=${sorted.size}) -> dropped")
            return@withContext UploadOutcome.Failed
        }

        val vtt = TrickplayTimeline.makeVtt(
            captureTimes = sheet.frames.map { it.time },
            nominalInterval = sheet.interval,
            gapFenceInterval = retainedInterval,
            cueEndFences = sheet.cueEndFences,
            cols = sheet.cols,
            tileW = TILE_W,
            tileH = TILE_H,
        ) ?: run {
            Log.d(TAG, "buildAndUpload could not build a valid timestamp VTT -> dropped")
            return@withContext UploadOutcome.Failed
        }
        val meta = JSONObject()
            .put("imdb", imdbId)
            .put("season", season ?: 0)
            .put("episode", episode ?: 0)
            .put("durationBucket", durationBucket)
            .put("frame_count", sheet.frames.size)
            .put("tile_w", TILE_W)
            .put("tile_h", TILE_H)
            .put("interval_s", sheet.interval)
            .put("cols", sheet.cols)
            .put("src_height", srcHeight)
        if (!canContribute() || !requestControl.isActive()) return@withContext UploadOutcome.Failed
        post(key, sheet.jpeg, vtt, meta, canContribute, requestControl)
    }

    /**
     * Compose the frames into one sheet bitmap (each frame scaled-to-fill into its tile cell), top-to-bottom
     * so index order matches the vtt. Returns null on any decode/alloc failure. Android's Canvas origin is
     * top-left, so tiles lay out directly (no y-flip, unlike Apple's bottom-left CGContext). Mirrors Apple
     * `renderSheetImage`.
     */
    private fun renderSheetBitmap(frames: List<CapturedFrame>, tileW: Int, tileH: Int, cols: Int, rows: Int): Bitmap? {
        val sheetW = cols * tileW
        val sheetH = rows * tileH
        if (sheetW <= 0 || sheetH <= 0) return null
        val sheet = runCatching { Bitmap.createBitmap(sheetW, sheetH, Bitmap.Config.ARGB_8888) }.getOrNull() ?: return null
        val canvas = Canvas(sheet)
        canvas.drawColor(Color.BLACK)
        val paint = Paint().apply { isFilterBitmap = true; isAntiAlias = true }
        frames.forEachIndexed { i, frame ->
            val src = BitmapFactory.decodeByteArray(frame.jpeg, 0, frame.jpeg.size) ?: return@forEachIndexed
            val col = i % cols
            val row = i / cols
            val left = col * tileW
            val top = row * tileH
            canvas.drawBitmap(src, null, Rect(left, top, left + tileW, top + tileH), paint)
            src.recycle()
        }
        return sheet
    }

    /** JPEG-encode [bitmap] at [quality] (0..100). null on encode failure. */
    private fun encodeJpeg(bitmap: Bitmap, quality: Int): ByteArray? {
        val out = ByteArrayOutputStream()
        return if (bitmap.compress(Bitmap.CompressFormat.JPEG, quality, out)) out.toByteArray() else null
    }

    /**
     * POST the multipart body. [UploadOutcome.Stored] only on `{ ok:true, stored:true }`; a 200 the Worker
     * declined is [UploadOutcome.Rejected] (its `reason`); a transport error, a non-200, or a body we
     * cannot build is [UploadOutcome.Failed]. Signed for the gated host. Never throws. Mirrors Apple `post`.
     */
    private suspend fun post(
        key: String,
        sprite: ByteArray,
        vtt: String,
        meta: JSONObject,
        canContribute: () -> Boolean,
        requestControl: CommunityTrickplayRequestControl,
    ): UploadOutcome =
        withContext(Dispatchers.IO) {
            if (!canContribute() || !requestControl.isActive()) return@withContext UploadOutcome.Failed
            val boundary = "vortx-tp-${UUID.randomUUID()}"
            val body = runCatching { multipartBody(boundary, sprite, vtt, meta.toString()) }.getOrNull()
                ?: return@withContext UploadOutcome.Failed

            var connection: HttpURLConnection? = null
            try {
                connection = (URL("$BASE_URL/tp/$key").openConnection() as HttpURLConnection).apply {
                    requestMethod = "POST"
                    instanceFollowRedirects = false
                    setFixedLengthStreamingMode(body.size)
                    connectTimeout = 20_000
                    readTimeout = 20_000
                    useCaches = false
                    doOutput = true
                    setRequestProperty("content-type", "multipart/form-data; boundary=$boundary")
                }
                requestControl.register(connection)
                if (!canContribute() || !requestControl.isActive()) return@withContext UploadOutcome.Failed
                VortXEdgeAuth.sign(connection)
                if (!canContribute() || !requestControl.isActive()) return@withContext UploadOutcome.Failed
                connection.outputStream.use { output ->
                    if (!writeTrickplayBody(output, body) { canContribute() && requestControl.isActive() }) {
                        return@withContext UploadOutcome.Failed
                    }
                }

                if (!canContribute() || !requestControl.isActive()) return@withContext UploadOutcome.Failed
                val code = connection.responseCode
                if (!canContribute() || !requestControl.isActive()) return@withContext UploadOutcome.Failed
                val stream = if (code in 200..399) connection.inputStream else connection.errorStream
                val text = stream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }.orEmpty()
                if (!canContribute() || !requestControl.isActive()) return@withContext UploadOutcome.Failed
                val obj = runCatching { JSONObject(text) }.getOrNull()
                val ok = obj?.optBoolean("ok", false) == true
                val stored = obj?.optBoolean("stored", false) == true
                Log.d(TAG, "POST /tp/$key httpStatus=$code ok=$ok stored=$stored body=${text.take(200)}")
                when {
                    code != 200 -> UploadOutcome.Failed
                    stored -> UploadOutcome.Stored
                    else -> UploadOutcome.Rejected(obj?.optStringOrNull("reason") ?: "declined")
                }
            } catch (e: IOException) {
                Log.d(TAG, "POST /tp/$key httpStatus=err ok=false stored=false body=${e.toString().take(200)}")
                UploadOutcome.Failed
            } finally {
                connection?.let(requestControl::unregister)
                connection?.disconnect()
            }
        }

    /** Assemble the multipart body: sprite file (image/jpeg) + vtt file (text/vtt) + a `meta` JSON field. */
    private fun multipartBody(boundary: String, sprite: ByteArray, vtt: String, metaJson: String): ByteArray {
        val out = ByteArrayOutputStream()
        fun write(s: String) = out.write(s.toByteArray(Charsets.UTF_8))
        // sprite file
        write("--$boundary\r\n")
        write("Content-Disposition: form-data; name=\"sprite\"; filename=\"sprite.jpg\"\r\n")
        write("Content-Type: image/jpeg\r\n\r\n")
        out.write(sprite)
        write("\r\n")
        // vtt file
        write("--$boundary\r\n")
        write("Content-Disposition: form-data; name=\"vtt\"; filename=\"index.vtt\"\r\n")
        write("Content-Type: text/vtt\r\n\r\n")
        write(vtt)
        write("\r\n")
        // meta field
        write("--$boundary\r\n")
        write("Content-Disposition: form-data; name=\"meta\"\r\n\r\n")
        write(metaJson)
        write("\r\n")
        write("--$boundary--\r\n")
        return out.toByteArray()
    }

    private fun JSONObject.optStringOrNull(key: String): String? {
        if (!has(key) || isNull(key)) return null
        return optString(key).ifBlank { null }
    }

    /** Real `tt…` id (Apple `^tt\d{6,}$`), the shareable-identity guard for [contentKey]. */
    private val IMDB_ID_REGEX = Regex("^tt\\d{6,}$")
}
