package com.vortx.android.sources

import android.content.Context
import android.content.SharedPreferences
import androidx.annotation.MainThread
import com.vortx.android.profile.ProfileStore
import org.json.JSONObject

internal interface SeriesSourceStickyPersistence {
    fun read(key: String): String?
    fun write(key: String, value: String): Boolean
    fun contains(key: String): Boolean
}

private class SharedPreferencesStickyPersistence(
    private val preferences: SharedPreferences,
) : SeriesSourceStickyPersistence {
    override fun read(key: String): String? = preferences.getString(key, null)
    override fun write(key: String, value: String): Boolean = preferences.edit().putString(key, value).commit()
    override fun contains(key: String): Boolean = preferences.contains(key)
}

/**
 * Remember the explicit series pick. Only an automatic continuation requires a matching source.
 */
class SeriesSourceSticky internal constructor(
    private val persistence: SeriesSourceStickyPersistence,
    private val activeProfileId: () -> String = {
        ProfileStore.sharedOrNull()?.activeProfileId ?: DEFAULT_PROFILE
    },
    private val nowMs: () -> Long = System::currentTimeMillis,
) {
    constructor(
        context: Context,
        activeProfileId: () -> String = {
            ProfileStore.sharedOrNull()?.activeProfileId ?: DEFAULT_PROFILE
        },
        nowMs: () -> Long = System::currentTimeMillis,
    ) : this(
        persistence = SharedPreferencesStickyPersistence(
            context.applicationContext.getSharedPreferences(PREFS_FILE, Context.MODE_PRIVATE),
        ),
        activeProfileId = activeProfileId,
        nowMs = nowMs,
    )

    /**
     * [resolution] is the explicit pick's resolution: a floor so one fallback episode cannot lower the binge.
     * [watchedClass] is the source class of the episode being watched, recorded when its playback published.
     */
    data class Preference(
        val addon: String?,
        val bingeGroup: String?,
        val resolution: Int? = null,
        val watchedClass: WatchedClass? = null,
    ) {
        /** Automatic continuation cannot move an instant playback to P2P. */
        val keepsInstantSource: Boolean get() = watchedClass == WatchedClass.INSTANT
    }

    /**
     * The owner's source-class rule: after an episode played from a non-P2P source (cached or uncached debrid,
     * usenet, a media server, direct HTTP), an automatic pick never takes a raw torrent.
     * Only a raw torrent served peer to peer is [PEER_TO_PEER]. The
     * stored values match Apple `SeriesSourceSticky.WatchedClass`.
     */
    enum class WatchedClass(val storageValue: String) {
        INSTANT("instant"),
        PEER_TO_PEER("peerToPeer"),
        ;

        companion object {
            fun fromStorage(raw: String?): WatchedClass? = entries.firstOrNull { it.storageValue == raw }
        }
    }

    /** Captures both the profile and this screen's profile-switch epoch before an async resolve starts. */
    class WriteToken internal constructor(
        val profile: String,
        val seriesKey: String,
        internal val profileGeneration: Long,
    )

    internal data class Choice(
        val addon: String?,
        val bingeGroup: String?,
        val timestamp: Double,
        val resolution: Int? = null,
        val watchedClass: WatchedClass? = null,
    ) {
        fun preference(): Preference = Preference(addon, bingeGroup, resolution, watchedClass)
    }

    private val lock = Any()
    private var cachedProfile: String? = null
    private var cache: Map<String, Choice>? = null
    private var cachedRevision: Long = -1L
    private var profileGeneration: Long = 0L

    fun currentProfileId(): String = activeProfileId().ifBlank { DEFAULT_PROFILE }

    /**
     * Invalidate every outstanding write token when ProfileStore switches, including A -> B -> A. Checking only
     * the profile string would let a slow resolve from the first A session write after the round trip back to A.
     */
    fun onProfileChanged() = synchronized(lock) {
        profileGeneration += 1L
        cachedProfile = null
        cache = null
        cachedRevision = -1L
    }

    fun capture(seriesKey: String): WriteToken? {
        if (seriesKey.isBlank()) return null
        return synchronized(lock) {
            WriteToken(currentProfileId(), seriesKey, profileGeneration)
        }
    }

    /** Record only explicit viewer picks. Automatic selection and failover callers must never call this. */
    @MainThread
    fun record(seriesKey: String, addon: String?, bingeGroup: String?, resolution: Int? = null) {
        capture(seriesKey)?.let { record(it, addon, bingeGroup, resolution) }
    }

    /** Returns false if resolve crossed a profile switch or persistence failed. */
    @MainThread
    fun record(token: WriteToken, addon: String?, bingeGroup: String?, resolution: Int? = null): Boolean {
        if (addon.isNullOrBlank() && bingeGroup.isNullOrBlank()) return false
        synchronized(lock) {
            if (
                token.profileGeneration != profileGeneration ||
                token.profile != currentProfileId()
            ) {
                return false
            }
        }

        // The process-wide critical section is deliberate. Multiple detail screens own separate store instances;
        // each write must merge against the latest persisted map, not its instance cache, or concurrent picks for
        // different series lose whichever write commits first.
        return synchronized(processLock) write@{
            synchronized(lock) {
                if (
                    token.profileGeneration != profileGeneration ||
                    token.profile != currentProfileId()
                ) {
                    return@write false
                }
            }
            val latest = decodeStored(token.profile)
            val updated = latest.toMutableMap().apply {
                put(
                    token.seriesKey,
                    Choice(
                        addon = addon?.takeIf { it.isNotBlank() },
                        bingeGroup = bingeGroup?.takeIf { it.isNotBlank() },
                        timestamp = appleReferenceSeconds(nowMs()),
                        resolution = resolution?.takeIf { it > 0 },
                        // A new pick keeps the watched class; the class follows what actually played.
                        watchedClass = latest[token.seriesKey]?.watchedClass,
                    ),
                )
            }
            persist(token, updated)
        }
    }

    /**
     * Record the class of the playback that just published for this series, under [shouldRecordWatchedClass].
     * Writes only on a change, so a steady binge never rewrites the store. Returns whether the record changed;
     * false also when the write crossed a profile switch or persistence failed.
     */
    @MainThread
    fun recordWatchedClass(token: WriteToken, watchedClass: WatchedClass, explicit: Boolean): Boolean {
        if (!tokenIsCurrent(token)) return false
        return synchronized(processLock) write@{
            if (!tokenIsCurrent(token)) return@write false
            val latest = decodeStored(token.profile)
            val existing = latest[token.seriesKey]
            if (!shouldRecordWatchedClass(watchedClass, existing?.watchedClass, explicit)) return@write false
            val choice = (existing ?: Choice(addon = null, bingeGroup = null, timestamp = 0.0))
                .copy(timestamp = appleReferenceSeconds(nowMs()), watchedClass = watchedClass)
            persist(token, latest + (token.seriesKey to choice))
        }
    }

    /** Only correct a manual label if another screen has not replaced that pick. */
    @MainThread
    internal fun recordDecodedResolution(token: WriteToken, expected: Preference, lines: Int): Boolean {
        if (lines <= 0 || !tokenIsCurrent(token)) return false
        return synchronized(processLock) write@{
            if (!tokenIsCurrent(token)) return@write false
            val latest = decodeStored(token.profile)
            val choice = latest[token.seriesKey] ?: return@write false
            if (choice.preference() != expected || choice.resolution == lines) return@write false
            persist(token, latest + (token.seriesKey to choice.copy(resolution = lines)))
        }
    }

    private fun tokenIsCurrent(token: WriteToken): Boolean = synchronized(lock) {
        token.profileGeneration == profileGeneration && token.profile == currentProfileId()
    }

    /** Caller holds [processLock] and has merged against the latest persisted map. */
    private fun persist(token: WriteToken, updated: Map<String, Choice>): Boolean {
        val pruned = prune(updated)
        if (!persistence.write(storageKey(token.profile), encode(pruned))) return false
        processRevision += 1L
        synchronized(lock) {
            cachedProfile = token.profile
            cache = pruned
            cachedRevision = processRevision
        }
        // Deliberately no StreamRanking.invalidateCaches(): stickiness is applied outside the score memo.
        return true
    }

    /** Thread-safe read; callers snapshot the immutable result before an off-thread rank pass. */
    fun preference(seriesKey: String): Preference? {
        if (seriesKey.isBlank()) return null
        return loaded().second[seriesKey]?.preference()
    }

    private fun loaded(): Pair<String, Map<String, Choice>> {
        val profile = currentProfileId()
        synchronized(lock) {
            if (cachedProfile == profile && cachedRevision == processRevision) {
                cache?.let { return profile to it }
            }
        }

        return synchronized(processLock) {
            val decoded = decodeStored(profile)
            synchronized(lock) {
                cachedProfile = profile
                cache = decoded
                cachedRevision = processRevision
            }
            profile to decoded
        }
    }

    private fun decodeStored(profile: String): Map<String, Choice> {
        val raw = persistence.read(storageKey(profile)) ?: return emptyMap()
        return runCatching { decode(raw) }.getOrElse {
            quarantineOnce(profile, raw)
            emptyMap()
        }
    }

    private fun quarantineOnce(profile: String, raw: String) {
        val key = storageKey(profile) + QUARANTINE_SUFFIX
        if (!persistence.contains(key)) persistence.write(key, raw)
    }

    internal companion object {
        private val processLock = Any()
        @Volatile
        private var processRevision: Long = 0L
        const val PREFS_FILE = "vortx_settings"
        const val DEFAULT_PROFILE = "default"
        const val MAX_SERIES = 200
        const val KEEP_SERIES = 180
        private const val QUARANTINE_SUFFIX = ".undecodable"
        private const val APPLE_REFERENCE_UNIX_SECONDS = 978_307_200.0

        fun storageKey(profile: String): String = "stremiox.seriesSourceSticky.$profile"

        /** Match the ranker's 4K value and tolerate light cropping of standard video dimensions. */
        fun decodedTier(lines: Int): Int? = when (lines.toLong() * 105 / 100) {
            in 2160L..Long.MAX_VALUE -> 4000
            in 1440L..2159L -> 1440
            in 1080L..1439L -> 1080
            in 720L..1079L -> 720
            in 576L..719L -> 576
            in 540L..575L -> 540
            in 480L..539L -> 480
            else -> null
        }

        /**
         * The resolution floor a newly accepted playback anchors the binge to. [live] is the anchor of what was
         * being watched in this session, [remembered] the series preference the binge reads ([live] first, else the
         * stored pick), [label] the accepted source's own resolution label.
         *
         * The viewer's own pick takes its label. An automatic continuation (advance, prepared handoff, retry or
         * player hop) keeps the floor of what was being watched: a fallback's label can neither raise it nor, when
         * missing, drop it, and only the anchored source's decoded picture moves it afterwards. A fresh automatic
         * start keeps a remembered floor only for the same add-on and release, so a stale stored pick never steers.
         */
        fun anchoredFloor(
            live: Preference?,
            remembered: Preference?,
            addon: String,
            bingeGroup: String?,
            label: Int?,
            explicit: Boolean,
            continuation: Boolean,
        ): Int? {
            if (explicit) return label
            if (continuation) live?.resolution?.let { return it }
            if (remembered == null || reanchors(remembered, addon, bingeGroup)) return label
            return remembered.resolution ?: label
        }

        /** Whether an accepted playback names another add-on or release than the [remembered] binge source. */
        fun reanchors(remembered: Preference?, addon: String, bingeGroup: String?): Boolean =
            remembered == null || !remembered.addon.equals(addon, ignoreCase = true) || remembered.bingeGroup != bingeGroup

        /**
         * The floor the anchored playback's decoded [tier] sets, or null for no change. The viewer's own pick takes
         * its picture. An automatic picture never lifts the floor above the anchored source's [label], so the
         * release on screen stays admissible by label on its next episode. A continuation, or a fresh start on the
         * remembered release, may only raise the floor. A fresh automatic start on another add-on or release
         * ([reanchored]) took its label as the floor and replaces it with the picture actually watched, so the same
         * release passes the decoded check on its next in-player advance. Mirrors Apple `recordWatchedClass`.
         */
        fun decodedFloor(current: Int?, tier: Int, label: Int?, explicit: Boolean, reanchored: Boolean): Int? {
            val next = when {
                explicit -> tier
                label != null && label < tier -> label
                else -> tier
            }
            val floor = if (explicit || reanchored || current == null || next > current) next else current
            return floor.takeIf { it != current }
        }

        /** The class of the file that published: only a raw torrent the torrent engine serves is peer to peer. */
        fun watchedClass(servedPeerToPeer: Boolean): WatchedClass =
            if (servedPeerToPeer) WatchedClass.PEER_TO_PEER else WatchedClass.INSTANT

        /**
         * An automatic pick never moves an instant series to P2P: one forced torrent episode (nothing else
         * answered) must not teach the binge to leave instant sources. The viewer's own pick, a series with no
         * class yet, or an automatic instant episode records its class. Mirrors Apple `shouldRecordWatchedClass`.
         */
        fun shouldRecordWatchedClass(observed: WatchedClass, existing: WatchedClass?, explicit: Boolean): Boolean {
            if (existing == observed) return false
            return explicit || existing == null || observed == WatchedClass.INSTANT
        }

        internal fun prune(choices: Map<String, Choice>): Map<String, Choice> {
            if (choices.size <= MAX_SERIES) return choices.toMap()
            return choices.entries
                .sortedByDescending { it.value.timestamp }
                .take(KEEP_SERIES)
                .associate { it.key to it.value }
        }

        internal fun encode(choices: Map<String, Choice>): String = JSONObject().apply {
            choices.forEach { (seriesKey, choice) ->
                put(
                    seriesKey,
                    JSONObject().apply {
                        choice.addon?.let { put("addon", it) }
                        choice.bingeGroup?.let { put("bingeGroup", it) }
                        choice.resolution?.let { put("resolution", it) }
                        choice.watchedClass?.let { put("watchedClass", it.storageValue) }
                        put("ts", choice.timestamp)
                    },
                )
            }
        }.toString()

        internal fun decode(raw: String): Map<String, Choice> {
            val root = JSONObject(raw)
            val out = linkedMapOf<String, Choice>()
            val keys = root.keys()
            while (keys.hasNext()) {
                val seriesKey = keys.next()
                val obj = root.getJSONObject(seriesKey)
                val timestamp = obj.getDouble("ts")
                require(timestamp.isFinite())
                val addon = obj.optionalString("addon")
                val bingeGroup = obj.optionalString("bingeGroup")
                // Older records carry no resolution: no floor until the next explicit pick.
                val resolution = if (obj.has("resolution") && !obj.isNull("resolution")) obj.getInt("resolution") else null
                // Older records, and a value this build does not know, carry no class: no rule until one plays.
                val watchedClass = WatchedClass.fromStorage(obj.optionalString("watchedClass"))
                out[seriesKey] = Choice(addon, bingeGroup, timestamp, resolution, watchedClass)
            }
            return out
        }

        private fun JSONObject.optionalString(key: String): String? =
            if (!has(key) || isNull(key)) null else getString(key)

        private fun appleReferenceSeconds(unixMs: Long): Double =
            unixMs / 1000.0 - APPLE_REFERENCE_UNIX_SECONDS
    }
}

/** Short-lived process memory of providers whose most recent source failed. */
object ProviderHealth {
    const val FAILURE_DECAY_MS = 600_000L
    const val MAX_PROVIDERS = 64

    private val lock = Any()
    private val failures = linkedMapOf<String, Long>()

    fun noteFailure(addonName: String, nowMs: Long = monotonicMs()) {
        val key = normalize(addonName) ?: return
        synchronized(lock) {
            failures[key] = nowMs
            pruneLocked(nowMs)
        }
    }

    fun penaltyActive(addonName: String?, nowMs: Long = monotonicMs()): Boolean {
        val key = normalize(addonName) ?: return false
        return synchronized(lock) {
            val failedAt = failures[key] ?: return@synchronized false
            nowMs - failedAt in 0 until FAILURE_DECAY_MS
        }
    }

    /** Immutable snapshot for an off-thread source-list rank. */
    fun activeAddons(nowMs: Long = monotonicMs()): Set<String> = synchronized(lock) {
        pruneLocked(nowMs)
        failures.keys.toSet()
    }

    internal fun clearForTests() = synchronized(lock) { failures.clear() }

    private fun pruneLocked(nowMs: Long) {
        failures.entries.removeAll { nowMs - it.value !in 0 until FAILURE_DECAY_MS }
        if (failures.size <= MAX_PROVIDERS) return
        failures.entries
            .sortedBy { it.value }
            .take(failures.size - MAX_PROVIDERS)
            .forEach { failures.remove(it.key) }
    }

    private fun normalize(addonName: String?): String? =
        addonName?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }

    private fun monotonicMs(): Long = System.nanoTime() / 1_000_000L
}
