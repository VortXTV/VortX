package com.vortx.android.ui.components

import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.R
import com.vortx.android.trailer.ManualTrailerOffer
import com.vortx.android.ui.library.launchYouTube
import com.vortx.android.ui.tv.TvAmbientBlocker
import com.vortx.android.ui.viewmodel.DetailViewModel
import com.vortx.android.ui.viewmodel.Playback

/** Wait for the original screen to resume after YouTube. Leaving composition cancels the request. */
@Composable
internal fun RestoreTrailerFocus(trigger: FocusRequester?, current: () -> Boolean, done: () -> Unit) {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val active by rememberUpdatedState(current)
    LaunchedEffect(lifecycle, trigger) {
        if (trigger == null) return@LaunchedEffect done()
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            withFrameNanos { }
            if (active()) runCatching { trigger.requestFocus() }
            done()
        }
    }
}

@Composable
internal fun DetailTrailerOffer(
    viewModel: DetailViewModel,
    playback: Playback,
    tv: Boolean,
    trigger: FocusRequester? = null,
) {
    var returning by remember(viewModel) { mutableStateOf<ManualTrailerOffer?>(null) }
    returning?.let { previous ->
        RestoreTrailerFocus(trigger, { viewModel.playback.value === Playback.Idle && previous.current() }) {
            returning = null
        }
    }
    val offer = (playback as? Playback.Failed)?.trailerOffer ?: return
    TrailerOfferDialog(offer, tv, { viewModel.playback.value === playback }) {
        if (viewModel.playback.value === playback) {
            if (trigger != null) returning = offer
            viewModel.clearPlayback()
        }
    }
}

/** The player has closed. Keep a failed tap only for the original visit on the foreground shell. */
@Composable
internal fun rememberFailedTrailer(visit: Long, tv: Boolean, current: () -> Boolean): MutableState<ManualTrailerOffer?> {
    val failed = remember(visit) { mutableStateOf<ManualTrailerOffer?>(null) }
    failed.value?.let { offer ->
        TrailerOfferDialog(offer, tv, { failed.value === offer && current() }) {
            if (failed.value === offer) failed.value = null
        }
    }
    return failed
}

/** Only the confirmation button may open the official app. Back and pause retire this tap. */
@Composable
internal fun TrailerOfferDialog(offer: ManualTrailerOffer, tv: Boolean, current: () -> Boolean, close: () -> Unit) {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val active by rememberUpdatedState(current)
    val dismiss by rememberUpdatedState(close)
    var unavailable by remember(offer) { mutableStateOf(false) }
    fun stop() {
        offer.dismiss()
        dismiss()
    }
    DisposableEffect(lifecycle, offer) {
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_PAUSE) stop() }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            offer.dismiss()
        }
    }
    if (!lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) || !active() || !unavailable && !offer.available()) {
        LaunchedEffect(offer) { stop() }
        return
    }
    if (tv) TvAmbientBlocker()
    val focus = remember(offer) { FocusRequester() }
    val input = LocalInputModeManager.current
    LaunchedEffect(offer, unavailable) {
        if (tv || input.inputMode == InputMode.Keyboard) {
            withFrameNanos { }
            if (active() && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) runCatching { focus.requestFocus() }
        }
    }
    AlertDialog(
        onDismissRequest = ::stop,
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
        title = { if (!unavailable) Text(stringResource(R.string.card_trailer_unavailable)) },
        text = { Text(stringResource(if (unavailable) R.string.video_shelf_unavailable else R.string.card_trailer_youtube_audio)) },
        confirmButton = {
            if (unavailable) TextButton(onClick = ::stop, modifier = Modifier.focusRequester(focus)) { Text(stringResource(android.R.string.ok)) }
            else TextButton(onClick = {
                val url = if (active() && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) offer.take() else null
                if (url == null || context.launchYouTube(url, tv)) stop() else unavailable = true
            }) { Text(stringResource(R.string.video_shelf_open)) }
        },
        dismissButton = {
            if (!unavailable) TextButton(onClick = ::stop, modifier = Modifier.focusRequester(focus)) { Text(stringResource(android.R.string.cancel)) }
        },
    )
}
