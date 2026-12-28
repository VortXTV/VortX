package com.vortx.android.engine

import java.io.InputStream
import java.io.OutputStream
import org.json.JSONObject

/** An operation belongs to the exact account mount and active profile captured before the picker.
 * File IO runs outside the session monitor. Confirmation publishes one verified checkpoint.
 */
internal class NativeHistoryTransfer(
    private val session: VortxNativeSession,
    private val owner: VortxNativeOwner,
    private val writer: (Write) -> Unit,
    private val mounted: () -> Boolean,
) {
    class Write(
        val session: VortxNativeSession, val owner: VortxNativeOwner, val action: JSONObject,
        val verifyCandidate: (VortxNativeRuntime) -> Unit, val beforeCommit: () -> Unit,
    )

    val updates get() = session.updates

    inner class Export(val bytes: ByteArray, val count: Int, val skipped: Int) {
        // Document providers may stall. Never hold the Session lock while writing into one.
        fun writeTo(output: OutputStream, active: () -> Boolean) {
            var offset = 0
            while (offset < bytes.size) {
                check(active() && current())
                val length = minOf(64 * 1024, bytes.size - offset)
                output.write(bytes, offset, length)
                offset += length
            }
            check(active() && current())
        }
    }
    class Preview(
        internal val issuer: NativeHistoryTransfer,
        internal val update: Long,
        internal val entries: List<WatchHistoryFile.Entry>,
        internal val localPosters: Map<String, String>,
        val trakt: Boolean,
        val duplicates: Int,
        val unavailable: Int,
        val unchanged: Int,
    ) {
        val skipped get() = duplicates + unavailable + unchanged
        val count get() = entries.size
        val completed = entries.count { it.watched }
    }

    fun current(): Boolean = runCatching { mounted() && session.retainsPlaybackOwner(owner) }.getOrDefault(false)

    private fun snapshot() = session.withCurrentRead { read ->
        check(read.owner == owner && current())
        val playback = session.resolve(JSONObject().put("kind", "profile_playback").put("profileId", owner.profileID), owner)
        check(playback.getString("kind") == "profile_playback" && playback.getString("profileId") == owner.profileID)
        Triple(read.state.getJSONObject("libraries").getJSONObject(owner.profileID), playback, session.updates.value)
    }

    fun prepareExport(format: WatchHistoryFile.Format): Export {
        val (library, playback, update) = snapshot()
        val rows = WatchHistoryFile.project(playback, library = library)
        val bytes = if (rows.entries.isEmpty()) ByteArray(0) else WatchHistoryFile.encode(rows.entries, format)
        check(current() && session.updates.value == update)
        return Export(bytes, rows.entries.size, rows.skipped)
    }

    fun prepareImport(input: InputStream, trakt: Boolean = false): Preview {
        check(current())
        val file = if (trakt) WatchHistoryFile.readTrakt(input) else WatchHistoryFile.read(input)
        val (library, playback, update) = snapshot()
        val index = NativeResumeIndex(library)
        val rows = WatchHistoryFile.linkedRows(file.entries, index, library.takeIf { trakt })
        val existing = WatchHistoryFile.project(playback, library = library).entries.associateBy { index.key(it.videoId) }
        val contexts = library.optJSONObject("watchContexts")
        val latestContext = mutableMapOf<String, Long>()
        // A movie and an episode use different unit keys but must never share a title identity.
        // Check the whole title before filtering older rows, including unsaved and dismissed units.
        val incomingTypes = file.entries.associate { index.key(it.metaId) to it.type }
        fun checkType(id: String, type: String) {
            incomingTypes[index.key(id)]?.let { require(it == type) }
        }
        val savedNames = mutableMapOf<String, String>()
        val items = library.getJSONArray("items")
        repeat(items.length()) { index ->
            val item = items.getJSONObject(index)
            if (item.getString("kind") == "standard") {
                val id = item.getString("id")
                checkType(id, item.getString("type"))
                (item.opt("name") as? String)?.takeIf { it.isNotBlank() }?.let { savedNames[id] = it }
            }
        }
        existing.values.forEach { checkType(it.metaId, it.type) }
        if (contexts != null) for (unit in contexts.keys()) {
            val context = contexts.getJSONObject(unit)
            val key = index.key(unit)
            latestContext[key] = maxOf(latestContext[key] ?: 0L, context.optLong("updatedAt"))
            val id = context.getString("metaId")
            val type = context.opt("type") as? String ?: if (unit != id) "series" else continue
            checkType(id, type)
        }
        val posters = mutableMapOf<String, String>()
        val incoming = rows.mapNotNull { entry ->
            val context = contexts?.optJSONObject(entry.videoId)
            val key = index.key(entry.videoId)
            val prior = existing[key]
            require(context == null || (context.getString("metaId") == entry.metaId &&
                (context.isNull("type") || context.getString("type") == entry.type)))
            require(prior == null || WatchHistoryFile.sameUnit(prior, entry, index))
            // Suppress old evidence even when a dismissal or reset hid the unit from the UI.
            val local = maxOf(prior?.watchedAt ?: 0L, latestContext[key] ?: 0L,
                index.lastChange(entry.metaId, entry.videoId))
            if (entry.watchedAt <= local) return@mapNotNull null
            // The native merge replaces the entire context at a newer timestamp. Keep existing
            // artwork entirely local, and do not erase a known title or runtime on a sparse import.
            (context?.opt("poster") as? String)?.let { posters[entry.videoId] = it }
            val duration = context?.optLong("durationMs")?.takeIf { it > 0 } ?: prior?.durationMs ?: 0L
            val name = (context?.opt("name") as? String)?.takeIf { it.isNotBlank() && it != entry.metaId }
                ?: prior?.title?.takeIf { it != entry.metaId } ?: savedNames[entry.metaId]
            entry.copy(
                title = if (entry.title == entry.metaId && name != null) name else entry.title,
                durationMs = if (entry.durationMs == 0L && duration >= entry.offsetMs) duration else entry.durationMs,
            )
        }
        check(current() && session.updates.value == update)
        return Preview(this, update, incoming, posters, trakt, file.duplicates, file.skipped,
            file.entries.size - incoming.size)
    }

    fun commit(preview: Preview, active: () -> Boolean) {
        require(preview.issuer === this && preview.count > 0)
        fun guard() = check(active() && current() && session.updates.value == preview.update)
        guard()
        val log = JSONObject()
        val contexts = JSONObject()
        for (e in preview.entries) {
            log.put(e.videoId, JSONObject().put("resume_ms", e.offsetMs).put("resume_at", e.watchedAt)
                .put("watched_at", if (e.watched) e.watchedAt else 0L).put("times_watched", e.timesWatched))
            contexts.put(e.videoId, JSONObject().put("metaId", e.metaId)
                .put("videoId", e.videoId.takeUnless { it == e.metaId })
                .put("type", e.type).put("name", e.title).put("poster", preview.localPosters[e.videoId])
                .put("durationMs", e.durationMs).put("updatedAt", e.watchedAt))
        }
        val action = JSONObject().put("type", "merge_watch_document").put("profileId", owner.profileID)
            .put("log", log).put("contexts", contexts)
        guard()
        writer(Write(session, owner, action, verifyCandidate = { candidate ->
            val state = JSONObject(candidate.stateJson())
            check(state.getString("activeProfileId") == owner.profileID)
            val library = state.getJSONObject("libraries").getJSONObject(owner.profileID)
            val signals = library.getJSONObject("watchLog")
            val metadata = library.getJSONObject("watchContexts")
            for (e in preview.entries) {
                val signal = signals.getJSONObject(e.videoId)
                check(signal.getLong("resume_at") == e.watchedAt && signal.getLong("resume_ms") == e.offsetMs)
                if (e.watched) check(signal.getLong("watched_at") == e.watchedAt &&
                    signal.getLong("times_watched") >= e.timesWatched)
                check(metadata.getJSONObject(e.videoId).getString("metaId") == e.metaId)
            }
        }, beforeCommit = ::guard))
    }
}
