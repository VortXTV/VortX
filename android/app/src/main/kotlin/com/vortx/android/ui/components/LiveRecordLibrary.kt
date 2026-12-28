package com.vortx.android.ui.components

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.text.format.Formatter
import androidx.annotation.RequiresApi
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.media3.common.AudioAttributes
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.FileDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.ui.PlayerView
import com.vortx.android.R
import com.vortx.android.iptv.LiveRecordBreak
import com.vortx.android.iptv.LiveRecordRule
import com.vortx.android.iptv.LiveRecordStore
import com.vortx.android.iptv.LiveRecording
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.iptv.changeRule
import com.vortx.android.iptv.copyLiveRecording
import com.vortx.android.iptv.rules
import com.vortx.android.ui.UiState
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import java.io.File
import java.text.DateFormat
import java.util.Date
import java.util.Locale
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal val LocalLiveRecordViewModel = compositionLocalOf<LiveViewModel?> { null }

@Composable
internal fun LiveRecordLibraryButton(tv: Boolean, beforeOpen: () -> Unit = {}) {
    val vm = LocalLiveRecordViewModel.current ?: return
    val viewer = LocalFixtureViewer.current ?: return
    val board = LocalLiveStationBoard.current ?: return
    val current = LocalLiveBoardCurrent.current
    if (!viewer.publisher.usesEngineHistory || !viewer.active() || !current()) return
    var open by remember(viewer, board) { mutableStateOf(false) }
    val show = {
        if (viewer.active() && current()) {
            beforeOpen()
            open = true
        }
    }
    val label = stringResource(R.string.record_library)
    if (tv) TvFilterChip(label, false, show) else Chip(label, false, show)
    if (open) key(viewer, board) {
        val close = { open = false }
        GuideDialog(close) {
            LiveRecordLibrary(vm, board, viewer, tv, { open && current() && viewer.active() }, close)
        }
    }
}

private class LibraryRows(val store: LiveRecordStore, val clips: List<LiveRecording>, val rules: List<LiveRecordRule>)

@Composable
private fun LiveRecordLibrary(
    vm: LiveViewModel, board: LiveStationBoard, viewer: FixtureViewer, tv: Boolean, current: () -> Boolean, close: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val context = LocalContext.current.applicationContext
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val publication = remember { vm.state.value as? UiState.Success }
    var rows by remember { mutableStateOf<LibraryRows?>(null) }
    var busy by remember { mutableStateOf(false) }
    var message by remember { mutableStateOf<Int?>(null) }
    var playing by remember { mutableStateOf<Pair<LiveRecording, File>?>(null) }
    var confirmDelete by remember { mutableStateOf<LiveRecording?>(null) }
    var confirmExport by remember { mutableStateOf<LiveRecording?>(null) }
    val date = remember { DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT) }
    fun valid() = scope.isActive && current() && publication != null && vm.state.value === publication &&
        vm.boardOwner.value == viewer.publisher && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
    fun update(action: (LiveRecordStore, Long) -> Pair<LiveRecording, File>? = { _, _ -> null }, exported: Boolean = false) {
        if (busy || !valid()) return
        busy = true
        message = null
        confirmDelete = null
        confirmExport = null
        scope.launch {
            try {
                val result = withContext(Dispatchers.IO) {
                    val sources = checkNotNull(vm.recordingSources(board, checkNotNull(publication), viewer.publisher, ::valid))
                    val library = LiveRecordStore(context.noBackupFilesDir, viewer.publisher, sources.stations) {
                        valid() && sources.current()
                    }
                    val now = System.currentTimeMillis()
                    val selection = action(library, now)
                    check(valid())
                    LibraryRows(library, library.saved(now), library.rules(now)) to selection
                }
                if (valid()) {
                    rows = result.first
                    playing = result.second
                    if (exported) message = R.string.record_export_done
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                rows = null
                message = R.string.record_access_error
            } finally { busy = false }
        }
    }
    DisposableEffect(lifecycle) {
        val listener = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) {
                playing = null
                close()
            }
        }
        lifecycle.addObserver(listener)
        onDispose { lifecycle.removeObserver(listener) }
    }
    LaunchedEffect(Unit) {
        update()
        while (isActive) {
            delay(500)
            if (!valid() || rows?.store?.valid() == false) { close(); break }
        }
    }
    val selected = playing
    val data = rows
    if (selected != null && data != null) {
        SavedPlayer(tv, selected.second, selected.first, data.store, current = {
            playing === selected && valid() && data.store.admits(selected.first.station) &&
                System.currentTimeMillis() - selected.first.started in 0L until data.store.limits.keepMs
        }) { failed ->
            playing = null
            if (failed) message = R.string.record_access_error
        }
    }
    Column(Modifier.fillMaxWidth().padding(18.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        RecordHeading(tv, stringResource(R.string.record_library), close)
        if (busy) RecordNotice(stringResource(R.string.record_busy))
        message?.let { RecordNotice(stringResource(it)) }
        LazyColumn(verticalArrangement = Arrangement.spacedBy(12.dp)) {
            item { Text(stringResource(R.string.record_library_help), style = VortXTheme.type.body) }
            if (data != null) {
                if (data.clips.isEmpty()) item { Text(stringResource(R.string.record_empty), style = VortXTheme.type.body) }
                items(data.clips, key = { it.key }) { clip ->
                    val channel = board.byKey["station.${clip.station}"]?.channel ?: return@items
                    Text(guideStationText(channel), style = VortXTheme.type.sectionTitle)
                    Text(stringResource(R.string.record_library_row, date.format(Date(clip.started)), clip.durationMs / 60_000,
                        clip.durationMs / 1000 % 60, Formatter.formatShortFileSize(context, clip.bytes)), style = VortXTheme.type.label)
                    if (confirmExport == clip) RecordNotice(stringResource(R.string.record_export_warning))
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        if (confirmDelete == clip || confirmExport == clip) {
                            RecordAction(tv, stringResource(R.string.record_cancel)) { confirmDelete = null; confirmExport = null }
                            if (confirmDelete == clip) RecordAction(tv, stringResource(R.string.record_confirm_delete), enabled = !busy) {
                                update({ store, now -> check(store.delete(clip, now)); null })
                            }
                            if (confirmExport == clip && Build.VERSION.SDK_INT >= 29) {
                                RecordAction(tv, stringResource(R.string.record_export_confirm), enabled = !busy) {
                                    update({ store, now ->
                                        exportRecording(context, store, clip, now)
                                        null
                                    }, exported = true)
                                }
                            }
                        } else {
                            RecordAction(tv, stringResource(R.string.record_play), enabled = !busy) {
                                update({ store, now -> clip to checkNotNull(store.file(clip, now)) })
                            }
                            RecordAction(tv, stringResource(R.string.record_delete), enabled = !busy) {
                                confirmDelete = clip
                                confirmExport = null
                            }
                            if (Build.VERSION.SDK_INT >= 29) RecordAction(tv, stringResource(R.string.record_export), enabled = !busy) {
                                confirmExport = clip
                                confirmDelete = null
                            }
                        }
                    }
                }
                item { Text(stringResource(R.string.record_rules), style = VortXTheme.type.sectionTitle) }
                if (data.rules.isEmpty()) item { Text(stringResource(R.string.record_empty_rules), style = VortXTheme.type.body) }
                items(data.rules) { rule ->
                    val channel = board.byKey["station.${rule.station}"]?.channel ?: return@items
                    Text(guideStationText(channel) + " · " + stringResource(rule.mode.label), style = VortXTheme.type.body)
                    Text(date.format(Date(rule.start)) + " · " + stringResource(R.string.record_rule_padding, rule.before, rule.after),
                        style = VortXTheme.type.label)
                    RecordAction(tv, stringResource(R.string.record_remove_rule), enabled = !busy) {
                        update({ store, now -> check(store.changeRule(rule, false, now)); null })
                    }
                }
            }
        }
    }
}

@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@Composable
private fun SavedPlayer(
    tv: Boolean, file: File, clip: LiveRecording, store: LiveRecordStore, current: () -> Boolean, close: (Boolean) -> Unit,
) {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val player = remember(file) {
        if (!current() || !file.isFile) null else runCatching {
            ExoPlayer.Builder(context).setAudioAttributes(AudioAttributes.DEFAULT, true)
                .setHandleAudioBecomingNoisy(true).build()
        }.getOrNull()
    }
    if (player == null) {
        LaunchedEffect(Unit) { close(true) }
        return
    }
    DisposableEffect(player, lifecycle) {
        var released = false
        fun release() {
            if (!released) {
                released = true
                player.release()
            }
        }
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) { release(); close(false) }
        }
        lifecycle.addObserver(observer)
        if (current() && !released) {
            player.addListener(object : Player.Listener {
                override fun onPlayerError(error: PlaybackException) { close(true) }
            })
            val source = ProgressiveMediaSource.Factory(FileDataSource.Factory())
                .createMediaSource(MediaItem.fromUri(Uri.fromFile(file)))
            player.setMediaSource(source)
            player.prepare()
            player.play()
        } else close(true)
        onDispose {
            lifecycle.removeObserver(observer)
            release()
        }
    }
    LaunchedEffect(player) {
        while (isActive) {
            if (!current() || !withContext(Dispatchers.IO) { file.isFile }) { close(true); break }
            delay(300)
        }
    }
    var expanded by remember(player) { mutableStateOf(false) }
    Dialog(onDismissRequest = { if (expanded) expanded = false else close(false) },
        properties = DialogProperties(usePlatformDefaultWidth = false)) {
        BoxWithConstraints(Modifier.fillMaxSize().background(Color.Black).safeDrawingPadding()) {
            val panelHeight = maxHeight * 0.45f
            Column(Modifier.fillMaxSize()) {
                Box(Modifier.fillMaxWidth().weight(1f)) {
                    AndroidView(factory = { viewContext ->
                        PlayerView(viewContext).apply {
                            this.player = player
                            useController = true
                            if (tv) requestFocus()
                        }
                    }, modifier = Modifier.fillMaxSize(), onRelease = { it.player = null })
                    RecordAction(tv, stringResource(R.string.live_guide_close), modifier = Modifier.align(Alignment.TopEnd).padding(16.dp)) {
                        close(false)
                    }
                }
                SavedBreaks(tv, player, file, clip, store, current, expanded, { expanded = !expanded },
                    Modifier.fillMaxWidth().heightIn(max = panelHeight))
            }
        }
    }
}

private fun breakStamp(ms: Long) = String.format(Locale.ROOT, "%d:%02d.%03d", ms / 60_000, ms / 1000 % 60, ms % 1000)

@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@Composable
private fun SavedBreaks(
    tv: Boolean, player: ExoPlayer, file: File, clip: LiveRecording, store: LiveRecordStore, current: () -> Boolean,
    expanded: Boolean, toggle: () -> Unit, modifier: Modifier,
) {
    val scope = rememberCoroutineScope()
    val modified = remember(player) { file.lastModified() }
    var ranges by remember(player) { mutableStateOf(emptyList<LiveRecordBreak>()) }
    var active by remember(player) { mutableStateOf<LiveRecordBreak?>(null) }
    var draft by remember(player, expanded) { mutableStateOf<Long?>(null) }
    var undo by remember(player) { mutableStateOf<List<LiveRecordBreak>?>(null) }
    var back by remember(player) { mutableStateOf<Long?>(null) }
    var busy by remember(player) { mutableStateOf(true) }
    var message by remember(player) { mutableStateOf<Int?>(null) }
    var seekable by remember(player) { mutableStateOf(false) }
    fun duration() = minOf(clip.durationMs, player.duration)
    fun position(): Long? {
        if (!scope.isActive || !current() || player.playbackState != Player.STATE_READY || player.isPlayingAd ||
            !player.isCurrentMediaItemSeekable || !player.isCommandAvailable(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM) ||
            player.currentMediaItem?.localConfiguration?.uri != Uri.fromFile(file)) return null
        return player.currentPosition.takeIf { it in 0L until duration() }
    }
    suspend fun read(next: List<LiveRecordBreak>? = null) = withContext(Dispatchers.IO) {
        check(isActive && current())
        store.breaks(clip, System.currentTimeMillis(), next, modified) { isActive && current() }
    }
    LaunchedEffect(player) {
        try { ranges = read() }
        catch (cancel: CancellationException) { throw cancel }
        catch (_: Exception) { message = R.string.record_break_error }
        finally { busy = false }
        while (isActive && current()) {
            val now = position()
            seekable = now != null
            active = now?.let { LiveRecordBreak.active(ranges, it, duration()) }
            delay(250)
        }
    }
    fun change(next: List<LiveRecordBreak>? = null, undoing: Boolean = false, skip: LiveRecordBreak? = null) {
        if (busy || !current()) return
        busy = true
        message = null
        scope.launch {
            try {
                val saved = read(next)
                if (!isActive || !current()) return@launch
                if (next != null) {
                    undo = if (undoing) null else ranges
                    ranges = saved
                    draft = null
                    back = null
                } else if (saved != ranges) {
                    ranges = saved
                    undo = null
                    back = null
                    message = R.string.record_break_error
                } else {
                    val here = position() ?: return@launch
                    if (skip != null) {
                        if (LiveRecordBreak.active(saved, here, duration()) != skip) return@launch
                        player.seekTo(skip.end)
                        player.play()
                        back = here
                    } else {
                        val to = back?.takeIf { it in 0L until duration() } ?: return@launch
                        player.seekTo(to)
                        back = null
                    }
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                message = R.string.record_break_error
            } finally { busy = false }
        }
    }
    fun mark() {
        if (busy) return
        val here = position() ?: run { message = R.string.record_break_seek; return }
        val start = draft
        if (start == null) {
            if (ranges.size >= 64 || ranges.any { here in it.start until it.end }) message = R.string.record_break_invalid
            else { draft = here; message = null }
        } else {
            val next = (ranges + LiveRecordBreak(start, here)).sortedBy { it.start }
            if (LiveRecordBreak.valid(next, duration())) change(next) else message = R.string.record_break_invalid
        }
    }
    Column(modifier.verticalScroll(rememberScrollState()).padding(horizontal = 12.dp, vertical = 4.dp)) {
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            RecordAction(tv, stringResource(if (expanded) R.string.record_break_hide else R.string.record_breaks),
                selected = expanded, click = toggle)
            active?.let { range ->
                key(range) {
                    RecordAction(tv, stringResource(R.string.record_break_skip), enabled = !busy) { change(skip = range) }
                }
            }
            if (back != null) RecordAction(tv, stringResource(R.string.record_break_back), enabled = !busy && seekable) { change() }
            if (expanded) {
                RecordAction(tv, stringResource(if (draft == null) R.string.record_break_start else R.string.record_break_end),
                    enabled = !busy && seekable, click = ::mark)
                draft?.let { time ->
                    RecordAction(tv, stringResource(R.string.record_break_cancel, breakStamp(time)), enabled = !busy) {
                        draft = null
                        message = null
                    }
                }
                undo?.let { previous ->
                    RecordAction(tv, stringResource(R.string.record_break_undo), enabled = !busy) { change(previous, undoing = true) }
                }
                if (ranges.isNotEmpty()) RecordAction(tv, stringResource(R.string.record_break_clear), enabled = !busy) { change(emptyList()) }
            }
        }
        if (expanded || message != null) Text(stringResource(message ?: if (seekable) R.string.record_break_hint else R.string.record_break_seek),
            color = Color.White, style = VortXTheme.type.label)
        if (expanded) FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            for (range in ranges) key(range) {
                RecordAction(tv, stringResource(R.string.record_break_remove, breakStamp(range.start), breakStamp(range.end)),
                    enabled = !busy) { change(ranges - range) }
            }
        }
    }
}

/** Android 10+ supports a private pending item in local Downloads, without storage permissions. */
@RequiresApi(29)
private fun exportRecording(context: Context, store: LiveRecordStore, clip: LiveRecording, now: Long) {
    val file = checkNotNull(store.file(clip, now))
    val resolver = context.contentResolver
    val values = ContentValues().apply {
        put(MediaStore.Downloads.DISPLAY_NAME, "TV-${clip.started}.ts")
        put(MediaStore.Downloads.MIME_TYPE, "video/mp2t")
        put(MediaStore.Downloads.IS_PENDING, 1)
    }
    val uri = checkNotNull(resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values))
    var published = false
    try {
        fun active() = store.admits(clip.station) && System.currentTimeMillis() - clip.started in 0L until store.limits.keepMs
        file.inputStream().use { input ->
            checkNotNull(resolver.openOutputStream(uri, "w")).use { output ->
                copyLiveRecording(input, output, clip.bytes, ::active)
            }
        }
        check(active() && store.file(clip, System.currentTimeMillis()) == file)
        check(resolver.update(uri, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null) == 1)
        published = active()
        check(published)
    } finally {
        if (!published) resolver.delete(uri, null, null)
    }
}
