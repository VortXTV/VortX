package com.vortx.android.profile

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.debrid.DebridCoordinator
import com.vortx.android.debrid.DebridService
import com.vortx.android.model.MediaRef
import com.vortx.android.model.MediaType
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.party.partyDirectMedia
import java.security.MessageDigest
import org.json.JSONObject

/**
 * One release reference per profile and confirmed account. Only a verified public file can
 * retain its address. Playback always acquires the current row and its current credentials.
 * Until the session owner is known, no record is read, rewritten or deleted.
 */
internal class LastStreamStore(
    context: Context,
    private val activeProfileId: () -> String = { ProfileStore.sharedOrNull()?.activeProfileId ?: UserProfile.OWNER_ID },
) {
    private val prefs = context.applicationContext.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)
    private var lastWriteAtMs = 0L

    data class Record(
        val mediaId: String,
        val mediaType: MediaType,
        val title: String,
        val url: String,
        val positionMs: Long,
        val timestampMs: Long,
        val linkSavedAtMs: Long?,
        val mediaRef: MediaRef?,
        val source: StreamSource,
        val debridService: DebridService?,
        val infoHash: String?,
        val torrentId: Int?,
        val fileId: Int?,
        val fileIdx: Int?,
        val releaseKey: String?,
    ) {
        fun matches(source: StreamSource): Boolean =
            releaseKey != null && releaseKey == releaseKeyFor(source)
    }

    fun load(): Record? {
        val owner = owner() ?: return null
        val storageKey = key()
        val raw = prefs.getString(storageKey, null) ?: return null
        val json = runCatching { JSONObject(raw) }.getOrNull() ?: run {
            // As with an ownerless legacy record, no confirmed viewer can claim unknown bytes.
            if (owner == owner() && storageKey == key() && prefs.getString(storageKey, null) == raw)
                prefs.edit().remove(storageKey).apply()
            return null
        }
        when (json.optStringOrNull(OWNER_FIELD)) {
            owner -> Unit
            // Saved before owners were recorded: nobody can tell whose it is, so it goes unread.
            null -> {
                if (owner == owner() && storageKey == key() && prefs.getString(storageKey, null) == raw)
                    prefs.edit().remove(storageKey).apply()
                return null
            }
            // Saved by another owner: not this owner's to read or extend.
            else -> return null
        }
        val record = decode(json)?.let { reference(it, json.optBoolean("publicFile")) }
        val clean = record?.let { encode(it).put(OWNER_FIELD, owner).toString() }
        // Never migrate another owner's data or overwrite a newer selection.
        if (owner != owner() || storageKey != key() || prefs.getString(storageKey, null) != raw) return null
        if (clean != raw) {
            if (clean == null) prefs.edit().remove(storageKey).apply()
            else prefs.edit().putString(storageKey, clean).apply()
        }
        return record
    }

    fun saveReady(
        mediaId: String,
        mediaType: MediaType,
        playable: Playable,
        source: StreamSource?,
        ref: DebridCoordinator.DebridPlaybackRef?,
        linkSavedAtMs: Long?,
        progressOwner: String,
    ) {
        source ?: return
        if (playable.privateSession != null || progressOwner.isBlank() || playable.isTrailer || playable.isLive) return
        val receipt = PositionReceipt(owner() ?: return, activeProfileId(), progressOwner)
        latestPosition = null
        // A server lease is deliberately process-local. Continuing this title needs a fresh
        // authorised lookup. Never let subsequent progress rewrite a prior source for this title.
        if (source.isMediaServer || source.vortxProvider != null ||
            playable.playbackLease is com.vortx.android.mediaserver.MediaServerPlayback) {
            if (load()?.mediaId == mediaId) prefs.edit().remove(key()).apply()
            return
        }
        val approvedDirect = playable.headers.isEmpty() && !playable.viaStreamingServer &&
            playable.playbackLease == null && !playable.isTorrent && !source.communityJsTransport &&
            source.requestHeaders.isEmpty() && source.notWebReady != true &&
            source.isFeatureCandidate && source.externalUrl == null &&
            source.nzbUrls.isEmpty() && source.usenetServers.isEmpty() && source.ytId == null
        val record = Record(
            mediaId = mediaId,
            mediaType = mediaType,
            title = playable.mediaRef?.title ?: playable.title,
            url = playable.url,
            positionMs = playable.startPositionMs,
            timestampMs = System.currentTimeMillis(),
            linkSavedAtMs = linkSavedAtMs,
            mediaRef = playable.mediaRef,
            source = source,
            debridService = ref?.service,
            infoHash = ref?.infoHash,
            torrentId = ref?.torrentId,
            fileId = ref?.fileId,
            fileIdx = ref?.fileIdx,
            releaseKey = releaseKeyFor(source),
        )
        val saved = reference(record, approvedDirect)
        if (receipt.account != owner() || receipt.profile != activeProfileId()) return
        if (saved == null) {
            prefs.edit().remove(key()).apply()
            return
        }
        write(saved)
        latestPosition = receipt
    }

    fun saveProgress(mediaId: String, progressOwner: String, positionMs: Long, force: Boolean = false) {
        val receipt = latestPosition ?: return
        if (progressOwner != receipt.mount || receipt.account != owner() || receipt.profile != activeProfileId()) return
        val now = System.currentTimeMillis()
        if (!force && now - lastWriteAtMs < WRITE_THROTTLE_MS) return
        val current = load()?.takeIf { it.mediaId == mediaId } ?: return
        if (receipt !== latestPosition) return
        write(current.copy(positionMs = positionMs.coerceAtLeast(0L), timestampMs = now))
    }

    private fun write(record: Record) {
        val owner = owner() ?: return
        prefs.edit().putString(key(), encode(record).put(OWNER_FIELD, owner).toString()).apply()
        lastWriteAtMs = System.currentTimeMillis()
    }

    private fun key(): String = "$KEY_PREFIX${activeProfileId()}"

    private fun reference(record: Record, approvedDirect: Boolean): Record? {
        if (hint(record.mediaId) == null) return null
        val row = record.source
        val direct = record.url.takeIf {
            approvedDirect && it == row.url && record.debridService == null && record.infoHash == null &&
                !row.isTorrent && row.infoHash == null && row.nzbUrl == null && row.partyDirectMedia() &&
                PLAIN_FILE.matches(it.substringAfter("://").substringAfter('/', "")) &&
                !OPAQUE_PATH.containsMatchIn(it.substringAfter("://").substringAfter('/', ""))
        }
        // A source id can itself be a signed URL. The digest is only for matching a single current
        // row, never playback. Do not retain any transient tokens, subtitle requests or server data.
        return record.copy(
            title = hint(record.title).orEmpty(),
            url = direct.orEmpty(),
            linkSavedAtMs = null,
            mediaRef = record.mediaRef?.let { it.copy(imdb = hint(it.imdb), title = hint(it.title)) },
            infoHash = hashHint(record.infoHash),
            source = StreamSource(
                id = record.releaseKey.orEmpty(),
                addon = hint(row.addon).orEmpty(),
                title = hint(row.title).orEmpty(),
                description = hint(row.description),
                quality = hint(row.quality),
                isTorrent = row.isTorrent,
                url = direct,
                infoHash = hashHint(row.infoHash),
                fileIdx = row.fileIdx,
                usenetKnownHash = hashHint(row.usenetKnownHash),
                bingeGroup = hint(row.bingeGroup),
            ),
        )
    }

    private fun encode(record: Record) = JSONObject().apply {
        put("mediaId", record.mediaId)
        put("mediaType", record.mediaType.id)
        put("title", record.title)
        if (record.url.isNotEmpty()) {
            put("publicFile", true)
            put("url", record.url)
        }
        record.releaseKey?.let { put("releaseKey", it) }
        put("positionMs", record.positionMs)
        put("timestampMs", record.timestampMs)
        put("source", JSONObject().apply {
            put("id", record.source.id)
            put("addon", record.source.addon)
            put("title", record.source.title)
            record.source.description?.let { put("description", it) }
            record.source.quality?.let { put("quality", it) }
            put("isTorrent", record.source.isTorrent)
            record.source.url?.let { put("url", it) }
            record.source.infoHash?.let { put("infoHash", it) }
            record.source.fileIdx?.let { put("fileIdx", it) }
            record.source.usenetKnownHash?.let { put("usenetKnownHash", it) }
            record.source.bingeGroup?.let { put("bingeGroup", it) }
        })
        record.mediaRef?.let { media ->
            put("mediaRef", JSONObject().apply {
                put("isSeries", media.isSeries)
                media.imdb?.let { put("imdb", it) }
                media.tmdb?.let { put("tmdb", it) }
                media.season?.let { put("season", it) }
                media.episode?.let { put("episode", it) }
                media.title?.let { put("title", it) }
                media.year?.let { put("year", it) }
            })
        }
        record.debridService?.let { put("debridService", it.id) }
        record.infoHash?.let { put("debridInfoHash", it) }
        record.torrentId?.let { put("torrentId", it) }
        record.fileId?.let { put("fileId", it) }
        record.fileIdx?.let { put("debridFileIdx", it) }
    }

    private fun decode(json: JSONObject): Record? = runCatching {
        val sourceJson = json.getJSONObject("source")
        val mediaJson = json.optJSONObject("mediaRef")
        Record(
            mediaId = json.getString("mediaId"),
            mediaType = MediaType.entries.first { it.id == json.getString("mediaType") },
            title = json.getString("title"),
            url = json.optStringOrNull("url").orEmpty(),
            positionMs = json.optLong("positionMs"),
            timestampMs = json.optLong("timestampMs"),
            linkSavedAtMs = json.optLongOrNull("linkSavedAtMs"),
            mediaRef = mediaJson?.let {
                MediaRef(
                    isSeries = it.optBoolean("isSeries"),
                    imdb = it.optStringOrNull("imdb"),
                    tmdb = it.optIntOrNull("tmdb"),
                    season = it.optIntOrNull("season"),
                    episode = it.optIntOrNull("episode"),
                    title = it.optStringOrNull("title"),
                    year = it.optIntOrNull("year"),
                )
            },
            source = StreamSource(
                id = sourceJson.getString("id"),
                addon = sourceJson.getString("addon"),
                title = sourceJson.getString("title"),
                description = sourceJson.optStringOrNull("description"),
                quality = sourceJson.optStringOrNull("quality"),
                isTorrent = sourceJson.optBoolean("isTorrent"),
                url = sourceJson.optStringOrNull("url"),
                infoHash = sourceJson.optStringOrNull("infoHash"),
                fileIdx = sourceJson.optIntOrNull("fileIdx"),
                nzbUrl = sourceJson.optStringOrNull("nzbUrl"),
                usenetKnownHash = sourceJson.optStringOrNull("usenetKnownHash"),
                fileMustInclude = sourceJson.optStringOrNull("fileMustInclude"),
                bingeGroup = sourceJson.optStringOrNull("bingeGroup"),
            ),
            debridService = json.optStringOrNull("debridService")?.let { id ->
                DebridService.entries.firstOrNull { it.id == id }
            },
            infoHash = json.optStringOrNull("debridInfoHash"),
            torrentId = json.optIntOrNull("torrentId"),
            fileId = json.optIntOrNull("fileId"),
            fileIdx = json.optIntOrNull("debridFileIdx"),
            releaseKey = json.optStringOrNull("releaseKey")?.takeIf { RELEASE_KEY.matches(it) },
        ).let { saved ->
            if (saved.releaseKey == null && !json.has("releaseKey")) saved.copy(releaseKey = releaseKeyFor(saved.source))
            else saved
        }
    }.getOrNull()

    private fun JSONObject.optStringOrNull(name: String): String? =
        if (has(name) && !isNull(name)) optString(name).takeIf { it.isNotEmpty() } else null

    private fun JSONObject.optIntOrNull(name: String): Int? = if (has(name) && !isNull(name)) optInt(name) else null
    private fun JSONObject.optLongOrNull(name: String): Long? = if (has(name) && !isNull(name)) optLong(name) else null

    // An episode and its replacement can share a title, URL and profile, even across detail screens.
    // Only the last player that showed it may update its position. The receipt never goes to disk.
    private class PositionReceipt(val account: String, val profile: String, val mount: String)

    companion object {
        private val PLAIN_FILE = Regex("""(?i)(?:videos?/|media/|movies?/|public/)?[a-z0-9][a-z0-9_.-]{0,95}\.(mp4|m4v|mov|mkv|webm)""")
        private val OPAQUE_PATH = Regex("""(?i)token|sign(?:ed|ature)|secret|credential|[a-z0-9]{24,}""")
        private val REQUEST = Regex("""(?i)://|%3a%2f|(?:bearer|basic)\s+|(?:token|auth(?:orization)?|key|cookie|signature|password|credential)\s*[:=]""")
        private val HASH = Regex("""(?i)[a-f0-9]{32}|[a-f0-9]{40}|[a-f0-9]{64}""")
        private val RELEASE_KEY = Regex("[a-f0-9]{64}")

        private fun hint(raw: String?) = raw?.takeIf { it.length <= 2048 && !REQUEST.containsMatchIn(it) }
        private fun hashHint(raw: String?) = raw?.takeIf { HASH.matches(it) }

        // Detail's cache badge changes the ranking cache key, never the underlying file identity.
        internal const val CACHED_ID_SUFFIX = "\u0000cached"

        /** Match the same physical evidence as the prepared-episode path, under the current installation. */
        private fun releaseKeyFor(row: StreamSource): String? {
            if (row.isMediaServer || row.vortxProvider != null || !row.isFeatureCandidate ||
                row.url?.startsWith("file:", ignoreCase = true) == true ||
                row.url.isNullOrBlank() && row.infoHash.isNullOrBlank() && row.nzbUrl.isNullOrBlank()) return null
            val id = if (row.infoHash != null) row.id.removeSuffix(CACHED_ID_SUFFIX) else row.id
            val evidence = listOf(id, row.addon, row.url, row.infoHash, row.fileIdx?.toString(), row.nzbUrl,
                row.usenetKnownHash, row.fileMustInclude, row.isTorrent.toString())
            val framed = evidence.joinToString("") { value -> value?.let { "${it.length}:$it" } ?: "-:" }
            return MessageDigest.getInstance("SHA-256").digest(framed.toByteArray(Charsets.UTF_8)).toHexString()
        }

        @Volatile private var latestPosition: PositionReceipt? = null

        private const val KEY_PREFIX = "stremiox.profiles.lastStream."
        private const val WRITE_THROTTLE_MS = 15_000L

        private const val OWNER_FIELD = "owner"
        private const val SIGNED_OUT_OWNER = "signed-out"

        /** The confirmed owner, or null before the session manager confirms one and while it cannot tell. */
        @Volatile private var activeOwner: String? = null

        /**
         * VortXSyncManager is the sole source of account ownership, as for the other account stores. A null
         * account is the signed-out device only when [confirmed]: the saved session was read and holds none.
         */
        fun activateAccount(accountId: String?, confirmed: Boolean = true) {
            val owner = if (confirmed) accountId?.takeIf { it.isNotBlank() } ?: SIGNED_OUT_OWNER else null
            if (owner != activeOwner) latestPosition = null
            activeOwner = owner
        }

        /** The saved session cannot be read: nobody's record is read or written until an owner is confirmed. */
        fun ownerUnknown() {
            latestPosition = null
            activeOwner = null
        }

        private fun owner(): String? = activeOwner

        /**
         * The confirmed owner, for the other per-profile device memories kept behind this same fence (the
         * per-series subtitle choices, [com.vortx.android.sources.SeriesSubtitleMemory]): null before the session
         * manager confirms one and while it cannot tell.
         */
        internal fun confirmedOwner(): String? = activeOwner

        /** A new process, as far as ownership goes. */
        internal fun resetOwnerForTest() {
            ownerUnknown()
        }

        /** A removed profile's saved source goes with the profile. */
        fun forget(prefs: SharedPreferences, profileId: String) {
            if (latestPosition?.profile == profileId) latestPosition = null
            prefs.edit().remove("$KEY_PREFIX$profileId").apply()
        }
    }
}
