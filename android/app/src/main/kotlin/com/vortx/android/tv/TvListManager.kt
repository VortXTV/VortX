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
    private val _pinned = MutableStateFlow<PublicTVList?>(null)
    val pinned = _pinned.asStateFlow()

    private fun save(next: ListGrant?) {
        if (next == null) {
            file.delete()
        } else {
            val out = file.startWrite()
            try {
                out.write(next.encode().toByteArray())
                file.finishWrite(out)
                check(readBack() == next)
            } catch (error: Exception) {
                file.failWrite(out)
                throw error
            }
        }
        grant = next
        accessStamp = next?.let { ProfileStore.sharedOrNull()?.preparedPlaybackAccess }
        _pinned.value = next?.takeIf { it.ids.isNotEmpty() }?.source
    }

    private fun readBack(): ListGrant? = file.openRead().buffered().use {
        val bytes = ByteArray(1024)
        val count = it.read(bytes)
        if (count <= 0 || it.read() >= 0) null else ListGrant.decode(String(bytes, 0, count, Charsets.UTF_8))
    }

    private fun <T> io(work: () -> T): T? = synchronized(lock) {
        runCatching {
            if (!loaded) {
                if (file.baseFile.exists() || File(file.baseFile.path + ".bak").exists()) {
                    grant = readBack()
                    if (grant?.ids.isNullOrEmpty()) model.remove()
                }
                loaded = true
            }
            work()
        }.getOrNull()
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
            grant?.takeUnless { visible(it.source) }?.let { retire(it.nonce) }
        }
    }

    init {
        prefs.registerOnSharedPreferenceChangeListener(settingsListener)
        ProfileStore.sharedOrNull()?.let { profiles ->
            profiles.addHomeTransitionListener {
                val original = accessStamp
                if (original != null && original !== profiles.preparedPlaybackAccess) grant?.let { retire(it.nonce) }
            }
            scope.launch {
                app.awaitAccountSyncStartup()
                var mounted = false
                profiles.pickerRoster.collect { roster ->
                    if (roster != null || mounted) audit()
                    mounted = roster != null
                }
            }
        }
    }

    private fun retire(nonce: String) {
        scope.launch { io { if (grant?.nonce == nonce) model.remove() } }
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
        if (grant == null) return
        model.audit(capture()?.gate)
        accessStamp = grant?.let { ProfileStore.sharedOrNull()?.preparedPlaybackAccess }
        _pinned.value = grant?.takeIf { it.ids.isNotEmpty() }?.source
    }

    fun audit() { scope.launch { io { auditLocked() } } }

    internal class Access(val gate: LauncherGate, val current: () -> Boolean)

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
        return Access(LauncherGate(mount.identity, ::visible) { write -> mount.admit { current() && write() } }, ::current)
    }

    /** Refresh only the already approved list, using the same successful page visible in Collections. */
    suspend fun browse(state: CollectionsHubBrowseState): Access? = withContext(Dispatchers.IO) {
        val source = PublicTVList.from(state) ?: return@withContext null
        io {
            val access = capture()
            if (grant?.source == source) model.refresh(access?.gate, state)
            access?.takeIf { visible(source) && !source.items(state).isNullOrEmpty() }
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

    fun unpin() { grant?.let { retire(it.nonce) } }

    class Destination(val item: MetaItem, val current: () -> Boolean)

    suspend fun resolve(token: String): Destination? = withContext(Dispatchers.IO) {
        io {
            val saved = grant ?: return@io null
            val access = capture() ?: return@io null
            val item = model.resolve(access.gate, token) ?: return@io null
            Destination(item) { grant == saved && visible(saved.source) && access.current() }
        }
    }
}
