package com.vortx.android.singularity

import android.util.Log
import com.vortx.android.engine.SourceContributorSettlement
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.net.VortXEdgeAuth
import com.vortx.android.sources.CanonicalContentIdentity
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.util.concurrent.atomic.AtomicInteger
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

private val CANONICAL_INFOHASH = Regex("""^[0-9a-f]{40}$""")
private val CANONICAL_CONTENT_ID = Regex("""^(tt[0-9]{6,10}|tmdb:[0-9]{1,10})(:[0-9]{1,4}:[0-9]{1,4})?$""")

/// Client for VortX's community SOURCE INDEX at `sources.vortx.tv` ("Singularity"): the Kotlin port of Apple
/// `app/SourcesShared/SourceIndexClient.swift`. The pooled record of which torrent sources exist for a title,
/// corroborated across users.
///
/// TWO halves, both fully fail-soft (any miss / error / offline is a silent no-op; nothing ever blocks or
/// slows playback or a screen):
///
///   1. HOARD (available only after the hard gate is wired): when enabled, assembled stream results report the
///      source DESCRIPTORS, NOT the media, NOT any account token or user id. A descriptor is only
///      { kind, id, quality, sizeBytes, seeders? } where `id` is an exact 40-hex torrent infohash. Raw HTTP and
///      usenet URLs are never uploaded. Fire-and-forget, batched, deduped by infohash.
///
///   2. SERVE (opt-in): when the user turns the Singularity toggle ON AND is signed in, the detail screen
///      reads corroborated torrent infohashes and MERGES them into the stream list for the user's debrid
///      pipeline. HTTP and usenet have no v1 consumer contract and are dropped. Empty on any miss; signed-out
///      disables the read entirely (hard login gate, matching the worker).
///
/// GATING (VortX-only): `sources.vortx.tv` is a [VortXEdgeAuth] gated host, so BOTH the POST and the GET are
/// HMAC-signed. Signing is a safe no-op without a provisioned secret (the worker's observe mode allows it).
///
/// ANDROID AVAILABILITY: legacy Boolean entry points remain dormant behind [isEnabled] = false. The internal
/// authorized entry points require an App-issued [SourceIndexAuthorization] joining the original native,
/// account, vault and live gate facts. They require a nonempty current moat token for every GET/POST, pin the
/// baked origin, refuse redirects and disconnect blocking requests when that captured capability retires.
/// The process-wide upload ledger lives beside the pacer and reserves only the next paced <=16-row attempt.
object SourceIndexClient {

    private const val TAG = "sing"

    // MARK: - Public models

    /// The three wire kinds, matching the worker contract (SRC-10): a torrent infohash, a public http(s)
    /// direct link, and a usenet nzb link. Every kind re-resolves through the REQUESTER's own debrid / usenet
    /// account; no personal link or credential is ever pooled. A debrid-resolved row contributes the
    /// underlying torrent HASH (kind = torrent), never the personal expiring CDN link. The Kotlin port mirrors
    /// Apple `Kind`. NOTE while this client is dormant ([isEnabled] false) the active upload / serve gate stays
    /// TORRENT-only (see [uploadableDescriptors] and [streams]); the http / usenet wire kinds land here so the
    /// separately-reviewed non-torrent lane (credential strip + worker) can enable them without a type change.
    enum class Kind(val wire: String) { TORRENT("torrent"), HTTP("http"), USENET("usenet") }

    /// One anonymized source descriptor for the HOARD upload. Carries ONLY public, non-personal fields.
    /// Mirrors Apple `Descriptor`.
    data class Descriptor(
        val kind: String,
        val id: String, // torrent: normalized 40-hex infohash. http/usenet: the credential-stripped public link.
        val quality: String, // e.g. "4K", "1080p", "Other" (from StreamRanking.qualityLabel)
        val sizeBytes: Long, // 0 when the add-on advertised no size
        val seeders: Int?, // torrent only, when advertised
        /// Optional debrid provider fact (rd/tb/pm/ad): which provider THIS device confirmed had the source
        /// cached. A media fact, never a user identity. null (the common case) is omitted from the wire body,
        /// so a provider-less torrent descriptor is byte-identical to v1. Mirrors Apple `Descriptor.provider`.
        val provider: String? = null,
    )

    /// One corroborated source the pool returns for SERVE. `id` matches the descriptor id space. Mirrors
    /// Apple `PooledSource`.
    data class PooledSource(
        val kind: String?,
        val id: String?,
        val quality: String?,
        val sizeBytes: Long?,
        val seeders: Int?,
        val corroboration: Int?,
    )

    // MARK: - Content id (colon form: imdb[:season:episode])

    /// The pool `content_id` for a title, in the worker's colon form (`tt0903747` for a movie, `tt…:S:E` for an
    /// episode). null when the id is not a real imdb `tt…` id. Mirrors Apple `contentID`.
    fun contentId(imdbId: String?, season: Int? = null, episode: Int? = null): String? {
        return CanonicalContentIdentity.imdb(imdbId, season, episode)
    }

    // MARK: - Descriptor extraction (pure; no user data)

    /// Build the anonymized descriptor set for a title's assembled source groups. Uses [StreamRanking] as the
    /// single source of truth for quality / size / seeders, so the pool's view matches the app's. Skips
    /// YouTube trailers and every stream without an exact 40-hex torrent infohash. Deduped by normalized
    /// infohash. Mirrors Apple `descriptors(from:)`.
    fun descriptors(groups: List<StreamGroup>): List<Descriptor> {
        val seen = HashSet<String>()
        val out = ArrayList<Descriptor>()
        for (group in groups) {
            for (stream in group.streams) {
                if (stream.isYouTubeTrailer) continue
                val d = descriptor(stream) ?: continue
                if (seen.add(d.kind + "|" + d.id)) out.add(d)
            }
        }
        return out
    }

    /// One descriptor for one stream, or null when it has no canonical torrent identity. A debrid-resolved URL
    /// may be personal, so only the public torrent infohash crosses this boundary. Mirrors Apple
    /// `descriptor(for:)`.
    private fun descriptor(stream: StreamSource): Descriptor? {
        val sizeGb = StreamRanking.sizeForSort(stream) // GB (0 when unknown)
        val sizeBytes = if (sizeGb > 0) Math.round(sizeGb * 1024.0 * 1024.0 * 1024.0) else 0L
        val quality = StreamRanking.qualityLabel(stream)

        val hash = normalizeInfoHash(stream.infoHash) ?: return null
        val seeders = StreamRanking.seedersForSort(stream)
        return Descriptor(
            Kind.TORRENT.wire,
            hash,
            quality,
            sizeBytes,
            seeders = if (seeders >= 0) seeders else null,
        )
    }

    // MARK: - HOARD: POST /sources/contribute (signed, fire-and-forget)

    /// Report the assembled source descriptors for a title. Gated on the feature flag. Popular titles resolve
    /// far more than one POST can carry (the worker rejects a POST above MAX_SOURCES_PER_CONTRIBUTE = 16), so we chunk
    /// the whole deduped set into [BATCH_SIZE]-descriptor POSTs. The process-wide [uploadPacer] serializes all
    /// callers and spaces every POST by [INTER_BATCH_DELAY_MS], so overlapping title rebuilds cannot multiply
    /// the worker's per-IP request rate. Each POST is independently fire-and-forget. No-op on an empty set.
    /// Mirrors Apple `contribute`.
    suspend fun contribute(contentId: String, descriptors: List<Descriptor>) {
        contributeUsing(contentId, descriptors) { id, chunk, index, total ->
            postBatch(id, chunk, index, total)
        }
    }

    /// Internal transport seam used to prove that the hard availability gate prevents every POST attempt.
    internal suspend fun contributeUsing(
        contentId: String,
        descriptors: List<Descriptor>,
        post: suspend (String, List<Descriptor>, Int, Int) -> Unit,
    ) {
        if (!isEnabled || canonicalContentId(contentId) != contentId) return
        // Revalidate at the network boundary. Descriptor is a simple value type and can be constructed without
        // descriptors(groups), so only torrent-only canonical identities are allowed to reach the encoder.
        val batches = uploadBatches(descriptors)
        if (batches.isEmpty()) return
        withContext(Dispatchers.IO) {
            for ((i, chunk) in batches.withIndex()) {
                if (!isActive) return@withContext
                uploadPacer.pace {
                    if (isActive) post(contentId, chunk, i + 1, batches.size)
                }
            }
        }
    }

    /// Convenience: extract descriptors from [groups] and contribute them for [contentId]. The HOARD entry the
    /// assembly (SourceListModel) calls once a title's ranked list is built. Mirrors Apple `hoard`.
    suspend fun hoard(contentId: String, groups: List<StreamGroup>) {
        if (!isEnabled) return
        contribute(contentId, descriptors(groups))
    }

    private fun postBatch(contentId: String, chunk: List<Descriptor>, index: Int, total: Int) {
        val body = contributionBody(contentId, chunk) ?: return

        var conn: HttpURLConnection? = null
        try {
            conn = (URL("$BASE_URL/sources/contribute").openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = HTTP_TIMEOUT_MS
                readTimeout = HTTP_TIMEOUT_MS
                useCaches = false
                instanceFollowRedirects = false
                doOutput = true
                setRequestProperty("content-type", "application/json")
            }
            VortXEdgeAuth.sign(conn) // gated host: stamp X-VX-Ts / X-VX-Sig / X-VX-Kid
            conn.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
            Log.d(TAG, "contribute POST content=$contentId batch=$index/$total descriptors=${chunk.size}")
            conn.responseCode // fire-and-forget: a 429 / error just drops this batch
        } catch (_: Throwable) {
            // fire-and-forget: any failure silently drops this one batch, never blocks or crashes playback
        } finally {
            conn?.disconnect()
        }
    }

    /// Pure wire encoder kept visible to deterministic unit tests. The closed DTO makes it impossible for a
    /// stream URL, NZB URL, or provider tag to enter the upload JSON.
    internal fun contributionBody(contentId: String, chunk: List<Descriptor>): String? {
        if (canonicalContentId(contentId) != contentId || chunk.isEmpty() || chunk.size > BATCH_SIZE) return null
        val sources = uploadableDescriptors(chunk)
        if (sources.isEmpty()) return null
        return JSONObject().apply {
            put("content_id", contentId)
            val arr = JSONArray()
            for (d in sources) {
                arr.put(
                    JSONObject().apply {
                        put("kind", d.kind)
                        put("id", d.id)
                        put("quality", d.quality)
                        put("sizeBytes", d.sizeBytes)
                        if (d.seeders != null) put("seeders", d.seeders)
                        if (d.provider != null) put("provider", d.provider)
                    },
                )
            }
            put("sources", arr)
        }.toString()
    }

    /// Final upload-boundary validation for arbitrary descriptors, deduped by normalized infohash. Both the
    /// network path and its wire encoder call this so a future caller cannot bypass the torrent-only contract.
    internal fun uploadableDescriptors(descriptors: List<Descriptor>): List<Descriptor> {
        val seen = HashSet<String>()
        return descriptors.mapNotNull { descriptor ->
            if (descriptor.kind != Kind.TORRENT.wire) return@mapNotNull null
            val hash = normalizeInfoHash(descriptor.id) ?: return@mapNotNull null
            if (!seen.add(hash)) return@mapNotNull null
            descriptor.copy(
                kind = Kind.TORRENT.wire,
                id = hash,
                quality = normalizeQuality(descriptor.quality),
                sizeBytes = descriptor.sizeBytes.coerceIn(0, MAX_SAFE_SIZE_BYTES),
                seeders = descriptor.seeders?.takeIf { it in 0..MAX_SEEDERS },
                // A debrid provider FACT (rd/tb/pm/ad/...), clamped to the known short tags so an arbitrary
                // string can never ride the wire as a "provider" (SRC-10). null for the common case.
                provider = descriptor.provider?.trim()?.lowercase()?.takeIf { it in ALLOWED_PROVIDERS },
            )
        }
    }

    /// Pure final normalization and worker-cap chunking, kept visible for parity tests with Apple and the worker.
    internal fun uploadBatches(descriptors: List<Descriptor>): List<List<Descriptor>> =
        uploadableDescriptors(descriptors).take(MAX_DESCRIPTORS_PER_TITLE).chunked(BATCH_SIZE)

    /** The App-owned capability is the only enabled path. Legacy Boolean entry points stay dormant. */
    internal suspend fun hoardAuthorized(
        contentId: String,
        descriptors: List<Descriptor>,
        authorization: SourceIndexAuthorization,
    ) {
        if (canonicalContentId(contentId) != contentId || !authorization.isCurrent()) return
        withAuthorizedWork(authorization) {
            hoardAuthorizedBody(contentId, descriptors, authorization, uploadPacer, uploadLedger, ::postAuthorizedBatch)
        }
    }

    internal suspend fun hoardAuthorizedUsing(
        contentId: String,
        descriptors: List<Descriptor>,
        authorization: SourceIndexAuthorization,
        pacer: SourceUploadPacer,
        ledger: SourceIndexUploadLedger,
        post: suspend (String, List<Descriptor>, String, SourceIndexAuthorization) -> Unit,
    ) {
        if (canonicalContentId(contentId) != contentId || !authorization.isCurrent()) return
        withAuthorizedWork(authorization) {
            hoardAuthorizedBody(contentId, descriptors, authorization, pacer, ledger) { id, batch, moat, lease, beginAttempt ->
                if (beginAttempt()) post(id, batch, moat, lease)
            }
        }
    }

    private suspend fun hoardAuthorizedBody(
        contentId: String,
        descriptors: List<Descriptor>,
        authorization: SourceIndexAuthorization,
        pacer: SourceUploadPacer,
        ledger: SourceIndexUploadLedger,
        post: suspend (String, List<Descriptor>, String, SourceIndexAuthorization, () -> Boolean) -> Unit,
    ) {
        val batches = uploadBatches(descriptors)
        for (batch in batches) {
            currentCoroutineContext().ensureActive()
            if (!authorization.isCurrent()) return
            pacer.pace {
                currentCoroutineContext().ensureActive()
                if (!authorization.isCurrent()) return@pace
                val moat = try { authorization.moatToken() } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) { null } ?: return@pace
                currentCoroutineContext().ensureActive()
                if (!authorization.isCurrent()) return@pace
                // Reserve only this paced chunk. Pending reservations consume capacity and suppress overlap,
                // but cancellation before the actual attempt releases them for a later eligible caller.
                val reservation = ledger.reserve(contentId, batch) ?: return@pace
                try {
                    currentCoroutineContext().ensureActive()
                    if (!authorization.isCurrent()) return@pace
                    if (contributionBody(contentId, reservation.descriptors) == null) return@pace
                    // The production transport claims at its first blocking I/O, after dispatcher admission.
                    post(contentId, reservation.descriptors, moat, authorization, reservation::beginAttempt)
                } finally {
                    reservation.close()
                }
            }
        }
    }

    private suspend fun postAuthorizedBatch(
        contentId: String, chunk: List<Descriptor>, moat: String, authorization: SourceIndexAuthorization,
        beginAttempt: () -> Boolean,
    ) {
        val body = contributionBody(contentId, chunk)?.toByteArray(Charsets.UTF_8) ?: return
        try {
            authorizedConnection("$BASE_URL/sources/contribute", authorization, moat) { conn, requireCurrent ->
                conn.requestMethod = "POST"
                conn.doOutput = true
                conn.setFixedLengthStreamingMode(body.size)
                conn.setRequestProperty("content-type", "application/json")
                VortXEdgeAuth.sign(conn)
                requireCurrent()
                // Once bytes may leave, ambiguous failures remain claimed for the process lifetime.
                if (!beginAttempt()) return@authorizedConnection
                conn.outputStream.use { output -> requireCurrent(); output.write(body) }
                requireCurrent()
                if (conn.responseCode !in 200..299) throw IOException("source HTTP error")
                requireCurrent()
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // A failed or ambiguous attempt remains claimed; no credential or configured URL is logged.
        }
    }

    internal suspend fun fetchPooledAuthorized(
        contentId: String, authorization: SourceIndexAuthorization,
    ): List<PooledSource> = fetchPooledAuthorizedUsing(contentId, authorization, page = ::fetchAuthorizedPage)

    /** Same assembler as the production path; tests replace only the bounded HTTP page operation. */
    internal suspend fun fetchPooledAuthorizedUsing(
        contentId: String,
        authorization: SourceIndexAuthorization,
        nowNanos: () -> Long = System::nanoTime,
        page: suspend (String, String, SourceIndexAuthorization, Long) -> ByteArray,
    ): List<PooledSource> {
        if (canonicalContentId(contentId) != contentId || !authorization.isCurrent()) return emptyList()
        return withAuthorizedWork(authorization) {
            fetchPooledAuthorizedBody(contentId, authorization, nowNanos, page)
        }
    }

    private suspend fun fetchPooledAuthorizedBody(
        contentId: String,
        authorization: SourceIndexAuthorization,
        nowNanos: () -> Long,
        page: suspend (String, String, SourceIndexAuthorization, Long) -> ByteArray,
    ): List<PooledSource> {
        var url = serveUrl(contentId) ?: return emptyList()
        if (!authorization.isCurrent()) return emptyList()
        val collected = ArrayList<PooledSource>()
        val identities = HashSet<String>()
        val cursors = HashSet<String>()
        var totalBytes = 0
        val started = nowNanos()
        var versioned = false
        try {
            do {
                currentCoroutineContext().ensureActive()
                if (!authorization.isCurrent() || nowNanos() - started >= TRAVERSAL_TIMEOUT_NANOS) return emptyList()
                val moat = authorization.moatToken() ?: return emptyList()
                if (!authorization.isCurrent() || nowNanos() - started >= TRAVERSAL_TIMEOUT_NANOS) return emptyList()
                val bytes = page(url, moat, authorization, started)
                currentCoroutineContext().ensureActive()
                if (!authorization.isCurrent() || nowNanos() - started >= TRAVERSAL_TIMEOUT_NANOS) return emptyList()
                if (bytes.size > MAX_PAGE_BYTES || bytes.size > MAX_ASSEMBLED_BYTES - totalBytes) return emptyList()
                totalBytes += bytes.size
                val body = bytes.toString(Charsets.UTF_8)
                val root = JSONObject(body)
                val cursor: String?
                if (root.has("paginationVersion")) {
                    if (root.opt("paginationVersion") != 1 || root.opt("sources") !is JSONArray ||
                        root.getJSONArray("sources").length() > MAX_SERVE_RESULTS || root.opt("hasMore") !is Boolean) return emptyList()
                    cursor = when (val next = root.opt("nextCursor")) {
                        null, JSONObject.NULL -> null
                        is String -> next
                        else -> return emptyList()
                    }
                    if (root.getBoolean("hasMore") != (cursor != null)) return emptyList()
                    versioned = true
                } else {
                    if (versioned || root.has("nextCursor") || root.has("hasMore")) return emptyList()
                    cursor = null
                }
                for (source in parsePooled(body)) {
                    if ((source.corroboration ?: 0) < MIN_CORROBORATION) continue
                    val key = source.kind?.let { kind -> source.id?.let { id -> "$kind\n$id" } }
                    if (key == null || identities.add(key)) collected += source
                }
                if (cursor == null) break
                if (!validServeCursor(cursor) || !cursors.add(cursor)) return emptyList()
                url = serveUrl(contentId, cursor) ?: return emptyList()
            } while (true)
            return collected.takeIf { authorization.isCurrent() && nowNanos() - started < TRAVERSAL_TIMEOUT_NANOS }.orEmpty()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            return emptyList()
        }
    }

    /** Revoke suspended mint waits, pacer waiters and blocking transport as one operation-owned child job. */
    private suspend fun <T> withAuthorizedWork(authorization: SourceIndexAuthorization, work: suspend () -> T): T = coroutineScope {
        val job = currentCoroutineContext()[Job]
        val registration = authorization.onRevoked { job?.cancel(CancellationException("Source authorization retired")) }
        try {
            currentCoroutineContext().ensureActive()
            work()
        } finally {
            registration.close()
        }
    }

    private suspend fun fetchAuthorizedPage(
        url: String, moat: String, authorization: SourceIndexAuthorization, started: Long,
    ): ByteArray = authorizedConnection(url, authorization, moat) { conn, requireCurrent ->
        conn.requestMethod = "GET"
        conn.setRequestProperty("accept", "application/json")
        VortXEdgeAuth.sign(conn)
        requireCurrent()
        if (conn.responseCode !in 200..299) throw IOException("source HTTP error")
        if (conn.contentLengthLong > MAX_PAGE_BYTES) throw IOException("source page exceeds budget")
        conn.inputStream.use { input ->
            val result = ByteArrayOutputStream()
            val buffer = ByteArray(8 * 1024)
            while (true) {
                requireCurrent()
                if (System.nanoTime() - started >= TRAVERSAL_TIMEOUT_NANOS) throw IOException("source traversal timed out")
                val count = input.read(buffer)
                if (count < 0) break
                if (count > MAX_PAGE_BYTES - result.size()) throw IOException("source page exceeds budget")
                result.write(buffer, 0, count)
            }
            requireCurrent()
            result.toByteArray()
        }
    }

    /** The cancellation handler is installed before any blocking I/O, including connection establishment. */
    internal suspend fun <T> authorizedConnection(
        url: String, authorization: SourceIndexAuthorization, moat: String,
        openConnection: (URL) -> HttpURLConnection = { it.openConnection() as HttpURLConnection },
        operation: (HttpURLConnection, () -> Unit) -> T,
    ): T = withContext(Dispatchers.IO) {
        suspendCancellableCoroutine { continuation ->
            val parsed = URL(url)
            if (!url.startsWith("$BASE_URL/") || parsed.protocol != "https" || parsed.host != "sources.vortx.tv" ||
                parsed.port != -1 || parsed.userInfo != null || parsed.ref != null || moat.isBlank()) {
                continuation.resumeWithException(IOException("invalid source origin"))
                return@suspendCancellableCoroutine
            }
            val conn = openConnection(parsed)
            val registration = authorization.onRevoked {
                continuation.cancel()
            }
            continuation.invokeOnCancellation {
                SourceIndexLifecycle.dispatchTeardown { conn.disconnect() }
            }
            try {
                conn.connectTimeout = HTTP_TIMEOUT_MS
                conn.readTimeout = HTTP_TIMEOUT_MS
                conn.useCaches = false
                conn.instanceFollowRedirects = false
                conn.setRequestProperty(MOAT_HEADER, moat)
                val requireCurrent: () -> Unit = {
                    if (!continuation.isActive || !authorization.isCurrent()) throw CancellationException("Source authorization retired")
                }
                requireCurrent()
                val value = operation(conn, requireCurrent)
                requireCurrent()
                if (continuation.isActive) continuation.resume(value)
            } catch (failure: Throwable) {
                if (continuation.isActive) continuation.resumeWithException(failure)
            } finally {
                registration.close()
                conn.disconnect()
            }
        }
    }

    // MARK: - SERVE: GET /sources?content_id=… (signed, opt-in + login-gated)

    /// Read the corroborated pooled sources for [contentId]. Returns `[]` unless the Singularity SERVE toggle
    /// is on AND the user is signed in AND the fleet flag is on. Fail-soft to `[]` on any error or when
    /// disabled. Mirrors Apple `fetchPooled`.
    suspend fun fetchPooled(contentId: String, isSignedIn: Boolean): List<PooledSource> {
        return fetchPooledUsing(
            contentId = contentId,
            isSignedIn = isSignedIn,
            moatProvider = { runCatching { moatTokenProvider?.invoke() }.getOrNull() },
            request = ::fetchPooledNetwork,
        )
    }

    /// Internal transport seam used to prove that the hard availability gate prevents token and GET work.
    internal suspend fun fetchPooledUsing(
        contentId: String,
        isSignedIn: Boolean,
        moatProvider: suspend () -> String?,
        request: suspend (String, String, String?) -> List<PooledSource>,
    ): List<PooledSource> {
        // Validate before logging or constructing a request. A caller-controlled or user-shaped value must not
        // enter telemetry or the query string even when a future call site bypasses contentId().
        val url = serveUrl(contentId) ?: return emptyList()
        Log.d(TAG, "fetchPooled GATE contentId=$contentId isEnabled=$isEnabled serveEnabled=$serveEnabled isSignedIn=$isSignedIn")
        if (!isEnabled || !serveEnabled || !isSignedIn) {
            Log.d(TAG, "fetchPooled GATE CLOSED contentId=$contentId -> [] (gate off / not signed in)")
            return emptyList()
        }
        val moat = moatProvider()
        return request(url, contentId, moat)
    }

    private suspend fun fetchPooledNetwork(
        url: String,
        contentId: String,
        moat: String?,
    ): List<PooledSource> {
        return withContext(Dispatchers.IO) {
            val collected = ArrayList<PooledSource>()
            val identities = HashSet<String>()
            val cursors = HashSet<String>()
            var totalBytes = 0
            val traversalStarted = System.nanoTime()
            var pageUrl = url
            var requiresVersionedPage = false
            var cursor: String?
            try {
                do {
                    if (System.nanoTime() - traversalStarted >= 30_000_000_000L) throw IOException("source traversal timed out")
                    if (!isActive || !isEnabled || !serveEnabled) return@withContext emptyList()
                    val bytes = fetchPooledPage(pageUrl, moat, traversalStarted)
                    if (System.nanoTime() - traversalStarted >= 30_000_000_000L) throw IOException("source traversal timed out")
                    if (bytes.size > MAX_ASSEMBLED_BYTES - totalBytes) throw IOException("source budget exceeded")
                    totalBytes += bytes.size
                    val body = bytes.toString(Charsets.UTF_8)
                    val root = JSONObject(body)
                    val page = parsePooled(body)
                    val paged = root.has("paginationVersion")
                    if (paged) {
                        if (root.opt("paginationVersion") != 1 || root.opt("sources") !is JSONArray
                            || root.getJSONArray("sources").length() > MAX_SERVE_RESULTS
                            || root.opt("hasMore") !is Boolean) throw IOException("invalid source page")
                        cursor = when (val next = root.opt("nextCursor")) {
                            null, JSONObject.NULL -> null
                            is String -> next
                            else -> throw IOException("invalid continuation")
                        }
                        if (root.getBoolean("hasMore") != (cursor != null)) throw IOException("invalid continuation")
                        requiresVersionedPage = true
                    } else {
                        if (requiresVersionedPage || root.has("nextCursor") || root.has("hasMore")) throw IOException("unversioned continuation")
                        cursor = null
                    }
                    for (source in page) {
                        if ((source.corroboration ?: 0) < MIN_CORROBORATION) continue
                        val key = source.kind?.let { kind -> source.id?.let { id -> "$kind\n$id" } }
                        if (key == null || identities.add(key)) collected.add(source)
                    }
                    if (cursor != null) {
                        if (!validServeCursor(cursor) || !cursors.add(cursor)) throw IOException("invalid continuation")
                        pageUrl = serveUrl(contentId, cursor) ?: throw IOException("invalid source identity")
                    }
                } while (cursor != null)
                if (!isActive || !isEnabled || !serveEnabled) return@withContext emptyList()
                if (System.nanoTime() - traversalStarted >= 30_000_000_000L) throw IOException("source traversal timed out")
                Log.d(TAG, "fetchPooled HTTP OK corroboratedSources=${collected.size}")
                collected
            } catch (_: IOException) {
                Log.d(TAG, "fetchPooled HTTP ERROR -> []")
                emptyList()
            } catch (_: Throwable) {
                emptyList()
            }
        }
    }

    /** Bounded same-origin pages only; never follow a server-provided URL or any redirect. */
    private fun fetchPooledPage(url: String, moat: String?, traversalStarted: Long): ByteArray {
        val conn = (URL(url).openConnection() as HttpURLConnection)
        try {
            conn.requestMethod = "GET"
            conn.connectTimeout = HTTP_TIMEOUT_MS
            conn.readTimeout = HTTP_TIMEOUT_MS
            conn.useCaches = false
            conn.instanceFollowRedirects = false
            conn.setRequestProperty("accept", "application/json")
            VortXEdgeAuth.sign(conn)
            if (moat != null) conn.setRequestProperty(MOAT_HEADER, moat)
            if (conn.responseCode !in 200..299) throw IOException("source HTTP error")
            if (conn.contentLengthLong > MAX_PAGE_BYTES) throw IOException("source page exceeds budget")
            return conn.inputStream.use { input ->
                val result = ByteArrayOutputStream()
                val chunk = ByteArray(8 * 1024)
                while (true) {
                    if (System.nanoTime() - traversalStarted >= 30_000_000_000L) throw IOException("source traversal timed out")
                    val count = input.read(chunk)
                    if (count < 0) break
                    if (count > MAX_PAGE_BYTES - result.size()) throw IOException("source page exceeds budget")
                    result.write(chunk, 0, count)
                }
                result.toByteArray()
            }
        } finally {
            conn.disconnect()
        }
    }

    internal fun parsePooled(body: String): List<PooledSource> {
        val root = runCatching { JSONObject(body) }.getOrNull() ?: return emptyList()
        val arr = root.optJSONArray("sources") ?: return emptyList()
        val acceptedCount = arr.length()
        val out = ArrayList<PooledSource>(acceptedCount)
        for (i in 0 until acceptedCount) {
            val o = arr.optJSONObject(i) ?: continue
            out.add(
                PooledSource(
                    kind = o.optStringOrNull("kind"),
                    id = o.optStringOrNull("id"),
                    quality = o.optStringOrNull("quality"),
                    sizeBytes = if (o.has("sizeBytes") && !o.isNull("sizeBytes")) o.optLong("sizeBytes") else null,
                    seeders = if (o.has("seeders") && !o.isNull("seeders")) o.optInt("seeders") else null,
                    // optInt truncates fractions and accepts strings or wrapped counts as witnesses.
                    corroboration = when (val count = o.opt("corroboration")) {
                        is Int -> count.takeIf { it >= 0 }
                        is Long -> count.takeIf { it in 0L..Int.MAX_VALUE.toLong() }?.toInt()
                        else -> null
                    },
                ),
            )
        }
        return out
    }

    /// Turn canonical pooled torrent infohashes into playable [StreamSource]s. Every non-torrent or malformed
    /// row is dropped before it can enter the user's debrid pipeline. Mirrors Apple `streams(from:)`.
    fun streams(pooled: List<PooledSource>): List<StreamSource> {
        val built = pooled.mapNotNull { src ->
            val kind = src.kind ?: return@mapNotNull null
            val id = src.id
            if (id.isNullOrEmpty()) return@mapNotNull null
            // Name/desc both say "Singularity" so the source ROW is visibly a Singularity source.
            if (kind == Kind.TORRENT.wire && (src.corroboration ?: 0) >= MIN_CORROBORATION
                && CANONICAL_INFOHASH.matches(id)) {
                makeTorrent("Other · Singularity", "Singularity source", id)
            } else {
                null
            }
        }
        return built
    }

    /** A pool observation describes a whole torrent. Only its display fields may vary.
     * A detached row carrying an add-on selector, playback token or cache grant is not a pool row. */
    internal fun isPooledTorrent(row: StreamSource): Boolean {
        val hash = row.infoHash ?: return false
        // Ranking uses the ID prefix as its playable handle. It must name this very hash.
        return CANONICAL_INFOHASH.matches(hash) && row.id.substringBefore('#') == hash && row == StreamSource(
            id = row.id, addon = GROUP_ADDON, title = row.title, description = row.description,
            quality = row.quality, isTorrent = true, infoHash = hash,
        )
    }

    private fun makeTorrent(name: String, description: String, infoHash: String): StreamSource = StreamSource(
        id = "$infoHash#$name#$description",
        addon = GROUP_ADDON,
        title = name,
        description = description,
        quality = "Other",
        isTorrent = true,
        infoHash = infoHash,
    )

    // MARK: - Feature gates

    /// Legacy availability remains closed. The App-owned capability APIs above provide the separate path;
    /// a stale Boolean caller cannot opt itself into authenticated pool work.
    const val isEnabled: Boolean = false

    /// The per-user SERVE opt-in (the "Singularity" Settings toggle). Default ON (give-to-get; still sign-in
    /// gated in [fetchPooled]). A settings surface can flip this when one lands. Mirrors Apple `serveEnabled`.
    @Volatile
    var serveEnabled: Boolean = true
        set(value) {
            if (field == value) return
            SourceIndexLifecycle.invalidateDeferred()
            field = value
            // A lease may be issued in the pre-write gap using the old gate fact. Retire that epoch too.
            SourceIndexLifecycle.invalidateDeferred()
        }

    /// Reserved hook for the future signed-off identity lane. It is never invoked while [isEnabled] is false.
    @Volatile
    var moatTokenProvider: (suspend () -> String?)? = null

    // MARK: - Singularity source-group identity (shared by the source list + the assembly)

    /// The stable group id [SourceIndexServeSource.merge] stamps on Singularity's merged group. Mirrors Apple
    /// `groupID`.
    const val GROUP_ID = "vortx.singularity.sources"

    /// The user-facing label on Singularity's source group + rows. Mirrors Apple `groupAddon`.
    const val GROUP_ADDON = "Singularity"

    // MARK: - Helpers

    private const val BASE_URL = "https://sources.vortx.tv"
    private const val HTTP_TIMEOUT_MS = 8_000
    private const val MOAT_HEADER = "X-VX-Moat"
    private const val MAX_SAFE_SIZE_BYTES = 9_007_199_254_740_991L
    private const val MAX_SEEDERS = 1_000_000
    internal const val MAX_SERVE_RESULTS = 100 // per page; never a total-result cap
    private const val MAX_PAGE_BYTES = 64 * 1024
    private const val MAX_ASSEMBLED_BYTES = 8 * 1024 * 1024
    private const val TRAVERSAL_TIMEOUT_NANOS = 30_000_000_000L
    private const val MIN_CORROBORATION = 1 // torrent worker floor; do not re-tighten it on the client
    internal fun validServeCursor(raw: String): Boolean =
        raw.isNotEmpty() && raw.length <= 512 && raw.all { it in 'A'..'Z' || it in 'a'..'z' || it in '0'..'9' || it == '-' || it == '_' }

    /// Known short debrid / usenet provider tags the descriptor's optional provider FACT may carry (SRC-10).
    /// Anything outside this set is dropped at the upload boundary so no arbitrary string reaches the wire.
    private val ALLOWED_PROVIDERS = setOf("rd", "ad", "pm", "tb", "dl", "oc", "ed", "st", "db", "pp")

    /// Exact public title-id boundary shared by HOARD and SERVE. ASCII digits are intentional.
    internal fun canonicalContentId(raw: String): String? = raw.takeIf(CANONICAL_CONTENT_ID::matches)

    /// Pure SERVE request builder. Keeping validation here makes the no-network-on-invalid-id guarantee
    /// deterministic in local tests and prevents future callers from interpolating an unchecked id.
    internal fun serveUrl(contentId: String, cursor: String? = null): String? {
        val canonical = canonicalContentId(contentId) ?: return null
        if (cursor != null && !validServeCursor(cursor)) return null
        val suffix = cursor?.let { "&cursor=${enc(it)}" } ?: ""
        return "$BASE_URL/sources?content_id=${enc(canonical)}&kind=${Kind.TORRENT.wire}&paged=1$suffix"
    }

    private fun normalizeInfoHash(raw: String?): String? {
        val normalized = raw?.lowercase() ?: return null
        return normalized.takeIf(CANONICAL_INFOHASH::matches)
    }

    private fun normalizeQuality(raw: String): String = when (raw.trim().lowercase()) {
        "4k", "2160p", "uhd" -> "4K"
        "1440p" -> "1440p"
        "1080p" -> "1080p"
        "720p" -> "720p"
        "576p" -> "576p"
        "540p" -> "540p"
        "480p", "sd" -> "480p"
        else -> "Other"
    }

    /// The overall per-title cap on descriptors uploaded. At [BATCH_SIZE] per POST this is at most 125 POSTs.
    internal const val MAX_DESCRIPTORS_PER_TITLE = 2000

    /// Sixteen descriptors produce 49 D1 statements (3 each plus one retention prune), under Cloudflare D1's
    /// 50-query Free-plan invocation limit. Keep this equal to the worker and Apple maximum.
    internal const val BATCH_SIZE = 16

    /// Delay between sequential batch POST starts. Just over one second keeps each process near 55/minute,
    /// leaving headroom within the worker's 240/minute per-IP limit for several devices behind one NAT.
    private const val INTER_BATCH_DELAY_MS = 1_100L

    /// One process-wide pacer, not one delay loop per title. This is the actual per-IP rate-control boundary.
    private val uploadPacer = SourceUploadPacer(INTER_BATCH_DELAY_MS)
    private val uploadLedger = SourceIndexUploadLedger()

    private fun JSONObject.optStringOrNull(key: String): String? = (opt(key) as? String)?.ifBlank { null }

    private fun enc(value: String): String = URLEncoder.encode(value, "UTF-8")
}

/** Non-evicting process ledger. Pending and attempted entries share one hard capacity. */
internal class SourceIndexUploadLedger(private val maxEntries: Int = 40_000) {
    private val lock = Any()
    private val entries = mutableMapOf<String, Long?>()
    private var nextID = 0L

    internal fun reserve(contentId: String, descriptors: List<SourceIndexClient.Descriptor>): Reservation? = synchronized(lock) {
        if (SourceIndexClient.canonicalContentId(contentId) != contentId) return@synchronized null
        val accepted = SourceIndexClient.uploadableDescriptors(descriptors).take(SourceIndexClient.BATCH_SIZE).filter {
            !entries.containsKey(key(contentId, it))
        }.take((maxEntries - entries.size).coerceAtLeast(0))
        if (accepted.isEmpty()) return@synchronized null
        val id = ++nextID
        val keys = accepted.map { key(contentId, it) }
        keys.forEach { entries[it] = id }
        Reservation(id, accepted, keys)
    }

    internal inner class Reservation internal constructor(
        private val id: Long, val descriptors: List<SourceIndexClient.Descriptor>, private val keys: List<String>,
    ) : AutoCloseable {
        private var pending = true
        fun beginAttempt(): Boolean = synchronized(lock) {
            if (!pending || keys.any { entries[it] != id }) return@synchronized false
            keys.forEach { entries[it] = null }
            pending = false
            true
        }
        override fun close() = synchronized(lock) {
            if (pending) keys.forEach { if (entries[it] == id) entries.remove(it) }
            pending = false
        }
    }

    private fun key(contentId: String, descriptor: SourceIndexClient.Descriptor) = "$contentId|${descriptor.kind}|${descriptor.id}"
}

/// Serializes outbound actions and leaves [intervalMs] after the previous action completes. Clock and sleeper
/// injection make cross-invocation pacing deterministic to test without a real 1.1-second wait.
internal class SourceUploadPacer(
    private val intervalMs: Long,
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val sleepMs: suspend (Long) -> Unit = { delay(it) },
) {
    private val mutex = Mutex()
    private var lastCompletedAtMs: Long? = null

    suspend fun <T> pace(action: suspend () -> T): T {
        mutex.lock()
        try {
            val previous = lastCompletedAtMs
            if (previous != null) {
                val remaining = intervalMs - (nowMs() - previous)
                if (remaining > 0) sleepMs(remaining)
            }
            return action()
        } finally {
            lastCompletedAtMs = nowMs()
            mutex.unlock()
        }
    }
}

/// A per-detail-view SERVE contributor that reads the community source index for the current title and
/// publishes the corroborated, actionable sources as one extra group to MERGE into the list. The Kotlin port
/// of Apple `SourceIndexServeSource`: `@Published streams` becomes a [StateFlow], the SwiftUI `Task` becomes a
/// coroutine [Job]. Completed results are never retained across instances. Gated inside [SourceIndexClient]
/// (toggle OFF / signed-out / fleet-off all yield an empty group).
class SourceIndexServeSource private constructor(
    /// The scope the fetch coroutines run on. Owned + cancellable via [close]; defaults to an IO scope so a
    /// caller that never provides one still works standalone.
    private val scope: CoroutineScope,
    private val fetchStreams: suspend (String, Boolean) -> List<StreamSource>,
    private val gateOpen: (Boolean) -> Boolean,
) {
    constructor(
        scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
    ) : this(
        scope = scope,
        fetchStreams = { contentId, isSignedIn ->
            SourceIndexClient.streams(SourceIndexClient.fetchPooled(contentId, isSignedIn))
        },
        gateOpen = { isSignedIn ->
            SourceIndexClient.serveEnabled && SourceIndexClient.isEnabled && isSignedIn
        },
    )

    internal constructor(
        scope: CoroutineScope,
        fetchStreams: suspend (String, Boolean) -> List<StreamSource>,
        @Suppress("UNUSED_PARAMETER") testMarker: Unit = Unit,
    ) : this(scope = scope, fetchStreams = fetchStreams, gateOpen = { true })

    private val _streams = MutableStateFlow<List<StreamSource>>(emptyList())

    /// The corroborated community streams, ready to merge. Empty until a fetch completes (and always when the
    /// SERVE toggle is off / signed out). Mirrors Apple's `@Published streams`.
    val streams: StateFlow<List<StreamSource>> = _streams.asStateFlow()
    private val _settlement = MutableStateFlow(SourceContributorSettlement())
    val settlement: StateFlow<SourceContributorSettlement> = _settlement.asStateFlow()

    private val epochCounter = AtomicInteger(0)

    /// Monotonic epoch bumped whenever [streams] is REPLACED. Folded into [com.vortx.android.engine.SourceListModel]'s
    /// rebuild signature. Mirrors the Apple `epoch`.
    val epoch: Int get() = epochCounter.get()

    private var lastContentId: String? = null
    private var requestGeneration: Long = -1L
    private var job: Job? = null
    private val stateLock = Any()

    /// Fetch pooled sources for [contentId] when SERVE is enabled + the user is signed in. Fail-soft + deduped
    /// by content id. Safe to call on every meta change. Mirrors Apple `refresh`.
    fun refresh(contentId: String?, isSignedIn: Boolean, requestGeneration: Long = 0L) {
        val gateOpen = gateOpen(isSignedIn)
        val canonicalContentId = contentId?.let(SourceIndexClient::canonicalContentId)
        if (!gateOpen || canonicalContentId == null) {
            reset(requestGeneration)
            return
        }
        val launched = synchronized(stateLock) {
            if (canonicalContentId == lastContentId && requestGeneration == this.requestGeneration) {
                _settlement.value = SourceContributorSettlement(requestGeneration, settled = job == null)
                return
            }
            job?.cancel()
            job = null
            lastContentId = canonicalContentId
            this.requestGeneration = requestGeneration
            if (_streams.value.isNotEmpty()) publish(emptyList())
            _settlement.value = SourceContributorSettlement(requestGeneration, settled = false)
            scope.launch(start = CoroutineStart.LAZY) {
                val ownerJob = coroutineContext[Job]
                try {
                    val built = fetchStreams(canonicalContentId, isSignedIn)
                    if (!isActive) {
                        Log.d(TAG, "refresh publish SKIPPED contentId=$canonicalContentId (cancelled) built=${built.size}")
                        return@launch
                    }
                    synchronized(stateLock) {
                        if (
                            job !== ownerJob ||
                            lastContentId != canonicalContentId ||
                            this@SourceIndexServeSource.requestGeneration != requestGeneration
                        ) return@synchronized
                        Log.d(TAG, "refresh publish contentId=$canonicalContentId streams=${built.size} (now merge-ready)")
                        publish(built)
                        job = null
                        _settlement.value = SourceContributorSettlement(requestGeneration, settled = true)
                    }
                } finally {
                    synchronized(stateLock) {
                        if (job === ownerJob) {
                            job = null
                            _settlement.value = SourceContributorSettlement(requestGeneration, settled = true)
                        }
                    }
                }
            }.also { job = it }
        }
        launched.start()
    }

    /// Empty the published community streams and cancel any in-flight fetch. No completed result survives this
    /// instance, and [lastContentId] resets so a later refresh for the same title performs a fresh read.
    fun clearResults() {
        reset(-1L)
    }

    fun reset(requestGeneration: Long) {
        synchronized(stateLock) {
            job?.cancel()
            job = null
            lastContentId = null
            this.requestGeneration = requestGeneration
            if (_streams.value.isNotEmpty()) publish(emptyList())
            _settlement.value = SourceContributorSettlement(requestGeneration, settled = true)
        }
    }

    /// Cancel any in-flight fetch and tear down the owned scope. Call when the owning screen goes away.
    fun close() {
        synchronized(stateLock) {
            job?.cancel()
            job = null
        }
        scope.coroutineContext[Job]?.cancel()
    }

    /// Merge the community sources into [groups] as its OWN named "Singularity" group, exactly like any other
    /// add-on. Mirrors Apple `merged(into:)`.
    fun merged(into: List<StreamGroup>): List<StreamGroup> = merge(_streams.value, into)

    private fun publish(value: List<StreamSource>) {
        _streams.value = value
        epochCounter.incrementAndGet()
    }

    companion object {
        private const val TAG = "sing"

        /// The pure merge: append canonical torrent sources as one "Singularity" group, deduped ONLY within its
        /// own list by infohash, NOT against the user's add-on groups. Mirrors Apple
        /// `SourceIndexServeSource.merge`.
        fun merge(extra: List<StreamSource>, groups: List<StreamGroup>): List<StreamGroup> {
            if (extra.isEmpty()) return groups
            val seen = HashSet<String>()
            val own = ArrayList<StreamSource>()
            for (s in extra) {
                if (!SourceIndexClient.isPooledTorrent(s)) continue
                val key = "t:${s.infoHash}"
                if (seen.add(key)) own.add(s)
            }
            if (own.isEmpty()) return groups
            return groups + StreamGroup(addon = SourceIndexClient.GROUP_ADDON, streams = own,
                pinOrigin = com.vortx.android.sources.SourcePinOrigin.local(SourceIndexClient.GROUP_ID))
        }
    }
}
