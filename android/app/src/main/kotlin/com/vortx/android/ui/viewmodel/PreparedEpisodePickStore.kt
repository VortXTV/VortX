package com.vortx.android.ui.viewmodel

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.diagnostics.DiagnosticRedaction
import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackBehaviorSettings
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.sources.SeriesSourceSticky
import com.vortx.android.sync.VortXSyncManager
import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject

/**
 * The next episode a binge prepared on this device, remembered so Continue Watching's Up next can start that same
 * source (Apple `PreparedEpisodePick`). It names the source by its identity in the add-on's list, never by a
 * resolved link: Up next finds the same row in the episode's fresh list and resolves it then, so nothing here can
 * go stale the way a link does. [watchedClass] and the sticky fields are the binge's choice when it was prepared.
 */
internal data class PreparedEpisodePick(
    val seriesId: String,
    /** The episode that was playing; Up next names it as the finished one. */
    val originVideoId: String,
    val videoId: String,
    val season: Int?,
    val episode: Int?,
    val source: StreamSource,
    /** The source played as a raw torrent through the streaming server. */
    val torrent: Boolean,
    /** Wall clock, so the age survives a restart. */
    val preparedAtMs: Long,
    val stickyAddon: String?,
    val stickyBingeGroup: String?,
    val stickyResolution: Int?,
    val watchedClass: String?,
    val preparedForKids: Boolean,
    /** Bound only at the card tap. The persistence codec deliberately omits it. */
    val access: PreparedEpisodeAccess? = null,
) {
    val supplyingAddon: String get() = source.addon
}

/** A non-secret, process-local witness for one ranking or Up next tap. */
internal data class PreparedEpisodeAccess(
    val owner: PlaybackOwnerToken,
    val profile: Any,
    val kids: Boolean,
    val directOnly: Boolean,
    val sticky: SeriesSourceSticky.Preference?,
) {
    /** Only a watched-class write made by this very resolver may change its own Ready admission. */
    fun accepts(current: PreparedEpisodeAccess?, publishedClass: SeriesSourceSticky.WatchedClass? = null): Boolean =
        if (publishedClass == null) this == current
        else copy(sticky = sticky?.copy(watchedClass = publishedClass)) == current

    companion object {
        fun capture(context: Context, choice: () -> SeriesSourceSticky.Preference?): PreparedEpisodeAccess? {
            val owner = PlaybackOwnerEpoch.capture() ?: return null
            val store = ProfileStore.sharedOrNull() ?: return null
            val profile = store.preparedPlaybackAccess ?: return null
            return runCatching {
                PreparedEpisodeAccess(owner, profile, store.activeIsKids,
                    PlaybackBehaviorSettings.directLinksOnly(context), choice())
            }.getOrNull()?.takeIf {
                store.preparedPlaybackAccess === profile && PlaybackOwnerEpoch.isCurrent(owner)
            }
        }
    }
}

/** Where the picks live: their own preferences file, outside the settings backup and Android's own backup. */
internal interface PreparedEpisodePickPersistence {
    fun read(key: String): String?
    fun write(key: String, value: String)
    fun removeAll()
}

private class SharedPreferencesPickPersistence(private val preferences: SharedPreferences) : PreparedEpisodePickPersistence {
    override fun read(key: String): String? = preferences.getString(key, null)
    override fun write(key: String, value: String) { preferences.edit().putString(key, value).apply() }
    override fun removeAll() { preferences.edit().clear().apply() }
}

/**
 * Per profile, one pick per series, the newest [MAX_SERIES] series kept (Apple `PreparedEpisodePickStore`). The
 * profile id is the same fixed value in every account, so the file also names the account that wrote it (as a
 * digest, so no account id is stored): until the session manager confirms the device's owner nothing is read or
 * written, and another owner's first use clears the file. [PreparedEpisodePickSignOutPurge] also clears it at
 * sign-out. A saved blob that cannot be read is treated as empty.
 */
internal class PreparedEpisodePickStore internal constructor(
    private val persistence: PreparedEpisodePickPersistence,
    private val activeProfileId: () -> String = { ProfileStore.sharedOrNull()?.activeProfileId ?: UserProfile.OWNER_ID },
    private val owner: () -> String? = { LastStreamStore.confirmedOwner() },
) {
    constructor(context: Context) : this(SharedPreferencesPickPersistence(
        context.applicationContext.getSharedPreferences(PREFS_FILE, Context.MODE_PRIVATE)))

    fun pick(seriesId: String): PreparedEpisodePick? = synchronized(LOCK) {
        if (!admitOwner()) return null
        read().firstOrNull { it.seriesId == seriesId }
    }

    fun record(pick: PreparedEpisodePick, isCurrent: () -> Boolean = { true }) = synchronized(LOCK) {
        if (!isCurrent() || !admitOwner()) return@synchronized
        val profileId = profile()
        val kept = (listOf(pick) + read(profileId).filter { it.seriesId != pick.seriesId })
            .sortedByDescending { it.preparedAtMs }
            .take(MAX_SERIES)
        val encoded = encode(kept)
        if (profileId == profile() && isCurrent()) persistence.write(storageKey(profileId), encoded)
    }

    fun forgetAll() = synchronized(LOCK) { persistence.removeAll() }

    private fun profile(): String = activeProfileId().ifBlank { UserProfile.OWNER_ID }

    /** The confirmed owner may use the file; another owner's picks are cleared before its first use. */
    private fun admitOwner(): Boolean {
        val tag = owner()?.takeIf { it.isNotBlank() }?.let(::ownerTag) ?: return false
        if (persistence.read(OWNER_KEY) != tag) {
            persistence.removeAll()
            persistence.write(OWNER_KEY, tag)
        }
        return true
    }

    private fun read(profileId: String = profile()): List<PreparedEpisodePick> =
        persistence.read(storageKey(profileId))?.let { raw -> runCatching { decode(raw) }.getOrNull() }.orEmpty()

    companion object {
        const val PREFS_FILE = "vortx_prepared_episode_picks"
        /** The Apple key, one per profile. */
        const val KEY_PREFIX = "stremiox.preparedEpisodePick."
        const val MAX_SERIES = 40
        private const val OWNER_KEY = "owner"
        private const val OWNER_TAG_CHARS = 16
        private val LOCK = Any()

        fun storageKey(profile: String): String = "$KEY_PREFIX$profile"

        private fun ownerTag(owner: String): String =
            MessageDigest.getInstance("SHA-256").digest("prepared-episode-pick-owner|$owner".toByteArray())
                .joinToString("") { "%02x".format(it) }.take(OWNER_TAG_CHARS)

        private fun encode(picks: List<PreparedEpisodePick>): String = JSONObject()
            .put("picks", JSONArray().apply { picks.forEach { put(encode(it)) } })
            .toString()

        private fun encode(pick: PreparedEpisodePick) = JSONObject().apply {
            put("seriesId", pick.seriesId)
            put("originVideoId", pick.originVideoId)
            put("videoId", pick.videoId)
            pick.season?.let { put("season", it) }
            pick.episode?.let { put("episode", it) }
            put("source", JSONObject().apply {
                val source = pick.source
                put("id", source.id)
                put("addon", source.addon)
                put("title", source.title)
                source.description?.let { put("description", it) }
                source.quality?.let { put("quality", it) }
                put("isTorrent", source.isTorrent)
                source.url?.let { put("url", it) }
                source.infoHash?.let { put("infoHash", it) }
                source.fileIdx?.let { put("fileIdx", it) }
                source.nzbUrl?.let { put("nzbUrl", it) }
                source.usenetKnownHash?.let { put("usenetKnownHash", it) }
                source.fileMustInclude?.let { put("fileMustInclude", it) }
                source.bingeGroup?.let { put("bingeGroup", it) }
            })
            put("torrent", pick.torrent)
            put("preparedAt", pick.preparedAtMs)
            pick.stickyAddon?.let { put("stickyAddon", it) }
            pick.stickyBingeGroup?.let { put("stickyBingeGroup", it) }
            pick.stickyResolution?.let { put("stickyResolution", it) }
            pick.watchedClass?.let { put("watchedClass", it) }
            put("kids", pick.preparedForKids)
        }

        private fun decode(raw: String): List<PreparedEpisodePick> {
            val rows = JSONObject(raw).getJSONArray("picks")
            return (0 until rows.length()).mapNotNull { index ->
                runCatching { decode(rows.getJSONObject(index)) }.getOrNull()
            }
        }

        private fun decode(json: JSONObject): PreparedEpisodePick {
            val source = json.getJSONObject("source")
            return PreparedEpisodePick(
                seriesId = json.getString("seriesId"),
                originVideoId = json.getString("originVideoId"),
                videoId = json.getString("videoId"),
                season = json.optIntOrNull("season"),
                episode = json.optIntOrNull("episode"),
                source = StreamSource(
                    id = source.getString("id"),
                    addon = source.getString("addon"),
                    title = source.getString("title"),
                    description = source.optStringOrNull("description"),
                    quality = source.optStringOrNull("quality"),
                    isTorrent = source.optBoolean("isTorrent"),
                    url = source.optStringOrNull("url"),
                    infoHash = source.optStringOrNull("infoHash"),
                    fileIdx = source.optIntOrNull("fileIdx"),
                    nzbUrl = source.optStringOrNull("nzbUrl"),
                    usenetKnownHash = source.optStringOrNull("usenetKnownHash"),
                    fileMustInclude = source.optStringOrNull("fileMustInclude"),
                    bingeGroup = source.optStringOrNull("bingeGroup"),
                ),
                torrent = json.optBoolean("torrent"),
                preparedAtMs = json.getLong("preparedAt"),
                stickyAddon = json.optStringOrNull("stickyAddon"),
                stickyBingeGroup = json.optStringOrNull("stickyBingeGroup"),
                stickyResolution = json.optIntOrNull("stickyResolution"),
                watchedClass = json.optStringOrNull("watchedClass"),
                preparedForKids = json.optBoolean("kids"),
            )
        }

        private fun JSONObject.optStringOrNull(name: String): String? =
            if (has(name) && !isNull(name)) optString(name).takeIf { it.isNotEmpty() } else null

        private fun JSONObject.optIntOrNull(name: String): Int? = if (has(name) && !isNull(name)) optInt(name) else null
    }
}

/**
 * Forgets every remembered pick when the signed-in account signs out or another account signs in (Apple
 * `DevicePlaybackMemory`). A launch, or a session that cannot be read for a moment, forgets nothing; the store's
 * owner fence covers a sign-out that happened while the app was closed.
 */
internal class PreparedEpisodePickSignOutPurge(private val purge: () -> Unit) {
    private var signedInAccount: String? = null

    fun observe(state: VortXSyncManager.SessionUiState?) {
        when (state) {
            is VortXSyncManager.SessionUiState.SignedIn -> {
                val previous = signedInAccount
                signedInAccount = state.account.id
                if (previous != null && previous != state.account.id) purge()
            }
            VortXSyncManager.SessionUiState.SignedOut -> {
                if (signedInAccount != null) purge()
                signedInAccount = null
            }
            VortXSyncManager.SessionUiState.UnknownOrUnavailable, null -> Unit
        }
    }
}

/**
 * Whether Continue Watching's Up next may start a remembered pick (Apple `PreparedEpisodePick.upNextDecision`):
 * only the pick made while the finished episode played, for the episode after it, whose binge choice (add-on,
 * release, resolution and class) is still the series' choice now, for the same kind of profile. Every other case
 * leaves Detail open on the episode as before, and [Decision.reason] names why in the diagnostics log.
 */
internal object PreparedEpisodePickPolicy {
    /**
     * Up next finds the same row again and resolves it then, so a pick does not age like a link; a week bounds how
     * long a device keeps acting on one (Apple keeps a debrid pick for the same week).
     */
    const val MAX_AGE_MS = 7L * 24L * 60L * 60_000L
    /** A pick dated this far ahead of the clock was made under another clock: not trusted. */
    private const val CLOCK_AHEAD_MS = 5L * 60_000L
    /** How long Up next waits for the prepared row to appear in the episode's fresh list. */
    const val SOURCE_WAIT_MS = 20_000L

    data class Decision(val pick: PreparedEpisodePick?, val reason: String) {
        val start: Boolean get() = pick != null
    }

    fun upNextDecision(
        pick: PreparedEpisodePick?,
        seriesId: String,
        finishedVideoId: String,
        sticky: SeriesSourceSticky.Preference?,
        torrentsDisabled: Boolean,
        kids: Boolean,
        nowMs: Long,
    ): Decision {
        fun refuse(reason: String) = Decision(null, reason)
        if (pick == null) return refuse("noPick")
        if (pick.seriesId != seriesId) return refuse("series")
        if (pick.originVideoId != finishedVideoId || pick.videoId == pick.originVideoId) return refuse("episodeMoved")
        if (!hasListIdentity(pick.source)) return refuse("badSource")
        if (torrentsDisabled && (pick.torrent || pick.source.isTorrent)) return refuse("torrentDisabled")
        if (pick.preparedForKids != kids) return refuse("kidsChanged")
        if (!matchesSticky(pick, sticky)) return refuse("stickyChanged")
        if (nowMs - pick.preparedAtMs > MAX_AGE_MS || pick.preparedAtMs - nowMs > CLOCK_AHEAD_MS) return refuse("stale")
        return Decision(pick, "upNextPrepared")
    }

    /**
     * The prepared row in the episode's fresh list, when it still continues the binge: the same exact row (never a
     * look-alike), at no lower real resolution than the series' choice. A hash prepared through a debrid account
     * may be listed again as that hash: it starts through the binge transport, which refuses a raw swarm.
     */
    fun sourceToStart(groups: List<StreamGroup>, pick: PreparedEpisodePick, sticky: SeriesSourceSticky.Preference?): StreamSource? {
        if (!matchesSticky(pick, sticky)) return null
        val source = matchingRememberedEpisodeSource(groups, pick.source) ?: return null
        return source.takeIf {
            StreamRanking.admitsBingeSource(it, sticky, keepInstantSource = sticky?.keepsInstantSource == true,
                allowDebridResolution = true)
        }
    }

    private fun hasListIdentity(source: StreamSource): Boolean {
        val url = source.url?.trim()?.takeIf { it.isNotEmpty() }
        if (url != null) {
            val scheme = url.substringBefore(':', "").lowercase()
            return scheme == "http" || scheme == "https"
        }
        return !source.infoHash.isNullOrBlank() || !source.nzbUrl.isNullOrBlank()
    }

    private fun matchesSticky(pick: PreparedEpisodePick, sticky: SeriesSourceSticky.Preference?): Boolean {
        if (sticky == null || pick.supplyingAddon.isBlank()) return false
        val sameAddon = pick.stickyAddon?.trim().orEmpty().equals(sticky.addon?.trim().orEmpty(), ignoreCase = true)
        val sameClass = pick.watchedClass == sticky.watchedClass?.storageValue
        val instantBinge = sticky.keepsInstantSource && pick.torrent
        return sameAddon && pick.stickyBingeGroup == sticky.bingeGroup && pick.stickyResolution == sticky.resolution &&
            sameClass && !instantBinge
    }
}

/** The pick Continue Watching's Up next card may start, read where the card is tapped. */
internal object PreparedUpNextStart {
    /** The remembered pick for [item] when it is an Up next card and the pick may start now, or null for Detail. */
    fun pickFor(context: Context, item: MetaItem): PreparedEpisodePick? {
        val preferred = item.preferredEpisode?.takeIf { it.upNext && item.type == MediaType.SERIES } ?: return null
        val finished = preferred.videoIdentity?.takeIf { it.isNotBlank() } ?: return null
        val access = PreparedEpisodeAccess.capture(context) { SeriesSourceSticky(context).preference(item.id) } ?: return null
        val decision = runCatching {
            PreparedEpisodePickPolicy.upNextDecision(
                pick = PreparedEpisodePickStore(context).pick(item.id),
                seriesId = item.id,
                finishedVideoId = finished,
                sticky = access.sticky,
                torrentsDisabled = access.directOnly,
                kids = access.kids,
                nowMs = System.currentTimeMillis(),
            )
        }.getOrElse { PreparedEpisodePickPolicy.Decision(null, "unreadable") }
        DiagnosticsLog.log("binge", "upNext:${decision.reason} series=${DiagnosticRedaction.identityToken(item.id)}")
        return decision.pick?.copy(access = access)
    }
}
