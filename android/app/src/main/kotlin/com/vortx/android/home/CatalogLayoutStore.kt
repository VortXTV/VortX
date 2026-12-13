package com.vortx.android.home

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.profile.ProfileDiscoveryPreferencesStore
import com.vortx.android.profile.ProfileStore
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * The active profile's Home catalog layout on this device. It reads and writes the same flat keys the
 * profile projection fills from the synced `hiddenCatalogs` and `catalogOrder` fields, so a layout made on
 * Apple shows here and an edit here rides the profile roster back to every device. No new synced field.
 *
 * A projection write (profile switch, account sync, backup restore) repaints Home through the preference
 * listener. A local edit also captures the profile, exactly like the other Discover and catalog writers.
 */
class CatalogLayoutStore internal constructor(
    private val prefs: SharedPreferences,
    /** This device's own file for the note flag, never the settings file a backup or sync carries. */
    private val notes: SharedPreferences,
    private val capture: () -> Unit = { ProfileStore.sharedOrNull()?.captureDiscovery() },
) {
    private val lock = Any()
    private val _state = MutableStateFlow(read())
    val state: StateFlow<CatalogLayout> = _state.asStateFlow()

    // Held in a field: SharedPreferences keeps its listeners weakly.
    private val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == null || key == HIDDEN_KEY || key == ORDER_KEY) reload()
    }

    init {
        prefs.registerOnSharedPreferenceChangeListener(listener)
    }

    /**
     * Whether this device already told the viewer that Home now follows a layout made elsewhere. Device-local
     * on purpose: it is about what this screen has shown, not a profile choice, so it lives in [notes] and a
     * settings backup restored on another device never carries it.
     */
    val noteSeen: Boolean get() = notes.getBoolean(NOTE_SEEN_KEY, false)

    fun markNoteSeen() {
        if (!noteSeen) notes.edit().putBoolean(NOTE_SEEN_KEY, true).apply()
    }

    fun setHidden(key: String, hidden: Boolean) = edit { current ->
        current.copy(hidden = if (hidden) current.hidden + key else current.hidden - key)
    }

    /** Replace the saved order outright (copying a layout, or a test). */
    fun setOrder(keys: List<String>) = edit { it.copy(order = keys.distinct()) }

    /** Save an editor's [visible] order, keeping saved keys for catalogs this device cannot see. */
    fun saveVisibleOrder(visible: List<String>) = edit { it.copy(order = CatalogLayoutPolicy.savedOrder(visible, it.order)) }

    /** Home follows the add-on order again. Hidden catalogs stay hidden. */
    fun resetOrder() = edit { it.copy(order = emptyList()) }

    fun reload() {
        synchronized(lock) { _state.value = read() }
    }

    private fun edit(change: (CatalogLayout) -> CatalogLayout) {
        val changed = synchronized(lock) {
            val current = read()
            val next = change(current)
            // A viewer who edits the layout here knows about it, so the note never needs to explain it.
            markNoteSeen()
            if (next != current) {
                prefs.edit().putStringSet(HIDDEN_KEY, next.hidden.toSet())
                    .putString(ORDER_KEY, ProfileDiscoveryPreferencesStore.encodeCatalogOrder(next.order))
                    .apply()
            }
            _state.value = next
            next != current
        }
        if (changed) capture()
    }

    private fun read(): CatalogLayout = CatalogLayout(
        hidden = prefs.getStringSet(HIDDEN_KEY, emptySet()).orEmpty().toSet(),
        order = ProfileDiscoveryPreferencesStore.catalogOrder(prefs),
    )

    companion object {
        private const val HIDDEN_KEY = ProfileDiscoveryPreferencesStore.HIDDEN_CATALOGS_KEY
        private const val ORDER_KEY = ProfileDiscoveryPreferencesStore.CATALOG_ORDER_KEY

        /** Device-local, never synced or backed up as a profile choice. */
        const val NOTE_SEEN_KEY = "vortx.home.catalogLayoutNoteSeen"

        /** The note flag's own file, kept apart from the settings file that backups and sync read. */
        const val NOTES_FILE = "vortx_home_notes"

        @Volatile private var instance: CatalogLayoutStore? = null

        fun shared(context: Context): CatalogLayoutStore = instance ?: synchronized(this) {
            instance ?: CatalogLayoutStore(
                context.applicationContext.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE),
                context.applicationContext.getSharedPreferences(NOTES_FILE, Context.MODE_PRIVATE),
            ).also { instance = it }
        }
    }
}
