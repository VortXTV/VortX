package com.vortx.android.mediaserver

internal data class JellyfinWatchMark(val watched: Boolean, val positionMs: Long = 0, val updatedAt: Long = 0)

internal object JellyfinWatchSync {
    suspend fun reconcile(
        previous: Boolean?,
        current: () -> Boolean,
        local: suspend () -> JellyfinWatchMark?,
        remote: suspend () -> JellyfinWatchMark?,
        apply: suspend (JellyfinWatchMark, Boolean) -> Boolean,
        send: suspend (Boolean) -> Boolean,
    ): Boolean? {
        if (!current()) return null
        val here = local() ?: return null
        if (!current()) return null
        val there = remote() ?: return null
        if (!current()) return null
        if (here.watched == there.watched) {
            return here.watched.takeIf { local()?.watched == it && current() }
        }
        // Only an agreed checkpoint proves that a missing flag is an intentional reset.
        // A new resume is not an explicit reset. Preserve partial progress on either side.
        val desired = previous?.not() ?: true
        val importing = there.watched == desired
        if ((if (here.watched) there else here).positionMs > 0) return null
        if (remote() != there || !current() || local() != here || !current()) return null
        if (!(if (importing) apply(here, desired) else send(desired))) return null
        // A queued mutation or a 2xx alone cannot advance the shared checkpoint.
        if (!current() || remote()?.watched != desired || !current() || local()?.watched != desired) return null
        return desired.takeIf { current() }
    }
}
