package com.vortx.android.sources

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.player.TrackSelector
import com.vortx.android.profile.ProfileStore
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
 */
class SeriesSubtitleMemory internal constructor(
    private val persistence: SeriesSourceStickyPersistence,
    private val activeProfileId: () -> String = {
        ProfileStore.sharedOrNull()?.activeProfileId ?: SeriesSourceSticky.DEFAULT_PROFILE
    },
    private val nowMs: () -> Long = System::currentTimeMillis,
) {
    constructor(context: Context) : this(
        SharedPreferencesSubtitlePersistence(
            context.applicationContext.getSharedPreferences(SeriesSourceSticky.PREFS_FILE, Context.MODE_PRIVATE),
        ),
    )

    private val lock = Any()
    private var cachedProfile: String? = null
    private var cache: Map<String, SeriesSubtitleChoice>? = null
    private var cachedRevision = -1L

    private fun profile(): String = activeProfileId().ifBlank { SeriesSourceSticky.DEFAULT_PROFILE }

    /** The remembered choice for [seriesKey], null when the viewer never chose a subtitle for this show. */
    fun choice(seriesKey: String): SeriesSubtitleChoice? {
        if (seriesKey.isBlank()) return null
        val profile = profile()
        synchronized(lock) {
            if (cachedProfile == profile && cachedRevision == processRevision) cache?.let { return it[seriesKey] }
        }
        val decoded = synchronized(processLock) { decodeStored(profile) }
        synchronized(lock) {
            cachedProfile = profile
            cache = decoded
            cachedRevision = processRevision
        }
        return decoded[seriesKey]
    }

    /** The viewer explicitly turned a subtitle on. */
    fun recordOn(seriesKey: String, language: String?, kind: SeriesSubtitleChoice.Kind, forced: Boolean) =
        store(seriesKey) { SeriesSubtitleChoice(true, canonicalLanguage(language), kind, forced, referenceSeconds()) }

    /** The viewer explicitly turned subtitles off. The last language is kept so the next episode holds it ready. */
    fun recordOff(seriesKey: String) = store(seriesKey) { previous ->
        SeriesSubtitleChoice(false, previous?.language, previous?.kind, previous?.forced ?: false, referenceSeconds())
    }

    private fun store(seriesKey: String, make: (SeriesSubtitleChoice?) -> SeriesSubtitleChoice) {
        if (seriesKey.isBlank()) return
        val profile = profile()
        // Merge against the latest persisted map: several player instances may write in one process.
        synchronized(processLock) {
            val latest = decodeStored(profile)
            val updated = prune(latest + (seriesKey to make(latest[seriesKey])))
            if (!persistence.write(storageKey(profile), encode(updated))) return
            processRevision += 1L
            synchronized(lock) {
                cachedProfile = profile
                cache = updated
                cachedRevision = processRevision
            }
        }
    }

    // Fail open: a preference loss costs one re-pick, never playback.
    private fun decodeStored(profile: String): Map<String, SeriesSubtitleChoice> =
        persistence.read(storageKey(profile))?.let { runCatching { decode(it) }.getOrNull() } ?: emptyMap()

    private fun referenceSeconds(): Double = nowMs() / 1000.0 - APPLE_REFERENCE_UNIX_SECONDS

    internal companion object {
        private val processLock = Any()
        @Volatile
        private var processRevision = 0L
        const val MAX_SERIES = 200
        const val KEEP_SERIES = 180
        private const val APPLE_REFERENCE_UNIX_SECONDS = 978_307_200.0
        private val unknownLanguages = setOf("", "und", "unknown", "mul", "zxx")

        fun storageKey(profile: String): String = "stremiox.seriesSubtitleMemory.$profile"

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

        internal fun encode(choices: Map<String, SeriesSubtitleChoice>): String = JSONObject().apply {
            choices.forEach { (seriesKey, choice) ->
                put(seriesKey, JSONObject().apply {
                    put("enabled", choice.enabled)
                    choice.language?.let { put("language", it) }
                    choice.kind?.let { put("kind", it.storageValue) }
                    put("forced", choice.forced)
                    put("ts", choice.timestamp)
                })
            }
        }.toString()

        /** Rows that fail the shape are dropped one by one; the rest of the memory survives. */
        internal fun decode(raw: String): Map<String, SeriesSubtitleChoice> {
            val root = JSONObject(raw)
            val out = linkedMapOf<String, SeriesSubtitleChoice>()
            for (seriesKey in root.keys()) {
                val row = root.optJSONObject(seriesKey) ?: continue
                val enabled = row.opt("enabled") as? Boolean ?: continue
                val timestamp = (row.opt("ts") as? Number)?.toDouble()?.takeIf { it.isFinite() } ?: continue
                val language = (row.opt("language") as? String)?.takeIf { it.isNotBlank() }
                val kind = (row.opt("kind") as? String)?.let { value ->
                    SeriesSubtitleChoice.Kind.entries.firstOrNull { it.storageValue == value }
                }
                out[seriesKey] = SeriesSubtitleChoice(enabled, language, kind, row.optBoolean("forced", false), timestamp)
            }
            return out
        }
    }
}
