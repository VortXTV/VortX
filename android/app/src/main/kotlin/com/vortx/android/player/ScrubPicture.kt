package com.vortx.android.player

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.*
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.key.*
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupProperties
import androidx.compose.ui.window.SecureFlagPolicy
import com.vortx.android.R
import com.vortx.android.trickplay.TrickplaySession
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.conflate

@Composable
internal fun ScrubPicture(source: ScrubSource?, target: Long, modifier: Modifier = Modifier) {
    source ?: return
    val revision by source.revision.collectAsState()
    val latest by rememberUpdatedState(target)
    var frame by remember(source, revision) { mutableStateOf<Pair<Long, TrickplaySession.PreviewBitmap>?>(null) }
    LaunchedEffect(source, revision) {
        // Finish one in-flight decode while the finger keeps moving, then jump straight to
        // the newest target. An explicit dwell still cancels when the viewer moves again.
        val positions = snapshotFlow { latest }
        suspend fun show(at: Long) {
            frame = source.read(at)?.let { at to it }
        }
        if (source.delayed) positions.collectLatest { show(it) }
        else positions.conflate().collect { show(it) }
    }
    val (at, preview) = frame ?: return
    if (source.permits(at, target, preview.localTimeMs)) Image(preview.bitmap.asImageBitmap(), null,
        modifier.size(160.dp, 90.dp).clip(VortXShapes.control))
}

/** Selecting the scrubber opens inspection. Normal unmodified D-pad seeks keep their existing behaviour. */
@Composable
internal fun previewInspection(
    source: ScrubSource?, tv: Boolean, position: Long, duration: Long,
    backward: Long, forward: Long, seek: (Long) -> Unit, interact: () -> Unit, replayScrub: MutableState<Boolean>?,
): Modifier {
    if (source == null || duration <= 0L) return Modifier
    val cursor = remember(source) { PreviewCursor() }
    var destination by remember(cursor) { mutableStateOf<Long?>(null) }
    val inspect = stringResource(R.string.picture_preview_inspect)
    val at = destination
    fun open() {
        interact()
        cursor.start(position, duration)
        destination = cursor.target
    }
    fun dismiss() {
        cursor.cancel()
        destination = null
        interact()
    }
    if (at != null) {
        DisposableEffect(cursor, replayScrub) {
            replayScrub?.value = true
            onDispose { cursor.cancel(); replayScrub?.value = false }
        }
        val refresh by rememberUpdatedState(interact)
        LaunchedEffect(cursor) {
            while (true) { delay(1_500L); refresh() }
        }
        Popup(alignment = Alignment.BottomCenter, onDismissRequest = ::dismiss,
            properties = PopupProperties(focusable = true, securePolicy = SecureFlagPolicy.SecureOn)) {
            val first = remember { FocusRequester() }
            LaunchedEffect(cursor) {
                withFrameNanos { }
                runCatching { first.requestFocus() }
            }
            Column(Modifier.widthIn(max = 396.dp).background(VortXTheme.colors.surface1, VortXShapes.card)
                .padding(16.dp).playerSheetBackKeys(cursor, ::dismiss)
                .onPreviewKeyEvent {
                    if (!it.nativeKeyEvent.hasNoModifiers()) return@onPreviewKeyEvent false
                    val step = when (it.key) {
                        Key.DirectionLeft -> -backward
                        Key.DirectionRight -> forward
                        else -> return@onPreviewKeyEvent false
                    }
                    if (it.type == KeyEventType.KeyDown) {
                        cursor.move(step)
                        destination = cursor.target
                        interact()
                    }
                    true
                }, horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                ScrubPicture(source, at.coerceAtMost(duration - 1L))
                Text(stringResource(R.string.picture_preview_arrows), color = VortXTheme.colors.textPrimary)
                GlassButton(onClick = {
                    val target = cursor.commit()
                    destination = null
                    if (target != null && source.isCurrent()) seek(target)
                    interact()
                }, modifier = Modifier.focusRequester(first)) {
                    Text(stringResource(R.string.picture_preview_go, formatTime(at)), Modifier.semantics {
                        liveRegion = LiveRegionMode.Polite
                    })
                }
                GlassButton(onClick = ::dismiss) { Text(stringResource(R.string.picture_preview_cancel)) }
            }
        }
    }
    return Modifier.semantics { onClick(inspect) { open(); true } }
        .onPreviewKeyEvent { event ->
            if (event.key != Key.DirectionCenter && event.key != Key.Enter && event.key != Key.NumPadEnter ||
                !event.nativeKeyEvent.hasNoModifiers()) return@onPreviewKeyEvent false
            if (event.type == KeyEventType.KeyDown && event.nativeKeyEvent.repeatCount == 0) open()
            true
        }
        .then(if (tv) Modifier else Modifier.focusable())
}
