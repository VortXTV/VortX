package com.vortx.android.home

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.DurableWatchedPlaybackReceipt
import com.vortx.android.engine.WatchHistoryFile
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.player.MoviePlayCoverage
import com.vortx.android.stats.WatchStats
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Only the device's committed playback receipts are counted. Imported and manually edited
 * timesWatched values are never a source of plays. No titles, timestamps or playback IDs on disk. */
internal class MoviePlayCounts(
    private val read: (String) -> String?,
    private val write: (String, String?) -> Unit,
) {
    companion object {
        private const val PREFIX = "moviePlays.v1."
        fun storageKey(slot: String) = PREFIX + slot
        private const val LIMIT = 512
        private val digest = Regex("[a-f0-9]{64}")
        private fun movieKey(id: String) = MessageDigest.getInstance("SHA-256").digest(id.toByteArray()).toHexString()
    }

    private val changes = MutableStateFlow(0L)
    val revision = changes.asStateFlow()

    internal class Snapshot(
        val owner: RecommendationOwner, val grant: String?, val counts: Map<String, Int>, val current: () -> Boolean,
    ) {
        val enabled get() = grant != null
        val hasRepeats = counts.values.any { it > 1 }

        fun projection(history: HomeWatchHistory, visibility: HomeWatchedVisibility): Projection {
            val visible = enabled && hasRepeats && visibility != HomeWatchedVisibility.HIDE && current()
            // The repository already indexed the history off Main. Reuse that set and the bounded
            // local index, without iterating over the entire history again on the UI thread.
            return Projection(if (visible) counts else emptyMap(), history.finished, current)
        }
    }

    internal class Projection(
        private val counts: Map<String, Int>, private val finished: Set<Pair<MediaType, String>>,
        private val current: () -> Boolean,
    ) {
        fun count(type: MediaType, id: String): Int? {
            if (type != MediaType.MOVIE || counts.isEmpty() || (type to id) !in finished) return null
            return counts[movieKey(id)]?.takeIf { it > 1 && current() }
        }

        fun count(item: MetaItem): Int? {
            if (item.inferredEditorialType || item.serverTitleOnly || item.preferredEpisode != null ||
                item.continueWatchingPermit != null || item.continueWatchingAdmission != null ||
                (item.progress ?: 0f) != 0f || (item.resumeSeconds ?: 0.0) != 0.0) return null
            return count(item.type, item.id)
        }
    }

    @Synchronized fun snapshot(owner: RecommendationOwner): Snapshot? {
        if (!owner.current()) return null
        val revision = changes.value
        val lines = read(storageKey(owner.slot))?.takeIf { it.length <= 40_000 }?.lineSequence()?.take(LIMIT + 3)?.toList()
        var grant = lines?.getOrNull(1)?.takeIf {
            lines.size <= LIMIT + 2 && lines.first() == owner.binding &&
                runCatching { UUID.fromString(it).toString() == it }.getOrDefault(false)
        }
        val counts = linkedMapOf<String, Int>()
        if (grant != null) for (line in lines.orEmpty().drop(2)) {
            val key = line.substringBefore(' ')
            val count = line.substringAfter(' ').toIntOrNull()
            if (!digest.matches(key) || count == null || count !in 1..WatchStats.MAXIMUM_PLAY_COUNT ||
                counts.put(key, count) != null) {
                grant = null
                counts.clear()
                break
            }
        }
        return Snapshot(owner, grant, counts) { changes.value == revision && owner.current() }.takeIf { it.current() }
    }

    @Synchronized fun enable(from: Snapshot, enabled: Boolean): Boolean {
        if (!from.current() || from.enabled == enabled) return false
        val value = if (enabled) from.owner.binding + "\n" + UUID.randomUUID() else null
        write(storageKey(from.owner.slot), value)
        changes.value++
        return true
    }

    /** Only an authenticated roster publication can retire records for absent profiles. */
    @Synchronized fun retain(keys: Collection<String>, slots: Set<String>) {
        val removed = keys.filter { it.startsWith(PREFIX) && it.removePrefix(PREFIX) !in slots }
        if (removed.isEmpty()) return
        removed.forEach { write(it, null) }
        changes.value++
    }

    class Completion(private val commit: (DurableWatchedPlaybackReceipt) -> Boolean) {
        private val spent = AtomicBoolean()
        val coverage = MoviePlayCoverage()
        fun accept(receipt: DurableWatchedPlaybackReceipt) =
            spent.compareAndSet(false, true) && coverage.qualifies() && commit(receipt)
    }

    /** Bound to one original history handle. Only its terminal callback receives the new committed
     * watch receipt. A decoder change, a progress tick and a second disposal cannot mint one. */
    fun capture(from: Snapshot, expected: ContinueWatchingOwner?, playable: Playable): Completion? {
        if (!from.enabled || !from.current() || expected == null || from.owner.native != expected ||
            !expected.usesEngineHistory || playable.privateSession != null || playable.isTrailer || playable.isLive) return null
        val context = playable.playbackContext ?: return null
        if (context.type != "movie" || context.season != null || context.episode != null ||
            context.owner.profileId != expected.profileId || !context.owner.usesEngineHistory ||
            !WatchHistoryFile.validUnit("movie", context.contentId, context.videoId) ||
            WatchStats.isInternalID(context.contentId) || context.contentId == "null" ||
            !HomeLayout.validLabel(context.contentId)) return null
        if (context.nativeSessionRevision == null) {
            if (playable.downloadedPlaybackAdmission?.target != context) return null
        } else if (context.nativeSessionRevision != expected.revision) return null
        val key = movieKey(context.contentId)
        return Completion { receipt ->
            receipt.owner == expected && receipt.context == context && record(from, key)
        }
    }

    @Synchronized private fun record(from: Snapshot, key: String): Boolean {
        val latest = snapshot(from.owner) ?: return false
        if (!latest.enabled || latest.grant != from.grant) return false
        val next = ((latest.counts[key] ?: 0) + 1).coerceAtMost(WatchStats.MAXIMUM_PLAY_COUNT)
        val value = buildString {
            append(from.owner.binding).append('\n').append(latest.grant)
            append('\n').append(key).append(' ').append(next)
            for ((id, count) in (latest.counts - key).entries.take(LIMIT - 1))
                append('\n').append(id).append(' ').append(count)
        }
        if (!latest.current()) return false
        write(storageKey(from.owner.slot), value)
        changes.value++
        return true
    }
}
