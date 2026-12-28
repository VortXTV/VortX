package com.vortx.android.player

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.view.DragAndDropPermissions
import androidx.activity.compose.LocalActivity
import androidx.activity.compose.LocalActivityResultRegistryOwner
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.RequiresApi
import androidx.compose.foundation.border
import androidx.compose.foundation.draganddrop.dragAndDropTarget
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draganddrop.DragAndDropEvent
import androidx.compose.ui.draganddrop.DragAndDropTarget
import androidx.compose.ui.draganddrop.mimeTypes
import androidx.compose.ui.draganddrop.toAndroidDragEvent
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.ui.requireDocumentPicker
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import java.util.UUID
import java.util.concurrent.atomic.AtomicLong
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.resume
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull

private val fontReader = Dispatchers.IO.limitedParallelism(1)
private class CaptionFontPreview(val bytes: ByteArray, val typeface: Typeface)

@RequiresApi(29)
private suspend fun readCaptionFont(context: Context, uri: Uri): CaptionFontPreview? {
    if (!CaptionFont.local(uri.scheme, uri.authority, uri.pathSegments) || uri.query != null || uri.fragment != null) return null
    return withTimeoutOrNull(10_000) {
        suspendCancellableCoroutine { continuation ->
            val cancel = CancellationSignal()
            continuation.invokeOnCancellation { cancel.cancel() }
            fontReader.dispatch(EmptyCoroutineContext) {
                val result = try {
                    val provider = context.packageManager.resolveContentProvider(checkNotNull(uri.authority), 0)
                    val flags = provider?.applicationInfo?.flags ?: 0
                    if ((flags and ApplicationInfo.FLAG_SYSTEM) == 0 || !continuation.isActive) null else
                        context.contentResolver.openFileDescriptor(uri, "r", cancel)?.use { descriptor ->
                            val length = descriptor.statSize
                            var face: Typeface? = null
                            ParcelFileDescriptor.AutoCloseInputStream(descriptor).use { input ->
                                CaptionFont.read(input, length, { continuation.isActive }) { bytes ->
                                    face = CaptionFont.typeface(bytes)
                                    face != null
                                }
                            }?.let { CaptionFontPreview(it, checkNotNull(face)) }
                        }
                } catch (_: Exception) { null }
                continuation.resume(result)
            }
        }
    }
}

@Composable
internal fun CaptionFontControls(settings: CaptionSettings, tv: Boolean) {
    if (!settings.personal || Build.VERSION.SDK_INT < 29) return
    key(settings.viewer, settings.looks.hasFont) { FontPicker(settings, tv) }
}

@RequiresApi(29)
@Composable
private fun FontPicker(settings: CaptionSettings, tv: Boolean) {
    val viewer = settings.viewer ?: return
    val context = LocalContext.current
    val registry = LocalActivityResultRegistryOwner.current?.activityResultRegistry
    val activity = LocalActivity.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val scope = rememberCoroutineScope()
    val intent = remember(context) {
        runCatching {
            Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                .putExtra(Intent.EXTRA_LOCAL_ONLY, true).setType("*/*").requireDocumentPicker(context)
        }.getOrNull()
    }
    val installed = settings.looks.hasFont
    if (!installed && (intent == null || registry == null)) return
    var pending by remember { mutableStateOf<String?>(null) }
    var preview by remember { mutableStateOf<CaptionFontPreview?>(null) }
    var remove by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    var hovering by remember { mutableStateOf(false) }
    val epoch = remember { AtomicLong() }
    val ready = pending == null && !busy && preview == null && !remove
    fun active() = scope.isActive && viewer == CaptionViewer.current(context)
    fun visible(ticket: Long) = epoch.get() == ticket && lifecycle.currentState == Lifecycle.State.RESUMED && active()

    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) {
                epoch.incrementAndGet()
                preview = null
                remove = false
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer); epoch.incrementAndGet() }
    }

    fun inspect(uri: Uri, grant: DragAndDropPermissions? = null) {
        busy = true
        failed = false
        scope.launch {
            try {
                lifecycle.currentStateFlow.first { it == Lifecycle.State.RESUMED || it == Lifecycle.State.DESTROYED }
                val ticket = epoch.get()
                if (!visible(ticket)) return@launch
                val read = readCaptionFont(context, uri)
                if (visible(ticket)) {
                    preview = read
                    failed = read == null
                }
            } finally { busy = false }
        }.invokeOnCompletion { grant?.release() }
    }

    // A result from an old picker registration cannot be delivered into a later profile's editor.
    pending?.let { ticket ->
        DisposableEffect(registry, ticket) {
            val launcher = registry?.register(ticket, ActivityResultContracts.StartActivityForResult()) { result ->
                if (pending != ticket) return@register
                pending = null
                if (result.resultCode != Activity.RESULT_OK || !active()) return@register
                val data = result.data
                val uri = data?.data
                val clip = data?.clipData
                if (uri == null || data.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION == 0 ||
                    clip != null && (clip.itemCount != 1 || clip.getItemAt(0).uri != uri)) failed = true
                else inspect(uri)
            }
            try {
                if (launcher != null && intent != null && visible(epoch.get())) launcher.launch(intent)
                else { pending = null; failed = true }
            } catch (_: RuntimeException) { pending = null; failed = true }
            onDispose { launcher?.unregister() }
        }
    }

    val drop = if (installed || tv || activity == null || !ready) Modifier else Modifier.dragAndDropTarget(
        shouldStartDragAndDrop = { event ->
            event.mimeTypes().any { it.startsWith("font/") || it.startsWith("application/") || it == "text/uri-list" }
        },
        target = remember(activity, viewer) {
            object : DragAndDropTarget {
                override fun onEntered(event: DragAndDropEvent) { hovering = true }
                override fun onExited(event: DragAndDropEvent) { hovering = false }
                override fun onEnded(event: DragAndDropEvent) { hovering = false }
                override fun onDrop(event: DragAndDropEvent): Boolean {
                    hovering = false
                    if (busy || pending != null || preview != null || !visible(epoch.get())) return false
                    val drag = event.toAndroidDragEvent()
                    val clip = drag.clipData ?: return false
                    val uri = clip.takeIf { it.itemCount == 1 }?.getItemAt(0)?.uri
                    val grant = if (uri == null) null else runCatching { activity.requestDragAndDropPermissions(drag) }.getOrNull()
                    if (uri == null || grant == null) { failed = true; return false }
                    inspect(uri, grant)
                    return true
                }
            }
        },
    )
    Column(Modifier.fillMaxWidth().then(drop).then(if (hovering)
        Modifier.border(2.dp, VortXTheme.colors.accentBright, VortXShapes.control) else Modifier).padding(8.dp)) {
        Text(stringResource(R.string.caption_face_scope), style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
        if (!tv && !installed) Text(stringResource(R.string.caption_face_drop), style = VortXTheme.type.label)
        GlassButton(onClick = {
            if (installed) remove = true else pending = UUID.randomUUID().toString()
        }, enabled = ready, modifier = Modifier.heightIn(min = 48.dp)) {
            Text(stringResource(when {
                busy -> R.string.caption_face_reading
                installed -> R.string.caption_face_remove
                else -> R.string.caption_face_import
            }))
        }
        if (failed) Text(stringResource(R.string.caption_face_error),
            Modifier.semantics { liveRegion = LiveRegionMode.Polite }, color = VortXTheme.colors.textPrimary)
    }

    val sample = preview
    if (remove || sample != null) {
        fun cancel() { remove = false; preview = null }
        val title = stringResource(if (remove) R.string.caption_face_remove else R.string.caption_face_use)
        AlertDialog(
            onDismissRequest = ::cancel,
            title = { Text(title) },
            text = {
                if (sample != null) Text(stringResource(R.string.caption_sample), style = VortXTheme.type.sectionTitle,
                    fontFamily = FontFamily(sample.typeface))
                else Text(stringResource(R.string.caption_face_clear))
            },
            confirmButton = {
                TextButton(onClick = {
                    val ticket = epoch.get()
                    cancel()
                    if (visible(ticket)) {
                        if (sample == null) {
                            val file = CaptionFont.file(context.noBackupFilesDir, viewer.key)
                            failed = !settings.changeFont(false) { !file.exists() || file.delete() }
                        } else {
                            busy = true
                            scope.launch {
                                try {
                                    failed = !CaptionFont.install(context, settings, sample.bytes) { visible(ticket) }
                                } finally { busy = false }
                            }
                        }
                    }
                }) { Text(title) }
            },
            dismissButton = { TextButton(onClick = ::cancel) { Text(stringResource(R.string.caption_cancel)) } },
        )
    }
}
