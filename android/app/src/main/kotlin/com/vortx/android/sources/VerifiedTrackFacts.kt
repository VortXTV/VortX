package com.vortx.android.sources

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.player.TrackSelector
import com.vortx.android.profile.LastStreamStore
import java.security.MessageDigest
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject

/**
 * What a player found inside one exact file after it opened it: its audio tracks (language, channel count, Atmos
 * or DTS:X), its subtitle languages and its Dolby Vision profile. A release name only claims these; a file that
 * played shows them. Device-local and never synced ([VerifiedTrackFactsStore]). Apple `VerifiedTrackFacts.swift`.
 *
 * Readings are normalised the same way on every platform (the shared fixture
 * `test/fixtures/verified-track-facts-v1.json`, also read by the Apple runner): languages take the canonical base
 * code the audio-language filter compares with ([TrackSelector.canonical]), an undetermined tag says nothing,
 * channel counts and Dolby Vision profiles outside a sane range are left out, a track that says nothing is dropped,
 * and a track another track of the same file says more about folds into it, in place. Facts about one file only
 * accumulate: a later player that cannot see a track does not take it away.
 */
data class VerifiedTrackFacts(
    /** The file's audio tracks, in the order they were first seen. */
    val audio: List<Audio>,
    /** The file's subtitle languages, canonical, each once, in the order first seen. */
    val subtitleLanguages: List<String>,
    val dolbyVisionProfile: Int?,
    /** When the latest reading of this file was taken (Unix seconds): the store's recency order. */
    val verifiedAt: Double,
) {
    /** An object-based audio format the decoder named, never the release name. */
    enum class Immersive(val wire: String) { ATMOS("atmos"), DTS_X("dtsx") }

    /** One audio track as the file holds it. */
    data class Audio(
        /** Canonical base language (`en`, `ja`), null when the track carried no usable tag. */
        val language: String?,
        /** Channel count: 2 for stereo, 6 for 5.1, 8 for 7.1. Null when the player did not say. */
        val channels: Int?,
        val immersive: Immersive?,
    ) {
        /** Says nothing at all: no language, no channel count, no immersive format. */
        val isEmpty: Boolean get() = language == null && channels == null && immersive == null

        /** Whether [other] is the same track with at least as much said about it, and more. */
        fun foldsInto(other: Audio): Boolean =
            this != other && language == other.language &&
                (channels == null || channels == other.channels) &&
                (immersive == null || immersive == other.immersive)
    }

    /**
     * One exact file: a torrent's info hash with the index of the file inside it, or an NZB's own hash. A torrent
     * with no file index names no exact file (a season pack holds many), so it has no key.
     */
    class FileKey private constructor(val rawValue: String) {
        override fun equals(other: Any?): Boolean = other is FileKey && other.rawValue == rawValue
        override fun hashCode(): Int = rawValue.hashCode()
        override fun toString(): String = rawValue

        companion object {
            private const val BASE32_ALPHABET = "abcdefghijklmnopqrstuvwxyz234567"
            private const val MAX_SAVED_INDEX_DIGITS = 6

            /** `bt:<40 lowercase hex>:<file index>`. A base32 info hash is read as the same hash in hex. */
            fun torrent(infoHash: String, fileIndex: Int?): FileKey? {
                if (fileIndex == null || fileIndex < 0) return null
                val hash = hexInfoHash(infoHash) ?: return null
                return FileKey("bt:$hash:$fileIndex")
            }

            /**
             * `nzb:<lowercase hex>`: the NZB's md5 an add-on names, or the post hash the engine names. Never a
             * link, which can carry an indexer key.
             */
            fun nzb(hash: String): FileKey? {
                val value = hash.trim().lowercase()
                if (value.length !in 32..128 || !value.all(::isHex)) return null
                return FileKey("nzb:$value")
            }

            /** A saved key read back: only a key in the exact form this build writes. */
            internal fun saved(raw: String): FileKey? {
                val key = if (raw.startsWith("nzb:")) {
                    nzb(raw.removePrefix("nzb:"))
                } else {
                    val parts = raw.split(':')
                    if (parts.size == 3 && parts[0] == "bt" && parts[2].isNotEmpty() &&
                        parts[2].length <= MAX_SAVED_INDEX_DIGITS && parts[2].all(::isDigit)
                    ) torrent(parts[1], parts[2].toInt()) else null
                }
                return key?.takeIf { it.rawValue == raw }
            }

            private fun hexInfoHash(raw: String): String? {
                val value = raw.trim().lowercase()
                if (value.length == 40 && value.all(::isHex)) return value
                if (value.length != 32) return null
                val bytes = ArrayList<Int>(20)
                var buffer = 0
                var bits = 0
                for (character in value) {
                    val digit = BASE32_ALPHABET.indexOf(character)
                    if (digit < 0) return null
                    buffer = (buffer shl 5) or digit
                    bits += 5
                    if (bits >= 8) {
                        bits -= 8
                        bytes += (buffer shr bits) and 0xFF
                    }
                    buffer = buffer and ((1 shl bits) - 1)
                }
                return bytes.joinToString("") { "%02x".format(it) }
            }
        }
    }

    /** What a player reports after it opened a file, before it is normalised. */
    data class Reading(
        val audio: List<Audio> = emptyList(),
        /** Each subtitle track's language tag, in the file's order. */
        val subtitleLanguages: List<String?> = emptyList(),
        val dolbyVisionProfile: Int? = null,
    ) {
        /** One audio track; [language] is the tag as the player gives it (`eng`, `en-US`, `und`). */
        data class Audio(val language: String?, val channels: Int?, val immersive: Immersive?)
    }

    /** The audio languages, each once, in track order. */
    val audioLanguages: List<String> get() = audio.mapNotNull { it.language }.distinct()

    /** The most channels any audio track carries. */
    val maxChannels: Int? get() = audio.mapNotNull { it.channels }.maxOrNull()
    val hasAtmos: Boolean get() = audio.any { it.immersive == Immersive.ATMOS }
    val hasDtsX: Boolean get() = audio.any { it.immersive == Immersive.DTS_X }

    /**
     * This file's facts with a newer reading of the same file: every track either saw, the newer Dolby Vision
     * profile when it named one, and the newer time.
     */
    fun mergedWith(newer: VerifiedTrackFacts): VerifiedTrackFacts = VerifiedTrackFacts(
        audio = audio + newer.audio,
        subtitleLanguages = subtitleLanguages + newer.subtitleLanguages,
        dolbyVisionProfile = newer.dolbyVisionProfile ?: dolbyVisionProfile,
        verifiedAt = newer.verifiedAt,
    ).sanitised() ?: newer

    /** Normalised, folded and capped; null when nothing usable is left or the time is not a time. */
    fun sanitised(): VerifiedTrackFacts? {
        if (!verifiedAt.isFinite()) return null
        val tracks = audio.map {
            Audio(canonicalLanguage(it.language), it.channels?.takeIf { count -> count in CHANNEL_RANGE }, it.immersive)
        }.filterNot { it.isEmpty }
        val facts = VerifiedTrackFacts(
            audio = folded(tracks).take(MAX_AUDIO_TRACKS),
            subtitleLanguages = subtitleLanguages.mapNotNull(::canonicalLanguage).distinct().take(MAX_SUBTITLE_LANGUAGES),
            dolbyVisionProfile = dolbyVisionProfile?.takeIf { it in DOLBY_VISION_PROFILE_RANGE },
            verifiedAt = verifiedAt,
        )
        val isEmpty = facts.audio.isEmpty() && facts.subtitleLanguages.isEmpty() && facts.dolbyVisionProfile == null
        return if (isEmpty) null else facts
    }

    companion object {
        const val MAX_AUDIO_TRACKS = 12
        const val MAX_SUBTITLE_LANGUAGES = 24
        private val CHANNEL_RANGE = 1..32
        private val DOLBY_VISION_PROFILE_RANGE = 1..99
        private const val MAX_LAYOUT_DIGITS = 2
        private val unknownLanguages = setOf("", "und", "unknown", "mul", "zxx")
        private val channelUnits = setOf("ch", "channel", "channels")
        private val atmosMarks = listOf("atmos", "joc", "ec+3")
        private val dtsXMarks = listOf("dts:x", "dts-x", "dtsx", "dts.uhd")
        private val dolbyVisionCodecs = setOf("dvhe", "dvh1", "dvav", "dva1", "dav1")

        /** The facts in one reading, null when it holds nothing usable. */
        fun fromReading(reading: Reading, at: Double): VerifiedTrackFacts? = VerifiedTrackFacts(
            audio = reading.audio.map { Audio(it.language, it.channels, it.immersive) },
            subtitleLanguages = reading.subtitleLanguages.filterNotNull(),
            dolbyVisionProfile = reading.dolbyVisionProfile,
            verifiedAt = at,
        ).sanitised()

        /**
         * Canonical base language, the form the audio-language filter compares with; null for an empty or
         * undetermined tag, and for anything whose base is not a two or three letter code. A full name such as
         * `german` is refused rather than cut down to its first letters, which would record a wrong language.
         */
        fun canonicalLanguage(raw: String?): String? {
            val trimmed = raw?.trim()?.lowercase() ?: return null
            val base = trimmed.split('-', '_').first()
            if (base in unknownLanguages || !isLanguageCode(base)) return null
            val code = TrackSelector.canonical(base)
            if (code in unknownLanguages || !isLanguageCode(code)) return null
            return code
        }

        /** Two or three ASCII lower case letters. */
        private fun isLanguageCode(text: String): Boolean = text.length in 2..3 && text.all { it in 'a'..'z' }

        /** A channel layout as a decoder names it (`5.1(side)`, `7.1`, `5.1.4`, `stereo`, `6ch`) as a count. */
        fun channelsFromLayout(layout: String): Int? {
            val text = layout.trim().lowercase()
            val count = when (text) {
                "mono" -> 1
                "stereo" -> 2
                else -> {
                    val head = text.substringBefore('(').trim()
                    val parts = head.split('.')
                    if (parts.size in 2..3 && parts.all { it.length in 1..MAX_LAYOUT_DIGITS && it.all(::isDigit) }) {
                        parts.sumOf { it.toInt() }
                    } else {
                        val digits = head.takeWhile(::isDigit)
                        val unit = head.drop(digits.length).trim()
                        if (digits.length in 1..MAX_LAYOUT_DIGITS && unit in channelUnits) digits.toInt() else null
                    }
                }
            }
            return count?.takeIf { it in CHANNEL_RANGE }
        }

        /**
         * Atmos or DTS:X from what the decoder names: codec, codec profile, MIME type. Pass those, never a track's
         * free-text title, which is the release's claim.
         */
        fun immersiveFromDescriptors(descriptors: List<String>): Immersive? {
            val text = descriptors.joinToString(" ").lowercase()
            return when {
                atmosMarks.any { it in text } -> Immersive.ATMOS
                dtsXMarks.any { it in text } -> Immersive.DTS_X
                else -> null
            }
        }

        /** The Dolby Vision profile in a codec string (`dvhe.08.06` is profile 8), null when it names none. */
        fun dolbyVisionProfileFromCodec(codec: String): Int? {
            val parts = codec.trim().lowercase().split('.')
            if (parts.size < 2 || parts[0] !in dolbyVisionCodecs) return null
            val profile = parts[1]
            if (profile.length !in 1..2 || !profile.all(::isDigit)) return null
            return profile.toInt().takeIf { it in DOLBY_VISION_PROFILE_RANGE }
        }

        /**
         * Each track that folds into a fuller one is replaced, in place, by the first fullest track it folds into;
         * then each track is kept once.
         */
        private fun folded(tracks: List<Audio>): List<Audio> {
            val fullest = tracks.filter { track -> tracks.none { track.foldsInto(it) } }
            val out = LinkedHashSet<Audio>()
            for (track in tracks) out += fullest.firstOrNull { track == it || track.foldsInto(it) } ?: track
            return out.toList()
        }

        /** One saved entry in the shared short shape (`a`, `s`, `dv`, `t`; tracks `l`, `c`, `i`). */
        internal fun encode(facts: VerifiedTrackFacts): JSONObject = JSONObject().apply {
            put("a", JSONArray().apply {
                facts.audio.forEach { track ->
                    put(JSONObject().apply {
                        track.language?.let { put("l", it) }
                        track.channels?.let { put("c", it) }
                        track.immersive?.let { put("i", it.wire) }
                    })
                }
            })
            put("s", JSONArray(facts.subtitleLanguages))
            facts.dolbyVisionProfile?.let { put("dv", it) }
            put("t", facts.verifiedAt)
        }

        /**
         * A saved entry: the track lists must be lists and the time must be there; single values that cannot be
         * read are left out. Null when the entry cannot be read; the caller sanitises what it gets.
         */
        internal fun decode(value: Any?): VerifiedTrackFacts? {
            val entry = value as? JSONObject ?: return null
            val time = (entry.opt("t") as? Number)?.toDouble() ?: return null
            val audio = when (val tracks = entry.opt("a")) {
                null -> emptyList()
                is JSONArray -> (0 until tracks.length()).map { index ->
                    val track = tracks.opt(index) as? JSONObject ?: return null
                    Audio(
                        language = track.opt("l") as? String,
                        channels = wholeNumber(track.opt("c")),
                        immersive = (track.opt("i") as? String)?.let { wire -> Immersive.entries.firstOrNull { it.wire == wire } },
                    )
                }
                else -> return null
            }
            val subtitles = when (val languages = entry.opt("s")) {
                null -> emptyList()
                is JSONArray -> (0 until languages.length()).map { languages.opt(it) as? String ?: return null }
                else -> return null
            }
            return VerifiedTrackFacts(audio, subtitles, wholeNumber(entry.opt("dv")), time)
        }

        private fun wholeNumber(value: Any?): Int? = when (value) {
            is Int -> value
            is Long -> value.takeIf { it in Int.MIN_VALUE..Int.MAX_VALUE }?.toInt()
            else -> null
        }
    }
}

private fun isDigit(character: Char): Boolean = character in '0'..'9'

private fun isHex(character: Char): Boolean = character in '0'..'9' || character in 'a'..'f'

/**
 * This device's verified track facts, one entry per exact file, kept in a preferences file of its own
 * ([PREFERENCES_FILE]) that backup and device transfer leave out, and never synced. Apple
 * `VerifiedTrackFactsStore`.
 *
 * Bounded: at most [CAPACITY] files, the least recently played first out. A file is played again when a player
 * opens it again and records its reading, which also refreshes its place. Reading facts never writes, except
 * once at an owner's first use described below.
 *
 * The app's shared store belongs to a confirmed viewer. A digest covers account, active profile and
 * account slot. Unconfirmed viewers cannot open it. Opening another viewer clears the earlier facts.
 *
 * Thread-safe: every read and change takes one lock, and a change saves under it, so the saved value is always
 * the newest one. Preferences apply their writes in memory at once and to disk later, so a save never waits for
 * the disk.
 */
class VerifiedTrackFactsStore internal constructor(
    private val storage: Storage,
    capacity: Int = CAPACITY,
    /** Who reads and writes: the device owner the session manager confirmed, null while there is none. */
    private val owner: () -> String? = { LastStreamStore.confirmedOwner() },
) {
    /** Where the one saved value lives. */
    interface Storage {
        fun read(): String?

        /** Saves [value]; null removes the saved value. */
        fun write(value: String?)
    }

    /** An immutable view for reading many rows at once. */
    data class Snapshot(val files: Map<String, VerifiedTrackFacts>, val revision: Long) {
        val keys: Set<String> get() = files.keys
        val size: Int get() = files.size

        fun facts(key: VerifiedTrackFacts.FileKey): VerifiedTrackFacts? = files[key.rawValue]

        companion object {
            val EMPTY = Snapshot(emptyMap(), 0)
        }
    }

    private class PreferencesStorage(private val preferences: SharedPreferences) : Storage {
        override fun read(): String? = preferences.getString(STORE_KEY, null)

        override fun write(value: String?) {
            val edit = preferences.edit()
            if (value == null) edit.remove(STORE_KEY) else edit.putString(STORE_KEY, value)
            edit.apply()
        }
    }

    private val capacity = capacity.coerceAtLeast(1)
    private val lock = Any()

    /** The owner tag [files] belong to; null until the first use under a confirmed owner. */
    private var loadedOwner: String? = null
    private var files: Map<String, VerifiedTrackFacts> = emptyMap()
    private var revision = 0L
    private val updates = MutableStateFlow(0L)
    internal val changes = updates.asStateFlow()

    /** The confirmed owner's facts; empty while no owner is confirmed. */
    fun snapshot(expectedOwner: String? = null): Snapshot {
        return synchronized(lock) {
            val tag = confirmedOwnerTag(expectedOwner) ?: return@synchronized Snapshot.EMPTY
            admit(tag)
            Snapshot(files, revision)
        }
    }

    /** What a player verified inside [key]'s file, null when nothing is known or no owner is confirmed. */
    fun facts(key: VerifiedTrackFacts.FileKey): VerifiedTrackFacts? = snapshot().facts(key)

    /**
     * A player opened the file and read its tracks. Merged with what this device already knew about the same
     * file; a reading with nothing usable changes nothing, and nothing is recorded while no owner is confirmed.
     * Returns whether anything was recorded.
     */
    fun record(
        reading: VerifiedTrackFacts.Reading,
        key: VerifiedTrackFacts.FileKey,
        at: Double = System.currentTimeMillis() / MILLIS_PER_SECOND,
        expectedOwner: String? = null,
    ): Boolean {
        val fresh = VerifiedTrackFacts.fromReading(reading, at) ?: return false
        synchronized(lock) {
            val tag = confirmedOwnerTag(expectedOwner) ?: return false
            admit(tag)
            val merged = files[key.rawValue]?.mergedWith(fresh) ?: fresh
            files = trimmed(files + (key.rawValue to merged), capacity)
            revision += 1
            storage.write(encode(files, tag))
            updates.value = revision
        }
        return true
    }

    /** Every file's facts go, saved and in memory. */
    fun forgetAll() {
        synchronized(lock) {
            files = emptyMap()
            revision += 1
            storage.write(null)
            updates.value = revision
        }
    }

    private fun confirmedOwnerTag(expected: String?): String? =
        owner()?.takeIf { it.isNotBlank() && (expected == null || it == expected) }?.let(::ownerTag)

    /**
     * Under [lock]: makes [files] the facts [tag] saved. A saved value another owner left, or one that names no
     * owner or cannot be read, is cleared before this owner's first use. Losing facts costs one more play, never
     * playback.
     */
    private fun admit(tag: String) {
        if (loadedOwner == tag) return
        val raw = runCatching { storage.read() }.getOrNull()
        val saved = raw?.let { runCatching { JSONObject(it) }.getOrNull() }
        if (saved != null && saved.opt(OWNER_FIELD) == tag) {
            files = decodeFiles(saved.optJSONObject(FILES_FIELD), capacity)
        } else {
            files = emptyMap()
            if (raw != null) storage.write(null)
        }
        loadedOwner = tag
        revision += 1
    }

    companion object {
        /** The preferences file the facts live in, left out of backup and device transfer. */
        const val PREFERENCES_FILE = "vortx_verified_track_facts"
        const val STORE_KEY = "vortx.verifiedTrackFacts.v1"

        /** Files kept. A typical entry is about 120 bytes, so a full store stays well under 64 KB. */
        const val CAPACITY = 300
        private const val OWNER_FIELD = "owner"
        private const val FILES_FIELD = "files"
        private const val OWNER_TAG_CHARS = 16
        private const val MILLIS_PER_SECOND = 1000.0

        @Volatile private var instance: VerifiedTrackFactsStore? = null

        /** The app's one store. */
        fun shared(context: Context): VerifiedTrackFactsStore = instance ?: synchronized(this) {
            val app = context.applicationContext
            instance ?: VerifiedTrackFactsStore(
                PreferencesStorage(
                    app.getSharedPreferences(PREFERENCES_FILE, Context.MODE_PRIVATE),
                ),
                owner = { TrackViewer.current(app as? com.vortx.android.VortXApplication)?.scope },
            ).also { instance = it }
        }

        /** The owner a saved value names: a digest of the owner, so no account id is ever stored. */
        internal fun ownerTag(owner: String): String =
            MessageDigest.getInstance("SHA-256").digest("verified-track-facts-owner|$owner".toByteArray())
                .joinToString("") { "%02x".format(it) }.take(OWNER_TAG_CHARS)

        /**
         * Keeps the [capacity] most recently played files; equal times keep the lower key, so every platform
         * evicts the same file.
         */
        private fun trimmed(files: Map<String, VerifiedTrackFacts>, capacity: Int): Map<String, VerifiedTrackFacts> {
            if (files.size <= capacity) return files
            return files.entries
                .sortedWith(compareByDescending<Map.Entry<String, VerifiedTrackFacts>> { it.value.verifiedAt }.thenBy { it.key })
                .take(capacity)
                .associate { it.key to it.value }
        }

        private fun encode(files: Map<String, VerifiedTrackFacts>, tag: String): String? {
            if (files.isEmpty()) return null
            val entries = JSONObject()
            files.forEach { (key, facts) -> entries.put(key, VerifiedTrackFacts.encode(facts)) }
            return JSONObject().put(OWNER_FIELD, tag).put(FILES_FIELD, entries).toString()
        }

        /**
         * Reads the saved files entry by entry: an entry this build cannot read, or one under a key it would not
         * write, is dropped and the rest is kept.
         */
        private fun decodeFiles(saved: JSONObject?, capacity: Int): Map<String, VerifiedTrackFacts> {
            if (saved == null) return emptyMap()
            val out = HashMap<String, VerifiedTrackFacts>()
            for (raw in saved.keys()) {
                val key = VerifiedTrackFacts.FileKey.saved(raw) ?: continue
                val facts = VerifiedTrackFacts.decode(saved.opt(raw))?.sanitised() ?: continue
                out[key.rawValue] = facts
            }
            return trimmed(out, capacity)
        }
    }
}
