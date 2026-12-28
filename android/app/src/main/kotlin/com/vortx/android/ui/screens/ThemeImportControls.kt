package com.vortx.android.ui.screens

import android.app.Activity
import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import androidx.activity.compose.LocalActivityResultRegistryOwner
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.ui.requireDocumentPicker
import com.vortx.android.ui.theme.ProfilePalette
import com.vortx.android.ui.theme.ProfileTheme
import com.vortx.android.ui.theme.ThemeFile
import com.vortx.android.ui.theme.ThemeFileCopy
import com.vortx.android.ui.theme.ThemeFileNote
import com.vortx.android.ui.theme.ThemeFileRefusal
import com.vortx.android.ui.theme.ThemeFileResult
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.glassButtonColors
import com.vortx.android.ui.theme.readTheme
import java.util.Locale
import java.util.UUID
import java.util.concurrent.atomic.AtomicLong
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.resume
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull

private val themeReader = Dispatchers.IO.limitedParallelism(1)

internal fun localThemeDocument(scheme: String?, authority: String?, path: List<String>): Boolean =
    scheme == "content" && authority in setOf("com.android.externalstorage.documents", "com.android.providers.downloads.documents") &&
        path.size == 2 && path.first() == "document" && path.last().isNotBlank()

private suspend fun readSelection(resolver: ContentResolver, uri: Uri, current: () -> Boolean): ThemeFileResult {
    val refused = ThemeFileResult.Refused(ThemeFileRefusal.Unreadable)
    return withTimeoutOrNull(10_000L) {
        suspendCancellableCoroutine<ThemeFileResult> { continuation ->
            val signal = CancellationSignal()
            continuation.invokeOnCancellation { signal.cancel() }
            themeReader.dispatch(EmptyCoroutineContext) {
                fun allowed() = continuation.isActive && current()
                if (!allowed()) return@dispatch continuation.resume(refused)
                val result = try {
                    resolver.openFileDescriptor(uri, "r", signal)?.use { fd ->
                        when {
                            fd.statSize < 0 -> refused // No pipes or virtual streams.
                            fd.statSize > ThemeFile.MAX_FILE_BYTES -> ThemeFileResult.Refused(ThemeFileRefusal.TooLarge)
                            else -> ParcelFileDescriptor.AutoCloseInputStream(fd).use { readTheme(it, ::allowed) }
                        }
                    } ?: refused
                } catch (_: Exception) { refused }
                continuation.resume(result)
            }
        }
    } ?: refused
}

private class ThemePreview(val palette: ProfilePalette, val notes: List<ThemeFileNote>)

@Composable
internal fun ThemeImportControls(viewer: ProfileTheme?, isTv: Boolean) = key(viewer) {
    SettingsSection(
        title = stringResource(R.string.theme_import_title),
        footer = if (viewer == null) null else stringResource(R.string.theme_import_scope),
    ) {
        when {
            viewer == null -> ThemeMessage(R.string.theme_import_unavailable)
            !viewer.loaded -> ThemeMessage(R.string.theme_import_loading)
            else -> ThemePicker(viewer, isTv)
        }
    }
}

@Composable
private fun ThemePicker(viewer: ProfileTheme, isTv: Boolean) {
    val registry = LocalActivityResultRegistryOwner.current?.activityResultRegistry
    val context = LocalContext.current
    val resolver = context.contentResolver
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val scope = rememberCoroutineScope()
    var pending by remember { mutableStateOf<String?>(null) }
    var preview by remember { mutableStateOf<ThemePreview?>(null) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<Int?>(null) }
    val noPicker = if (isTv) R.string.theme_import_no_tv_picker else R.string.theme_import_no_picker
    val visibility = remember { AtomicLong() }
    fun ready() = !busy && pending == null && viewer.current() && lifecycle.currentState == Lifecycle.State.RESUMED

    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) {
                visibility.incrementAndGet()
                preview = null
            }
        }
        lifecycle.addObserver(observer)
        onDispose {
            visibility.incrementAndGet()
            lifecycle.removeObserver(observer)
        }
    }

    // A fresh, unsaved registration per tap. A late result cannot acquire a successor's profile.
    pending?.let { ticket ->
        DisposableEffect(ticket, registry) {
            val launcher = registry?.register(ticket, ActivityResultContracts.StartActivityForResult()) { result ->
                if (pending != ticket) return@register
                pending = null
                if (result.resultCode != Activity.RESULT_OK || !viewer.current()) return@register
                val data = result.data
                val uri = data?.data
                if (data == null || uri == null || (data.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION) == 0 ||
                    data.clipData?.itemCount?.let { it != 1 || data.clipData?.getItemAt(0)?.uri != uri } == true ||
                    !localThemeDocument(uri.scheme, uri.authority, uri.pathSegments)) {
                    error = R.string.theme_import_not_local
                    return@register
                }
                busy = true
                scope.launch {
                    lifecycle.currentStateFlow.first { it == Lifecycle.State.RESUMED || it == Lifecycle.State.DESTROYED }
                    val epoch = visibility.get()
                    fun visible() = visibility.get() == epoch && viewer.current()
                    if (lifecycle.currentState == Lifecycle.State.RESUMED && visible()) {
                        val read = readSelection(resolver, uri, ::visible)
                        if (visible()) when (read) {
                            is ThemeFileResult.Refused -> error = ThemeFileCopy.refusal(read.refusal)
                            is ThemeFileResult.Accepted -> {
                                val notes = read.notes.toMutableList()
                                preview = ThemePreview(ProfilePalette.project(read, notes), notes.distinct())
                            }
                        }
                    }
                    busy = false
                }
            }
            if (launcher != null && viewer.current() && lifecycle.currentState == Lifecycle.State.RESUMED) {
                try {
                    launcher.launch(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        putExtra(Intent.EXTRA_LOCAL_ONLY, true)
                        type = "*/*"
                    }.requireDocumentPicker(context))
                } catch (_: RuntimeException) {
                    pending = null
                    error = noPicker
                }
            } else {
                pending = null
                error = noPicker
            }
            onDispose { launcher?.unregister() }
        }
    }

    fun save(choice: ThemePreview?) {
        if (!ready() || preview !== choice) return
        val epoch = visibility.get()
        busy = true
        error = null
        preview = null
        scope.launch {
            if (!viewer.save(choice?.palette) { visibility.get() == epoch }) error = R.string.theme_import_save_failed
            busy = false
        }
    }

    val active = viewer.palette
    if (active != null) ThemeMessage(R.string.theme_import_active)
    if (registry == null) ThemeMessage(noPicker)
    else ThemeButton(R.string.theme_import_pick, !busy && pending == null) {
        if (ready() && preview == null) {
            error = null
            pending = "theme-" + UUID.randomUUID()
        }
    }
    if (active != null) ThemeButton(R.string.theme_import_reset, !busy && pending == null) {
        if (viewer.palette === active) save(null)
    }
    if (busy) ThemeMessage(R.string.theme_import_loading)
    error?.let { ThemeMessage(it) }

    preview?.let { choice ->
        val colors = choice.palette.colors
        AlertDialog(
            onDismissRequest = { preview = null },
            title = { Text(stringResource(R.string.theme_import_preview)) },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Column(Modifier.fillMaxWidth().background(colors.canvas).padding(12.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(stringResource(R.string.theme_import_sample), color = colors.textPrimary,
                            modifier = Modifier.fillMaxWidth().background(colors.surface1).padding(12.dp))
                        Row(Modifier.fillMaxWidth().background(colors.surface2).padding(8.dp)) {
                            Text(String.format(Locale.ROOT, "#%06X", colors.accent.toArgb() and 0xffffff),
                                color = colors.onAccent, modifier = Modifier.background(colors.accent).padding(8.dp))
                        }
                    }
                    Text(stringResource(R.string.theme_import_supported))
                    Text(stringResource(R.string.theme_import_scope))
                    for (note in choice.notes) {
                        val message = ThemeFileCopy.note(note.code) ?: continue
                        val field = note.field?.let(ThemeFileCopy::field)
                        Text(if (field == null) stringResource(message) else stringResource(message, stringResource(field)))
                    }
                }
            },
            confirmButton = { ThemeButton(R.string.theme_import_apply, true) { save(choice) } },
            dismissButton = { ThemeButton(R.string.theme_import_cancel, true) { preview = null } },
        )
    }
}

@Composable
private fun ThemeMessage(id: Int) {
    Text(stringResource(id), Modifier.padding(12.dp).semantics { liveRegion = LiveRegionMode.Polite })
}

@Composable
private fun ThemeButton(id: Int, enabled: Boolean, action: () -> Unit) {
    var focused by remember { mutableStateOf(false) }
    OutlinedButton(
        onClick = action,
        enabled = enabled,
        modifier = Modifier.padding(horizontal = 8.dp).heightIn(min = 48.dp).onFocusChanged { focused = it.isFocused }
            .border(2.dp, if (focused) VortXTheme.colors.textPrimary else Color.Transparent, VortXTheme.shapes.control), colors = glassButtonColors()) { Text(stringResource(id)) }
}
