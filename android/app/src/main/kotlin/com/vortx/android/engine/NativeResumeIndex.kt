package com.vortx.android.engine

import org.json.JSONObject

/** resumeById includes multiple lookup spellings of a single point. Only links recorded by
 * the active profile can join those keys. Raw IDs remain in the exported file. */
internal class NativeResumeIndex(library: JSONObject?) {
    private val aliases = library?.optJSONObject("resumeVault")?.optJSONObject("aliases")
    private val log = library?.optJSONObject("watchLog")
    private val signals = if (log == null || aliases == null || aliases.length() == 0) emptyMap() else
        log.keys().asSequence().groupBy(::key)

    fun key(raw: String): String {
        val table = aliases ?: return raw
        fun target(id: String) = (table.opt(id) as? String)?.takeIf { it.isNotBlank() }
        target(raw)?.let { return it }
        val episode = raw.lastIndexOf(':')
        val season = raw.lastIndexOf(':', episode - 1)
        if (season <= 0 || season + 1 >= episode || episode + 1 == raw.length) return raw
        val parent = target(raw.substring(0, season)) ?: return raw
        if (!(season + 1 until episode).all { raw[it] in '0'..'9' } ||
            !(episode + 1 until raw.length).all { raw[it] in '0'..'9' }) return raw
        return parent + raw.substring(season)
    }

    private fun clock(id: String, field: String): Long {
        val entries = log ?: return 0
        val linked = signals[key(id)] ?: return entries.optJSONObject(id)?.optLong(field) ?: 0
        return linked.maxOf { entries.optJSONObject(it)?.optLong(field) ?: 0 }
    }

    fun lastChange(title: String, unit: String): Long =
        maxOf(clock(unit, "resume_at"), clock(unit, "watched_at"), clock(unit, "reset_at"),
            clock(unit, "removed_at"), clock(title, "reset_at"), clock(title, "removed_at"))

    /** An old per-unit point may survive a title dismissal, a reset or a completion. */
    fun retainedAt(point: JSONObject, title: String, unit: String): Long? {
        val at = point.optLong("updatedAt").takeIf { it > 0 } ?: clock(unit, "resume_at")
        val reset = clock(unit, "reset_at")
        val watched = clock(unit, "watched_at")
        val fence = maxOf(reset, clock(unit, "removed_at"), clock(title, "reset_at"), clock(title, "removed_at"))
        return at.takeUnless { (fence > 0 && at <= fence) || (watched > 0 && watched >= reset) }
    }
}
