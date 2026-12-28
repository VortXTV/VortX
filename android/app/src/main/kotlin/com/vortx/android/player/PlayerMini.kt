package com.vortx.android.player

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Fullscreen
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.IconButton
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.ui.theme.GlassIcon

internal class PlayerMini(val layout: MiniPlayerLayout, val visit: MiniPlayerVisit, val paused: Boolean)

/** The More page can offer the action. Only its successor, the open browser, can operate it. */
@Composable
internal fun rememberPlayerMini(
    admitted: Boolean, sheet: PlayerSheetState, engine: PlayerEngine, paused: Boolean, route: () -> Long,
    current: () -> Boolean, toggle: () -> Unit, close: () -> Unit, showControls: () -> Unit,
): PlayerMini? {
    val page = sheet.page
    if (page.sheet != ControlSheet.BROWSE && page.sheet != ControlSheet.MORE) return null
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val stage by lifecycle.currentStateFlow.collectAsState()
    val size = LocalWindowInfo.current.containerSize
    val safe = WindowInsets.safeDrawing
    val direction = LocalLayoutDirection.current
    val layout = with(LocalDensity.current) {
        miniPlayerLayout(
            ((size.width - safe.getLeft(this, direction) - safe.getRight(this, direction)) / density).toInt(),
            ((size.height - safe.getTop(this) - safe.getBottom(this)) / density).toInt(),
        )
    }
    // Pin the first open of the browser. A replacement or late admission must not re-dock itself.
    val source = remember(page) {
        if (admitted && layout != null) PictureSource(engine, route(), engine.state.value.seekLoad) else null
    } ?: return null
    fun ownsOutput() = source.matches(engine, route(), engine.state.value.seekLoad)
    if (!admitted || layout == null || !stage.isAtLeast(Lifecycle.State.RESUMED) || !ownsOutput()) {
        if (page.sheet == ControlSheet.BROWSE) LaunchedEffect(page) {
            if (sheet.page === page) sheet.value = ControlSheet.NONE
        }
        return null
    }
    val live by rememberUpdatedState(current)
    val visit = remember(page, engine, lifecycle) {
        MiniPlayerVisit(
            current = {
                page.sheet == ControlSheet.BROWSE && sheet.page === page &&
                    lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && ownsOutput() && live()
            },
            toggle = toggle,
            restore = { sheet.value = ControlSheet.NONE; showControls() },
            close = close,
        )
    }
    DisposableEffect(visit) { onDispose { visit.retire() } }
    return PlayerMini(layout, visit, paused)
}

/** Change only the constraints of the existing AndroidView. The native surface and captions stay attached. */
@Composable
internal fun miniVideoSurface(mini: PlayerMini?): Modifier {
    val full = Modifier.fillMaxSize()
    val frame = mini?.layout ?: return full
    return full.windowInsetsPadding(WindowInsets.safeDrawing)
        .wrapContentSize(Alignment.TopStart).offset(y = frame.top.dp).size(frame.videoWidth.dp, frame.videoHeight.dp)
}

@Composable
internal fun BoxScope.MiniPlayerBar(
    mini: PlayerMini, tv: Boolean, active: MiniAction?, enabled: Boolean, choose: (MiniAction) -> Unit,
) {
    val frame = mini.layout
    Row(
        Modifier.align(Alignment.TopStart).offset(y = (frame.top + frame.videoHeight).dp)
            .size(frame.videoWidth.dp, frame.controlsHeight.dp).background(Color.Black),
        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        for (action in MiniAction.entries) {
            val (icon, description) = when (action) {
                MiniAction.TOGGLE -> if (mini.paused) Icons.Default.PlayArrow to R.string.player_transport_play
                    else Icons.Default.Pause to R.string.player_transport_pause
                MiniAction.RESTORE -> Icons.Default.Fullscreen to R.string.mini_restore
                MiniAction.CLOSE -> Icons.Default.Close to R.string.mini_close
            }
            var focused by remember { mutableStateOf(false) }
            val highlighted = if (tv) active == action else focused
            IconButton(
                enabled = enabled, onClick = { choose(action) },
                modifier = Modifier.size(48.dp).focusProperties { canFocus = !tv }
                    .onFocusChanged { focused = it.isFocused }
                    .semantics { if (tv) selected = highlighted }
                    .then(if (highlighted) Modifier.border(2.dp, Color.White, CircleShape) else Modifier),
            ) {
                GlassIcon(icon, stringResource(description), tint = Color.White)
            }
        }
    }
}
