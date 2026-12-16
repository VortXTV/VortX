package com.vortx.android.sources

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.player.TrackSelector
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import java.security.MessageDigest
import org.json.JSONObject

/**
 * The viewer's last explicit primary subtitle state for one series. Mirrors Apple `SeriesSubtitleChoice`
 * (same JSON keys, same `ts` reference clock) so the record can later travel in a sync document unchanged.
 */
data class SeriesSubtitleChoice(
    /** On or Off. An explicit Off is remembered just like an explicit pick. */
    val enabled: Boolean,
    /** Canonical base language (`en`, `ja`); null when the chosen track carried no usable tag. */
    val language: String?,
    val kind: Kind?,
    /** Whether the chosen track was a forced (foreign-parts-only) subtitle. */
    val forced: Boolean,
    val timestamp: Double,
    /** Local fingerprint of the installation and language variant for an explicit forced file. */
    val forcedInstallation: String? = null,
) {
    enum class Kind(val storageValue: String) { EMBEDDED("embedded"), ADDON("addon"), COMMUNITY("community") }
}

private class SharedPreferencesSubtitlePersistence(
    private val preferences: SharedPreferences,
) : SeriesSourceStickyPersistence {
    override fun read(key: String): String? = preferences.getString(key, null)
    override fun write(key: String, value: String): Boolean = preferences.edit().putString(key, value).commit()
    override fun contains(key: String): Boolean = preferences.contains(key)
}

/**
 * Per-profile, per-series subtitle memory: the next episode follows the viewer's last explicit subtitle choice
 * instead of re-running the global policy on every load, which turned subtitles back off every episode. A
 * sibling of [SeriesSourceSticky], never part of its choice, so a subtitle toggle cannot disturb source memory.
 * Only explicit viewer picks are recorded, and the key is device-local (`SettingsBackup`). Apple
 * `SeriesSubtitleMemory.swift`.
 *
 * The owner profile id is the same fixed value in every account, so the profile key alone does not keep two
 * accounts on one device apart. Each saved choice names the owner that made it (the account, or the signed-out
 * device, as a digest so no account id is stored) and only that owner reads it back: the same fence as the last
 * played source ([LastStreamStore.activateAccount]). Until the session manager confirms who owns the device,
 * and while it cannot tell, nothing is read or written. An owner's first choice replaces whatever another owner
 * left under the profile, and a choice saved before owners were recorded names nobody, so nobody reads it.
 * Apple forgets the same choices at every account boundary (`DevicePlaybackMemory`). A removed profile's
 * choices go with it ([forget]).
 */
class SeriesSubtitleMemory internal constructor(
    private val persistence: SeriesSourceStickyPersistence,
    private val activeProfileId: () -> String = {
        ProfileStore.sharedOrNull()?.activeProfileId ?: SeriesSourceSticky.DEFAULT_PROFILE
    },
    private val nowMs: () -> Long = System::currentTimeMillis,
    /** Who reads and writes: the device owner the session manager confirmed, null while there is none. */
    private val owner: () -> String? = { LastStreamStore.confirmedOwner() },
) {
    constructor(context: Context) : this(
        SharedPreferencesSubtitlePersistence(
            context.applicationContext.getSharedPreferences(SeriesSourceSticky.PREFS_FILE, Context.MODE_PRIVATE),
        ),
    )

    private val lock = Any()
    private var cachedProfile: String? = null
    private var cachedOwner: String? = null
    private var cache: Map<String, SeriesSubtitleChoice>? = null
    private var cachedRevision = -1L

    private fun profile(): String = activeProfileId().ifBlank { SeriesSourceSticky.DEFAULT_PROFILE }

    /** The confirmed owner's tag, or null while no owner is confirmed. */
    private fun confirmedOwnerTag(): String? = owner()?.takeIf { it.isNotBlank() }?.let { ownerTag(it) }

    /**
     * The remembered choice for [seriesKey], null when the viewer never chose a subtitle for this show, or when
     * no owner is confirmed or the choice was made by another one.
     */
    fun choice(seriesKey: String): SeriesSubtitleChoice? {
        if (seriesKey.isBlank()) return null
        val tag = confirmedOwnerTag() ?: return null
        val profile = profile()
        synchronized(lock) {
            if (cachedProfile == profile && cachedOwner == tag && cachedRevision == processRevision) {
                cache?.let { return it[seriesKey] }
            }
        }
        val (decoded, revision) = synchronized(processLock) {
            (decodeStored(profile, tag) ?: return null) to processRevision
        }
        synchronized(lock) {
            cachedProfile = profile
            cachedOwner = tag
            cache = decoded
            cachedRevision = revision
        }
        return decoded[seriesKey]
    }

    internal class Review(
        val seriesKey: String, val profile: String, val ownerTag: String, val choice: SeriesSubtitleChoice?,
    ) {
        val summary: String
            get() {
                val value = choice ?: return "Profile defaults"
                if (!value.enabled) return "Off"
                val code = value.language?.takeIf { it.length in 2..3 && it.all { c -> c in 'a'..'z' } }
                val name = code?.let { java.util.Locale.forLanguageTag(it).displayLanguage } ?: "On"
                return if (value.forced) "$name (forced)" else name
            }
    }

    internal fun review(seriesKey: String): Review? {
        val tag = confirmedOwnerTag() ?: return null
        val profile = profile()
        if (seriesKey.isBlank()) return null
        // Confirm a fresh, readable preference before presenting it as editable.
        val choice = synchronized(processLock) { (decodeStored(profile, tag) ?: return null)[seriesKey] }
        return Review(seriesKey, profile, tag, choice).takeIf { profile == profile() && tag == confirmedOwnerTag() }
    }

    /** Read the persisted row again in case a player changed it while confirmation was open. */
    internal fun reset(review: Review, seriesKey: String, current: () -> Boolean): Boolean {
        fun admitted() = review.profile == profile() && review.ownerTag == confirmedOwnerTag() && current()
        if (review.seriesKey != seriesKey || review.choice == null || !admitted()) return false
        return synchronized(processLock) {
            val key = storageKey(review.profile)
            val updated = runCatching {
                val raw = persistence.read(key) ?: return@synchronized false
                if (decodeOwned(raw, review.ownerTag)[seriesKey] != review.choice) return@synchronized false
                JSONObject(raw).apply { remove(seriesKey) }.toString()
            }.getOrNull() ?: return@synchronized false
            if (!admitted() || !writeStored(key, updated)) return@synchronized false
            processRevision += 1L
            true
        }
    }

    /** The viewer explicitly turned a subtitle on. */
    fun recordOn(seriesKey: String, language: String?, kind: SeriesSubtitleChoice.Kind, forced: Boolean,
                 forcedInstallation: String? = null) = store(seriesKey) {
        val fingerprint = forcedInstallation?.takeIf {
            kind == SeriesSubtitleChoice.Kind.ADDON && forced && installationFormat.matches(it)
        }
        SeriesSubtitleChoice(true, canonicalLanguage(language), kind, forced, referenceSeconds(), fingerprint)
    }

    /** The viewer explicitly turned subtitles off. The last language is kept so the next episode holds it ready. */
    fun recordOff(seriesKey: String) = store(seriesKey) { previous ->
        SeriesSubtitleChoice(false, previous?.language, previous?.kind, previous?.forced ?: false, referenceSeconds())
    }

    private fun store(seriesKey: String, make: (SeriesSubtitleChoice?) -> SeriesSubtitleChoice) {
        if (seriesKey.isBlank()) return
        val tag = confirmedOwnerTag() ?: return
        val profile = profile()
        // Merge against the latest persisted map: several player instances may write in one process. Only this
        // owner's choices are kept: what another owner left is not this owner's to read or extend.
        synchronized(processLock) {
            val latest = decodeStored(profile, tag) ?: return
            val updated = prune(latest + (seriesKey to make(latest[seriesKey])))
            if (!writeStored(storageKey(profile), encode(updated, tag))) return
            processRevision += 1L
            synchronized(lock) {
                cachedProfile = profile
                cachedOwner = tag
                cache = updated
                cachedRevision = processRevision
            }
        }
    }

    // An absent key starts empty. An unreadable one must not be cached or overwritten.
    private fun decodeStored(profile: String, ownerTag: String): Map<String, SeriesSubtitleChoice>? =
        runCatching {
            val raw = persistence.read(storageKey(profile)) ?: return emptyMap()
            decodeOwned(raw, ownerTag)
        }.getOrNull()

    private fun writeStored(key: String, value: String): Boolean =
        runCatching { persistence.write(key, value) }.getOrDefault(false)

    private fun referenceSeconds(): Double = nowMs() / 1000.0 - APPLE_REFERENCE_UNIX_SECONDS

    internal companion object {
        private val processLock = Any()
        @Volatile
        private var processRevision = 0L
        const val MAX_SERIES = 200
        const val KEEP_SERIES = 180
        private const val APPLE_REFERENCE_UNIX_SECONDS = 978_307_200.0
        private val unknownLanguages = setOf("", "und", "unknown", "mul", "zxx")

        private const val OWNER_FIELD = "owner"
        private val installationFormat = Regex("[0-9a-f]{64}")
        private const val OWNER_TAG_CHARS = 16

        fun storageKey(profile: String): String = "stremiox.seriesSubtitleMemory.$profile"

        /**
         * A removed profile's choices go with the profile. The settings file refuses edits while an account
         * Restore holds it; the choices then stay saved under a profile id nothing reads any more.
         */
        fun forget(prefs: SharedPreferences, profileId: String) {
            synchronized(processLock) {
                prefs.edit().remove(storageKey(profileId)).apply()
                processRevision += 1L
            }
        }

        /** The owner a saved choice names: a digest of the owner, so no account id is ever stored. */
        internal fun ownerTag(owner: String): String =
            MessageDigest.getInstance("SHA-256").digest("series-subtitle-owner|$owner".toByteArray())
                .joinToString("") { "%02x".format(it) }.take(OWNER_TAG_CHARS)

        fun canonicalLanguage(raw: String?): String? {
            val trimmed = raw?.trim()?.lowercase() ?: return null
            if (trimmed in unknownLanguages) return null
            return TrackSelector.canonical(trimmed).takeUnless { it in unknownLanguages }
        }

        internal fun prune(choices: Map<String, SeriesSubtitleChoice>): Map<String, SeriesSubtitleChoice> {
            if (choices.size <= MAX_SERIES) return choices
            return choices.entries.sortedByDescending { it.value.timestamp }.take(KEEP_SERIES)
                .associate { it.key to it.value }
        }

        /** The Apple shape, one row per series, each row also naming its owner ([ownerTag]). */
        internal fun encode(choices: Map<String, SeriesSubtitleChoice>, ownerTag: String): String = JSONObject().apply {
            choices.forEach { (seriesKey, choice) ->
                put(seriesKey, JSONObject().apply {
                    put("enabled", choice.enabled)
                    choice.language?.let { put("language", it) }
                    choice.kind?.let { put("kind", it.storageValue) }
                    put("forced", choice.forced)
                    choice.forcedInstallation?.let { put("forcedInstallation", it) }
                    put("ts", choice.timestamp)
                    put(OWNER_FIELD, ownerTag)
                })
            }
        }.toString()

        /** Every row, whoever it names. Rows that fail the shape are dropped one by one; the rest survives. */
        internal fun decode(raw: String): Map<String, SeriesSubtitleChoice> = decodeRows(raw) { true }

        /** Only the rows that name [ownerTag]: another owner's rows, and rows that name nobody, are not read. */
        private fun decodeOwned(raw: String, ownerTag: String): Map<String, SeriesSubtitleChoice> =
            decodeRows(raw) { it.opt(OWNER_FIELD) == ownerTag }

        private fun decodeRows(raw: String, admits: (JSONObject) -> Boolean): Map<String, SeriesSubtitleChoice> {
            val root = JSONObject(raw)
            val out = linkedMapOf<String, SeriesSubtitleChoice>()
            for (seriesKey in root.keys()) {
                val row = root.optJSONObject(seriesKey)?.takeIf(admits) ?: continue
                val enabled = row.opt("enabled") as? Boolean ?: continue
                val timestamp = (row.opt("ts") as? Number)?.toDouble()?.takeIf { it.isFinite() } ?: continue
                val language = (row.opt("language") as? String)?.takeIf { it.isNotBlank() }
                val kind = (row.opt("kind") as? String)?.let { value ->
                    SeriesSubtitleChoice.Kind.entries.firstOrNull { it.storageValue == value }
                }
                val fingerprint = (row.opt("forcedInstallation") as? String)?.takeIf(installationFormat::matches)
                out[seriesKey] = SeriesSubtitleChoice(enabled, language, kind, row.optBoolean("forced", false),
                    timestamp, fingerprint)
            }
            return out
        }
    }
}
