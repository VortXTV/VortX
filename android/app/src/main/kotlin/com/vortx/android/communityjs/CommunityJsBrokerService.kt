package com.vortx.android.communityjs

import android.app.Service
import android.content.Intent
import android.os.IBinder
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Callable
import java.util.concurrent.FutureTask
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/** Isolated interpreter process. It has no credentials, encrypted store, or direct network client. */
class CommunityJsBrokerService : Service() {
    private val controller = CommunityJsBrokerController()

    private val binder = object : ICommunityJsBroker.Stub() {
        override fun execute(
            token: String,
            code: String,
            tmdbId: String,
            mediaType: String,
            settingsJson: String,
            season: Int,
            episode: Int,
            timeoutMs: Long,
            memoryLimitBytes: Long,
            callback: ICommunityJsBrokerCallback,
        ) {
            // The token and every other string are caller-controlled until admitted. Do not echo a
            // rejected token or otherwise make an outbound callback Binder transaction here.
            communityJsDispatchInboundBrokerExecute(token, code, tmdbId, mediaType, settingsJson) {
                val accepted = controller.submit(token) { cancelledFlag ->
                    val host = object : CommunityJsRuntime.NativeFetch {
                        override fun fetch(url: String, optionsJson: String, remainingTimeoutMs: Long): String =
                            communityJsFetchOverBinder(token, url, optionsJson, remainingTimeoutMs) { safeToken, safeUrl, safeOptions, safeTimeout ->
                                callback.fetch(safeToken, safeUrl, safeOptions, safeTimeout)
                            }

                        override fun isCancelled(): Boolean = cancelledFlag.get() || runCatching { callback.isCancelled(token) }.getOrDefault(true)
                    }
                    val envelope = runCatching {
                        CommunityJsNative.evaluate(
                            host, code, tmdbId, mediaType, settingsJson, season, episode, timeoutMs, memoryLimitBytes,
                            this@CommunityJsBrokerService.assets,
                        )
                    }.getOrDefault(FAILURE_ENVELOPE)
                    completeSafely(callback, token, communityJsBoundedEnvelope(envelope))
                }
                if (!accepted) completeSafely(callback, token, OVERLOADED_ENVELOPE)
            }
        }

        override fun cancel(token: String) {
            controller.cancel(token)
        }
    }

    override fun onBind(intent: Intent?): IBinder = binder
    override fun onDestroy() { controller.shutdownNow(); super.onDestroy() }

    private fun completeSafely(callback: ICommunityJsBrokerCallback, token: String, envelope: String) {
        runCatching { callback.complete(token, envelope) }
    }

    private companion object {
        const val FAILURE_ENVELOPE = "{\"ok\":false,\"error\":\"Provider execution failed\"}"
        const val OVERLOADED_ENVELOPE = "{\"ok\":false,\"error\":\"Provider service busy\"}"
    }
}

/** Atomically orders tombstone/active admission with the two-slot executor. */
internal class CommunityJsBrokerController(
    private val cancellations: CommunityJsCancellationRegistry = CommunityJsCancellationRegistry(),
    private val executor: CommunityJsBoundedTaskExecutor = CommunityJsBoundedTaskExecutor(),
) {
    private val lock = Any()

    fun submit(token: String, onFinished: () -> Unit = {}, work: (AtomicBoolean) -> Unit): Boolean = synchronized(lock) {
        val flag = cancellations.begin(token) ?: return@synchronized false
        val accepted = executor.submit(token, work = { if (!flag.get()) work(flag) }) {
            cancellations.finish(token, flag)
            onFinished()
        }
        if (!accepted) cancellations.finish(token, flag)
        accepted
    }

    fun cancel(token: String) = synchronized(lock) {
        cancellations.cancel(token)
        executor.cancel(token)
    }

    fun shutdownNow() = synchronized(lock) {
        cancellations.cancelAll()
        executor.shutdownNow()
    }

    internal fun admittedCountForTesting(): Int = executor.admittedCountForTesting()
    internal fun queuedCountForTesting(): Int = executor.queuedCountForTesting()
}

/** One native invocation may run and one may wait. Cancelled queued work releases captures immediately. */
internal class CommunityJsBoundedTaskExecutor(
    private val executor: ThreadPoolExecutor = ThreadPoolExecutor(
        1, 1, 0L, TimeUnit.MILLISECONDS, ArrayBlockingQueue(1),
        { Thread(it, "community-js-broker").apply { isDaemon = true } },
        ThreadPoolExecutor.AbortPolicy(),
    ),
) {
    private val lock = Any()
    private val tasks = mutableMapOf<String, TrackedTask>()

    fun submit(token: String, work: () -> Unit, onFinished: () -> Unit): Boolean {
        val task = TrackedTask(token, work, onFinished)
        return synchronized(lock) {
            if (tasks.containsKey(token)) return@synchronized false
            tasks[token] = task
            try {
                executor.execute(task)
                true
            } catch (_: RejectedExecutionException) {
                tasks.remove(token, task)
                task.clear()
                false
            }
        }
    }

    fun cancel(token: String): Boolean {
        val removedQueued = synchronized(lock) {
            val task = tasks[token] ?: return@synchronized null
            task.cancel(true)
            if (!task.started.get() && executor.remove(task)) {
                tasks.remove(token, task)
                task
            } else {
                return@synchronized null
            }
        } ?: return false
        removedQueued.finishAndClear()
        return true
    }

    fun shutdownNow() {
        val queued = synchronized(lock) {
            executor.shutdownNow()
            tasks.values.filter { !it.started.get() }.onEach { tasks.remove(it.token, it) }
        }
        queued.forEach(TrackedTask::finishAndClear)
    }

    internal fun admittedCountForTesting(): Int = synchronized(lock) { tasks.size }
    internal fun queuedCountForTesting(): Int = executor.queue.size
    internal fun retainsWorkForTesting(token: String): Boolean = synchronized(lock) { tasks[token]?.retainsWork() == true }

    private inner class TrackedTask(
        val token: String,
        work: () -> Unit,
        onFinished: () -> Unit,
    ) : Runnable {
        val started = AtomicBoolean(false)
        private val work = AtomicReference<(() -> Unit)?>(work)
        private val onFinished = AtomicReference<(() -> Unit)?>(onFinished)
        private val future = FutureTask(Callable { this.work.get()?.invoke(); Unit })

        override fun run() {
            started.set(true)
            try {
                future.run()
            } finally {
                synchronized(lock) { tasks.remove(token, this) }
                finishAndClear()
            }
        }

        fun finishAndClear() {
            work.set(null)
            onFinished.getAndSet(null)?.invoke()
        }

        fun cancel(mayInterruptIfRunning: Boolean) { future.cancel(mayInterruptIfRunning) }
        fun clear() { work.set(null); onFinished.set(null) }
        fun retainsWork(): Boolean = work.get() != null
    }
}

internal const val COMMUNITY_JS_MAX_BINDER_RESULT_CHARS = 192 * 1024
internal const val COMMUNITY_JS_BINDER_FAILURE_ENVELOPE = "{\"ok\":false,\"error\":\"Provider execution failed\"}"
internal fun communityJsBoundedEnvelope(envelope: String): String =
    if (envelope.length <= COMMUNITY_JS_MAX_BINDER_RESULT_CHARS) envelope else COMMUNITY_JS_BINDER_FAILURE_ENVELOPE

/**
 * Keeps bounded cancel-before-execute tombstones for the maximum expected Binder reordering horizon.
 * Active invocation flags are a distinct entry type and are never removed by tombstone pruning.
 */
internal class CommunityJsCancellationRegistry(
    private val clockMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val tombstoneHorizonMs: Long = DEFAULT_TOMBSTONE_HORIZON_MS,
    private val maxTombstones: Int = DEFAULT_MAX_TOMBSTONES,
) {
    private sealed interface Entry {
        data class Active(val flag: AtomicBoolean) : Entry
        data class Tombstone(val createdAtMs: Long, val order: Long) : Entry
    }

    private val lock = Any()
    private val entries = mutableMapOf<String, Entry>()
    private var nextOrder = 0L

    init {
        require(tombstoneHorizonMs >= 0L)
        require(maxTombstones >= 0)
    }

    fun begin(token: String): AtomicBoolean? = synchronized(lock) {
        pruneTombstones(clockMs())
        when (entries[token]) {
            null -> AtomicBoolean(false).also { entries[token] = Entry.Active(it) }
            is Entry.Active, is Entry.Tombstone -> null
        }
    }

    fun cancel(token: String) = synchronized(lock) {
        val now = clockMs()
        pruneTombstones(now)
        when (val entry = entries[token]) {
            is Entry.Active -> entry.flag.set(true)
            is Entry.Tombstone, null -> {
                entries[token] = Entry.Tombstone(now, nextOrder++)
                enforceTombstoneCapacity()
            }
        }
    }

    fun finish(token: String, flag: AtomicBoolean) = synchronized(lock) {
        val entry = entries[token]
        if (entry is Entry.Active && entry.flag === flag) entries.remove(token)
    }

    fun cancelAll() = synchronized(lock) {
        entries.values.forEach { entry -> if (entry is Entry.Active) entry.flag.set(true) }
    }

    internal fun activeCountForTesting(): Int = synchronized(lock) {
        entries.values.count { it is Entry.Active }
    }

    internal fun tombstoneCountForTesting(): Int = synchronized(lock) {
        entries.values.count { it is Entry.Tombstone }
    }

    override fun toString(): String = synchronized(lock) {
        "CommunityJsCancellationRegistry(active=${entries.values.count { it is Entry.Active }}, " +
            "tombstones=${entries.values.count { it is Entry.Tombstone }})"
    }

    private fun pruneTombstones(now: Long) {
        entries.entries.removeAll { (_, entry) ->
            entry is Entry.Tombstone && now >= entry.createdAtMs &&
                now - entry.createdAtMs >= tombstoneHorizonMs
        }
    }

    private fun enforceTombstoneCapacity() {
        val overflow = entries.values.count { it is Entry.Tombstone } - maxTombstones
        if (overflow <= 0) return
        entries.entries.asSequence()
            .mapNotNull { (token, entry) -> (entry as? Entry.Tombstone)?.let { token to it } }
            .sortedWith(compareBy({ it.second.createdAtMs }, { it.second.order }))
            .take(overflow)
            .map { it.first }
            .toList()
            .forEach(entries::remove)
    }

    private companion object {
        const val DEFAULT_TOMBSTONE_HORIZON_MS = 120_000L
        const val DEFAULT_MAX_TOMBSTONES = 1_024
    }
}
