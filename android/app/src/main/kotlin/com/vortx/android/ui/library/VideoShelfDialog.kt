package com.vortx.android.ui.library

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.text.input.InputTransformation
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.maxLengthReject
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.advisories.rememberAdvisoryViewer
import com.vortx.android.player.captionFile
import com.vortx.android.player.playerSheetBackKeys
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.SingleLineFormField
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.components.qrBitmap
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvAmbientBlocker
import com.vortx.android.ui.tv.TvFilterChip

@Composable
internal fun VideoShelfButton(tv: Boolean = false) {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val viewer = rememberAdvisoryViewer() ?: return
    val admit = remember(viewer) { app.syncManager?.captureLocalLibraryMutationAdmission() } ?: return
    var visit by remember(viewer) { mutableStateOf<Any?>(null) }
    var returning by remember(viewer) { mutableStateOf(false) }
    DisposableEffect(viewer) { onDispose { visit = null } }
    val input = LocalInputModeManager.current
    val trigger = remember { FocusRequester() }
    val title = stringResource(R.string.video_shelf_title)
    val show = { if (viewer.current()) visit = Any() }
    if (tv) TvFilterChip(title, false, show, Modifier.focusRequester(trigger))
    else Chip(title, false, show, Modifier.focusRequester(trigger))
    LaunchedEffect(returning) {
        if (returning) {
            withFrameNanos { }
            runCatching { trigger.requestFocus() }
            returning = false
        }
    }
    val token = visit ?: return
    key(token) {
        if (tv) TvAmbientBlocker()
        val access = remember {
            // The existing backup-excluded viewer namespace is also retired on profile removal.
            val file = captionFile(app)
            VideoShelfAccess(viewer.localScope, { visit === token && viewer.current() }, admit,
                { file.getString(it, null) }, { name, value -> file.edit().putString(name, value).apply() })
        }
        VideoShelfDialog(access, tv) {
            visit = null
            returning = tv || input.inputMode == InputMode.Keyboard
        }
    }
}

internal fun Context.launchYouTube(url: String, tv: Boolean): Boolean = try {
    startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))
        .setPackage(if (tv) "com.google.android.youtube.tv" else "com.google.android.youtube")
        .addCategory(Intent.CATEGORY_BROWSABLE)
        .addFlags(Intent.FLAG_ACTIVITY_NO_HISTORY or Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS))
    true
} catch (_: ActivityNotFoundException) { false } catch (_: SecurityException) { false }

private sealed interface VideoPage {
    data object Library : VideoPage
    data object Add : VideoPage
    data class Remove(val row: SavedVideo?) : VideoPage
    data class Link(val url: String) : VideoPage
}

@Composable
private fun VideoShelfDialog(access: VideoShelfAccess, tv: Boolean, close: () -> Unit) {
    val context = LocalContext.current
    var shelf by remember { mutableStateOf(access.read()) }
    var page by remember { mutableStateOf<VideoPage>(VideoPage.Library) }
    var error by remember { mutableStateOf<Int?>(null) }
    var search by remember { mutableStateOf(TextFieldState()) }
    val snapshot = shelf
    val screen = page
    fun show(next: VideoPage) { page = next; error = null }
    fun back() { if (screen == VideoPage.Library) close() else show(VideoPage.Library) }
    fun save(next: VideoShelf) {
        if (access.save(snapshot, next)) {
            shelf = next
            if (screen == VideoPage.Add || next.rows.isEmpty()) search = TextFieldState()
            show(VideoPage.Library)
        } else {
            shelf = access.read()
            show(VideoPage.Library)
            error = R.string.video_shelf_changed
        }
    }
    fun open(row: SavedVideo) {
        val url = access.openLink(row)
        if (url == null) error = R.string.video_shelf_changed
        else if (!context.launchYouTube(url, tv)) show(VideoPage.Link(url))
    }

    Dialog(::back, properties = DialogProperties(usePlatformDefaultWidth = false, securePolicy = SecureFlagPolicy.SecureOn)) {
        val focus = remember { FocusRequester() }
        val input = LocalInputModeManager.current
        LaunchedEffect(screen) {
            if (tv || input.inputMode == InputMode.Keyboard) {
                withFrameNanos { }
                runCatching { focus.requestFocus() }
            }
        }
        Box(Modifier.playerSheetBackKeys(screen, ::back).fillMaxSize().background(VortXTheme.colors.canvas)
            .systemBarsPadding().imePadding(), Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 840.dp).fillMaxWidth().padding(if (tv) 30.dp else 16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                MixActions {
                    MixAction(tv, stringResource(if (screen == VideoPage.Library) R.string.series_mix_close else R.string.video_shelf_back),
                        modifier = Modifier.focusRequester(focus), onClick = ::back)
                    if (screen == VideoPage.Library) {
                        if (snapshot != null) MixAction(tv, stringResource(R.string.video_shelf_add),
                            enabled = snapshot.rows.size < VideoShelf.LIMIT) { show(VideoPage.Add) }
                        if (snapshot == null || snapshot.rows.isNotEmpty()) MixAction(tv, stringResource(R.string.video_shelf_clear)) {
                            show(VideoPage.Remove(null))
                        }
                    }
                }
                Text(stringResource(R.string.video_shelf_title), Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle)
                error?.let { Text(stringResource(it), Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = VortXTheme.type.body) }
                key(screen) {
                    when (screen) {
                        VideoPage.Library -> if (snapshot == null) MixHint(R.string.video_shelf_corrupt)
                        else VideoRows(tv, snapshot, search, ::save, ::open) { show(VideoPage.Remove(it)) }
                        VideoPage.Add -> if (snapshot != null) AddVideo(tv) { row ->
                            if (row == null) error = R.string.video_shelf_invalid
                            else if (snapshot.rows.any { it.key == row.key }) error = R.string.video_shelf_duplicate
                            else if (snapshot.rows.size < VideoShelf.LIMIT) save(VideoShelf(snapshot.rows + row))
                        }
                        is VideoPage.Remove -> {
                            val row = screen.row
                            Text(if (row == null) stringResource(R.string.video_shelf_clear_prompt)
                                else stringResource(R.string.video_shelf_remove_prompt, row.label.ifEmpty { row.id }), style = VortXTheme.type.body)
                            MixAction(tv, stringResource(if (row == null) R.string.video_shelf_clear else R.string.series_mix_remove)) {
                                if (row == null) save(VideoShelf()) else if (snapshot != null) save(snapshot.remove(row))
                            }
                        }
                        is VideoPage.Link -> {
                            MixHint(R.string.video_shelf_unavailable)
                            Text(screen.url, style = VortXTheme.type.body)
                            if (tv) remember(screen.url) { qrBitmap(screen.url, 320) }?.let {
                                Image(it.asImageBitmap(), stringResource(R.string.video_shelf_qr), Modifier.size(200.dp))
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun AddVideo(tv: Boolean, submit: (SavedVideo?) -> Unit) {
    val link = remember { TextFieldState() }
    val name = remember { TextFieldState() }
    LazyColumn(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item { MixHint(R.string.video_shelf_add_help) }
        item { SingleLineFormField(link, stringResource(R.string.video_shelf_input), tv, input = InputTransformation.maxLengthReject(1024)) }
        item { SingleLineFormField(name, stringResource(R.string.video_shelf_name), tv, input = InputTransformation.maxLengthReject(80)) }
        item { MixAction(tv, stringResource(R.string.video_shelf_save), enabled = link.text.isNotEmpty()) {
            submit(SavedVideo.parse(link.text.toString(), name.text.toString()))
        } }
    }
}

@Composable
private fun VideoRows(tv: Boolean, shelf: VideoShelf, search: TextFieldState, save: (VideoShelf) -> Unit,
                      open: (SavedVideo) -> Unit, remove: (SavedVideo) -> Unit) {
    val query = search.text.toString()
    val matches = shelf.search(query)
    LazyColumn(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item { MixHint(R.string.video_shelf_help) }
        if (shelf.rows.isEmpty()) item { MixHint(R.string.video_shelf_empty) }
        else item { SingleLineFormField(search, stringResource(R.string.video_shelf_search), tv, input = InputTransformation.maxLengthReject(80)) }
        if (shelf.rows.size == VideoShelf.LIMIT) item { MixHint(R.string.video_shelf_full) }
        if (matches.isEmpty() && shelf.rows.isNotEmpty()) item { MixHint(R.string.video_shelf_no_matches) }
        for (section in VideoSection.entries) {
            val rows = matches.filter { it.section == section }
            if (rows.isEmpty()) continue
            item {
                val title = when (section) {
                    VideoSection.NEXT -> R.string.video_shelf_next
                    VideoSection.SAVED -> R.string.video_shelf_saved
                    VideoSection.CHANNELS -> R.string.video_shelf_channels
                    VideoSection.PLAYLISTS -> R.string.video_shelf_playlists
                }
                Text(stringResource(title), Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle)
            }
            itemsIndexed(rows, key = { _, row -> row.key }) { index, row ->
                val title = row.label.ifEmpty { row.id }
                SurfaceCard(Modifier.fillMaxWidth()) {
                    Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(title, style = VortXTheme.type.cardTitle)
                        if (row.label.isNotEmpty()) Text(row.id, style = VortXTheme.type.label)
                        MixActions {
                            MixAction(tv, stringResource(R.string.video_shelf_open), context = title) { open(row) }
                            if (!row.queued) MixAction(tv, stringResource(if (row.pinned) R.string.video_shelf_unpin else R.string.video_shelf_pin),
                                selected = row.pinned, context = title) { save(shelf.pin(row)) }
                            if (row.kind == VideoKind.VIDEO) MixAction(tv, stringResource(
                                if (row.queued) R.string.video_shelf_unqueue else R.string.video_shelf_queue), context = title) { save(shelf.queue(row)) }
                            if (rows.size > 1 && query.isBlank()) {
                                MixAction(tv, stringResource(R.string.series_mix_up), enabled = rows.getOrNull(index - 1)?.pinned == row.pinned, context = title) { save(shelf.move(row, -1)) }
                                MixAction(tv, stringResource(R.string.series_mix_down), enabled = rows.getOrNull(index + 1)?.pinned == row.pinned,
                                    context = title) { save(shelf.move(row, 1)) }
                            }
                            MixAction(tv, stringResource(R.string.series_mix_remove), context = title) { remove(row) }
                        }
                    }
                }
            }
        }
    }
}
