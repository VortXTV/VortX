package com.vortx.android.mediaserver

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicBoolean

/** One foreground request. Only opaque receipts and product labels leave this object. */
internal class MediaServerLookup(
    private val targets: List<Target>,
    val current: () -> Boolean = { true },
) {
    enum class Stage { WAITING, READY, EMPTY, RECONNECT, DENIED, UNSUPPORTED, MALFORMED, UNAVAILABLE, CANCELLED }
    class Notice(val name: String, val stage: Stage) {
        val canRetry get() = stage == Stage.MALFORMED || stage == Stage.UNAVAILABLE || stage == Stage.CANCELLED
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
                        val result = try {
                            currentCoroutineContext().ensureActive()
                            val blocked = target.blocked()
                            if (!current() || !admitted() || blocked != null)
                                Reply(Notice(target.name, blocked ?: Stage.CANCELLED))
                            else {
                                val rows = target.load()
                                Reply(Notice(target.name, if (rows.isEmpty()) Stage.EMPTY else Stage.READY), rows)
                            }
                        } catch (error: Exception) {
                            currentCoroutineContext().ensureActive()
                            val stage = when (error) {
                                MediaServerProviderException.AuthFailed -> Stage.RECONNECT
                                MediaServerProviderException.Denied -> Stage.DENIED
                                is MediaServerProviderException.Malformed -> Stage.MALFORMED
                                is MediaServerProviderException.Unsupported -> Stage.UNSUPPORTED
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
