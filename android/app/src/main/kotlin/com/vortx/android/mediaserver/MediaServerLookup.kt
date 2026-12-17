package com.vortx.android.mediaserver

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.util.concurrent.atomic.AtomicBoolean

/** Scoped to one server in one foreground lookup, including the optional title fallback.
 * Never reuse an offset across requests, accounts, servers or attempts. */
internal class ServerSearch(private val now: () -> Long = System::nanoTime,
                            private val allowed: () -> Boolean = { true }) :
    kotlin.coroutines.AbstractCoroutineContextElement(Key) {
    companion object Key : kotlin.coroutines.CoroutineContext.Key<ServerSearch> {
        suspend fun current() = currentCoroutineContext()[Key] ?: ServerSearch()
    }

    var status: MediaServerLookup.Stage? = null
        private set
    // Share one elapsed-time and decoded-byte allowance across the ID
    // search, any legitimate title fallback, all episodes and connection attempts.
    class LimitReached : Exception()
    private val started = now()
    private var bytes = 8_388_608L
    val pageBytes get() = minOf(2_097_152L, bytes)
    fun remainingNanos(): Long {
        val left = 15_000_000_000L - (now() - started)
        if (left <= 0) throw LimitReached()
        return left
    }
    fun consume(size: Long) {
        if (size !in 0L..pageBytes) throw LimitReached()
        bytes -= size
    }

    private var remaining = 12
    var plexBase: String? = null
    fun allowAlternative() = remaining-- > 0
    val incomplete get() = status == MediaServerLookup.Stage.INCOMPLETE

    fun ambiguous(): List<MediaServerHit> {
        if (!incomplete) status = MediaServerLookup.Stage.AMBIGUOUS
        return emptyList()
    }

    fun accepts(season: Int?, episode: Int?): Boolean = (season == null && episode == null) ||
        (season != null && season >= 0 && episode != null && episode > 0)

    suspend fun checkOwner() {
        currentCoroutineContext().ensureActive()
        if (!allowed()) throw CancellationException("Server lookup retired")
    }

    suspend fun miss(next: suspend () -> List<MediaServerHit>): List<MediaServerHit> {
        checkOwner()
        return if (status == null) withContext(this) { next() } else emptyList()
    }

    class Page<T>(val rows: List<T>, val count: Int, val offset: Int?, val total: Int?, val payload: String,
                  val extraIds: Sequence<String>)

    /** Advance by the raw number returned, even when some rows are unrelated.
     * Unpaged legacy responses are usable but never prove uniqueness for history. */
    suspend fun <T> read(limit: Int, id: (T) -> String?, fetch: suspend (Int) -> Page<T>): List<T> {
        val retained = mutableListOf<T>()
        val seen = mutableSetOf<String>()
        var start = 0
        var previous: String? = null
        var total: Int? = null
        while (remaining > 0) {
            checkOwner()
            remaining--
            val page = try {
                if (pageBytes == 0L) break
                remainingNanos()
                withContext(this) { fetch(start) }.also { remainingNanos() }
            } catch (failure: Exception) {
                if ((start == 0 && failure !is LimitReached) || failure is CancellationException ||
                    failure is MediaServerProviderException.AuthFailed ||
                    failure is MediaServerProviderException.Denied) throw failure
                checkOwner()
                break
            }
            checkOwner()
            // Only a byte-identical replay proves that a server ignored the cursor.
            // Count every identity before a season or title filter can hide its sibling.
            if (page.payload == previous) break
            val conflicts = mutableSetOf<String>()
            for (row in page.rows) id(row)?.let { if (!seen.add(it)) conflicts += it }
            // Some older servers ignore the limit. Only inspect identities
            // outside the prefix, without preparing additional versions.
            for (key in page.extraIds) if (key in seen) conflicts += key
            if (conflicts.isNotEmpty()) retained.removeAll { id(it) in conflicts }
            if (start > 0 && ((page.offset != null && page.offset != start) || page.total != total)) break
            retained.addAll(page.rows.take(limit).filterNot { id(it) in conflicts })
            if (conflicts.isNotEmpty()) break
            if (page.count > limit || page.count != page.rows.size || (page.offset ?: start) != start) break
            total = page.total
            if (total == null) {
                if (page.count < limit) return retained
                break
            }
            start += page.count
            if (start == total) return retained
            if (start > total || page.count == 0) break
            previous = page.payload
        }
        status = MediaServerLookup.Stage.INCOMPLETE
        return retained
    }
}

/** Distinguish absent, invalid and a real zero (season zero and page zero are both meaningful). */
internal fun JSONObject.serverCoordinate(key: String): Int? {
    if (isNull(key)) return null
    val value = opt(key)
    if (value !is Int && value !is Long && value !is String) return -1
    val digits = value.toString()
    return digits.toIntOrNull()?.takeIf { it >= 0 && it.toString() == digits } ?: -1
}

/** One file spanning multiple episodes has neither a separate watched mark nor a single-episode original. */
internal fun MediaServerHit.withSpan(first: Int?, last: Int?): MediaServerHit {
    if (type != "episode" || first == null || last == null || first >= last) return this
    return copy(editionLabel = listOfNotNull("Episodes $first–$last", editionLabel).joinToString(" · "),
        canDownload = false, hasAlternateCuts = true)
}

/** One foreground request. Only opaque receipts and product labels leave this object. */
internal class MediaServerLookup(
    private val targets: List<Target>,
    val current: () -> Boolean = { true },
) {
    enum class Stage { WAITING, READY, EMPTY, RECONNECT, DENIED, UNSUPPORTED, INCOMPLETE, AMBIGUOUS, MALFORMED, UNAVAILABLE, CANCELLED }
    class Notice(val name: String, val stage: Stage) {
        override fun toString(): String = "Notice(<redacted>)"

        val canRetry get() = stage == Stage.INCOMPLETE || stage == Stage.MALFORMED || stage == Stage.UNAVAILABLE || stage == Stage.CANCELLED
    }
    class Target(val name: String, val blocked: () -> Stage? = { null }, val refuse: (Int) -> Unit = {},
                 val load: suspend () -> List<MediaServerSelection>)
    class Batch(val rows: List<MediaServerSelection>, val notices: List<Notice>, val finished: Boolean)
    private class Reply(val notice: Notice, val rows: List<MediaServerSelection> = emptyList())
    private val busy = AtomicBoolean()
    @Volatile private var replies = targets.map { Reply(Notice(it.name, it.blocked() ?: Stage.WAITING)) }
    private fun checked(index: Int, reply: Reply): Reply {
        val target = targets[index]
        val blocked = target.blocked() ?: return reply
        return if (blocked == reply.notice.stage) reply else Reply(Notice(target.name, blocked))
    }

    fun snapshot(): Batch {
        if (!current()) return Batch(emptyList(), emptyList(), true)
        val accepted = replies.mapIndexed(::checked)
        val stages = accepted.map { it.notice }
        return Batch(accepted.flatMap { it.rows }.filter { it.current() }, stages,
            stages.none { it.stage == Stage.WAITING })
    }

    /** A receipt can be spent once, after the initial round. Never refetch a healthy sibling. */
    suspend fun collect(retry: Notice? = null, admitted: () -> Boolean,
                        publish: suspend (Batch) -> Unit) {
        if (!busy.compareAndSet(false, true)) return
        try {
            if (!admitted() || !current()) return
            if (retry != null) {
                val index = replies.indexOfFirst { it.notice === retry }
                if (index < 0 || !retry.canRetry || !snapshot().finished || targets[index].blocked() != null) return
                replies = replies.toMutableList().apply { set(index, Reply(Notice(retry.name, Stage.WAITING))) }
            }
            suspend fun emit() {
                currentCoroutineContext().ensureActive()
                if (!admitted()) return
                val batch = snapshot()
                // A partial or failed query cannot prove that a file is the only cut of the title.
                val unique = batch.rows.size == 1 && batch.notices.all { it.stage == Stage.READY || it.stage == Stage.EMPTY }
                batch.rows.forEach { it.onlyVersion = unique }
                publish(batch)
            }
            emit()
            coroutineScope {
                val pending = replies.indices.filter { replies[it].notice.stage == Stage.WAITING }
                val results = Channel<Pair<Int, Reply>>(capacity = pending.size)
                pending.forEach { index ->
                    launch(Dispatchers.Default) {
                        val target = targets[index]
                        val search = ServerSearch { current() && admitted() && target.blocked() == null }
                        val result = try {
                            currentCoroutineContext().ensureActive()
                            val blocked = target.blocked()
                            if (!current() || !admitted() || blocked != null)
                                Reply(Notice(target.name, blocked ?: Stage.CANCELLED))
                            else {
                                val rows = withContext(search) { target.load() }
                                Reply(Notice(target.name, search.status ?: if (rows.isEmpty()) Stage.EMPTY else Stage.READY), rows)
                            }
                        } catch (error: Exception) {
                            currentCoroutineContext().ensureActive()
                            val stage = when (error) {
                                MediaServerProviderException.AuthFailed -> Stage.RECONNECT
                                MediaServerProviderException.Denied -> Stage.DENIED
                                is MediaServerProviderException.Malformed -> Stage.MALFORMED
                                is MediaServerProviderException.Unsupported -> search.status ?: Stage.UNSUPPORTED
                                is CancellationException -> Stage.CANCELLED
                                else -> Stage.UNAVAILABLE
                            }
                            Reply(Notice(target.name, stage))
                        }
                        results.send(index to result)
                    }
                }
                repeat(pending.size) {
                    val (index, reply) = results.receive()
                    currentCoroutineContext().ensureActive()
                    if (current() && admitted()) when (reply.notice.stage) {
                        Stage.RECONNECT -> targets[index].refuse(401)
                        Stage.DENIED -> targets[index].refuse(403)
                        else -> Unit
                    }
                    replies = replies.toMutableList().apply { set(index, reply) }
                    emit()
                }
            }
        } finally { busy.set(false) }
    }
}
