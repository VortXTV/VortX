package com.vortx.android.ui.components

import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.ui.viewmodel.DetailViewModel
import kotlinx.coroutines.delay

@Composable
internal fun ServerDownloadConfirmation(viewModel: DetailViewModel) {
    val shown by viewModel.serverDownload.collectAsStateWithLifecycle()
    DisposableEffect(viewModel) {
        onDispose { viewModel.dismissServerDownload() }
    }
    val prompt = shown ?: return
    val cancel = remember(prompt) { FocusRequester() }
    LaunchedEffect(prompt) {
        while (prompt.current()) delay(500L)
        if (viewModel.serverDownload.value === prompt) viewModel.dismissServerDownload()
    }
    if (!prompt.current()) return
    val row = prompt.offer.row
    val partial = prompt.partial > 0
    AlertDialog(
        onDismissRequest = viewModel::dismissServerDownload,
        title = { Text(if (partial) "Continue saving this original?" else "Save the original file?") },
        text = {
            Text(buildString {
                append(row.displayTitle)
                append("\n${com.vortx.android.downloads.DownloadStore.formatBytes(row.bytesTotal)} · ")
                append(row.qualityText ?: prompt.offer.grant.file.container.uppercase())
                append("\nOnly embedded tracks are saved. The server checks download permission again.")
                if (partial) append("\nRestarting replaces this partial download from the beginning.")
            }, modifier = Modifier.verticalScroll(rememberScrollState()))
        },
        confirmButton = {
            TextButton(onClick = { viewModel.confirmServerDownload(prompt, resume = prompt.canResume) }) {
                Text(if (prompt.canResume) "Resume" else if (partial) "Restart" else "Save")
            }
        },
        dismissButton = {
            Row {
                if (prompt.canResume) TextButton(
                    onClick = { viewModel.confirmServerDownload(prompt, resume = false) },
                ) { Text("Restart") }
                TextButton(onClick = viewModel::dismissServerDownload, modifier = Modifier.focusRequester(cancel)) {
                    Text("Cancel")
                }
            }
            LaunchedEffect(prompt) { cancel.requestFocus() }
        },
    )
}
