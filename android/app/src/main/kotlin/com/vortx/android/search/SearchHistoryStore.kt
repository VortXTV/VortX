package com.vortx.android.search

import android.content.Context
import com.vortx.android.VortXApplication
import com.vortx.android.engine.VortxNativeSession
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import java.security.MessageDigest
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.map
import org.json.JSONArray

/** Account generation and revocation fence live work. Only durable account and profile IDs key recents. */
internal data class SearchViewer(
    val profile: String,
    val account: SessionOwnerSnapshot.Account? = null,
    val epoch: PlaybackOwnerToken? = null,
    val kids: Boolean = false,
    val disabled: List<String>? = null,
    val hidden: List<String>? = null,
    val searchRevision: Any? = null,
) {
    fun key(): String {
        val fields = JSONArray(listOf(account?.id, profile)).toString()
        val digest = MessageDigest.getInstance("SHA-256").digest(fields.toByteArray()).joinToString("") { "%02x".format(it) }
        return (if (account == null) "local." else "viewer.") + digest
    }
}

/** Legacy profile-only records have no proof of account ownership. Leave them untouched. */
class SearchHistoryStore internal constructor(
    context: Context,
    private val profiles: StateFlow<UserProfile?>?,
    private val rosters: StateFlow<AdmittedPickerRoster?>?,
    private val admitted: (AdmittedPickerRoster) -> Boolean,
    private val mountChanges: Flow<Unit> = flowOf(Unit),
    private val localBucket: (() -> String)? = null,
) {
    /** Only an explicitly offline caller can choose a local bucket. A missing mount never falls back to it. */
    constructor(context: Context, bucketProvider: (() -> String)? = null) : this(
        context, ProfileStore.sharedOrNull()?.activeProfile, ProfileStore.sharedOrNull()?.pickerRoster,
        admission(context.applicationContext), mountChanges(context.applicationContext), bucketProvider,
    )

    private val prefs = context.applicationContext.getSharedPreferences(PREFS_FILE, Context.MODE_PRIVATE)

    internal fun viewer(): SearchViewer? {
        localBucket?.let { return SearchViewer(it().takeIf(String::isNotBlank) ?: return null) }
        val epoch = PlaybackOwnerEpoch.capture() ?: return null
        val roster = rosters?.value ?: return null
        val profile = profiles?.value ?: return null
        if (roster.needsSelection || roster.activeID != profile.id || roster.account.id.isBlank() ||
            roster.profiles.none { it == profile } || !admitted(roster) ||
            rosters.value !== roster || !PlaybackOwnerEpoch.isCurrent(epoch)) return null
        return SearchViewer(profile.id, roster.account, epoch, profile.isKids,
            profile.disabledAddons, profile.discovery?.hiddenCatalogs,
            (roster.mount as? VortxNativeSession)?.searchChanges?.value)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    internal val viewers = if (profiles != null && rosters != null && localBucket == null) {
        val revisions = rosters.flatMapLatest { roster ->
            (roster?.mount as? VortxNativeSession)?.searchChanges?.map { Unit } ?: flowOf(Unit)
        }
        combine(profiles, revisions, mountChanges) { _, _, _ -> viewer() }.distinctUntilChanged()
    } else flowOf(viewer())

    /** Called after the repository has acquired the actual native session on its IO dispatcher. */
    internal fun admits(expected: SearchViewer?, mount: Any, profile: String): Boolean =
        expected?.account != null && expected.profile.equals(profile, ignoreCase = true) &&
            rosters?.value?.mount === mount && viewer() == expected

    fun load(): List<String> = load(viewer())

    internal fun load(expected: SearchViewer?): List<String> {
        if (expected == null || viewer() != expected) return emptyList()
        val raw = prefs.getString(expected.key(), null) ?: return emptyList()
        val terms = runCatching {
            val array = JSONArray(raw)
            (0 until minOf(array.length(), LIMIT)).map { array.getString(it) }
        }.getOrDefault(emptyList())
        return if (viewer() == expected) terms else emptyList()
    }

    fun add(query: String) = add(query, viewer())

    internal fun add(query: String, expected: SearchViewer?) {
        val trimmed = query.trim()
        if (trimmed.length < 2 || expected == null || viewer() != expected) return
        val updated = listOf(trimmed) + load(expected).filter { !it.equals(trimmed, ignoreCase = true) }
        if (viewer() == expected) prefs.edit().putString(expected.key(), JSONArray(updated.take(LIMIT)).toString()).apply()
    }

    fun clear() = clear(viewer())

    internal fun clear(expected: SearchViewer?) {
        if (expected != null && viewer() == expected) prefs.edit().remove(expected.key()).apply()
    }

    companion object {
        const val PREFS_FILE = "vortx_search_history"
        const val KEY_PREFIX = "stremiox.searchHistory."
        const val DEFAULT_BUCKET = "default"
        const val LIMIT = 5

        // The roster can arrive before the native mount. Observe both without opening secure storage.
        @OptIn(ExperimentalCoroutinesApi::class)
        private fun mountChanges(app: Context): Flow<Unit> {
            if (app !is VortXApplication) return flowOf(Unit)
            return app.accountSyncStartup.flatMapLatest {
                val manager = app.syncManager ?: return@flatMapLatest flowOf(Unit)
                combine(manager.sessionOwnerPresentation, app.nativeStreamingAccounts().changes) { _, _ -> Unit }
            }
        }

        private fun admission(app: Context): (AdmittedPickerRoster) -> Boolean = { roster ->
            val store = ProfileStore.sharedOrNull()
            store != null && !store.needsPicker && store.profiles === roster.profiles &&
                store.activeID == roster.activeID && app is VortXApplication &&
                app.syncManager?.sessionOwnerPresentation?.value == roster.account &&
                app.nativeStreamingAccounts().isPickerMountCurrent(roster.mount, roster.account)
        }
    }
}
