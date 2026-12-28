package com.vortx.android.ui.components

import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.os.PersistableBundle
import androidx.activity.compose.LocalActivityResultRegistryOwner
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.LocalSaveableStateRegistry
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.iptv.LIVE_TRANSFER_LIMIT
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.iptv.LiveTransfer
import com.vortx.android.iptv.LiveTransferPreview
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.iptv.guideDigest
import com.vortx.android.iptv.key
import com.vortx.android.iptv.readLiveTransferText
import com.vortx.android.model.Catalog
import com.vortx.android.ui.UiState
import com.vortx.android.ui.requireDocumentPicker
import com.vortx.android.ui.screens.localThemeDocument as isLocalDocument
import com.vortx.android.ui.theme.VortXTheme
import java.util.UUID
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.resume
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

private class DocumentRequest(val output: String?) {
    val key = UUID.randomUUID().toString()
}

private val fileWorker = Dispatchers.IO.limitedParallelism(1)

private suspend fun localText(
    resolver: ContentResolver, uri: Uri, output: String?, current: () -> Boolean,
): String? = withTimeoutOrNull(10_000) {
    suspendCancellableCoroutine { continuation ->
        val signal = CancellationSignal()
        continuation.invokeOnCancellation { signal.cancel() }
        fileWorker.dispatch(EmptyCoroutineContext) {
            fun allowed() = continuation.isActive && current()
            val result = try {
                val mode = if (output == null) "r" else "rw"
                if (!allowed()) null else resolver.openFileDescriptor(uri, mode, signal)?.use { fd ->
                    if (output == null) {
                        ParcelFileDescriptor.AutoCloseInputStream(fd).use { readLiveTransferText(it, fd.statSize, ::allowed) }
                    } else if (fd.statSize == 0L && output.length <= LIVE_TRANSFER_LIMIT && allowed()) {
                        ParcelFileDescriptor.AutoCloseOutputStream(fd).use { stream ->
                            check(allowed())
                            stream.write(output.toByteArray())
                            stream.flush()
                            stream.fd.sync()
                        }
                        output
                    } else null
                }
            } catch (_: Exception) { null }
            continuation.resume(result)
        }
    }
}

/** A file reply belongs to one tap on one mounted profile. Never persist a URI grant, result key or payload. */
@Composable
private fun LiveDocument(
    request: DocumentRequest, current: () -> Boolean, canceled: () -> Unit, done: (String?) -> Unit,
) {
    val context = LocalContext.current
    val registry = LocalActivityResultRegistryOwner.current?.activityResultRegistry
    val scope = rememberCoroutineScope()
    DisposableEffect(request, registry) {
        val writing = request.output != null
        val picker = registry?.register(request.key, ActivityResultContracts.StartActivityForResult()) { result ->
            if (!current() || result.resultCode != Activity.RESULT_OK) return@register canceled()
            val data = result.data
            val uri = data?.data
            val permission = if (writing) Intent.FLAG_GRANT_WRITE_URI_PERMISSION else Intent.FLAG_GRANT_READ_URI_PERMISSION
            if (uri == null || (data.flags and permission) == 0 ||
                data.clipData?.let { it.itemCount != 1 || it.getItemAt(0).uri != uri } == true ||
                !isLocalDocument(uri.scheme, uri.authority, uri.pathSegments)) return@register done(null)
            scope.launch {
                val value = localText(context.contentResolver, uri, request.output, current)
                if (current()) done(value) else canceled()
            }
        }
        try {
            check(picker != null && current())
            picker.launch(Intent(if (writing) Intent.ACTION_CREATE_DOCUMENT else Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                putExtra(Intent.EXTRA_LOCAL_ONLY, true)
                type = if (writing) "application/json" else "*/*"
                if (writing) putExtra(Intent.EXTRA_TITLE, "Live-favourites.json")
            }.requireDocumentPicker(context))
        } catch (_: RuntimeException) { done(null) }
        onDispose { picker?.unregister() }
    }
}

@Composable
internal fun LiveTransferPanel(
    vm: LiveViewModel, rows: UiState.Success<List<Catalog>>, board: LiveStationBoard, live: LiveTVPreferences,
    expected: LiveTVPreferences.State, owner: ContinueWatchingOwner, allowed: () -> Boolean,
    tv: Boolean, modifier: Modifier, close: () -> Unit,
) {
    val context = LocalContext.current
    val clipboard = remember(context) { context.getSystemService(ClipboardManager::class.java) }
    val scope = rememberCoroutineScope()
    val initial = remember { expected }
    val groupLabel = stringResource(R.string.live_transfer_group)
    val label = stringResource(R.string.live_transfer_title)
    var input by remember { mutableStateOf("") }
    var output by remember { mutableStateOf<String?>(null) }
    var review by remember { mutableStateOf<LiveTransferPreview?>(null) }
    var publication by remember { mutableStateOf<AddonManagementSnapshot?>(null) }
    var busy by remember { mutableStateOf(false) }
    var status by remember { mutableStateOf<Int?>(null) }
    var file by remember { mutableStateOf<DocumentRequest?>(null) }
    var closed by remember { mutableStateOf(false) }

    val boardCurrent = LocalLiveBoardCurrent.current
    fun current() = !closed && boardCurrent() && allowed() && live.state.value === initial && live.layoutCurrent(initial, owner)
    fun approved() = current() && publication?.publishIfCurrent {} == true && current()
    fun back() {
        if (!busy && file == null && (output != null || review != null)) {
            output = null
            review = null
            publication = null
            status = null
        } else {
            closed = true
            close()
        }
    }
    fun edit(text: String?) {
        val valid = text != null && text.length <= LIVE_TRANSFER_LIMIT && text.all { it.code < 128 }
        input = if (valid) text.orEmpty() else ""
        status = if (valid) null else R.string.live_transfer_error
    }
    fun prepare(export: Boolean) {
        if (busy || file != null || !current()) return
        val text = input
        busy = true
        status = null
        scope.launch {
            val result = try {
                withContext(Dispatchers.Default) {
                    val (snapshot, index) = vm.localIndex(board, rows, owner) { isActive && current() }
                        ?: return@withContext null
                    val port = LiveTransfer(board, index)
                    val outgoing = if (export) port.export(initial.favourites) else null
                    val preview = if (export) null else port.preview(text, initial.favourites, groupLabel)
                    Triple(snapshot, outgoing, preview).takeIf { isActive && current() && snapshot.publishIfCurrent {} }
                }
            } catch (cancel: CancellationException) { throw cancel } catch (_: Exception) { null }
            if (current()) {
                publication = result?.first
                if (result == null || !approved() || result.second == null && result.third == null) {
                    status = if (export) R.string.live_transfer_export_error else R.string.live_transfer_error
                } else {
                    output = result.second
                    review = result.third
                }
            }
            busy = false
        }
    }

    file?.let { pending ->
        LiveDocument(pending, { file === pending && current() && (pending.output == null || approved()) },
            canceled = { file = null }) { text ->
            file = null
            if (text == null) status = R.string.live_transfer_file_error
            else if (pending.output != null) status = R.string.live_transfer_saved
            else edit(text)
        }
    }
    val preview = review
    val outgoing = output
    val idle = !busy && file == null
    val valid = if (preview != null || outgoing != null) approved() else current()
    val message = when {
        !valid -> R.string.live_vod_error
        busy -> R.string.live_transfer_busy
        else -> status
    }
    LiveShelf(R.string.live_transfer_title, tv, modifier, preview ?: outgoing?.length, message, ::back) {
        if (!valid) return@LiveShelf
        val scroll = remember(preview, outgoing != null) { LazyListState() }
        LazyColumn(state = scroll, verticalArrangement = Arrangement.spacedBy(12.dp)) {
            if (preview != null) {
                item {
                    Text(stringResource(R.string.live_transfer_review, preview.matched.size, preview.missing),
                        style = VortXTheme.type.cardTitle)
                    Text(stringResource(R.string.live_transfer_additions, preview.addedFavourites, preview.addedGroups),
                        style = VortXTheme.type.body)
                }
                if (preview.canMerge) item {
                    EditAction(tv, stringResource(R.string.live_transfer_confirm), selected = true, enabled = idle) {
                        if (busy || !approved() || review !== preview) return@EditAction
                        busy = true
                        scope.launch {
                            val ok = withContext(Dispatchers.IO) {
                                live.mergeLiveTransfer(initial, owner, preview) { isActive && approved() }
                            }
                            if (ok) close() else {
                                status = R.string.live_transfer_merge_error
                                busy = false
                            }
                        }
                    }
                } else item { Text(stringResource(R.string.live_transfer_none), style = VortXTheme.type.body) }
                items(preview.matched, key = { it.key }) { channel ->
                    val position = board.playlists.keys.indexOf(guideDigest(channel.addonBase)) + 1
                    LiveShelfCard(guideStationText(channel), stringResource(R.string.live_vod_provider, position))
                }
            } else {
                item {
                    Text(stringResource(if (outgoing == null) R.string.live_transfer_hint else R.string.live_transfer_export_ready),
                        style = VortXTheme.type.body)
                    Text(stringResource(R.string.live_transfer_note), style = VortXTheme.type.label)
                }
                item {
                    Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        if (outgoing != null) {
                            EditAction(tv, stringResource(R.string.live_transfer_copy), enabled = idle && clipboard != null) {
                                if (!approved()) return@EditAction
                                status = try {
                                    val clip = ClipData.newPlainText(label, outgoing)
                                    clip.description.extras = PersistableBundle().apply {
                                        putBoolean("android.content.extra.IS_SENSITIVE", true)
                                    }
                                    checkNotNull(clipboard).setPrimaryClip(clip)
                                    R.string.live_transfer_copied
                                } catch (_: RuntimeException) { R.string.live_transfer_error }
                            }
                            EditAction(tv, stringResource(R.string.live_transfer_save), enabled = idle) {
                                if (approved() && file == null) file = DocumentRequest(outgoing)
                            }
                        } else {
                            EditAction(tv, stringResource(R.string.live_transfer_export), enabled = idle) { prepare(true) }
                            EditAction(tv, stringResource(R.string.live_transfer_load), enabled = idle) {
                                if (current() && file == null) file = DocumentRequest(null)
                            }
                            EditAction(tv, stringResource(R.string.live_transfer_paste), enabled = idle && clipboard != null) {
                                if (!current()) return@EditAction
                                val text = try {
                                    clipboard?.primaryClip?.takeIf { it.itemCount == 1 }?.getItemAt(0)?.text
                                        ?.takeIf { it.length <= LIVE_TRANSFER_LIMIT }?.toString()
                                } catch (_: RuntimeException) { null }
                                if (current()) edit(text)
                            }
                        }
                    }
                }
                item {
                    CompositionLocalProvider(LocalSaveableStateRegistry provides null) {
                        OutlinedTextField(outgoing ?: input, { if (outgoing == null && current()) edit(it) },
                            readOnly = outgoing != null, enabled = idle, minLines = 2, maxLines = 4,
                            keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Ascii),
                            label = { Text(stringResource(R.string.live_transfer_text)) }, modifier = Modifier.fillMaxWidth())
                    }
                }
                if (outgoing == null) item {
                    EditAction(tv, stringResource(R.string.live_transfer_preview), enabled = idle && input.isNotBlank()) {
                        prepare(false)
                    }
                }
            }
        }
    }
}
