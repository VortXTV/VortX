package com.vortx.android.sources

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.profile.ProfileStore
import org.json.JSONObject

/**
 * Remember filters: with the setting on, the source list's last chips (Cache, Reported range, Reported codec)
 * carry to the next title for the same profile on this device. Off by default. The search is never stored, so
 * a new title always opens with an empty search.
 *
 * Both keys are device-local (SettingsBackup.DEVICE_LOCAL_KEYS): they never sync and never go into a backup
 * file. Apple keeps the same key names in its own SourceQuickFilterMemory.swift.
 */
internal class SourceQuickFilterMemory(
    private val store: Store,
    private val activeProfileId: () -> String = {
        ProfileStore.sharedOrNull()?.activeProfileId ?: SourcePinStore.DEFAULT_PROFILE
    },
) {
    /** Where the setting and the saved chips live: the app's settings file, or a test double. */
    interface Store {
        var enabled: Boolean
        var saved: String?
    }

    constructor(context: Context) : this(PreferencesStore(context.applicationContext.getSharedPreferences(PREFS_FILE, Context.MODE_PRIVATE)))

    val enabled: Boolean get() = store.enabled

    /** Turning the setting off forgets every profile's chips on this device. */
    fun setEnabled(on: Boolean) {
        store.enabled = on
        if (!on) store.saved = null
    }

    /**
     * The chips to start a new title with: the remembered ones when the setting is on, otherwise none. An
     * unreadable entry or a value this build does not know restores nothing rather than a guess.
     */
    fun restored(): SourceQuickFilters {
        if (!enabled) return SourceQuickFilters()
        val entry = load()?.optJSONObject(activeProfileId()) ?: return SourceQuickFilters()
        return SourceQuickFilters(
            cache = SourceCacheFacet.entries.firstOrNull { it.name == entry.optString("cache") } ?: SourceCacheFacet.ALL,
            range = SourceRangeFacet.entries.firstOrNull { it.name == entry.optString("range") },
            codec = SourceCodecFacet.entries.firstOrNull { it.name == entry.optString("codec") },
        )
    }

    /** Keeps the chips of [filters] for this profile; clearing every chip forgets this profile's entry. */
    fun remember(filters: SourceQuickFilters) {
        if (!enabled) return
        val pills = filters.pills
        val all = load() ?: JSONObject()
        if (pills.active) {
            all.put(activeProfileId(), JSONObject().apply {
                if (pills.cache != SourceCacheFacet.ALL) put("cache", pills.cache.name)
                pills.range?.let { put("range", it.name) }
                pills.codec?.let { put("codec", it.name) }
            })
        } else {
            all.remove(activeProfileId())
        }
        store.saved = if (all.length() == 0) null else all.toString()
    }

    private fun load(): JSONObject? = store.saved?.let { text -> runCatching { JSONObject(text) }.getOrNull() }

    private class PreferencesStore(private val prefs: SharedPreferences) : Store {
        override var enabled: Boolean
            get() = prefs.getBoolean(ENABLED_KEY, false)
            set(value) { prefs.edit().putBoolean(ENABLED_KEY, value).apply() }
        override var saved: String?
            get() = prefs.getString(SAVED_KEY, null)
            set(value) { prefs.edit().apply { if (value == null) remove(SAVED_KEY) else putString(SAVED_KEY, value) }.apply() }
    }

    companion object {
        const val ENABLED_KEY = "vortx.streams.rememberQuickFilters"
        const val SAVED_KEY = "vortx.streams.savedQuickFilters"
        private const val PREFS_FILE = "vortx_settings"
    }
}
