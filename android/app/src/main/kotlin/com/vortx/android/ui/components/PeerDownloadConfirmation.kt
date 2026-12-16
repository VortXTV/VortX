package com.vortx.android.ui.components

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
internal fun PeerDownloadConfirmation(viewModel: DetailViewModel) {
    val shown by viewModel.peerDownload.collectAsStateWithLifecycle()
    DisposableEffect(viewModel) {
        onDispose { viewModel.dismissPeerDownload() }
    }
    val prompt = shown ?: return
    val cancel = remember(prompt) { FocusRequester() }
    LaunchedEffect(prompt) {
        while (prompt.current()) delay(500L)
        if (viewModel.peerDownload.value === prompt) viewModel.dismissPeerDownload()
    }
    if (!prompt.current()) return
    AlertDialog(
        onDismissRequest = viewModel::dismissPeerDownload,
        title = { Text("Download using peers?") },
        text = {
            Text("${prompt.row.displayTitle} · Torrent file index ${prompt.offer.index}\n\n" +
                "This device will connect directly to other peers. They can see your IP address. " +
                "The transfer may upload data and use mobile data. Only download content you’re authorised to share.\n\n" +
                "If interrupted, choose the same file from Downloads and confirm again. " +
                "VortX can reuse verified progress while the app stays open. Otherwise it starts from the beginning.",
                modifier = Modifier.verticalScroll(rememberScrollState()))
        },
        dismissButton = {
            TextButton(onClick = viewModel::dismissPeerDownload, modifier = Modifier.focusRequester(cancel)) {
                Text("Cancel")
            }
            LaunchedEffect(prompt) { cancel.requestFocus() }
        },
        confirmButton = {
            TextButton(onClick = { viewModel.confirmPeerDownload(prompt) }) { Text("Download using peers") }
        },
    )
}
