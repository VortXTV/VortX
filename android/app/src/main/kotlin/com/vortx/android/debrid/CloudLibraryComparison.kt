package com.vortx.android.debrid

import com.vortx.android.engine.OHJson
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import java.io.ByteArrayOutputStream
import java.io.InputStream
import org.json.JSONObject

/** Local equality only. No source name, hash or path is sent to the provider. */
internal data class CloudLibraryFile(val hash: String, val filename: String, val bytes: Long) {
    override fun toString() = "CloudLibraryFile(redacted)"
}

internal fun StreamSource.cloudLibraryFile(): CloudLibraryFile? {
    val hash = torrentRouteHash() ?: return null
    if (ytId != null || vortxProvider != null || nzbUrl != null || nzbUrls.isNotEmpty() ||
        usenetServers.isNotEmpty() || fileMustInclude != null) return null
    val name = filename?.takeIf { it.length in 1..512 && it.isNotBlank() && it == it.trim() &&
        it.none { c -> c.isISOControl() || c in "/\\?#" } } ?: return null
    val bytes = videoSize?.takeIf { it > 0 } ?: return null
    return CloudLibraryFile(hash, name, bytes)
}

/** A positive listing is only a candidate. Confirm its exact transfer AND file again before presentation. */
internal object CloudLibraryComparison {
    const val MAX_ROWS = 100
    const val MAX_ITEMS = 4
    const val MAX_BYTES = 1024 * 1024
    const val LIFETIME_MS = 15_000L

    fun envelope(input: InputStream): JSONObject {
        val bytes = ByteArrayOutputStream()
        val block = ByteArray(8192)
        while (true) {
            val count = input.read(block)
            if (count < 0) break
            require(count > 0 && bytes.size() + count <= MAX_BYTES)
            bytes.write(block, 0, count)
        }
        val raw = bytes.toByteArray()
        OHJson.Obj(raw) // Reject duplicate keys, lossy UTF-8 and trailing data before platform decoding.
        return JSONObject(raw.toString(Charsets.UTF_8)).also { require(it.opt("success") == true) }
    }

    private data class Transfer(val id: Int, val fileId: Int, val file: CloudLibraryFile)

    private fun selection(item: JSONObject, episode: DebridResolver.Episode?): Transfer? {
        if (item.opt("download_present") != true || item.opt("download_finished") != true) return null
        val hash = (item.opt("hash") as? String)?.lowercase() ?: return null
        val id = (item.opt("id") as? Int)?.takeIf { it > 0 } ?: return null
        val raw = item.optJSONArray("files") ?: return null
        if (raw.length() !in 1..512) return null
        val files = ArrayList<DebridResolver.DebridFile>()
        val seen = hashSetOf<Int>()
        for (index in 0 until raw.length()) {
            val row = raw.optJSONObject(index) ?: return null
            val fileId = row.opt("id") as? Int ?: return null
            if (fileId < 0 || !seen.add(fileId)) return null
            val name = row.opt("name") as? String ?: return null
            val leaf = name.substringAfterLast('/')
            if (name.length > 1024 || leaf.isBlank() || '\\' in name ||
                (!row.isNull("short_name") && row.opt("short_name") != leaf)) return null
            val size = when (val n = row.opt("size")) {
                is Int -> n.toLong()
                is Long -> n
                else -> return null
            }
            if (size < 0L) return null
            files += DebridResolver.DebridFile(fileId, name, leaf, size, row.opt("mimetype") as? String)
        }
        // A torrent index is never a provider's file id. Match the resolver's semantic episode choice,
        // or the unique largest video for a film, then require exact structured filename and byte count.
        val file = DebridFileSelection.pick(files, episode, null, requireEpisodeMatch = true)
            ?.takeIf { it.isVideo && it.size > 0 } ?: return null
        if (files.count { it.shortName == file.shortName } != 1 ||
            (episode == null && files.count { it.isVideo && it.size == file.size } != 1)) return null
        return Transfer(id, file.id, CloudLibraryFile(hash, file.shortName, file.size))
    }

    suspend fun compare(
        requested: Set<CloudLibraryFile>, episode: DebridResolver.Episode?,
        present: (JSONObject) -> Boolean, read: suspend (Int?) -> JSONObject,
    ): Set<CloudLibraryFile> {
        if (requested.size !in 1..MAX_ROWS) return emptySet()
        val list = read(null).getJSONArray("data")
        require(list.length() <= 1000)
        val rows = List(list.length()) { list.getJSONObject(it) }
        val byHash = rows.groupBy { (it.opt("hash") as? String)?.lowercase() }
        val ids = rows.groupingBy { it.opt("id") as? Int }.eachCount()
        val candidates = requested.asSequence().map { it.hash }.distinct().mapNotNull { hash ->
            val row = byHash[hash]?.singleOrNull() ?: return@mapNotNull null
            if (!present(row)) return@mapNotNull null
            selection(row, episode)?.takeIf { it.file in requested && ids[it.id] == 1 }
        }.take(MAX_ITEMS).toList()
        return candidates.mapNotNullTo(linkedSetOf()) { candidate ->
            val fresh = read(candidate.id).getJSONObject("data")
            if (!present(fresh)) return@mapNotNullTo null
            val observed = selection(fresh, episode)
            candidate.file.takeIf { observed == candidate }
        }
    }
}

/** A temporary list filter. Keep source objects, section order and every existing playback decision intact. */
internal class LibrarySourceCheck(
    private val rows: List<StreamSource>,
    private val current: () -> Boolean,
    private val read: suspend (Set<CloudLibraryFile>, () -> Boolean) -> Set<CloudLibraryFile>,
) {
    suspend fun matches(mounted: () -> Boolean): List<StreamSource>? {
        val active = { mounted() && current() }
        if (!active() || rows.size !in 1..CloudLibraryComparison.MAX_ROWS) return null
        val requested = rows.mapNotNullTo(linkedSetOf()) { it.cloudLibraryFile() }
        if (requested.isEmpty()) return null
        val hits = read(requested, active)
        return rows.filter { it.cloudLibraryFile() in hits }.takeIf { active() }
    }

    fun valid(start: Long, now: Long): Boolean = start >= 0 && now >= start &&
        now - start < CloudLibraryComparison.LIFETIME_MS && current()
}

internal fun libraryMatchesOnly(groups: List<StreamGroup>, matches: List<StreamSource>?): List<StreamGroup> {
    if (matches.isNullOrEmpty()) return groups
    // Retain even an empty section. TV uses the original ordinal to key groups without a transport id.
    val exact = java.util.Collections.newSetFromMap(java.util.IdentityHashMap<StreamSource, Boolean>())
    exact.addAll(matches)
    return groups.map { group -> group.copy(streams = group.streams.filter { it in exact }) }
}

/** Display-only. Rows with the same torrent or visible id can still refer to different files. */
internal class LibrarySourceOrder(matches: List<StreamSource>) {
    private val exact = java.util.Collections.newSetFromMap(java.util.IdentityHashMap<StreamSource, Boolean>())
        .apply { addAll(matches) }

    fun promoted(rows: List<StreamSource>): List<StreamSource> {
        if (exact.isEmpty()) return rows
        val firstOther = rows.indexOfFirst { it !in exact }
        if (firstOther < 0 || rows.indexOfLast { it in exact } <= firstOther) return rows
        val (verified, others) = rows.partition { it in exact }
        return verified + others
    }
}
