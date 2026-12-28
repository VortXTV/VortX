package com.vortx.android.ui.components

import android.app.Activity
import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import androidx.activity.compose.LocalActivityResultRegistryOwner
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import com.vortx.android.R
import com.vortx.android.iptv.LocalXmlGuide
import com.vortx.android.ui.requireDocumentPicker
import com.vortx.android.ui.screens.localThemeDocument as isLocalDocument
import com.vortx.android.ui.theme.VortXTheme
import java.util.UUID
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.resume
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull

private val guideReader = Dispatchers.IO.limitedParallelism(1)

/** A bounded local file, not a virtual stream. Revocation cancels the provider operation as well as parsing. */
private suspend fun readGuide(resolver: ContentResolver, uri: Uri, current: () -> Boolean) =
    withTimeoutOrNull(10_000L) {
        suspendCancellableCoroutine<LocalXmlGuide?> { continuation ->
            val signal = CancellationSignal()
            continuation.invokeOnCancellation { signal.cancel() }
            guideReader.dispatch(EmptyCoroutineContext) {
                fun permitted() = continuation.isActive && current()
                val file = try {
                    if (!permitted()) null else resolver.openFileDescriptor(uri, "r", signal)?.use { fd ->
                        if (fd.statSize !in 1L..LocalXmlGuide.MAX_BYTES.toLong()) null
                        else ParcelFileDescriptor.AutoCloseInputStream(fd).use { stream ->
                            LocalXmlGuide.read(stream) { check(permitted()) }
                        }
                    }
                } catch (_: Exception) { null }
                continuation.resume(file)
            }
        }
    }

/** Each tap registers a fresh, unsaved result key. Leaving the editor retires any outstanding ticket. */
@Composable
internal fun GuideXmlPicker(tv: Boolean, current: () -> Boolean, imported: (LocalXmlGuide) -> Unit) {
    val context = LocalContext.current
    val registry = LocalActivityResultRegistryOwner.current?.activityResultRegistry
    val scope = rememberCoroutineScope()
    var ticket by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<Int?>(null) }
    ticket?.let { pending ->
        DisposableEffect(pending, registry) {
            val picker = registry?.register(pending, ActivityResultContracts.StartActivityForResult()) { result ->
                if (pending != ticket) return@register
                ticket = null
                val data = result.data
                val uri = data?.data
                if (result.resultCode != Activity.RESULT_OK || !current()) return@register
                if (data == null || uri == null || data.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION == 0 ||
                    data.clipData?.let { it.itemCount != 1 || it.getItemAt(0).uri != uri } == true ||
                    !isLocalDocument(uri.scheme, uri.authority, uri.pathSegments)) {
                    error = R.string.guide_edit_bad_file
                    return@register
                }
                busy = true
                scope.launch {
                    val guide = readGuide(context.contentResolver, uri, current)
                    if (current()) {
                        if (guide == null) error = R.string.guide_edit_bad_file else imported(guide)
                    }
                    busy = false
                }
            }
            try {
                check(picker != null && current())
                picker.launch(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    putExtra(Intent.EXTRA_LOCAL_ONLY, true)
                    type = "*/*"
                }.requireDocumentPicker(context))
            } catch (_: RuntimeException) {
                ticket = null
                error = R.string.guide_edit_no_picker
            }
            onDispose { picker?.unregister() }
        }
    }
    GuideEditorControl(tv, stringResource(R.string.guide_edit_import), enabled = !busy && ticket == null) {
        if (current() && ticket == null && !busy) {
            error = null
            ticket = UUID.randomUUID().toString()
        }
    }
    val message = if (busy) R.string.live_guide_searching else error
    if (message != null) Text(stringResource(message), style = VortXTheme.type.body,
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
}
