package com.vortx.android.player

import android.content.SharedPreferences

private const val ADVICE_PREFIX = "playback.check.v1."

/** Same backup-excluded, profile-keyed file as the player controls and saved sound presets. */
internal class PlaybackAdviceFile(private val local: SharedPreferences, private val viewerKey: String) {
    private fun key(field: PlaybackAdjustment) = "$ADVICE_PREFIX$viewerKey.${field.name}"

    private fun original(field: PlaybackAdjustment): String? =
        try { local.getString(key(field), null) } catch (_: ClassCastException) { null }

    fun effective(field: PlaybackAdjustment, base: String, tuning: Boolean = true, builtIn: Boolean = true): String {
        if ((field == PlaybackAdjustment.BUFFER && !tuning) || (field == PlaybackAdjustment.OUTPUT && !builtIn)) return base
        return if (field.applies(base, original(field))) field.target else base
    }

    fun read() = buildMap {
        PlaybackAdjustment.entries.forEach { field -> original(field)?.let { put(field, it) } }
    }

    // Publish all selected changes together. Undo only removes the local override, never writes
    // the old value into the underlying preference or the account settings.
    fun replace(next: Map<PlaybackAdjustment, String>) {
        val editor = local.edit()
        for (field in PlaybackAdjustment.entries) {
            val value = next[field]
            if (value != null && value == original(field)) continue
            if (value == null) editor.remove(key(field)) else editor.putString(key(field), value)
        }
        editor.apply()
    }

    fun forget(field: PlaybackAdjustment) {
        if (local.contains(key(field))) local.edit().remove(key(field)).apply()
    }
}

/**
 * Account and file imports bypass the ordinary player setters. Watch each saved override for
 * its own lifetime, including when its viewer is away. The settings wrapper queues notifications.
 * A listener registered after an edit cannot receive that edit, and closing an old listener
 * invalidates its queued callbacks before a replacement is installed for the same key.
 */
internal class PlaybackAdviceRetirement(
    private val settings: SharedPreferences,
    private val local: SharedPreferences,
    private val fields: Map<String, PlaybackAdjustment>,
) : SharedPreferences.OnSharedPreferenceChangeListener {
    private val watches = mutableMapOf<String, PlaybackAdviceWatch>()

    init {
        local.registerOnSharedPreferenceChangeListener(this)
        local.all.keys.forEach(::bind)
    }

    override fun onSharedPreferenceChanged(sharedPreferences: SharedPreferences, key: String?) {
        if (key != null) return bind(key)
        watches.values.forEach { it.close() }
        watches.clear()
        local.all.keys.forEach(::bind)
    }

    private fun bind(key: String) {
        if (!key.startsWith(ADVICE_PREFIX)) return
        watches.remove(key)?.close()
        if (!local.contains(key)) return
        val name = key.substringAfterLast('.')
        val keys = fields.filterValues { it.name == name }.keys
        if (keys.isEmpty()) return
        watches[key] = PlaybackAdviceWatch(settings, keys) {
            watches.remove(key)
            local.edit().remove(key).apply()
        }
    }
}

/** An old preview must not survive a manual edit followed by a return to the original value. */
internal class PlaybackAdviceWatch(
    private val prefs: SharedPreferences,
    private val keys: Set<String>,
    private val invalidate: () -> Unit,
) : SharedPreferences.OnSharedPreferenceChangeListener {
    @Volatile var current = true
        private set

    init { prefs.registerOnSharedPreferenceChangeListener(this) }

    override fun onSharedPreferenceChanged(sharedPreferences: SharedPreferences, key: String?) {
        if (current && (key == null || key in keys)) {
            close()
            invalidate()
        }
    }

    fun close() {
        current = false
        prefs.unregisterOnSharedPreferenceChangeListener(this)
    }
}
