package com.vortx.android.engine

import com.vortx.android.model.PlaybackContext
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/** Device-local opt-in. Stored witnesses cannot open a server or establish a playback position by themselves. */
internal class ServerEditionHistory(private val directory: File) {
    class Grant(val viewer: String, val nonce: UUID)
    class Point(val digest: String, val offset: Long, val duration: Long, val updatedAt: Long) {
        init { require(digest.matches(hex) && offset > 0 && offset < duration && updatedAt > 0) }
    }
    private class State(val grant: Grant, val records: Map<String, Point>)
    private val cache = mutableMapOf<String, State?>()

    companion object {
        private val hex = Regex("[0-9a-f]{64}")
        fun digest(vararg fields: Any?): String {
            val input = JSONArray(fields.toList()).toString().toByteArray(Charsets.UTF_8)
            return MessageDigest.getInstance("SHA-256").digest(input)
                .joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }
        }

        fun video(owner: VortxNativeOwner, context: PlaybackContext) = digest(
            "video-v1", owner.scope.digest, owner.profileID, context.type, context.contentId, context.videoId,
            context.season, context.episode,
        )

        fun proof(grant: Grant, video: String, file: String) =
            digest("edition-v1", grant.viewer, grant.nonce.toString(), video, file)
    }

    @Synchronized fun grant(account: String, profile: String, cachedOnly: Boolean = false): Grant? {
        val viewer = digest("viewer-v1", account, profile)
        if (!cachedOnly && viewer !in cache) cache[viewer] = read(viewer)
        return cache[viewer]?.grant
    }

    @Synchronized fun change(account: String, profile: String, expected: Grant?, enabled: Boolean,
                             current: () -> Boolean = { true }): Boolean {
        if (grant(account, profile) !== expected || !current()) return false
        val viewer = digest("viewer-v1", account, profile)
        val next = if (enabled) State(Grant(viewer, UUID.randomUUID()), emptyMap()) else null
        return write(viewer, next)
    }

    @Synchronized fun saved(grant: Grant, video: String): Point? =
        cache[grant.viewer]?.takeIf { it.grant === grant }?.records?.get(video)

    @Synchronized fun record(grant: Grant, video: String, point: Point?, before: Long) {
        val state = cache[grant.viewer]?.takeIf { it.grant === grant } ?: return
        val previous = state.records[video]?.updatedAt ?: 0L
        if (point != null && point.updatedAt <= maxOf(previous, before)) return
        if (point == null && (previous == 0L || previous > before)) return
        val records = LinkedHashMap(state.records)
        records.remove(video)
        if (point != null) records[video] = point
        if (records.size > 64) records.remove(records.keys.first())
        write(grant.viewer, State(grant, records))
    }

    private fun read(viewer: String): State? = runCatching {
        val file = File(directory, viewer)
        require(file.length() in 1..32768)
        val json = JSONObject(file.readText())
        require(json.length() == 2 && json.opt("grant") is String)
        val grant = Grant(viewer, UUID.fromString(json.getString("grant")))
        val rows = json.getJSONArray("rows")
        require(rows.length() <= 64)
        val records = linkedMapOf<String, Point>()
        for (index in 0 until rows.length()) {
            val row = rows.getJSONArray(index)
            require(row.length() == 5)
            val key = row.get(0) as String
            require(key.matches(hex) && key !in records)
            fun number(i: Int): Long = when (val n = row.get(i)) {
                is Int -> n.toLong()
                is Long -> n
                else -> error("Invalid position")
            }
            records[key] = Point(row.get(1) as String, number(2), number(3), number(4))
        }
        State(grant, records)
    }.getOrNull()

    private fun write(viewer: String, next: State?): Boolean = runCatching {
        val file = File(directory, viewer)
        if (next == null) {
            Files.deleteIfExists(file.toPath())
        } else {
            val rows = JSONArray()
            next.records.forEach { (video, point) ->
                rows.put(JSONArray(listOf(video, point.digest, point.offset, point.duration, point.updatedAt)))
            }
            val json = JSONObject().put("grant", next.grant.nonce.toString()).put("rows", rows)
            directory.mkdirs()
            val pending = File.createTempFile("edition", ".part", directory)
            try {
                pending.writeText(json.toString())
                Files.move(pending.toPath(), file.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
            } finally { pending.delete() }
        }
        cache[viewer] = next
        true
    }.getOrDefault(false)
}
