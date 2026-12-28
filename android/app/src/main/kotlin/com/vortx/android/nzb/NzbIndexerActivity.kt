package com.vortx.android.nzb

/** Process-local counts for automatic searches, never grabs. No queries, URLs, releases or keys. */
internal class NzbIndexerActivity(private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L }) {
    private data class Key(val scope: NzbIndexerStore.Scope, val revision: Long, val id: String)
    private class Entry {
        var completed = 0L
        var results = 0L
        var refused = 0L
        var pausedUntil: Long? = null
        var quota: NzbQuota? = null
    }
    data class Snapshot(val completed: Long, val results: Long, val refused: Long, val paused: Boolean, val quota: NzbQuota? = null)
    private val entries = LinkedHashMap<Key, Entry>()

    @Synchronized
    fun snapshot(scope: NzbIndexerStore.Scope, revision: Long, id: String): Snapshot? {
        val entry = entries[Key(scope, revision, id)] ?: return null
        return Snapshot(entry.completed, entry.results, entry.refused, entry.pausedUntil?.let { nowMs() < it } == true, entry.quota)
    }

    /** Draft sites or a typed key may belong to a different account. Never count Test as a search. */
    @Synchronized
    fun recordTest(scope: NzbIndexerStore.Scope, revision: Long, saved: NzbIndexerConfig?, draft: NzbIndexerConfig,
                   typedKey: Boolean, quota: NzbQuota?) {
        if (typedKey || quota == null || saved == null || saved.id != draft.id || saved.endpoint != draft.endpoint) return
        entry(Key(scope, revision, saved.id)).quota = quota
    }

    private fun entry(key: Key): Entry {
        val entry = entries.getOrPut(key) { Entry() }
        if (entries.size > 128) entries.remove(entries.keys.first())
        return entry
    }

    @Synchronized
    fun record(scope: NzbIndexerStore.Scope, revision: Long, id: String, report: NzbSearchReport) {
        val count = report.result.getOrNull()?.size
        if (count == null && !report.refused && report.quota == null) return
        val entry = entry(Key(scope, revision, id))
        report.quota?.let { entry.quota = it }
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
