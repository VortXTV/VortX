package com.vortx.android.tv

import android.content.Context
import android.content.SharedPreferences
import android.util.AtomicFile
import com.vortx.android.VortXApplication
import com.vortx.android.config.RemoteConfig
import com.vortx.android.home.COLLECTIONS_HUB_ENABLED_DEFAULT
import com.vortx.android.home.COLLECTIONS_HUB_FEATURE_DEFAULT
import com.vortx.android.home.COLLECTIONS_HUB_FEATURE_KEY
import com.vortx.android.home.CollectionsHubBrowseState
import com.vortx.android.home.CollectionsHubSurface
import com.vortx.android.home.DISCOVER_HIDDEN_CATEGORIES_KEY
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.model.MetaItem
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.sync.VortXSyncManager
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

/** Device-only receipt and cleanup. No network reads or scheduling, and no dependence on Play Next being enabled. */
internal class TvListManager(private val app: VortXApplication, private val scope: CoroutineScope) {
    private val prefs = app.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)
    private val file by lazy { AtomicFile(File(app.noBackupFilesDir, "tv-public-list-v1")) }
    private val provider = AndroidListProvider(app)
    private val lock = Any()
    @Volatile private var grant: ListGrant? = null
    @Volatile private var accessStamp: Any? = null
    private var loaded = false
    private val model = LauncherList(provider, { grant }, ::save)
    @Volatile private var revokedNonce: String? = null
    internal data class Pin(val nonce: String, val source: PublicTVList, val cleanupPending: Boolean)
    private val _pinned = MutableStateFlow<Pin?>(null)
    val pinned = _pinned.asStateFlow()

    private fun hasReceipt() = file.baseFile.exists() || File(file.baseFile.path + ".bak").exists()

    private fun save(next: ListGrant?) {
        if (next == null) {
            file.delete()
            check(!hasReceipt())
        } else {
            // A failed revocation write may never make the previous cards playable again.
            val retire = next.ids.isEmpty()
            if (retire) grant = next
            try {
                val out = file.startWrite()
                try {
                    out.write(next.encode().toByteArray())
                    file.finishWrite(out)
                } catch (error: Exception) {
                    file.failWrite(out)
                    throw error
                }
                check(readBack() == next)
            } catch (error: Exception) {
                if (retire) runCatching { file.delete() }
                throw error
            }
        }
        grant = next
        accessStamp = next?.let { ProfileStore.sharedOrNull()?.preparedPlaybackAccess }
    }

    private fun readBack(): ListGrant? = file.openRead().use { input ->
        if (input.channel.size() !in 1L..1024L) null else ListGrant.decode(String(input.readBytes(), Charsets.UTF_8))
    }

    private fun <T> io(work: () -> T): T? = synchronized(lock) {
        val result = runCatching {
            if (!loaded) {
                grant = if (hasReceipt()) readBack() else null
                if (grant?.ids.isNullOrEmpty()) model.remove()
                loaded = true
            }
            work()
        }.getOrNull()
        // Publish the terminal state only. A failed deletion keeps a retry action in Settings.
        _pinned.value = grant?.takeUnless { model.awaitingApproval }?.let {
            Pin(it.nonce, it.source, it.ids.isEmpty() || revokedNonce == it.nonce)
        }
        result
    }

    private fun visible(source: PublicTVList): Boolean = runCatching {
        val enabled = RemoteConfig.isFeatureOn(COLLECTIONS_HUB_FEATURE_KEY, COLLECTIONS_HUB_FEATURE_DEFAULT) &&
            CollectionsHubSurface.entries.all { prefs.getBoolean(it.visibilityKey, COLLECTIONS_HUB_ENABLED_DEFAULT) }
        source.visible(enabled, prefs.getStringSet(HomeRailPreferences.HIDDEN_KEY, emptySet()).orEmpty(),
            prefs.getStringSet(DISCOVER_HIDDEN_CATEGORIES_KEY, emptySet()).orEmpty())
    }.getOrDefault(false)

    private val settingsListener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == null || key == HomeRailPreferences.HIDDEN_KEY || key == DISCOVER_HIDDEN_CATEGORIES_KEY ||
            CollectionsHubSurface.entries.any { it.visibilityKey == key }) {
            visibilityChanged()
        }
    }

    init {
        prefs.registerOnSharedPreferenceChangeListener(settingsListener)
        val profiles = ProfileStore.sharedOrNull()
        profiles?.addHomeTransitionListener {
            val original = accessStamp
            if (original != null && original !== profiles.preparedPlaybackAccess) grant?.let { retire(it.nonce) }
        }
        scope.launch {
            app.awaitAccountSyncStartup()
            if (app.syncManager == null || profiles == null) {
                io { if (grant != null) model.remove() }
                return@launch
            }
            var mounted = false
            profiles.pickerRoster.collect { roster ->
                if (roster != null || mounted) io { auditLocked() }
                mounted = roster != null
            }
        }
    }

    fun visibilityChanged() {
        grant?.takeUnless { visible(it.source) }?.let { retire(it.nonce) }
    }

    private fun retire(nonce: String) {
        if (grant?.nonce != nonce) return
        revokedNonce = nonce
        scope.launch { io { model.remove(nonce) } }
    }

    /** An unresolved cold mount must not transfer a saved choice to the next signed-in account. */
    fun accountChanged(manager: VortXSyncManager, account: SessionOwnerSnapshot?) {
        scope.launch {
            io {
                val saved = grant ?: return@io
                if (app.syncManager !== manager || manager.sessionOwnerSnapshot() != account) return@io
                if (account !is SessionOwnerSnapshot.Account || !saved.ownsAccount(account.id) || !visible(saved.source)) {
                    model.remove()
                } else if (ProfileStore.sharedOrNull()?.pickerRoster?.value != null) {
                    auditLocked()
                }
            }
        }
    }

    private fun auditLocked() {
        val saved = grant ?: return
        model.audit(if (saved.nonce == revokedNonce) null else capture()?.gate)
        accessStamp = grant?.let { ProfileStore.sharedOrNull()?.preparedPlaybackAccess }
    }

    /** Catch a user hiding the channel in Android TV's launcher while VortX was in the background. */
    fun foreground() {
        scope.launch {
            app.awaitAccountSyncStartup()
            io {
                if (app.syncManager == null || ProfileStore.sharedOrNull()?.pickerRoster?.value != null) auditLocked()
            }
        }
    }

    internal class Access(val gate: LauncherGate, val stamp: Any, val current: () -> Boolean)

    private fun capture(): Access? {
        val epoch = PlaybackOwnerEpoch.capture() ?: return null
        val store = ProfileStore.sharedOrNull() ?: return null
        val stamp = store.preparedPlaybackAccess ?: return null
        val mount = app.captureWatchNextMount(epoch) ?: return null
        fun current(): Boolean {
            val profile = store.active ?: return false
            val roster = store.pickerRoster.value ?: return false
            return roster.activeID == profile.id && roster.profiles === store.profiles &&
                launcherAdult(mount.identity, roster.account.id, profile.id, profile.isKids ||
                    prefs.getBoolean(ProfileStore.ACTIVE_KIDS_KEY, false), profile.hasPin, roster.needsSelection) &&
                epoch.isActive && store.preparedPlaybackAccess === stamp
        }
        if (!current()) return null
        return Access(LauncherGate(mount.identity, ::visible) { write -> mount.admit { current() && write() } },
            epoch to stamp, ::current)
    }

    /** Refresh only the already approved list, using the same successful page visible in Collections. */
    suspend fun browse(state: CollectionsHubBrowseState): Access? {
        val source = PublicTVList.from(state) ?: return null
        val epoch = PlaybackOwnerEpoch.capture() ?: return null
        val stamp = ProfileStore.sharedOrNull()?.preparedPlaybackAccess ?: return null
        val nonce = grant?.nonce
        return withContext(Dispatchers.IO) {
            io {
                val access = capture() ?: return@io null
                if (!isActive || access.stamp != (epoch to stamp) || !access.current()) return@io null
                if (nonce != null && grant?.nonce == nonce && revokedNonce != nonce && grant?.source == source) {
                    model.refresh(access.gate, state)
                }
                access.takeIf { it.current() && visible(source) && !source.items(state).isNullOrEmpty() }
            }
        }
    }

    fun approve(access: Access, page: CollectionsHubBrowseState, result: (LaunchResult) -> Unit) {
        scope.launch {
            val value = io { model.pin(access.gate, page) } ?: LaunchResult.Unavailable
            withContext(Dispatchers.Main) { result(value) }
        }
    }

    fun finish(id: Long, approved: Boolean, result: (LaunchResult) -> Unit) {
        scope.launch {
            val value = io { model.finish(capture()?.gate, id, approved) } ?: LaunchResult.Unavailable
            withContext(Dispatchers.Main) { result(value) }
        }
    }

    fun unpin(displayed: Pin) { retire(displayed.nonce) }

    class Destination(val item: MetaItem, val current: () -> Boolean)

    suspend fun resolve(token: String): Destination? = withContext(Dispatchers.IO) {
        io {
            val saved = grant?.takeUnless { it.nonce == revokedNonce } ?: return@io null
            val access = capture() ?: return@io null
            val item = model.resolve(access.gate, token) ?: return@io null
            Destination(item) { grant == saved && saved.nonce != revokedNonce && visible(saved.source) && access.current() }
        }
    }
}
