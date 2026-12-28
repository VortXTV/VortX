package com.vortx.android.player

import android.view.WindowManager
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.model.Playable
import kotlinx.coroutines.delay

/** No history session, queue acknowledgement, fallback source, next episode or last-stream hook. */
@Composable
internal fun PrivatePlayer(
    playable: Playable,
    engineOverride: PlayerEngineRouter.Override,
    isTvPlayer: Boolean,
    onClose: () -> Unit,
) {
    val session = checkNotNull(playable.privateSession)
    val close by rememberUpdatedState(onClose)
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val window = LocalContext.current.findActivity()?.window
    fun endSession() {
        session.close()
        close()
    }
    DisposableEffect(session, lifecycle, window) {
        val flag = WindowManager.LayoutParams.FLAG_SECURE
        val protect = window != null && (window.attributes.flags and flag) == 0
        if (protect) window.addFlags(flag)
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_STOP) endSession() }
        lifecycle.addObserver(observer)
        onDispose {
            session.close()
            lifecycle.removeObserver(observer)
            if (protect) window.clearFlags(flag)
        }
    }
    LaunchedEffect(session) {
        while (lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) && session.current()) delay(150)
        endSession()
    }
    if (!session.current() || !lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) return
    val label = stringResource(R.string.private_play_title)
    val video = remember(playable) { playable.copy(title = label) }
    key(session) {
        PlayerScreen(
            playable = video,
            engineOverride = engineOverride,
            isTvPlayer = isTvPlayer,
            onBack = ::endSession,
        )
    }
}
