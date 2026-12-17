package com.vortx.android.profile

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.debrid.DebridCoordinator
import com.vortx.android.debrid.DebridService
import com.vortx.android.model.MediaRef
import com.vortx.android.model.MediaType
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import org.json.JSONObject

/**
 * Per-profile last played source, ported for audit R01 so a process restart does not erase direct resume.
 *
 * The record holds a resolved address and debrid identifiers obtained with one account's own keys, and the
 * owner profile id is the same fixed value in every account. So each record names the owner that saved it
 * (the account id, or [SIGNED_OUT_OWNER] when no account is signed in) and only that owner reads it back.
 * Until the session manager confirms who owns the device, and while it cannot read the saved session,
 * nothing is read or written. A record saved before owners were recorded names nobody, so nobody can tell
 * whose keys it was obtained with: no owner reads it, and the first time the store sees it with an owner
 * confirmed, it is deleted.
 * Nothing is erased at sign-out or sign-in: the settings file refuses edits while an account Restore holds
 * it, and a record that cannot be read is replaced by the next owner's first playback.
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
    )

    fun load(): Record? {
        val owner = owner() ?: return null
        val raw = prefs.getString(key(), null) ?: return null
        val json = runCatching { JSONObject(raw) }.getOrNull() ?: return null
        when (json.optStringOrNull(OWNER_FIELD)) {
            owner -> Unit
            // Saved before owners were recorded: nobody can tell whose it is, so it goes unread.
            null -> {
                prefs.edit().remove(key()).apply()
                return null
            }
            // Saved by another owner: not this owner's to read or extend.
            else -> return null
        }
        return decode(json)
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
        if (progressOwner.isBlank()) return
        val receipt = PositionReceipt(owner() ?: return, activeProfileId(), progressOwner)
        latestPosition = null
        // A server lease is deliberately process-local. Continuing this title needs a fresh
        // authorised lookup. Never let subsequent progress rewrite a prior source for this title.
        if (source.isMediaServer || playable.playbackLease is com.vortx.android.mediaserver.MediaServerPlayback) {
            if (load()?.mediaId == mediaId) prefs.edit().remove(key()).apply()
            return
        }
        write(
            Record(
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
            ),
        )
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

    private fun encode(record: Record) = JSONObject().apply {
        put("mediaId", record.mediaId)
        put("mediaType", record.mediaType.id)
        put("title", record.title)
        put("url", record.url)
        put("positionMs", record.positionMs)
        put("timestampMs", record.timestampMs)
        record.linkSavedAtMs?.let { put("linkSavedAtMs", it) }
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
            record.source.nzbUrl?.let { put("nzbUrl", it) }
            record.source.usenetKnownHash?.let { put("usenetKnownHash", it) }
            record.source.fileMustInclude?.let { put("fileMustInclude", it) }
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
            url = json.getString("url"),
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
        )
    }.getOrNull()

    private fun JSONObject.optStringOrNull(name: String): String? =
        if (has(name) && !isNull(name)) optString(name).takeIf { it.isNotEmpty() } else null

    private fun JSONObject.optIntOrNull(name: String): Int? = if (has(name) && !isNull(name)) optInt(name) else null
    private fun JSONObject.optLongOrNull(name: String): Long? = if (has(name) && !isNull(name)) optLong(name) else null

    // An episode and its replacement can share a title, URL and profile, even across detail screens.
    // Only the last player that showed it may update its position. The receipt never goes to disk.
    private class PositionReceipt(val account: String, val profile: String, val mount: String)

    companion object {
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
