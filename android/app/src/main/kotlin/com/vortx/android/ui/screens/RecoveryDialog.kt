package com.vortx.android.ui.screens

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.downloads.RecoveryOffer
import com.vortx.android.usenet.RecoveryInput
import com.vortx.android.usenet.RepairOptIn
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private fun recoveryDocument() = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
    addCategory(Intent.CATEGORY_OPENABLE)
    putExtra(Intent.EXTRA_LOCAL_ONLY, true)
    type = "*/*"
}

internal fun localRecoveryPicker(context: Context): Boolean =
    runCatching { recoveryDocument().resolveActivity(context.packageManager) != null }.getOrDefault(false)

/** Deliberately not saveable. A new screen cannot inherit document access or confirmation. */
@Composable
internal fun RecoveryDialog(
    offer: RecoveryOffer, dismiss: () -> Unit, confirm: suspend (Uri, Uri, String) -> Unit,
) {
    key(offer) { RecoveryForm(offer, dismiss, confirm) }
}

@Composable
private fun RecoveryForm(
    offer: RecoveryOffer, dismiss: () -> Unit, confirm: suspend (Uri, Uri, String) -> Unit,
) {
    val scope = rememberCoroutineScope()
    val permission = remember(offer) { RepairOptIn.local.state.value }
    var raw by remember { mutableStateOf<Uri?>(null) }
    var parity by remember { mutableStateOf<Uri?>(null) }
    var hash by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    // The document picker can pause this screen before confirmation. Afterwards any
    // foreground loss is terminal, even if the same screen immediately resumes.
    DisposableEffect(offer, lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (busy && (event == Lifecycle.Event.ON_PAUSE || event == Lifecycle.Event.ON_STOP)) dismiss()
        }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            if (busy) dismiss()
        }
    }
    var error by remember { mutableStateOf<String?>(null) }
    var checking by remember { mutableStateOf(false) }
    val chooseRaw = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        if (it.resultCode == Activity.RESULT_OK && !busy) raw = it.data?.data
    }
    val chooseParity = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        if (it.resultCode == Activity.RESULT_OK && !busy) parity = it.data?.data
    }
    fun choose(original: Boolean) {
        if (checking || busy) return
        checking = true
        error = null
        scope.launch {
            try {
                val current = withContext(Dispatchers.IO) { runCatching(offer.current).getOrDefault(false) }
                if (!current || permission == null || permission.epoch !== offer.authority.epoch ||
                    permission.account != offer.authority.account || !RepairOptIn.local.current(permission)) {
                    return@launch dismiss()
                }
                if (busy || lifecycle.currentState != Lifecycle.State.RESUMED) return@launch
                val request = recoveryDocument()
                try {
                    if (original) chooseRaw.launch(request) else chooseParity.launch(request)
                } catch (_: Exception) {
                    error = "The local file picker is unavailable."
                }
            } finally {
                checking = false
            }
        }
    }
    LaunchedEffect(offer) {
        while (withContext(Dispatchers.IO) { runCatching(offer.current).getOrDefault(false) }) delay(300)
        dismiss()
    }
    AlertDialog(
        onDismissRequest = dismiss,
        title = { Text(if (busy) "Verifying download…" else "Repair and save a copy?") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                Text(offer.title)
                offer.file.episode?.let { Text("Season ${offer.file.season}, episode $it") }
                Text(RecoveryInput.requirements)
                Text(RecoveryInput.limits(permission?.recoveryVersion))
                TextButton(enabled = !busy && !checking, onClick = { choose(true) }) {
                    Text(if (raw == null) "Choose damaged video" else "Video selected · Change")
                }
                TextButton(enabled = !busy && !checking, onClick = { choose(false) }) {
                    Text(if (parity == null) "Choose PAR2 file" else "PAR2 selected · Change")
                }
                OutlinedTextField(
                    value = hash,
                    onValueChange = { hash = it.trim().take(65).lowercase() },
                    enabled = !busy,
                    label = { Text("Original video SHA-256") },
                    supportingText = { Text("Use all 64 characters from an independent, trusted source.") },
                    modifier = Modifier.fillMaxWidth(),
                )
                Text("Repair contacts the selected NZB source and your saved unmetered servers to check the file. " +
                    "Your files and checksum stay on this device. Only a verified copy is saved for this viewer. The originals stay unchanged.")
                if (raw != null && raw == parity) Text("Choose two different files.")
                error?.let { Text(it) }
            }
        },
        confirmButton = {
            TextButton(
                enabled = !busy && !checking && raw != null && parity != null && raw != parity && RecoveryInput.validDigest(hash),
                onClick = {
                    val video = raw ?: return@TextButton
                    val packets = parity ?: return@TextButton
                    if (!busy && lifecycle.currentState == Lifecycle.State.RESUMED) {
                        busy = true
                        scope.launch { confirm(video, packets, hash) }
                    }
                },
            ) { Text("Repair and save") }
        },
        dismissButton = { TextButton(onClick = dismiss) { Text("Cancel") } },
    )
}
