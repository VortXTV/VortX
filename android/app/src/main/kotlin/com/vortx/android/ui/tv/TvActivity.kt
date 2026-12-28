package com.vortx.android.ui.tv

import android.content.Intent
import android.os.Bundle
import android.view.KeyEvent
import android.media.tv.TvContract
import android.view.MotionEvent
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import com.vortx.android.tv.AndroidListProvider
import com.vortx.android.tv.LaunchResult
import androidx.activity.ComponentActivity
import kotlinx.coroutines.flow.MutableSharedFlow
import androidx.activity.compose.setContent
import androidx.compose.runtime.getValue
import androidx.core.splashscreen.SplashScreen.Companion.installSplashScreen
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.player.PlayerPipBridge
import com.vortx.android.trailer.PreviewWake
import com.vortx.android.ui.components.AccountStartupLoading
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.VortXApplication
import com.vortx.android.deeplink.ActivityDeepLinkDelivery
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.tv.TopShelfSettings
import com.vortx.android.tv.WatchNextOwnerStamp
import com.vortx.android.tv.WatchNextPublication
import com.vortx.android.tv.WatchNextPublisher
import com.vortx.android.tv.watchNextPublication
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.onStart
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal val LocalTvListHost = staticCompositionLocalOf<TvActivity?> { null }

/// Android TV (10-foot / D-pad) entry point. This is the activity the `LEANBACK_LAUNCHER` intent lands on
/// (see AndroidManifest.xml), kept DISTINCT from the phone [com.vortx.android.MainActivity] so the two
/// form factors can diverge in layout and focus model while sharing one process and one data path.
///
/// It shares everything below the presentation layer with the phone shell:
///   - the SAME process-wide [com.vortx.android.data.CatalogRepository] / [com.vortx.android.data.AuthRepository]
///     owned by [VortXApplication] (built once per process -- see that class's doc comment for why an
///     Activity-scoped engine instance is unsafe; a second Activity reading the same singleton is exactly
///     the intended path),
///   - the SAME [com.vortx.android.ui.viewmodel.HomeViewModel] / [com.vortx.android.ui.viewmodel.DetailViewModel]
///     (constructed via [com.vortx.android.ui.viewmodel.StremioXViewModelFactory] inside [TvApp]),
///   - the SAME [com.vortx.android.player.PlayerScreen] for playback.
///
/// The active profile (and its Kids content guard) is honored transparently: [VortXApplication.onCreate]
/// stands up `ProfileStore` before any Activity, and the reused ViewModels read the active profile the same
/// way the phone does (the source ranking's `isKids` gate lives inside [DetailViewModel], so it applies on
/// TV with no extra code). Splash + edge-to-edge mirror [com.vortx.android.MainActivity].
class TvActivity : ComponentActivity() {
    internal val previewInput = MutableSharedFlow<Unit>(extraBufferCapacity = 1)

    internal val previewWake = PreviewWake()

    override fun dispatchKeyEvent(event: KeyEvent): Boolean =
        previewWake.consume(event.keyCode, event.downTime, event.action == KeyEvent.ACTION_DOWN) ||
            super.dispatchKeyEvent(event)

    override fun onUserInteraction() {
        super.onUserInteraction()
        previewInput.tryEmit(Unit)
    }

    // The player observes only trigger axes. Keep normal D-pad and stick navigation with Android.
    internal var playerGamepadMotion: ((MotionEvent) -> Unit)? = null

    override fun dispatchGenericMotionEvent(event: MotionEvent): Boolean {
        playerGamepadMotion?.invoke(event)
        return super.dispatchGenericMotionEvent(event)
    }

    private val deepLinks = ActivityDeepLinkDelivery()
    internal var listToken by mutableStateOf<String?>(null)
    private var requestId: Long? = null
    private val requestChannel = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val id = requestId ?: return@registerForActivityResult
        requestId = null
        (application as VortXApplication).tvLists?.finish(id, result.resultCode == RESULT_OK, ::listResult)
    }

    internal fun listResult(result: LaunchResult) {
        if (result is LaunchResult.Ask) {
            val intent = Intent(TvContract.ACTION_REQUEST_CHANNEL_BROWSABLE)
                .putExtra(TvContract.EXTRA_CHANNEL_ID, result.id)
            if (lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && requestId == null) {
                requestId = result.id
                if (runCatching { requestChannel.launch(intent) }.isSuccess) return
                requestId = null
            }
            (application as VortXApplication).tvLists?.finish(result.id, false) { listResult(LaunchResult.Unavailable) }
            return
        }
        if (isDestroyed || isFinishing) return
        val message = when (result) {
            LaunchResult.Pinned -> "List pinned to Android TV"
            LaunchResult.Declined -> "List not pinned"
            else -> "This TV could not pin the list"
        }
        Toast.makeText(this, message, Toast.LENGTH_SHORT).show()
    }

    private fun routePreview(source: Intent?): Boolean {
        val card = AndroidListProvider.token(source) ?: return false
        deepLinks.pendingEvent?.let(deepLinks::acknowledge)
        listToken = card
        source?.data = null
        return true
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // Same cold-start splash contract as MainActivity: install before super.onCreate so the brand
        // gold mark on warm obsidian covers the gap before Compose's first frame (framework-owned on
        // API 31+, compat-drawn on 26-30). No custom exit animation here -- a TV has no touch-dismiss and
        // the default fade is fine at 10 feet.
        installSplashScreen()
        super.onCreate(savedInstanceState)
        deepLinks.restore(savedInstanceState)
        requestId = savedInstanceState?.getLong("vortx.preview.request")?.takeIf { it > 0 }
        listToken = savedInstanceState?.getString("vortx.preview.token")
        if (!routePreview(intent)) deepLinks.route(intent)

        val app = application as VortXApplication
        setContent {
            val startup by app.accountSyncStartup.collectAsStateWithLifecycle()
            if (startup === VortXApplication.AccountSyncStartup.Preparing) {
                AccountStartupLoading()
            } else {
                CompositionLocalProvider(LocalTvListHost provides this) {
                    TvApp(
                        repo = app.catalogRepository,
                        auth = app.authRepository,
                        syncManager = (startup as? VortXApplication.AccountSyncStartup.Ready)?.manager,
                        deepLinkEvent = deepLinks.pendingEvent,
                        onDeepLinkHandled = deepLinks::acknowledge,
                    )
                }
            }
        }

        // Observe the local playback projection without competing for the visible Home catalog load.
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                app.tvLists?.foreground()
                TopShelfSettings.observeShowContinueWatching(applicationContext)
                    .flowOn(Dispatchers.IO)
                    .collectLatest { enabled ->
                        if (!enabled) {
                            app.clearWatchNextIfDisabled()
                            return@collectLatest
                        }
                        app.awaitAccountSyncStartup()
                        val repo = app.catalogRepository
                        var published: Triple<PlaybackOwnerToken, WatchNextOwnerStamp, WatchNextPublication>? = null
                        val updates = repo.ctxUpdates().onStart { emit(Unit) }.flowOn(Dispatchers.IO)
                        updates.combine(app.liveLocks.contentChanges) { _, rules -> rules }.conflate().collect { rules ->
                            val previous = published
                            published = withContext(Dispatchers.IO) {
                                val epoch = PlaybackOwnerEpoch.capture() ?: return@withContext null
                                val mount = app.captureWatchNextMount(epoch) ?: return@withContext null
                                val admit: (() -> Boolean) -> Boolean = { write ->
                                    mount.admit { isActive && app.liveLocks.contentChanges.value === rules && write() }
                                }
                                val stamp = WatchNextPublisher.prepareMountedOwner(applicationContext, mount.identity, admit)
                                    ?: return@withContext null
                                val candidate = watchNextPublication(mount.owner, repo.continueWatchingSnapshot(mount.owner),
                                    (repo as? com.vortx.android.engine.NativeCatalogRepository)?.livePolicy(mount.owner)
                                        ?: app.liveLocks.read(mount.owner.accountSlot).rules)
                                    ?: return@withContext null
                                val projection = Triple(epoch, stamp, candidate)
                                if (projection == previous) return@withContext previous
                                val success = WatchNextPublisher.publish(applicationContext, stamp, candidate.items, admit)
                                projection.takeIf { success }
                            }
                        }
                    }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        listToken = null
        if (!routePreview(intent)) deepLinks.route(intent, forceNewDelivery = true)
        setIntent(intent)
    }

    /// TV shares the phone Activity's pre-S Home-press PiP bridge. The bridge is intentionally a no-op
    /// on API 31+ where params-based auto-enter owns the transition.
    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        PlayerPipBridge.onUserLeaveHint()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        deepLinks.save(outState)
        requestId?.let { outState.putLong("vortx.preview.request", it) }
        listToken?.let { outState.putString("vortx.preview.token", it) }
        super.onSaveInstanceState(outState)
    }

}
