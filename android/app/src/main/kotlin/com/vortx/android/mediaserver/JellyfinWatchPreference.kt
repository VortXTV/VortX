package com.vortx.android.mediaserver

import android.content.SharedPreferences
import java.security.MessageDigest
import java.util.UUID
import org.json.JSONArray

internal fun watchCheckpoint(edition: String, type: String, title: String, video: String): String {
    // An IMDb and a TMDb route can resolve to one file but keep different native history rows.
    val key = JSONArray(listOf(edition, type, title, video)).toString().toByteArray(Charsets.UTF_8)
    return MessageDigest.getInstance("SHA-256").digest(key)
        .joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }
}

/** This permission is device local. No credential, title or item ID goes into preferences. */
internal class JellyfinWatchPreference(
    private val prefs: SharedPreferences,
    private val key: String,
    private val permitted: () -> Boolean,
) {
    private val marks = "$key.marks"
    fun grant(): String? {
        if (!permitted()) return null
        val value = try { prefs.getString(key, null) } catch (_: ClassCastException) { null } ?: return null
        return value.takeIf { runCatching { UUID.fromString(it).toString() == it }.getOrDefault(false) }
    }

    fun change(expected: String?, enabled: Boolean): String? = synchronized(prefs) {
        if (!permitted() || grant() != expected) return@synchronized grant()
        val next = if (enabled) UUID.randomUUID().toString() else null
        prefs.edit().remove(marks).putString(key, next).apply()
        grant()
    }

    fun previous(grant: String, edition: String): Boolean? = synchronized(prefs) {
        if (grant() != grant) return@synchronized null
        prefs.getStringSet(marks, emptySet()).orEmpty()
            .singleOrNull { it.startsWith("$edition=") }?.substringAfter('=')?.toBooleanStrictOrNull()
    }

    fun record(grant: String, edition: String, watched: Boolean) = synchronized(prefs) {
        if (grant() != grant) return@synchronized
        val entry = "$edition=$watched"
        val stored = prefs.getStringSet(marks, emptySet()).orEmpty()
        if (entry in stored) return@synchronized
        val updated = stored.filterNot { it.startsWith("$edition=") }.takeLast(511).toMutableSet()
        updated.add(entry)
        prefs.edit().putStringSet(marks, updated).apply()
    }
}
