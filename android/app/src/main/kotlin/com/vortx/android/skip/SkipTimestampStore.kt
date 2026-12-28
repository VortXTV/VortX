package com.vortx.android.skip

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption

/// One raw remote span, stored unclamped (ms + nullable bounds) so a different rip's duration re-derives
/// the clamped segment on read instead of baking one file's runtime into the cache. Mirrors Apple
/// `StoredSpan`.
data class StoredSpan(val kind: String, val startMs: Int?, val endMs: Int?, val confidence: Double? = null,
                      val releaseMatched: Boolean = false, val identityMatched: Boolean = false)

/// Tiny disk cache for crowd skip timestamps: hits live 14 days, misses 1 day (the databases grow, so a
/// missing title is worth re-asking tomorrow but not every single play). The Android analogue of the Apple
/// `actor SkipTimestampStore`, with the actor replaced by a [Mutex] (the parity map's "actor -> Mutex")
/// and the caches-dir file replaced by a JSON file in the app cache dir. All disk I/O runs off the main
/// thread on [Dispatchers.IO].
class SkipTimestampStore(private val file: File) {

    data class Entry(
        val fetchedAt: Long,          // epoch millis (Apple uses a `Date`; ms keeps the TTL math trivial)
        val spans: List<StoredSpan>,
        val introEstimateMs: Int? = null,
        val storyAware: Boolean = true,
    ) {
        companion object {
            fun miss(): Entry = Entry(System.currentTimeMillis(), emptyList(), null)
        }
    }

    private val mutex = Mutex()
    // Keep the original JSON object for small caches. Larger ones use the same format per page.
    private val parts = file.resolveSibling(file.name + ".parts")
    private var pages = HashMap<Int, MutableMap<String, Entry>>()
    // Keep a revision only for explicitly edited cuts. A late GET must not undo a submission.
    private val edits = mutableMapOf<String, Long>()

    internal suspend fun revision(key: String): Long = mutex.withLock { edits[key] ?: 0L }

    // Keep the complete read, pruning, JSON assembly and atomic replace off the caller's thread.
    private suspend fun <T> access(block: () -> T): T = withContext(Dispatchers.IO) {
        mutex.withLock { block() }
    }

    internal suspend fun store(entry: Entry, key: String, revision: Long): Boolean = access {
        if ((edits[key] ?: 0L) != revision) return@access false
        put(entry, key)
        true
    }

    suspend fun entry(key: String): Entry? = access {
        val id = page(key)
        pages.getValue(id)[key]?.takeIf { fresh(it, System.currentTimeMillis()) }
    }

    suspend fun store(entry: Entry, key: String) = access { put(entry, key) }

    suspend fun introEstimate(key: String): Int? = entry(key)?.introEstimateMs

    suspend fun invalidate(key: String) = access {
        edits[key] = (edits[key] ?: 0L) + 1L
        put(null, key)
    }

    /// Hits live 14 days; misses (empty spans) 1 day. Same policy as Apple `SkipTimestampStore.ttl(for:)`,
    /// in milliseconds (Apple's are seconds).
    private fun ttl(entry: Entry): Long = if (entry.spans.isEmpty()) MISS_TTL_MS else HIT_TTL_MS

    // Check the timestamp before subtracting. A clock rollback or a damaged row cannot prove freshness.
    private fun fresh(entry: Entry, now: Long) = entry.fetchedAt in 1L..now && now - entry.fetchedAt < ttl(entry)

    private fun part(key: String): Int {
        val hash = key.hashCode()
        return (hash xor (hash ushr 16)) and 63
    }

    private fun read(source: File): MutableMap<String, Entry> {
        if (!source.isFile) return HashMap()
        return runCatching {
            val root = JSONObject(source.readText(Charsets.UTF_8))
            val rows = HashMap<String, Entry>()
            val now = System.currentTimeMillis()
            for (key in root.keys()) {
                val obj = root.optJSONObject(key) ?: continue
                val compatible = key.startsWith("skipdb:v3:") || key.startsWith("customskip:v3:") ||
                    key.startsWith("skipdb:v2:") || key.startsWith("customskip:v2:")
                val entry = obj.toEntry(compatible) ?: continue
                if (fresh(entry, now)) rows[key] = entry
            }
            rows
        }.getOrElse { HashMap() }
    }

    private fun page(key: String): Int {
        if (pages.isEmpty() && !parts.isDirectory) {
            pages[SINGLE] = read(file)
            splitIfNeeded()
        }
        if (SINGLE in pages) return SINGLE
        val id = part(key)
        pages.getOrPut(id) { read(parts.resolve("$id.json")) }
        return id
    }

    private fun put(entry: Entry?, key: String) {
        val id = page(key)
        val rows = pages.getValue(id)
        if (entry == null) rows.remove(key) else rows[key] = entry
        val now = System.currentTimeMillis()
        rows.entries.removeAll { !fresh(it.value, now) }
        if (id == SINGLE && splitIfNeeded()) return
        val target = if (id == SINGLE) file else parts.resolve("$id.json")
        runCatching {
            val parent = requireNotNull(target.absoluteFile.parentFile)
            parent.mkdirs()
            val temp = File.createTempFile("skip-", ".tmp", parent)
            try {
                write(rows, temp)
                Files.move(temp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
            } finally {
                temp.delete()
            }
        }
    }

    private fun write(rows: Map<String, Entry>, target: File) {
        val root = JSONObject()
        for ((key, entry) in rows) root.put(key, entry.toJson())
        target.writeText(root.toString(), Charsets.UTF_8)
    }

    // A complete directory takes precedence over the legacy file. Until the rename succeeds
    // an interruption leaves that file authoritative. Never read a partially staged directory.
    private fun splitIfNeeded(): Boolean {
        val rows = pages[SINGLE]?.takeIf { it.size > 512 } ?: return false
        val split = HashMap<Int, MutableMap<String, Entry>>()
        for ((key, entry) in rows) split.getOrPut(part(key)) { HashMap() }[key] = entry
        val staged = file.resolveSibling(file.name + ".pending")
        try {
            if (staged.exists()) check(staged.deleteRecursively())
            check(staged.mkdir())
            for ((id, page) in split) write(page, staged.resolve("$id.json"))
            Files.move(staged.toPath(), parts.toPath(), StandardCopyOption.ATOMIC_MOVE)
        } catch (_: Exception) {
            staged.deleteRecursively()
            return false
        }
        pages = split
        file.delete()
        return true
    }

    private fun Entry.toJson(): JSONObject {
        val obj = JSONObject()
        obj.put("fetchedAt", fetchedAt)
        obj.put("storyAware", storyAware)
        val arr = JSONArray()
        for (span in spans) {
            val s = JSONObject()
            s.put("kind", span.kind)
            if (span.startMs != null) s.put("startMs", span.startMs) else s.put("startMs", JSONObject.NULL)
            if (span.endMs != null) s.put("endMs", span.endMs) else s.put("endMs", JSONObject.NULL)
            span.confidence?.let { s.put("confidence", it) }
            if (span.releaseMatched) s.put("releaseMatched", true)
            if (span.identityMatched) s.put("identityMatched", true)
            arr.put(s)
        }
        obj.put("spans", arr)
        if (introEstimateMs != null) obj.put("introEstimateMs", introEstimateMs)
        return obj
    }

    private fun JSONObject.toEntry(compatible: Boolean): Entry? {
        val fetchedAt = optLong("fetchedAt", 0L)
        val spansArr = optJSONArray("spans")
        if (compatible && spansArr == null) return null
        val spans = mutableListOf<StoredSpan>()
        if (spansArr != null) {
            for (i in 0 until spansArr.length()) {
                val s = spansArr.optJSONObject(i) ?: continue
                // The direct path always writes the effective confidence, even for legacy wire spans.
                // A damaged row must not default back to high confidence or become a known miss.
                if (compatible) {
                    val kind = s.opt("kind") as? String ?: continue
                    if (kind != "post_credit" && SkipSegment.Kind.fromRaw(kind) == null) continue
                    val start = s.exactMs("startMs") ?: continue
                    val end = if (s.has("endMs") && s.isNull("endMs")) null else s.exactMs("endMs") ?: continue
                    val confidence = (s.opt("confidence") as? Number)?.toDouble()?.takeIf { it in 0.0..1.0 } ?: continue
                    spans.add(StoredSpan(kind, start, end, confidence, releaseMatched = s.opt("releaseMatched") == true,
                        identityMatched = s.opt("identityMatched") == true))
                } else {
                    spans.add(StoredSpan(s.optString("kind"), s.optIntOrNull("startMs"), s.optIntOrNull("endMs")))
                }
            }
            if (compatible && spansArr.length() > 0 && spans.isEmpty()) return null
        }
        val estimate = if (compatible) exactMs("introEstimateMs")?.takeIf { it >= 0 } else optIntOrNull("introEstimateMs")
        return Entry(fetchedAt = fetchedAt, spans = spans, introEstimateMs = estimate,
            storyAware = opt("storyAware") == true)
    }

    private fun JSONObject.exactMs(key: String): Int? {
        val value = opt(key) as? Number ?: return null
        return runCatching { value.toString().toBigDecimal().intValueExact() }.getOrNull()
    }

    companion object {
        private const val SINGLE = -1
        private const val HIT_TTL_MS = 14L * 86_400_000L
        private const val MISS_TTL_MS = 86_400_000L
    }
}

/// Like `optInt` but null (not 0) for a missing or JSON-null value, so the nullable ms bounds survive a
/// round-trip through the disk cache.
internal fun JSONObject.optIntOrNull(key: String): Int? {
    if (!has(key) || isNull(key)) return null
    return optInt(key)
}
