package com.vortx.android.ui.screens

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.ActivityResult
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
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.downloads.RecoveryOffer
import com.vortx.android.ui.isDocumentPicker
import com.vortx.android.ui.requireDocumentPicker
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

private fun ActivityResult.documents(multiple: Boolean = false): List<Uri>? {
    if (resultCode != Activity.RESULT_OK) return null
    return runCatching {
        val clip = data?.clipData
        RepairOptIn.picked(multiple, data?.data, clip?.itemCount) { clip?.getItemAt(it)?.uri }
    }.getOrNull()
}

internal fun localRecoveryPicker(context: Context): Boolean =
    runCatching { recoveryDocument().resolveActivity(context.packageManager).isDocumentPicker() }.getOrDefault(false)

/** Deliberately not saveable. A new screen cannot inherit document access or confirmation. */
@Composable
internal fun RecoveryDialog(
    offer: RecoveryOffer, dismiss: () -> Unit, confirm: suspend (Uri, List<Uri>, String) -> Unit,
) {
    key(offer) { RecoveryForm(offer, dismiss, confirm) }
}

@Composable
private fun RecoveryForm(
    offer: RecoveryOffer, dismiss: () -> Unit, confirm: suspend (Uri, List<Uri>, String) -> Unit,
) {
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    val permission = remember(offer) { RepairOptIn.local.state.value }
    var raw by remember { mutableStateOf<Uri?>(null) }
    var parity by remember { mutableStateOf<List<Uri>?>(null) }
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
        if (!busy) raw = it.documents()?.singleOrNull()
    }
    val chooseParity = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        if (!busy) parity = it.documents()
    }
    val chooseSet = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        if (!busy) {
            parity = it.documents(multiple = true)
            if (it.resultCode == Activity.RESULT_OK && parity == null) {
                error = "Select 2 to 32 different PAR2 files together."
            }
        }
    }
    fun choose(original: Boolean, multiple: Boolean = false) {
        if (checking || busy) return
        checking = true
        error = null
        scope.launch {
            try {
                val current = withContext(Dispatchers.IO) { runCatching(offer.current).getOrDefault(false) }
                if (!current || permission == null || permission !== offer.permission ||
                    permission.epoch !== offer.authority.epoch ||
                    permission.account != offer.authority.account || !RepairOptIn.local.current(permission)) {
                    return@launch dismiss()
                }
                if (busy || lifecycle.currentState != Lifecycle.State.RESUMED) return@launch
                try {
                    val request = recoveryDocument().requireDocumentPicker(context)
                    when {
                        original -> chooseRaw.launch(request)
                        !multiple -> chooseParity.launch(request)
                        permission.allowsVolumes -> chooseSet.launch(request.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true))
                    }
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
                    Text(if (parity?.size == 1) "PAR2 file selected · Change" else "Choose one PAR2 file")
                }
                if (permission?.allowsVolumes == true) {
                    Text(RepairOptIn.VOLUME_NOTE)
                    TextButton(enabled = !busy && !checking, onClick = { choose(false, multiple = true) }) {
                        val count = parity?.size ?: 0
                        Text(if (count > 1) "$count PAR2 files selected · Change" else "Choose a PAR2 set")
                    }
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
                if (parity?.contains(raw) == true) Text("Choose a video separate from the PAR2 files.")
                error?.let { Text(it) }
            }
        },
        confirmButton = {
            TextButton(
                enabled = !busy && !checking && raw != null && parity?.contains(raw) == false && RecoveryInput.validDigest(hash),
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
