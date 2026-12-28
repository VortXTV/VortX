package com.vortx.android.player

import android.os.SystemClock
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.iptv.LiveViewingClock
import com.vortx.android.model.Playable
import com.vortx.android.stats.rememberWatchStatsViewer
import com.vortx.android.ui.components.rememberLiveTVPreferences
import com.vortx.android.ui.prefs.TabBarPrefs
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.takeWhile
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext

internal class LiveViewingPermit(val id: String, val retained: () -> Boolean)

/** There is no timer that can accrue time on its own. A state change from the mounted renderer
 * must confirm movement. Flush completed intervals on a pause or exit, never the unobserved tail. */
internal suspend fun collectLiveViewing(
    states: Flow<PlayerState>, eligible: () -> Boolean, elapsed: () -> Long, utc: () -> Long,
    save: suspend (Map<Long, Long>) -> Boolean,
) {
    val clock = LiveViewingClock()
    suspend fun flush() = clock.pending == 0L || withContext(NonCancellable) { save(clock.drain()) }
    try {
        states.takeWhile { state ->
            val active = eligible()
            clock.tick(elapsed(), utc(), state, active)
            if (!active || state.isPaused || !state.hasPlaybackReceipt() || clock.pending >= 15_000L) flush() else true
        }.collect()
    } finally {
        flush()
    }
}

/** Full-screen Live only. Multiview panes and saved recordings have no route into this effect. */
@Composable
internal fun LiveViewingEffect(
    owner: ContinueWatchingOwner, engine: PlayerEngine, playable: Playable, source: Any,
    current: () -> Boolean, authorize: suspend () -> LiveViewingPermit?,
) {
    if (!owner.usesEngineHistory || playable.privateSession != null || !playable.isLive || playable.isTrailer ||
        playable.playbackContext == null || playable.mountIdentity == null) return
    val viewer = rememberWatchStatsViewer() ?: return
    if (viewer.profile != owner.profileId) return
    val live = rememberLiveTVPreferences(owner)
    val memory by live.state.collectAsStateWithLifecycle()
    val original = remember(source, owner) { memory }
    if (!original.historyEnabled || !live.historyCurrent(original) || !live.layoutCurrent(original, owner)) return
    val app = LocalContext.current.applicationContext
    val tabs = remember(app) { TabBarPrefs(app) }
    val hidden by tabs.state.collectAsStateWithLifecycle()
    val window = LocalWindowInfo.current
    if (hidden.hideLive || !window.isWindowFocused) return
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val latest by rememberUpdatedState(current)
    fun admitted() = viewer.current() && !tabs.state.value.hideLive && live.layoutCurrent(original, owner)
    LaunchedEffect(source, engine, playable.mountIdentity, lifecycle, viewer) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            try {
                val token = withContext(Dispatchers.IO) {
                    live.readViewing(original, owner) { isActive && admitted() }?.token
                } ?: return@repeatOnLifecycle
                val permit = authorize() ?: return@repeatOnLifecycle
                fun retained() = admitted() && permit.retained()
                if (!isActive || !retained()) return@repeatOnLifecycle
                collectLiveViewing(engine.state, {
                    lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && window.isWindowFocused &&
                        latest() && playable.providerIsCurrent() && retained()
                }, { SystemClock.elapsedRealtime() }, System::currentTimeMillis) { elapsed ->
                    withContext(Dispatchers.IO) {
                        live.appendViewing(original, owner, token, permit.id, elapsed, ::retained)
                    }
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                // A failed local read or checkpoint must never interrupt playback.
            }
        }
    }
}
