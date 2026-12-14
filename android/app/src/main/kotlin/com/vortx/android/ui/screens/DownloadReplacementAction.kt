package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import com.vortx.android.VortXApplication
import com.vortx.android.downloads.DownloadReplacement
import com.vortx.android.downloads.DownloadReplacementPicker
import com.vortx.android.downloads.DownloadReplacementPicker.Option
import com.vortx.android.model.DownloadRecord
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

@Composable
internal fun DownloadReplacementAction(record: DownloadRecord, tv: Boolean = false) {
    if (!DownloadReplacement.supports(record)) return
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val epoch = PlaybackOwnerEpoch.capture() ?: return
    val access = ProfileStore.sharedOrNull()?.preparedPlaybackAccess ?: return
    // Keep the closed-state return outside the inline key lambda for DEX packaging.
    @Composable
    fun ReplacementPicker() {
        var open by remember { mutableStateOf(false) }
        fun current() = PlaybackOwnerEpoch.isCurrent(epoch) && ProfileStore.sharedOrNull()?.preparedPlaybackAccess === access
        ActionChip("Pick another version", tv) { if (current()) open = true }
        if (!open) return

        val confirmation = remember { CompletableDeferred<Option?>() }
        var options by remember { mutableStateOf<List<Option>>(emptyList()) }
        var selected by remember { mutableStateOf<Option?>(null) }
        var saving by remember { mutableStateOf(false) }
        var unavailable by remember { mutableStateOf(false) }
        fun dismiss() {
            confirmation.complete(null)
            open = false
        }
        LaunchedEffect(Unit) {
            while (current()) delay(250)
            dismiss()
        }
        LaunchedEffect(confirmation) {
            val replaced = try {
                DownloadReplacementPicker.open(app, record, epoch, access) { available ->
                    withContext(Dispatchers.Main.immediate) { options = available }
                    confirmation.await()
                }
            } catch (_: Exception) {
                currentCoroutineContext().ensureActive()
                false
            }
            if (replaced || !current()) dismiss() else {
                saving = false
                unavailable = true
                selected = null
                options = emptyList()
            }
        }
        val colors = VortXTheme.colors
        Dialog(onDismissRequest = { if (!saving) dismiss() }) {
            Surface(shape = VortXShapes.card, color = colors.surface1, contentColor = colors.textPrimary) {
                Column(Modifier.fillMaxWidth().padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text(record.displayTitle, style = VortXTheme.type.cardTitle, maxLines = 2)
                    val choice = selected
                    when {
                        unavailable -> Text("No replacement is available. Check your access or try another source later.")
                        saving -> Text("Checking the selected file…")
                        options.isEmpty() -> Text("Finding direct files for this download…")
                        choice != null -> {
                            Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState())) {
                                Text(choice.label)
                                Text("Start from zero with this file? This removes the failed version and its partial download.")
                            }
                        }
                        else -> LazyColumn(Modifier.weight(1f, fill = false), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            items(options) { option ->
                                if (tv) {
                                    TvFilterChip(option.label, selected = false, onClick = { selected = option })
                                } else {
                                    TextButton(onClick = { selected = option }, modifier = Modifier.fillMaxWidth()) {
                                        Text(option.label, color = colors.textPrimary)
                                    }
                                }
                            }
                        }
                    }
                    if (!saving) Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        ActionChip(if (choice == null) "Close" else "Back", tv) {
                            if (choice == null) dismiss() else selected = null
                        }
                        if (choice != null) ActionChip("Replace", tv) {
                            if (current() && selected === choice && confirmation.complete(choice)) saving = true
                        }
                    }
                }
            }
        }
    }
    key(record, epoch, access) { ReplacementPicker() }
}

@Composable
private fun ActionChip(label: String, tv: Boolean, onClick: () -> Unit) {
    if (tv) TvFilterChip(label, selected = false, onClick = onClick)
    else Chip(label, selected = false, onClick = onClick)
}
