package com.vortx.android.ui.library

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioManager
import android.view.KeyEvent
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderState
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.downloads.DownloadedPolicyWitness
import com.vortx.android.downloads.readyDownloadsAccess
import com.vortx.android.party.WatchPartyClientSession.UiState.Phase
import com.vortx.android.party.WatchPartyRoom
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.formatTime
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.components.SingleLineFormField
import com.vortx.android.ui.isDocumentPicker
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.ui.requireDocumentPicker
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvAmbientBlocker
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

private fun FocusRequester.musicFocus() {
    try { requestFocus() } catch (_: IllegalStateException) { /* The list changed during a frame. */ }
}

private fun Phase?.soloMusic() = this != Phase.CONNECTED && this != Phase.CONNECTING

@Composable
internal fun MusicButton(tv: Boolean, room: WatchPartyRoom?, current: () -> Boolean) {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    if (!remember(app) { runCatching { musicPicker().resolveActivity(app.packageManager).isDocumentPicker() }.getOrDefault(false) }) return
    if (!(room?.session?.state?.collectAsStateWithLifecycle()?.value?.phase).soloMusic() || room?.showing == true) return
    val manager = app.syncManager ?: return
    val profiles = ProfileStore.sharedOrNull() ?: return
    val roster = rememberAdmittedPickerRoster(app, profiles, manager, manager.sessionUiState.collectAsStateWithLifecycle().value) ?: return
    if (manager.pickerFileRecoveryPaused.collectAsStateWithLifecycle().value || !profiles.isUnrestrictedAdult(roster)) return
    val selection = profiles.preparedPlaybackChanges.collectAsStateWithLifecycle().value
    val epoch = PlaybackOwnerEpoch.capture() ?: return
    val latest by rememberUpdatedState(current)
    key(roster, selection, epoch, room) {
        val access by produceState<DownloadedPolicyWitness?>(null) { value = readyDownloadsAccess(app) }
        fun allowed() = latest() && profiles.preparedPlaybackAccess === selection && PlaybackOwnerEpoch.isCurrent(epoch) &&
            profiles.isUnrestrictedAdult(roster) && !manager.pickerFileRecoveryPaused.value &&
            app.isPickerRosterCurrent(manager, roster) && access?.isCurrent() == true &&
            room?.showing != true && (room?.session?.state?.value?.phase).soloMusic()
        if (allowed()) {
            val anchor = remember { FocusRequester() }
            var open by remember { mutableStateOf(false) }
            var returning by remember { mutableStateOf(false) }
            OfflineButton(stringResource(R.string.music_title), tv, Modifier.focusRequester(anchor)) { if (allowed()) open = true }
            LaunchedEffect(returning) {
                if (returning && tv) {
                    withFrameNanos { }
                    anchor.musicFocus()
                    returning = false
                }
            }
            if (open) {
                if (tv) TvAmbientBlocker()
                MusicRoom(tv, { open && allowed() }) { open = false; returning = true }
            }
        }
    }
}

@Composable
private fun MusicRoom(tv: Boolean, current: () -> Boolean, close: () -> Unit) {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val scope = rememberCoroutineScope()
    val active by rememberUpdatedState(current)
    var picking by remember { mutableStateOf(false) }
    var pickerError by remember { mutableStateOf(false) }
    fun foreground() = !picking && lifecycle.currentState == Lifecycle.State.RESUMED && active()
    val audio = remember { MusicAudio(context.applicationContext, scope, ::foreground, close) }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_PAUSE && !picking) audio.exit() }
        val noisy = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (intent?.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY) audio.exit()
            }
        }
        lifecycle.addObserver(observer)
        val registered = runCatching {
            ContextCompat.registerReceiver(context, noisy, IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY), ContextCompat.RECEIVER_NOT_EXPORTED)
        }.isSuccess
        if (!registered) audio.exit()
        onDispose {
            audio.clear()
            lifecycle.removeObserver(observer)
            if (registered) context.unregisterReceiver(noisy)
        }
    }
    LaunchedEffect(Unit) {
        while (active()) {
            if (foreground()) audio.tick()
            delay(250)
        }
        audio.exit()
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        if (!picking || !active()) return@rememberLauncherForActivityResult
        picking = false
        if (result.resultCode == Activity.RESULT_OK) scope.launch {
            lifecycle.currentStateFlow.first { it == Lifecycle.State.RESUMED }
            if (foreground()) audio.readSelection(result.data)
        }
    }
    fun choose() {
        if (!foreground() || audio.reading) return
        audio.change(audio.queue.pause())
        picking = true
        pickerError = false
        try { picker.launch(musicPicker().requireDocumentPicker(context)) }
        catch (_: Exception) { picking = false; pickerError = true }
    }
    val first = remember { FocusRequester() }
    val queue = audio.queue
    val query = remember(queue.rows.isEmpty()) { TextFieldState() }
    val matches = remember(queue.rows, query.text) { queue.search(query.text.toString()) }
    val notice = when {
        pickerError || audio.invalid -> R.string.music_pick_error
        queue.failed -> R.string.music_failed
        queue.rows.isEmpty() -> R.string.music_intro
        matches.isEmpty() -> R.string.music_empty
        else -> null
    }
    fun toggle() = with(audio.queue) { selected?.let { audio.change(if (ticket == null) play(it) else pause()) } }
    fun step(delta: Int) = audio.change(audio.queue.skip(delta))
    Dialog(onDismissRequest = audio::exit, properties = DialogProperties(usePlatformDefaultWidth = false, securePolicy = SecureFlagPolicy.SecureOn)) {
        val window = LocalWindowInfo.current
        val focus = LocalFocusManager.current
        val list = rememberLazyListState()
        val transport = remember { FocusRequester() }
        LaunchedEffect(window, picking) {
            if (picking) return@LaunchedEffect
            snapshotFlow { window.isWindowFocused }.first { it }
            snapshotFlow { window.isWindowFocused }.first { !it }
            if (!picking) audio.exit()
        }
        LaunchedEffect(picking, audio.reading) {
            if (tv && !picking && !audio.reading) {
                snapshotFlow { window.isWindowFocused }.first { it }
                withFrameNanos { }
                first.musicFocus()
            }
        }
        Box(Modifier.fillMaxSize().background(VortXTheme.colors.canvas).systemBarsPadding().imePadding().onPreviewKeyEvent {
            val event = it.nativeKeyEvent
            if (event.action != KeyEvent.ACTION_DOWN || event.repeatCount != 0 || !foreground()) return@onPreviewKeyEvent false
            when (event.keyCode) {
                KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE -> toggle()
                KeyEvent.KEYCODE_MEDIA_PLAY -> if (queue.ticket == null) toggle()
                KeyEvent.KEYCODE_MEDIA_PAUSE -> if (queue.ticket != null) toggle()
                KeyEvent.KEYCODE_MEDIA_NEXT -> step(1)
                KeyEvent.KEYCODE_MEDIA_PREVIOUS -> step(-1)
                KeyEvent.KEYCODE_MEDIA_STOP -> audio.exit()
                else -> return@onPreviewKeyEvent false
            }
            true
        }, contentAlignment = Alignment.TopCenter) {
            if (picking) return@Box
            LazyColumn(Modifier.widthIn(max = 760.dp).fillMaxWidth(), state = list, contentPadding = PaddingValues(if (tv) 28.dp else 16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                item {
                    Text(stringResource(R.string.music_title), Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle)
                    MixActions {
                        MixAction(tv, stringResource(R.string.music_pick), enabled = !audio.reading,
                            modifier = Modifier.focusRequester(first), onClick = ::choose)
                        if (queue.rows.isNotEmpty() || audio.reading) MixAction(tv, stringResource(R.string.music_clear)) {
                            audio.clear(); pickerError = false
                        }
                        MixAction(tv, stringResource(R.string.series_mix_close), onClick = audio::exit)
                    }
                    if (audio.reading || (queue.ticket != null && queue.duration == 0)) LinearProgressIndicator(Modifier.fillMaxWidth())
                    if (notice != null) Text(stringResource(notice), Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                        style = VortXTheme.type.body)
                }
                val selected = queue.selected ?: return@LazyColumn
                item {
                    Text(stringResource(R.string.music_current, queue.index + 1, queue.rows.size, selected.name),
                        Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = VortXTheme.type.cardTitle)
                    MixActions {
                        MixAction(tv, stringResource(R.string.music_previous), enabled = queue.index > 0 && !audio.reading) {
                            step(-1)
                        }
                        MixAction(tv, stringResource(if (queue.ticket == null) R.string.player_transport_play else R.string.player_transport_pause),
                            selected = queue.ticket != null, enabled = !audio.reading, modifier = Modifier.focusRequester(transport)) { toggle() }
                        MixAction(tv, stringResource(R.string.music_next), enabled = queue.index < queue.rows.lastIndex && !audio.reading) {
                            step(1)
                        }
                    }
                    if (queue.duration > 0) {
                        val label = stringResource(R.string.music_position)
                        val time = formatTime(queue.position.toLong()) + " / " + formatTime(queue.duration.toLong())
                        Text(time, style = VortXTheme.type.label)
                        val slider = remember(selected, queue.duration) { SliderState(queue.position.toFloat(), 0, 0f..queue.duration.toFloat()) }
                        SideEffect { if (!slider.isDragging) slider.value = queue.position.toFloat() }
                        Slider(slider, { slider.value = it; audio.seek(it.toInt()) }, enabled = !audio.reading,
                            modifier = Modifier.semantics { contentDescription = label; stateDescription = time })
                    }
                }
                item { SingleLineFormField(query, stringResource(R.string.music_search), tv) }
                items(matches) { track ->
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        MixAction(tv, track.name, selected === track, !audio.reading, stringResource(R.string.music_play_track, track.name),
                            Modifier.weight(1f)) {
                            audio.change(audio.queue.play(track))
                            if (!tv) focus.clearFocus()
                            scope.launch {
                                list.scrollToItem(0)
                                if (tv) { withFrameNanos { }; transport.musicFocus() }
                            }
                        }
                        MixAction(tv, stringResource(R.string.series_mix_remove), enabled = !audio.reading,
                            context = stringResource(R.string.music_remove_track, track.name)) { audio.change(audio.queue.remove(track)) }
                    }
                }
            }
        }
    }
}
