package com.vortx.android.nzb

/** Process-local counts for automatic searches, never grabs. No queries, URLs, releases or keys. */
internal class NzbIndexerActivity(private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L }) {
    private data class Key(val scope: NzbIndexerStore.Scope, val revision: Long, val id: String)
    private class Entry {
        var completed = 0L
        var results = 0L
        var refused = 0L
        var pausedUntil: Long? = null
    }
    data class Snapshot(val completed: Long, val results: Long, val refused: Long, val paused: Boolean)
    private val entries = LinkedHashMap<Key, Entry>()

    @Synchronized
    fun snapshot(scope: NzbIndexerStore.Scope, revision: Long, id: String): Snapshot? {
        val entry = entries[Key(scope, revision, id)] ?: return null
        return Snapshot(entry.completed, entry.results, entry.refused, entry.pausedUntil?.let { nowMs() < it } == true)
    }

    @Synchronized
    fun record(scope: NzbIndexerStore.Scope, revision: Long, id: String, report: NzbSearchReport) {
        val count = report.result.getOrNull()?.size
        if (count == null && !report.refused) return
        val entry = entries.getOrPut(Key(scope, revision, id)) { Entry() }
        if (entries.size > 128) entries.remove(entries.keys.first())
        if (count != null) {
            entry.completed++
            entry.results += count
        }
        if (report.refused) {
            entry.refused++
            val now = nowMs()
            if (entry.pausedUntil?.let { now < it } != true) entry.pausedUntil = now + 60_000L
        }
    }

    companion object {
        val session = NzbIndexerActivity()
    }
}
