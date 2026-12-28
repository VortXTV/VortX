package com.vortx.android.engine

import kotlinx.coroutines.suspendCancellableCoroutine
import okio.utf8Size
import org.json.JSONArray
import org.json.JSONObject
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

internal data class VortxResourceRequest(
    val resource: Resource,
    val type: String,
    val id: String,
    val extra: List<Pair<String, String>> = emptyList(),
) {
    enum class Resource(val wire: String, val contentKey: String) {
        CATALOG("catalog", "metas"), META("meta", "meta"), STREAM("stream", "streams"),
        SUBTITLES("subtitles", "subtitles"), ADDON_CATALOG("addon_catalog", "addons"), MANIFEST("manifest", ""),
    }
    fun json(): JSONObject = JSONObject().put("resource", resource.wire).put("type", type).put("id", id)
        .put("extra", JSONArray().also { array -> extra.forEach { array.put(JSONArray().put(it.first).put(it.second)) } })

    fun matches(value: JSONObject): Boolean {
        if (value.opt("resource") != resource.wire || value.opt("type") != type || value.opt("id") != id) return false
        val pairs = value.optJSONArray("extra") ?: return false
        if (pairs.length() != extra.size) return false
        return extra.indices.all { index ->
            val pair = pairs.optJSONArray(index)
            pair != null && pair.length() == 2 && pair.opt(0) == extra[index].first && pair.opt(1) == extra[index].second
        }
    }
}

/** Manifest bytes are retained only for this in-memory request, including configured transport URLs. */
internal data class VortxResourceAddon(val id: String, val transportUrl: String, val manifestJson: String? = null) {
    companion object {
        /** Ephemeral wire identity; retain the exact configured URL separately for transport and records. */
        fun fromTransportUrl(transportUrl: String, manifestJson: String? = null): VortxResourceAddon {
            val id = MessageDigest.getInstance("SHA-256").digest(transportUrl.toByteArray(Charsets.UTF_8))
                .joinToString("") { (it.toInt() and 0xff).toString(16).padStart(2, '0') }
            return VortxResourceAddon(id, transportUrl, manifestJson)
        }
    }

    fun json(): JSONObject = JSONObject().put("id", id).put("transportUrl", transportUrl).also {
        if (manifestJson != null) it.put("manifest", JSONObject(manifestJson))
    }
}

internal data class VortxResourceGroup(
    val addonId: String, val status: String, val contentJson: String?, val errorCode: String?,
    val httpStatus: Int? = null,
) {
    // Share the immutable reply's size between body and batch checks. A copied group
    // gets its own count, and embedded resources that skip both checks pay no scan.
    val contentBytes: Long? by lazy { contentJson?.utf8Size() }

    /** Exact protocol objects; includes every source/subtitle option and unknown provider extension. */
    fun items(resource: VortxResourceRequest.Resource): List<JSONObject> {
        if (status != "ready") return emptyList()
        return JSONObject(requireNotNull(contentJson) { "Ready resource has no content" }).resourceItems(resource)
    }
}

private fun JSONObject.resourceItems(resource: VortxResourceRequest.Resource): List<JSONObject> {
    if (resource == VortxResourceRequest.Resource.MANIFEST) return listOf(this)
    if (resource == VortxResourceRequest.Resource.META) {
        require(has("meta")) { "Metadata payload missing" }
        return if (isNull("meta")) emptyList() else listOf(getJSONObject("meta"))
    }
    val array = getJSONArray(resource.contentKey)
    return (0 until array.length()).map(array::getJSONObject)
}

/** Describe a failed request only when all its receipts agree. Never display provider text. */
internal fun List<VortxResourceGroup>.resourceFailureMessage(fallback: String = "Native resources unavailable"): String {
    val first = firstOrNull() ?: return fallback
    if (any { it.contentJson != null || it.status != first.status || it.errorCode != first.errorCode ||
            it.httpStatus != first.httpStatus }) return fallback
    if (first.status == "timeout" && first.errorCode == "timeout") return "Add-on request timed out."
    if (first.status != "error") return fallback
    return when (first.errorCode) {
        "http" -> when (val code = first.httpStatus) {
            429 -> "Add-on rate limited (HTTP 429). Try again later."
            null -> "Add-on returned an HTTP error."
            else -> "Add-on returned HTTP $code."
        }
        "network" -> "Add-on network request failed."
        "unavailable" -> "Add-on unavailable for this request. Try again."
        "malformed" -> "Could not read the add-on response."
        "body_too_large", "response_budget_exceeded" -> "Reached the data limit for add-on results."
        "invalid_request", "invalid_source" -> "Add-on configuration could not be used."
        "unsupported_resource" -> "The add-on does not support this request."
        else -> fallback
    }
}

internal data class VortxResourceSnapshot(
    val ownerId: String, val requestId: String, val generation: Long,
    val request: VortxResourceRequest, val groups: List<VortxResourceGroup>,
    val sourceUrls: Map<String, String>,
    val singleEmptyStream: Boolean = false,
) {
    // Keep observations out of equality, toString and copies made for unrelated requests.
    internal var rowCounts: NativeStreamRows.Counts? = null
}

/** DEBUG only. With probe logging on, set debuggerEnabled in a local debugger.
 * Counts describe the host's observation, never playable or delivered rows. */
internal object NativeStreamRows {
    @Volatile var debuggerEnabled = false

    data class Counts(val rows: Int, val ordinals: Int, val statuses: Map<String, Int>, val legacyMalformed: Int)

    fun enabled(): Boolean = debuggerEnabled && com.vortx.android.BuildConfig.DEBUG &&
        try { com.vortx.android.diagnostics.DiagnosticsLog.probeEnabled } catch (_: Exception) { false }

    fun read(report: JSONObject?, nonce: String, addons: List<VortxResourceAddon>,
             groups: List<VortxResourceGroup>, sizes: IntArray): Counts? {
        if (report == null || report.length() != 3 || report.opt("nonce") != nonce || report.opt("version") != 1) return null
        val entries = report.optJSONArray("groups") ?: return null
        if (groups.isEmpty() || entries.length() != groups.size || groups.size > addons.size || sizes.size != groups.size) return null
        var priorSlot = -1
        var rows = 0
        var ordinals = 0
        var malformed = 0
        val statuses = mutableMapOf<String, Int>()
        for ((i, group) in groups.withIndex()) {
            val entry = entries.optJSONObject(i) ?: return null
            val slot = entry.opt("slot") as? Int ?: return null
            val count = entry.opt("count") as? Int ?: return null
            val status = entry.opt("status") as? String ?: return null
            val indices = entry.optJSONArray("ordinals") ?: return null
            if (entry.length() != 4 || slot <= priorSlot || addons.getOrNull(slot)?.id != group.addonId ||
                count !in 0..256 || rows + count > 1024 || indices.length() > count) return null
            priorSlot = slot
            var previous = -1
            for (index in 0 until indices.length()) {
                val ordinal = indices.opt(index) as? Int ?: return null
                if (ordinal <= previous || ordinal >= count) return null
                previous = ordinal
            }
            when {
                group.status == "ready" && group.errorCode == null -> {
                    if (count != sizes[i] || status == "malformed" || status == "unavailable") return null
                }
                group.status != "error" || group.contentJson != null -> return null
                group.errorCode == "malformed" -> {
                    if (status == "unavailable" || status == "empty") return null
                    malformed++
                }
                group.errorCode in setOf("invalid_request", "invalid_source", "unsupported_resource", "network", "http", "unavailable") ->
                    if (status != "unavailable") return null
                else -> return null
            }
            val valid = when (status) {
                "complete" -> count > 0 && indices.length() == count
                "partial" -> indices.length() in 1 until count
                "invalid" -> count > 0 && indices.length() == 0
                "empty", "malformed", "unavailable" -> count == 0
                else -> false
            }
            if (!valid) return null
            statuses[status] = (statuses[status] ?: 0) + 1
            rows += count
            ordinals += indices.length()
        }
        return Counts(rows, ordinals, statuses, malformed)
    }

    // Provider fanout uses one native call per installation. Only the terminal
    // accepted receipt can combine these per-call counts in installation order.
    fun total(pages: List<VortxResourceSnapshot>, request: VortxResourceRequest,
              addons: List<VortxResourceAddon>, expected: (VortxResourceAddon) -> VortxResourceRequest = { request }): Counts? {
        if (addons.size !in 1..32 || request.resource != VortxResourceRequest.Resource.STREAM) return null
        val direct = pages.filter { it.request.resource == VortxResourceRequest.Resource.STREAM }
        if (direct.size != addons.size || direct.distinctBy { it.requestId }.size != direct.size) return null
        val statuses = mutableMapOf<String, Int>()
        val counts = direct.mapIndexed { index, page ->
            val addon = addons[index]
            if (page.request != expected(addon) || page.ownerId != direct.first().ownerId ||
                page.sourceUrls.size != 1 || page.sourceUrls[addon.id] != addon.transportUrl) return null
            val count = page.rowCounts ?: return null
            count.statuses.forEach { (status, n) -> statuses[status] = (statuses[status] ?: 0) + n }
            count
        }
        val rows = counts.sumOf { it.rows }
        if (rows > 1024) return null
        return Counts(rows, counts.sumOf { it.ordinals }, statuses, counts.sumOf { it.legacyMalformed })
    }

}

internal interface VortxResourceCancellation : AutoCloseable { fun cancel() }
internal interface VortxResourceTransport {
    fun makeCancellation(): VortxResourceCancellation
    fun load(requestJson: String, cancellation: VortxResourceCancellation): String
}

/** One consumer per bridge. Owner invalidation, cancellation and new loads all revoke publication.
 * No preferences or credential storage. Late native completions cannot overwrite a newer selection.
 */
internal class VortxResourceBridge(
    private val transport: VortxResourceTransport,
    private val workers: ExecutorService = Executors.newFixedThreadPool(4),
) : AutoCloseable {
    private data class Lease(val owner: String, val id: String, val generation: Long)
    private var sequence = 0L
    private var current: Lease? = null
    private var token: VortxResourceCancellation? = null
    private var closed = false

    @Synchronized fun invalidate() {
        current = null
        token?.cancel()
        token = null
    }

    @Synchronized override fun close() {
        closed = true
        invalidate()
        workers.shutdown() // queued tasks finish and free their own handles; never free under a load
    }

    @Synchronized fun accepts(snapshot: VortxResourceSnapshot): Boolean =
        !closed && current == Lease(snapshot.ownerId, snapshot.requestId, snapshot.generation)

    @Synchronized private fun begin(owner: String, cancellation: VortxResourceCancellation): Lease {
        check(!closed && sequence < Long.MAX_VALUE) { "Resource bridge closed" }
        token?.cancel()
        val lease = Lease(owner, UUID.randomUUID().toString(), ++sequence)
        current = lease
        token = cancellation
        return lease
    }

    @Synchronized private fun cancel(lease: Lease, cancellation: VortxResourceCancellation) {
        if (current == lease) { current = null; token = null }
        cancellation.cancel()
    }

    suspend fun load(ownerId: String, request: VortxResourceRequest, addons: List<VortxResourceAddon>,
                     budgetMs: Long = 5000, maxResponseBytes: Long = 8_388_608,
                     observeStreamRows: Boolean = false,
                     permit: NativeProviderAdmission.Permit? = null): VortxResourceSnapshot {
        require(ownerId.isNotEmpty() && addons.all { it.id.isNotEmpty() } && addons.map { it.id }.toSet().size == addons.size)
        require(budgetMs in 1..60_000 && maxResponseBytes in 1..33_554_432)
        // Serialize caller-owned collections before starting work, so later UI mutation cannot change
        // which request the result claims to answer. The returned request is immutable below too.
        val capturedRequest = request.copy(extra = request.extra.toList())
        val capturedAddons = addons.toList()
        val addonJSON = JSONArray().also { array -> capturedAddons.forEach { array.put(it.json()) } }
        val candidate = if (observeStreamRows && capturedRequest.resource == VortxResourceRequest.Resource.STREAM &&
            capturedAddons.size in 1..32) UUID.randomUUID().toString().replace("-", "") else null
        val cancellation = transport.makeCancellation()
        val lease = try { begin(ownerId, cancellation) } catch (error: Throwable) { cancellation.close(); throw error }
        val envelope = JSONObject().put("requestId", lease.id).put("generation", lease.generation)
            .put("request", capturedRequest.json()).put("addons", addonJSON)
            .put("budgetMs", budgetMs).put("maxResponseBytes", maxResponseBytes)
        val marked = candidate?.let {
            envelope.put("streamRows", JSONObject().put("version", 1).put("nonce", it))
            envelope.toString().takeIf { text -> text.utf8Size() <= 2 * 1024 * 1024 }
        }
        val nonce = candidate?.takeIf { marked != null }
        val wire = marked ?: run {
            if (candidate != null) envelope.remove("streamRows")
            envelope.toString()
        }
        return suspendCancellableCoroutine { continuation ->
            continuation.invokeOnCancellation { cancel(lease, cancellation) }
            val release = permit?.transfer()
            fun finished() {
                try { cancellation.close() } finally { release?.invoke() }
            }
            try {
                workers.execute {
                    try {
                        val start = if (nonce != null) System.nanoTime() else 0L
                        val result = JSONObject(transport.load(wire, cancellation))
                        require(result.getString("kind") == "resource_result" && result.getString("requestId") == lease.id)
                        require(result.get("generation") is Number && result.get("generation").toString() == lease.generation.toString())
                        require(capturedRequest.matches(result.getJSONObject("request"))) { "Mismatched resource request" }
                        check(!result.getBoolean("cancelled")) { "Resource request cancelled" }
                        val array = result.getJSONArray("groups")
                        val groups = (0 until array.length()).map { index ->
                            val group = array.getJSONObject(index)
                            val status = group.getString("status")
                            require(status in setOf("ready", "error", "timeout", "cancelled"))
                            val error = group.optJSONObject("error")
                            // A failure cannot also contain a payload, including a non-object value.
                            val code = error?.getString("code")?.takeIf { status == "ready" || group.isNull("content") }
                            val httpStatus = if (status == "error" && code == "http") {
                                (error.opt("status") as? Int)?.takeIf { it in 100..599 && it !in 200..299 }
                            } else null
                            VortxResourceGroup(group.getString("addonId"), status, group.optJSONObject("content")?.toString(),
                                code, httpStatus)
                        }
                        require(groups.map { it.addonId }.toSet().size == groups.size)
                        require(groups.all { group -> capturedAddons.any { it.id == group.addonId } })
                        val sizes = if (nonce != null) IntArray(groups.size) else null
                        groups.forEachIndexed { index, group ->
                            // Validate the original parsed response. Only the immutable string crosses
                            // the worker boundary, so a consumer cannot mutate another reader's data.
                            val items = if (group.status == "ready") {
                                array.getJSONObject(index).getJSONObject("content").resourceItems(capturedRequest.resource)
                            } else emptyList()
                            if (sizes != null) sizes[index] = items.size
                            if (group.status == "ready") require(requireNotNull(group.contentBytes) <= maxResponseBytes) {
                                "Resource response exceeded body limit"
                            }
                            if (capturedRequest.resource == VortxResourceRequest.Resource.META) require(items.all {
                                it.getString("id") == capturedRequest.id && it.getString("type") == capturedRequest.type
                            }) { "Metadata response identity mismatch" }
                        }
                        val emptyStream = capturedRequest.resource == VortxResourceRequest.Resource.STREAM &&
                            groups.singleOrNull()?.status == "ready" &&
                            array.getJSONObject(0).getJSONObject("content").getJSONArray("streams").length() == 0
                        val snapshot = VortxResourceSnapshot(ownerId, lease.id, lease.generation, capturedRequest, groups,
                            capturedAddons.associate { it.id to it.transportUrl }, singleEmptyStream = emptyStream)
                        if (nonce != null && sizes != null && result.opt("cancelled") == false) {
                            val before = System.nanoTime()
                            val counts = try {
                                NativeStreamRows.read(result.optJSONObject("streamRows"), nonce, capturedAddons, groups, sizes)
                            } catch (_: Exception) { null }
                            val now = System.nanoTime()
                            if (now - start < budgetMs * 1_000_000L && now - before < 50_000_000L) snapshot.rowCounts = counts
                        }
                        check(accepts(snapshot)) { "Resource request superseded" }
                        continuation.resume(snapshot)
                    } catch (error: Throwable) { continuation.resumeWithException(error) }
                    finally { finished() }
                }
            } catch (error: Throwable) {
                try { cancel(lease, cancellation) } finally { finished() }
                continuation.resumeWithException(error)
            }
        }
    }
}

/** Host free is deferred until every in-flight blocking JNI call returns. */
internal class VortxJniResourceTransport : VortxResourceTransport, AutoCloseable {
    private var host = run {
        check(VortxCore.isAvailable()) { "Native engine unavailable" }
        check(VortxCore.nativeResourceHostAbiVersion() == 1) { "Native resource ABI mismatch" }
        VortxCore.nativeResourceHostNew().also { check(it != 0L) { "Native resource host unavailable" } }
    }
    private var users = 0
    private var closed = false

    @Synchronized override fun close() { closed = true; freeIfIdle() }
    @Synchronized private fun acquire(): Long { check(!closed); users++; return host }
    @Synchronized private fun release() { users--; freeIfIdle() }
    private fun freeIfIdle() {
        if (closed && users == 0 && host != 0L) { val old = host; host = 0; VortxCore.nativeResourceHostFree(old) }
    }
    override fun makeCancellation(): VortxResourceCancellation = Token()
    override fun load(requestJson: String, cancellation: VortxResourceCancellation): String {
        val pointer = acquire()
        try {
            val token = cancellation as Token
            return checkNotNull(VortxCore.nativeResourceHostLoadJson(pointer, requestJson, token.handle))
        } finally { release() }
    }
    private class Token : VortxResourceCancellation {
        var handle = VortxCore.nativeCancelNew().also { check(it != 0L) }
            private set
        @Synchronized override fun cancel() { if (handle != 0L) VortxCore.nativeCancelCancel(handle) }
        @Synchronized override fun close() {
            val old = handle; handle = 0
            if (old != 0L) VortxCore.nativeCancelFree(old)
        }
    }
}
