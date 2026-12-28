package com.vortx.android.ui.components

import android.content.BroadcastReceiver
import android.content.ComponentCallbacks2
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.SharedPreferences
import android.content.res.Configuration
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.PowerManager
import android.os.SystemClock
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerEventType
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.VortXApplication
import com.vortx.android.engine.FocusedMovieLookup
import com.vortx.android.engine.MovieFocusMovement
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.engine.canFocusMovie
import com.vortx.android.engine.movieFocusAllowed
import com.vortx.android.engine.settledMovieFocus
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.moat.MoatConsent
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sources.SourcePreferencesStore
import com.vortx.android.sources.SourceSettingsRevision
import com.vortx.android.sources.TrackViewer
import com.vortx.android.ui.viewmodel.HomeViewModel
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

/** Independent of the old media warm switch. This consent file is excluded from both backup paths. */
internal class MovieFocusSetting private constructor(val app: VortXApplication, val viewer: TrackViewer) {
    private val prefs = app.getSharedPreferences("vortx_preview_consent", Context.MODE_PRIVATE)
    private val key = MessageDigest.getInstance("SHA-256").digest("focus-movie-v1|${viewer.scope}".toByteArray())
        .joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }
    val enabled: Boolean get() = runCatching { prefs.getBoolean(key, false) }.getOrDefault(false) &&
        viewer.retainedBy(TrackViewer.current(app))

    fun set(value: Boolean) {
        if (viewer.retainedBy(TrackViewer.current(app))) prefs.edit().putBoolean(key, value).apply()
    }

    fun observe(change: () -> Unit): AutoCloseable {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, changed ->
            if (changed == null || changed == key) change()
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        return AutoCloseable { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }

    companion object {
        fun capture(context: Context): MovieFocusSetting? {
            val app = context.applicationContext as? VortXApplication ?: return null
            return TrackViewer.current(app)?.let { MovieFocusSetting(app, it) }
        }
    }
}

@Composable
internal fun MovieFocusSwitch(content: @Composable (Boolean, (Boolean) -> Unit) -> Unit) {
    val context = LocalContext.current
    val store = ProfileStore.sharedOrNull() ?: return
    val access by store.preparedPlaybackChanges.collectAsStateWithLifecycle()
    val roster by store.pickerRoster.collectAsStateWithLifecycle()
    val setting = remember(context, roster, access) { MovieFocusSetting.capture(context) } ?: return
    var enabled by remember(setting) { mutableStateOf(setting.enabled) }
    DisposableEffect(setting) {
        val listener = setting.observe { enabled = setting.enabled }
        onDispose { listener.close() }
    }
    content(enabled) { setting.set(it) }
}

internal class MovieFocusInterest private constructor(
    val setting: MovieFocusSetting,
    val repo: NativeCatalogRepository,
    val revision: Long,
    private val ownsRows: (String) -> Boolean,
) {
    val movement = MovieFocusMovement()
    val current = permission(setting, revision)

    // A mounted Session may verify an authenticated checkpoint. Never do that during composition.
    suspend fun owner() = withContext(Dispatchers.IO) {
        repo.continueWatchingOwner().takeIf {
            it.profileId == setting.viewer.profileId && ownsRows(it.profileId) && current()
        }
    }

    companion object {
        // The repository may retain this predicate during the route transition. Keep Home's
        // row list and its ViewModel out of the captured permission.
        private fun permission(setting: MovieFocusSetting, revision: Long): () -> Boolean = {
            setting.enabled && SourceSettingsRevision.revision.value == revision && !MediaServerRepository.hasServers
        }

        fun capture(context: Context, ownsRows: (String) -> Boolean = { true }): MovieFocusInterest? {
            val setting = MovieFocusSetting.capture(context)?.takeIf { it.enabled } ?: return null
            val repo = setting.app.catalogRepository as? NativeCatalogRepository ?: return null
            return MovieFocusInterest(setting, repo, SourceSettingsRevision.observe(setting.app).value, ownsRows)
                .takeIf { it.current() }
        }
    }
}

private val LocalMovieFocus = compositionLocalOf<MovieFocusInterest?> { null }

@Composable
internal fun MovieFocusHome(viewModel: HomeViewModel, rows: List<Catalog>, modifier: Modifier,
                            usesQuickView: Boolean = false, content: @Composable (Modifier) -> Unit) {
    val context = LocalContext.current
    val generation by viewModel.contentOwnerGeneration.collectAsStateWithLifecycle()
    val revision by SourceSettingsRevision.revision.collectAsStateWithLifecycle()
    val lifecycle by LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    val active = lifecycle == Lifecycle.State.RESUMED && LocalWindowInfo.current.isWindowFocused
    // On touch, a card configured to open Quick view has one dwell in that dialog.
    val interest = remember(context, generation, revision, rows, active, usesQuickView) {
        if (!active || usesQuickView) null
        else MovieFocusInterest.capture(context) { viewModel.ownsAmbientRows(rows, it) }
    }
    val navigation = if (interest == null) modifier else modifier.onPreviewKeyEvent { event ->
        if (event.type == KeyEventType.KeyDown && event.key in listOf(Key.DirectionLeft, Key.DirectionRight,
                Key.DirectionUp, Key.DirectionDown, Key.Tab)) interest.movement.direction(SystemClock.uptimeMillis())
        false
    }
    CompositionLocalProvider(LocalMovieFocus provides interest) { content(navigation) }
}

/** Android's Data Saver source preset has no persisted preset name, only its limits. */
private fun VortXApplication.allowsMovieFocus(): Boolean = runCatching {
    val network = getSystemService(ConnectivityManager::class.java) ?: return false
    val power = getSystemService(PowerManager::class.java) ?: return false
    val current = network.activeNetwork ?: return false
    val caps = network.getNetworkCapabilities(current) ?: return false
    val preferences = SourcePreferencesStore(this)
    val saving = networkUse.state.value.saving || network.restrictBackgroundStatus != ConnectivityManager.RESTRICT_BACKGROUND_STATUS_DISABLED ||
        preferences.instantOnly && preferences.maxResolution in 1..1080 && preferences.maxFileSizeGB in 0.01..4.0
    movieFocusAllowed(enabled = true, foreground = network.activeNetwork == current,
        interactive = power.isInteractive, powerSaver = power.isPowerSaveMode, dataSaver = saving,
        unmetered = !network.isActiveNetworkMetered && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED),
        localNetwork = caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET),
        cellular = caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR),
        validated = caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED))
}.getOrDefault(false)

internal class MovieFocusTile {
    var lookup: FocusedMovieLookup? = null
    var modifier: Modifier = Modifier
    fun open() { lookup?.open() }
    fun leave(expected: FocusedMovieLookup? = lookup) {
        if (lookup !== expected) return
        lookup?.close()
        lookup = null
    }
}

/** Only a deliberately opened Quick view, a mouse move over a still card, or a remote/key move.
 * Separating the click from disposal lets the initial movie route take the same in-flight work. */
@Composable
internal fun rememberMovieFocus(item: MetaItem, quickView: MovieFocusInterest? = null,
                                inCatalog: Boolean = true): MovieFocusTile? {
    val interest = quickView ?: LocalMovieFocus.current ?: return null
    if (!inCatalog || !item.canFocusMovie()) return null
    val tile = remember(interest, item) { MovieFocusTile() }
    val previewStarted = remember(tile) { AtomicBoolean(false) }
    var directed by remember(tile) { mutableStateOf(false) }
    var hovered by remember(tile) { mutableStateOf(false) }
    var visible by remember(tile) { mutableStateOf(false) }
    val position = remember(tile) { arrayOfNulls<Offset>(1) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val window = LocalWindowInfo.current
    val interested = if (quickView == null) visible && (directed || hovered) else
        window.isWindowFocused && lifecycle.currentStateFlow.collectAsState().value == Lifecycle.State.RESUMED
    if (quickView == null) {
        tile.modifier = remember(tile) {
            Modifier.onGloballyPositioned { coordinates ->
                val bounds = coordinates.boundsInWindow()
                val next = coordinates.positionInWindow()
                if (hovered && position[0] != next) hovered = false
                position[0] = next
                val wasVisible = visible
                visible = bounds.width >= coordinates.size.width * .75f && bounds.height >= coordinates.size.height * .75f &&
                    bounds.width > 0f && bounds.height > 0f
                if (!visible && wasVisible) {
                    directed = false
                    hovered = false
                    tile.leave()
                }
            }.onFocusChanged { state ->
                directed = state.hasFocus && interest.movement.take(SystemClock.uptimeMillis())
                if (!directed && !hovered) tile.leave()
            }.pointerInput(tile) {
                awaitPointerEventScope {
                    while (true) {
                        val event = awaitPointerEvent(PointerEventPass.Initial)
                        if (event.type == PointerEventType.Move && event.changes.any { it.type == PointerType.Mouse && !it.pressed })
                            hovered = true
                        if (event.type == PointerEventType.Exit || event.type == PointerEventType.Scroll) {
                            hovered = false
                            if (!directed) tile.leave()
                        }
                    }
                }
            }
        }
    }
    if (interested) LaunchedEffect(tile) {
        if (quickView != null && !previewStarted.compareAndSet(false, true)) return@LaunchedEffect
        val setting = interest.setting
        val app = setting.app
        fun current() = interest.current() && window.isWindowFocused && lifecycle.currentState == Lifecycle.State.RESUMED &&
            (quickView != null || visible && (directed || hovered))
        if (!settledMovieFocus(::current) || !app.allowsMovieFocus()) return@LaunchedEffect
        val owner = interest.owner() ?: return@LaunchedEffect
        val connection = app.getSystemService(ConnectivityManager::class.java) ?: return@LaunchedEffect
        val network = runCatching { connection.activeNetwork }.getOrNull() ?: return@LaunchedEffect
        val foreground = AtomicBoolean(true)
        val registration = AtomicReference<FocusedMovieLookup?>()
        // Binder callbacks may arrive late. They must never revoke the next dwell on this tile.
        fun revoke() { foreground.set(false); registration.get()?.retire() }
        val observer = object : ConnectivityManager.NetworkCallback() {
            override fun onLost(lost: Network) { if (lost == network) revoke() }
            override fun onCapabilitiesChanged(changed: Network, caps: NetworkCapabilities) {
                if (changed != network || !app.allowsMovieFocus()) revoke()
            }
        }
        val memory = object : ComponentCallbacks2 {
            override fun onConfigurationChanged(newConfig: Configuration) = Unit
            @Deprecated("Legacy memory warning") override fun onLowMemory() = revoke()
            override fun onTrimMemory(level: Int) = revoke()
        }
        val power = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) = revoke()
        }
        val listener = setting.observe { revoke() }
        val saving = launch { app.networkUse.state.first { it.saving }; revoke() }
        try {
            app.registerComponentCallbacks(memory)
            connection.registerDefaultNetworkCallback(observer)
            ContextCompat.registerReceiver(app, power, IntentFilter(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED).apply {
                addAction(Intent.ACTION_SCREEN_OFF)
                addAction(ConnectivityManager.ACTION_RESTRICT_BACKGROUND_CHANGED)
            }, ContextCompat.RECEIVER_NOT_EXPORTED)
            if (!current() || !foreground.get() || !app.allowsMovieFocus()) return@LaunchedEffect
            // A current source-index query needs an entirely fresh metadata leg. In that case
            // prepare just the installed list and pin provenance, without any outgoing request.
            val permission = interest.current
            val lookup = interest.repo.focusMovie(item.id, owner,
                allowDescription = !MoatConsent.contributeAndConsume(app)) { foreground.get() && permission() }
            registration.set(lookup)
            if (!foreground.get()) { lookup.retire(); return@LaunchedEffect }
            tile.lookup = lookup
            val preferences = launch { SourceSettingsRevision.revision.first { it != interest.revision }; revoke() }
            val access = launch { ProfileStore.sharedOrNull()?.preparedPlaybackChanges?.first { it !== setting.viewer.access }; revoke() }
            try { lookup.awaitRetirement() } finally {
                preferences.cancel()
                access.cancel()
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: RuntimeException) {
            // The OS may deny registration or exhaust this UID's callback quota.
            revoke()
        } finally {
            tile.leave(registration.get())
            saving.cancel()
            listener.close()
            app.unregisterComponentCallbacks(memory)
            try { connection.unregisterNetworkCallback(observer) } catch (_: RuntimeException) { }
            try { app.unregisterReceiver(power) } catch (_: IllegalArgumentException) { }
        }
    }
    return tile
}
