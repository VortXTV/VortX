package com.vortx.android.sources

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sync.NativeSettingsFence
import java.security.MessageDigest
import org.json.JSONObject

/**
 * Remember filters: with the setting on, the source list's last chips (Cache, Reported range, Reported codec)
 * carry to the next title for the same profile on this device. Off by default. The search is never stored, so
 * a new title always opens with an empty search.
 *
 * Each profile's chips are their own saved value ([storageKey]), so an entry this build cannot read costs only
 * that profile's chips. The owner profile id is the same fixed value in every account, so the profile key alone
 * does not keep two accounts on one device apart: each saved value names the owner that chose it (the account, or
 * the signed-out device, as a digest so no account id is stored) and only that owner reads it back, the same
 * fence as the last played source ([LastStreamStore.activateAccount]). Until the session manager confirms who
 * owns the device, and while it cannot tell, nothing is read or written. A removed profile's chips go with it
 * ([forget]). Apple forgets the same chips at every account boundary (`DevicePlaybackMemory`).
 *
 * Both keys are device-local (SettingsBackup): they never sync and never go into a backup file. Apple keeps the
 * same key names in its SourceQuickFilterMemoryKeys.swift.
 */
internal class SourceQuickFilterMemory(
    private val store: Store,
    private val activeProfileId: () -> String = { currentProfileId() },
    /** Who reads and writes: the device owner the session manager confirmed, null while there is none. */
    private val owner: () -> String? = { LastStreamStore.confirmedOwner() },
) {
    /** Where the setting and the saved chips live: the app's settings file, or a test double. */
    interface Store {
        var enabled: Boolean
        fun read(key: String): String?
        /** Saves [value] under [key], or removes the key when [value] is null. */
        fun write(key: String, value: String?)
        fun keys(): Set<String>
    }

    constructor(context: Context, activeProfileId: () -> String = { currentProfileId() }) : this(
        PreferencesStore(context.applicationContext.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)),
        activeProfileId,
    )

    val enabled: Boolean get() = store.enabled

    /** Turning the setting off forgets every profile's chips on this device, whoever chose them. */
    fun setEnabled(on: Boolean) {
        store.enabled = on
        if (!on) store.keys().filter { it.startsWith(KEY_PREFIX) }.forEach { store.write(it, null) }
    }

    /**
     * The chips to start a new title with: the remembered ones when the setting is on, otherwise none. An
     * unreadable entry, one another owner chose, or a value this build does not know restores nothing rather
     * than a guess.
     */
    fun restored(): SourceQuickFilters {
        if (!enabled) return SourceQuickFilters()
        val tag = confirmedOwnerTag() ?: return SourceQuickFilters()
        val entry = store.read(storageKey(profile()))?.let { runCatching { JSONObject(it) }.getOrNull() }
            ?.takeIf { it.opt(OWNER_FIELD) == tag } ?: return SourceQuickFilters()
        return SourceQuickFilters(
            cache = SourceCacheFacet.entries.firstOrNull { it.name == entry.opt("cache") } ?: SourceCacheFacet.ALL,
            range = SourceRangeFacet.entries.firstOrNull { it.name == entry.opt("range") },
            codec = SourceCodecFacet.entries.firstOrNull { it.name == entry.opt("codec") },
        )
    }

    /**
     * Keeps the chips of [filters] for this profile and this owner; clearing every chip forgets this profile's
     * entry. Only this profile's saved value is written, and nothing while no owner is confirmed.
     */
    fun remember(filters: SourceQuickFilters) {
        if (!enabled) return
        val tag = confirmedOwnerTag() ?: return
        val pills = filters.pills
        val value = if (pills.active) {
            JSONObject().apply {
                if (pills.cache != SourceCacheFacet.ALL) put("cache", pills.cache.name)
                pills.range?.let { put("range", it.name) }
                pills.codec?.let { put("codec", it.name) }
                put(OWNER_FIELD, tag)
            }.toString()
        } else null
        store.write(storageKey(profile()), value)
    }

    private fun profile(): String = activeProfileId().ifBlank { SourcePinStore.DEFAULT_PROFILE }

    private fun confirmedOwnerTag(): String? = owner()?.takeIf { it.isNotBlank() }?.let(::ownerTag)

    /** The settings file refuses edits while an account Restore holds it; the chips then stay as they were. */
    private class PreferencesStore(private val prefs: SharedPreferences) : Store {
        override var enabled: Boolean
            get() = prefs.getBoolean(ENABLED_KEY, false)
            set(value) { edit { putBoolean(ENABLED_KEY, value) } }
        override fun read(key: String): String? = prefs.getString(key, null)
        override fun write(key: String, value: String?) { edit { if (value == null) remove(key) else putString(key, value) } }
        override fun keys(): Set<String> = prefs.all.keys.toSet()
        private fun edit(change: SharedPreferences.Editor.() -> Unit) {
            try {
                prefs.edit().apply(change).apply()
            } catch (_: NativeSettingsFence.RestoreFlatSettingsBusy) {
            }
        }
    }

    companion object {
        const val ENABLED_KEY = "vortx.streams.rememberQuickFilters"
        /** One saved value per profile: `<KEY_PREFIX><profile id>`. */
        const val KEY_PREFIX = "vortx.streams.savedQuickFilters."
        private const val OWNER_FIELD = "owner"
        private const val OWNER_TAG_CHARS = 16

        fun storageKey(profile: String): String = KEY_PREFIX + profile

        /**
         * A removed profile's chips go with the profile. The settings file refuses edits while an account Restore
         * holds it; the chips then stay saved under a profile id nothing reads any more.
         */
        fun forget(prefs: SharedPreferences, profileId: String) {
            prefs.edit().remove(storageKey(profileId)).apply()
        }

        /** The owner a saved value names: a digest of the owner, so no account id is ever stored. */
        internal fun ownerTag(owner: String): String =
            MessageDigest.getInstance("SHA-256").digest("source-filter-owner|$owner".toByteArray())
                .joinToString("") { "%02x".format(it) }.take(OWNER_TAG_CHARS)

        private fun currentProfileId(): String = ProfileStore.sharedOrNull()?.activeProfileId ?: SourcePinStore.DEFAULT_PROFILE
    }
}
