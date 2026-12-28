package com.vortx.android.ui.settings

import android.app.Activity
import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import androidx.activity.compose.LocalActivityResultRegistryOwner
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import com.vortx.android.iptv.readLiveTransferText
import com.vortx.android.ui.CheckedCreateDocument
import com.vortx.android.ui.CheckedOpenDocument
import com.vortx.android.ui.screens.localThemeDocument
import java.util.UUID
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.resume
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull

internal class SetupFileRequest(val output: String?) {
    val id = UUID.randomUUID().toString()
}

private val fileWorker = Dispatchers.IO.limitedParallelism(1)

private suspend fun transfer(resolver: ContentResolver, uri: Uri, output: String?, current: () -> Boolean): String? =
    withTimeoutOrNull(10_000) {
        suspendCancellableCoroutine { task ->
            val signal = CancellationSignal()
            task.invokeOnCancellation { signal.cancel() }
            fileWorker.dispatch(EmptyCoroutineContext) {
                fun active() = task.isActive && current()
                val result = try {
                    check(active())
                    val mode = if (output == null) "r" else "rw"
                    resolver.openFileDescriptor(uri, mode, signal)?.use { fd ->
                        val size = fd.statSize
                        if (output == null && size in 1L..PortableSetup.LIMIT.toLong()) {
                            ParcelFileDescriptor.AutoCloseInputStream(fd).use { readLiveTransferText(it, size, ::active) }
                        } else if (output != null && size == 0L && active()) {
                            // Only write to an empty, newly created local document.
                            ParcelFileDescriptor.AutoCloseOutputStream(fd).use {
                                check(active())
                                it.write(output.toByteArray())
                                it.flush()
                                it.fd.sync()
                            }
                            output
                        } else null
                    }
                } catch (_: Exception) { null }
                task.resume(result)
            }
        }
    }

/** A fresh request key prevents a result from a previous visit reaching the new viewer. */
@Composable
internal fun PortableSetupFile(request: SetupFileRequest, current: () -> Boolean, cancel: () -> Unit, done: (String?) -> Unit) {
    val context = LocalContext.current
    val registry = LocalActivityResultRegistryOwner.current?.activityResultRegistry
    val scope = rememberCoroutineScope()
    DisposableEffect(request, registry) {
        val writing = request.output != null
        val picker = registry?.register(request.id, ActivityResultContracts.StartActivityForResult()) { result ->
            if (!current() || result.resultCode != Activity.RESULT_OK) return@register cancel()
            val data = result.data
            val uri = data?.data
            val grant = if (writing) Intent.FLAG_GRANT_WRITE_URI_PERMISSION else Intent.FLAG_GRANT_READ_URI_PERMISSION
            if (uri == null || (data.flags and grant) == 0 ||
                data.clipData?.let { it.itemCount != 1 || it.getItemAt(0).uri != uri } == true ||
                !localThemeDocument(uri.scheme, uri.authority, uri.pathSegments)) return@register done(null)
            scope.launch {
                val text = transfer(context.contentResolver, uri, request.output, current)
                if (current()) done(text) else cancel()
            }
        }
        try {
            check(picker != null && current())
            val intent = if (writing) CheckedCreateDocument("text/plain").createIntent(context, "VortX-setup.txt")
                else CheckedOpenDocument().createIntent(context, arrayOf("text/plain", "application/octet-stream"))
            picker.launch(intent.putExtra(Intent.EXTRA_LOCAL_ONLY, true))
        } catch (_: RuntimeException) { done(null) }
        onDispose { picker?.unregister() }
    }
}
