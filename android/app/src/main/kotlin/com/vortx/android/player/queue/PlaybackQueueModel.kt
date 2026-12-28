package com.vortx.android.player.queue

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.PreferredEpisode
import org.json.JSONArray
import org.json.JSONObject
import org.json.JSONTokener
import java.lang.ref.WeakReference
import java.security.MessageDigest
import java.util.UUID
import kotlin.random.Random

/** Upcoming catalog targets only. No resolved streams, credentials, playback leases or progress. */
internal data class PlaybackQueueEntry(val id: String, val item: MetaItem)

internal enum class QueueOrderAction { SHUFFLE, REPEAT_ALL }

/** Local playback only. UUIDs distinguish two copies of the same episode. Never encoded or synced. */
internal data class PlaybackQueueOrder(
    val epoch: Long = 0,
    val shuffle: List<String>? = null,
    val repeatAll: Boolean = false,
    val played: Set<String> = emptySet(),
    val cursor: String? = null,
    val mountProof: Any? = null,
    val playNext: List<String> = emptyList(),
    val cycle: List<String>? = null,
) {
    val active get() = shuffle != null || repeatAll

    /** Rotate around the accepted item, then apply explicit Play next choices ahead of the rotation. */
    fun ordered(items: List<PlaybackQueueEntry>): List<PlaybackQueueEntry> {
        if (shuffle == null && !repeatAll) return items
        val byId = items.associateBy { it.id }
        val sequence = (cycle ?: shuffle)?.mapNotNull(byId::get) ?: items
        val split = if (cycle == null) sequence.indexOfFirst { it.id == cursor } + 1 else 0
        return playNext.mapNotNull(byId::get) + (sequence.drop(split) + sequence.take(split)).filterNot { it.id in playNext }
    }
}

internal data class PlaybackQueueState(
    val owner: ContinueWatchingOwner? = null,
    val revision: Long = 0L,
    val ready: Boolean = false,
    val entries: List<PlaybackQueueEntry> = emptyList(),
    val error: String? = null,
    val order: PlaybackQueueOrder = PlaybackQueueOrder(),
) {
    // Repeating retains spent rows only in memory. A restart or explicit playlist save sees upcoming titles.
    val savedEntries get() = entries.filterNot { it.id in order.played }
}

/** Bounded catalog-only snapshot for playlist save/import UI; never a playback capability. */
internal data class PlaybackQueuePlaylistSnapshot(
    val items: List<MetaItem>,
    val remainingCapacity: Int,
)

/** An in-memory capability: every queue edit and every original owner transition revokes it. */
internal class PlaybackQueueToken internal constructor(
    val owner: ContinueWatchingOwner,
    val revision: Long,
    val entry: PlaybackQueueEntry,
    val orderEpoch: Long = 0,
    val episodeRevision: Long? = null,
) {
    val proof = Any()
    private var mounted: WeakReference<Any>? = null
    fun bindMount(playable: Any) { mounted = WeakReference(playable) }
    fun retireMount() { mounted = null }
    fun ownsMount(playable: Any) = mounted?.get() === playable
}

internal object PlaybackQueueModel {
    const val MAX_ENTRIES = 100

    fun capture(state: PlaybackQueueState, owner: ContinueWatchingOwner, id: String, episodeRevision: Long? = null): PlaybackQueueToken? =
        state.takeIf { it.ready && it.owner == owner }?.entries?.firstOrNull { it.id == id }
            ?.let { PlaybackQueueToken(owner, state.revision, it, state.order.epoch, episodeRevision) }

    fun accepts(state: PlaybackQueueState, currentOwner: ContinueWatchingOwner, token: PlaybackQueueToken): Boolean =
        state.ready && currentOwner == token.owner && state.owner == token.owner &&
            state.revision == token.revision && state.order.epoch == token.orderEpoch && state.entries.any { it == token.entry }

    fun toggle(state: PlaybackQueueState, action: QueueOrderAction, seed: Long): PlaybackQueueState {
        val old = state.order
        val next = when (action) {
            QueueOrderAction.SHUFFLE -> {
                val ids = state.entries.map { it.id }
                val mixed = if (old.shuffle != null) null else ids.shuffled(Random(seed)).let {
                    if (it == ids) it.drop(1) + it.take(1) else it
                }
                old.copy(shuffle = mixed)
            }
            QueueOrderAction.REPEAT_ALL -> old.copy(repeatAll = !old.repeatAll, cursor = null,
                played = emptySet(), mountProof = null)
        }
        val entries = if (old.repeatAll && !next.repeatAll) state.savedEntries else state.entries
        val mode = next.copy(epoch = Math.incrementExact(old.epoch), cycle = null).sync(entries)
        return state.copy(entries = entries, order = mode.copy(
            cycle = if (mode.repeatAll) mode.ordered(entries).map { it.id } else null,
        ))
    }

    fun add(state: PlaybackQueueState, owner: ContinueWatchingOwner, item: MetaItem, playNext: Boolean,
            newId: String = UUID.randomUUID().toString()): PlaybackQueueState? {
        if (!state.ready || state.owner != owner || state.entries.size >= MAX_ENTRIES ||
            state.entries.any { it.id == newId }) return null
        val entry = PlaybackQueueEntry(validUuid(newId), catalogOnly(item))
        val priority = if (playNext && (state.order.repeatAll || state.order.shuffle != null))
            listOf(entry.id) + state.order.playNext else state.order.playNext
        return changed(state, if (playNext) listOf(entry) + state.entries else state.entries + entry,
            state.order.copy(playNext = priority))
    }

    /**
     * One playlist import is one immutable state transition. The caller supplies catalog candidates only;
     * production IDs are minted here and never accepted from the cloud playlist wire.
     */
    fun appendCandidates(
        state: PlaybackQueueState,
        owner: ContinueWatchingOwner,
        items: List<MetaItem>,
        newId: () -> String = { UUID.randomUUID().toString() },
    ): PlaybackQueueState? {
        if (!state.ready || state.owner != owner || items.isEmpty() ||
            items.size > MAX_ENTRIES - state.entries.size) return null
        val knownIds = state.entries.mapTo(mutableSetOf()) { it.id }
        val appended = ArrayList<PlaybackQueueEntry>(items.size)
        items.forEach { item ->
            val id = validUuid(newId())
            if (!knownIds.add(id)) return null
            appended += PlaybackQueueEntry(id, catalogOnly(item))
        }
        return changed(state, state.entries + appended)
    }

    fun remove(state: PlaybackQueueState, owner: ContinueWatchingOwner, id: String): PlaybackQueueState? {
        if (!state.ready || state.owner != owner || state.entries.none { it.id == id }) return null
        return changed(state, state.entries.filterNot { it.id == id })
    }

    fun move(state: PlaybackQueueState, owner: ContinueWatchingOwner, id: String, delta: Int,
             visible: List<PlaybackQueueEntry> = state.entries): PlaybackQueueState? {
        if (state.order.active || !state.ready || state.owner != owner || (delta != -1 && delta != 1)) return null
        val index = visible.indexOfFirst { it.id == id }
        if (index < 0) return null
        val neighbor = visible.getOrNull(index + delta) ?: return null
        val from = state.entries.indexOf(visible[index])
        val to = state.entries.indexOf(neighbor)
        if (from < 0 || to < 0 || (to - from) * delta <= 0) return null
        // A hidden row between two visible titles keeps its original position.
        val entries = state.entries.toMutableList()
        java.util.Collections.swap(entries, from, to)
        return changed(state, entries)
    }

    fun consumeAfterAccepted(state: PlaybackQueueState, currentOwner: ContinueWatchingOwner,
                             token: PlaybackQueueToken): PlaybackQueueState? {
        if (!accepts(state, currentOwner, token)) return null
        if (!state.order.repeatAll) return remove(state, currentOwner, token.entry.id)
        val id = token.entry.id
        // Rotate the effective order, including Play next. The stored order may have a different successor.
        val cycle = state.order.ordered(state.entries).map { it.id }
        val split = cycle.indexOf(id) + 1
        return changed(state, state.entries, state.order.copy(cursor = id, mountProof = token.proof,
            cycle = cycle.drop(split) + cycle.take(split),
            played = state.order.played + id, playNext = state.order.playNext - id))
    }

    private fun PlaybackQueueOrder.sync(entries: List<PlaybackQueueEntry>): PlaybackQueueOrder {
        if (entries.isEmpty()) return PlaybackQueueOrder(epoch = epoch)
        val ids = entries.mapTo(linkedSetOf()) { it.id }
        return copy(
            shuffle = shuffle?.let { previous -> previous.filter { it in ids } + (ids - previous.toSet()) },
            played = played.intersect(ids),
            cursor = cursor?.takeIf { it in ids },
            mountProof = mountProof?.takeIf { cursor in ids },
            cycle = cycle?.let { previous ->
                val retained = previous.filter { it in ids }
                val added = ids - previous.toSet()
                if (cursor != null && retained.lastOrNull() == cursor) retained.dropLast(1) + added + cursor
                else retained + added
            },
            playNext = if (shuffle != null || repeatAll) playNext.filter { it in ids } else emptyList(),
        )
    }

    private fun changed(state: PlaybackQueueState, entries: List<PlaybackQueueEntry>, order: PlaybackQueueOrder = state.order) = state.copy(
        revision = Math.incrementExact(state.revision), entries = entries, error = null, order = order.sync(entries),
    )

    /** Namespace is stable across launches, while the in-memory token includes the full owner revision. */
    fun storageKey(owner: ContinueWatchingOwner): String {
        val parts = listOf(owner.accountSlot, owner.principal, owner.profileId,
            if (owner.usesEngineHistory) "engine" else "overlay")
        require(parts.take(3).all { it.isNotBlank() && it.length <= 2048 })
        val framed = parts.joinToString("") { "${it.length}:$it" }.toByteArray(Charsets.UTF_8)
        val digest = MessageDigest.getInstance("SHA-256").digest(framed)
        return "queue.v1." + digest.joinToString("") { "%02x".format(it.toInt() and 0xff) }
    }

    internal fun validUuid(raw: String): String {
        require(raw.length == 36 && UUID.fromString(raw).toString() == raw)
        return raw
    }

    private val unsafeText = Regex(
        """//|\\\\|%[0-9a-f]{2}|[\u202a-\u202e\u2066-\u2069]|\b(?:https?|ftp|file|content|data|magnet|rtsp|smb):|\bwww\.|\bbearer\s+|(?:^|\W)(?:auth(?:orization)?|access[_-]?token|refresh[_-]?token|session|cookie|token|password|passphrase|secret|api[_-]?key|key|credentials?)\s*[:=]""",
        RegexOption.IGNORE_CASE,
    )

    fun catalogText(value: String) = value.isNotBlank() && value.length <= 1024 &&
        value.none(Char::isISOControl) && !unsafeText.containsMatchIn(value)

    private fun String.catalogKey() = catalogText(this) &&
        none { it.isWhitespace() || it.isISOControl() || it in "/?#@&=\\" }

    internal fun catalogOnly(item: MetaItem): MetaItem {
        require(item.type == MediaType.MOVIE || item.type == MediaType.SERIES)
        require(item.id.catalogKey())
        require(item.name.length <= 512 && catalogText(item.name))
        require(!item.liveEvidence && item.liveSource == null)
        // Accept bounded legacy artwork on read, but never persist or reopen a provider URL.
        require(item.poster == null || (item.poster.length <= 4096 && '\u0000' !in item.poster))
        val hint = item.preferredEpisode?.also {
            require(item.type == MediaType.SERIES && it.season >= 0 && it.episode > 0)
            require(it.videoIdentity == null || it.videoIdentity.catalogKey())
        }?.copy(upNext = false)
        return MetaItem(id = item.id, type = item.type, name = item.name, preferredEpisode = hint)
    }
}

/** Unknown/newer records remain untouched on disk: fail the whole load rather than rewrite a subset. */
internal object PlaybackQueueCodec {
    private const val MAX_BYTES = 768 * 1024
    private fun fields(o: JSONObject, allowed: Set<String>) {
        require(o.keys().asSequence().all { it in allowed })
    }
    private fun text(o: JSONObject, key: String): String = (o.opt(key) as? String) ?: error("Invalid queue field")
    private fun optionalText(o: JSONObject, key: String): String? = if (!o.has(key) || o.isNull(key)) null else text(o, key)
    private fun integer(o: JSONObject, key: String): Int {
        val value = o.opt(key)
        require(value is Int || value is Long)
        val long = (value as Number).toLong()
        require(long in Int.MIN_VALUE..Int.MAX_VALUE)
        return long.toInt()
    }

    fun decode(raw: String?): List<PlaybackQueueEntry> {
        if (raw == null) return emptyList()
        require(raw.toByteArray(Charsets.UTF_8).size <= MAX_BYTES)
        require('\u0000' !in raw)
        val input = JSONTokener(raw)
        val doc = input.nextValue() as? JSONObject ?: error("Invalid queue document")
        require(input.nextClean() == '\u0000')
        fields(doc, setOf("schema", "entries"))
        require(integer(doc, "schema") == 1)
        val array = doc.opt("entries") as? JSONArray ?: error("Invalid queue entries")
        require(array.length() <= PlaybackQueueModel.MAX_ENTRIES)
        val entries = (0 until array.length()).map { index ->
            val o = array.opt(index) as? JSONObject ?: error("Invalid queue entry")
            fields(o, setOf("entryId", "id", "type", "name", "poster", "episode"))
            val type = when (text(o, "type")) {
                "movie" -> MediaType.MOVIE
                "series" -> MediaType.SERIES
                else -> error("Unsupported queue media")
            }
            val episode = if (!o.has("episode") || o.isNull("episode")) null else {
                val e = o.opt("episode") as? JSONObject ?: error("Invalid queue episode")
                fields(e, setOf("season", "number", "videoId"))
                PreferredEpisode(integer(e, "season"), integer(e, "number"), optionalText(e, "videoId"))
            }
            PlaybackQueueEntry(PlaybackQueueModel.validUuid(text(o, "entryId")), PlaybackQueueModel.catalogOnly(
                MetaItem(text(o, "id"), type, text(o, "name"), optionalText(o, "poster"), preferredEpisode = episode),
            ))
        }
        require(entries.map { it.id }.toSet().size == entries.size)
        return entries
    }

    fun encode(entries: List<PlaybackQueueEntry>): String {
        require(entries.size <= PlaybackQueueModel.MAX_ENTRIES && entries.map { it.id }.toSet().size == entries.size)
        val array = JSONArray()
        entries.forEach { entry ->
            val item = PlaybackQueueModel.catalogOnly(entry.item)
            val o = JSONObject().put("entryId", PlaybackQueueModel.validUuid(entry.id)).put("id", item.id)
                .put("type", item.type.id).put("name", item.name)
            item.preferredEpisode?.let { e ->
                val hint = JSONObject().put("season", e.season).put("number", e.episode)
                e.videoIdentity?.let { hint.put("videoId", it) }
                o.put("episode", hint)
            }
            array.put(o)
        }
        return JSONObject().put("schema", 1).put("entries", array).toString().also {
            require(it.toByteArray(Charsets.UTF_8).size <= MAX_BYTES)
        }
    }
}
