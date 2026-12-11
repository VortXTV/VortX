package com.vortx.android.player.subtitles

import android.content.SharedPreferences
import com.vortx.android.player.savedSubtitleOffset
import com.vortx.android.player.subtitles.SubtitleTimingContract.HAND_MAX_ABS_S
import com.vortx.android.player.subtitles.SubtitleTimingContract.LEGACY_MEMORY_KEY
import com.vortx.android.player.subtitles.SubtitleTimingContract.MEMORY_KEY_PREFIX
import com.vortx.android.player.subtitles.SubtitleTimingContract.MEMORY_MAX_ENTRIES
import com.vortx.android.player.subtitles.SubtitleTimingContract.SUBTITLE_KEY_ADDON
import com.vortx.android.player.subtitles.SubtitleTimingContract.SUBTITLE_KEY_EMBEDDED
import com.vortx.android.player.subtitles.SubtitleTimingContract.SUBTITLE_KEY_FILE
import com.vortx.android.player.subtitles.SubtitleTimingContract.SUBTITLE_KEY_POOL
import com.vortx.android.sync.NativeSettingsFence
import com.vortx.android.sync.SessionOwnerSnapshot
import java.security.MessageDigest
import kotlin.coroutines.cancellation.CancellationException
import kotlin.math.abs
import kotlin.math.floor
import org.json.JSONArray
import org.json.JSONObject

/**
 * The viewer's saved hand timings for one profile on this device (design 5.9): one value under
 * `vortx.subtitleTiming.v3.<profile id>` in `vortx_settings`, holding a record per (title or episode, subtitle
 * file) and the legacy adoption marker. Never synced (SettingsBackup lists the prefix as device-local) and
 * removed when the account changes or the profile is deleted, because the owner profile id is the same fixed
 * value in every account.
 *
 * Only the viewer's own timing is saved here: automatic results never are (rule H2). An explicit "original
 * timing" is a record with a zero hand value and is kept. Writes the settings file refuses while an account
 * Restore holds it return false and change nothing.
 *
 * A blank [profileId] leaves the memory inert rather than reading another profile's value.
 */
class SubtitleTimingMemory(
    private val prefs: SharedPreferences,
    profileId: String,
    private val nowSeconds: () -> Double = { System.currentTimeMillis() / 1_000.0 },
) {
    private val storage: String? = profileId.takeIf { it.isNotBlank() }?.let(::storageKey)

    /** The saved hand timing for [key] (see [timingKey]), or null. */
    fun record(key: String): SubtitleTimingRecord? {
        val storage = storage ?: return null
        if (key.isBlank()) return null
        return synchronized(lock) { read(prefs, storage) }.records[key]?.record
    }

    /** Saves [record] for [key], or forgets it when null. False when nothing could be stored. */
    fun save(key: String, record: SubtitleTimingRecord?): Boolean {
        val storage = storage ?: return false
        if (key.isBlank() || (record != null && !record.isStorable())) return false
        synchronized(lock) {
            val current = read(prefs, storage)
            if (record == null) {
                if (key !in current.records) return true
                return write(prefs, storage, current.copy(records = current.records - key))
            }
            val now = nowSeconds().takeIf { it.isFinite() } ?: return false
            return write(prefs, storage, current.copy(records = evicting(current.records + (key to Row(record, now)), key)))
        }
    }

    /**
     * Adopts the pre-wave saved delay of the title or episode [contentKey] (`vortx.subtitleOffsetMemory.v1`,
     * read only) as a hand record with base none for the first subtitle mounted for it, and marks the title so
     * no other subtitle adopts it. Null when the title was already adopted, [key] already has its own record,
     * there is no saved delay, or the record and the marker could not both be stored.
     *
     * Android's legacy scope is the title or episode key, which the legacy store itself keeps in plain text,
     * so the marker keeps it as is.
     */
    fun adoptLegacy(contentKey: String, key: String): SubtitleTimingRecord? {
        val storage = storage ?: return null
        if (contentKey.isBlank() || key.isBlank()) return null
        synchronized(lock) {
            val current = read(prefs, storage)
            if (contentKey in current.adopted || key in current.records) return null
            val seconds = savedSubtitleOffset(readString(prefs, LEGACY_MEMORY_KEY), contentKey) ?: return null
            val record = SubtitleTimingRecord(
                handTenths = Math.round(seconds * 10.0),
                baseKind = SubtitleTimingBaseKind.NONE,
                ratioId = null,
                baseShiftMs = 0L,
                folded = false,
            )
            if (record.handTenths == 0L || !record.isStorable()) return null
            val now = nowSeconds().takeIf { it.isFinite() } ?: return null
            val next = Stored(evicting(current.records + (key to Row(record, now)), key), current.adopted + contentKey)
            return if (write(prefs, storage, next)) record else null
        }
    }

    private data class Row(val record: SubtitleTimingRecord, val updated: Double)

    private data class Stored(val records: Map<String, Row>, val adopted: Set<String>) {
        companion object {
            val EMPTY = Stored(emptyMap(), emptySet())
        }
    }

    companion object {
        private val lock = Any()
        private const val HAND_BOUND_TENTHS = HAND_MAX_ABS_S * 10
        private const val SHIFT_BOUND_MS = HAND_MAX_ABS_S * 1_000
        private const val KEY_SEPARATOR = '|'
        private const val HASH_CHARS = 32
        private const val SHORT_HASH_CHARS = 16
        private val SUBTITLE_PREFIXES = listOf(SUBTITLE_KEY_ADDON, SUBTITLE_KEY_POOL, SUBTITLE_KEY_FILE, SUBTITLE_KEY_EMBEDDED)
        private val accountFollower = SubtitleTimingAccountFollower()

        fun storageKey(profileId: String): String = MEMORY_KEY_PREFIX + profileId

        /**
         * The record key for one subtitle file of one title or episode, and of one release when the player
         * knows it. Null when either part is blank, the subtitle key has no contract prefix, or a part holds
         * the separator.
         */
        fun timingKey(contentKey: String?, subtitleKey: String?, release: String? = null): String? {
            val content = contentKey?.trim()?.takeIf { it.isNotEmpty() && KEY_SEPARATOR !in it } ?: return null
            val subtitle = subtitleKey?.trim()?.takeIf { key ->
                KEY_SEPARATOR !in key && SUBTITLE_PREFIXES.any { key.startsWith(it) && key.length > it.length }
            } ?: return null
            val releasePart = release?.trim()?.takeIf { it.isNotEmpty() }?.let { "r" + hash(it.toByteArray()).take(SHORT_HASH_CHARS) }
            return listOfNotNull(content, releasePart, subtitle).joinToString(KEY_SEPARATOR.toString())
        }

        /** An add-on file: a hash of its whole address, so the address is never stored. */
        fun addonSubtitleKey(url: String): String? =
            url.trim().takeIf { it.isNotEmpty() }?.let { SUBTITLE_KEY_ADDON + hash(it.toByteArray()).take(HASH_CHARS) }

        /** A community file: its pool id. */
        fun poolSubtitleKey(id: String): String? =
            id.trim().takeIf { it.isNotEmpty() && KEY_SEPARATOR !in it }?.let { SUBTITLE_KEY_POOL + it }

        /** The viewer's own file: a hash of its bytes, so the same file always finds its record. */
        fun fileSubtitleKey(bytes: ByteArray): String? =
            bytes.takeIf { it.isNotEmpty() }?.let { SUBTITLE_KEY_FILE + hash(it).take(HASH_CHARS) }

        /** An embedded track: its language and a hash of its title. */
        fun embeddedSubtitleKey(language: String?, title: String?): String {
            val tag = language.orEmpty().lowercase().filter { it.isLetterOrDigit() || it == '-' }.ifEmpty { "und" }
            return SUBTITLE_KEY_EMBEDDED + tag + ":" + hash(title.orEmpty().trim().toByteArray()).take(SHORT_HASH_CHARS)
        }

        /** Forgets every profile's hand timings; the legacy store and every other key stay. */
        fun purgeAll(prefs: SharedPreferences): Boolean = synchronized(lock) {
            val owned = prefs.all.keys.filter { it.startsWith(MEMORY_KEY_PREFIX) }
            // Nothing to forget writes nothing, so a fresh device's settings stay untouched for its first Restore.
            if (owned.isEmpty()) true else edit(prefs) { owned.forEach { remove(it) } }
        }

        /** Forgets one deleted profile's hand timings, by its exact key. */
        fun purgeProfile(prefs: SharedPreferences, profileId: String): Boolean = synchronized(lock) {
            val key = storageKey(profileId)
            if (profileId.isBlank() || !prefs.contains(key)) true else edit(prefs) { remove(key) }
        }

        /** VortXSyncManager calls this for every owner publication; see [SubtitleTimingAccountFollower]. */
        internal fun followAccount(prefs: SharedPreferences, previous: SessionOwnerSnapshot, next: SessionOwnerSnapshot): Boolean =
            accountFollower.follow(prefs, previous, next)

        private fun SubtitleTimingRecord.isStorable(): Boolean =
            abs(handTenths) <= HAND_BOUND_TENTHS && abs(baseShiftMs) <= SHIFT_BOUND_MS &&
                (baseKind == SubtitleTimingBaseKind.RATIO) == (ratioId != null) && ratioId?.isBlank() != true

        private fun evicting(records: Map<String, Row>, keep: String): Map<String, Row> {
            val overflow = records.size - MEMORY_MAX_ENTRIES
            if (overflow <= 0) return records
            val oldest = records.entries.asSequence()
                .filter { it.key != keep }
                .sortedWith(compareBy<Map.Entry<String, Row>>({ it.value.updated }, { it.key }))
                .take(overflow)
                .map { it.key }
                .toSet()
            return records - oldest
        }

        private fun read(prefs: SharedPreferences, storage: String): Stored =
            readString(prefs, storage)?.let(::decode) ?: Stored.EMPTY

        /** A value of another type under the key reads as absent, like malformed JSON. */
        private fun readString(prefs: SharedPreferences, key: String): String? =
            try {
                prefs.getString(key, null)
            } catch (_: ClassCastException) {
                null
            }

        private fun write(prefs: SharedPreferences, storage: String, value: Stored): Boolean =
            edit(prefs) { putString(storage, encode(value)) }

        /** False when the settings file refuses the edit because an account Restore holds it. */
        private fun edit(prefs: SharedPreferences, change: SharedPreferences.Editor.() -> Unit): Boolean =
            try {
                val editor = prefs.edit()
                editor.change()
                editor.apply()
                true
            } catch (_: NativeSettingsFence.RestoreFlatSettingsBusy) {
                false
            }

        private fun encode(value: Stored): String = JSONObject()
            .put("records", JSONObject().apply {
                value.records.toSortedMap().forEach { (key, row) -> put(key, encodeRow(row)) }
            })
            .put("adopted", JSONArray(value.adopted.sorted()))
            .toString()

        private fun encodeRow(row: Row): JSONObject = JSONObject()
            .put("handSeconds", row.record.handTenths / 10.0)
            .put("baseKind", row.record.baseKind.id)
            .apply { row.record.ratioId?.let { put("ratioId", it) } }
            .put("baseShiftMs", row.record.baseShiftMs)
            .put("folded", row.record.folded)
            .put("updated", row.updated)

        /** A value that is not the expected object reads as empty; a row of the wrong shape is dropped alone. */
        private fun decode(raw: String): Stored {
            val root = try {
                JSONObject(raw)
            } catch (_: org.json.JSONException) {
                return Stored.EMPTY
            }
            val records = linkedMapOf<String, Row>()
            root.optJSONObject("records")?.let { rows ->
                for (key in rows.keys()) {
                    if (key.isBlank()) continue
                    rows.optJSONObject(key)?.let(::decodeRow)?.let { records[key] = it }
                }
            }
            val adopted = linkedSetOf<String>()
            root.optJSONArray("adopted")?.let { list ->
                for (index in 0 until list.length()) (list.opt(index) as? String)?.takeIf { it.isNotBlank() }?.let(adopted::add)
            }
            return Stored(records, adopted)
        }

        private fun decodeRow(row: JSONObject): Row? {
            val handSeconds = (row.opt("handSeconds") as? Number)?.toDouble()
                ?.takeIf { it.isFinite() && abs(it) <= HAND_MAX_ABS_S + 1e-9 } ?: return null
            val handTenths = Math.round(handSeconds * 10.0).takeIf { abs(it) <= HAND_BOUND_TENTHS } ?: return null
            val baseKind = (row.opt("baseKind") as? String)?.let(SubtitleTimingBaseKind::fromId) ?: return null
            val ratioId = when (val value = row.opt("ratioId")) {
                null, JSONObject.NULL -> null
                is String -> value.takeIf { it.isNotBlank() }
                else -> return null
            }
            val shift = (row.opt("baseShiftMs") as? Number)?.toDouble()
                ?.takeIf { it.isFinite() && it == floor(it) && abs(it) <= SHIFT_BOUND_MS } ?: return null
            val folded = row.opt("folded") as? Boolean ?: return null
            val updated = (row.opt("updated") as? Number)?.toDouble()?.takeIf { it.isFinite() } ?: return null
            return Row(SubtitleTimingRecord(handTenths, baseKind, ratioId, shift.toLong(), folded), updated)
        }

        private fun hash(bytes: ByteArray): String =
            MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
    }
}

/**
 * Forgets every profile's hand timings when the account that owns this device changes (design 5.9): at
 * sign-out, when another account adopts the device, and when an account adopts a device used signed out,
 * because that account did not set them. The same account signing in again keeps them, and an unreadable
 * session in between is not a change. A purge the settings file refuses is retried at the next publication.
 *
 * Fed by VortXSyncManager's single owner publication, so every sign-in and sign-out path reaches it,
 * including the ones that never pass the account screen.
 */
internal class SubtitleTimingAccountFollower {
    /** The last owner this follower saw published, so a refused purge or an unknown state is bridged. */
    private var lastKnown: String? = null

    @Synchronized
    fun follow(prefs: SharedPreferences, previous: SessionOwnerSnapshot, next: SessionOwnerSnapshot): Boolean {
        val after = identity(next) ?: return true
        val before = lastKnown ?: identity(previous)
        if (before != null && before != after && !purge(prefs)) {
            // The previous owner's timings are still here: compare the next publication with that owner.
            lastKnown = before
            return false
        }
        lastKnown = after
        return true
    }

    /** An owner publication must never fail because this device-local memory could not be cleared. */
    private fun purge(prefs: SharedPreferences): Boolean =
        try {
            SubtitleTimingMemory.purgeAll(prefs)
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: RuntimeException) {
            false
        }

    private fun identity(owner: SessionOwnerSnapshot): String? = when (owner) {
        is SessionOwnerSnapshot.Account -> "account:" + owner.id
        is SessionOwnerSnapshot.SignedOutLocal -> SIGNED_OUT
        is SessionOwnerSnapshot.UnknownOrUnavailable -> null
    }

    private companion object {
        const val SIGNED_OUT = "signed-out"
    }
}
